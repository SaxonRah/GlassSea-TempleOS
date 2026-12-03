#!/usr/bin/env python3
"""gs_boot.py - install TempleOS onto the GlassSea partition (D:) and boot from it.

  python gs_boot.py              do everything, hands-free
  python gs_boot.py --headless / --skip-install

Needs D: to be a GlassSea partition already (gs_partition.py). Nothing on C:
is changed apart from the usual kernel patch reinstall, so C: stays a complete,
bootable FAT32 TempleOS: entry 1 in the boot loader. Entry 2 boots GlassSea.

Steps: reinstall the kernel patch (this step needs the reader built into the
kernel), save a VM snapshot called "before-boot", copy TempleOS from C: onto
D: as one batch, rebuild the kernel there and install its boot code, reboot
choosing drive D, check TempleOS really is running from GlassSea, run the
tests, then break the boot on purpose and check that it recovers.

To go back:   python vm.py snap load before-boot
Day to day:   python vm.py boot --drive D     (or --drive C)
"""
import argparse, os, random, subprocess, sys, time

ROOT = os.path.dirname(os.path.abspath(__file__))


def tool(name, *args, check=True, quiet=False):
    r = subprocess.run([sys.executable, os.path.join(ROOT, name), *args], capture_output=quiet)
    if check and r.returncode:
        sys.exit(f"gs_boot: {name} {' '.join(args)} failed"
                 + (":\n" + r.stderr.decode(errors="replace") if quiet else ""))
    return r


def step(msg):
    print(f"== {msg}", flush=True)


def guest(code, what, timeout):
    """Run HolyC in the guest; `code` must write the tag file only on success."""
    tag = str(random.randrange(1 << 30))
    done = f'FileWrite("C:/Home/GsKDone.TXT","{tag}",{len(tag)});'
    tool("vm.py", "type", code.replace("@DONE@", done) + "\\n")
    deadline = time.time() + timeout
    while time.time() < deadline:
        time.sleep(3)
        r = tool("redsea.py", "cat", "vm", "Home/GsKDone.TXT", check=False, quiet=True)
        if r.returncode == 0 and r.stdout.decode(errors="replace").strip() == tag:
            return
    shot = os.path.join(ROOT, "build", "boot-timeout.png")
    os.makedirs(os.path.dirname(shot), exist_ok=True)
    tool("vm.py", "shot", shot, check=False)
    sys.exit(f"gs_boot: {what} did not succeed within {timeout}s; see {shot}\n"
             "To go back:  python vm.py snap load before-boot")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--headless", action="store_true")
    ap.add_argument("--skip-install", action="store_true")
    ap.add_argument("--timeout", type=int, default=1200)
    args = ap.parse_args()
    head = ["--headless"] if args.headless else []
    if not args.skip_install:
        step("installing the current kernel patch and library (gs_install.py)")
        tool("gs_install.py", *head)
    else:
        tool("vm.py", "boot", *head)
    step("checking the running kernel can read GlassSea by itself, and D: is a GlassSea partition")
    guest('if (HashFind("GsKInit",adam_task->hash_table,-1) && GsVol(\'D\') && GsVol(\'D\')->pdv) @DONE@',
          "the check (is D: a GlassSea partition? run gs_partition.py first)", 60)
    step('saving VM snapshot "before-boot"')
    tool("vm.py", "snap", "save", "before-boot")
    step("copying TempleOS onto D:, rebuilding its kernel there and installing boot code")
    guest('#include "C:/GlassSea/GsOsInst";\nif (GsOsInst(\'D\')) @DONE@', "the install onto D:", args.timeout)
    step("rebooting from drive D (GlassSea)")
    tool("vm.py", "boot", "--drive", "D", *head)
    guest("if (blkdev.boot_drv_let=='D' && Let2Drv(':')->fs_type==FSt_GLASSSEA && GsVol('D')) @DONE@",
          "booting from GlassSea", 90)
    print("   TempleOS is running from the GlassSea partition")
    step("running the tests on the GlassSea-booted system")
    r = tool("tests/guest_test.py", "--timeout", "120", check=False, quiet=True)
    out = r.stdout.decode(errors="replace")
    print(out + r.stderr.decode(errors="replace"), end="")
    if r.returncode or "partition: drive D works" not in out:
        sys.exit("gs_boot: the tests did not all pass.\nTo go back:  python vm.py snap load before-boot")
    step("breaking the boot on purpose to check it recovers (tests/boot_test.py)")
    r = tool("tests/boot_test.py", check=False, quiet=True)
    print(r.stdout.decode(errors="replace") + r.stderr.decode(errors="replace"), end="")
    if r.returncode:
        sys.exit("gs_boot: the fall-back test failed.\nTo go back:  python vm.py snap load before-boot")
    print("TempleOS now boots from GlassSea: python vm.py boot --drive D   (drive C still boots too)")


if __name__ == "__main__":
    main()
