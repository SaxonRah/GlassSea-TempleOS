#!/usr/bin/env python3
"""redsea.py - read TempleOS volumes (RedSea and FAT32) and build RedSea discs (stdlib only).

  redsea.py ls    IMAGE [PATH] [-r]     list a directory
  redsea.py cat   IMAGE PATH [--raw]    print one file (.Z files are expanded)
  redsea.py get   IMAGE PATH DEST [--raw]   copy a file or a whole tree to the host
  redsea.py mkiso OUT.ISO SRCDIR        build a RedSea CD image from a host folder
  redsea.py raw   IMAGE OUT --drive D [--blocks N]
                                        copy the first N blocks of a partition, whatever
                                        it holds (for example a GlassSea volume), to a file

IMAGE is a TempleOS .ISO, a raw disk image, a qcow2 disk (converted to a
temporary raw copy with qemu-img), or the word "vm" to read the disk of the VM
that vm.py is running right now. Nothing is ever written to IMAGE. For disks,
--drive C picks the first TempleOS partition, D the second, and so on.

`get` expands .Z files and drops the .Z suffix unless --raw is given.
Discs made by `mkiso` are data discs (not bootable); TempleOS mounts them as
its CD drive, normally T:.
"""
import argparse, os, shutil, socket, struct, subprocess, sys, tempfile, time

BLK = 512
A_DIR, A_DELETED, A_COMPRESSED, A_CONTIGUOUS = 0x10, 0x100, 0x400, 0x800
NAME_LEN = 38                       # CDIR_FILENAME_LEN, includes the NUL
ENTRY = struct.Struct("<H38sqqIi")  # attr, name, clus, size, time, date = 64 bytes
ISO_OFFSET = 19 * 4                 # first RedSea block on a non-bootable disc


def die(msg):
    sys.exit(f"redsea: {msg}")


# ---------------------------------------------------------------- dates
def year_start(y):
    y1 = y - 1
    return y * 365 + y1 // 4 - y1 // 100 + y1 // 400 - y1 // 4000


def to_cdate(t):
    """Unix time -> (time, date) as TempleOS's CDate stores it (local time)."""
    lt = time.localtime(t)
    date = year_start(lt.tm_year) + lt.tm_yday - 1
    secs = lt.tm_sec + 60 * (lt.tm_min + 60 * lt.tm_hour)
    return (secs * 10000 << 21) // (15 * 15 * 3 * 625), date


def from_cdate(tm, date):
    y = (date + 1) * 100000 // 36524225
    while year_start(y) > date:
        y -= 1
    k = ((625 * 15 * 15 * 3 * tm) >> 21) + 1
    secs = k // 10000
    days = date - year_start(y)
    try:
        return "%04d-%s %02d:%02d" % (y, time.strftime("%m-%d", time.strptime(f"{2000 if year_start(y+1)-year_start(y)==366 else 2001} {days+1}", "%Y %j")),
                                      secs // 3600, secs // 60 % 60)
    except ValueError:
        return "????-??-?? ??:??"


# ---------------------------------------------------------------- .Z compression
def expand(data):
    """Port of ExpandBuf/ArcExpandBuf from Kernel/Compress.HC (LZW, 12-bit, with
    TempleOS's recycling of childless table entries once the table is full)."""
    csize, esize, ctype = struct.unpack_from("<qqB", data)
    if ctype == 1:
        return bytes(data[17:17 + esize])
    if ctype not in (2, 3):
        raise ValueError("not a TempleOS compressed file")
    min_bits = 7 if ctype == 2 else 8
    mte = 1 << min_bits
    N = 1 << 12
    base, chv, nxt, head = [0] * N, [0] * N, [-1] * N, [-1] * N
    st = {"free": mte, "nbits": min_bits + 1, "limit": 1 << (min_bits + 1),
          "used": True, "cur": -1, "next": -1}

    def entry_get():
        if not st["used"]:
            return
        i = st["free"]
        st["used"] = False
        st["cur"] = st["next"]
        if st["nbits"] < 12:
            st["next"] = i
            i += 1
            if i == st["limit"]:
                st["nbits"] += 1
                st["limit"] = 1 << st["nbits"]
        else:
            while True:
                i += 1
                if i == st["limit"]:
                    i = mte
                if head[i] == -1:
                    break
            st["next"] = i
            b = base[i]                       # unlink i from its parent's child list
            if head[b] == i:
                head[b] = nxt[i]
            else:
                p = head[b]
                while p != -1:
                    if nxt[p] == i:
                        nxt[p] = nxt[i]
                        break
                    p = nxt[p]
        st["free"] = i

    entry_get()
    st["used"] = True
    pos, end = 17 * 8, csize * 8
    padded = bytes(data) + b"\0\0\0\0"

    def ext(n):
        nonlocal pos
        v = (int.from_bytes(padded[pos >> 3:(pos >> 3) + 4], "little") >> (pos & 7)) & ((1 << n) - 1)
        pos += n
        return v

    out = bytearray()
    last = ext(st["nbits"])
    out.append(last)
    entry_get()
    last_ch = last
    while len(out) < esize and pos + st["nbits"] <= end:
        code_in = ext(st["nbits"])
        stk = []
        if st["cur"] == code_in:
            stk.append(last_ch)
            code = last
        else:
            code = code_in
        while code >= mte:
            stk.append(chv[code])
            code = base[code]
        stk.append(code)
        last_ch = code
        st["used"] = True
        t = st["cur"]
        base[t], chv[t] = last, last_ch
        nxt[t], head[last] = head[last], t
        entry_get()
        out.extend(reversed(stk))
        last = code_in
    return bytes(out[:esize])


def store(data):
    """Wrap bytes as an uncompressed (CT_NONE) .Z body that TempleOS will accept."""
    return struct.pack("<qqB", len(data) + 17, len(data), 1) + data


# ---------------------------------------------------------------- reading
class Nbd:
    """Minimal NBD client: reads the running VM's disk through QEMU itself, so the
    data is always current (reading the qcow2 file behind QEMU's back is not)."""
    def __init__(self, host, port, name="disk0"):
        self.s = socket.create_connection((host, port), timeout=30)
        self._recv(18)                                       # NBDMAGIC, IHAVEOPT, flags
        self.s.sendall(struct.pack(">I", 1))                 # fixed newstyle
        n = name.encode()
        self.s.sendall(b"IHAVEOPT" + struct.pack(">II", 1, len(n)) + n)   # NBD_OPT_EXPORT_NAME
        self._recv(8 + 2 + 124)
        self.pos = 0

    def _recv(self, n):
        buf = bytearray()
        while len(buf) < n:
            chunk = self.s.recv(n - len(buf))
            if not chunk:
                die("lost the connection to the VM's disk")
            buf += chunk
        return bytes(buf)

    def seek(self, pos):
        self.pos = pos

    def read(self, n):
        self.s.sendall(struct.pack(">IHHQQI", 0x25609513, 0, 0, 1, self.pos, n))
        magic, err, _ = struct.unpack(">IIQ", self._recv(16))
        if magic != 0x67446698 or err:
            die(f"disk read failed at {self.pos}")
        self.pos += n
        return self._recv(n)

    def close(self):
        self.s.close()


class Volume:
    def __init__(self, path, drive="C"):
        self.tmp = None
        self.open_source(path)
        self.off = self._locate(drive)
        b = self.blocks(self.off, 1)
        self.fat = b[3] != 0x88
        if self.fat:                        # hard disks installed by TempleOS's VM installer are FAT32
            self.spc = b[13]
            self.fat_start = self.off + struct.unpack_from("<H", b, 14)[0]
            self.data_start = self.fat_start + b[16] * struct.unpack_from("<I", b, 36)[0]
            self.root = struct.unpack_from("<I", b, 44)[0]
        else:
            self.sects, self.root, self.bitmap_sects = struct.unpack_from("<qqq", b, 16)

    def open_source(self, path):
        if path == "vm":
            try:
                self.f = Nbd("127.0.0.1", int(os.environ.get("TOS_NBD_PORT", "4446")))
            except OSError:
                die("no running VM to read from (start it with vm.py, or pass the disk file)")
        else:
            with open(path, "rb") as f:
                magic = f.read(4)
            if magic == b"QFI\xfb":
                exe = shutil.which("qemu-img") or r"C:\Program Files\qemu\qemu-img.exe"
                fd, self.tmp = tempfile.mkstemp(suffix=".raw")
                os.close(fd)
                r = subprocess.run([exe, "convert", "-O", "raw", path, self.tmp], capture_output=True, text=True)
                if r.returncode:
                    self.close()
                    die("the VM is running and has this disk open; use 'vm' as IMAGE to read it live"
                        if "lock" in r.stderr else f"qemu-img could not read {path}: {r.stderr.strip()}")
                path = self.tmp
            self.f = open(path, "rb")

    def close(self):
        if getattr(self, "f", None):
            self.f.close()
        if self.tmp and os.path.exists(self.tmp):
            os.remove(self.tmp)

    def blocks(self, blk, n):
        self.f.seek(blk * BLK)
        return self.f.read(n * BLK)

    def _is_boot(self, blk):
        b = self.blocks(blk, 1)
        return len(b) == BLK and b[510:512] == b"\x55\xaa" and (b[3] == 0x88 or b[82:87] == b"FAT32")

    def _locate(self, drive):
        if self.blocks(64, 1)[1:6] == b"CD001":             # disc: with or without boot record
            for off in (ISO_OFFSET + 12, ISO_OFFSET):
                if self._is_boot(off):
                    return off
            die("disc has no RedSea volume")
        mbr = self.blocks(0, 1)
        parts = [struct.unpack_from("<I", mbr, 446 + 16 * i + 8)[0]
                 for i in range(4) if mbr[446 + 16 * i + 4]]
        n = ord(drive.upper()) - ord("C")                   # TempleOS letters them C, D, ... in this order
        if not 0 <= n < len(parts):
            die(f"no partition for drive {drive} (found {len(parts)})")
        if not self._is_boot(parts[n]):
            die(f"drive {drive} is neither FAT32 nor RedSea (a GlassSea partition? use `raw`, then glasssea.py)")
        return parts[n]

    def _chain(self, clus):
        out = bytearray()
        while 2 <= clus < 0x0FFFFFF8:
            out += self.blocks(self.data_start + (clus - 2) * self.spc, self.spc)
            self.f.seek(self.fat_start * BLK + clus * 4)
            clus = struct.unpack("<I", self.f.read(4))[0] & 0x0FFFFFFF
        return bytes(out)

    def _fat_listdir(self, clus):
        buf, out, lfn = self._chain(clus), [], []
        for i in range(0, len(buf), 32):
            e = buf[i:i + 32]
            if e[0] == 0:
                break
            if e[0] == 0xE5:
                lfn = []
            elif e[11] == 0x0F:
                lfn.insert(0, e[1:11] + e[14:26] + e[28:32])
            else:
                if lfn:
                    name = b"".join(lfn).decode("utf-16-le", "replace").split("\0")[0]
                else:
                    name = e[0:8].decode("latin-1").rstrip()
                    if e[8:11].strip():
                        name += "." + e[8:11].decode("latin-1").rstrip()
                lfn = []
                if e[11] & 0x08 or name in (".", ".."):
                    continue
                hi, tm, dt, lo, size = struct.unpack_from("<HHHHI", e, 20)
                when = "%04d-%02d-%02d %02d:%02d" % (1980 + (dt >> 9), dt >> 5 & 15, dt & 31, tm >> 11, tm >> 5 & 63)
                out.append((name, A_DIR if e[11] & 0x10 else 0, hi << 16 | lo, size, when))
        return sorted(out)

    def listdir(self, clus):
        if self.fat:
            return self._fat_listdir(clus)
        size = ENTRY.unpack_from(self.blocks(clus, 1))[3]
        buf = self.blocks(clus, (size + BLK - 1) // BLK)
        out = []
        for i in range(2, len(buf) // 64):                  # skip self and ".."
            attr, name, c, sz, tm, date = ENTRY.unpack_from(buf, i * 64)
            if not name[0]:
                break
            if not attr & A_DELETED:
                out.append((name.split(b"\0")[0].decode("latin-1"), attr, c, sz, from_cdate(tm, date)))
        return sorted(out)

    def find(self, path):
        """-> (name, attr, clus, size, when); the root is a directory entry too."""
        cur = ("", A_DIR, self.root, 0, "")
        for part in [p for p in path.replace("\\", "/").split("/") if p]:
            if not cur[1] & A_DIR:
                die(f"{part}: parent is not a directory")
            hits = [e for e in self.listdir(cur[2]) if e[0] == part] or \
                   [e for e in self.listdir(cur[2]) if e[0].lower() in (part.lower(), part.lower() + ".z")]
            if not hits:
                die(f"{path}: not found")
            cur = hits[0]
        return cur

    def read(self, entry, raw=False):
        data = (self._chain(entry[2]) if self.fat else self.blocks(entry[2], (entry[3] + BLK - 1) // BLK))[:entry[3]]
        return expand(data) if not raw and entry[0].upper().endswith(".Z") else data

    def walk(self, entry, prefix=""):
        for e in self.listdir(entry[2]):
            p = prefix + e[0]
            if e[1] & A_DIR:
                yield p + "/", e
                yield from self.walk(e, p + "/")
            else:
                yield p, e


def raw_partition(image, out, drive, blocks):
    """Copy the start of the Nth partition (C = first) to a file, without interpreting it."""
    v = Volume.__new__(Volume)
    v.tmp = None
    v.open_source(image)
    try:
        mbr = v.blocks(0, 1)
        parts = [struct.unpack_from("<II", mbr, 446 + 16 * i + 8) for i in range(4) if mbr[446 + 16 * i + 4]]
        n = ord(drive.upper()) - ord("C")
        if not 0 <= n < len(parts):
            die(f"no partition for drive {drive}")
        start, size = parts[n]
        todo = min(blocks or size, size)
        with open(out, "wb") as f:
            for blk in range(0, todo, 2048):
                f.write(v.blocks(start + blk, min(2048, todo - blk)))
    finally:
        v.close()


# ---------------------------------------------------------------- writing
def check_name(name):
    if len(name) >= NAME_LEN or not all(c.isalnum() or c in "._-~!@#$%^&()+,;=[]{}' " for c in name):
        die(f"'{name}' is not a valid TempleOS file name (max {NAME_LEN - 1} chars, no spaces in practice)")
    return name.encode("latin-1")


def mkiso(out, src):
    if not os.path.isdir(src):
        die(f"{src} is not a folder")
    now = to_cdate(time.time())

    def scan(d):
        kids = []
        for n in sorted(os.listdir(d)):
            p = os.path.join(d, n)
            if os.path.isdir(p):
                kids.append((n, scan(p), os.path.getmtime(p)))
            else:
                data = open(p, "rb").read()
                kids.append((n, store(data) if n.upper().endswith(".Z") else data, os.path.getmtime(p)))
        return kids

    tree = scan(src)

    def total(kids):                                        # blocks needed below (and including) a dir
        n = ((len(kids) + 3) * 64 + BLK - 1) // BLK
        for _, body, _ in kids:
            n += total(body) if isinstance(body, list) else max(1, (len(body) + BLK - 1) // BLK)
        return n

    data_blks = total(tree)
    bm = 1
    while True:
        sects = -(-(ISO_OFFSET + bm + 1 + data_blks) // 4) * 4 - ISO_OFFSET
        if -(-sects // (BLK * 8)) == bm:
            break
        bm = -(-sects // (BLK * 8))
    img = bytearray((ISO_OFFSET + sects) * BLK)
    data_area = ISO_OFFSET + bm
    nxt = [data_area + 1]                                   # bit 0 is the last bitmap block itself

    def alloc(n):
        c = nxt[0]
        nxt[0] += n
        return c

    def put_dir(name, kids, parent, mtime):
        size = ((len(kids) + 3) * 64 + BLK - 1) // BLK * BLK
        clus = alloc(size // BLK)
        ents = [ENTRY.pack(A_DIR | A_CONTIGUOUS, name, clus, size, *to_cdate(mtime)),
                ENTRY.pack(A_DIR | A_CONTIGUOUS, b"..", parent or clus, 0, *to_cdate(mtime))]
        for n, body, mt in kids:
            nb = check_name(n)
            if isinstance(body, list):
                c, sz = put_dir(nb, body, clus, mt)
                attr = A_DIR | A_CONTIGUOUS
            else:
                sz = len(body)
                c = alloc(max(1, (sz + BLK - 1) // BLK))
                img[c * BLK:c * BLK + sz] = body
                attr = A_CONTIGUOUS | (A_COMPRESSED if n.upper().endswith(".Z") else 0)
            ents.append(ENTRY.pack(attr, nb, c, sz, *to_cdate(mt)))
        blob = b"".join(ents)
        img[clus * BLK:clus * BLK + len(blob)] = blob
        return clus, size

    root, _ = put_dir(b".", tree, 0, time.time())
    used = nxt[0] - data_area
    for i in range(used):
        img[(ISO_OFFSET + 1) * BLK + i // 8] |= 1 << (i % 8)

    boot = bytearray(BLK)
    boot[0:3] = b"\xeb\xfe\x90"
    boot[3] = 0x88
    struct.pack_into("<qqqqq", boot, 8, ISO_OFFSET, sects, root, bm,
                     int(time.time() * 1e6) & 0x7FFFFFFFFFFFFFFF)
    boot[510:512] = b"\x55\xaa"
    img[ISO_OFFSET * BLK:(ISO_OFFSET + 1) * BLK] = boot

    def desc(kind):
        d = bytearray(2048)
        d[0] = kind
        d[1:6] = b"CD001"
        d[6] = 1
        return d

    both16 = lambda v: struct.pack("<H", v) + struct.pack(">H", v)
    both32 = lambda v: struct.pack("<I", v) + struct.pack(">I", v)
    pri = desc(1)
    pri[80:88] = both32(len(img) // 2048)                   # vol_space_size
    pri[120:124], pri[124:128], pri[128:132] = both16(1), both16(1), both16(2048)
    pri[152:160] = both32(root)                             # root_dir_record, as TempleOS writes it
    ident = b"TempleOS RedSea"
    pri[314:314 + len(ident)] = ident                       # publisher_id at TempleOS's offset: marks a RedSea disc
    pri[877] = 1
    sup = bytearray(pri)
    sup[0] = 2
    img[16 * 2048:17 * 2048], img[17 * 2048:18 * 2048], img[18 * 2048:19 * 2048] = pri, sup, desc(255)
    with open(out, "wb") as f:
        f.write(img)
    print(f"{out}: {len(img) // 1024} KB, {sum(1 for _ in _files(tree))} files")


def _files(kids):
    for _, body, _ in kids:
        if isinstance(body, list):
            yield from _files(body)
        else:
            yield 1


# ---------------------------------------------------------------- cli
def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="c", required=True)
    for name in ("ls", "cat", "get"):
        s = sub.add_parser(name)
        s.add_argument("image")
        s.add_argument("path", nargs="?" if name == "ls" else None, default="/")
        s.add_argument("--drive", default="C")
        if name == "ls":
            s.add_argument("-r", action="store_true")
        else:
            s.add_argument("--raw", action="store_true")
        if name == "get":
            s.add_argument("dest")
    s = sub.add_parser("mkiso")
    s.add_argument("out")
    s.add_argument("src")
    s = sub.add_parser("raw")
    s.add_argument("image")
    s.add_argument("out")
    s.add_argument("--drive", required=True)
    s.add_argument("--blocks", type=int, default=0)
    a = p.parse_args()
    if a.c == "mkiso":
        return mkiso(a.out, a.src)
    if a.c == "raw":
        return raw_partition(a.image, a.out, a.drive, a.blocks)
    v = Volume(a.image, a.drive)
    try:
        e = v.find(a.path)
        if a.c == "ls":
            if not e[1] & A_DIR:
                die(f"{a.path} is a file")
            items = v.walk(e) if a.r else ((x[0] + ("/" if x[1] & A_DIR else ""), x) for x in v.listdir(e[2]))
            for name, x in items:
                print(f"{x[4]} {x[3]:>9} {name}")
        elif a.c == "cat":
            sys.stdout.buffer.write(v.read(e, a.raw))
        elif a.c == "get":
            strip = lambda n: n if a.raw or not n.upper().endswith(".Z") else n[:-2]
            if not e[1] & A_DIR:
                dest = os.path.join(a.dest, strip(e[0])) if os.path.isdir(a.dest) else a.dest
                open(dest, "wb").write(v.read(e, a.raw))
                return
            n = 0
            for path, x in v.walk(e):
                dest = os.path.join(a.dest, *strip(path).split("/"))
                if x[1] & A_DIR:
                    os.makedirs(dest, exist_ok=True)
                else:
                    os.makedirs(os.path.dirname(dest), exist_ok=True)
                    open(dest, "wb").write(v.read(x, a.raw))
                    n += 1
            print(f"{n} files -> {a.dest}")
    finally:
        v.close()


if __name__ == "__main__":
    main()
