"""Tests for the GlassSea reference implementation. Run: python -m unittest discover tests"""
import os, subprocess, sys, tempfile, unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, ROOT)
import glasssea as gs

BLK = 512


class Case(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.vol = os.path.join(self.dir.name, "t.gs")
        self.src = os.path.join(self.dir.name, "src")
        os.makedirs(os.path.join(self.src, "Sub"))
        self.write("Hello.HC", '"Hello\\n";\n')
        self.write("Sub/Note.TXT", "note")
        self.write("Sub/Big.BIN", os.urandom(5000))
        self.run_ok("mkfs", self.vol, "--size", "8M")

    def tearDown(self):
        self.dir.cleanup()

    def write(self, rel, data):
        with open(os.path.join(self.src, *rel.split("/")), "wb") as f:
            f.write(data if isinstance(data, bytes) else data.encode())

    def run_gs(self, *args):
        return subprocess.run([sys.executable, os.path.join(ROOT, "glasssea.py"), *args], capture_output=True)

    def run_ok(self, *args):
        r = self.run_gs(*args)
        self.assertEqual(r.returncode, 0, r.stderr.decode(errors="replace"))
        return r.stdout

    def healthy(self, recovers=True):
        out = self.run_ok("check", self.vol).decode()
        self.assertIn("volume is healthy", out)
        if recovers:
            self.recovers()
        return out

    def recovers(self, wipe=(1, 2, 8)):
        """With every copy of the head gone, recover must rebuild the same one."""
        want, copy = self.state(), os.path.join(self.dir.name, "copy.gs")
        with open(self.vol, "rb") as f, open(copy, "wb") as g:
            g.write(f.read())
            for blk in wipe:
                g.seek(blk * BLK)
                g.write(bytes(BLK))
        if 0 not in wipe:
            self.assertIn(b"recover", self.run_gs("ls", copy).stderr)      # it does not mount
        out = self.run_ok("recover", copy).decode()
        self.assertIn("volume is healthy", out)
        got = gs.Volume(copy)
        got.f.close()
        self.assertEqual((got.root, got.commit, got.policy), (want.root, want.commit, want.policy), out)
        self.assertEqual(self.run_ok("ls", copy, "-r"), self.run_ok("ls", self.vol, "-r"))
        self.assertGreater(got.seq, want.seq)
        return copy

    def state(self):
        v = gs.Volume(self.vol)
        v.f.close()
        return v

    def poke(self, offset, data):
        with open(self.vol, "r+b") as f:
            f.seek(offset)
            f.write(data)

    def test_roundtrip(self):
        self.run_ok("put", self.vol, self.src, "/")
        self.assertEqual(self.run_ok("cat", self.vol, "Hello.HC"), b'"Hello\\n";\n')
        with open(os.path.join(self.src, "Sub", "Big.BIN"), "rb") as f:
            self.assertEqual(self.run_ok("cat", self.vol, "Sub/Big.BIN"), f.read())
        self.healthy()

    def test_unchanged_put_writes_nothing(self):
        self.run_ok("put", self.vol, self.src, "/")
        before = self.state()
        self.assertEqual(self.run_ok("put", self.vol, self.src, "/").strip(), b"no changes")
        after = self.state()
        self.assertEqual((before.tail, before.seq), (after.tail, after.seq))

    def test_snapshot_diff_rollback(self):
        self.run_ok("put", self.vol, self.src, "/")
        self.run_ok("snap", self.vol, "one")
        self.write("Hello.HC", '"Changed\\n";\n')
        self.write("New.HC", "1;")
        self.run_ok("put", self.vol, self.src, "/")
        self.run_ok("rm", self.vol, "Sub/Note.TXT")
        self.assertEqual(self.run_ok("diff", self.vol, "one").splitlines()[:3],
                         [b"M Hello.HC", b"A New.HC", b"D Sub/Note.TXT"])
        self.assertEqual(self.run_ok("cat", self.vol, "Hello.HC", "--at", "one"), b'"Hello\\n";\n')
        self.run_ok("rollback", self.vol, "one")
        self.assertEqual(self.run_ok("cat", self.vol, "Hello.HC"), b'"Hello\\n";\n')
        self.assertEqual(self.run_ok("diff", self.vol, "one"), b"")
        # the rollback itself is undoable: the pre-rollback state was snapshotted
        self.assertEqual(self.run_ok("cat", self.vol, "New.HC", "--at", "~0"), b"1;")
        self.healthy()

    def test_every_write_policy(self):
        self.run_ok("policy", self.vol, "every-write")
        self.run_ok("put", self.vol, os.path.join(self.src, "Hello.HC"), "A/B/Hello.HC")
        self.run_ok("put", self.vol, os.path.join(self.src, "Hello.HC"), "C.HC")
        self.assertEqual(len(self.run_ok("log", self.vol, "--all").splitlines()), 2)
        # only the empty root made by mkfs is unreachable; every later state is in a snapshot
        self.assertIn(" 1 unreachable", self.healthy())

    def test_hashes_do_not_depend_on_addresses(self):
        self.run_ok("put", self.vol, self.src, "/")
        other = os.path.join(self.dir.name, "o.gs")
        self.run_ok("mkfs", other, "--size", "8M")
        self.run_ok("put", other, os.path.join(self.src, "Sub", "Big.BIN"), "Junk.BIN")   # shift every address
        self.run_ok("rm", other, "Junk.BIN")
        self.run_ok("put", other, self.src, "/")
        a, b = self.state(), gs.Volume(other)
        b.f.close()
        self.assertNotEqual(a.root[0], b.root[0])
        self.assertEqual(a.root[2], b.root[2])

    def test_torn_head_falls_back_to_previous(self):
        self.run_ok("put", self.vol, os.path.join(self.src, "Hello.HC"), "A.HC")
        self.run_ok("put", self.vol, os.path.join(self.src, "Hello.HC"), "B.HC")
        newest = self.state().slot
        self.poke(newest * BLK + 100, b"\xff\xff\xff\xff")           # damage the newest head slot
        self.assertIn("B.HC", self.run_ok("ls", self.vol).decode())   # the spare copy has it
        self.assertIn("cannot be read: " + "AB"[newest - 1], self.healthy())
        self.poke(8 * BLK + 100, b"\xff\xff\xff\xff")                # and the spare: the head before it
        names = self.run_ok("ls", self.vol).decode()
        self.assertIn("A.HC", names)
        self.assertNotIn("B.HC", names)
        self.healthy(recovers=False)                                  # (recover would find B.HC: it was written)

    def test_spare_head_alone_mounts_and_writes_heal(self):
        self.run_ok("put", self.vol, self.src, "/")
        self.run_ok("snap", self.vol, "one")
        want = self.state()
        self.poke(1 * BLK, os.urandom(2 * BLK))                       # both slots, as one bad 4K sector would
        got = self.state()
        self.assertEqual((got.root, got.commit, got.seq), (want.root, want.commit, want.seq))
        self.assertIn("cannot be read: A, B", self.healthy())
        self.run_ok("put", self.vol, os.path.join(self.src, "Hello.HC"), "More.HC")
        self.run_ok("put", self.vol, os.path.join(self.src, "Hello.HC"), "Most.HC")
        self.assertNotIn("cannot be read", self.healthy())

    def test_recover_after_rollback_policy_and_compaction(self):
        self.run_ok("put", self.vol, self.src, "/")
        self.run_ok("snap", self.vol, "one")
        self.run_ok("put", self.vol, os.path.join(self.src, "Hello.HC"), "Two.HC")
        self.run_ok("snap", self.vol, "two")
        self.run_ok("rollback", self.vol, "one")                      # the head is an old directory again
        self.healthy()
        self.run_ok("policy", self.vol, "on-boot")
        self.healthy()
        self.run_ok("put", self.vol, os.path.join(self.src, "Hello.HC"), "Three.HC")
        self.healthy()
        self.run_ok("compact", self.vol, "--keep", "1")               # everything is copied, in another order
        self.healthy()
        self.run_ok("rm", self.vol, "Three.HC")
        self.run_ok("rm", self.vol, "Sub")
        self.healthy()

    def test_recover_rebuilds_the_boot_block(self):
        self.run_ok("put", self.vol, self.src, "/")
        self.run_ok("snap", self.vol, "one")
        copy = self.recovers(wipe=range(16))                          # the start of the volume overwritten
        self.assertEqual(self.run_ok("cat", copy, "Sub/Note.TXT"), b"note")
        self.run_ok("put", copy, os.path.join(self.src, "Hello.HC"), "After.HC")
        self.assertIn("volume is healthy", self.run_ok("check", copy).decode())

    def test_recover_passes_over_a_write_cut_short(self):
        self.run_ok("put", self.vol, self.src, "/")
        want = self.state()
        self.run_ok("put", self.vol, os.path.join(self.src, "Hello.HC"), "Sub/Deep/New.HC")
        self.poke(self.state().root[0] * BLK, bytes(BLK))             # as if the new root was never written
        for blk in (1, 2, 8):
            self.poke(blk * BLK, bytes(BLK))
        out = self.run_ok("recover", self.vol).decode()
        self.assertIn("does not look like a root directory", out)
        self.assertEqual(self.state().root[2], want.root[2])
        listed = self.run_ok("recover", self.vol, "--list").decode()
        self.assertIn(want.root[2].hex()[:12], listed)
        self.assertIn(b"mounts as it is", self.run_gs("recover", self.vol).stderr)   # nothing to do now

    def test_recover_leaves_out_what_was_on_the_disk_before_a_format(self):
        self.fill(3, 300000)                                          # an old volume, well used
        old = self.state()
        with open(self.vol, "rb") as f:
            image = bytearray(f.read())
        self.run_ok("mkfs", self.vol, "--size", "8M")                 # a new one over it; mkfs starts a new file,
        new = self.state()
        with open(self.vol, "r+b") as f:                              # so put the old objects back where
            f.seek(32 * BLK)                                          # nothing new has been written
            f.write(image[32 * BLK:])
        self.run_ok("put", self.vol, os.path.join(self.src, "Hello.HC"), "New.HC")
        self.assertGreater(old.seq, self.state().seq)                 # the old ones look newer
        copy = self.recovers()
        self.assertEqual(self.run_ok("ls", copy).decode().split()[4::5], ["New.HC"])
        self.assertNotEqual(new.uid, old.uid)
        want = self.state()
        self.poke(0, bytes(16 * BLK))                                 # with the boot block gone too, the volume
        listed = self.run_ok("recover", self.vol, "--list").decode()  # cannot be known; the list shows both,
        self.assertIn(f"volume {new.uid & 0xFFFFFFFF:08x}", listed)
        self.assertIn(f"volume {old.uid & 0xFFFFFFFF:08x}", listed)
        self.run_ok("recover", self.vol, "--root", want.root[2].hex()[:12])   # and naming a root settles it
        got = self.state()
        self.assertEqual((got.root, got.uid), (want.root, want.uid))
        self.assertEqual(self.run_ok("ls", self.vol).decode().split()[4::5], ["New.HC"])
        self.assertIn("volume is healthy", self.run_ok("check", self.vol).decode())

    def heads(self, put=None):
        with open(self.vol, "r+b") as f:
            if put:
                f.write(put)
            f.seek(0)
            return f.read(16 * BLK)

    def test_recover_after_a_compaction_cut_short(self):
        self.run_ok("put", self.vol, self.src, "/")
        self.run_ok("snap", self.vol, "one")
        self.fill(3, 100000)
        self.run_ok("snap", self.vol, "two")
        self.run_ok("put", self.vol, os.path.join(self.src, "Hello.HC"), "Later.HC")
        want, before = self.state(), self.heads()
        self.run_ok("compact", self.vol)
        done = self.state()
        self.heads(before)                                           # every copy made, the head never written
        self.assertEqual(self.state().root, want.root)
        self.poke((done.tail - 2) * BLK, bytes(BLK))                  # and the record that ends the pass not there
        self.recovers()                                               # either: the copies are not the head
        with open(self.vol, "r+b") as f:
            for blk in (1, 2, 8):
                f.seek(blk * BLK)
                f.write(bytes(BLK))
        self.run_ok("recover", self.vol)
        self.assertEqual(self.state().root, want.root)

    def test_recover_after_an_interrupted_write_and_another_write(self):
        self.run_ok("put", self.vol, os.path.join(self.src, "Hello.HC"), "First.HC")
        before = self.heads()
        os.makedirs(os.path.join(self.src, "New"))
        self.write("New/A.BIN", os.urandom(3000))
        self.write("New/B.TXT", "short")
        self.run_ok("put", self.vol, os.path.join(self.src, "New"), "/")       # A, B, the root: one write,
        self.heads(before)                                                    # and its head never arrived
        cut = self.state()
        self.run_ok("put", self.vol, os.path.join(self.src, "New", "A.BIN"), "A.BIN")   # lands exactly on its start
        self.assertGreater(self.state().seq, cut.seq + 1)                     # numbered past what was left there
        self.healthy()
        self.assertEqual(self.run_ok("ls", self.vol).decode().split()[4::5], ["A.BIN", "First.HC"])

    def test_recover_can_be_told_which_root(self):
        self.run_ok("put", self.vol, os.path.join(self.src, "Hello.HC"), "A.HC")
        old = self.state().root[2]
        self.run_ok("put", self.vol, os.path.join(self.src, "Hello.HC"), "B.HC")
        for blk in (1, 2, 8):
            self.poke(blk * BLK, bytes(BLK))
        self.run_ok("recover", self.vol, "--root", old.hex()[:10])
        self.assertEqual(self.state().root[2], old)
        self.assertNotIn("B.HC", self.run_ok("ls", self.vol).decode())

    def test_garbage_past_tail_is_ignored(self):
        self.run_ok("put", self.vol, self.src, "/")
        self.poke(self.state().tail * BLK, os.urandom(4096))  # an interrupted write
        self.healthy()
        self.run_ok("put", self.vol, os.path.join(self.src, "Hello.HC"), "After.HC")
        self.healthy()

    def test_corruption_is_detected(self):
        self.run_ok("put", self.vol, self.src, "/")
        v = gs.Volume(self.vol)
        e = v.lookup(v.root, "Sub/Big.BIN")
        v.f.close()
        self.poke((e.addr + 1) * BLK + 10, b"\x00\x01\x02\x03")
        self.assertNotEqual(self.run_gs("cat", self.vol, "Sub/Big.BIN").returncode, 0)
        r = self.run_gs("check", self.vol)
        self.assertEqual(r.returncode, 1)
        self.assertIn(b"do not match their hash", r.stdout)

    def fill(self, rounds, size):
        for i in range(rounds):                               # every round supersedes the last one
            self.write("Churn.BIN", os.urandom(size))
            self.run_ok("put", self.vol, os.path.join(self.src, "Churn.BIN"), "Dir/Churn.BIN")

    def test_compact_reclaims_and_keeps_everything(self):
        self.run_ok("put", self.vol, self.src, "/")
        self.run_ok("snap", self.vol, "one")
        self.fill(5, 200000)
        self.run_ok("snap", self.vol, "two")
        before = self.state()
        listing = self.run_ok("ls", self.vol, "-r")
        self.run_ok("compact", self.vol)
        after = self.state()
        self.assertLess(after.live_blocks(), before.live_blocks() // 2)
        self.assertEqual(after.root[2], before.root[2])           # same contents, same hashes
        self.assertEqual(after.commit[2], before.commit[2])
        self.assertNotEqual(after.root[0], before.root[0])        # at new addresses
        self.assertEqual(self.run_ok("ls", self.vol, "-r").split()[4::5], listing.split()[4::5])
        self.assertEqual(self.run_ok("cat", self.vol, "Hello.HC", "--at", "one"), b'"Hello\\n";\n')
        self.assertIn(" 0 unreachable", self.healthy())

    def test_snapshot_notes(self):
        self.run_ok("put", self.vol, self.src, "/")
        self.run_ok("snap", self.vol, "plain")
        self.run_ok("snap", self.vol, "noted", "--note", "why this one exists")
        self.assertIn("why this one exists", self.run_ok("log", self.vol).decode())
        self.assertEqual(self.notes(), ["why this one exists", ""])
        before = self.state().commit
        self.fill(3, 100000)
        self.run_ok("compact", self.vol)                   # copies commits: the note must come along
        self.assertEqual(self.notes(), ["why this one exists", ""])
        self.assertEqual(self.state().commit[2], before[2])
        self.healthy()
        self.poke((self.state().commit[0] + 1) * 512 + 256, b"W")   # the note is covered by the snapshot's hash
        self.assertIn("contents do not match their hash", self.run_gs("check", self.vol).stdout.decode())

    def notes(self):
        v = gs.Volume(self.vol)
        out = [c["note"] for c in v.commits()]
        v.f.close()
        return out

    def test_compact_keep_forgets_old_snapshots(self):
        self.run_ok("put", self.vol, self.src, "/")
        self.run_ok("snap", self.vol, "one")
        self.fill(3, 200000)
        self.run_ok("snap", self.vol, "two")
        newest = self.state().commit[2]
        self.run_ok("compact", self.vol, "--keep", "1")
        self.assertEqual(self.state().commit[2], newest)          # the kept snapshot keeps its hash
        log = self.run_ok("log", self.vol).decode()
        self.assertIn("two", log)
        self.assertNotIn("one", log)
        self.assertIn(" 0 unreachable", self.healthy())

    def test_log_wraps_round_the_end(self):
        wrapped = False
        for i in range(12):                                       # 8 MB volume, ~1.2 MB of churn a round
            self.fill(3, 400000)
            wrapped = wrapped or bool(self.state().wrap)
            self.healthy()
            self.run_ok("compact", self.vol, "--keep", "0")
            wrapped = wrapped or bool(self.state().wrap)
            self.healthy()
            with open(os.path.join(self.src, "Churn.BIN"), "rb") as f:
                self.assertEqual(self.run_ok("cat", self.vol, "Dir/Churn.BIN"), f.read())
        self.assertTrue(wrapped, "the log never went round the end of the volume")

    def test_backup(self):
        dst = os.path.join(self.dir.name, "b.gs")
        self.run_ok("mkfs", dst, "--size", "8M")
        self.run_ok("put", self.vol, self.src, "/")
        self.run_ok("snap", self.vol, "one", "--note", "the first")
        self.run_ok("put", self.vol, os.path.join(self.src, "Hello.HC"), "Two.HC")
        self.run_ok("snap", self.vol, "two")
        self.run_ok("put", self.vol, os.path.join(self.src, "Hello.HC"), "Loose.HC")   # not in a snapshot yet

        def same():
            a, b = self.state(), gs.Volume(dst)
            b.f.close()
            self.assertEqual((a.root[1:], a.commit[1:]), (b.root[1:], b.commit[1:]))    # same hashes
            self.assertIn("volume is healthy", self.run_ok("check", dst).decode())
            return b
        self.assertIn("3 snapshot(s) copied", self.run_ok("backup", self.vol, dst).decode())   # two and the one it took
        b = same()
        self.assertEqual(self.run_ok("log", dst).decode().split("\n")[1:], self.run_ok("log", self.vol).decode().split("\n")[1:])
        self.assertEqual(self.run_ok("cat", dst, "Sub/Note.TXT", "--at", "one"), b"note")
        self.assertIn("already up to date", self.run_ok("backup", self.vol, dst).decode())
        self.assertEqual(same().seq, b.seq)                                 # and nothing was written

        self.write("Sub/Big.BIN", os.urandom(40000))                        # one file changes: one file is copied
        self.run_ok("put", self.vol, self.src, "/")
        used = gs.Volume(dst)
        used.f.close()
        self.run_ok("backup", self.vol, dst)
        grew = (same().live_blocks() - used.live_blocks()) * BLK
        self.assertLess(grew, 40000 + 8 * BLK)
        self.assertGreater(grew, 40000)

        self.run_ok("compact", self.vol, "--keep", "1")                     # the source forgets its history;
        self.run_ok("put", self.vol, os.path.join(self.src, "Hello.HC"), "Later.HC")
        self.run_ok("backup", self.vol, dst)
        same()
        log = self.run_ok("log", dst).decode()                              # the backup does not
        self.assertIn("one", log)
        self.assertIn("the first", log)
        self.assertNotIn("one", self.run_ok("log", self.vol).decode().replace("the first", ""))

        new = os.path.join(self.dir.name, "n.gs")                           # restoring is a backup the other way
        self.run_ok("mkfs", new, "--size", "8M")
        self.run_ok("backup", dst, new)
        self.assertEqual(self.run_ok("ls", new, "-r").split()[4::5], self.run_ok("ls", self.vol, "-r").split()[4::5])
        self.assertEqual(self.run_ok("log", new), self.run_ok("log", dst))

    def test_backup_refuses_a_volume_that_is_something_else(self):
        dst = os.path.join(self.dir.name, "b.gs")
        self.run_ok("mkfs", dst, "--size", "8M")
        self.run_ok("put", dst, os.path.join(self.src, "Hello.HC"), "Mine.HC")
        self.run_ok("put", self.vol, self.src, "/")
        r = self.run_gs("backup", self.vol, dst)
        self.assertIn(b"not a backup of this volume", r.stderr)
        self.assertIn("Mine.HC", self.run_ok("ls", dst).decode())
        self.run_ok("mkfs", dst, "--size", "8M")
        self.run_ok("backup", self.vol, dst)
        self.run_ok("snap", dst, "only here")                               # the copy goes its own way
        self.run_ok("put", self.vol, os.path.join(self.src, "Hello.HC"), "More.HC")
        self.assertIn(b"snapshots this volume does not", self.run_gs("backup", self.vol, dst).stderr)
        self.assertIn(b"cannot be its own backup", self.run_gs("backup", self.vol, self.vol).stderr)

    def test_backup_onto_a_volume_too_small_changes_nothing(self):
        dst = os.path.join(self.dir.name, "b.gs")
        self.run_ok("mkfs", dst, "--size", "12K")
        self.run_ok("put", self.vol, self.src, "/")
        before = gs.Volume(dst)
        before.f.close()
        self.assertNotEqual(self.run_gs("backup", self.vol, dst).returncode, 0)
        after = gs.Volume(dst)
        after.f.close()
        self.assertEqual((before.seq, before.root), (after.seq, after.root))
        self.assertIn("volume is healthy", self.run_ok("check", dst).decode())

    def test_repair_from_the_copy(self):
        dst = os.path.join(self.dir.name, "b.gs")
        self.run_ok("mkfs", dst, "--size", "8M")
        self.run_ok("put", self.vol, self.src, "/")
        self.run_ok("snap", self.vol, "one")
        self.run_ok("put", self.vol, os.path.join(self.src, "Hello.HC"), "Sub/More.HC")
        self.run_ok("backup", self.vol, dst)
        self.fill(1, 3000)                                            # this the copy does not have
        v = gs.Volume(self.vol)
        big, sub, later = (v.lookup(v.root, p) for p in ("Sub/Big.BIN", "Sub", "Dir/Churn.BIN"))
        old = next(v.commits())                                       # the snapshot the backup took
        v.f.close()
        listing = self.run_ok("ls", self.vol, "-r")
        self.poke((big.addr + 3) * BLK + 7, b"\xff\x00\xff")          # a file's contents
        self.poke(big.addr * BLK + 40, b"\xff")                       # and its header
        self.poke((sub.addr + 1) * BLK + 64, b"\xff\xff")             # a directory
        self.poke((old["ptr"][0] + 1) * BLK + 120, b"X")              # a snapshot
        self.poke(old["root"][0] * BLK, bytes(BLK))                   # the header of a snapshot's root directory
        self.assertNotEqual(self.run_gs("check", self.vol).returncode, 0)
        out = self.run_ok("repair", self.vol, dst).decode()
        self.assertIn("4 object(s) repaired", out)
        self.healthy()
        self.assertEqual(self.run_ok("ls", self.vol, "-r"), listing)
        with open(os.path.join(self.src, "Sub", "Big.BIN"), "rb") as f:
            self.assertEqual(self.run_ok("cat", self.vol, "Sub/Big.BIN"), f.read())
        self.assertIn("0 object(s) repaired", self.run_ok("repair", self.vol, dst).decode())   # nothing to do
        self.poke((later.addr + 2) * BLK, b"\xff\xfe\xfd")            # written after the backup: not in the copy
        r = self.run_gs("repair", self.vol, dst)
        self.assertEqual(r.returncode, 1)
        self.assertIn("not in the copy: /Dir/Churn.BIN", r.stdout.decode())

    def test_volume_full(self):
        self.write("Huge.BIN", os.urandom(9 << 20))
        r = self.run_gs("put", self.vol, os.path.join(self.src, "Huge.BIN"), "Huge.BIN")
        self.assertNotEqual(r.returncode, 0)
        self.assertNotIn("Huge.BIN", self.run_ok("ls", self.vol).decode())
        self.healthy()


if __name__ == "__main__":
    unittest.main()
