#!/usr/bin/env python3
"""gs_partition.py - turn the VM's D: partition into a GlassSea volume, hands-free.

  python gs_partition.py           move the main volume (drive Q) onto D:
  python gs_partition.py --fresh   make D: an empty GlassSea volume instead
  python gs_partition.py --headless / --skip-install

EVERYTHING ON D: IS ERASED. A VM snapshot called "before-partition" is saved
first; to go back:   python vm.py snap load before-partition

Steps: run gs_install.py (the kernel patch this needs is newer than the first
one), save the snapshot, convert D: inside TempleOS, reboot to show the
partition is picked up at boot, and run the tests.

By default the volume behind drive Q (C:/GlassSea/Main.BIN.C) is copied onto
the partition block for block. Its files, snapshots and hashes arrive
unchanged, which the script checks. Q itself is left as it is.
"""
import argparse, os, random, subprocess, sys, time

ROOT = os.path.dirname(os.path.abspath(__file__))


def tool(name, *args, check=True, quiet=False):
    r = subprocess.run([sys.executable, os.path.join(ROOT, name), *args], capture_output=quiet)
    if check and r.returncode:
        sys.exit(f"gs_partition: {name} {' '.join(args)} failed"
                 + (":\n" + r.stderr.decode(errors="replace") if quiet else ""))
    return r


def step(msg):
    print(f"== {msg}", flush=True)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--fresh", action="store_true")
    ap.add_argument("--headless", action="store_true")
    ap.add_argument("--skip-install", action="store_true")
    ap.add_argument("--timeout", type=int, default=900)
    args = ap.parse_args()
    head = ["--headless"] if args.headless else []
    if not args.skip_install:
        step("installing the current kernel patch and library (gs_install.py)")
        tool("gs_install.py", *head)
    else:
        tool("vm.py", "boot", *head)
    step('saving VM snapshot "before-partition"')
    tool("vm.py", "snap", "save", "before-partition")
    tag = str(random.randrange(1 << 30))
    done = f'FileWrite("C:/Home/GsKDone.TXT","{tag}",{len(tag)});'
    if args.fresh:
        step("erasing D: and formatting it as GlassSea")
        code = f"if (GsFmtDrv('D',FALSE)) {done}"
    else:
        step("moving the main volume (drive Q) onto D:")
        code = (f"if (GsClone(\"C:/GlassSea/Main.BIN.C\",'D',FALSE) && "
                f"!MemCmp(GsVol('D')->root.hash,GsVol('Q')->root.hash,32)) {done}")
    tool("vm.py", "type", code + "\\n")
    deadline = time.time() + args.timeout
    while True:
        time.sleep(3)
        r = tool("redsea.py", "cat", "vm", "Home/GsKDone.TXT", check=False, quiet=True)
        if r.returncode == 0 and r.stdout.decode(errors="replace").strip() == tag:
            break
        if time.time() > deadline:
            shot = os.path.join(ROOT, "build", "partition-timeout.png")
            os.makedirs(os.path.dirname(shot), exist_ok=True)
            tool("vm.py", "shot", shot, check=False)
            sys.exit(f"gs_partition: TempleOS did not report success in {args.timeout}s; see {shot}\n"
                     "To go back:  python vm.py snap load before-partition")
    if not args.fresh:
        print("   the partition's root hash equals drive Q's: everything arrived unchanged")
    step("rebooting to check the partition is picked up at boot")
    tool("vm.py", "boot", *head)
    step("running the tests")
    r = tool("tests/guest_test.py", "--timeout", "120", check=False, quiet=True)
    out = r.stdout.decode(errors="replace")
    print(out + r.stderr.decode(errors="replace"), end="")
    if r.returncode or "partition: drive D works" not in out:
        sys.exit("gs_partition: the tests did not all pass.\n"
                 "To go back:  python vm.py snap load before-partition")
    print("Drive D: is now a GlassSea partition, attached at every boot.")


if __name__ == "__main__":
    main()
