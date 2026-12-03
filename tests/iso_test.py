#!/usr/bin/env python3
"""Install from the GlassSea TempleOS disc the way a new user would, and check the result.

  python tests/iso_test.py                    default settings: GlassSea on C, rescue system on D
  python tests/iso_test.py --layout only      the "GlassSea only" layout
  python tests/iso_test.py --iso PATH --headless

Runs in a second VM with a blank disk of its own (build/isotest/), on its own
ports, so the VM you normally use is not touched and can stay running.

  1. Boot the disc, answer yes to "Install onto hard drive", accept the setup
     page (after switching the layout if asked to), confirm.
  2. Wait for the installer to finish.
  3. Boot the installed system and check it is running from GlassSea.
  4. Run the guest tests on it (rescue layout; they need a FAT32 drive for
     their result files), or check the volume from the host (GlassSea only).
  5. Rescue layout: boot the rescue system on D and check it can see C.
"""
import argparse, os, random, subprocess, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORK = os.path.join(ROOT, "build", "isotest")
ENV = dict(os.environ, TOS_DISK=os.path.join(WORK, "disk.qcow2"), TOS_RUN=os.path.join(WORK, "run"),
           TOS_QMP_PORT="4464", TOS_SERIAL_PORT="4465", TOS_NBD_PORT="4466")
os.environ.update(ENV)                       # before importing vm, which reads them
sys.path.insert(0, ROOT)
import glasssea as gs
import vm


def tool(name, *args, check=True):
    r = subprocess.run([sys.executable, os.path.join(ROOT, name), *args], capture_output=True, env=ENV)
    if check and r.returncode:
        fail(f"{name} {' '.join(args)}:\n{r.stderr.decode(errors='replace')}")
    return r


def fail(msg):
    shot = os.path.join(WORK, "failure.png")
    subprocess.run([sys.executable, os.path.join(ROOT, "vm.py"), "shot", shot], capture_output=True, env=ENV)
    sys.exit(f"FAIL: {msg}\n(screenshot of the test VM: {shot})")


def press(q, key, what):
    """Press a key and make sure the screen reacted to it."""
    tmp = os.path.join(WORK, "press.ppm")

    def frame():
        q.shot(tmp)
        with open(tmp, "rb") as f:
            return f.read()

    for _ in range(6):
        before = frame()
        q.keys([key])
        time.sleep(1.5)
        after = frame()
        if len(before) != len(after) or sum(x != y for x, y in zip(before, after)) > 0.002 * len(before):
            return
    fail(f"no reaction to the key for: {what}")


def volume_c(blocks=None):
    """A copy of the start of partition C, as far as its log goes -> path, or None if C is not GlassSea yet."""
    path = os.path.join(WORK, "partC.gs")
    if tool("redsea.py", "raw", "vm", path, "--drive", "C", "--blocks", "16", check=False).returncode:
        return None
    with open(path, "rb") as f:
        if f.read(16)[8:16] != b"GLASSSEA":
            return None
    try:
        v = gs.Volume(path)
    except SystemExit:
        return None
    v.f.close()
    tool("redsea.py", "raw", "vm", path, "--drive", "C", "--blocks", str(max(v.tail, v.wrap)))
    return path


def cat_c(name):
    path = volume_c()
    if not path:
        return None
    r = tool("glasssea.py", "cat", path, name, check=False)
    return r.stdout if r.returncode == 0 else None


def guest(code, what, timeout=120):
    """Run HolyC in the guest; it must write the tag to C:/Tmp/GsMark.TXT (on GlassSea) on success."""
    tag = str(random.randrange(1 << 30))
    tool("vm.py", "type", code.replace("@DONE@", f'FileWrite("C:/Tmp/GsMark.TXT","{tag}",{len(tag)});') + "\\n")
    deadline = time.time() + timeout
    while time.time() < deadline:
        time.sleep(4)
        if (cat_c("Tmp/GsMark.TXT") or b"").decode(errors="replace").strip() == tag:
            return
    fail(what)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--layout", choices=["rescue", "only"], default="rescue")
    ap.add_argument("--iso", default=os.path.join(ROOT, "build", "GlassSeaOS.ISO"))
    ap.add_argument("--headless", action="store_true")
    ap.add_argument("--timeout", type=int, default=1800, help="seconds to wait for the installer")
    args = ap.parse_args()
    if not os.path.exists(args.iso):
        sys.exit(f"no disc at {args.iso}; build it with gs_iso.py")
    ENV["TOS_ISO"] = os.environ["TOS_ISO"] = os.path.abspath(args.iso)
    head = ["--headless"] if args.headless else []
    os.makedirs(WORK, exist_ok=True)
    if vm.running():
        tool("vm.py", "stop")
        time.sleep(2)

    print(f"-- layout: {'GlassSea on C, rescue system on D' if args.layout == 'rescue' else 'GlassSea only'}")
    tool("vm.py", "install", "--force", *head)
    q = vm.Qmp()
    tmp = os.path.join(WORK, "wait.ppm")
    for _ in range(240):                                  # the disc boots straight into TempleOS
        time.sleep(0.5)
        q.shot(tmp)
        with open(tmp, "rb") as f:
            if f.read(15).split()[1:3] == [b"640", b"480"]:
                break
    else:
        fail("the disc did not boot")
    started = time.time()
    vm.settle(q, 3, 600)
    time.sleep(max(0, 20 - (time.time() - started)))      # TempleOS resets the keyboard early on
    press(q, "y", '"Install onto hard drive (y or n)?"')
    vm.settle(q, 2, 120)                                  # the setup page
    q.shot(os.path.join(WORK, "setup-page.png"))
    if args.layout == "only":
        press(q, "1", "switching the layout on the setup page")
        q.shot(os.path.join(WORK, "setup-page.png"))
    press(q, "ret", "accepting the setup page")
    press(q, "y", '"This erases the whole hard disk. Continue"')
    print("1. booted the disc, accepted the setup page, installing")

    deadline = time.time() + args.timeout
    while cat_c("Tmp/GsInstalled.TXT") != b"installed":
        if time.time() > deadline:
            fail(f"the installer did not finish in {args.timeout}s")
        time.sleep(15)
    del q
    print(f"2. the installer finished ({(time.time() - started) / 60:.0f} min)")

    tool("vm.py", "boot", "--drive", "C")
    guest("if (blkdev.boot_drv_let=='C' && Let2Drv(':')->fs_type==FSt_GLASSSEA && GsVol('C')) @DONE@",
          "the installed system is not running from GlassSea")
    path = volume_c()
    out = tool("glasssea.py", "check", path, check=False)
    if out.returncode:
        fail("the installed volume does not pass glasssea.py check:\n" + out.stdout.decode(errors="replace"))
    log = tool("glasssea.py", "log", path).stdout.decode(errors="replace")
    if "installed" not in log:
        fail('no "installed" snapshot')
    print("3. the installed system boots from GlassSea on C; the volume passes check")

    if args.layout == "rescue":
        r = tool("tests/guest_test.py", "--scratch", "D", "--part", "C", "--timeout", "180", check=False)
        print("".join("   " + l + "\n" for l in r.stdout.decode(errors="replace").splitlines()), end="")
        if r.returncode or "partition: drive C works" not in r.stdout.decode(errors="replace"):
            fail("the guest tests failed on the installed system:\n" + r.stderr.decode(errors="replace"))
        print("4. the guest tests pass on the installed system")
        tool("vm.py", "boot", "--drive", "D")
        guest("if (blkdev.boot_drv_let=='D' && Let2Drv(':')->fs_type==FSt_FAT32 && GsVol('C')) @DONE@",
              "the rescue system did not boot, or cannot see the GlassSea drive")
        print("5. the rescue system on D boots and can read and write the GlassSea drive")
    else:
        names = tool("glasssea.py", "ls", path).stdout.decode(errors="replace")
        for want in ("Kernel.BIN.C", "StartOS.HC.Z", "GlassSea/", "Adam/", "Home/"):
            if want not in names:
                fail(f"{want} is missing from the installed volume")
        print("4. the volume holds the kernel, the start-up files and the GlassSea library")
    tool("vm.py", "stop")
    print("PASS")


if __name__ == "__main__":
    main()
