#!/usr/bin/env python3
"""glasssea.py - reference implementation of the GlassSea file system (docs/FORMAT.md).

  glasssea.py mkfs VOL [--size 256M] [--policy manual|every-write|on-boot]
  glasssea.py put  VOL SRC [DEST]        copy a host file or folder into the volume
  glasssea.py rm   VOL PATH
  glasssea.py ls   VOL [PATH] [-r] [--at REF]
  glasssea.py cat  VOL PATH [--at REF] [--raw]
  glasssea.py get  VOL PATH DEST [--at REF] [--raw]
  glasssea.py snap VOL NAME [--note TEXT]   take a named snapshot, with a line on what it is for
  glasssea.py log  VOL [--all]           list snapshots, newest first
  glasssea.py rollback VOL REF           make REF's contents current again
  glasssea.py diff VOL REF_A [REF_B]     what changed from A to B (B defaults to head)
  glasssea.py hist VOL PATH              the snapshots in which PATH was added, modified or deleted
  glasssea.py policy VOL [manual|every-write|on-boot]
                                         when snapshots are taken unasked; on-boot is
                                         acted on by TempleOS, on the volume it boots from
  glasssea.py compact VOL [--keep N]     reclaim space; --keep N forgets all but the newest N snapshots
  glasssea.py check VOL                  verify every object and every pointer
  glasssea.py backup VOL DEST            make volume DEST hold all VOL has: files and snapshots;
                                         run again, it copies only what is new
  glasssea.py repair VOL COPY            put back, from a backup, every object of VOL that is damaged
  glasssea.py recover VOL [--list] [--root HASH] [--force]
                                         rebuild the head from the log when every copy of it is lost
  glasssea.py info  VOL

REF is "head" (the current files), a snapshot name (the newest, if several
share it), a hash prefix of at least four hex digits, or ~N for the Nth
snapshot back (~0 is the newest).

.Z handling matches redsea.py: files named *.Z are wrapped on the way in and
expanded on the way out unless --raw is given.
"""
import argparse, hashlib, os, struct, sys, time

from redsea import expand, store, to_cdate, from_cdate, check_name

BLK = 512
LOG_START = 16
A_DIR, A_COMPRESSED, A_CONTIGUOUS = 0x10, 0x400, 0x800
BLOB, TREE, COMMIT = 1, 2, 3
P_EVERY_WRITE, P_ON_BOOT = 1, 2
C_AUTO, C_HEAD, C_PASS = 1, 2, 4                    # C_HEAD: a head record (FORMAT.md section 9), not a snapshot;
                                                    # with C_PASS: one written as a compaction pass begins
SPARE = 8                                           # the third copy of the head
PTR = struct.Struct("<qq32s")                       # addr, size, hash
ENTRY = struct.Struct("<H38sqqIi32s32x")            # attr, name, addr, size, time, date, hash
NULL = (0, 0, bytes(32))
sha = lambda b: hashlib.sha256(b).digest()


class Corrupt(Exception):
    pass


def die(msg):
    sys.exit(f"glasssea: {msg}")


class Entry:
    __slots__ = ("attr", "name", "addr", "size", "tm", "date", "hash")

    def __init__(self, attr, name, addr, size, tm, date, hash):
        self.attr, self.name, self.addr, self.size, self.tm, self.date, self.hash = attr, name, addr, size, tm, date, hash

    @property
    def is_dir(self):
        return bool(self.attr & A_DIR)

    @property
    def ptr(self):
        return (self.addr, self.size, self.hash)

    def pack(self, addr=None):
        return ENTRY.pack(self.attr, self.name.encode("latin-1"), self.addr if addr is None else addr,
                          self.size, self.tm, self.date, self.hash)


def tree_bytes(entries, zero_addr=False):
    return b"".join(e.pack(0 if zero_addr else None) for e in sorted(entries, key=lambda e: e.name.encode("latin-1")))


def commit_bytes(root, parent, tm, date, flags, name, note="", zero_addr=False):
    z = (lambda p: (0, p[1], p[2])) if zero_addr else (lambda p: p)
    return (PTR.pack(*z(root)) + PTR.pack(*z(parent)) + struct.pack("<Iiq", tm, date, flags)
            + name.encode("latin-1")[:143].ljust(144, b"\0")
            + note.encode("latin-1")[:255].ljust(256, b"\0"))


class Volume:
    def __init__(self, path, write=False, need_head=True):
        try:
            self.f = open(path, "r+b" if write else "rb")
        except OSError as e:
            die(str(e))
        boot = self._read(0, 1)
        self.boot_ok = boot[8:16] == b"GLASSSEA" and boot[3] == 0x47 and boot[510:] == b"\x55\xaa"
        if not self.boot_ok and need_head:
            die(f"{path} is not a GlassSea volume")
        self.version, self.blocks, self.log_start, self.uid = struct.unpack_from("<qqqq", boot, 16)
        self.stamped = boot[56] == 1                        # every object says which volume it is of
        if self.boot_ok and self.version != 1:
            die(f"unsupported GlassSea version {self.version}")
        self.slots = {blk: self._slot(blk) for blk in (1, 2, SPARE)}
        slots = [s for s in self.slots.values() if s]
        self.rec_need = False
        if not slots:
            if need_head:
                die("every copy of the head is damaged; the volume cannot be mounted.  See: glasssea.py recover")
            return
        (self.slot, self.seq, self.tail, self.root, self.commit, self.policy,
         self.start, self.wrap) = max(slots, key=lambda s: s[1])
        if self.slot == SPARE:
            self.slot = 2                                  # the next write goes to slot A
        self.start = self.start or self.log_start          # volumes written before the log could wrap
        self.new_seq = self.seq + 1
        if write and self.tail < self.blocks:              # an interrupted write left objects at the tail:
            b = self._read(self.tail, 1)                   # number what is written now higher than those
            if b[:8] == b"GSOBJECT" and sha(b[:64]) == b[64:96] and struct.unpack_from("<q", b, 96)[0] == self.uid:
                self.new_seq = max(self.new_seq, struct.unpack_from("<q", b, 24)[0] + 1)

    # ---- raw access
    def _read(self, blk, n):
        self.f.seek(blk * BLK)
        return self.f.read(n * BLK)

    def _slot(self, blk):
        b = self._read(blk, 1)
        if b[:8] != b"GSHEAD\0\0" or sha(b[:480]) != b[480:]:
            return None
        seq, tail = struct.unpack_from("<qq", b, 8)
        return (blk, seq, tail, PTR.unpack_from(b, 24), PTR.unpack_from(b, 72)) + struct.unpack_from("<qqq", b, 120)

    def write_head(self):
        """Objects first, head last: flush the log, then write the slot not in use,
        then the spare copy. If the root was not simply the newest directory
        written (rec_need), say so in the log first, for recover."""
        if self.rec_need:
            self.head_record()
            self.rec_need = False
        self.f.flush()
        os.fsync(self.f.fileno())
        b = (b"GSHEAD\0\0" + struct.pack("<qq", self.new_seq, self.tail) + PTR.pack(*self.root)
             + PTR.pack(*self.commit) + struct.pack("<qqq", self.policy, self.start, self.wrap)).ljust(480, b"\0")
        self.slot = 2 if self.slot == 1 else 1
        self.f.seek(self.slot * BLK)
        self.f.write(b + sha(b))
        self.f.flush()
        os.fsync(self.f.fileno())
        self.f.seek(SPARE * BLK)
        self.f.write(b + sha(b))
        self.f.flush()
        os.fsync(self.f.fileno())
        self.seq, self.new_seq = self.new_seq, self.new_seq + 1

    def head_record(self, flags=0):
        """Say in the log what the head is: FORMAT.md section 9, "Recovery"."""
        tm, date = to_cdate(time.time())
        args = (self.root, self.commit, tm, date, C_HEAD | flags | self.policy << 8, "head")
        if self.room(1):                                   # a full volume goes without
            self.append(COMMIT, commit_bytes(*args), sha(commit_bytes(*args, zero_addr=True)))

    # ---- objects
    def room(self, n, go=False):
        """Is there room for an object with n payload blocks? go: move the tail
        round the end of the volume if that is where the room is."""
        # The live log runs from start to tail, going round the end of the volume
        # at most once (wrap marks where). Free space is whatever is not in it.
        if self.tail >= self.start and not self.wrap:
            if self.tail + 1 + n > self.blocks:
                if self.log_start + 1 + n > self.start:
                    return False
                if go:
                    self.wrap, self.tail = self.tail, self.log_start
            return True
        return self.tail + 1 + n <= self.start

    def append(self, kind, payload, hash):
        n = (len(payload) + BLK - 1) // BLK
        if not self.room(n, go=True):
            die("volume full")
        hdr = b"GSOBJECT" + struct.pack("<qqq", kind, len(payload), self.new_seq) + hash
        self.f.seek(self.tail * BLK)
        self.f.write((hdr + sha(hdr) + struct.pack("<q", self.uid)).ljust(BLK, b"\0") + payload.ljust(n * BLK, b"\0"))
        ptr = (self.tail, len(payload), hash)
        self.tail += 1 + n
        return ptr

    def header(self, addr):
        b = self._read(addr, 1)
        if len(b) < BLK or b[:8] != b"GSOBJECT" or sha(b[:64]) != b[64:96]:
            raise Corrupt(f"block {addr}: not a valid object header")
        kind, size, seq = struct.unpack_from("<qqq", b, 8)
        return kind, size, seq, b[32:64]

    def load(self, ptr, kind):
        """Follow a pointer, verifying type, size and hash."""
        addr, size, h = ptr
        k, s, _, hh = self.header(addr)
        if (k, s, hh) != (kind, size, h):
            raise Corrupt(f"block {addr}: object does not match the pointer to it")
        data = self._read(addr + 1, (size + BLK - 1) // BLK)[:size]
        if self.hash_of(kind, data) != h:
            raise Corrupt(f"block {addr}: contents do not match their hash")
        return data

    @staticmethod
    def hash_of(kind, data):
        if kind == TREE:
            data = tree_bytes(Volume.parse_tree(data), zero_addr=True)
        elif kind == COMMIT:
            data = PTR.pack(0, *PTR.unpack_from(data, 0)[1:]) + PTR.pack(0, *PTR.unpack_from(data, 48)[1:]) + data[96:]
        return sha(data)

    @staticmethod
    def parse_tree(data):
        out = []
        for i in range(0, len(data), 128):
            attr, name, addr, size, tm, date, h = ENTRY.unpack_from(data, i)
            out.append(Entry(attr, name.split(b"\0")[0].decode("latin-1"), addr, size, tm, date, h))
        return out

    def tree(self, ptr):
        return self.parse_tree(self.load(ptr, TREE))

    def put_tree(self, entries):
        return self.append(TREE, tree_bytes(entries), sha(tree_bytes(entries, zero_addr=True)))

    def read_commit(self, ptr):
        d = self.load(ptr, COMMIT)
        tm, date, flags = struct.unpack_from("<Iiq", d, 96)
        return {"ptr": ptr, "root": PTR.unpack_from(d, 0), "parent": PTR.unpack_from(d, 48), "tm": tm, "date": date,
                "flags": flags, "name": d[112:256].split(b"\0")[0].decode("latin-1"),
                "note": d[256:512].split(b"\0")[0].decode("latin-1")}

    def commits(self):
        p = self.commit
        while p[0]:
            c = self.read_commit(p)
            yield c
            p = c["parent"]

    def live_blocks(self):
        """Blocks between the start and the end of the log."""
        if self.wrap:
            return (self.wrap - self.start) + (self.tail - self.log_start)
        return self.tail - self.start

    # ---- paths
    def lookup(self, root, path):
        """-> Entry for path under root (a synthetic directory entry for the root itself)."""
        cur = Entry(A_DIR | A_CONTIGUOUS, "", root[0], root[1], 0, 0, root[2])
        for part in split(path):
            if not cur.is_dir:
                die(f"{path}: not a directory")
            hit = [e for e in self.tree(cur.ptr) if e.name == part]
            if not hit:
                die(f"{path}: not found")
            cur = hit[0]
        return cur

    def edit(self, tree_ptr, parts, change):
        """Return a pointer to a copy of the tree in which change(entries) was applied
        at the directory named by parts. Missing directories are created."""
        entries = self.tree(tree_ptr) if tree_ptr else []
        if not parts:
            change(entries)
        else:
            old = next((e for e in entries if e.name == parts[0]), None)
            if old and not old.is_dir:
                die(f"{parts[0]} is a file, not a directory")
            sub = self.edit(old.ptr if old else None, parts[1:], change)
            entries = [e for e in entries if e.name != parts[0]]
            entries.append(Entry(A_DIR | A_CONTIGUOUS, parts[0], *sub[:2], *to_cdate(time.time()), sub[2]))
        new_hash = sha(tree_bytes(entries, zero_addr=True))
        return tree_ptr if tree_ptr and new_hash == tree_ptr[2] else self.put_tree(entries)

    def finish(self, new_root, label=None, note=""):
        """Complete a write: move the head, snapshotting first if the policy says so."""
        if new_root[2] == self.root[2] and label is None:
            return False                                   # nothing changed, nothing written
        self.root = new_root
        if label is not None or self.policy & P_EVERY_WRITE:
            self.snapshot(label or "", auto=label is None, write=False, note=note)
        self.write_head()
        return True

    def snapshot(self, name, auto=False, write=True, note=""):
        tm, date = to_cdate(time.time())
        args = (self.root, self.commit, tm, date, C_AUTO if auto else 0, name, note)
        self.commit = self.append(COMMIT, commit_bytes(*args), sha(commit_bytes(*args, zero_addr=True)))
        if write:
            self.write_head()

    def resolve(self, ref):
        """REF -> root pointer."""
        if ref in (None, "head"):
            return self.root
        cs = list(self.commits())
        if ref.startswith("~") and ref[1:].isdigit():
            hits = cs[int(ref[1:]):int(ref[1:]) + 1]
        else:
            hits = [c for c in cs if c["name"] == ref][:1]      # several with one name: the newest
            if not hits and len(ref) >= 4:
                hits = [c for c in cs if c["ptr"][2].hex().startswith(ref.lower())]
                if len({c["ptr"][2] for c in hits}) > 1:
                    die(f"'{ref}' matches {len(hits)} snapshots; use a longer hash prefix or ~N")
        if not hits:
            die(f"no snapshot matches '{ref}'")
        return hits[0]["root"]

    def walk(self, ptr, prefix=""):
        for e in self.tree(ptr):
            yield prefix + e.name + ("/" if e.is_dir else ""), e
            if e.is_dir:
                yield from self.walk(e.ptr, prefix + e.name + "/")


def compact(v, keep=None):
    """Copy everything still reachable to the free end of the log, then let go of
    the old copies with one head write. keep=N forgets snapshots older than the
    newest N. Hashes do not change: they never covered addresses."""
    rec = v._read(3, 1)
    if rec[:6] == b"GSBOOT" and sha(rec[:480]) == rec[480:]:
        die("this volume boots TempleOS; compact it from inside TempleOS (GsCompactDrv) so the boot code is updated")
    memo, first = {}, [None]

    def put(kind, payload, h):
        ptr = v.append(kind, payload, h)
        if first[0] is None:
            first[0] = ptr[0]
        return ptr

    def copy_tree(ptr):
        if ptr[0] not in memo:
            entries = v.tree(ptr)
            for e in entries:
                e.addr = (copy_tree(e.ptr) if e.is_dir else copy_blob(e.ptr))[0]
            memo[ptr[0]] = put(TREE, tree_bytes(entries), ptr[2])
        return memo[ptr[0]]

    def copy_blob(ptr):
        if ptr[0] not in memo:
            memo[ptr[0]] = put(BLOB, v.load(ptr, BLOB), ptr[2])
        return memo[ptr[0]]

    chain = list(v.commits())                               # newest first
    if keep is not None:
        chain = chain[:keep]
    v.head_record(C_PASS)                                   # what follows is copies, until the next head record
    new_root = copy_tree(v.root)
    parent = None
    for c in reversed(chain):                               # oldest kept first
        root = copy_tree(c["root"])
        if parent is None:                                  # history before this one is dropped: keep
            parent = (0,) + tuple(c["parent"][1:])          # its hash, so this commit's hash holds
        args = (root, parent, c["tm"], c["date"], c["flags"], c["name"], c["note"])
        parent = memo[c["ptr"][0]] = put(COMMIT, commit_bytes(*args), c["ptr"][2])
    v.root = new_root
    v.commit = memo[v.commit[0]] if chain else NULL
    v.start = first[0] if first[0] is not None else v.tail
    if v.start < v.tail:
        v.wrap = 0                                          # the copies do not go round the end, so nothing does now
    v.rec_need = True
    v.write_head()


def backup(src, dst):
    """Make dst hold everything src has: the current files and every snapshot,
    under the same hashes. What dst already has is not copied again. The state
    backed up is always a snapshot, so one is taken first if the files have
    changed since the last. dst must be empty or an earlier backup of src; it
    keeps snapshots src has since forgotten."""
    newest = next(src.commits(), None)
    if not newest or newest["root"][2] != src.root[2]:
        src.snapshot("backup", auto=True)
    chain = list(src.commits())                             # newest first
    have = {c["ptr"][2]: c["ptr"] for c in dst.commits()}
    todo, link = [], None
    for c in chain:                                         # the newest snapshot both have
        if c["ptr"][2] in have:
            link = have[c["ptr"][2]]
            break
        todo.append(c)
    else:                                                   # or the one src's history now ends after
        link = have.get(chain[-1]["parent"][2])
    if link is None and (dst.commit[0] or dst.root[1]):
        die("the destination is not empty and is not a backup of this volume")
    if link is not None and link[2] != dst.commit[2]:
        die("the destination has snapshots this volume does not: it is not a backup of it as it is now")
    if not todo:
        print("already up to date")
        return 0
    before = dst.live_blocks()

    def copy(ptr, ref):
        """The directory at ptr in src -> its pointer in dst. ref: a directory
        in dst; whatever is the same in it is used where it is."""
        if ref and ref[2] == ptr[2]:
            return ref
        old = {e.name: e for e in dst.tree(ref)} if ref else {}
        ents = src.tree(ptr)
        for e in ents:
            o = old.get(e.name)
            if o and (o.is_dir, o.size, o.hash) == (e.is_dir, e.size, e.hash):
                e.addr = o.addr
            elif e.is_dir:
                e.addr = copy(e.ptr, o.ptr if o and o.is_dir else None)[0]
            else:
                e.addr = dst.append(BLOB, src.load(e.ptr, BLOB), e.hash)[0]
        return dst.append(TREE, tree_bytes(ents), ptr[2])

    ref = dst.root if dst.root[1] else None
    prev = link or (0,) + tuple(chain[-1]["parent"][1:])    # no link: history starts where src's does
    for c in reversed(todo):                                # oldest first
        ref = copy(c["root"], ref)
        args = (ref, prev, c["tm"], c["date"], c["flags"], c["name"], c["note"])
        prev = dst.append(COMMIT, commit_bytes(*args), c["ptr"][2])
    dst.root, dst.commit = ref, prev
    dst.write_head()
    print(f"{len(todo)} snapshot(s) copied, {(dst.live_blocks() - before) * BLK >> 10} KB")
    return len(todo)


def repair(v, k):
    """Put back every damaged object of v that the copy k has. An object is
    known by its hash, so the copy's is the same object wherever it is there.
    A file's bytes go back as they are. A directory or snapshot holds the
    addresses of what it points at, and those are v's own: they are looked up
    by hash among the object headers in v's log; one that has no whole header
    left there is appended afresh. A repaired object is written where it was,
    so nothing that points at it has to change. -> (repaired, not repairable)."""
    def reachable(vol):                                     # hash -> pointer, for all a volume's head leads to
        out, todo = {}, [(vol.root, TREE)] + [(c["ptr"], COMMIT) for c in vol.commits()]
        while todo:
            ptr, kind = todo.pop()
            if (kind, ptr[2]) in out:
                continue
            out[kind, ptr[2]] = ptr
            if kind == TREE:
                todo += [(e.ptr, TREE if e.is_dir else BLOB) for e in vol.tree(ptr)]
            elif kind == COMMIT:
                todo.append((vol.read_commit(ptr)["root"], TREE))
        return out
    try:
        have = reachable(k)
    except Corrupt as e:
        die(f"the copy is damaged itself: {e}")

    def put_header(addr, kind, size, h, seq):
        hdr = b"GSOBJECT" + struct.pack("<qqq", kind, size, seq) + h
        v.f.seek(addr * BLK)
        v.f.write((hdr + sha(hdr) + struct.pack("<q", v.uid)).ljust(BLK, b"\0"))

    def walk(fix):
        """Go through v's log by its headers: hash -> address of every object.
        At a header that is not whole, find where the next whole one is. If
        what lies between is an object the copy knows, by its hash, only the
        header was lost: write it again. With fix, anything else there gets a
        header that makes it one unused file, so the log can be followed."""
        found, addr, n, seq = {}, v.start, 0, 0
        while addr != v.tail and len(found) <= v.blocks:
            if v.wrap and addr == v.wrap:
                addr = v.log_start
                continue
            try:
                kind, size, seq, h = v.header(addr)
            except Corrupt:                                 # (seq: still the object before's, the best there is.
                                                            # Numbers in the log must not go down: section 9.)
                end = addr + 1
                stop = v.wrap if v.wrap and addr >= v.tail else v.tail if addr < v.tail else v.blocks
                while end < stop:
                    try:
                        v.header(end)
                        break
                    except Corrupt:
                        end += 1
                data, size = v._read(addr + 1, end - addr - 1), None
                for (kind, h), src in have.items():
                    if (src[1] + BLK - 1) // BLK == end - addr - 1 and v.hash_of(kind, data[:src[1]]) == h:
                        size = src[1]
                        put_header(addr, kind, size, h, seq)
                        print(f"repaired: the header at block {addr}")
                        n += 1
                        break
                if size is None:
                    if fix:
                        put_header(addr, BLOB, len(data), sha(data), seq)
                    addr = end
                    continue
            found[kind, h] = (addr, seq)
            seqs[addr] = seq
            addr += 1 + (size + BLK - 1) // BLK
        return found, n

    seqs = {}                                               # address -> sequence number, of every whole header
    mine, done = walk(False)                                # hash -> address, from the headers in v's log
    grew = [False]

    def place(kind, ptr):
        """Address in v of the object ptr names (ptr is the copy's: only its
        hash and size count). If no whole header in v's log has that hash, the
        object is appended from the copy, so that it has an address."""
        if (kind, ptr[2]) in mine:
            return mine[kind, ptr[2]][0]
        src = have.get((kind, ptr[2]))
        if not src:
            return 0
        data = rebuilt(kind, src)
        if data is None:
            return 0
        new = v.append(kind, data, ptr[2])
        mine[kind, ptr[2]] = (new[0], v.new_seq)
        grew[0] = True
        return new[0]

    def rebuilt(kind, src):
        """The copy's object at src as it has to read in v: a file's bytes as
        they are, a directory or snapshot with v's addresses in it."""
        data = k.load(src, kind)
        if kind == TREE:
            ents = v.parse_tree(data)
            for e in ents:
                e.addr = place(TREE if e.is_dir else BLOB, e.ptr)
            return tree_bytes(ents) if all(e.addr for e in ents) else None
        if kind == COMMIT:
            c = k.read_commit(src)
            root = place(TREE, c["root"])
            parent = (place(COMMIT, c["parent"]) if c["parent"][0] else 0,) + tuple(c["parent"][1:])
            if not root or (c["parent"][0] and not parent[0]):
                return None
            return commit_bytes((root,) + tuple(c["root"][1:]), parent, c["tm"], c["date"], c["flags"], c["name"], c["note"])
        return data

    lost, seen = 0, set()
    todo = [(v.root, TREE, "/")] + [(v.commit, COMMIT, "snapshot")] * bool(v.commit[0])
    while todo:
        ptr, kind, what = todo.pop()
        if ptr[0] in seen:
            continue
        seen.add(ptr[0])
        try:
            data = v.load(ptr, kind)
        except Corrupt:
            src = have.get((kind, ptr[2]))
            data = rebuilt(kind, src) if src and src[1] == ptr[1] and v.log_start <= ptr[0] < v.blocks else None
            if data is None:
                print(f"not in the copy: {what}")
                lost += 1
                continue
            try:                                            # the header's own number, if the header is whole;
                seq = v.header(ptr[0])[2]                   # else that of the object before it in the log
            except Corrupt:
                part = [q for a, q in seqs.items() if a < ptr[0] and (a >= v.start) == (ptr[0] >= v.start)]
                seq = max(part, default=0)
            put_header(ptr[0], kind, len(data), ptr[2], seq)
            v.f.write(data.ljust((len(data) + BLK - 1) // BLK * BLK, b"\0"))
            mine[kind, ptr[2]] = (ptr[0], seq)
            print(f"repaired: {what}")
            done += 1
        if kind == TREE:
            todo += [(e.ptr, TREE if e.is_dir else BLOB, what + e.name + "/" * e.is_dir) for e in v.parse_tree(data)]
        elif kind == COMMIT:
            root, parent = PTR.unpack_from(data, 0), PTR.unpack_from(data, 48)
            name = data[112:256].split(b"\0")[0].decode("latin-1")
            todo.append((root, TREE, f"snapshot '{name}' /"))
            if parent[0]:
                todo.append((parent, COMMIT, "snapshot"))
    walk(True)                                              # what could not be put right is closed off
    v.f.flush()
    os.fsync(v.f.fileno())
    if grew[0]:
        v.write_head()                                      # what was appended is in the log from here on
    print(f"{done} object(s) repaired" + (f", {lost} could not be" if lost else ""))
    return done, lost


def split(path):
    return [p for p in path.replace("\\", "/").split("/") if p]


def parse_size(s):
    mult = {"K": 1 << 10, "M": 1 << 20, "G": 1 << 30}.get(s[-1].upper())
    return int(s[:-1]) * mult if mult else int(s)


POLICIES = {"manual": 0, "every-write": P_EVERY_WRITE, "on-boot": P_ON_BOOT}


def parse_policy(s):
    return POLICIES[s]


def policy_name(bits):
    return "+".join(n for n, b in POLICIES.items() if b and bits & b) or "manual"


# ---------------------------------------------------------------- commands
def mkfs(path, size, policy):
    blocks = size // BLK
    if blocks < LOG_START + 8:
        die("volume too small")
    boot = bytearray(BLK)
    boot[0:3] = b"\xeb\xfe\x90"
    boot[3] = 0x47
    boot[8:16] = b"GLASSSEA"
    struct.pack_into("<qqq", boot, 16, 1, blocks, LOG_START)
    boot[40:48] = os.urandom(8)
    struct.pack_into("<Ii", boot, 48, *to_cdate(time.time()))
    boot[56] = 1
    boot[510:512] = b"\x55\xaa"
    with open(path, "wb") as f:
        f.truncate(blocks * BLK)
        f.write(boot)
        root_hash = sha(b"")                               # the empty root directory
        hdr = b"GSOBJECT" + struct.pack("<qqq", TREE, 0, 1) + root_hash
        f.seek(LOG_START * BLK)
        f.write((hdr + sha(hdr) + boot[40:48]).ljust(BLK, b"\0"))
        head = (b"GSHEAD\0\0" + struct.pack("<qq", 1, LOG_START + 1) + PTR.pack(LOG_START, 0, root_hash)
                + PTR.pack(*NULL) + struct.pack("<qqq", policy, LOG_START, 0)).ljust(480, b"\0")
        for blk in (1, SPARE):
            f.seek(blk * BLK)
            f.write(head + sha(head))
    print(f"{path}: {blocks * BLK >> 20} MB GlassSea volume")


def import_dir(v, host, old_ptr):
    """Merge a host folder into the tree at old_ptr; returns the new tree pointer.
    Anything whose hash is unchanged is reused, not rewritten."""
    entries = {e.name: e for e in (v.tree(old_ptr) if old_ptr else [])}
    for n in sorted(os.listdir(host)):
        p = os.path.join(host, n)
        check_name(n)
        old = entries.get(n)
        if os.path.isdir(p):
            sub = import_dir(v, p, old.ptr if old and old.is_dir else None)
            if not (old and old.is_dir and old.hash == sub[2]):
                entries[n] = Entry(A_DIR | A_CONTIGUOUS, n, *sub[:2], *to_cdate(os.path.getmtime(p)), sub[2])
        else:
            entries[n] = import_file(v, p, n, old)
    ents = list(entries.values())
    h = sha(tree_bytes(ents, zero_addr=True))
    return old_ptr if old_ptr and h == old_ptr[2] else v.put_tree(ents)


def import_file(v, host, name, old):
    data = open(host, "rb").read()
    z = name.upper().endswith(".Z")
    if z:
        data = store(data)
    h = sha(data)
    ptr = old.ptr if old and not old.is_dir and old.hash == h and old.size == len(data) else v.append(BLOB, data, h)
    return Entry(A_CONTIGUOUS | (A_COMPRESSED if z else 0), name, *ptr[:2], *to_cdate(os.path.getmtime(host)), ptr[2])


def cmd_put(v, a):
    dest = split(a.dest or "/")
    if os.path.isdir(a.src):
        old = v.root
        for part in dest:                                   # existing tree at DEST, if any
            hit = [e for e in v.tree(old) if e.name == part and e.is_dir] if old else []
            old = hit[0].ptr if hit else None
        sub = import_dir(v, a.src, old)

        def change(entries):                                # replace DEST's contents wholesale
            entries[:] = v.tree(sub)
        new_root = v.edit(v.root, dest, change) if dest else sub
    else:
        if not os.path.isfile(a.src):
            die(f"{a.src}: no such file or folder")
        name = os.path.basename(a.src)
        if dest and not (a.dest or "").endswith("/"):
            probe = v.root
            for part in dest:
                hit = [e for e in v.tree(probe) if e.name == part] if probe else []
                probe = hit[0].ptr if hit and hit[0].is_dir else None
            if probe is None:                               # DEST names the file, not a directory
                dest, name = dest[:-1], dest[-1]
        check_name(name)

        def change(entries):
            old = next((e for e in entries if e.name == name), None)
            if old and old.is_dir:
                die(f"{name} is a directory")
            new = import_file(v, a.src, name, old)
            entries[:] = [e for e in entries if e.name != name] + [new]
        new_root = v.edit(v.root, dest, change)
    print("written" if v.finish(new_root) else "no changes")


def cmd_rm(v, a):
    parts = split(a.path)
    if not parts:
        die("refusing to remove the root")
    v.lookup(v.root, a.path)

    def change(entries):
        entries[:] = [e for e in entries if e.name != parts[-1]]
    v.finish(v.edit(v.root, parts[:-1], change))


def cmd_ls(v, a):
    e = v.lookup(v.resolve(a.at), a.path)
    if not e.is_dir:
        die(f"{a.path} is a file")
    items = v.walk(e.ptr) if a.r else ((x.name + ("/" if x.is_dir else ""), x) for x in v.tree(e.ptr))
    for name, x in items:
        print(f"{from_cdate(x.tm, x.date)} {x.size:>9} {x.hash.hex()[:12]} {name}")


def read_file(v, e, raw):
    data = v.load(e.ptr, BLOB)
    return expand(data) if not raw and e.name.upper().endswith(".Z") else data


def cmd_cat(v, a):
    e = v.lookup(v.resolve(a.at), a.path)
    if e.is_dir:
        die(f"{a.path} is a directory")
    sys.stdout.buffer.write(read_file(v, e, a.raw))


def cmd_get(v, a):
    e = v.lookup(v.resolve(a.at), a.path)
    strip = lambda n: n if a.raw or not n.upper().endswith(".Z") else n[:-2]
    if not e.is_dir:
        dest = os.path.join(a.dest, strip(e.name)) if os.path.isdir(a.dest) else a.dest
        open(dest, "wb").write(read_file(v, e, a.raw))
        return
    os.makedirs(a.dest, exist_ok=True)
    n = 0
    for path, x in v.walk(e.ptr):
        dest = os.path.join(a.dest, *strip(path).split("/"))
        if x.is_dir:
            os.makedirs(dest, exist_ok=True)
        else:
            open(dest, "wb").write(read_file(v, x, a.raw))
            n += 1
    print(f"{n} files -> {a.dest}")


def cmd_log(v, a):
    for i, c in enumerate(v.commits()):
        if c["flags"] & C_AUTO and not a.all:
            continue
        mark = "*" if c["root"][2] == v.root[2] else " "
        print(f"{mark} ~{i:<3} {c['ptr'][2].hex()[:12]} {from_cdate(c['tm'], c['date'])} "
              f"{'(auto) ' if c['flags'] & C_AUTO else ''}{c['name']}")
        if c["note"]:
            print(f"         {c['note']}")


def find_or_none(v, root, path):
    """The entry for path under root, or None; the root itself counts as not there."""
    cur, parts = Entry(A_DIR | A_CONTIGUOUS, "", root[0], root[1], 0, 0, root[2]), split(path)
    for part in parts:
        hit = [e for e in v.tree(cur.ptr) if e.name == part] if cur.is_dir else []
        if not hit:
            return None
        cur = hit[0]
    return cur if parts else None


def cmd_hist(v, a):
    """One line per snapshot in which PATH differs from the snapshot before it, newest first;
    'head' stands for the current files compared with the newest snapshot."""
    states = [("head", None, find_or_none(v, v.root, a.path))]
    states += [(c["name"], from_cdate(c["tm"], c["date"]), find_or_none(v, c["root"], a.path)) for c in v.commits()]
    states.append((None, None, None))
    lines = 0
    for (name, when, cur), (_, _, old) in zip(states, states[1:]):
        if (cur is None) != (old is None) or (cur and cur.hash != old.hash):
            kind = "A" if old is None else "D" if cur is None else "M"
            print(f"{kind} {when or 'now':<19} {name}")
            lines += 1
    if not lines:
        die(f"{a.path} is not in the current files or in any snapshot")


def cmd_rollback(v, a):
    target = v.resolve(a.ref)
    if target[2] == v.root[2]:
        return print("already there")
    newest = next(v.commits(), None)
    if not newest or newest["root"][2] != v.root[2]:
        v.snapshot("before rollback", auto=True, write=False)   # so the rollback can be undone
    v.root = target
    v.rec_need = True
    v.write_head()
    print(f"rolled back to {a.ref}")


def diff(v, a_ptr, b_ptr, prefix=""):
    if a_ptr[2] == b_ptr[2]:
        return                                              # same hash: identical subtree, skip it
    A = {e.name: e for e in v.tree(a_ptr)}
    B = {e.name: e for e in v.tree(b_ptr)}
    for n in sorted(set(A) | set(B)):
        x, y = A.get(n), B.get(n)
        path = prefix + n
        if x and y and x.is_dir and y.is_dir:
            diff(v, x.ptr, y.ptr, path + "/")
        elif not x:
            print(f"A {path}{'/' if y.is_dir else ''}")
        elif not y:
            print(f"D {path}{'/' if x.is_dir else ''}")
        elif x.hash != y.hash or x.is_dir != y.is_dir:
            print(f"M {path}")


def check(v, quiet=False):
    """Verify the whole volume. Returns a list of problems (empty = healthy)."""
    errs, objs, addr, used, recs = [], {}, v.start, 0, 0
    while addr != v.tail:                                   # 1. walk the log by headers
        if v.wrap and addr == v.wrap:                       #    (it may go round the end once)
            addr = v.log_start
            continue
        if addr >= v.blocks or len(objs) > v.blocks:
            errs.append("the log does not lead from its start to its end")
            break
        try:
            kind, size, seq, h = v.header(addr)
        except Corrupt as e:
            errs.append(str(e))
            break
        data = v._read(addr + 1, (size + BLK - 1) // BLK)[:size]
        try:
            if kind not in (BLOB, TREE, COMMIT) or (kind == TREE and size % 128) or (kind == COMMIT and size != BLK):
                raise Corrupt("bad type or size")
            if v.hash_of(kind, data) != h:
                raise Corrupt("contents do not match their hash")
        except (Corrupt, struct.error) as e:
            errs.append(f"block {addr}: {e}")
        if kind == COMMIT and len(data) == BLK and struct.unpack_from("<q", data, 104)[0] & C_HEAD:
            recs += 1                                       # a head record: nothing points at those
        else:
            objs[addr] = (kind, size, h)
        addr += 1 + (size + BLK - 1) // BLK
        used += 1 + (size + BLK - 1) // BLK

    seen = set()

    def reach(ptr, kind, what):                             # 2. every pointer lands on the right object
        if ptr[0] in seen:
            return
        seen.add(ptr[0])
        if objs.get(ptr[0]) != (kind, ptr[1], ptr[2]):
            errs.append(f"{what}: pointer to block {ptr[0]} does not match an object")
            return
        if kind == TREE:
            ents = v.parse_tree(v._read(ptr[0] + 1, (ptr[1] + BLK - 1) // BLK)[:ptr[1]])
            names = [e.name.encode("latin-1") for e in ents]
            if names != sorted(set(names)):
                errs.append(f"{what}: entries are not sorted and unique")
            for e in ents:
                reach(e.ptr, TREE if e.is_dir else BLOB, f"{what}{e.name}{'/' if e.is_dir else ''}")
        elif kind == COMMIT:
            d = v._read(ptr[0] + 1, 1)
            reach(PTR.unpack_from(d, 0), TREE, f"{what} root /")
            parent = PTR.unpack_from(d, 48)
            if parent[0]:                                   # address 0 with a hash: older history was dropped
                reach(parent, COMMIT, "snapshot")

    reach(v.root, TREE, "/")
    if v.commit[0]:
        reach(v.commit, COMMIT, "snapshot")
    if not quiet:
        kinds = [k for k, _, _ in objs.values()]
        print(f"{len(objs)} objects ({kinds.count(BLOB)} files, {kinds.count(TREE)} directories, "
              f"{kinds.count(COMMIT)} snapshots), {len(objs) - len(seen)} unreachable")
        if recs:
            print(f"{recs} head record(s)")
        print(f"{(used + v.log_start) * BLK >> 10} KB used of {(v.blocks * BLK) >> 10} KB; head seq {v.seq} in slot "
              f"{'A' if v.slot == 1 else 'B'}")
        lost = [n for n, blk in (("A", 1), ("B", 2), ("spare", SPARE)) if not v.slots[blk]]
        if lost and lost != ["spare"] and v.seq > 1:        # no spare: written before there was one; no B: just formatted
            print("head copies that cannot be read: " + ", ".join(lost) + " (the next writes replace them)")
        for e in errs:
            print("ERROR:", e)
        print("volume is healthy" if not errs else f"{len(errs)} problem(s) found")
    return errs


def recover(v, path, want=None, list_only=False):
    """Rebuild the head from the log: for a volume none of whose three copies of
    the head can be read. FORMAT.md section 9 says what the log tells and how."""
    size = os.path.getsize(path) // BLK
    if not v.boot_ok:                                       # the boot block went too: the volume is the whole file
        v.blocks, v.log_start = size, LOG_START
    v.blocks = min(v.blocks, size)

    objs, addr = {}, v.log_start                            # 1. every whole object, wherever it is
    while addr < v.blocks:
        try:
            kind, size, seq, h = v.header(addr)
            n = (size + BLK - 1) // BLK
            data = v._read(addr + 1, n)[:size]
            if (kind not in (BLOB, TREE, COMMIT) or len(data) != size or (kind == TREE and size % 128)
                    or (kind == COMMIT and size != BLK) or v.hash_of(kind, data) != h):
                raise Corrupt
        except (Corrupt, struct.error):
            addr += 1
            continue
        objs[addr] = (kind, size, h, seq, data if kind != BLOB else None,
                      struct.unpack_from("<q", v._read(addr, 1), 96)[0])
        addr += 1 + n                                       # what is inside a file is not an object

    # Objects of a volume that was here before the disk was formatted are
    # still on it, wherever nothing has been written since. On a volume
    # formatted to say so (byte 56 of the boot block), every object carries the
    # volume's number, and those of other volumes are left out. With the boot
    # block gone, the volume is the one most of the numbered objects are of,
    # or the one the root directory asked for is of.
    ids = [o[5] for o in objs.values() if o[5]]
    uid = v.uid if v.boot_ok and v.stamped else None
    if not v.boot_ok and ids:
        uid = max(set(ids), key=ids.count)
    if want:
        named = [o[5] for o in objs.values() if o[0] == TREE and o[2].hex().startswith(want.lower()) and o[5]]
        uid = named[0] if named else uid
    if uid is not None and not list_only:
        other = [a for a in objs if objs[a][5] != uid]
        if other:
            print(f"left out {len(other)} objects of other volumes that were on this disk")
        for a in other:
            del objs[a]
    if not objs:
        die("no GlassSea objects found")
    has = lambda ptr, kind: objs.get(ptr[0], (0,))[0] == kind and objs[ptr[0]][1:3] == (ptr[1], ptr[2])

    # 2. The log. It is unbroken, object after object, and the sequence numbers
    #    in it never go down. So start from the newest object and walk back for
    #    as long as both hold; at block 16, carry on from the far end of the
    #    volume if the log went round. What is not on that walk is not in the
    #    log: what a failed or interrupted write left past the log's end, where
    #    it stays until written over, and whatever was freed before its start.
    end = lambda a: a + 1 + (objs[a][1] + BLK - 1) // BLK
    seq = lambda a: objs[a][3]
    runs = []
    for a in sorted(objs):
        if runs and end(runs[-1][-1]) == a:
            runs[-1].append(a)
        else:
            runs.append([a])
    max_seq = top = max(map(seq, objs))
    last = next(r for r in runs if any(seq(a) == top for a in r))
    if want:                                                # the log the root asked for is in, if there are several
        named = [r for r in runs for a in r if objs[a][0] == TREE and objs[a][2].hex().startswith(want.lower())]
        if named:
            last = max(named, key=lambda r: max(map(seq, r)))
            top = max(map(seq, last))
    log = []                                                # newest first

    def back(run, i):
        while i >= 0 and (not log or seq(run[i]) <= seq(log[-1])):
            log.append(run[i])
            i -= 1
        return i < 0

    if back(last, max(i for i, a in enumerate(last) if seq(a) == top)) and last[0] == v.log_start:
        # The part before block 16 ends with the newest object, among those
        # further up the volume, that is not newer than the one at block 16.
        far = [(seq(a), a, r, i) for r in runs for i, a in enumerate(r) if a > log[0] and seq(a) <= seq(log[-1])]
        if far:
            _, _, r, i = max(far)
            back(r, i)
    out = len(objs) - len(log)
    if out and not list_only:
        print(f"left out {out} objects that are not in the log")
        objs = {a: objs[a] for a in log}
    order = log[::-1] if not list_only else sorted(objs, key=lambda a: (seq(a), a))
    rank = {a: i for i, a in enumerate(order)}

    def whole(ptr, seen):                                   # is everything under this directory there?
        if ptr[0] in seen:
            return True
        if not has(ptr, TREE):
            return False
        seen.add(ptr[0])
        return all(whole(e.ptr, seen) if e.is_dir else (e.addr in seen or has(e.ptr, BLOB) and not seen.add(e.addr))
                   for e in v.parse_tree(objs[ptr[0]][4]))

    trees = [a for a in order if objs[a][0] == TREE]
    inner = {e.addr for a in trees for e in v.parse_tree(objs[a][4]) if e.is_dir}
    tops = [a for a in trees if a not in inner]             # root directories: no directory holds them
    commit = lambda a: dict(zip(("root", "parent", "flags"), (PTR.unpack_from(objs[a][4], 0),
                            PTR.unpack_from(objs[a][4], 48), struct.unpack_from("<q", objs[a][4], 104)[0])))
    commits = [a for a in order if objs[a][0] == COMMIT]
    recs = [a for a in commits if commit(a)["flags"] & C_HEAD and whole(commit(a)["root"], set())]
    snaps = [a for a in commits if not commit(a)["flags"] & C_HEAD]
    ptr = lambda a: (a, objs[a][1], objs[a][2])

    # 3. The newest head record says what the head was when something other
    #    than a plain write moved it. Since then, each write's root directory
    #    is the last one written, and each snapshot is the newest. Unless that
    #    record is one written as a compaction pass began: then the pass never
    #    finished, what follows it is copies the head never pointed at, and
    #    the head is what the record says.
    rec = recs[-1] if recs else None
    since = rank[rec] if rec is not None else -1
    if rec is not None and commit(rec)["flags"] & C_PASS and not list_only:
        since = len(order)
    cands = [ptr(a) for a in reversed(tops) if rank[a] > since and whole(ptr(a), set())]
    if rec is not None:
        cands.append(commit(rec)["root"])
    names = lambda p: {e.name for e in v.parse_tree(objs[p[0]][4])}
    # A write cut short leaves directories with no root above them. One of
    # those shares no name with the root before it; a real root nearly always does.
    while len(cands) > 1 and names(cands[1]) and not names(cands[0]) & names(cands[1]) and not want:
        print(f"skipping directory {cands[0][2].hex()[:12]}: it does not look like a root directory")
        cands.pop(0)
    if list_only or want:
        hits = []
        for i, c in enumerate(cands + [ptr(a) for a in reversed(tops) if rank[a] < since and whole(ptr(a), set())]):
            if list_only:
                print(f"{c[2].hex()[:12]}  volume {objs[c[0]][5] & 0xFFFFFFFF:08x}  seq {objs[c[0]][3]:<6} "
                      f"{' '.join(sorted(names(c)))[:50]}")
            elif c[2].hex().startswith(want.lower()):
                hits.append(c)
        if list_only:
            return
        if not hits:
            die(f"no root directory matches '{want}'; --list shows them")
        cands = hits
    if not cands:
        die("no whole root directory found")
    v.root = cands[0]

    newer = [a for a in snaps if rank[a] > since]
    v.commit, chain = NULL, 0
    for c in ([ptr(a) for a in reversed(newer)] + ([commit(rec)["parent"]] if rec is not None else [])
              + ([ptr(a) for a in reversed(snaps)] if rec is None else [])):
        p, n, ok = c, 0, True                               # the newest snapshot whose history is whole
        while p[0] and ok:
            ok = has(p, COMMIT) and whole(commit(p[0])["root"], set())
            if ok:
                p, n = commit(p[0])["parent"], n + 1
        if ok:
            v.commit, chain = (c if c[0] else NULL), n
            break
    v.policy = commit(rec)["flags"] >> 8 & 0xFF if rec is not None else 0

    # 4. The head's other fields: the log ends after the newest object and
    #    starts at the oldest one still in use.
    live = set()
    whole(v.root, live)
    p = v.commit
    while p[0]:
        live.add(p[0])
        whole(commit(p[0])["root"], live)
        p = commit(p[0])["parent"]
    v.tail = end(log[0])
    upper = [a for a in live if a >= v.tail]
    v.start, v.wrap = (min(upper) if upper else min(live)), 0
    if upper:
        v.wrap = v.start
        while v.wrap in objs:
            v.wrap = end(v.wrap)
        v.wrap = max(v.wrap, max(end(a) for a in upper))
    v.seq = max([max_seq] + [s[1] for s in v.slots.values() if s])
    v.new_seq, v.slot = v.seq + 1, 2

    if not v.boot_ok:
        boot = bytearray(BLK)
        boot[0:3], boot[3], boot[8:16], boot[510:512] = b"\xeb\xfe\x90", 0x47, b"GLASSSEA", b"\x55\xaa"
        struct.pack_into("<qqq", boot, 16, 1, v.blocks, v.log_start)
        v.uid = uid if uid is not None else struct.unpack("<q", os.urandom(8))[0]
        struct.pack_into("<q", boot, 40, v.uid)
        struct.pack_into("<Ii", boot, 48, *to_cdate(time.time()))
        boot[56] = uid is not None
        v.f.seek(0)
        v.f.write(boot)
        print("boot block rebuilt.  If TempleOS booted from this volume, reinstall its kernel: GsKernelIns()")
    v.write_head()                                          # slot A and the spare
    v.write_head()                                          # slot B and the spare
    v.slots = {blk: v._slot(blk) for blk in (1, 2, SPARE)}
    print(f"head rebuilt: {len(names(v.root))} entries in the root directory, {chain} snapshot(s), "
          f"policy {policy_name(v.policy)}" + ("" if rec is not None else " (not recorded: set it with 'policy')"))
    if not check(v, quiet=True):
        print("volume is healthy")
    else:
        print("the log has damage in it: 'check' lists it.  The files that can be read are there to copy out.")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="c", required=True)

    def cmd(name, *args, at=False, raw=False):
        s = sub.add_parser(name)
        s.add_argument("vol")
        for arg in args:
            if arg.startswith("?"):
                s.add_argument(arg[1:], nargs="?", default=None)
            else:
                s.add_argument(arg)
        if at:
            s.add_argument("--at", metavar="REF")
        if raw:
            s.add_argument("--raw", action="store_true")
        return s
    s = cmd("mkfs"); s.add_argument("--size", default="256M"); s.add_argument("--policy", default="manual", choices=list(POLICIES))
    cmd("put", "src", "?dest")
    cmd("rm", "path")
    cmd("ls", "?path", at=True).add_argument("-r", action="store_true")
    cmd("cat", "path", at=True, raw=True)
    cmd("get", "path", "dest", at=True, raw=True)
    cmd("snap", "name").add_argument("--note", default="")
    cmd("log").add_argument("--all", action="store_true")
    cmd("rollback", "ref")
    cmd("diff", "ref_a", "?ref_b")
    cmd("policy", "?value")
    cmd("hist", "path")
    cmd("check")
    cmd("backup", "dest")
    cmd("repair", "copy")
    s = cmd("recover"); s.add_argument("--list", action="store_true"); s.add_argument("--root", metavar="HASH")
    s.add_argument("--force", action="store_true")
    cmd("compact").add_argument("--keep", type=int)
    cmd("info")
    a = p.parse_args()
    if a.c == "mkfs":
        return mkfs(a.vol, parse_size(a.size), parse_policy(a.policy))
    if a.c == "recover":
        v = Volume(a.vol, write=not a.list, need_head=False)
        if any(v.slots.values()) and v.boot_ok and not a.force and not a.list:
            die("a copy of the head can be read: the volume mounts as it is.  (--force rebuilds it anyway.)")
        try:
            return recover(v, a.vol, a.root, a.list)
        finally:
            v.f.close()
    v = Volume(a.vol, write=a.c in ("put", "rm", "snap", "rollback", "policy", "compact", "backup", "repair"))
    try:
        if a.c == "repair":
            k = Volume(a.copy)
            try:
                sys.exit(1 if repair(v, k)[1] else 0)
            finally:
                k.f.close()
        if a.c == "backup":
            if os.path.exists(a.dest) and os.path.samefile(a.vol, a.dest):
                die("a volume cannot be its own backup")
            dst = Volume(a.dest, write=True)
            try:
                return backup(v, dst)
            finally:
                dst.f.close()
        if a.c == "ls":
            a.path = a.path or "/"
            cmd_ls(v, a)
        elif a.c == "snap":
            v.finish(v.root, label=a.name, note=a.note)
        elif a.c == "diff":
            diff(v, v.resolve(a.ref_a), v.resolve(a.ref_b))
        elif a.c == "policy":
            if a.value:
                v.policy = parse_policy(a.value)
                v.rec_need = True
                v.write_head()
            print(policy_name(v.policy))
        elif a.c == "compact":
            before = v.live_blocks()
            compact(v, a.keep)
            print(f"{before * BLK >> 10} KB -> {v.live_blocks() * BLK >> 10} KB in use")
        elif a.c == "check":
            sys.exit(1 if check(v) else 0)
        elif a.c == "info":
            print(f"{v.blocks * BLK >> 20} MB, {v.live_blocks() * BLK >> 10} KB in the log, head seq {v.seq}, "
                  f"policy {policy_name(v.policy)}, root {v.root[2].hex()[:12]}")
        else:
            globals()["cmd_" + a.c](v, a)
    except Corrupt as e:
        die(f"corruption detected: {e}")
    finally:
        v.f.close()


if __name__ == "__main__":
    main()
