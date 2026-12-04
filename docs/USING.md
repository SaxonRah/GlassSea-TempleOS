# Using GlassSea TempleOS

## Installing

Boot `TempleOS-GlassSea.ISO` in a VM with a blank hard disk (the README has
a QEMU command line; with this repository, `python vm.py install`). It starts
TempleOS straight from the disc, as the stock one does. Answer `y` to
"Install onto hard drive" for the setup page:

| Key | Setting | Choices |
| --- | --- | --- |
| `1` | Disk layout | GlassSea + rescue (default), or GlassSea only |
| `2` | Rescue size | 10, 25 (default) or 50 % of the disk |
| `3` | Snapshots | after each good boot (default), after every write, or only when you ask |
| `4` | Start-up tour | don't ask (default), or offer it |

`ENTER` installs, `ESC` leaves the disk alone. **Installing erases the whole
hard disk.**

- Drive `C:` becomes a GlassSea partition and TempleOS is installed on it.
- With the rescue layout, `D:` is a plain FAT32 TempleOS with the same
  kernel. It is entry 2 in the boot menu and can read, repair and roll back
  `C:` ([RECOVERY.md](RECOVERY.md)).
- A snapshot called `installed` is taken at the end.

TempleOS's own installer is still on the disc: `#include "::/Misc/OSInstallStock";`

After installing, boot from the hard disk: with plain QEMU, the same command
line without `-boot once=d`; with this repository, `python vm.py boot`
([TOOLS.md](TOOLS.md)). The boot menu offers drive C (and D, the rescue
system, if you chose that layout).

## Everyday use

Nothing changes. `C:` is a normal drive letter: `Dir`, `Cd`, `Copy`, `Del`,
`Ed`, `FileRead`, `FileWrite`, `#include` all work on it. The GlassSea
commands take the volume, which for drive C is `GsVol('C')`.

### Snapshots

    GsSnap(GsVol('C'),"before I break it");
    GsLog(GsVol('C'));                          // snapshots, newest first

A snapshot is a name for the state of every file at that moment. It costs
almost nothing: no file is copied.

A snapshot can carry a note, a line or two on what it is for, up to 255
characters. `GsLog` and `GsBrowse` show it under the snapshot:

    GsSnap(GsVol('C'),"new tick","Trying a 1000 Hz scheduler tick. KMain and Sched only.");

A snapshot is referred to by its name (the newest one, if several share it),
by `"~N"` for the Nth one back (`"~0"` is the newest), or `"head"` for the
files as they are now. `GsLog` shows every snapshot, including the unnamed
ones the "after every write" setting makes.

### What changed

    GsDiff(GsVol('C'),"before I break it");          // from then to now
    GsDiff(GsVol('C'),"installed","before I break it");

One line per file: `A` added, `D` deleted, `M` modified. Directories whose
hash is the same are not even opened, so this is fast on a whole system.

### Looking at old versions

Every snapshot is also a read-only directory under `/.snap`:

    Dir("C:/.snap");                                   // one directory per snapshot
    Ed("C:/.snap/installed/Kernel/KMain.HC.Z");        // the file as it was
    Copy("C:/.snap/installed/Home/*","C:/Home");       // bring files back
    #include "C:/.snap/before_I_break_it/Home/Test.HC"

So every TempleOS command works on history. A snapshot's directory has the
snapshot's name, with spaces and other characters that cannot be in a file
name turned into `_`. If a newer snapshot already has that name, or there is
no name, `~` and the first digits of the snapshot's hash are added (shown by
`Dir`). The references `GsDiff` takes work too: `C:/.snap/~1/...`. And the
other way round: every command that takes a snapshot also takes its
directory name, which is how to name one of two snapshots called the same.

`/.snap` does not show up in `Dir("C:/")`, so nothing that walks the whole
drive wanders into history. Nothing under it can be written.

What changed inside one file, line by line:

    GsDiffFile(GsVol('C'),"/Kernel/KMain.HC.Z","before I break it");

    -  12 old line 12, which went
    +  12 the line that is there now

A third argument compares against another snapshot and not the current
files. For a side-by-side review where you choose what to take, TempleOS's
own `Diff` works on a snapshot directory:

    Diff("C:/Kernel/KMain.HC.Z","C:/.snap/before_I_break_it/Kernel/KMain.HC.Z");

### History, to click through

    GsBrowse;

lists every snapshot of the drive you are on, newest first, with links, the
way TempleOS's own documents work:

- `[files]` lists the snapshot's directory. The files in that listing open
  when clicked, as in any `Dir`.
- `[changes]` shows what changed in that snapshot compared with the one
  before it. Each file there has `[old]` and `[new]` to open either version
  and `[lines]` for the line-by-line diff.
- `[roll back]` asks, then makes that snapshot current.

What a link opens is a window of its own; `ESC` closes it.

![GsBrowse, with the changes of one snapshot opened](browse.png)

The history of one file or directory:

    GsHist(GsVol('C'),"/Kernel/KMain.HC.Z");

    M now, not in a snapshot yet
      [open] [lines]
    M before_I_break_it  12/03/26 08:28:19
      [open] [lines]
    A installed  12/03/26 06:54:02
      [open]

One entry per snapshot in which it was added (`A`), modified (`M`) or deleted
(`D`). Snapshots in which it stayed the same are left out.

### Going back

    GsRollback(GsVol('C'),"before I break it");      // every file
    GsRestore(GsVol('C'),"/Kernel/KMain.HC.Z","before I break it");   // one file

`GsRollback` first takes a snapshot of the state it is leaving (called
`before rollback`), so a rollback can itself be undone. It changes the files
on disk; code already loaded into memory stays loaded until you reboot.

### Trying a snapshot without going back to it

    GsBootOnce("before I break it");

makes the next boot run that snapshot: its files and its kernel. Nothing is
rolled back. During that boot the drive is read-only, a window says which
snapshot this is, and your current files are untouched. Reboot, and you are
back in the current system.

That makes it a way to find out when something broke: boot older snapshots
until the problem is gone, then `GsDiff` the last bad one against the first
good one.

- `GsBootOnce;` with no name cancels a boot you asked for.
- If the snapshot does not manage to start, the boot after it is still the
  current system.
- From the rescue system, name the drive: `GsBootOnce("installed",'C');`
- A snapshot whose own copy of GlassSea is older than this command cannot be
  booted this way; `GsBootOnce` says so. Its files are still under `/.snap`.
- `GsBrowse` has a `[boot once]` link on every snapshot.

### When snapshots are taken by themselves

    GsPolicySet(GsVol('C'),0);                       // only when you ask
    GsPolicySet(GsVol('C'),GS_POLICY_ON_BOOT);       // after each successful boot
    GsPolicySet(GsVol('C'),GS_POLICY_EVERY_WRITE);   // after every write

"After each successful boot" names the snapshots `booted` and only takes one
when something changed since the last. "After every write" keeps every
version of every file, and the disk fills accordingly.

### Many files at once

    GsBegin(GsVol('C'));  CopyTree("T:/Demo","C:/Demo");  GsEnd(GsVol('C'));

In a batch each directory is written once at the end and not once per file.
Nothing in a batch is on disk until `GsEnd` returns; if it fails, the volume
is as it was at `GsBegin`.

## Rebuilding the kernel

Edit the sources in `C:/Kernel` and run:

    GsKernel;

That is `BootHDIns` with the build's questions about drives and ports
answered as they were when TempleOS was installed (the answers are in
`C:/GlassSea/KCfg.TXT`). Reboot to run the new kernel. If it does not start,
the next boot loads the one that was running before
([RECOVERY.md](RECOVERY.md)).

To answer the questions yourself, use `BootHDIns('C');` as on any TempleOS.
On a GlassSea drive it finishes by putting GlassSea's boot code back, so the
kernel it installs is protected in the same way. (`GsKernelIns('C');` is the
same thing and says whether that worked.)

The compiler and everything under `C:/Adam` are not part of the kernel
binary; they are compiled at every boot, so editing them needs no build step.

## Checking a volume

    GsCheck(GsVol('C'));

    Checking 43777 KB .....
    769 objects (680 files, 86 directories, 3 snapshots), 24 unreachable
    The volume is healthy.

reads every object on the drive and verifies it against its hash, then
follows every pointer from the current files and from every snapshot. It is
the same check `python glasssea.py check` makes from the host, and it works
on the drive TempleOS is running from; a fresh install takes some ten
seconds. A problem is reported with the path or the block it was found at.
"Unreachable" objects are not a problem: they are old versions that no
snapshot refers to any more, and compaction drops them. A line counting
"head records" may follow; those are notes GlassSea leaves itself in the
log, and are not a problem either. A copy of the head that cannot be read
is reported too; the next writes replace it.

## Reclaiming space

A GlassSea volume only grows until it is compacted. Compaction moves what
is still reachable and lets go of the rest. It is safe to interrupt, by a
reset or a power cut, at any moment.

    GsCompactDrv('C');        // keep every snapshot; drop what nothing refers to
    GsCompactDrv('C',5);      // also forget all but the newest 5 snapshots

How much comes back depends on history: a snapshot keeps its files alive.
The states the boot fall-back needs are always kept.

### When the drive is full

Deleting a file does not free its space: the file is still in every snapshot
that had it, and even with no snapshots its blocks only come back when the
drive is compacted. So "full" is dealt with in this order:

1. Delete what you do not need.
2. `GsCompactDrv('C',5);` with as small a number of snapshots as you can
   live with.

To make sure that always works, ordinary writes stop when an eighth of the
drive is still free. That eighth is what deleting and compacting work in; a
drive that fills to the last block could do neither. `GsFree(GsVol('C'))>>1`
is the free space in KB, and `GsReserve(GsVol('C'))>>1` the part of it that
is kept back.

When there is room, compaction copies everything in one go. When there is
not, it works through the drive in parts, oldest first, which takes longer
and reclaims the same. One thing can stop it: a single file bigger than the
free space. With the eighth kept free, that takes a file larger than a
sixteenth of the drive; delete it, or the snapshots that hold it, first.

## More GlassSea drives

    GsFmtDrv('D');                         // erases partition D, makes it GlassSea

It asks first. A partition made this way is attached under its own letter at
every boot.

A volume can also live in a file on any drive and be mounted as drive Q, R
or S (the letters TempleOS reserves for writable file-backed drives):

    GsClose(GsFmt("D:/Home/Vol.BIN.C",0x20000));                  // 64 MB
    GsMount("D:/Home/Vol.BIN.C");
    GsUnmount('Q');

The file must be contiguous, which on a FAT32 drive means a name ending in
`.C`.

## A second copy

Everything on a GlassSea drive is there once. For a copy, add a second hard
disk to the machine and run:

    GsDiskNew;                             // erases that disk: it becomes drive E
    GsBackup(GsVol('C'),GsVol('E'));

`GsDiskNew` finds the first hard disk that has no drive letter, asks, and
makes all of it one GlassSea drive. TempleOS only knows the drives its
kernel was built for, so after a reboot the second disk has no letter again:

    GsDisks;                               // gives such disks their letters back

(Put that line in `C:/Home/HomeSys.HC` to have it at every boot.)

E then holds what C holds: the current files and every snapshot, under the
same names and hashes, readable like any GlassSea drive (`E:/.snap`,
`GsLog`, `GsDiff`). Run it again whenever you like. Files are known by the
hash of their contents, so only what has changed since the last time is
copied, and a run with nothing new writes nothing.

- What is backed up is always a snapshot. If files have changed since the
  newest one, a snapshot called `backup` is taken on C first.
- The copy keeps snapshots that C has since forgotten (`GsCompactDrv` with
  a number to keep). To make room on the copy, compact it too.
- The copy has to be empty or an earlier backup of the same drive. A drive
  that holds anything else is refused, not written over. So is a copy that
  has been given snapshots of its own, so do not write to it by hand.
- If the copy runs out of room part-way, it is left as it was.
- The copy can be a volume file instead of a partition:
  `GsBackup(GsVol('C'),GsOpen("D:/Home/Copy.BIN.C",TRUE));`.

**By itself.** `GsBackupTo('E');` names E as the backup drive of the drive
TempleOS booted from and makes a backup. From then on, every time start-up
has finished, the drive is looked for and brought up to date; you do not
need `GsDisks` for it. The drive is known by its volume, not its letter. If
it is not there, the boot says so and carries on. `GsBackupTo(0);` stops it.
With the "only when you ask" snapshot setting, each such backup that finds
changed files leaves a snapshot called `backup`.

**Mending.** If `GsCheck` finds damage on C, and E is a backup of it:

    GsRepair(GsVol('C'),GsVol('E'));

puts back every damaged file, directory and snapshot that the backup has,
where it was, and says which it could not: those written since the last
backup. Run `GsCheck` again afterwards.

**Getting it back.** A backup in the other direction is the restore. Boot
the rescue system (or, on a new disk, install from the disc first, and
restore from its rescue system); then

    GsDisks;                               // the backup disk gets its letter
    GsFmtDrv('C');
    GsBackup(GsVol('E'),GsVol('C'));
    GsKernel('C');                         // builds C's kernel and makes it bootable

and C has the files and the history E had. One file is simpler: copy it
from `E:/` or `E:/.snap/NAME/`.

## Things to know

- A file cannot be written where a directory is, or a directory made where a
  file is; delete what is there first.
- Every write of a file writes its directory again, so a directory with
  thousands of files makes each write in it slower and uses space faster.
  `GsBegin`/`GsEnd` around many writes avoids that.
- Any number of tasks can use a GlassSea drive, and the GlassSea commands,
  at the same time.
- Files are written whole. A file opened for block writes (`FOpen` with
  `"w"` or `"w+"`) is kept in memory: `FBlkRead` and `FBlkWrite` work on that
  copy, and `FClose` writes it as one new file. So `::/Demo/Dsk/DataBase.HC`
  and the like run unchanged, with three differences from RedSea. Nothing
  is on the disk until `FClose`, and a file never closed is never written.
  The file has to fit in memory. And every `FClose` after a change writes
  the whole file again, so a big file changed a block at a time fills the
  drive quickly: that is what keeping every version costs for such a file.
- File names are limited to 37 characters, as on RedSea.
- After editing the library in `C:/GlassSea`,
  `Adam("#include \"::/GlassSea/GsLoad\"");` loads the new code without a
  reboot. Mounted drives are handed over to it.
- `python glasssea.py` on the host reads the same format
  ([TOOLS.md](TOOLS.md)).
