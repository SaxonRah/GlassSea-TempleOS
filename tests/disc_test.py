#!/usr/bin/env python3
"""Install from the GlassSea TempleOS disc the way a new user would, and test the result.

  python tests/disc_test.py                    GlassSea on C, rescue system on D (the default)
  python tests/disc_test.py --layout only      the "GlassSea only" layout
  python tests/disc_test.py --quick            leave out the recovery tests
  python tests/disc_test.py --iso PATH --headless

Runs in the VM called "test" (vms/test/), with a blank disk, so no other VM
is touched.

  1. Boot the disc, answer yes to "Install onto hard drive", accept the setup
     page (after switching the layout if asked to), confirm.
  2. Wait for the installer to finish.
  3. Boot the installed system and check it is running from GlassSea.
  4. Run the guest tests on it (rescue layout; they need a FAT32 drive for
     their result files), or check the volume from the host (GlassSea only).

Recovery tests (rescue layout, unless --quick):

  5. Overwrite a start-up file with one that does not compile and reboot.
     The boot cannot finish. Reboot again: TempleOS must come up in the last
     state that booted, keep the broken state as a snapshot, and say what
     had changed.
  6. Compact the boot volume, which moves every object including the kernel,
     and reboot.
  7. Change the kernel source, rebuild it with GsKernel, reboot: the new
     kernel must be running.
  8. Take a snapshot, change the kernel source so the kernel hangs, install
     it with TempleOS's own BootHDIns, reboot: it hangs. Reboot again: the
     boot code must load the previous kernel, the report must name the
     changed source file, and GsRestore must bring that file back from the
     snapshot.
  9. Change one bit of the root directory on the disk and reboot: the
     kernel must refuse to boot from it. Reboot again: the last state that
     booted must come up.
 10. GsBootOnce: boot the first snapshot once, read-only, with its own
     kernel, then the current system again;
 11. then the same with the snapshot whose kernel hangs.
 12. Reset the machine while it writes to and compacts the drive it runs
     from. It must boot each time, with the volume whole.
 13. Boot the rescue system on D and check it can use the GlassSea drive.
 14. From the rescue system, overwrite every copy of drive C's head, so
     that it does not mount; GsRecoverDrv must list what it finds, rebuild
     the same head from the log, and C must boot again.
 15. Add a second hard disk, back drive C up to it, erase C, restore it from
     the backup after a reboot, build its kernel: C must hold the same files
     and snapshots and boot.

With --layout only, after the checks: boot the disc again, wipe the head of
drive C and rebuild it from there, since that layout has no rescue system.
"""
import argparse, functools, os, random, struct, subprocess, sys, time

print = functools.partial(print, flush=True)

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BUILD = os.path.join(ROOT, "build")
os.environ["TOS_VM"] = "test"                # before importing vm, which reads it
sys.path.insert(0, ROOT)
import glasssea as gs
import vm

WORK = vm.RUN
BROKEN = b"U0 Broken( {"


def tool(name, *args, check=True):
    r = subprocess.run([sys.executable, os.path.join(ROOT, name), *args], capture_output=True)
    if check and r.returncode:
        fail(f"{name} {' '.join(args)}:\n{r.stderr.decode(errors='replace')}")
    return r


def fail(msg):
    shot = os.path.join(BUILD, "test-failure.png")
    subprocess.run([sys.executable, os.path.join(ROOT, "vm.py"), "shot", shot], capture_output=True)
    sys.exit(f"FAIL: {msg}\n(screenshot of the test VM: {shot})")


def volume_c():
    """A copy of partition C as far as its log goes -> path, or None if C is not GlassSea yet."""
    path = os.path.join(WORK, "partC.gs")
    if tool("redsea.py", "raw", "vm", path, "--drive", "C", "--blocks", "16", check=False).returncode:
        return None
    with open(path, "rb") as f:
        if f.read(16)[8:16] != b"GLASSSEA":
            return None
    try:
        v = gs.Volume(path)
    except SystemExit:
        return None
    v.f.close()
    tool("redsea.py", "raw", "vm", path, "--drive", "C", "--blocks", str(max(v.tail, v.wrap)))
    return path


def cat_c(name, at=None):
    path = volume_c()
    if not path:
        return None
    r = tool("glasssea.py", "cat", path, name, *(["--at", at] if at else []), check=False)
    return r.stdout if r.returncode == 0 else None


def run_guest(code, what, timeout, drive, mark):
    """Type HolyC into the guest and wait for it to write a marker file. @DONE@ in the code
    stands for writing it. A mistyped line leaves TempleOS at its prompt with no marker: when
    the screen has gone quiet without one, the line is typed again."""
    for attempt in range(3):
        tag = str(random.randrange(1 << 30))
        tool("vm.py", "type", code.replace("@DONE@", f'FileWrite("{drive}:/{mark}","{tag}",{len(tag)});') + "\\n")
        deadline, seen = time.time() + timeout, []
        while time.time() < deadline:
            time.sleep(4)
            if drive == "C":
                got = cat_c(mark)
            else:
                r = tool("redsea.py", "cat", "vm", mark, "--drive", drive, check=False)
                got = r.stdout if r.returncode == 0 else None
            if (got or b"").decode(errors="replace").strip() == tag:
                return
            # Quiet for a minute before typing it again: a kernel build shows nothing for a
            # good while, and a line typed into the middle of one answers its questions.
            q = vm.Qmp()                              # one connection at a time: vm.py needs it too
            quiet = vm.idle(q, seen, 3 if timeout <= 120 else 15)
            del q
            if quiet:
                break
    fail(what)


def guest(code, what, timeout=120):
    """Run HolyC in the guest; the marker goes to C:/Tmp, on GlassSea."""
    run_guest(code, what, timeout, "C", "Tmp/GsMark.TXT")


def state():
    """-> (boot pending, last good root hash, current root hash, kernel table state) of partition C."""
    path = os.path.join(WORK, "headC.gs")
    tool("redsea.py", "raw", "vm", path, "--drive", "C", "--blocks", "16")
    with open(path, "rb") as f:
        f.seek(3 * 512)
        rec, tbl = f.read(512), f.read(512)
    if rec[:6] != b"GSBOOT" or tbl[:4] != b"GSKT":
        fail("drive C has no boot record")
    v = gs.Volume(path)
    v.f.close()
    state.live = v.live_blocks()
    return struct.unpack_from("<q", rec, 8)[0], rec[40:72], v.root[2], struct.unpack_from("<H", tbl, 4)[0]


def healthy(what):
    path = volume_c()
    out = tool("glasssea.py", "check", path, check=False)
    if out.returncode:
        fail(f"{what}: the volume does not pass glasssea.py check:\n" + out.stdout.decode(errors="replace"))
    return path


def booted_good(what, fresh=True):
    """The boot finished. fresh: and nothing has been written since. TempleOS's prompt is there
    a little before start-up has reached its last line, where the boot is recorded, so wait."""
    for _ in range(30):
        pending, good, head, kstate = state()
        if not (pending or kstate or (fresh and good != head)):
            break
        time.sleep(3)
    if pending or kstate or (fresh and good != head):
        fail(f"{what}: the system is not recorded as having booted")
    return healthy(what)


def reset_and_pick_c(q):
    """Reset and choose drive C in the boot menu, without waiting for TempleOS to come up."""
    q.cmd("system_reset")
    tmp = os.path.join(WORK, "k.ppm")
    for _ in range(60):                                   # until the boot loader's text screen is up
        time.sleep(0.5)
        q.shot(tmp)
        with open(tmp, "rb") as f:
            if f.read(15).split()[1:3] != [b"640", b"480"]:
                break
    vm.settle(q, 1.5, 60)
    q.keys(["1"])


def guest_d(code, what, timeout=120):
    """As guest(), for when C cannot be written: the marker goes to D:/Home, which is FAT32."""
    run_guest(code, what, timeout, "D", "Home/GsMark.TXT")


def on_disk():
    """What a boot that writes nothing must leave alone: the head's sequence number, tail and root."""
    path = os.path.join(WORK, "headC.gs")
    tool("redsea.py", "raw", "vm", path, "--drive", "C", "--blocks", "16")
    v = gs.Volume(path)
    v.f.close()
    return v.seq, v.tail, v.root[2]


def boot_once():
    """After recovery(): the current kernel has GsKProbe, the "installed" snapshot's has not."""
    guest('FileWrite("C:/Home/OnceProbe.TXT","now",3);if (GsBootOnce("installed")) @DONE@', "GsBootOnce failed")
    before = on_disk()
    tool("vm.py", "boot", "--drive", "C")
    guest_d('if (gs_once && !FileFind("C:/Home/OnceProbe.TXT") && '
            '!HashFind("GsKProbe",adam_task->hash_table,-1) && '
            '!FileWrite("C:/Home/X.TXT","x",1) && !FileFind("C:/Home/X.TXT")) @DONE@',
            "the boot after GsBootOnce is not running the snapshot's files and kernel read-only")
    shot = os.path.join(BUILD, "boot-once.png")
    tool("vm.py", "shot", shot)
    if on_disk() != before:
        fail("booting a snapshot once wrote to the volume")
    tool("vm.py", "boot", "--drive", "C")
    booted_good("after booting a snapshot once")
    guest('if (!gs_once && FileFind("C:/Home/OnceProbe.TXT") && '
          'HashFind("GsKProbe",adam_task->hash_table,-1)) @DONE@',
          "the boot after a once-only boot is not the current system")
    print('10. GsBootOnce("installed"): the next boot ran the first snapshot, with its files and its')
    print("    kernel, read-only, and wrote nothing; the boot after that was the current system again")

    failed = tool("glasssea.py", "log", healthy("before the second once-only boot")).stdout.decode().count("failed kernel")
    guest('if (GsBootOnce("failed kernel")) @DONE@', "GsBootOnce of the broken snapshot failed")
    q = vm.Qmp()
    reset_and_pick_c(q)
    time.sleep(30)
    q.shot(os.path.join(BUILD, "boot-once-hang.png"))
    del q
    tool("vm.py", "boot", "--drive", "C")
    d = booted_good("after a once-only boot that hung")
    guest('if (!gs_once && FileFind("C:/Home/OnceProbe.TXT") && '
          'HashFind("GsKProbe",adam_task->hash_table,-1) && !GsCheck(GsVol(\'C\'))) @DONE@',
          "after a once-only boot that hung, the next boot is not the current system", 600)
    if tool("glasssea.py", "log", d).stdout.decode().count("failed kernel") != failed:
        fail("a once-only boot that hung was taken for a failed kernel install")
    print('11. GsBootOnce("failed kernel"), the snapshot whose kernel hangs: that boot hung, and the')
    print("    next was the current system, unchanged")


def power_cuts(count=4):
    """Reset the machine, without warning, while it is writing to and compacting the drive it runs from."""
    rnd = random.Random(count)
    work = ('U0 GsPc() {I64 i;U8 n[64],*b=MAlloc(200000);DirMk("C:/Pc");while (TRUE) {for (i=0;i<25;i++) '
            '{StrPrint(n,"C:/Pc/F%d.BIN",RandU16%20);FileWrite(n,b,RandU16*3);} GsSnap(GsVol(\'C\'),"pc");'
            'Del("C:/Pc/F1*");if (RandU16&1) GsCompactDrv(\'C\',4);}} GsPc;\\n')
    states = 0
    for cut in range(count):
        before = on_disk()
        for attempt in range(3):                      # until the head on disk moves: it is running
            tool("vm.py", "type", work)
            for _ in range(10):
                time.sleep(3)
                if on_disk() != before:
                    break
            else:
                continue
            break
        else:
            fail("the power-cut workload did not start")
        time.sleep(rnd.uniform(2, 25))
        if on_disk() != before:
            states += 1
        q = vm.Qmp()
        q.cmd("system_reset")
        del q
        time.sleep(1)
        tool("vm.py", "boot", "--drive", "C")
        booted_good(f"after power cut {cut + 1}")
    guest("if (!GsCheck(GsVol('C'))) @DONE@", "GsCheck does not find the volume healthy after the power cuts", 600)
    print(f"12. reset the machine {count} times while it was writing to and compacting the drive it runs from:")
    print("    every time it booted again, and the volume was whole")


def recovery():
    booted_good("before the recovery tests", fresh=False)
    stock = cat_c("HomeSys.HC.Z")
    head = state()[2]
    tool("vm.py", "type", f'FileWrite("C:/HomeSys.HC.Z","{BROKEN.decode()}",{len(BROKEN)});\\n')
    for _ in range(20):
        time.sleep(2)
        if state()[2] != head:
            break
    else:
        fail("the guest did not write the broken file")
    q = vm.Qmp()
    reset_and_pick_c(q)
    time.sleep(60)
    shot = os.path.join(BUILD, "broken-boot.png")
    q.shot(shot)
    del q
    if not state()[0]:
        fail("the broken system reported a successful boot")
    tool("vm.py", "boot", "--drive", "C")
    d = booted_good("after the start-up fall-back")
    if "failed boot" not in tool("glasssea.py", "log", d).stdout.decode():
        fail('no "failed boot" snapshot')
    if tool("glasssea.py", "cat", d, "HomeSys.HC.Z").stdout != stock:
        fail("HomeSys.HC was not restored")
    if tool("glasssea.py", "cat", d, "HomeSys.HC.Z", "--at", "failed boot").stdout != BROKEN:
        fail("the broken file was not kept in the snapshot")
    report = tool("glasssea.py", "cat", d, "Tmp/GsFallback.TXT", check=False).stdout.decode(errors="replace")
    if "M HomeSys.HC.Z" not in report:
        fail(f"the fall-back report does not name the changed file:\n{report}")
    print("5. broke a start-up file: the next boot did not finish, the one after came up in the")
    print('   last state that booted; the broken state is kept as snapshot "failed boot".')
    print("   TempleOS showed this report:")
    for line in report.strip().splitlines():
        print("     " + line)

    before = state.live
    guest("if (GsCompactDrv('C')) @DONE@", "compacting C: did not finish", 300)
    tool("vm.py", "boot", "--drive", "C")
    d = booted_good("after compacting")
    if tool("glasssea.py", "cat", d, "HomeSys.HC.Z").stdout != stock:
        fail("after compacting, HomeSys.HC is wrong")
    print(f"6. compacted the boot volume ({before // 2} KB -> {state.live // 2} KB in the log) and booted again")

    guest('U0 GsT1() {U8 *ks=FileRead("C:/Kernel/KMain.HC.Z"),*kp=StrFind("U0 KMain()",ks),*kn;*kp=0;'
          'kn=MStrPrint("%sU0 GsKProbe() {} U0 KMain()%s",ks,kp+10);'
          'FileWrite("C:/Kernel/KMain.HC.Z",kn,StrLen(kn));if (GsKernel) @DONE@} GsT1;',
          "rebuilding the kernel with GsKernel did not finish", 300)
    tool("vm.py", "boot", "--drive", "C")
    d = booted_good("after installing a changed kernel")
    guest('if (HashFind("GsKProbe",adam_task->hash_table,-1)) @DONE@', "the changed kernel is not the one running")
    kernel = tool("glasssea.py", "cat", d, "Kernel.BIN.C").stdout
    print("7. added a function to the kernel source, rebuilt with GsKernel, rebooted: the new kernel is running")

    guest('U0 GsT2() {U8 *ks=FileRead("C:/Kernel/KMain.HC.Z"),*kp=StrFind("adam_task=Fs;",ks),*kn;'
          'GsSnap(GsVol(\'C\'),"before I break it","about to make KMain hang");*kp=0;kn=MStrPrint("%swhile (TRUE);a%s",ks,kp+1);'
          'FileWrite("C:/Kernel/KMain.HC.Z",kn,StrLen(kn));'
          # Installed with TempleOS's own BootHDIns this time, not GsKernel: it must be protected all the same.
          'kn=FileRead("::/GlassSea/KCfg.TXT");In("%s",kn);BootHDIns(\'C\');@DONE@} GsT2;',
          "rebuilding the broken kernel did not finish", 300)
    q = vm.Qmp()
    reset_and_pick_c(q)
    time.sleep(30)
    shot = os.path.join(BUILD, "broken-kernel.png")
    q.shot(shot)
    del q
    if state()[3] != 1:
        fail("the broken kernel finished booting, or the boot code did not record the attempt")
    tool("vm.py", "boot", "--drive", "C")
    d = booted_good("after the kernel fall-back")
    guest('if (HashFind("GsKProbe",adam_task->hash_table,-1)) @DONE@', "the previous kernel is not the one running")
    if tool("glasssea.py", "cat", d, "Kernel.BIN.C").stdout != kernel:
        fail("the previous kernel was not put back as /Kernel.BIN.C")
    log = tool("glasssea.py", "log", d).stdout.decode()
    if "failed kernel" not in log or "before I break it" not in log:
        fail("a snapshot is missing")
    if "about to make KMain hang" not in log:
        fail("the snapshot's note is missing")
    report = tool("glasssea.py", "cat", d, "Tmp/GsKernel.TXT", check=False).stdout.decode(errors="replace")
    if "M Kernel/KMain.HC.Z" not in report:
        fail(f"the kernel fall-back report does not name the changed source file:\n{report}")
    guest('if (GsRestore(GsVol(\'C\'),"/Kernel/KMain.HC.Z","before I break it")) @DONE@', "GsRestore failed")
    src = (cat_c("Kernel/KMain.HC.Z") or b"").decode("latin-1")
    if "while (TRUE);adam_task=Fs;" in src or "GsKProbe" not in src:
        fail("GsRestore did not bring back the source file from the snapshot")
    healthy("after GsRestore")
    guest("if (!GsCheck(GsVol('C'))) @DONE@", "GsCheck does not find the volume healthy after the recovery tests", 600)
    # The state that last booted still has the source that hangs: the fall-back left it as it was
    # edited. Boot once more, so that the repaired source is what later fall-backs go back to (and
    # what the restore drill builds a kernel from).
    tool("vm.py", "boot", "--drive", "C")
    booted_good("after putting the kernel source right")
    print("8. made the kernel hang at start-up and installed it with plain BootHDIns: the next boot hung, the one after")
    print('   loaded the previous kernel; the broken state is kept as snapshot "failed kernel".')
    print("   TempleOS showed this report:")
    for line in report.strip().splitlines():
        print("     " + line)
    print('   GsRestore brought KMain.HC back from the snapshot taken before the change;')
    print('   GsCheck inside TempleOS finds the volume healthy after all of the above')


def bad_disk():
    """The disk returns a directory that is not what was written. Without a check in the
    kernel's reader the boot would carry on with it; with one, the boot stops there and
    the boot after it uses the last state that booted."""
    booted_good("before the damaged-disk test", fresh=False)
    guest_d('U0 GsT3() {CDrv *dv=Let2Drv(\'C\');CGsVol *v=GsVol(\'C\');U8 *b=MAlloc(512);'
            'FileWrite("C:/Home/GsDmg.TXT","x",1);@DONE@'
            'BlkRead(dv,b,dv->drv_offset+v->root.addr+1,1);b[56]^=1;'       # a date in the root directory
            'BlkWrite(dv,b,dv->drv_offset+v->root.addr+1,1);} GsT3;', "the guest did not write to the disk")
    time.sleep(3)
    path = volume_c()
    v = gs.Volume(path)
    v.f.close()
    out = tool("glasssea.py", "check", path, check=False).stdout.decode(errors="replace")
    if f"block {v.root[0]}: contents do not match their hash" not in out:
        fail(f"the root directory on the disk is not damaged as intended:\n{out}")
    q = vm.Qmp()
    reset_and_pick_c(q)
    time.sleep(45)
    q.shot(os.path.join(BUILD, "damaged-boot.png"))
    del q
    if not state()[0]:
        fail("the system reported a successful boot from a damaged root directory")
    tool("vm.py", "boot", "--drive", "C")
    for _ in range(30):
        if not state()[0]:
            break
        time.sleep(3)
    else:
        fail("after the damaged boot, the system is not recorded as having booted")
    path = volume_c()
    if "failed boot" not in tool("glasssea.py", "log", path).stdout.decode():
        fail('no "failed boot" snapshot after the damaged boot')
    if "GsDmg.TXT" in tool("glasssea.py", "ls", path, "Home").stdout.decode():
        fail("the system is not running the state from before the damage")
    blk = v.root[0] + 1                                   # undo the damage, so that the checks after this one hold
    guest(f"U0 GsT4() {{CDrv *dv=Let2Drv('C');U8 *b=MAlloc(512);BlkRead(dv,b,dv->drv_offset+{blk},1);b[56]^=1;"
          f"BlkWrite(dv,b,dv->drv_offset+{blk},1);@DONE@}} GsT4;", "the guest did not repair the disk")
    healthy("after repairing the damage")
    print("9. changed one bit of the root directory on the disk: the kernel refused to boot from it,")
    print("   and the boot after came up in the last state that booted")


def lost_head(head):
    """From the rescue system: overwrite every copy of C's head, rebuild it with GsRecoverDrv,
    and boot C again."""
    before = on_disk()
    # Wiped; it must not mount now; listing changes nothing; then rebuilt, naming the root directory
    # by its hash, which also has to be the one recovery would have chosen by itself.
    guest_d("U0 GsT5() {CDrv *dv=Let2Drv('C');U8 *z=CAlloc(512);GsUnmount('C');"
            "BlkWrite(dv,z,dv->drv_offset+1,1);BlkWrite(dv,z,dv->drv_offset+2,1);BlkWrite(dv,z,dv->drv_offset+8,1);"
            'if (!GsIsVolume(dv) || GsOpenDrv(dv)) return;'
            "if (GsRecoverDrv('C',,TRUE) || GsOpenDrv(dv)) return;"
            f'if (GsRecoverDrv(\'C\',"{before[2].hex()[:12]}") && GsVol(\'C\') && '
            'FileFind("C:/StartOS.HC.Z")) @DONE@} GsT5;',
            "GsRecoverDrv did not rebuild the head of drive C", 900)
    seq, tail, root = on_disk()
    if (tail, root) != before[1:] or seq <= before[0]:
        fail(f"the head GsRecoverDrv wrote is not the one that was wiped: {before} -> {(seq, tail, root)}")
    healthy("after GsRecoverDrv")
    tool("vm.py", "boot", "--drive", "C")
    booted_good("after GsRecoverDrv", fresh=False)
    print("14. from the rescue system, wiped every copy of drive C's head: the drive would not mount;")
    print("    GsRecoverDrv listed the root directories, rebuilt the same head from the one named, and C boots again")


def disc_recover(head):
    """The GlassSea-only layout has no rescue system: the install disc is the way back. Boot it,
    give the hard disk its letter, wipe the head of C, rebuild it, and boot C."""
    def files():                                          # every file with its hash, but for the test's own marker
        out = tool("glasssea.py", "ls", volume_c(), "-r").stdout.decode(errors="replace").splitlines()
        return [l.split()[3:] for l in out if not l.endswith("/") and not l.endswith("Tmp/GsMark.TXT")]
    before, had = on_disk(), files()
    tool("vm.py", "stop")
    time.sleep(2)
    tool("vm.py", "start", "--disc", *head)
    q = vm.Qmp()
    if not vm.wait_graphics(q):
        fail("the disc did not boot")
    started = time.time()
    vm.settle(q, 3, 600)
    time.sleep(max(0, 20 - (time.time() - started)))      # TempleOS resets the keyboard early on
    vm.press(q, "n", '"Install onto hard drive (y or n)?"')
    vm.settle(q, 3, 300)
    del q
    guest("U0 GsT8() {CDrv *dv;U8 *z=CAlloc(512);if (GsDisks!=1 || !GsVol('C')) return;"
          "dv=Let2Drv('C');GsUnmount('C');"
          "BlkWrite(dv,z,dv->drv_offset+1,1);BlkWrite(dv,z,dv->drv_offset+2,1);BlkWrite(dv,z,dv->drv_offset+8,1);"
          "if (GsOpenDrv(dv)) return;"
          'if (GsRecoverDrv(\'C\') && GsVol(\'C\') && FileFind("C:/StartOS.HC.Z")) @DONE@} GsT8;',
          "from the install disc, GsDisks or GsRecoverDrv failed", 900)
    if on_disk()[0] <= before[0] or files() != had:       # (the marker has been written to C since)
        fail("after GsRecoverDrv from the disc, drive C does not hold the files it held")
    healthy("after GsRecoverDrv from the disc")
    tool("vm.py", "boot", "--drive", "C")
    booted_good("after GsRecoverDrv from the disc", fresh=False)
    print("5. booted the install disc again, gave the hard disk its letter (GsDisks), wiped every copy of")
    print("   drive C's head and rebuilt it with GsRecoverDrv: C boots again")


def restore_drill(head):
    """Lose the drive and get it back: a second hard disk, a backup onto it, drive C erased,
    the backup copied back, a kernel built, and C booted."""
    tool("vm.py", "stop")
    time.sleep(2)
    tool("vm.py", "disk2", "1G")
    tool("vm.py", "start", *head)
    tool("vm.py", "boot", "--drive", "D")
    guest_d("U0 GsT6() {I64 e=GsDiskNew(FALSE);"                               # the blank disk becomes drive E
            "if (e=='E' && GsVol('E') && GsBackup(GsVol('C'),GsVol('E'))) @DONE@} GsT6;",
            "GsDiskNew or GsBackup onto the second disk failed", 900)
    # Backups by themselves: name E as the backup drive from the running system, change a file,
    # reboot. E has no letter after a reboot; the boot has to find it and bring it up to date.
    tool("vm.py", "boot", "--drive", "C")
    guest("U0 GsT9() {if (GsDisks==1 && GsBackupTo('E') && FileWrite(\"C:/Home/Auto.TXT\",\"auto\",4)) @DONE@} GsT9;",
          "GsBackupTo failed", 600)
    tool("vm.py", "boot", "--drive", "C")
    time.sleep(20)                                        # the backup runs when start-up has finished
    guest('if (GsVol(\'E\') && FileFind("E:/Home/Auto.TXT") && FileFind("E:/.snap/booted/Home/Auto.TXT")) @DONE@',
          "the boot did not bring the backup drive up to date", 300)
    tool("vm.py", "boot", "--drive", "D")
    guest_d("if (GsDisks==1 && GsBackup(GsVol('C'),GsVol('E'))) @DONE@", "GsBackup from the rescue system failed", 600)
    path = volume_c()
    v = gs.Volume(path)
    v.f.close()
    names = tool("glasssea.py", "ls", path, "-r").stdout
    guest_d("if (GsFmtDrv('C',FALSE) && !FileFind(\"C:/StartOS.HC.Z\")) @DONE@", "could not erase drive C", 300)
    tool("vm.py", "boot", "--drive", "D")                                      # after a reboot E has no letter:
    guest_d("U0 GsT7() {if (GsVol('E')) return;"                               # GsDisks finds it again
            "if (GsDisks==1 && GsVol('E') && GsBackup(GsVol('E'),GsVol('C')) && GsKernel('C')) @DONE@} GsT7;",
            "GsDisks, the restore or the kernel build failed", 1200)
    path = healthy("after restoring from the backup")
    r = gs.Volume(path)                                   # (building the kernel has written to it since:
    back = next(r.commits())                              # compare what was restored, the newest snapshot)
    r.f.close()
    if (back["ptr"][1:], back["root"][1:]) != (v.commit[1:], v.root[1:]):
        fail("the restored drive does not hold the files and snapshots that were backed up")
    if tool("glasssea.py", "ls", path, "-r").stdout.split()[4::5] != names.split()[4::5]:
        fail("the restored drive lists different files")
    tool("vm.py", "boot", "--drive", "C")
    guest("if (blkdev.boot_drv_let=='C' && GsVol('C')) @DONE@", "the restored drive C did not boot")
    time.sleep(15)                                        # its first good boot writes its first boot record
    booted_good("after the restore", fresh=False)
    print("15. added a second hard disk (GsDiskNew) and backed drive C up to it; named it the backup drive")
    print("    (GsBackupTo), and the next boot brought it up to date by itself; erased C, restored it from the")
    print("    backup after a reboot (GsDisks, GsBackup, GsKernel): same files, same snapshots, and it boots")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--layout", choices=["rescue", "only"], default="rescue")
    ap.add_argument("--quick", action="store_true", help="leave out the recovery tests")
    ap.add_argument("--recovery-only", action="store_true", help=argparse.SUPPRESS)
    ap.add_argument("--cuts-only", action="store_true", help=argparse.SUPPRESS)
    ap.add_argument("--iso", default=vm.DISC)
    ap.add_argument("--headless", action="store_true")
    ap.add_argument("--timeout", type=int, default=1800, help="seconds to wait for the installer")
    args = ap.parse_args()
    if not os.path.exists(args.iso):
        sys.exit(f"no disc at {args.iso}; build it with build.py")
    os.environ["TOS_ISO"] = os.path.abspath(args.iso)
    head = ["--headless"] if args.headless else []
    os.makedirs(WORK, exist_ok=True)
    if vm.running():
        tool("vm.py", "stop")
        time.sleep(2)

    if args.cuts_only:
        tool("vm.py", "boot", "--drive", "C", *head)
        power_cuts()
        return print("PASS")
    if args.recovery_only:                                # for working on the tests: C is installed already
        tool("vm.py", "boot", "--drive", "C", *head)
        recovery()
        bad_disk()
        boot_once()
        power_cuts()
        return print("PASS")
    print(f"-- layout: {'GlassSea on C, rescue system on D' if args.layout == 'rescue' else 'GlassSea only'}")
    tool("vm.py", "install", "--force", *head)
    q = vm.Qmp()
    if not vm.wait_graphics(q):                           # the disc boots straight into TempleOS
        fail("the disc did not boot")
    started = time.time()
    vm.settle(q, 3, 600)
    time.sleep(max(0, 20 - (time.time() - started)))      # TempleOS resets the keyboard early on
    vm.press(q, "y", '"Install onto hard drive (y or n)?"')
    vm.settle(q, 2, 120)                                  # the setup page
    q.shot(os.path.join(WORK, "setup-page.png"))
    if args.layout == "only":
        vm.press(q, "1", "switching the layout on the setup page")
        q.shot(os.path.join(WORK, "setup-page.png"))
    vm.press(q, "ret", "accepting the setup page")
    vm.press(q, "y", '"This erases the whole hard disk. Continue"')
    print("1. booted the disc, accepted the setup page, installing")

    deadline = time.time() + args.timeout
    while cat_c("Tmp/GsInstalled.TXT") != b"installed":
        if time.time() > deadline:
            fail(f"the installer did not finish in {args.timeout}s")
        time.sleep(15)
    del q
    print(f"2. the installer finished ({(time.time() - started) / 60:.0f} min)")

    tool("vm.py", "boot", "--drive", "C")
    guest("if (blkdev.boot_drv_let=='C' && Let2Drv(':')->fs_type==FSt_GLASSSEA && GsVol('C') && "
          'FileFind("C:/.snap/installed/StartOS.HC.Z") && FileFind("C:/Home/Registry.HC.Z") && '
          'GsBrowse && GsHist(GsVol(\'C\'),"/Kernel.BIN.C")) @DONE@',
          "the installed system is not running from GlassSea, or its first snapshot cannot be read under /.snap, "
          "or the drive was not writable yet when the first terminal started (no registry file), "
          "or GsBrowse or GsHist found no history")
    path = healthy("after installing")
    began = time.time()
    guest("if (!GsCheck(GsVol('C'))) @DONE@", "GsCheck does not find the installed volume healthy", 600)
    print(f"   GsCheck inside TempleOS agrees ({time.time() - began:.0f}s)")
    log = tool("glasssea.py", "log", path).stdout.decode(errors="replace")
    if "installed" not in log:
        fail('no "installed" snapshot')
    print("3. the installed system boots from GlassSea on C; the volume passes check")

    if args.layout == "rescue":
        r = tool("tests/guest_test.py", "--scratch", "D", "--part", "C", "--timeout", "180", check=False)
        print("".join("   " + l + "\n" for l in r.stdout.decode(errors="replace").splitlines()), end="")
        if r.returncode or "partition: drive C works" not in r.stdout.decode(errors="replace"):
            fail("the guest tests failed on the installed system:\n" + r.stderr.decode(errors="replace"))
        print("4. the guest tests pass on the installed system")
        if not args.quick:
            recovery()
            bad_disk()
            boot_once()
            power_cuts()
        tool("vm.py", "boot", "--drive", "D")
        guest("if (blkdev.boot_drv_let=='D' && Let2Drv(':')->fs_type==FSt_FAT32 && GsVol('C')) @DONE@",
              "the rescue system did not boot, or cannot see the GlassSea drive")
        print(("5." if args.quick else "13.") + " the rescue system on D boots and can read and write the GlassSea drive")
        if not args.quick:
            lost_head(head)
            restore_drill(head)
    else:
        names = tool("glasssea.py", "ls", path).stdout.decode(errors="replace")
        for want in ("Kernel.BIN.C", "StartOS.HC.Z", "GlassSea/", "Adam/", "Home/"):
            if want not in names:
                fail(f"{want} is missing from the installed volume")
        print("4. the volume holds the kernel, the start-up files and the GlassSea library")
        if not args.quick:
            disc_recover(head)
    tool("vm.py", "stop")
    print("PASS")


if __name__ == "__main__":
    main()
