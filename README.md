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
- The rest is stock TempleOS. `Dir`, `Copy`, `Ed`, `#include` work as always.

## Build the disc

You need Python 3, [QEMU](https://www.qemu.org/), and `TempleOS.ISO` (the
stock V5.03 disc) next to `build.py`. Then:

    python build.py

This installs stock TempleOS in a VM, patches its kernel, has it write
`build/TempleOS-GlassSea.ISO`, and tests that disc in a second VM. Nothing has
to be typed into TempleOS. Details: [docs/BUILDING.md](docs/BUILDING.md).

## Try it

    python vm.py install

boots the disc in a new VM. Answer `y` to "Install onto hard drive", pick your
settings on the setup page, and reboot when it says so. From then on
`python vm.py boot` starts it. The disc also works in any other VM or on real
hardware TempleOS supports.

    GsSnap(GsVol('C'),"before I break it");   // take a snapshot
    Ed("C:/Kernel/KMain.HC.Z");               // change anything
    GsDiff(GsVol('C'),"before I break it");   // M Kernel/KMain.HC.Z
    GsKernel;                                 // rebuild and install the kernel
    GsRollback(GsVol('C'),"before I break it");

## Documentation

| | |
| --- | --- |
| [docs/USING.md](docs/USING.md) | Installing, snapshots, diff, rollback, rebuilding the kernel, reclaiming space |
| [docs/RECOVERY.md](docs/RECOVERY.md) | What happens when a change breaks the boot, and what is not covered |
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
    tests/          host tests, guest tests, and the disc test
    docs/

TempleOS itself is not in this repository, and neither is the disc you build:
both contain Terry A. Davis's public domain TempleOS, and the stock ISO is the
authoritative source for it.
