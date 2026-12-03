# GlassSea-TempleOS
A new kind of file system for Temple OS.

GlassSea is a content-addressed, append-only file system for TempleOS: every
write is a new hashed block, a snapshot is a single root hash, and rolling the
whole system back is just pointing at an older root. The name is the
counterpart to TempleOS's own RedSea file system: the "sea of glass, like
crystal" of Revelation 4:6, a sea that never moves.

Status: the VM tooling works and the on-disk format is drafted in
[docs/FORMAT.md](docs/FORMAT.md). The file system itself is not written yet.

## Running TempleOS in a VM

`vm.py` runs stock TempleOS V5.03 under QEMU and lets scripts drive it. It
needs Python 3 and QEMU, and expects `TempleOS.ISO` next to it (the ISO is not
kept in this repo).

    python vm.py install        # boot the ISO with a fresh disk; answer y, y, any key, y
    python vm.py snap save fresh
    python vm.py start          # later boots; press 1 at the boot loader
    python vm.py stop

Scripting commands: `type`, `key`, `shot`, `settle`, `snap`, `cd`, `qmp`. Run
`python vm.py -h` for the full list and the environment variables.

## Moving files between the host and TempleOS

`redsea.py` reads TempleOS volumes from the host and builds discs the guest can
mount. It understands RedSea, FAT32 (see below) and TempleOS's `.Z` compression.

Host to guest: put files in a folder, build a disc, insert it.

    python redsea.py mkiso work.iso myfolder
    python vm.py cd work.iso
    (in TempleOS)  DskChg('T'); #include "T:/Hello";

Guest to host: read the running VM's disk directly (`vm`), or a disk file when
the VM is stopped. `.Z` files are expanded on the way out.

    python redsea.py ls  vm Home
    python redsea.py cat vm Home/Registry.HC.Z
    python redsea.py get vm Kernel kernel-src
    python redsea.py get TempleOS.ISO / templeos-src     # the full V5.03 source tree

## Things worth knowing

- The hard disk made by TempleOS's own VM installer is **FAT32**, not RedSea.
  RedSea is what TempleOS uses for CDs, ISO files and RAM disks. GlassSea will
  be a third file system next to those two.
- The ISO is the authoritative source. The GitHub mirror at
  cia-foundation/TempleOS is close but not byte-identical: it replaces
  TempleOS's shift-space character (0x1F) with ordinary spaces and carries
  some extra files.
- Never read the VM's qcow2 file while the VM is running; QEMU has not
  necessarily written its latest changes there. Use `vm` as the image instead.
