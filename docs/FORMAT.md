# GlassSea on-disk format, version 1 (draft)

Status: draft. `glasssea.py` in the repository root implements this document
and `tests/` exercises it; where the two disagree, that is a bug in one of
them. `GlassSea/GlassSea.HC` implements it inside TempleOS, and `GlassSea/GsDrv.HC`
mounts a volume as a drive letter. Decisions taken so far are recorded
in section 11.

## 1. What GlassSea is

GlassSea is an append-only file system for TempleOS in which every object is
identified by the SHA-256 hash of its contents. Files and directories are never
modified in place. A write appends new objects to the end of the volume and
then moves one small pointer, the *head*, to the new root directory.

That gives four properties:

- **Snapshots are free.** A snapshot is one pointer to a root directory.
- **Rollback is instant and total.** Point the head at an older root.
- **Diffs are cheap.** Two directories with the same hash are identical, so a
  diff skips whole unchanged subtrees.
- **Corruption is detectable.** Everything read from disk can be checked
  against the hash that led to it.

It keeps what makes RedSea pleasant: 512-byte blocks, every file one contiguous
run of blocks, whole-file reads and writes, and directory entries a programmer
can read in a hex dump.

### Not in version 1

- Reclaiming space. The volume fills up and stays full until it is compacted
  (section 9).
- Partial file writes (`FOpen`/`FBlkWrite`). Files are written whole, which is
  how nearly all TempleOS code already writes them.
- Booting from GlassSea. Space is reserved for it (section 10).
- Hard links, permissions, or anything else RedSea does not have.

## 2. Conventions

- A **block** is 512 bytes. All integers are little-endian. `I64` is a signed
  64-bit integer, as in HolyC.
- A **block address** is a block number counted from the start of the volume,
  not from the start of the disk. A volume can therefore be copied byte for
  byte from a file to a partition without changing anything inside it. (RedSea
  uses absolute disk addresses and cannot be moved this way.)
- A **hash** is 32 bytes of SHA-256.
- Dates use TempleOS's `CDate` (8 bytes).
- Reserved bytes are written as zero and ignored when read.

## 3. Volume layout

    block 0        boot block      written once at format time
    block 1        head slot A     the only blocks that are ever rewritten
    block 2        head slot B
    blocks 3-15    reserved        (boot loader support, section 10)
    block 16 ...   the log         objects, appended one after another
    ... tail       free space

## 4. Pointers

Every reference from one thing to another is a 48-byte pointer:

| Offset | Size | Field  | Meaning                                         |
|-------:|-----:|--------|-------------------------------------------------|
| 0      | 8    | `addr` | Block address of the object's header block      |
| 8      | 8    | `size` | Payload size in bytes                           |
| 16     | 32   | `hash` | Hash of the object (section 6)                  |

A pointer with `addr` 0 is null. A pointer carries both the location and the
hash, so following one never needs a lookup table: go to `addr`, read, verify
against `hash`.

## 5. Boot block and head slots

### Boot block (block 0)

| Offset | Size | Field       | Value                                        |
|-------:|-----:|-------------|----------------------------------------------|
| 0      | 3    | `jump`      | Reserved for boot code                       |
| 3      | 1    | `signature` | `0x47` (`'G'`; RedSea uses `0x88` here)      |
| 4      | 4    | reserved    |                                              |
| 8      | 8    | `magic`     | `"GLASSSEA"`                                 |
| 16     | 8    | `version`   | 1                                            |
| 24     | 8    | `blocks`    | Size of the volume in blocks                 |
| 32     | 8    | `log_start` | 16                                           |
| 40     | 8    | `unique_id` | Random, set at format time                   |
| 48     | 8    | `created`   | `CDate`                                      |
| 56     | 454  | reserved    | Boot code may live here later                |
| 510    | 2    | `sig2`      | `0xAA55`                                     |

### Head slots (blocks 1 and 2)

The head is the single piece of mutable state. There are two slots so that an
update can never destroy the previous head: each update goes to the slot that
does *not* hold the current head.

| Offset | Size | Field    | Meaning                                           |
|-------:|-----:|----------|---------------------------------------------------|
| 0      | 8    | `magic`  | `"GSHEAD\0\0"`                                    |
| 8      | 8    | `seq`    | Increases by one with every head update           |
| 16     | 8    | `tail`   | First free block of the log                       |
| 24     | 48   | `root`   | Pointer to the current root directory             |
| 72     | 48   | `commit` | Pointer to the newest snapshot (null if none)     |
| 120    | 8    | `policy` | Snapshot policy bits (section 7)                  |
| 128    | 8    | `start`  | First block of the log (0 means 16; section 9)    |
| 136    | 8    | `wrap`   | Where the log goes round the end, or 0 (section 9) |
| 144    | 336  | reserved |                                                   |
| 480    | 32   | `check`  | SHA-256 of bytes 0 to 479 of this block           |

**Mounting:** read both slots, discard any whose `check` is wrong, and use the
one with the larger `seq`. If neither is valid the volume is not mountable
(a scan of the log can rebuild a head; see section 9).

## 6. Objects

The log is a sequence of objects. Each object is one **header block** followed
by its **payload**, padded with zeros to a whole number of blocks. The next
object starts immediately after.

### Header block

| Offset | Size | Field       | Meaning                                         |
|-------:|-----:|-------------|-------------------------------------------------|
| 0      | 8    | `magic`     | `"GSOBJECT"`                                    |
| 8      | 8    | `type`      | 1 = blob, 2 = tree, 3 = commit                  |
| 16     | 8    | `size`      | Payload size in bytes                           |
| 24     | 8    | `seq`       | The head `seq` this object was written under    |
| 32     | 32   | `hash`      | Hash of the object                              |
| 64     | 32   | `hdr_check` | SHA-256 of bytes 0 to 63 of this block          |
| 96     | 416  | reserved    |                                                 |

The payload starts at block `addr + 1` and is contiguous. A file's data can be
handed to a loader as "N blocks starting here", exactly as with RedSea.

Headers make the log self-describing. Starting at block 16, a tool can walk
from object to object using `size` alone, which is what makes checking,
recovery and compaction possible without trusting any directory.

### Blob (type 1)

A blob is the bytes of one file, exactly as TempleOS handed them to the file
system. For a `.Z` file that means the compressed bytes: compression stays
above the file system, where it is today.

Hash: SHA-256 of the payload.

### Tree (type 2)

A tree is one directory. The payload is an array of 128-byte entries, sorted by
name in plain byte order, with no gaps and no terminator (`size / 128` is the
entry count). There are no `.` and `..` entries; the driver synthesises them.

| Offset | Size | Field      | Meaning                                         |
|-------:|-----:|------------|-------------------------------------------------|
| 0      | 2    | `attr`     | RedSea attribute bits (`RS_ATTR_DIR` and so on) |
| 2      | 38   | `name`     | Zero-terminated, at most 37 characters          |
| 40     | 8    | `addr`     | Block address of the child's header             |
| 48     | 8    | `size`     | Child's payload size in bytes                   |
| 56     | 8    | `datetime` | `CDate`                                         |
| 64     | 32   | `hash`     | Hash of the child                               |
| 96     | 32   | reserved   |                                                 |

The first 64 bytes are laid out exactly like RedSea's on-disk directory entry,
with `addr` where RedSea has `clus`. The driver can copy them straight into a
`CDirEntry`.

Hash: SHA-256 of the payload **with every entry's `addr` field set to zero**.

This rule matters. A hash must say what an object *contains*, not where it
happens to be stored. With addresses left out, the same directory contents
always produce the same hash, on any volume, before and after compaction. That
is what lets a diff trust "same hash, same subtree".

An empty directory is a tree with `size` 0. Formatting a volume writes one such tree at
block 16 as the first root.

### Commit (type 3)

A commit is a named snapshot. The payload is one block:

| Offset | Size | Field      | Meaning                                         |
|-------:|-----:|------------|-------------------------------------------------|
| 0      | 48   | `root`     | Pointer to the root tree being snapshotted      |
| 48     | 48   | `parent`   | Pointer to the previous commit (null for first) |
| 96     | 8    | `datetime` | `CDate`                                         |
| 104    | 8    | `flags`    | Bit 0: made automatically                       |
| 112    | 144  | `name`     | Zero-terminated label, free text                |
| 256    | 256  | reserved   | Boot information lives here later               |

Hash: SHA-256 of the payload with both `addr` fields set to zero.

Commits form a chain through `parent`, newest first, starting from the head's
`commit` pointer.

## 7. Operations

**Read a file.** Start at the head's `root`. For each path component, read the
tree, find the entry, follow it. Read the blob's payload. Verify hashes on the
way (the driver may make verification optional for speed; the checker never
does).

**Write a file.**

1. Append the blob.
2. For each directory from the file's parent up to the root, append a new tree
   that is the old one with the changed entry replaced.
3. Write a new head (`root` = new root tree, `tail` advanced, `seq` + 1) to the
   slot not currently in use.

If the new bytes hash to the same value as the entry being replaced, nothing is
written at all.

Delete, rename and make-directory are the same procedure with a different edit
to the tree.

**Snapshot.** Append a commit whose `root` is the head's current `root` and
whose `parent` is the head's current `commit`; write a new head pointing at it.

**Snapshot policy.** The head's `policy` field says when snapshots are made
without being asked for:

| Bit | Meaning when set                                              |
|----:|---------------------------------------------------------------|
| 0   | Snapshot after every write (every single change is undoable)  |
| 1   | Snapshot after each successful boot (once booting is supported) |

With no bits set, snapshots happen only on request. The policy is chosen when
the volume is formatted and can be changed at any time, because it lives in the
head, which is rewritten on every write anyway. Changing it never invalidates
anything: both policies produce the same objects, only more or fewer commits.
Commits made by policy have `flags` bit 0 set, so listings can hide them and
compaction can thin them out (for example, keep every automatic commit from
the last day and one per day before that).

With bit 0 set, a file write appends the blob, the trees and a commit, then
writes the head once, pointing at all of it.

**Roll back.** Take a snapshot of the current state first (so the rollback can
itself be undone), then write a new head whose `root` is the chosen commit's
`root`. No data is touched.

**Diff two roots.** Walk both trees in name order. Entries with equal hashes
are identical and are skipped without being opened, directories included.

## 8. Crash safety

The rule is: objects first, head last. A head is written only after everything
it points to is on disk.

- A crash before the head write leaves the old head valid. The half-written
  objects sit beyond `tail` and are overwritten by the next write.
- A crash during the head write damages only the slot being written. Its
  `check` fails, and mount uses the other slot, which is the previous head.

There is no state in which the volume is unreadable because of an interrupted
write.

## 9. Space, checking and compaction

Nothing is ever freed in place. Each file write costs the blob plus one new
tree per directory level, so a volume fills faster than its visible contents
suggest. Space comes back through compaction.

### The log is a ring

The log occupies the blocks from the head's `start` up to `tail`. When an
object does not fit before the end of the volume, the log continues at block
16: the head's `wrap` then holds the block where the far part ends, and the
log is `start`..`wrap` followed by 16..`tail`. An object is never split
across the end. `wrap` is 0 when the log does not go round, and it can go
round at most once: free space is exactly the blocks not in the log, and an
append that would run into `start` fails with "volume full".

A volume written before this section existed has `start` 0, which means 16.

### Compaction

Compaction copies every object that can still be reached to the free end of
the log, children before parents so each copy can carry its children's new
addresses, and then writes one head: the new root and commit pointers, the
new `tail`, and `start` moved up to the first copy. That single write lets go
of every old object at once. Until it happens nothing has changed, so an
interrupted compaction costs nothing.

Reachable means: from the head's `root`; from every commit on the chain
starting at the head's `commit`; and, on a boot volume, from the roots in the
boot record.

No hash changes, because hashes never covered addresses. A copied tree is the
same bytes with different `addr` fields; a copied commit likewise.

**Forgetting history.** Compaction may keep only the newest N commits. The
oldest one kept is copied with its `parent` address set to 0 but the parent's
hash left in place. Its own hash is therefore unchanged, and so is every newer
commit's. A parent pointer with address 0 and a non-zero hash means "there was
more history; it has been dropped".

Compaction needs free space for one copy of everything kept.

After compacting a boot volume, the boot record is rewritten with the new
addresses of its roots and the boot code is pointed at the kernel file's new
place. Both happen after the head write; until then they refer to the old
copies, which stay intact until the log has gone all the way round.

### Checking

Checking walks the log from `start` to `tail` by headers (going round at
`wrap`), verifies every header and payload hash, then walks from the head and
from every commit to confirm that each pointer lands on an object with the
right hash.

**Recovery** (not implemented): if both head slots are lost, scan for the
commit or root tree with the highest `seq` and rebuild a head from it.

## 10. Booting

TempleOS's boot loader does not understand file systems: the kernel's block
address and length are patched into the boot code when the kernel is
installed. GlassSea supports that as it stands:

- a blob's payload is contiguous and block-aligned, so "load N blocks from
  address A" loads a kernel;
- bytes 90 to 509 of the boot block, where TempleOS puts its boot code on a
  FAT32 partition, are free in a GlassSea boot block too, as are the three
  jump bytes at the start. Everything GlassSea stores there lies in bytes 3
  to 55.

So TempleOS's own `BootHDIns` installs a kernel on a GlassSea partition
unchanged. A partition holding a volume has type byte 0x47 in the partition
table.

Blobs are never moved or overwritten, so the kernel a boot block points at
stays valid whatever is written afterwards, including newer kernels.

### Boot record (block 3)

A volume that TempleOS boots from keeps one more mutable block, so that a
boot which does not finish can be noticed and undone. It is written only for
the volume actually being booted.

| Offset | Size | Field       | Meaning                                         |
|-------:|-----:|-------------|-------------------------------------------------|
| 0      | 8    | `magic`     | `"GSBOOT\0\0"`                                  |
| 8      | 8    | `pending`   | 1 from the start of a boot until it reports success |
| 16     | 8    | `boots`     | Count of successful boots                       |
| 24     | 48   | `good_root` | Pointer to the root directory of the last boot that succeeded |
| 72     | 48   | `try_root`  | Pointer to the root the boot in progress started from |
| 120    | 8    | `last_ok`   | `CDate` of the last success                     |
| 128    | 352  | reserved    |                                                 |
| 480    | 32   | `check`     | SHA-256 of bytes 0 to 479                       |

The protocol:

1. **Kernel, when it mounts its boot volume.** If the record is valid,
   `pending` is 1, and `good_root` differs from the head's `root`, the
   previous boot failed after the files changed: use `good_root` as the root
   directory for this boot and leave the record alone. Otherwise set
   `pending` to 1, set `try_root` to the head's `root`, and write the record.
2. **Driver, when it attaches the boot volume after a fall-back.** Append a
   commit of the head's current root (the state that failed), then write a
   head whose `root` is `good_root`. From here the volume is in an ordinary
   state.
3. **Driver, when start-up has finished.** Set `pending` to 0 and `good_root`
   to the head's `root`, and write the record. If the policy has the "after
   each successful boot" bit and the root differs from the previous
   `good_root`, take a snapshot first.

A missing or invalid record means "no information": boot normally, and write
the first record at step 3. The record is not covered by any hash in the log
and holds nothing that cannot be recomputed, so losing it loses only the
ability to fall back once.

The kernel that makes this decision is itself loaded from the address in the
boot block, so the record cannot protect against a kernel that does not
start. That is the job of the kernel table.

### Kernel table (block 4)

Read and written by the boot block's own code, in 16-bit real mode, before
any kernel is loaded. It has no checksum: that code cannot compute one.

| Offset | Size | Field      | Meaning                                          |
|-------:|-----:|------------|--------------------------------------------------|
| 0      | 4    | `magic`    | `"GSKT"` (the boot code checks the first two bytes) |
| 4      | 2    | `state`    | 0 = the last boot finished; 1 = a boot has started with the current kernel; 2 = this boot is using the last good kernel |
| 6      | 2    | reserved   |                                                  |
| 8      | 8    | `good_blk` | Disk block where the last kernel that booted starts |
| 16     | 8    | `good_cnt` | Its length in blocks; 0 = none known             |

`good_blk` is an absolute disk address, like the kernel address patched into
the boot code, because that is all 16-bit code can use. The kernel it names
is a blob's payload; the blob may no longer be in any directory, so
compaction treats it as one more thing to keep.

The protocol:

1. **Boot code.** Read the table. If `magic` matches, `state` is not 0 and
   `good_cnt` is not 0, the kernel tried last never reported success: set
   `state` to 2 and load `good_cnt` blocks from `good_blk`. Otherwise set
   `state` to 1 and load the current kernel, whose address is patched into
   the boot code itself. In both cases write the table back first.
2. **Driver, when start-up has finished.** If `state` is 2, write the good
   kernel's bytes back as the kernel file, keeping the failed state as a
   snapshot. Then point the boot code at the kernel file, set `good_blk` and
   `good_cnt` to it, and set `state` to 0.

The verified hash of the good kernel is checked in step 2, when the driver
reads it back, not in step 1.

## 11. Decisions

1. ~~Hash function.~~ Decided: SHA-256, full 32-byte hashes.
2. ~~When snapshots happen.~~ Decided: configurable, see "Snapshot policy" in
   section 7.
3. ~~Name length.~~ Decided: RedSea's 37 characters, so `CDirEntry` works
   unchanged. The reserved bytes in each entry leave room to extend it.
4. ~~Default volume size.~~ Decided: 256 MB for the first stage, when GlassSea
   lives in a file on `C:`.

None of these are baked in deeply; all four can be revisited.

## 12. Build order

1. **Host tool first.** A Python `glasssea.py` that can format a volume, add
   files, list, read, snapshot, roll back, diff and check. It is the executable
   version of this document and the referee for everything after it.
2. **Read-only HolyC driver.** Mount a volume made by the host tool and read
   from it inside TempleOS (`Dir`, `Type`, `#include`).
3. **Writes, snapshots, rollback and diff in HolyC.** Every volume TempleOS
   writes must pass the host tool's check.
4. **A real partition.**
5. **Boot from GlassSea,** with fallback to the last snapshot that booted.

All five stages are done: a volume can live in a file on `C:` or fill a disk
partition, and moving between the two is a block-for-block copy that leaves
every hash unchanged. The drive
letter comes from `kpatch.py`, which adds an `FSt_GLASSSEA` type to the kernel
and routes its cases through function pointers set by `GsDrv.HC`.

Every file write changes each directory on the path to the root. Written one
at a time, that appends a fresh copy of each of them per write: copying
TempleOS's `Adam` and `Kernel` trees (213 files) that way left 639 superseded
directory objects behind. The HolyC library therefore groups changes into
batches (`GsBegin`/`GsEnd`): changed directories are kept in memory and each is
written once, followed by a single head update. This is purely a matter of
when objects are written; the on-disk format is unchanged.
