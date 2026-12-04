# Recovery

TempleOS compiles most of itself from source at every boot, so one bad edit
to a start-up file, or one bad kernel, can leave it unable to start. On
GlassSea there are three ways back, each one level below the last.

## 1. A change stops start-up from finishing

Nothing to do but reboot.

1. Each boot from GlassSea notes on disk that it has started, and notes again
   when start-up has finished. A state that finished is "good".
2. If a boot starts and the previous one never finished, and the files have
   changed since the last good boot, the kernel boots from the last good
   state instead of the newest.
3. When the driver loads it makes that permanent: the state that failed is
   kept as a snapshot called `failed boot`, the good state becomes current,
   and a window opens saying what happened and listing every file that had
   changed (`A` added, `D` deleted, `M` modified). The same text is in
   `C:/Tmp/GsFallback.TXT`.

So: break something, reboot, watch it fail, reboot again, and the system is
back with a list of what broke it. Nothing is lost:

    GsDiff(GsVol('C'),"head","failed boot");                    // the list again
    GsDiffFile(GsVol('C'),"/HomeSys.HC.Z","head","failed boot"); // what broke, line by line
    Ed("C:/.snap/failed_boot/HomeSys.HC.Z");                    // the broken file, read-only
    GsRestore(GsVol('C'),"/Home/MyFile.HC.Z","failed boot");    // one file from the broken state
    GsRollback(GsVol('C'),"failed boot");                       // or all of it, to fix it properly

## 2. A new kernel does not start

Also nothing to do but reboot.

The first block of the GlassSea partition holds GlassSea's own version of
TempleOS's boot code. Before loading the kernel it notes on disk that a boot
has started. If the previous boot never finished, it loads the last kernel
that did. When start-up then completes, the driver

- puts that kernel back as `/Kernel.BIN.C`,
- keeps the state that failed as a snapshot called `failed kernel`,
- and opens a window saying so, with the list of files that had changed since
  the last good boot (also in `C:/Tmp/GsKernel.TXT`).

Your source files are left as you edited them, because you will want to fix
the edit, not lose it. To put one back as it was, take it from a snapshot
made before the edit. The simplest is to make one yourself before you start:

    GsSnap(GsVol('C'),"before I break it");
    ...
    GsRestore(GsVol('C'),"/Kernel/KMain.HC.Z","before I break it");

Without one, `GsLog(GsVol('C'));` lists what there is; with the default
setting every good boot that changed something left a snapshot called
`booted`, and `"~N"` picks the Nth snapshot back.

It does not matter how the kernel was installed: `GsKernel`, or TempleOS's
own `BootHDIns`, which on a GlassSea drive ends by putting GlassSea's boot
code back ([USING.md](USING.md)).

## 3. The rescue system

With the "GlassSea + rescue" layout, drive `D:` is a second, plain FAT32
TempleOS: entry 2 in the boot menu. It has the same kernel patch and the
GlassSea library, so `C:` is an ordinary drive there, and every command works
on it:

    GsLog(GsVol('C'));
    GsRollback(GsVol('C'),"installed");

Use it when GlassSea itself cannot boot at all, for example after both the
current and the previous kernel were replaced by broken ones. On the host,
`glasssea.py` can do the same to a disk image ([TOOLS.md](TOOLS.md)).

### If drive C will not mount

Everything on a volume is found from its head, which is kept three times at
the start of the partition. If all three copies are lost (something else
wrote over the start of the partition, say) the drive does not mount and
`GsVol('C')` is NULL, but the files and snapshots are still in the log. From
the rescue system:

    GsRecoverDrv('C');

With the "GlassSea only" layout there is no rescue system: boot the install
disc, answer `n` to "Install onto hard drive", and give the hard disk its
letter first with `GsDisks;`.

reads the whole partition, rebuilds the head, attaches the drive and checks
it. It takes about as long as reading the partition. It gives back the
state of the last finished write. If it does not, `GsRecoverDrv('C',,TRUE);`
lists every root directory it found, newest first by `seq`, and
`GsRecoverDrv('C',"3f9a12");` uses the one whose hash starts that way.
([FORMAT.md](FORMAT.md), section 9, has the rules.) If the boot block was
lost too, C needs its kernel put back before it boots: `GsKernelIns('C');`.
For a volume file: `GsRecover("D:/Home/Vol.BIN.C");`.

## Looking for when it broke

When a change lets start-up finish but something is wrong, there is nothing
to fall back from. `GsBootOnce("name");` runs an older snapshot for one boot,
read-only, without rolling anything back ([USING.md](USING.md)). Try older
ones until the problem is gone; `GsDiff` between the last bad and the first
good snapshot is then the list of suspects.

## What is not covered

- **A change that lets start-up finish but breaks something else.** "Good"
  means start-up reached its last line. Roll back by hand to a snapshot from
  before the change: `GsLog(GsVol('C'));` lists them.
- **Turning the machine off in the middle of a good boot.** It looks the same
  as a failed one, so the next boot falls back. Anything changed since the
  last good boot is in the `failed boot` snapshot, from where it can be
  brought back.
- **Falling back more than one kernel, by itself.** The boot code remembers
  one good kernel and goes back to that one unasked. Older kernels are in
  older snapshots as `/Kernel.BIN.C`: `GsBootOnce("name");` boots a snapshot
  with its own kernel ("Looking for when it broke", above), and the rescue
  system can put one back.
- **Code already in memory.** A rollback changes files. What is loaded stays
  loaded until you reboot.
- **Disk failure, without a backup.** Every object is hashed, so
  `GsCheck(GsVol('C'));` (or `glasssea.py check` from the host) finds
  damage, but a volume has one copy of each object. `GsBackup` makes a
  second volume on another disk, from which damaged objects (`GsRepair`),
  files, or the whole drive with its history can be brought back
  ([USING.md](USING.md), "A second copy").
- **Damage to something every state shares.** The kernel checks each file
  and directory it reads at boot against its hash, and stops rather than
  run one that does not match; the next boot then falls back like any other
  failed boot. That helps when the damage is in what changed since the last
  good boot. A damaged file that the last good state has too, the compiler
  for one, stops that boot as well, and it takes the rescue system to put
  the file back. The kernel binary itself is loaded by the boot code, which
  has no room to check it.
- Until the driver has loaded during a boot, the boot drive is read-only.
