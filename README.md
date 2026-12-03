# GlassSea-TempleOS
A new kind of file system for Temple OS.

GlassSea is a content-addressed, append-only file system for TempleOS: every
write is a new hashed block, a snapshot is a single root hash, and rolling the
whole system back is just pointing at an older root. The name is the
counterpart to TempleOS's own RedSea file system: the "sea of glass, like
crystal" of Revelation 4:6, a sea that never moves.

Status: the VM tooling works, the on-disk format is drafted in
[docs/FORMAT.md](docs/FORMAT.md), and a host-side reference implementation
exists. Inside TempleOS, a volume can be mounted as a drive letter (with a
small kernel patch) and read, written, snapshotted and rolled back. Next:
moving from a file on `C:` to a real partition, then booting from it.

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

## GlassSea on the host

`glasssea.py` is the reference implementation of the format in
[docs/FORMAT.md](docs/FORMAT.md). It works on a volume file, with no VM
involved, and is the referee for the HolyC driver to come: any volume TempleOS
writes must pass `check`.

    python glasssea.py mkfs gs.img --size 256M
    python glasssea.py put  gs.img src /            # import a folder
    python glasssea.py snap gs.img "stock 5.03"
    python glasssea.py put  gs.img Fixed.HC Kernel/KMain.HC
    python glasssea.py diff gs.img "stock 5.03"     # M Kernel/KMain.HC
    python glasssea.py rollback gs.img "stock 5.03"
    python glasssea.py check gs.img

Other commands: `ls`, `cat`, `get`, `rm`, `log`, `policy`, `info`. Tests:
`python -m unittest discover tests`.

## GlassSea inside TempleOS

`GlassSea/` holds the HolyC side:

- `Sha256.HC` and `GlassSea.HC`: the file system as a library over a volume
  stored in a file (`GsFmt`, `GsOpen`, `GsFileWrite`, `GsSnap`, `GsRollback`,
  `GsDiff`, `GsLog` and so on). Works on a stock kernel.
- `GsDrv.HC`: mounts a volume as a drive letter, so `Dir`, `Copy`, `Del`,
  `Ed`, `FileRead`, `FileWrite` and `#include` work on it. Needs the kernel
  patch below.

### Installing the kernel patch

TempleOS chooses between RedSea and FAT32 with `switch` statements compiled
into the kernel, so a third file system needs a rebuilt kernel. `kpatch.py`
makes the smallest change that allows it: a new type, `FSt_GLASSSEA`, whose
cases call through function pointers that `GsDrv.HC` fills in after boot. The
driver itself stays ordinary HolyC you can edit and reload without rebuilding
the kernel again.

Take a VM snapshot first; a kernel that does not boot is then one command to
undo. Do this on a freshly booted VM.

    python vm.py snap save before-patch
    python kpatch.py TempleOS.ISO build/kpatch
    python redsea.py mkiso build/kpatch.iso build/kpatch
    python vm.py cd build/kpatch.iso
    (in TempleOS)  DskChg('T'); #include "T:/GsKInst";
    python vm.py reset                              # then press 1 at the boot loader

`GsKInst` copies the library to `C:/GlassSea`, saves the stock kernel files in
`C:/Kernel/Stock`, installs the patched ones and rebuilds the kernel, answering
the configuration questions the way TempleOS's own VM installer does.
`#include "T:/GsKUndo";` puts the stock kernel back.

### Using a GlassSea drive

    #include "C:/GlassSea/GsLoad";
    CGsVol *v=GsFmt("C:/Home/Vol.BIN.C",0x80000);   // once: 256 MB, in 512-byte blocks
    GsClose(v);
    GsMount("C:/Home/Vol.BIN.C");                   // becomes drive Q
    Copy("C:/Home/*.HC.Z","Q:/");
    FileWrite("Q:/Notes.TXT","hello",5);
    GsSnap(GsVol('Q'),"first");
    FileWrite("Q:/Notes.TXT","changed",7);
    GsDiff(GsVol('Q'),"first");                     // M Notes.TXT
    GsRollback(GsVol('Q'),"first");
    Type("Q:/Notes.TXT");                           // hello
    GsUnmount('Q');

Things to know:

- The volume file must be contiguous. On TempleOS's FAT32 drives that means a
  name ending in `.C`.
- TempleOS reserves letters Q, R and S for writable file-backed drives, so
  that is where GlassSea drives appear.
- Files on a GlassSea drive are written whole. Opening one for block writes
  (`FOpen` with `"w"`) is refused; block reads work.
- The drive is not mounted automatically at boot yet.

### Testing

`tests/guest_test.py` checks the HolyC code against the reference
implementation. With the VM running at a command prompt it runs three parts:
the guest reads a host-made volume and must report the same hashes and files
as the host; the guest formats and changes volumes on `C:`, which the host
pulls out and checks; and, if the kernel patch is installed, the guest mounts
a volume as drive Q and uses it through ordinary TempleOS commands.

    python tests/guest_test.py
    python tests/guest_test.py --tree src      # also verify the whole TempleOS tree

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
