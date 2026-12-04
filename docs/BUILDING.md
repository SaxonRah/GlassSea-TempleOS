# Building the disc

    python build.py

## What you need

- Python 3.8 or newer. No packages.
- QEMU, with `qemu-system-x86_64` and `qemu-img` on the PATH or in
  `C:\Program Files\qemu`, or wherever `TOS_QEMU_DIR` points.
- `TempleOS.ISO`, the stock TempleOS V5.03 disc, next to `build.py`.
- About 1 GB of disk space and about an hour, most of it the tests
  (`--no-test` builds the disc in about ten minutes). Later runs skip the
  stock install.

On Windows, some QEMU installers leave out DLLs that QEMU needs. If QEMU
exits at once with code `0xC0000135`, a DLL is missing: run
`python vm.py install --fg` to see QEMU's own message naming it, and put that
DLL in QEMU's folder.

## What it does

1. **Build VM.** The first time, stock TempleOS is installed from
   `TempleOS.ISO` into a VM called `build` (`vms/build/`), with the
   installer's questions answered for you. Later runs reuse that VM;
   `--fresh` starts it again.
2. **Kernel patch.** `kpatch.py` reads the kernel sources from `TempleOS.ISO`
   and writes patched copies ([INTERNALS.md](INTERNALS.md)). They and the
   `GlassSea/` folder go into the build VM on a data disc; the VM installs
   them, rebuilds its kernel and reboots onto it. The guest tests then run.
3. **Disc.** The build VM writes the disc itself (`GlassSea/GsDistro.HC`), the
   way TempleOS's own `DoDistro` does: compile a CD kernel, gather the file
   tree, write a RedSea ISO. The tree is TempleOS as installed, plus
   `/GlassSea`, with `GlassSea/GsInstall.HC` in place of TempleOS's installer
   and two lines added to `MakeHome.HC`: one to load GlassSea at start-up, one
   to record that start-up finished. The result is copied out to
   `build/TempleOS-GlassSea.ISO`, about 17 MB. Then the torture test runs
   in the build VM.
4. **Test.** `tests/disc_test.py` installs from the new disc into a blank VM
   called `test` and tests the installed system, once for each disk layout
   ([TESTING.md](TESTING.md)).

## Options

| | |
| --- | --- |
| `--no-test` | build only |
| `--quick` | test one install, without the recovery tests |
| `--fresh` | reinstall the build VM from `TempleOS.ISO` first |
| `--headless` | no QEMU windows |

A build is not byte-for-byte repeatable: file dates on the disc are those of
the build, so two builds of the same source have different checksums.

## After changing something

Run `python build.py` again. Step 2 always installs the current `GlassSea/`
folder and kernel patch, so the disc always matches your checkout.

The build VM runs the library it is given. If a change to `GlassSea/` stops
it from starting up at all (`vm.py boot` fails in step 2), fix the change and
run `python build.py --fresh`.

If a step fails, the message names a screenshot of the VM in `build/`. The
VMs are left as they were, so you can look: `python vm.py --vm build boot`
([TOOLS.md](TOOLS.md)).

## Where things end up

    build/TempleOS-GlassSea.ISO    the disc
    build/kpatch/                  the patched kernel sources, to read or diff
    vms/build/                     the build VM
    vms/test/                      the VM the tests install into

`build/` and `vms/` can be deleted at any time; everything in them is made
again.
