# GlassSea on-disk format, version 1

Three implementations follow this document: `glasssea.py` on the host (the
reference; `tests/` exercises it), `GlassSea/GlassSea.HC` inside TempleOS, and
the reader compiled into the kernel, `GlassSea/GsKernel.HC`. Where
they disagree with it or with each other, that is a bug.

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

- Changing part of a file on the disk. Files are written whole, which is
  how nearly all TempleOS code already writes them. `FOpen`/`FBlkWrite`
  work on a copy in memory that `FClose` writes as a new file.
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
    block 1        head slot A     these two and the spare are the only
    block 2        head slot B     blocks that are ever rewritten
    block 3        boot record     only on a volume TempleOS boots from (section 10)
    block 4        kernel table    likewise
    blocks 5-7     reserved
    block 8        spare head      a third copy of the head
    blocks 9-15    reserved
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
| 56     | 1    | `stamped`   | 1: every object header has its `volume` field set |
| 57     | 33   | reserved    |                                              |
| 90     | 420  | boot code   | On a volume TempleOS boots from (section 10) |
| 510    | 2    | `sig2`      | `0xAA55`                                     |

### Head slots (blocks 1 and 2)

The head is the single piece of mutable state. There are two slots so that an
update can never destroy the previous head: each update goes to the slot that
does *not* hold the current head. (A third copy is described below.)

| Offset | Size | Field    | Meaning                                           |
|-------:|-----:|----------|---------------------------------------------------|
| 0      | 8    | `magic`  | `"GSHEAD\0\0"`                                    |
| 8      | 8    | `seq`    | Goes up with every head update (by one, or by more after a write was abandoned: section 9) |
| 16     | 8    | `tail`   | First free block of the log                       |
| 24     | 48   | `root`   | Pointer to the current root directory             |
| 72     | 48   | `commit` | Pointer to the newest snapshot (null if none)     |
| 120    | 8    | `policy` | Snapshot policy bits (section 7)                  |
| 128    | 8    | `start`  | First block of the log (0 means 16; section 9)    |
| 136    | 8    | `wrap`   | Where the log goes round the end, or 0 (section 9) |
| 144    | 336  | reserved |                                                   |
| 480    | 32   | `check`  | SHA-256 of bytes 0 to 479 of this block           |

### The spare head (block 8)

Slots A and B are neighbours. On a disk whose real sectors are 4096 bytes
they are in the same one, and what damages one can damage the other. So every
head update is written a second time, the same 512 bytes, to block 8, which
is in the next such sector. Slot first, then the spare.

A volume written before the spare existed has zeros there, which is not a
valid head. Code from then ignores block 8 and leaves an old head in it; that
does no harm, because the newest valid copy is the one used.

**Mounting:** read the two slots and the spare, discard any whose `check` is
wrong, and use the one with the largest `seq`. If none is valid the volume is
not mountable until the head is rebuilt from the log (section 9, "Recovery").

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
| 24     | 8    | `seq`       | Higher than the head's `seq` when it was written; never lower than an earlier object's |
| 32     | 32   | `hash`      | Hash of the object                              |
| 64     | 32   | `hdr_check` | SHA-256 of bytes 0 to 63 of this block          |
| 96     | 8    | `volume`    | The boot block's `unique_id` (0: not recorded)  |
| 104    | 408  | reserved    |                                                 |

`volume` is there for recovery (section 9): formatting does not wipe the
disk, so objects of whatever volume was there before lie in the free space
until something is written over them. It is outside `hdr_check`, was
reserved before it existed, and nothing else reads it.

The payload starts at block `addr + 1` and is contiguous. A file's data can be
handed to a loader as "N blocks starting here", exactly as with RedSea.

Headers make the log self-describing. Starting at the head's `start`, a tool
can walk from object to object using `size` alone, which is what makes checking,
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
| 104    | 8    | `flags`    | Bit 0: made automatically. Bits 1, 2 and 8-15: head records (section 9) |
| 112    | 144  | `name`     | Zero-terminated label, free text                |
| 256    | 256  | `note`     | Zero-terminated text on what the snapshot is for |

Hash: SHA-256 of the payload with both `addr` fields set to zero. The name
and the note are therefore part of what the hash covers.

`note` was reserved, and zero, before notes existed. A commit written then
reads as one with an empty note, and code from then reads newer commits
correctly, ignoring the note.

Commits form a chain through `parent`, newest first, starting from the head's
`commit` pointer.

## 7. Operations

**Read a file.** Start at the head's `root`. For each path component, read the
tree, find the entry, follow it. Read the blob's payload. Verify hashes on the
way. `glasssea.py` and the HolyC library check every object they read against
the hash in the pointer that led to it. The reader inside the kernel, which
only serves the boot drive until the library has loaded, checks each object
against the hash in its own header.

**Write a file.**

1. Append the blob.
2. For each directory from the file's parent up to the root, append a new tree
   that is the old one with the changed entry replaced.
3. Write a new head (`root` = new root tree, `tail` advanced, `seq` raised) to the
   slot not currently in use.

If the new bytes hash to the same value as the entry being replaced, nothing is
written at all.

Delete and make-directory are the same procedure with a different edit to the
tree. (TempleOS has no rename call; it copies and deletes.)

Several changes can be written as one batch: the blobs are appended as they
come, each changed directory is appended once at the end, and one head write
makes all of it current. Copying TempleOS's `Adam` and `Kernel` trees (213
files) one write at a time leaves 639 superseded directory objects behind; as
a batch it leaves none. This is only a matter of when objects are written.

**Snapshot.** Append a commit whose `root` is the head's current `root` and
whose `parent` is the head's current `commit`; write a new head pointing at it.

**Snapshot policy.** The head's `policy` field says when snapshots are made
without being asked for:

| Bit | Meaning when set                                              |
|----:|---------------------------------------------------------------|
| 0   | Snapshot after every write (every single change is undoable)  |
| 1   | Snapshot after each successful boot (section 10)              |

With no bits set, snapshots happen only on request. The policy is chosen when
the volume is formatted and can be changed at any time, because it lives in the
head, which is rewritten on every write anyway. Changing it never invalidates
anything: both policies produce the same objects, only more or fewer commits.
Commits made automatically have `flags` bit 0 set, so listings can hide
them (`glasssea.py log` does, unless given `--all`).

With bit 0 set, a file write appends the blob, the trees and a commit, then
writes the head once, pointing at all of it.

**Roll back.** Take a snapshot of the current state first, unless the newest
snapshot is of that state already (so the rollback can itself be undone),
then write a new head whose `root` is the chosen commit's `root`. No data is
touched. (A head record is appended before the head: section 9, "Recovery".
The same before a change of policy.)

**Diff two roots.** Walk both trees in name order. Entries with equal hashes
are identical and are skipped without being opened, directories included.

## 8. Crash safety

The rule is: objects first, head last. A head is written only after everything
it points to is on disk.

- A crash before the head write leaves the old head valid. The half-written
  objects sit beyond `tail` and are overwritten by the next write.
- A crash during the head write damages only the slot being written. Its
  `check` fails, and mount uses the newest of the other slot and the spare,
  which both still hold the previous head: the spare is written after the
  slot.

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

A `start` of 0 is read as 16.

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

**In parts.** Copying everything needs free space for one copy of
everything kept. A volume fuller than that is cleaned a stretch at a time,
oldest first. One pass takes a stretch at the start of the log, copies the
reachable objects in it to the free end, writes anew every tree and commit
that points (directly or through others) at something that moved, leaves
every other object where it is, and writes one head with `start` moved past
the stretch. Objects that were not reachable are simply left behind. Each
pass is as safe as a whole compaction, and a volume between passes is an
ordinary volume. A pass needs free space for the objects it moves, so the
only thing that cannot be moved is an object larger than the free space.

**Keeping space free.** Because deleting appends directories and compaction
needs room to move things, an implementation should refuse ordinary writes
before a volume is completely full. `GlassSea.HC` keeps an eighth of the
volume free for deleting and compacting. This is behaviour, not format: a
volume filled to the last block by other means is still valid.

After compacting a boot volume, the boot record is rewritten with the new
addresses of its roots and the boot code is pointed at the kernel file's new
place. Both happen after the head write; until then they refer to the old
copies, which stay intact until the log has gone all the way round.

### Checking

Checking walks the log from `start` to `tail` by headers (going round at
`wrap`), verifies every header and payload hash, then walks from the head and
from every commit to confirm that each pointer lands on an object with the
right hash.

### Recovery

If no copy of the head can be read, the log still holds everything, and
`GsRecoverDrv` in TempleOS (`GsRecover` for a volume file) or `glasssea.py
recover` on the host rebuilds a head from it. It reads every block from 16
to the end and keeps each object whose header and contents match their
hashes (and whose `volume` is this volume's: see below).

**Which objects are the log.** The log is unbroken, object after object, and
`seq` never goes down along it. Recovery starts at the object with the
highest `seq` (the last such one in its run of objects) and walks backwards
for as long as both hold. If that reaches block 16 the log may have gone
round: the walk carries on from the object further up the volume with the
highest `seq` not above block 16's. Everything else is left out: what was
freed before `start`, and what a failed or interrupted write left past
`tail`. Two things keep that second kind apart from the log. After a write
is undone, and when a volume is mounted for writing and the block at `tail`
holds an object of this volume, `seq` is moved past the abandoned objects'
number, so what is written next never shares it. And the walk ends where
`seq` would go up.

**Which directory is the root.** A root is a tree no other tree points at. A
plain write, delete or batch leaves its new root as the last such tree in the
log, so after plain writes the newest one is the head's. The newest commit is
the head's `commit` in the same way.

Three things move the head without that being true: a rollback (the root is
an old tree again), compaction (every snapshot's root is copied, in another
order) and a change of policy (nothing is appended at all). Each of them
therefore appends a **head record** before it writes the head: an object of
type 3 with bit 1 of `flags` set, `root` and `parent` holding the head's
`root` and `commit`, bits 8-15 of `flags` holding the policy, and the name
`head`. Nothing points at a head record. It is not a snapshot, is not listed
as one, and compaction leaves it behind. Recovery starts from the newest head
record and applies the rule above to what was written after it.

A compaction pass appends a head record as it begins, too, with bit 2 of
`flags` set as well: the head as it is before the pass. If that is the
newest record, the pass did not finish; what follows it is copies the head
never pointed at, and the head is what the record says.

Code from before head records existed checks one as a healthy snapshot that
nothing points at. A volume that has never had one written (or that such
code has compacted since) is recovered by the rule for plain writes alone,
with the policy set to manual.

**The head's other fields.** `tail` is the block after the newest object in
the log. `start` is the oldest object still in use, and `wrap` follows from
the two. `seq` is higher than any found.

**What can differ from the head that was lost.** If a write was cut short and
the head was lost as well, the write's objects are the newest in the log.
When all of them were written, recovery gives the state that write was
making. When its root was not, its directories have no root above them, and
recovery passes over a newest directory that shares no name with the root
before it. `recover --list` shows every root directory found, newest first,
and `recover --root HASH` uses the one named (in TempleOS, the `list` and
`root` arguments of `GsRecoverDrv`).

**Other volumes' objects.** When the boot block says `stamped`, only objects
whose `volume` is the boot block's `unique_id` are used. A volume formatted
before that field existed is not `stamped`, and everything found is taken to
be its own; if the disk held another volume before it, `recover` may find
nothing whole or the wrong files, and `--root` then also chooses which
volume's log is used.

When block 0 has been lost with the heads, recovery writes a new one, taking
the volume to be the whole file it was given, and to be the one most of the
objects found belong to. If the disk held another volume before, that may be
the wrong one: `--list` shows which volume each root directory is of, and
`--root` settles it. The boot code is not rebuilt.

## 10. Booting

TempleOS's boot loader does not understand file systems: the kernel's block
address and length are patched into the boot code when the kernel is
installed. GlassSea works the same way:

- a blob's payload is contiguous and block-aligned, so "load N blocks from
  address A" loads a kernel;
- bytes 90 to 509 of the boot block, where TempleOS puts its boot code on a
  FAT32 partition, are free in a GlassSea boot block too, as are the three
  jump bytes at the start. Everything GlassSea stores there lies in bytes 3
  to 56.

The boot code GlassSea puts there (`GlassSea/GsBootHD.HC`) is TempleOS's own
with one step added in front, which uses the kernel table below. TempleOS's
unmodified boot code also boots a GlassSea partition, without that step.

A partition holding a volume has type byte 0x47 in the partition table.

Blobs are never overwritten, so the kernel a boot block points at stays valid
whatever is written afterwards, including newer kernels, until compaction
moves it; compaction then points the boot code at its new place.

Two more mutable blocks let a boot that does not finish be noticed and
undone: one for the files, one for the kernel.

### Boot record (block 3)

Written only on the volume actually being booted.

| Offset | Size | Field       | Meaning                                         |
|-------:|-----:|-------------|-------------------------------------------------|
| 0      | 8    | `magic`     | `"GSBOOT\0\0"`                                  |
| 8      | 8    | `pending`   | 1 from the start of a boot until it reports success |
| 16     | 8    | `boots`     | Count of successful boots                       |
| 24     | 48   | `good_root` | Pointer to the root directory of the last boot that succeeded |
| 72     | 48   | `try_root`  | Pointer to the root the boot in progress started from |
| 120    | 8    | `last_ok`   | `CDate` of the last success                     |
| 128    | 8    | `once`      | 1: the next boot is to run `once_root`, once. 2: that request has been used |
| 136    | 48   | `once_root` | Pointer to the root directory to run once       |
| 184    | 64   | `once_name` | What it was asked for as, for messages          |
| 248    | 232  | reserved    |                                                 |
| 480    | 32   | `check`     | SHA-256 of bytes 0 to 479                       |

The protocol:

1. **Kernel, when it mounts its boot volume.** If the record is valid,
   `pending` is 1, `good_root` differs from the head's `root`, and the
   object at `good_root` is still the directory the pointer describes, the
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

### Booting a snapshot once

A snapshot can be run for one boot without becoming current. The request is
`once` = 1 and `once_root` in the boot record, together with a boot block
whose patched kernel address is that of the snapshot's `/Kernel.BIN.C`, not
the current one.

1. **Boot code.** Nothing special: it sets `state` to 1 and loads the kernel
   its block points at, as on any boot.
2. **Kernel, when it mounts its boot volume.** If `once` is 1, set it to 2
   and write the record. Then, if the table's `state` is 1, use `once_root`
   as the root directory for this boot and leave `pending` alone. If `state`
   is 2 the boot code loaded the good kernel: the snapshot's kernel was tried
   and never got here, so carry on with step 1 of the boot record's protocol.
3. **Driver.** On a boot that is running `once_root`, serve that root and
   refuse every write. When start-up has finished, point the boot code back
   at the current kernel and set `state` to 0, and nothing else: the boot
   record's `good_root` and the table's `good_blk` stay as they were.

`once` is cleared before `once_root` is used, so the boot after is an
ordinary one whatever happens. If the once-only boot does not finish, that
next boot finds `state` not 0 and loads the good kernel; the driver sees
`once` = 2 beside `state` = 2, knows no kernel install failed, sets `state`
back to 0, and its usual step 2 points the boot code at the current kernel
again. Installing a kernel and compaction, which both rewrite the boot
block, drop a request that has not been used yet.

## 11. Choices made

- **Hash:** SHA-256, the full 32 bytes.
- **Snapshots:** when asked, after every write, or after each good boot; a
  setting in the head (section 7).
- **Names:** RedSea's 37 characters, so `CDirEntry` works unchanged. The
  reserved bytes in each entry leave room to extend it.
- **Block addresses** count from the start of the volume, so a volume is the
  same bytes in a file and on a partition.
