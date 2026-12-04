# How it works

The on-disk format is in [FORMAT.md](FORMAT.md). This page is about the code.

## The pieces

| File | What it is |
| --- | --- |
| `GlassSea/Sha256.HC` | SHA-256 |
| `GlassSea/GlassSea.HC` | The file system as a library over a volume: objects, trees, snapshots, diff, rollback, compaction, checking, backup. Works on a file or a partition. |
| `GlassSea/GsDrv.HC` | The driver: makes a volume a drive letter, the start-up fall-back, `GsKernel`, `GsCompactDrv`, `GsFmtDrv`, more hard disks (`GsDisks`, `GsDiskNew`), `GsBackupTo` |
| `GlassSea/GsBrowse.HC` | `GsBrowse` and `GsHist`: history as pages of links |
| `GlassSea/GsRecover.HC` | `GsRecover` and `GsRecoverDrv`: rebuild a lost head from the log |
| `GlassSea/GsRepair.HC` | `GsRepair`: put damaged objects back from a backup |
| `GlassSea/GsKernel.HC` | The small reader that is compiled into the kernel |
| `GlassSea/GsBootHD.HC` | The boot block code, with the kernel fall-back |
| `GlassSea/GsLoad.HC` | Loads all of the above at start-up |
| `GlassSea/GsInstall.HC` | The installer and its setup page (on the disc as `/Misc/OSInstall.HC`) |
| `GlassSea/GsDistro.HC` | Writes the disc |
| `kpatch.py` | The kernel patch |

## The kernel patch

TempleOS chooses between RedSea and FAT32 with `switch` statements compiled
into the kernel, so a third file system needs a rebuilt kernel. `kpatch.py`
makes the smallest change that allows it. It does not carry patched files:
it reads the stock sources from `TempleOS.ISO`, makes each edit by exact
match, and stops if anything is not as V5.03 has it.

- A new file system type, `FSt_GLASSSEA`, and a partition type byte, 0x47.
- At each place where the kernel chooses between RedSea and FAT32, a third
  case that calls through a function pointer (`fp_gs_file_read`,
  `fp_gs_file_write`, `fp_gs_files_find`, `fp_gs_file_find`, `fp_gs_cd`,
  `fp_gs_mk_dir`, `fp_gs_files_del`). Fifteen kernel files are touched.
- One new kernel file, `GlassSea/GsKernel.HC`, installed as
  `/Kernel/BlkDev/FileSysGlassSea.HC`.
- `FOpen`, `FBlkRead`, `FBlkWrite` and `FClose` hand a GlassSea file opened
  for writing to three functions in that file, which keep it in memory and
  write it whole when it is closed.
- `BootMHDIns` (the boot menu installer, in `/Adam`) accepts GlassSea
  partitions.
- `BootHDIns` (the kernel installer, also in `/Adam`), after writing
  TempleOS's boot code to a GlassSea partition, calls the driver's
  `GsKernelPost`, which puts back the boot code that can fall back to the
  last good kernel.

`build/kpatch/` holds the result after a build, to read or to diff against
the stock tree (`python redsea.py get TempleOS.ISO / src`).

## Two readers

TempleOS compiles most of itself from source files on the boot drive, so the
kernel has to read GlassSea before any loadable code exists. That is what the
in-kernel reader is for: it can find and read files, and keep a file opened
for block writes in memory until it is closed, nothing more. It checks
each object against the hash in its header and returns nothing for one that
does not match.

The pointers are filled in later in the boot, when `GsLoad.HC` loads the
library and driver into the Adam task. From then on the drive is writable.
`MakeHome.HC` includes it just before `HomeSys.HC`, which is what opens the
terminals, so nothing a user or `Once.HC` runs ever sees the read-only stage.
Because the driver is ordinary loaded HolyC, it can be edited and loaded
again without rebuilding the kernel; mounted drives are handed to the new
copy. It lives in Adam because the kernel calls into it from every task, so
it must not disappear when a window closes.

## Booting

TempleOS's boot loader does not understand file systems: the kernel's disk
address is patched into the boot block. GlassSea keeps the same bytes of its
first block free as FAT32 does, and a file's data is one contiguous run of
blocks, so this carries over.

`GsBootHD.HC` is TempleOS's boot block code with one step in front. Block 4
of the volume holds a small table: whether the last boot finished, and where
the last kernel that finished a boot is. The code marks the boot as started
before loading the kernel; if the previous boot never finished, it loads the
recorded kernel. It runs in 16-bit real mode in 420 bytes.

Block 3 holds the same idea for files: whether a boot is pending, and the
root of the last state that booted. The in-kernel reader mounts that root
instead of the newest when the previous boot never finished.

`GsBootOk` clears both marks. `MakeHome.HC` calls it after `HomeSys.HC`, so a
start-up file that does not compile stops the boot before it is reached. It
is also where a fall-back is made permanent and reported
([RECOVERY.md](RECOVERY.md)).

## Writing

Nothing is overwritten except the head: two blocks that take turns, and a
spare copy of whichever was written last. A write appends the file's blob,
then a new copy of each directory up to the root, then the head. A batch
(`GsBegin`/`GsEnd`) keeps changed directories in memory and appends each
once at the end.

Compaction copies every object still reachable to the free end of the log,
then moves the log's start with one head write. On a boot volume it also
keeps the states the fall-backs need, and points the boot code and boot menu
at the files' new places.

## A lost head, and a second copy

Both rest on the log describing itself. Every object has a header with its
type, size, hash, a sequence number and the volume's id, so the log can be
read without the head: `GsRecover.HC` does that when no copy of the head is
left, by the rules in [FORMAT.md](FORMAT.md), section 9. Where the newest
directory in the log is not the head's (after a rollback, a compaction pass,
a change of policy), the library appends a head record first, and recovery
starts from the newest of those.

`GsBackup` copies between two volumes by hash. It walks a snapshot's tree in
the source beside the newest tree in the copy, takes whatever has the same
hash from where the copy already has it, and appends the rest. Snapshots are
appended with their hashes unchanged, which works because a hash covers
contents and never addresses.

## More than one task

TempleOS tasks change places whenever one of them waits for the disk, so two
of them can be in the middle of GlassSea code at once. Every public function
in `GlassSea.HC` that reads or changes a mounted volume takes the drive's
lock, the same one the kernel's file functions take: `Foo()` is `FooU()`
with the lock held. The lock can be taken again by the task that holds it,
so these call each other freely.

## Snapshots as directories

`/.snap` is made up by the driver; nothing on disk changes for it. A
directory's "cluster" in TempleOS's terms is the block address of its tree
object. `/.snap` gets cluster 1, which is a head slot and so never a tree,
and each snapshot under it gets the address of that snapshot's root tree.
From there down the directories are real objects, so the ordinary code
serves them. Writes are refused by path.

## The disc

`GsDistro.HC` follows TempleOS's own `/Misc/DoDistro.HC`. The disc is a RedSea
ISO and boots as a live system, like the stock one. Its start-up loads
GlassSea, and `/Misc/OSInstall.HC` is `GsInstall.HC`: it partitions the disk,
formats `C:` with `GsFmtDrv`, copies the disc's tree as one batch, builds the
kernel with `C:` as its boot drive, installs the boot code, and optionally
installs a FAT32 copy on `D:` the way the stock installer does.

## HolyC notes for contributors

Things that cost time here:

- No `?:`, no `continue`, no function-like macros. Shifts bind tighter than
  `*`.
- `a && b` used as a value, as in `res=!Refuse(x) && Do(x);`, ran `Do` here
  even when the left side was false. Inside `if (...)` it skips it. Put calls
  that must not happen behind an `if`.
- A single dollar sign in a comment starts a document command and breaks the
  rest of the file. Write the word, or double it.
- Assembly labels cannot be defined twice, so an `asm` block needs an
  `#ifndef` guard to survive its file being loaded again.
- Global variables compiled at the command line are not zeroed.
- The compiler reads one token ahead, so an `#include` straight after a call
  on the same line is read before the call runs. End the statement with `;;`.
- The kernel is compiled ahead of time and warns about parentheses it does
  not need; everything else is compiled at load.
- Keys typed while TempleOS installs its mouse driver at boot are lost.
