#!/usr/bin/env python3
"""Stop TempleOS in the middle of writing to GlassSea, many times, and check the disk each time.

  python tests/torture_test.py                 40 stops, on the VM called "build"
  python tests/torture_test.py --stops 200 --mb 4      a volume that is nearly always full
  python tests/torture_test.py --vm NAME --scratch D

A crash, a power cut or a reset leaves on the disk whatever had been written
up to that moment. GlassSea's promise is that every such moment is a valid
volume: the head on disk leads to complete objects, and everything passes
`glasssea.py check`. This test makes many such moments and holds it to that.
At each one it then wipes every copy of the head from its copy of the volume,
and `glasssea.py recover` has to make a valid volume of what is left.

Inside the VM, tests/guest/GsTorture.HC works a 16 MB volume (a file on a
FAT32 drive, mounted as R:) without pause: files written over each other,
deletes, batches, snapshots, rollbacks, and compaction, which on a volume
this small also means running full and wrapping round the end again and
again. Out here, the VM is paused at random moments, the volume is copied
out exactly as it is on the disk, and the VM carries on.

Needs a VM with the GlassSea kernel patch at a command prompt and a FAT32
drive for the volume file: the build VM (python vm.py --vm build boot), or
the rescue system of an installed one (--vm test --scratch D after
python vm.py --vm test boot --drive D).
"""
import argparse, os, random, shutil, subprocess, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--stops", type=int, default=40)
    ap.add_argument("--vm", default="build")
    ap.add_argument("--scratch", default="C")
    ap.add_argument("--seed", type=int, default=None)
    ap.add_argument("--mb", type=int, default=16, help="size of the volume; small ones run full more often")
    ap.add_argument("--keep", action="store_true", help="keep the copied volumes (in build/torture/)")
    args = ap.parse_args()
    os.environ["TOS_VM"] = args.vm
    sys.path.insert(0, ROOT)
    import glasssea as gs
    import vm
    rnd = random.Random(args.seed)
    work = os.path.join(ROOT, "build", "torture")
    shutil.rmtree(work, ignore_errors=True)
    os.makedirs(work)

    def tool(name, *a, check=True):
        r = subprocess.run([sys.executable, os.path.join(ROOT, name), *a], capture_output=True)
        if check and r.returncode:
            sys.exit(f"{name} {' '.join(a)}:\n{r.stderr.decode(errors='replace')}")
        return r

    if not vm.running():
        sys.exit(f'the VM "{args.vm}" is not running; python vm.py --vm {args.vm} boot')
    disc = os.path.join(work, "disc")
    os.makedirs(disc)
    for n in ("Sha256.HC", "GlassSea.HC", "GsBootHD.HC", "GsDrv.HC", "GsBrowse.HC", "GsRecover.HC", "GsRepair.HC"):
        shutil.copy(os.path.join(ROOT, "GlassSea", n), disc)
    for n in ("GsTLoad.HC", "GsTFlush.HC", "GsTorture.HC"):
        shutil.copy(os.path.join(ROOT, "tests", "guest", n), disc)
    run_id = random.SystemRandom().randrange(1 << 30)   # never the same twice, whatever the seed
    with open(os.path.join(disc, "RunId.HC"), "w") as f:
        f.write(f'#define GS_RUN_ID {run_id}\n#define GS_SCRATCH "{args.scratch}:/Home"\n#define GS_SLET \'{args.scratch}\'\n'
                '#include "T:/GsTFlush"\n'
                f"#define GS_T_BLOCKS {args.mb * 2048}\n")
    iso = os.path.join(work, "torture.iso")
    tool("redsea.py", "mkiso", iso, disc)
    tool("vm.py", "cd", iso)
    tool("vm.py", "type", "DskChg('T');#include \"T:/GsTorture\";\\n")

    def stat():
        r = tool("redsea.py", "cat", "vm", "Home/GsTStat.TXT", "--drive", args.scratch, check=False)
        lines = r.stdout.decode(errors="replace").split("\n")
        if r.returncode or lines[0] != f"RUN {run_id}" or len(lines) < 2:
            return None
        return [int(x) for x in lines[1].split()]

    deadline, typed, again = time.time() + 240, time.time(), True
    while not stat():
        if time.time() > typed + 30:             # TempleOS had not noticed the new disc yet
            tool("vm.py", "type", "DskChg('T');#include \"T:/GsTorture\";\\n")
            typed = time.time()
        if again and time.time() > deadline - 120:
            again = False                        # Seen once: TempleOS stuck waiting for its CD drive
            tool("vm.py", "boot")                # after the disc was changed. Start it again.
            tool("vm.py", "type", "DskChg('T');#include \"T:/GsTorture\";\\n")
            typed = time.time()
        if time.time() > deadline:
            shot = os.path.join(work, "no-start.png")
            tool("vm.py", "shot", shot, check=False)
            sys.exit(f"the workload did not start; screenshot: {shot}")
        time.sleep(3)

    q = vm.Qmp()
    seqs, bad, same = [], 0, 0
    for i in range(args.stops):
        time.sleep(rnd.choice([0.05, 0.2, 0.5, 1.0, 2.0, 3.5]) * rnd.random() + 0.02)
        q.cmd("stop")
        del q                                    # redsea.py needs the VM's other port only, but be tidy
        img = os.path.join(work, f"stop{i:03}.gs")
        with open(img, "wb") as f:
            f.write(tool("redsea.py", "cat", "--raw", "vm", "Home/GsT.BIN.C", "--drive", args.scratch).stdout)
        q = vm.Qmp()
        q.cmd("cont")
        out = tool("glasssea.py", "check", img, check=False)
        text = out.stdout.decode(errors="replace") + out.stderr.decode(errors="replace")
        if out.returncode or "ERROR" in text:
            bad += 1
            print(f"stop {i}: the volume on disk is NOT valid ({img}):\n{text}")
        else:
            v = gs.Volume(img)
            seqs.append(v.seq)
            v.f.close()
            # The same stop with every copy of the head lost as well: "recover" must
            # make a volume that passes check out of what is in the log. It is the
            # head that was lost, unless the stop came between a write's objects
            # and its head; then it can be the state that write was making.
            with open(img, "r+b") as f:
                for blk in (1, 2, gs.SPARE):
                    f.seek(blk * 512)
                    f.write(bytes(512))
            out = tool("glasssea.py", "recover", img, check=False)
            text = out.stdout.decode(errors="replace") + out.stderr.decode(errors="replace")
            if out.returncode or "volume is healthy" not in text:
                bad += 1
                shutil.copy(img, img + ".recovered")
                print(f"stop {i}: with the head lost, recover did not rebuild a valid volume ({img}.recovered):\n{text}")
            else:
                r = gs.Volume(img)
                r.f.close()
                same += (r.root, r.commit, r.policy) == (v.root, v.commit, v.policy)
            if not args.keep:
                os.remove(img)
    del q
    final = stat()
    tool("vm.py", "boot")                        # the workload never ends by itself
    names = "rounds, writes (refused: {2}), deletes, snapshots, compactions (refused: {6}), rollbacks"
    if final:
        print(f"the guest got through {final[0]} rounds: {final[1]} writes ({final[2]} refused, volume full), "
              f"{final[3]} deletes, {final[4]} snapshots, {final[5]} compactions ({final[6]} refused), "
              f"{final[7]} rollbacks")
    print(f"{args.stops} stops, {len(set(seqs))} different states of the volume seen, {bad} of them not valid")
    print(f"with every copy of the head wiped as well, recover rebuilt a valid volume each time, "
          f"{same} of {len(seqs)} times with exactly the head that was wiped")
    if bad:
        sys.exit("FAIL")
    if len(set(seqs)) < min(args.stops, 10) // 2:
        sys.exit("FAIL: the volume hardly changed between stops; the workload is not running")
    print("PASS")


if __name__ == "__main__":
    main()
