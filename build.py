#!/usr/bin/env python3
"""build.py - build the GlassSea TempleOS disc from TempleOS.ISO, hands-free.

  python build.py              build build/TempleOS-GlassSea.ISO, then test it
  python build.py --no-test    build only
  python build.py --quick      test one install only, without the recovery tests
  python build.py --fresh      start again from a blank build VM
  python build.py --headless   no QEMU windows

Needs Python 3, QEMU, and TempleOS.ISO (the stock V5.03 disc) next to this
file. Nothing has to be typed into TempleOS at any point.

  1. Build VM. The first time, stock TempleOS is installed from TempleOS.ISO
     into a VM of its own (vms/build/). Later runs reuse it.
  2. Kernel patch. kpatch.py makes patched copies of the kernel sources; they
     and the GlassSea library go into the build VM, which rebuilds its kernel
     and reboots onto it.
  3. Disc. The build VM writes the disc itself, the way TempleOS's own
     DoDistro does: compile a CD kernel, gather the tree, write a RedSea ISO.
     Then it is stopped at random moments in the middle of writing to a
     GlassSea volume, and what is on the disk is checked each time
     (tests/torture_test.py).
  4. Test (tests/disc_test.py). A second VM with a blank disk (vms/test/)
     installs from the new disc, and the installed system is tested,
     including breaking its start-up files and its kernel and checking that
     it recovers. Both disk layouts are installed.

See docs/BUILDING.md.
"""
import argparse, os, random, subprocess, sys, time

ROOT = os.path.dirname(os.path.abspath(__file__))
BUILD = os.path.join(ROOT, "build")
DISC = os.path.join(BUILD, "TempleOS-GlassSea.ISO")
os.environ["TOS_VM"] = "build"
sys.path.insert(0, ROOT)
import vm

MARK = "Home/GsBuild.TXT"            # on the build VM's C:, which is FAT32


def tool(name, *args, check=True, quiet=False):
    r = subprocess.run([sys.executable, os.path.join(ROOT, name), *args], capture_output=quiet)
    if check and r.returncode:
        sys.exit(f"build: {name} {' '.join(args)} failed"
                 + (":\n" + r.stderr.decode(errors="replace") if quiet else ""))
    return r


def step(msg):
    print(f"== {msg}", flush=True)


def fail(msg, shot_name):
    shot = os.path.join(BUILD, shot_name)
    tool("vm.py", "shot", shot, check=False, quiet=True)
    sys.exit(f"build: {msg}\n(screenshot of the build VM: {shot})")


def wait_marker(tag, what, timeout, name=MARK):
    deadline = time.time() + timeout
    while True:
        r = tool("redsea.py", "cat", "vm", name, check=False, quiet=True)
        if r.returncode == 0 and r.stdout.decode(errors="replace").strip() == tag:
            return
        if time.time() > deadline:
            fail(f"{what} did not finish in {timeout}s", "build-timeout.png")
        time.sleep(5)


def guest(code, what, timeout):
    """Type HolyC into the build VM. @DONE@ in it writes a marker; wait for that."""
    tag = str(random.randrange(1 << 30))
    tool("vm.py", "type", code.replace("@DONE@", f'FileWrite("C:/{MARK}","{tag}",{len(tag)});') + "\\n")
    wait_marker(tag, what, timeout)


def stock_install(head):
    """Install stock TempleOS into the build VM, answering its installer's questions."""
    if vm.running():
        tool("vm.py", "stop")
        time.sleep(2)
    tool("vm.py", "install", "--force", *head)
    q = vm.Qmp()
    if not vm.wait_graphics(q):
        fail("TempleOS.ISO did not boot", "stock-install.png")
    started = time.time()
    vm.settle(q, 3, 600)
    time.sleep(max(0, 20 - (time.time() - started)))      # TempleOS resets the keyboard early on
    vm.press(q, "y", '"Install onto hard drive (y or n)?"')
    vm.settle(q, 2, 120)
    vm.press(q, "y", '"Are you installing inside VMware, QEMU, VirtualBox or similar?"')
    vm.settle(q, 2, 120)
    vm.press(q, "spc", '"Press a key"')
    del q
    deadline = time.time() + 1800                         # the boot menu's files are its last step
    while tool("redsea.py", "cat", "--raw", "vm", "0000Boot/BootMHD2.BIN.C", check=False, quiet=True).returncode:
        if time.time() > deadline:
            fail("the TempleOS installer did not finish", "stock-install.png")
        time.sleep(10)
    time.sleep(5)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--headless", action="store_true")
    ap.add_argument("--no-test", action="store_true")
    ap.add_argument("--quick", action="store_true")
    ap.add_argument("--fresh", action="store_true")
    args = ap.parse_args()
    head = ["--headless"] if args.headless else []
    stock = vm.stock_iso() or sys.exit("build: put TempleOS.ISO (TempleOS V5.03) next to build.py")
    os.environ["TOS_ISO"] = stock
    os.makedirs(BUILD, exist_ok=True)

    if args.fresh or not os.path.exists(vm.DISK):
        step("1/4 installing stock TempleOS into the build VM (a few minutes, once)")
        stock_install(head)
    else:
        step("1/4 using the build VM in vms/build (--fresh starts it again from TempleOS.ISO)")
    tool("vm.py", "boot", *head)

    step("2/4 patching the kernel and installing the GlassSea library in the build VM")
    patch = os.path.join(BUILD, "kpatch")
    tag = str(random.randrange(1 << 30))
    tool("kpatch.py", stock, patch, tag, quiet=True)
    tool("redsea.py", "mkiso", patch + ".iso", patch, quiet=True)
    tool("vm.py", "cd", patch + ".iso")
    tool("vm.py", "type", "DskChg('T');#include \"T:/GsKInst\";\\n")
    wait_marker(tag, "rebuilding the kernel", 900, "Home/GsKDone.TXT")
    tool("vm.py", "boot", *head)
    r = tool("tests/guest_test.py", "--timeout", "180", *([] if args.quick else ["--stress"]),
             check=False, quiet=True)
    out = r.stdout.decode(errors="replace")
    print("".join("   " + l + "\n" for l in out.splitlines()), end="")
    if r.returncode or "drive: a mounted volume works" not in out:
        sys.exit("build: the patched kernel booted but the tests did not all pass:\n"
                 + r.stderr.decode(errors="replace"))

    step("3/4 writing the disc inside TempleOS")
    guest('#include "C:/GlassSea/GsDistro";\\nif (GsDistro("C:/Tmp/GlassSea.ISO.C")) @DONE@',
          "writing the disc", 1200)
    with open(DISC, "wb") as f:
        f.write(tool("redsea.py", "cat", "--raw", "vm", "Tmp/GlassSea.ISO.C", quiet=True).stdout)
    print(f"   {DISC}: {os.path.getsize(DISC) / 1e6:.1f} MB")
    if not args.no_test and not args.quick:
        print("   stopping TempleOS at 40 random moments while it writes, and checking the disk each time")
        r = tool("tests/torture_test.py", "--vm", "build", "--stops", "40", "--mb", "4", check=False, quiet=True)
        print("".join("   " + l + "\n" for l in r.stdout.decode(errors="replace").splitlines()), end="")
        if r.returncode:
            sys.exit("build: a volume was not valid at a moment TempleOS was stopped:\n"
                     + r.stderr.decode(errors="replace"))
    tool("vm.py", "stop")
    if args.no_test:
        return

    step("4/4 testing the disc in a second VM with a blank disk (tests/disc_test.py)")
    runs = [["--layout", "rescue", "--quick"]] if args.quick else [["--layout", "rescue"], ["--layout", "only"]]
    for run in runs:
        if tool("tests/disc_test.py", *run, *head, check=False).returncode:
            sys.exit("build: the disc was built but did not pass its test")
    print(f"\nThe GlassSea TempleOS disc is ready: {DISC}\n"
          "To try it:  python vm.py install     (docs/USING.md)")


if __name__ == "__main__":
    main()
