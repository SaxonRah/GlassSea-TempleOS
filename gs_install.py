#!/usr/bin/env python3
"""gs_install.py - install (or remove) GlassSea in the TempleOS VM, hands-free.

  python gs_install.py            install the kernel patch and library, reboot, run the tests
  python gs_install.py --undo     put the stock kernel back, reboot
  python gs_install.py --headless same, without opening a QEMU window if the VM is not running

Nothing needs typing into TempleOS. The script boots (or reboots) the VM to a
clean command prompt, saves a VM snapshot called "before-patch", builds the
patch disc from TempleOS.ISO, runs the installer inside TempleOS, waits for it
to finish, reboots onto the new kernel and runs tests/guest_test.py.

If the new kernel does not boot:   python vm.py snap load before-patch
"""
import argparse, os, random, subprocess, sys, time

ROOT = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, ROOT)
import vm


def tool(name, *args, check=True, quiet=False):
    r = subprocess.run([sys.executable, os.path.join(ROOT, name), *args], capture_output=quiet)
    if check and r.returncode:
        sys.exit(f"gs_install: {name} {' '.join(args)} failed"
                 + (":\n" + r.stderr.decode(errors="replace") if quiet else ""))
    return r


def step(msg):
    print(f"== {msg}", flush=True)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--undo", action="store_true")
    ap.add_argument("--headless", action="store_true")
    ap.add_argument("--timeout", type=int, default=900, help="seconds to wait for the kernel rebuild")
    args = ap.parse_args()
    iso = vm.find_iso() or sys.exit("gs_install: TempleOS.ISO not found next to vm.py")
    boot = ["boot"] + (["--headless"] if args.headless else [])
    script = "GsKUndo" if args.undo else "GsKInst"
    tag = str(random.randrange(1 << 30))
    build = os.path.join(ROOT, "build")

    step("booting TempleOS to a clean command prompt")
    tool("vm.py", *boot)
    if not args.undo:
        step('saving VM snapshot "before-patch"')
        tool("vm.py", "snap", "save", "before-patch")
    step("building the patch disc from TempleOS.ISO")
    tool("kpatch.py", iso, os.path.join(build, "kpatch"), tag)
    tool("redsea.py", "mkiso", os.path.join(build, "kpatch.iso"), os.path.join(build, "kpatch"))
    tool("vm.py", "cd", os.path.join(build, "kpatch.iso"))
    step(f"running {script} in TempleOS (rebuilds the kernel; this can take a few minutes)")
    tool("vm.py", "type", f"DskChg('T');#include \"T:/{script}\";\\n")
    deadline = time.time() + args.timeout
    while True:
        time.sleep(5)
        r = tool("redsea.py", "cat", "vm", "Home/GsKDone.TXT", check=False, quiet=True)
        if r.returncode == 0 and r.stdout.decode(errors="replace").strip() == tag:
            break
        if time.time() > deadline:
            shot = os.path.join(build, "install-timeout.png")
            tool("vm.py", "shot", shot, check=False)
            sys.exit(f"gs_install: {script} did not finish in {args.timeout}s; see {shot}")
    step("rebooting onto the rebuilt kernel")
    tool("vm.py", *boot)
    if args.undo:
        print("Stock kernel restored.")
        return
    step("running the tests")
    r = tool("tests/guest_test.py", "--timeout", "120", check=False, quiet=True)
    out = r.stdout.decode(errors="replace")
    print(out + r.stderr.decode(errors="replace"), end="")
    if r.returncode or "drive: a mounted volume works" not in out:
        sys.exit("gs_install: the patched kernel booted but the tests did not all pass.\n"
                 "To go back:  python vm.py snap load before-patch")
    print("GlassSea is installed. Drive Q: in TempleOS is a GlassSea volume, mounted at every boot.")


if __name__ == "__main__":
    main()
