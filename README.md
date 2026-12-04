# GlassSea-TempleOS

TempleOS V5.03 on **GlassSea**: a content-addressed, append-only file system
with snapshots, diffs and rollback built in. Think of it as TempleOS whose
file system keeps history the way git does, kernel included.

The name is the counterpart to TempleOS's own RedSea file system: the "sea of
glass, like crystal" of Revelation 4:6.

- Every write adds new blocks; nothing is overwritten. A snapshot is one root
  hash, and going back to it is one small write.
- If a change stops TempleOS from starting, the next boot comes up in the
  last state that booted and shows what had changed.
- If a new kernel does not start, the next boot loads the previous one.
- Every file is stored with its SHA-256 and checked when it is read.
  `GsBackup` keeps a second drive in step, history included.
- The rest is stock TempleOS. `Dir`, `Copy`, `Ed`, `#include` work as always.

## Try it

Download `TempleOS-GlassSea.ISO` from the
[releases](https://github.com/SaxonRah/GlassSea-TempleOS/releases) and boot
it in [QEMU](https://www.qemu.org/):

    qemu-img create -f qcow2 glasssea.qcow2 2G
    qemu-system-x86_64 -machine pc -m 2048 -smp 2 -rtc base=localtime -drive file=glasssea.qcow2,format=qcow2,if=ide -cdrom TempleOS-GlassSea.ISO -boot once=d

SHA-256 of the file in release `TOS-5.03-gs-0.1`:

    4548b285a6a9e85fa9a71bd2f4bcb423a7fcda198d6efd1f0b3cdf7a2b4fba03

It starts TempleOS from the disc. Answer `y` to "Install onto hard drive",
pick your settings on the setup page, and reboot when it says so. (Answer `n`
to look around without installing.) Installing erases the virtual disk. It
has only been tested under QEMU.

On the installed system:

    GsSnap(GsVol('C'),"before I break it");   // take a snapshot
    Ed("C:/Kernel/KMain.HC.Z");               // change anything
    GsDiff(GsVol('C'),"before I break it");   // M Kernel/KMain.HC.Z
    GsKernel;                                 // rebuild and install the kernel
    GsRollback(GsVol('C'),"before I break it");

More in [docs/USING.md](docs/USING.md).

## Build the disc yourself

You need Python 3, QEMU, and `TempleOS.ISO` (the stock V5.03 disc) next to
`build.py`. Then:

    python build.py

This installs stock TempleOS in a VM, patches its kernel, has it write
`build/TempleOS-GlassSea.ISO`, and tests that disc in a second VM. Nothing has
to be typed into TempleOS. `python vm.py install` then boots your disc in a
new VM. Details: [docs/BUILDING.md](docs/BUILDING.md).

## Documentation

| | |
| --- | --- |
| [docs/USING.md](docs/USING.md) | Installing, snapshots, diff, rollback, rebuilding the kernel, reclaiming space, backups |
| [docs/RECOVERY.md](docs/RECOVERY.md) | What happens when a change breaks the boot or a drive will not mount, and what is not covered |
| [docs/ROBUSTNESS.md](docs/ROBUSTNESS.md) | How file systems fail, what GlassSea does about each, and what it does not cover |
| [docs/BUILDING.md](docs/BUILDING.md) | Building the disc, the VMs, QEMU on Windows |
| [docs/TOOLS.md](docs/TOOLS.md) | `vm.py`, `redsea.py`, `glasssea.py`, `kpatch.py` |
| [docs/INTERNALS.md](docs/INTERNALS.md) | The kernel patch, the driver, the boot code, what each source file does |
| [docs/FORMAT.md](docs/FORMAT.md) | The on-disk format |
| [docs/TESTING.md](docs/TESTING.md) | What the tests check and how to run them |

## What is in this repository

    build.py        builds and tests the disc
    vm.py           runs and scripts TempleOS VMs under QEMU
    redsea.py       reads TempleOS disks and discs from the host
    glasssea.py     GlassSea on the host: the reference implementation
    kpatch.py       makes the patched kernel sources
    GlassSea/       the HolyC side: library, driver, boot code, installer
    tests/          host tests, guest tests, the torture test and the disc test
    docs/

TempleOS itself is not in this repository; the stock ISO is the authoritative
source for it. The built disc is attached to releases.

## License

Public domain, like TempleOS itself, which is the work of Terry A. Davis.
