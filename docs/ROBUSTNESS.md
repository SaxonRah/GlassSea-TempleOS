# What goes wrong with file systems, and what GlassSea does about it

File systems fail in a small number of well-known ways. This page goes
through them: what the failure is, where it is known from, what GlassSea
does, and which test holds it to that. The last section is what GlassSea
does not protect against.

## A crash in the middle of a write

**The failure.** The machine resets or loses power while the file system is
part-way through changing its own structures. FAT is left with lost or
cross-linked clusters and needs a repair tool; so was ext2. Journaling file
systems fixed their own structures but, for years, could still leave a
file that had just been saved empty or full of old data, because the
directory was updated before the contents were on the disk.

**GlassSea.** Nothing is overwritten except the head, which is kept in two
blocks that take turns (and a spare copy), each with a checksum. A change is: append the new contents, append the
new directories, then write one head. Until that last write the old state is
complete and current; after it the new one is. There is no moment in
between, and so nothing to repair: there is no fsck.

**Tested by.**
- `tests/torture_test.py`: TempleOS writes, deletes, snapshots, rolls back
  and compacts without pause, and is stopped at random moments. What is on
  the disk at each stop must pass `glasssea.py check`. The build does this
  40 times on a volume that is nearly always full.
- `tests/disc_test.py`, step 12: an installed system is reset four times
  while writing to and compacting the drive it runs from. It must boot each
  time, with the volume whole.

## Losing the block everything hangs from

**The failure.** A file system has a few blocks that everything else is found
from. Lose the superblock, or the start of the FAT, and intact files are out
of reach. ext keeps backup superblocks for that reason.

**GlassSea.** The head is that block. It is kept three times: the two slots
that take turns, and a spare in a different part of the disk, so that one
bad patch does not take all of them. If all three are lost anyway, even
with the boot block, `GsRecoverDrv` (or `glasssea.py recover` on another
computer) rebuilds the head by reading the log from end to end
([FORMAT.md](FORMAT.md), section 9). What a rollback, compaction or policy
change did to the head is written in the log for it.

**Tested by.**
- `tests/test_glasssea.py`: after nearly every step of every test, a copy
  of the volume has all three head copies wiped and is recovered; the head
  rebuilt must be the one that was lost. Also: mounting from the spare
  alone, a lost boot block, a write cut short.
- `tests/guest_test.py`: the same wipe-and-recover on every volume TempleOS
  wrote during the tests, among them one compacted many times with its log
  gone round the end; and TempleOS mounting a volume whose two slots are
  noise.
- `tests/guest_test.py`, write part: `GsRecover` on five volumes with
  their heads wiped, one of them without its boot block, must write the
  head that was wiped. `tests/disc_test.py`, step 14: the same for the
  drive an installed system boots from, done from the rescue system, after
  which it must boot.
- `tests/torture_test.py`: at each of its 40 random stops the head copies
  are wiped as well, and `recover` must still produce a volume that passes
  `check`. (Stopped between a write's objects and its head, that can be the
  state the write was making; the test reports how often it was exactly
  the head that was wiped.)

## Losing the disk

**The failure.** The disk dies, or is lost with the machine. No file system
on one disk survives that; RAID and backups exist for it.

**GlassSea.** `GsBackup(GsVol('C'),GsVol('E'));` makes a second GlassSea
drive hold everything the first does, snapshots included, and later runs
copy only what has changed ([USING.md](USING.md), "A second copy"). Each
object is checked against its hash as it is read, so damage is not copied:
the backup stops instead. The copy is an ordinary volume, and a backup from
it onto a new drive is the restore. It is not a mirror: it is as recent as
the last time it was run, which `GsBackupTo` makes every boot.

**Tested by.** `tests/test_glasssea.py`: a backup, a second run that writes
nothing, one changed file costing one file, history kept after the source
forgets it, a restore, and refusals of a volume that is something else or
too small. `tests/guest_test.py`, write part: the same from TempleOS, with
the copies compared with the original by hash. `tests/disc_test.py`, step
15: an installed system is backed up to a second hard disk, its drive is
erased and restored from the backup, and it must boot with the same files
and snapshots.

## A full disk that cannot be emptied

**The failure.** A file system that never overwrites needs free space to
delete, because deleting writes new directories. Fill it completely and it
is stuck: full, and unable to make room. Copy-on-write file systems are
known for this.

**GlassSea** had exactly this problem until it was tested for. Now:
- ordinary writes stop while an eighth of the volume is still free;
- deleting may use half of that, compaction all of it;
- compaction no longer needs room for a copy of everything. When space is
  short it cleans the log in parts ([FORMAT.md](FORMAT.md), section 9).

**Tested by.** The stress part of `tests/guest_test.py` fills a 3 MB volume
eight times over; each time writes must be refused, deleting and compacting
must succeed, and `GsCheck` must be clean. The torture test's volume spends
most of its time full.

## Silent corruption

**The failure.** A disk returns data that is not what was written, and the
file system passes it on. FAT, ext4 and NTFS do not checksum file contents.

**GlassSea.** Every object, file contents included, is stored with its
SHA-256, and the pointer to it carries the same hash. The library checks
every object it reads; a file that does not match its hash is not returned.
`GsCheck(GsVol('C'));` verifies the whole drive, and `glasssea.py check`
does the same from outside. With a backup, `GsRepair` puts back what was
found damaged: the copy's object with the same hash is the same object. The reader inside the kernel, which serves the
boot drive until the library has loaded, checks what it reads too: a boot
does not run a start-up file or compile from a directory that does not match
its hash. It stops, and the next boot falls back to the last state that
booted.

**Tested by.** `GsRepair` on a volume with a file's contents, a directory, a
snapshot and two headers damaged, on the host and (three of those) in
TempleOS: all must come back and the volume must pass its check; an object
the copy does not have must be reported and left. `GsCheck` against three
volumes damaged in different ways
(`tests/guest_test.py`, read part), where it must find what `glasssea.py
check` finds. `tests/disc_test.py`, step 9: one bit of the root directory
of an installed system is changed on the disk; the boot must stop, and the
boot after must come up in the last state that booted.

## An update that leaves the system unable to start

**The failure.** Not a file system failure, but the one TempleOS is most
exposed to, since it compiles itself from source at every boot.

**GlassSea.** A boot that does not finish is noticed, and the next one
starts from the last state that did; the same for a kernel that does not
start ([RECOVERY.md](RECOVERY.md)).

**Tested by.** `tests/disc_test.py`, steps 5 to 8, 10 and 11.

## Losing a file to a mistake

**The failure.** Overwriting or deleting the wrong file. On most file
systems it is gone.

**GlassSea.** Snapshots cost almost nothing and every one is a directory
under `/.snap`. Deleting removes a name, never contents.

**One real gap found and closed:** writing a file under the name of a
directory used to replace the directory and everything in it. It is now
refused.

**Tested by.** The drive and stress parts of `tests/guest_test.py`.

## Two programs at once

**The failure.** Two tasks change the file system at the same moment and
its in-memory structures are left inconsistent.

**GlassSea** had this bug: taking a snapshot while another task was writing
could free the same memory twice and stop TempleOS. Every public function
now takes the drive's lock ([INTERNALS.md](INTERNALS.md)).

**Tested by.** The stress part: four tasks write 40 files each while a
fifth takes snapshots and lists the directory. All 160 files must be right.

## Limits reached without warning

Names of 37 and 38 characters, files of 0, 1, 511, 512, 513 bytes and
across a 64 KB boundary, 1500 files in one directory, a directory 17 levels
down, a 6 MB file, 300 snapshots of one file, a recovery report about more
changes than its buffer holds: all in the stress part.

## What GlassSea does not protect against

- **A disk that dies, unless you have made a copy.** A volume holds one copy
  of everything. Hashes tell you a file is damaged; they cannot bring it
  back. `GsBackup` keeps a second volume on another disk in step, history
  included ([USING.md](USING.md), "A second copy"); it runs when you run it.
- **A disk that lies about what it has written.** The promise about crashes
  rests on writes reaching the disk in the order they were made.
- **A damaged kernel binary.** Everything else read at boot is checked
  against its hash, by the kernel's reader until the library has loaded and
  by the library after. The kernel binary is loaded before either, by 420
  bytes of boot code. If it is damaged enough not to start, the next boot
  loads the last good kernel.
- **A file bigger than the free space,** which compaction cannot move
  ([USING.md](USING.md), "When the drive is full").
- **Wear.** Rewriting a directory for every file written in it is a lot of
  writing. On a volume with thousands of files per directory, use batches.
- **Faulty memory, and bugs.** The tests are the answer to the second, and
  they have found real ones every time they were made harder.
