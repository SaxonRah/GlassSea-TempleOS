#!/usr/bin/env python3
"""Run the HolyC GlassSea code inside the TempleOS VM and check it against the
reference implementation.

Needs a VM with the GlassSea kernel patch sitting at a command prompt
(python vm.py boot). Then:   python tests/guest_test.py
The VM is the one TOS_VM names; build.py and disc_test.py run this for theirs.

Part 1 (read): the guest reads a volume made on the host; every hash, file and
directory it reports must match the host's view.
Part 2 (write): the guest formats and changes volumes on the scratch drive; the
host pulls them out, runs `glasssea.py check` on each, and compares their
contents. The guest also backs one up (GsBackup) and rebuilds the heads of
copies it has wiped them from (GsRecover). For every volume pulled out, in
this part and the next two, the host wipes the head copies too and requires
`glasssea.py recover` to rebuild the same head.
Part 3 (drive): with the kernel patch installed, the guest mounts a volume as
drive R and uses it through ordinary TempleOS commands. Skipped on a stock
kernel.
Part 4 (partition): if the --part drive is a GlassSea partition, the guest
uses it and the host checks the partition itself. It only touches /GsTest
there. Skipped otherwise.
Part 5 (stress, with --stress): limits, many files, several tasks at once, a
volume filled and emptied over and over.

  --tree DIR     also import a host folder (for example the extracted TempleOS
                 source) into the part 1 volume
  --timeout N    seconds to wait for each part (default 300)
  --scratch X    FAT32 drive whose /Home holds result files and test volumes
                 (default C)
  --part X       the GlassSea partition part 4 uses (default D)

On a system installed from the disc with the rescue layout, C is GlassSea and
D is FAT32:   python tests/guest_test.py --scratch D --part C
"""
import argparse, hashlib, os, random, re, shutil, subprocess, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, ROOT)
import glasssea as gs
import vm

FAILS = []
SCRATCH = "C"        # a FAT32 drive with a /Home directory, for result files and test volumes
PART = "D"           # the GlassSea partition for part 4


def tool(name, *args, check=True):
    r = subprocess.run([sys.executable, os.path.join(ROOT, name), *args], capture_output=True)
    if check and r.returncode:
        sys.exit(f"{name} {' '.join(args)} failed:\n{r.stderr.decode(errors='replace')}")
    return r


def text(r):
    return r.stdout.decode("latin-1").replace("\r\n", "\n")


def expect(what, got, want):
    if got != want:
        FAILS.append(what)
        print(f"  FAIL {what}\n    got:  {got!r}\n    want: {want!r}")


def run_guest(script, outfile, run_id, work, timeout):
    """Type an #include into the guest and wait for its result file."""
    cmd = f"DskChg('T');#include \"T:/{script}\";\\n"
    tool("vm.py", "type", cmd)
    got, start, retries, seen = "", time.time(), 2, []
    while time.time() < start + timeout:
        time.sleep(3)
        r = tool("redsea.py", "cat", "vm", f"Home/{outfile}", "--drive", SCRATCH, check=False)
        got = r.stdout.decode("latin-1")
        if r.returncode == 0 and got.rstrip().endswith("DONE") and got.startswith(f"RUN {run_id}\n"):
            return got, time.time() - start
        q = vm.Qmp()                                      # one connection at a time: vm.py needs it too
        quiet = vm.idle(q, seen, 15)                      # a minute: some parts print nothing for a long time
        del q
        if quiet and retries:                             # nothing is running and there is no result:
            retries -= 1                                  # the guest had not seen the new disc yet,
            seen = []                                     # or a key went astray
            tool("vm.py", "type", cmd)
            start = time.time()
    shot = os.path.join(work, "timeout.png")
    tool("vm.py", "shot", shot, check=False)
    sys.exit(f"no result from the guest after {timeout}s; screenshot: {shot}\nlast output:\n{got}")


def pull(name, work):
    """Copy a file out of /Home on the running guest's scratch drive."""
    path = os.path.join(work, name)
    with open(path, "wb") as f:
        f.write(tool("redsea.py", "cat", "--raw", "vm", f"Home/{name}", "--drive", SCRATCH).stdout)
    return path


def healthy(what, vol):
    r = tool("glasssea.py", "check", vol, check=False)
    if r.returncode:
        FAILS.append(what)
        print(f"  FAIL {what}: glasssea.py check\n{text(r)}")
        return
    # And the log alone must say what the head is: take every copy of the
    # head away from a copy of the volume, and "recover" has to rebuild it.
    v = gs.Volume(vol)
    v.f.close()
    copy = vol + ".nohead"
    shutil.copy(vol, copy)
    with open(copy, "r+b") as f:
        for blk in (1, 2, gs.SPARE):
            f.seek(blk * 512)
            f.write(bytes(512))
    r = tool("glasssea.py", "recover", copy, check=False)
    got = gs.Volume(copy) if r.returncode == 0 else None
    if got:
        got.f.close()
    expect(f"{what}: with every copy of the head gone, recover rebuilds it",
           got and (got.root, got.commit, got.policy, "volume is healthy" in text(r)),
           (v.root, v.commit, v.policy, True))
    os.remove(copy)


def cat(vol, path, at="head"):
    r = tool("glasssea.py", "cat", vol, path, "--at", at, check=False)
    return r.stdout if r.returncode == 0 else None


def names(vol, at="head"):
    out = text(tool("glasssea.py", "ls", vol, "-r", "--at", at))
    return [line.split()[-1] for line in out.splitlines()]            # date time size hash name


def part_read(args, run_id, work, vol, files):
    v = gs.Volume(vol)
    want = [f"RUN {run_id}"]
    pat = bytes((i * 7) & 0xFF for i in range(1000))
    for label, data in (("empty", b""), ("abc", b"abc"), ("pat55", pat[:55]), ("pat56", pat[:56]),
                        ("pat64", pat[:64]), ("pat1000", pat)):
        want.append(f"SHA {label} {hashlib.sha256(data).hexdigest()}")
    want.append(f"HEAD {v.seq} {v.tail} {v.root[2].hex()}")
    want.append("NOTES " + "|".join(c["note"] for c in v.commits()))
    for path, e in v.walk(v.root):
        want.append(f"D {path} {e.hash.hex()}" if e.is_dir else f"F {path} {e.size} {e.hash.hex()}")
    for path in ("/Hello.HC", "Sub/Note.TXT", "/Sub/Packed.TXT.Z", "/Empty.TXT"):
        data = files[path.lstrip("/")]
        want.append(f"TEXT {path} {len(data)} [{data.decode()}]")
    v.f.close()
    for name in ("Gs.BIN", "GsBad1.BIN", "GsBad2.BIN", "GsBad3.BIN", "GsSpare.BIN"):   # GsCheck must agree with glasssea.py check
        out = tool("glasssea.py", "check", os.path.join(os.path.dirname(vol), name), check=False).stdout.decode()
        n = re.search(r"(\d+) objects \((\d+) files, (\d+) directories, (\d+) snapshots\), (-?\d+) unreachable", out)
        want.append(f"CHECK {name} {out.count('ERROR:')} " + " ".join(n.groups()))
        if (name in ("Gs.BIN", "GsSpare.BIN")) != (out.count("ERROR:") == 0):
            sys.exit(f"the test's own volume {name} is not as intended:\n{out}")
    want += ["EXE 42", "DONE"]
    got, secs = run_guest("GsTest", "GsOut.TXT", run_id, work, args.timeout)
    if got == "\n".join(want) + "\n":
        print(f"read:  guest and host agree on {len(want)} lines ({secs:.0f}s)")
        return
    FAILS.append("read")
    print("read:  FAIL, guest output differs from the reference implementation")
    got_lines = got.split("\n")
    for line in want:
        if line not in got_lines:
            print("  missing:   ", line)
    for line in got_lines:
        if line and line not in want:
            print("  unexpected:", line)


def part_write(args, run_id, work):
    got, secs = run_guest("GsWTest", "GsWOut.TXT", run_id, work, args.timeout)
    lines = got.split("\n")
    fact = {l.split(" ", 1)[0]: l.split(" ", 1)[1] for l in lines if " " in l}
    before = len(FAILS)
    big = bytes((i * 13) & 0xFF for i in range(70000))
    para = b"GlassSea is a sea of glass. " * 200

    w = pull("GsW.BIN.C", work)                           # formatted and written entirely by the guest
    healthy("guest-made volume", w)
    v = gs.Volume(w)
    expect("W head", fact.get("W"), f"{v.seq} {v.tail} {v.root[2].hex()}")
    expect("W snapshots", [c["name"] for c in v.commits()], ["", "", "two", "one"])
    expect("W snapshot notes", [c["note"] for c in v.commits()], ["", "", "why two: Sub2 and New", ""])
    expect("W policy", v.policy, 0)
    v.f.close()
    expect("W files at head", names(w), ["A.TXT", "Dir/", "Dir/Big.BIN", "Dir/Sub/", "Dir/Sub/B.HC",
                                         "Dir/Text.TXT.Z", "Z.TXT"])
    expect("W files at two", names(w, "two"), ["A.TXT", "Dir/", "Dir/Big.BIN", "Dir/Sub/", "Dir/Sub2/",
                                               "Dir/Sub2/C.TXT", "Dir/Text.TXT.Z", "New/", "New/Empty/"])
    expect("A.TXT", cat(w, "A.TXT"), b"alpha")
    expect("A.TXT at two", cat(w, "A.TXT", "two"), b"beta")
    expect("B.HC", cat(w, "Dir/Sub/B.HC"), b"I64 gs_w_probe=7;\n")
    expect("Big.BIN", cat(w, "Dir/Big.BIN") == big, True)
    expect("Text.TXT.Z (compressed by the guest)", cat(w, "Dir/Text.TXT.Z") == para, True)
    expect("Z.TXT", cat(w, "Z.TXT"), b"post")
    expect("P.TXT in the first automatic snapshot", cat(w, "P.TXT", "~1"), b"p")
    expect("Q.TXT in the second automatic snapshot", cat(w, "Q.TXT", "~0"), b"q")
    guest_diff = lines[lines.index("DIFF") + 1:lines.index("ENDDIFF")] if "DIFF" in lines and "ENDDIFF" in lines else None
    expect("diff one..two", guest_diff, text(tool("glasssea.py", "diff", w, "one", "two")).splitlines())
    expect("unchanged write is a no-op", fact.get("NOOP"), "1")
    expect("rollback", fact.get("AFTERROLLBACK"), "[alpha]")
    expect("deleting a missing file fails", fact.get("DELMISSING"), "0")
    expect("guest reads back its own .Z file", fact.get("ZREAD"), f"{len(para)} {hashlib.sha256(para).hexdigest()}")
    expect("read-only volume refuses writes", fact.get("READONLY"), "0")

    b = pull("GsB.BIN.C", work)                           # 43 changes made in one batch
    healthy("batched volume", b)
    v = gs.Volume(b)
    expect("B head", fact.get("B"), f"{v.seq} {v.tail} {v.root[2].hex()}")
    expect("batch: one head write", v.seq, 2)
    v.f.close()
    expect("batch: changes visible before GsEnd, nothing on disk yet", fact.get("PENDING"), "1 0 1")
    expect("batch: GsEnd", fact.get("BATCH"), "1")
    expect("batch: files", names(b), ["D/", "D/E/", "D/E/X.TXT"] + [f"D/F{i:02d}.TXT" for i in range(40) if i != 5] + ["M/"])
    expect("batch: a file", cat(b, "D/F17.TXT"), b"/D/F17.TXT")
    out = text(tool("glasssea.py", "check", b, check=False)).split("\n")[0]
    # the first empty root plus D/E, D, M and the new root; the deleted file's data is the second orphan
    expect("batch: each directory written once", out, "46 objects (41 files, 5 directories, 0 snapshots), 2 unreachable")

    c = pull("GsC.BIN.C", work)                           # compacted many times, log gone round the end
    healthy("compacted volume", c)
    v = gs.Volume(c)
    expect("C head", fact.get("C"), f"{v.seq} {v.tail} {v.root[2].hex()}")
    expect("compact: kept snapshots", [x["name"] for x in v.commits()], ["b"])
    expect("compact: the snapshot's note came through", [x["note"] for x in v.commits()],
           ["kept through every compaction"])
    v.f.close()
    expect("compact: reclaimed more than two thirds", fact.get("COMPACT"), "1 1")
    expect("compact: the log went round the end of the volume", fact.get("WRAPPED"), "1 1")
    churn = bytearray((i * 13) & 0xFF for i in range(70000))
    churn[0], churn[1] = 109, 9
    expect("compact: files", names(c), ["Dir/", "Dir/Churn.BIN", "Dir/Other.BIN", "Keep.TXT"])
    expect("compact: newest contents", cat(c, "Dir/Churn.BIN") == bytes(churn), True)
    expect("compact: older file", cat(c, "Keep.TXT"), b"keep")
    expect("compact: nothing unreachable left", " 0 unreachable" in text(tool("glasssea.py", "check", c, check=False)), True)

    f = pull("GsF.BIN.C", work)                           # too small for the big file
    healthy("full volume", f)
    v = gs.Volume(f)
    expect("F head", fact.get("F"), f"{v.seq} {v.tail} {v.root[2].hex()}")
    v.f.close()
    expect("full: big write refused, small one accepted", fact.get("FULL"), "0 1")
    expect("full: files", names(f), ["Small.TXT"])

    h = pull("GsH.BIN.C", work)                           # made by the host, then changed by the guest
    healthy("host-made volume after guest writes", h)
    v = gs.Volume(h)
    expect("H head", fact.get("H"), f"{v.seq} {v.tail} {v.root[2].hex()}")
    expect("H snapshots", [c["name"] for c in v.commits()], ["guest", "second", "first"])
    v.f.close()
    expect("Guest.TXT", cat(h, "Guest.TXT"), b"from guest")
    expect("Hello.HC still there", cat(h, "Hello.HC"), b"I64 gs_exe_probe=6*7;\n")
    expect("no guest file in the earlier snapshot", cat(h, "Guest.TXT", "second"), None)
    expect("GsBackup: onto an empty volume; again, writing nothing; refused onto a volume that is something else; "
           "from the copy onto another empty volume", fact.get("BACKUP"), "1 1 0 1")
    expect("GsRepair: a file's contents, a directory and a lost header put back from the backup, none lost, "
           "and GsCheck finds damage before and none after", fact.get("REPAIR"), "0 3 10")
    v = gs.Volume(h)
    v.f.close()
    for name, what in (("GsK.BIN.C", "the backup"), ("GsK2.BIN.C", "the backup's backup")):
        k = pull(name, work)
        healthy(what, k)
        kv = gs.Volume(k)
        expect(f"{what} has the same files and the same snapshots, by hash", (kv.root[1:], kv.commit[1:]),
               (v.root[1:], v.commit[1:]))
        expect(f"{what}: snapshots", [c["name"] for c in kv.commits()], ["guest", "second", "first"])
        kv.f.close()
    expect("GsRecover rebuilds the head it was robbed of: a volume rolled back and written to; one compacted with its "
           "log gone round the end; one made on the host; a backup; and one with its boot block gone too",
           fact.get("RECOVER"), "1 1 1 1 1")
    lost = pull("GsR.BIN.C", work)                        # the last of those, as the guest left it
    expect("the volume GsRecover rebuilt passes glasssea.py check", tool("glasssea.py", "check", lost, check=False).returncode, 0)
    r = tool("glasssea.py", "backup", h, k, check=False)                # the host tool agrees there is nothing to add
    expect("glasssea.py backup onto the guest's copy", "already up to date" in text(r), True)
    if len(FAILS) == before:
        print(f"write: the volumes the guest wrote, backed up and recovered pass check and match expectations ({secs:.0f}s)")


def part_drive(args, run_id, work):
    got, secs = run_guest("GsDTest", "GsDOut.TXT", run_id, work, args.timeout)
    lines = got.split("\n")
    if "NOPATCH" in lines:
        print("drive: skipped, this kernel does not have the GlassSea patch (see README)")
        return
    fact = {l.split(" ", 1)[0]: l.split(" ", 1)[1] for l in lines if " " in l}
    before = len(FAILS)
    big = bytes((i * 13) & 0xFF for i in range(70000))
    para = b"GlassSea is a sea of glass. " * 200
    d = pull("GsD.BIN.C", work)
    healthy("volume used as a drive", d)
    expect("mounted as R", fact.get("MOUNT"), "R")
    expect("CopyTree as one batch: head untouched until GsEnd, then written", fact.get("BATCH"), "1 1")
    expect("files at the snapshot", names(d, "drive"),
           ["L.TXT", "Tree/", "Tree/Hello.HC", "Tree/Sub/", "Tree/Sub/Deep/", "Tree/Sub/Deep/Big.BIN",
            "Tree/Sub/Note.TXT", "Tree/Text.TXT", "Z.TXT.Z"])
    expect("files at head", names(d), ["DB.BIN", "L.TXT", "Seq.BIN", "Tree/", "Tree/Hello.HC", "Tree/Sub/", "Tree/Text.TXT",
                                       "X.TXT", "Z.TXT.Z"])
    expect("CopyTree: Big.BIN", cat(d, "Tree/Sub/Deep/Big.BIN", "drive") == big, True)
    expect("CopyTree: Note.TXT", cat(d, "Tree/Sub/Note.TXT", "drive"), b"plain text file")
    expect("FileWrite of a .Z file", cat(d, "Z.TXT.Z") == para, True)
    expect("FileRead of a .Z file", fact.get("ZREAD"), f"{len(para)} {hashlib.sha256(para).hexdigest()}")
    expect("FileFind", fact.get("FIND"), "1 0")
    expect("running a HolyC file from the drive", fact.get("EXE"), "33")
    expect("FilesFind after deleting", fact.get("COUNT"), "4")
    expect("block reads work", fact.get("CFILE"), "1")
    expect("FOpen for writing: a file of a given size; a block changed, on the disk only after FClose; read back "
           "block by block; a file that grows; a file never closed is never written", fact.get("CFILEW"), "1 2 3 2 1")
    expect("the file changed one block at a time", cat(d, "DB.BIN") == bytes(1536) + b"q" * 512 + bytes(3072), True)
    expect("the file written block after block", cat(d, "Seq.BIN"), b"a" * 512 + b"b" * 512 + b"c" * 512)
    expect(".snap: a file found by snapshot directory, by reference, and not in a snapshot that is not there",
           fact.get("SNAPFIND"), "1 1 0")
    expect(".snap: FileRead, Cd and a relative FileFind inside a snapshot", fact.get("SNAPREAD"),
           "1 1 1 /.snap/drive/Tree")
    expect(".snap: FileWrite, DirMk and Del are refused", fact.get("SNAPWRITE"), "0 0 0")
    listing = (fact.get("SNAPLIST") or "").split()
    expect(".snap is not listed in the root", listing[:1], ["0"])
    dup = [n for n in listing[1:] if n.startswith("after_del~")]
    expect(".snap lists one directory per snapshot, a repeated name told apart by hash",
           (sorted(set(listing[1:]) - set(dup)), len(dup), len(dup[0]) if dup else 0),
           (["after_del", "drive"], 1, len("after_del~") + 4))
    expect("GsDiffFile: changed lines, and an unchanged file", fact.get("DIFFFILE"), "3 0 -2 b|+2 B|+5 e|")
    def host_hist(path):
        r = tool("glasssea.py", "hist", d, path, check=False)
        return [l[0] + " " + l[22:] for l in r.stdout.decode().splitlines()]
    want = "|".join(host_hist("L.TXT") + [""]) + "; " + "|".join(host_hist("Tree/Sub/Note.TXT") + [""]) + "; "
    expect("GsHist agrees with glasssea.py hist", (fact.get("HIST") or "").rstrip(), f"2 2 0 {want}".rstrip())
    expect("glasssea.py hist itself", (host_hist("L.TXT"), host_hist("Tree/Sub/Note.TXT")),
           (["M head", "A drive"], ["D after del", "A drive"]))
    expect("a snapshot directory name works as a reference; GsBrowse and GsBrowseChg count right",
           fact.get("BROWSE"), "3 3 3")
    back = tool("redsea.py", "cat", "vm", "Home/GsBack.HC", "--drive", SCRATCH, check=False)
    expect("Copy from the drive back to C:", back.stdout, b"I64 gs_d_probe=11*3;\n")
    if len(FAILS) == before:
        print(f"drive: a mounted volume works with CopyTree, Copy, Del, FileRead, FileWrite and ExeFile ({secs:.0f}s)")


def part_stress(args, run_id, work):
    got, secs = run_guest("GsSTest", "GsXOut.TXT", run_id, work, max(args.timeout, 900))
    lines = got.split("\n")
    if "NOPATCH" in lines:
        print("stress: skipped, this kernel does not have the GlassSea patch")
        return
    fact = {l.split(" ", 1)[0]: l.split(" ", 1)[1] for l in lines if " " in l}
    before = len(FAILS)
    expect("a 37-character name is written, found and read", fact.get("NAME37"), "1 1 1")
    expect("a 38-character name is refused", fact.get("NAME38"), "0")
    expect("files of 0, 1, 511, 512, 513, 1024, 65536 and 65537 bytes read back the same", fact.get("SIZES"), "8")
    expect("a name can be a file, then a directory, then a file", fact.get("KINDS"), "1 1 1 1")
    expect("a file is not written over a directory, nor a directory made over a file",
           fact.get("CLOBBER"), "0 1 0 1")
    expect("nothing can be put below a file", fact.get("UNDERFILE"), "0 0 1")
    many = (fact.get("MANY") or "0 0 0").split()
    expect("1500 files in one directory, 60 of them rewritten singly", many[:2], ["1500", "215"])
    expect("a directory 17 levels down", (fact.get("DEEP") or "").split()[:1], ["1"])
    expect("a 6 MB file reads back the same", fact.get("BIG"), "1")
    expect("four tasks writing 40 files each while snapshots are taken: all 160 right, none refused",
           fact.get("CONC"), "160 0 1")
    snaps = (fact.get("SNAPS") or "0 0 0 0").split()
    expect("300 snapshots of one file: newest and oldest read through /.snap, history has all 300",
           snaps[:3], ["1", "1", "300"])
    expect("a report with a size limit stays inside it and says it left lines out", fact.get("DIFFCUT"), "1 1")
    expect("GsCheck of the stressed volume", fact.get("CHECK"), "0")
    full = (fact.get("FULL") or "0 0 9 0").split()
    expect("a 3 MB volume filled eight times: writes refused when full, compaction succeeds every time, "
           "GsCheck clean every time", (int(full[0]) >= 8, full[1], full[2], full[3]), (True, "8", "0", "1"))
    d = pull("GsX.BIN.C", work)
    healthy("stressed volume", d)
    healthy("the volume that was filled and emptied", pull("GsS2.BIN.C", work))
    pattern = bytes(((i * 31 + (i >> 11)) & 0xFF) for i in range(0x600000))
    r = tool("glasssea.py", "cat", d, "Big.BIN", check=False)
    expect("the 6 MB file, read on the host", hashlib.sha256(r.stdout).hexdigest(), hashlib.sha256(pattern).hexdigest())
    r = tool("glasssea.py", "ls", d, "Many", check=False)
    expect("the 1500 files, listed on the host", len(r.stdout.decode().splitlines()), 1500)
    if len(FAILS) == before:
        print(f"stress: limits, sizes, 1500 files, 4 tasks at once, 300 snapshots, a volume filled 8 times "
              f"({secs:.0f}s; 1500 files took {many[2]}s, 300 snapshots {snaps[3]}s)")


def part_partition(args, run_id, work):
    got, secs = run_guest("GsPTest", "GsPOut.TXT", run_id, work, args.timeout)
    lines = got.split("\n")
    if "NOPART" in lines:
        print(f"partition: skipped, drive {PART} is not a GlassSea partition")
        return
    fact = {l.split(" ", 1)[0]: l.split(" ", 1)[1] for l in lines if " " in l}
    before = len(FAILS)
    big = bytes((i * 13) & 0xFF for i in range(70000))
    para = b"GlassSea is a sea of glass. " * 200
    seq, tail, root = (fact.get("P") or "0 0 -").split()
    d = os.path.join(work, "partD.gs")                    # just the part of the partition in use
    tool("redsea.py", "raw", "vm", d, "--drive", PART, "--blocks", tail)
    healthy("partition volume", d)
    v = gs.Volume(d)
    expect("P head", (str(v.seq), str(v.tail), v.root[2].hex()), (seq, tail, root))
    expect("snapshot taken on the partition", f"ptest {run_id}" in [c["name"] for c in v.commits()], True)
    v.f.close()
    expect("it is a hard disk partition", fact.get("PART"), "1")
    expect("files", [n for n in names(d) if n.startswith("GsTest/")],
           ["GsTest/", "GsTest/Hello.HC", "GsTest/Sub/", "GsTest/Sub/Deep/", "GsTest/Sub/Deep/Big.BIN", "GsTest/Sub/Note.TXT",
            "GsTest/Text.TXT", "GsTest/Z.TXT.Z"])
    expect("Big.BIN", cat(d, "GsTest/Sub/Deep/Big.BIN") == big, True)
    expect("FileWrite of a .Z file", cat(d, "GsTest/Z.TXT.Z") == para, True)
    expect("FileRead of a .Z file", fact.get("ZREAD"), f"{len(para)} {hashlib.sha256(para).hexdigest()}")
    expect("block read of a file on the partition", fact.get("CFILE"), "1")
    expect("running a HolyC file from the partition", fact.get("EXE"), "33")
    if len(FAILS) == before:
        print(f"partition: drive {PART} works as a GlassSea partition and passes check ({secs:.0f}s)")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--tree")
    ap.add_argument("--timeout", type=int, default=300)
    ap.add_argument("--stress", action="store_true", help="also run part 5, which takes a few minutes")
    ap.add_argument("--scratch", default="C", help="FAT32 drive with a /Home directory for results (default C)")
    ap.add_argument("--part", default="D", help="GlassSea partition for part 4 (default D)")
    args = ap.parse_args()
    global SCRATCH, PART
    SCRATCH, PART = args.scratch.upper(), args.part.upper()
    run_id = random.randrange(1, 1 << 30)
    work = tempfile.mkdtemp(prefix="gstest")
    src, disc = os.path.join(work, "src"), os.path.join(work, "disc")
    os.makedirs(os.path.join(src, "Sub", "Deep"))
    os.makedirs(disc)
    files = {"Hello.HC": b"I64 gs_exe_probe=6*7;\n", "Empty.TXT": b"", "Sub/Note.TXT": b"plain text file",
             "Sub/Packed.TXT.Z": b"stored in a .Z wrapper",
             "Sub/Deep/Big.BIN": random.Random(1).randbytes(70000)}
    for rel, data in files.items():
        with open(os.path.join(src, *rel.split("/")), "wb") as f:
            f.write(data)
    vol = os.path.join(disc, "Gs.BIN")
    size = 1 << 20
    if args.tree:
        size += 2 * sum(os.path.getsize(os.path.join(d, f)) + 2048 for d, _, fs in os.walk(args.tree) for f in fs)
    tool("glasssea.py", "mkfs", vol, "--size", str(size))
    tool("glasssea.py", "put", vol, os.path.join(src, "Hello.HC"), "Old.HC")
    tool("glasssea.py", "snap", vol, "first")
    tool("glasssea.py", "rm", vol, "Old.HC")
    tool("glasssea.py", "put", vol, src, "/")
    if args.tree:
        tool("glasssea.py", "put", vol, args.tree, "Tree")
    tool("glasssea.py", "snap", vol, "second", "--note", "made on the host: the whole test tree")

    v = gs.Volume(vol)                                    # damaged copies, for GsCheck
    big, note, sub = (v.lookup(v.root, p).addr for p in ("Sub/Deep/Big.BIN", "Sub/Note.TXT", "Sub"))
    v.f.close()
    for name, at, count in (("GsBad1.BIN", (big + 3) * 512 + 100, 3),     # a file's contents
                            ("GsBad2.BIN", note * 512, 512),              # an object's header
                            ("GsBad3.BIN", (sub + 1) * 512 + 64, 1)):     # a pointer in a directory
        shutil.copy(vol, os.path.join(disc, name))
        with open(os.path.join(disc, name), "r+b") as f:
            f.seek(at)
            old = f.read(count)
            f.seek(at)
            f.write(bytes(b ^ 0xA5 for b in old))

    shutil.copy(vol, os.path.join(disc, "GsSpare.BIN"))   # both head slots gone: the spare copy is used
    with open(os.path.join(disc, "GsSpare.BIN"), "r+b") as f:
        f.seek(512)
        f.write(os.urandom(1024))

    tree = os.path.join(disc, "Tree")                     # copied onto the GlassSea drive by part 3
    os.makedirs(os.path.join(tree, "Sub", "Deep"))
    for rel, data in {"Hello.HC": b"I64 gs_d_probe=11*3;\n", "Text.TXT": b"GlassSea is a sea of glass. " * 20,
                      "Sub/Note.TXT": b"plain text file",
                      "Sub/Deep/Big.BIN": bytes((i * 13) & 0xFF for i in range(70000))}.items():
        with open(os.path.join(tree, *rel.split("/")), "wb") as f:
            f.write(data)
    for n in ("Sha256.HC", "GlassSea.HC", "GsBootHD.HC", "GsDrv.HC", "GsBrowse.HC", "GsRecover.HC", "GsRepair.HC"):
        shutil.copy(os.path.join(ROOT, "GlassSea", n), disc)
    for n in ("GsTLoad.HC", "GsTFlush.HC", "GsTest.HC", "GsWTest.HC", "GsDTest.HC", "GsPTest.HC", "GsSTest.HC"):
        shutil.copy(os.path.join(ROOT, "tests", "guest", n), disc)
    with open(os.path.join(disc, "RunId.HC"), "w") as f:
        f.write(f"#define GS_RUN_ID {run_id}\n#define GS_SCRATCH \"{SCRATCH}:/Home\"\n#define GS_SLET '{SCRATCH}'\n"
                "#include \"T:/GsTFlush\"\n"
                f"#define GS_PART '{PART}'\n#define GS_PDIR \"{PART}:/GsTest\"\n")
    iso = os.path.join(work, "gstest.iso")
    tool("redsea.py", "mkiso", iso, disc)
    tool("vm.py", "cd", iso)

    part_read(args, run_id, work, vol, files)
    part_write(args, run_id, work)
    part_drive(args, run_id, work)
    part_partition(args, run_id, work)
    if args.stress:
        part_stress(args, run_id, work)
    if FAILS:
        print(f"FAIL ({len(FAILS)} problem(s)); files kept in {work}")
        sys.exit(1)
    print("PASS")
    shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
