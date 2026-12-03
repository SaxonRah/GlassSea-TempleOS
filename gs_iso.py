#!/usr/bin/env python3
"""gs_iso.py - build the GlassSea TempleOS install disc, hands-free.

  python gs_iso.py              build build/GlassSeaOS.ISO, then test it
  python gs_iso.py --no-test    build only
  python gs_iso.py --all        also test the "GlassSea only" disk layout
  python gs_iso.py --headless / --skip-install

The disc is built inside TempleOS, by TempleOS, the way its own DoDistro
script does it: your patched C: system compiles a CD kernel, gathers the file
tree (with the GlassSea library, the kernel patch and the GlassSea installer
in it) and writes the ISO. This script then copies the ISO out to build/.

The test (tests/iso_test.py) is what a new user would do, in a second VM with
a blank disk of its own: boot the ISO, install with the default settings,
boot the installed system and run the tests on it. Your own VM's disk is not
touched by the test.
"""
import argparse, os, random, subprocess, sys, time

ROOT = os.path.dirname(os.path.abspath(__file__))


def tool(name, *args, check=True, quiet=False):
    r = subprocess.run([sys.executable, os.path.join(ROOT, name), *args], capture_output=quiet)
    if check and r.returncode:
        sys.exit(f"gs_iso: {name} {' '.join(args)} failed"
                 + (":\n" + r.stderr.decode(errors="replace") if quiet else ""))
    return r


def step(msg):
    print(f"== {msg}", flush=True)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--headless", action="store_true")
    ap.add_argument("--skip-install", action="store_true")
    ap.add_argument("--no-test", action="store_true")
    ap.add_argument("--all", action="store_true")
    ap.add_argument("--timeout", type=int, default=1200)
    args = ap.parse_args()
    head = ["--headless"] if args.headless else []
    if not args.skip_install:
        step("installing the current kernel patch and library on C: (gs_install.py)")
        tool("gs_install.py", *head)
    else:
        tool("vm.py", "boot", *head)
    step("building the disc inside TempleOS (compiles a CD kernel, gathers the tree, writes the ISO)")
    tag = str(random.randrange(1 << 30))
    tool("vm.py", "type", '#include "C:/GlassSea/GsDistro";\\n'
         f'if (GsDistro("C:/Tmp/GlassSeaOS.ISO.C")) FileWrite("C:/Home/GsKDone.TXT","{tag}",{len(tag)});\\n')
    deadline = time.time() + args.timeout
    while True:
        time.sleep(5)
        r = tool("redsea.py", "cat", "vm", "Home/GsKDone.TXT", check=False, quiet=True)
        if r.returncode == 0 and r.stdout.decode(errors="replace").strip() == tag:
            break
        if time.time() > deadline:
            shot = os.path.join(ROOT, "build", "iso-timeout.png")
            tool("vm.py", "shot", shot, check=False)
            sys.exit(f"gs_iso: the build did not finish in {args.timeout}s; see {shot}")
    iso = os.path.join(ROOT, "build", "GlassSeaOS.ISO")
    step("copying the ISO out of the VM")
    with open(iso, "wb") as f:
        f.write(tool("redsea.py", "cat", "--raw", "vm", "Tmp/GlassSeaOS.ISO.C", quiet=True).stdout)
    print(f"   {iso}: {os.path.getsize(iso) / 1e6:.1f} MB")
    if args.no_test:
        return
    step("testing the disc in a second VM with a blank disk (tests/iso_test.py)")
    for layout in ["rescue"] + (["only"] if args.all else []):
        r = tool("tests/iso_test.py", "--layout", layout, *head, check=False)
        if r.returncode:
            sys.exit("gs_iso: the disc was built but did not pass its test")
    print(f"The GlassSea TempleOS disc is ready: {iso}")


if __name__ == "__main__":
    main()
