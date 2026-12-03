#!/usr/bin/env python3
"""Run the HolyC GlassSea code inside the TempleOS VM and compare what it sees
with what the reference implementation sees.

Needs the VM running and sitting at a command prompt (vm.py start, press 1,
answer the tour question). Then:   python tests/guest_test.py

  --tree DIR     also import a host folder (for example the extracted TempleOS
                 source) so the guest verifies a realistically sized volume
  --timeout N    seconds to wait for the guest (default 300)
"""
import argparse, hashlib, os, random, shutil, subprocess, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, ROOT)
import glasssea as gs
import redsea


def tool(name, *args, check=True):
    r = subprocess.run([sys.executable, os.path.join(ROOT, name), *args], capture_output=True)
    if check and r.returncode:
        sys.exit(f"{name} {' '.join(args)} failed:\n{r.stderr.decode(errors='replace')}")
    return r


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--tree")
    ap.add_argument("--timeout", type=int, default=300)
    args = ap.parse_args()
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
    tool("glasssea.py", "snap", vol, "second")

    v = gs.Volume(vol)
    expect = [f"RUN {run_id}"]
    pat = bytes((i * 7) & 0xFF for i in range(1000))
    for label, data in (("empty", b""), ("abc", b"abc"), ("pat55", pat[:55]), ("pat56", pat[:56]),
                        ("pat64", pat[:64]), ("pat1000", pat)):
        expect.append(f"SHA {label} {hashlib.sha256(data).hexdigest()}")
    expect.append(f"HEAD {v.seq} {v.tail} {v.root[2].hex()}")
    for path, e in v.walk(v.root):
        expect.append(f"D {path} {e.hash.hex()}" if e.is_dir else f"F {path} {e.size} {e.hash.hex()}")
    for path in ("/Hello.HC", "Sub/Note.TXT", "/Sub/Packed.TXT.Z", "/Empty.TXT"):
        data = files[path.lstrip("/")]
        expect.append(f"TEXT {path} {len(data)} [{data.decode()}]")
    expect += ["EXE 42", "DONE"]
    v.f.close()

    for n in ("Sha256.HC", "GlassSea.HC"):
        shutil.copy(os.path.join(ROOT, "GlassSea", n), disc)
    shutil.copy(os.path.join(ROOT, "tests", "guest", "GsTest.HC"), disc)
    with open(os.path.join(disc, "RunId.HC"), "w") as f:
        f.write(f"#define GS_RUN_ID {run_id}\n")
    iso = os.path.join(work, "gstest.iso")
    tool("redsea.py", "mkiso", iso, disc)
    tool("vm.py", "cd", iso)
    tool("vm.py", "type", "DskChg('T');#include \"T:/GsTest\";\\n")

    got, start = "", time.time()
    deadline = start + args.timeout
    while time.time() < deadline:
        time.sleep(3)
        r = tool("redsea.py", "cat", "vm", "Home/GsOut.TXT", check=False)
        got = r.stdout.decode("latin-1")
        if r.returncode == 0 and got.startswith(f"RUN {run_id}\n") and got.rstrip().endswith("DONE"):
            break
    else:
        shot = os.path.join(work, "timeout.png")
        tool("vm.py", "shot", shot, check=False)
        sys.exit(f"no result from the guest after {args.timeout}s; screenshot: {shot}\nlast output:\n{got}")

    got_lines = got.split("\n")
    text = "\n".join(expect) + "\n"
    if got == text:
        print(f"PASS: guest and host agree on {len(expect)} lines ({time.time() - start:.0f}s)")
        shutil.rmtree(work, ignore_errors=True)
        return
    print("FAIL: guest output differs from the reference implementation")
    for line in expect:
        if line not in got_lines:
            print("  missing:   ", line)
    for line in got_lines:
        if line and line not in expect:
            print("  unexpected:", line)
    print("kept:", work)
    sys.exit(1)


if __name__ == "__main__":
    main()
