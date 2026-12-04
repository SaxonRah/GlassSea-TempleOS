# Testing

`python build.py` runs everything below except the host tests. To run parts
by hand:

## Host tests

    python -m unittest discover tests

`tests/test_glasssea.py`: the reference implementation against itself. No VM.
GitHub runs these on every push and pull request, on Linux and Windows
(`.github/workflows/host-tests.yml`).
After nearly every step it also wipes every copy of the head from a copy of
the volume and has `glasssea.py recover` rebuild it, which must give back
the head that was wiped.

## Guest tests

    python tests/guest_test.py

`tests/guest_test.py` runs the HolyC code inside a VM that is sitting at a
command prompt and compares it with the reference implementation. It loads
the repository's copy of the library first, so it tests your checkout.

| Part | What it checks |
| --- | --- |
| read | The guest reads a volume made on the host and must report the same hashes and files; `GsCheck` on that volume and on three copies damaged in different ways must count what `glasssea.py check` counts; a copy with both head slots overwritten must mount from the spare |
| write | The guest formats and changes volumes; the host pulls them out and runs `glasssea.py check`, then wipes the head copies and runs `glasssea.py recover`, which must rebuild the same head (this is done for every volume pulled out in the parts below too); `GsBackup` onto an empty volume, again, onto a volume holding something else, and from the copy onto a third volume, with the copies compared with the original by hash; `GsRecover` on copies of these volumes with their heads wiped, which must write the head that was wiped; `GsRepair` of three damaged objects from the backup |
| drive | The guest mounts a volume as a drive letter and uses it through `Copy`, `Del`, `FileRead`, `ExeFile` and so on; writes files block by block with `FOpen`, `FBlkWrite` and `FClose`; reads snapshots through `/.snap` and is refused writes there; `GsDiffFile`; `GsHist` against `glasssea.py hist`; that `GsBrowse` runs |
| partition | The guest uses a GlassSea partition, and the host checks the partition itself |
| stress (`--stress`) | Limits on names and sizes, a file against a directory of the same name, 1500 files in one directory, deep directories, a 6 MB file, four tasks writing while a fifth takes snapshots, 300 snapshots of one file, and a 3 MB volume filled, emptied and compacted eight times |

The VM is the one `TOS_VM` names (`build` during a build). `--scratch` is the
FAT32 drive for result files and `--part` the GlassSea partition; on a system
installed from the disc that is `--scratch D --part C`.

## Torture test

    python vm.py --vm build boot
    python tests/torture_test.py --stops 200 --mb 4

`tests/torture_test.py` is about crashes. Inside the VM a workload writes,
deletes, snapshots, rolls back and compacts a small volume without pause.
The host pauses the VM at random moments, copies the volume out exactly as
it is on the disk, and runs `glasssea.py check` on it: every such moment
must be a valid volume. Then the head copies are wiped from that copy and
`glasssea.py recover` must make a valid volume of it again. `--mb 4` makes
the volume small enough to be full most of the time, which is where
compaction has to work in parts.

## Disc test

    python tests/disc_test.py
    python tests/disc_test.py --layout only
    python tests/disc_test.py --quick

`tests/disc_test.py` does what a new user would: boots the disc in a blank VM
(`test`), drives the setup page, installs, and boots the result. Then, on
the installed system:

1. It is running from GlassSea and the volume passes `check`, on the host
   and with `GsCheck` inside TempleOS.
2. The guest tests.
3. **Start-up fall-back.** A start-up file is overwritten with one that does
   not compile. The next boot must not finish; the one after must come up in
   the last good state, keep the broken state as a snapshot, and name the
   changed file in its report.
4. **Compaction** of the boot volume, then a reboot.
5. **Kernel rebuild.** A function is added to the kernel source, the kernel
   is rebuilt with `GsKernel`, and after a reboot that function must exist.
6. **Kernel fall-back.** The kernel source is changed so the kernel hangs,
   and installed with TempleOS's own `BootHDIns`. The next boot must hang; the one after must be running the
   previous kernel, name the changed source file in its report, and
   `GsRestore` must bring the source back from a snapshot.
   **A damaged disk.** One bit of the root directory is changed on the disk.
   The next boot must stop: the kernel checks what it reads against its
   hash. The one after must come up in the last state that booted.
7. **Booting a snapshot once.** `GsBootOnce("installed")`: the next boot must
   be running the first snapshot's files and its kernel, refuse writes, and
   leave the head on disk exactly as it was; the boot after must be the
   current system. Then the same with the snapshot whose kernel hangs: that
   boot hangs, and the next must be the current system, with nothing taken
   for a failed kernel install.
8. **Power cuts.** The installed system is reset four times, without
   warning, while it writes to and compacts the drive it runs from. It must
   boot each time and the volume must be whole.
9. The rescue system boots and can use the GlassSea drive.
10. **A lost head.** From the rescue system every copy of drive C's head is
    overwritten, so C no longer mounts. `GsRecoverDrv` must list the root
    directories, write the same head again given one of them, and C must
    boot. In the "GlassSea only" layout the same is done from the install
    disc, after `GsDisks` has given the hard disk its letter.
11. **Losing the drive.** The VM gets a second hard disk. `GsDiskNew` makes
    it drive E, `GsBackup` copies C to it, C is erased, and after a reboot
    `GsDisks`, `GsBackup` the other way and `GsKernel('C')` bring it back:
    the same files and snapshots by hash, and C must boot. On the way,
    `GsBackupTo('E')` is set and a reboot must bring E up to date unasked.

`--quick` leaves out 3 to 8, 10 and 11. The "GlassSea only" layout has no FAT32 drive
for the guest tests' result files, so it is checked by booting it and
inspecting the volume from the host.

A failure names a screenshot in `build/`.
