# The host tools

All four are single Python files with no dependencies. Each prints its usage
with `--help`.

## vm.py: TempleOS VMs under QEMU

    python vm.py install          # boot a disc with a new blank disk attached
    python vm.py start            # boot from the hard disk and leave the boot menu to you
    python vm.py boot             # start (or reset) and wait at the command prompt
    python vm.py boot --drive D   # choose entry 2 in the boot menu
    python vm.py stop
    python vm.py type "Dir;\n"    # type into TempleOS
    python vm.py shot out.png     # screenshot
    python vm.py cd disc.iso      # swap the CD; then DskChg('T'); in TempleOS
    python vm.py snap save NAME   # whole-VM snapshot (also: load, del, list)
    python vm.py start --disc     # start from the disc, with the hard disk as it is
    python vm.py disk2 1G         # give the VM a blank second hard disk, for GsDiskNew

`install` uses `build/TempleOS-GlassSea.ISO` if you have built it, otherwise
`TempleOS.ISO`; set `TOS_ISO` to choose.

Several VMs can exist side by side. Each has a name and a folder under
`vms/`; pick one with `--vm NAME` before the command, or `TOS_VM`:

    python vm.py --vm test boot

The default is `main`. `build.py` uses `build`, the tests use `test`. Every
VM is controlled over QMP on a local port (4444 for `main`), so all of the
above works from other scripts.

Useful settings: `TOS_MEM` (MB), `TOS_CPUS`, `TOS_DISK_SIZE`, `TOS_ACCEL`
(`whpx`, `kvm`, `hvf`, `tcg`), `TOS_AUDIO`, `TOS_QEMU_DIR`.

## redsea.py: read TempleOS disks from the host

    python redsea.py ls  TempleOS.ISO /Kernel
    python redsea.py cat TempleOS.ISO Kernel/KMain.HC.Z
    python redsea.py get TempleOS.ISO / src           # the whole source tree
    python redsea.py mkiso work.iso myfolder          # a data disc for vm.py cd
    python redsea.py raw vm part.gs --drive C         # copy a partition out as it is

Reads RedSea (TempleOS discs) and FAT32 (stock TempleOS hard disks), and
expands TempleOS's `.Z` compression. The image can be an ISO, a disk image,
or the word `vm` for the disk of the running VM. Nothing is ever written to
an image.

## glasssea.py: GlassSea on the host

The reference implementation of [FORMAT.md](FORMAT.md). It works on a volume
in a file, with no VM involved.

    python glasssea.py mkfs gs.img --size 256M
    python glasssea.py put  gs.img src /              # import a folder
    python glasssea.py snap gs.img "stock 5.03" --note "as it came off the disc"
    python glasssea.py put  gs.img Fixed.HC Kernel/KMain.HC
    python glasssea.py diff gs.img "stock 5.03"       # M Kernel/KMain.HC
    python glasssea.py rollback gs.img "stock 5.03"
    python glasssea.py check gs.img                   # verify every hash

    python glasssea.py backup gs.img copy.img         # copy.img: files and snapshots of gs.img
    python glasssea.py repair gs.img copy.img         # put back what is damaged in gs.img

Also `ls`, `cat`, `get`, `rm`, `log`, `hist`, `policy`, `compact`, `info`. `info`
shows the snapshot setting among other things. `ls`, `cat`
and `get` take `--at REF` to read from a snapshot. To look at
a GlassSea partition of a VM, copy it out first:

    python redsea.py raw vm c.gs --drive C
    python glasssea.py log c.gs

Any volume TempleOS writes must pass `check`; the tests hold it to that.

If a volume will not mount because no copy of its head can be read
(`GsRecoverDrv` does the same from inside TempleOS):

    python glasssea.py recover gs.img                 # rebuild the head from the log
    python glasssea.py recover gs.img --list          # or look at the root directories found,
    python glasssea.py recover gs.img --root 3f9a12   # and choose one

[FORMAT.md](FORMAT.md), section 9, says how it decides.

## kpatch.py: the kernel patch

    python kpatch.py TempleOS.ISO build/kpatch

Reads the kernel sources from the stock disc and writes the patched copies,
plus an installer script (`GsKInst.HC`) for the build VM. `build.py` runs it
for you. What it changes is described in [INTERNALS.md](INTERNALS.md).
