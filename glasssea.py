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
C_AUTO = 1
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
    def __init__(self, path, write=False):
        try:
            self.f = open(path, "r+b" if write else "rb")
        except OSError as e:
            die(str(e))
        boot = self._read(0, 1)
        if boot[8:16] != b"GLASSSEA" or boot[3] != 0x47 or boot[510:] != b"\x55\xaa":
            die(f"{path} is not a GlassSea volume")
        self.version, self.blocks, self.log_start = struct.unpack_from("<qqq", boot, 16)
        if self.version != 1:
            die(f"unsupported GlassSea version {self.version}")
        slots = [s for s in (self._slot(1), self._slot(2)) if s]
        if not slots:
            die("both head slots are damaged; the volume cannot be mounted")
        (self.slot, self.seq, self.tail, self.root, self.commit, self.policy,
         self.start, self.wrap) = max(slots, key=lambda s: s[1])
        self.start = self.start or self.log_start          # volumes written before the log could wrap
        self.new_seq = self.seq + 1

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
        """Objects first, head last: flush the log, then write the slot not in use."""
        self.f.flush()
        os.fsync(self.f.fileno())
        b = (b"GSHEAD\0\0" + struct.pack("<qq", self.new_seq, self.tail) + PTR.pack(*self.root)
             + PTR.pack(*self.commit) + struct.pack("<qqq", self.policy, self.start, self.wrap)).ljust(480, b"\0")
        self.slot = 2 if self.slot == 1 else 1
        self.f.seek(self.slot * BLK)
        self.f.write(b + sha(b))
        self.f.flush()
        os.fsync(self.f.fileno())
        self.seq, self.new_seq = self.new_seq, self.new_seq + 1

    # ---- objects
    def append(self, kind, payload, hash):
        n = (len(payload) + BLK - 1) // BLK
        # The live log runs from start to tail, going round the end of the volume
        # at most once (wrap marks where). Free space is whatever is not in it.
        if self.tail >= self.start and not self.wrap:
            if self.tail + 1 + n > self.blocks:
                if self.log_start + 1 + n > self.start:
                    die("volume full")
                self.wrap, self.tail = self.tail, self.log_start
        elif self.tail + 1 + n > self.start:
            die("volume full")
        hdr = b"GSOBJECT" + struct.pack("<qqq", kind, len(payload), self.new_seq) + hash
        self.f.seek(self.tail * BLK)
        self.f.write((hdr + sha(hdr)).ljust(BLK, b"\0") + payload.ljust(n * BLK, b"\0"))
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
    v.write_head()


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
    boot[510:512] = b"\x55\xaa"
    with open(path, "wb") as f:
        f.truncate(blocks * BLK)
        f.write(boot)
        root_hash = sha(b"")                               # the empty root directory
        hdr = b"GSOBJECT" + struct.pack("<qqq", TREE, 0, 1) + root_hash
        f.seek(LOG_START * BLK)
        f.write((hdr + sha(hdr)).ljust(BLK, b"\0"))
        head = (b"GSHEAD\0\0" + struct.pack("<qq", 1, LOG_START + 1) + PTR.pack(LOG_START, 0, root_hash)
                + PTR.pack(*NULL) + struct.pack("<qqq", policy, LOG_START, 0)).ljust(480, b"\0")
        f.seek(1 * BLK)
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
    errs, objs, addr, used = [], {}, v.start, 0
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
        print(f"{(used + v.log_start) * BLK >> 10} KB used of {(v.blocks * BLK) >> 10} KB; head seq {v.seq} in slot "
              f"{'A' if v.slot == 1 else 'B'}")
        for e in errs:
            print("ERROR:", e)
        print("volume is healthy" if not errs else f"{len(errs)} problem(s) found")
    return errs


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
    cmd("compact").add_argument("--keep", type=int)
    cmd("info")
    a = p.parse_args()
    if a.c == "mkfs":
        return mkfs(a.vol, parse_size(a.size), parse_policy(a.policy))
    v = Volume(a.vol, write=a.c in ("put", "rm", "snap", "rollback", "policy", "compact"))
    try:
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
