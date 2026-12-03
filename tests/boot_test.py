#!/usr/bin/env python3
"""Break the GlassSea boot on purpose and check that TempleOS recovers.

Needs TempleOS booted from the GlassSea partition (python vm.py boot --drive D).

  1. Check this boot was recorded as successful.
  2. Overwrite D:/HomeSys.HC with something that does not compile. Start-up
     includes that file, so the next boot cannot finish.
  3. Reboot from D and let the boot fail.
  4. Reboot from D again. The kernel must fall back to the last good state,
     the driver must make that permanent, keep the broken state as a
     snapshot, and report what had changed.
  5. Compact the boot volume, which moves every object including the kernel,
     and reboot from D once more.
  6. Install a "kernel" that cannot start, reboot from D and let it hang, then
     reboot again. The boot block must load the previous kernel, and the
     driver must put it back as the kernel file.
"""
import os, random, struct, subprocess, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, ROOT)
import glasssea as gs
import vm

BROKEN = b"U0 Broken( {"


def tool(name, *args, check=True):
    r = subprocess.run([sys.executable, os.path.join(ROOT, name), *args], capture_output=True)
    if check and r.returncode:
        sys.exit(f"{name} {' '.join(args)} failed:\n{r.stderr.decode(errors='replace')}")
    return r


def fail(msg):
    sys.exit(f"FAIL: {msg}")


def dump(work, blocks):
    path = os.path.join(work, "partD.gs")
    tool("redsea.py", "raw", "vm", path, "--drive", "D", "--blocks", str(blocks))
    return path


def guest(code, what, tries=100):
    """Run HolyC in the guest; @DONE@ in code writes a marker the host waits for."""
    tag = str(random.randrange(1 << 30))
    done = f'FileWrite("C:/Home/GsKDone.TXT","{tag}",{len(tag)});'
    tool("vm.py", "type", code.replace("@DONE@", done) + "\\n")
    for _ in range(tries):
        time.sleep(3)
        r = tool("redsea.py", "cat", "vm", "Home/GsKDone.TXT", check=False)
        if r.returncode == 0 and r.stdout.decode(errors="replace").strip() == tag:
            return
    fail(what + " did not finish")


def state(work):
    """-> (pending, last good root hash, current root hash, tail) from the partition."""
    path = dump(work, 16)
    with open(path, "rb") as f:
        f.seek(3 * 512)
        rec = f.read(512)
    if rec[:6] != b"GSBOOT":
        fail("the partition has no boot record; was TempleOS booted from D?")
    pending = struct.unpack_from("<q", rec, 8)[0]
    good = rec[24 + 16:24 + 48]
    v = gs.Volume(path)
    v.f.close()
    state.live = v.live_blocks()
    return pending, good, v.root[2], max(v.tail, v.wrap)


def main():
    work = tempfile.mkdtemp(prefix="gsboot")
    pending, good, head, _ = state(work)
    if pending:
        fail("the running system has not reported a successful boot")
    print("1. this boot is recorded as successful; its starting state is the one to fall back to")

    tool("vm.py", "type", f'FileWrite("D:/HomeSys.HC.Z","{BROKEN.decode()}",{len(BROKEN)});\\n')
    for _ in range(20):
        time.sleep(2)
        if state(work)[2] != head:
            break
    else:
        fail("the guest did not write the broken file")
    print("2. D:/HomeSys.HC replaced with a file that does not compile")

    q = vm.Qmp()
    q.cmd("system_reset")
    vm.pick_drive(q, "2")
    time.sleep(60)
    shot = os.path.join(ROOT, "build", "broken-boot.png")
    os.makedirs(os.path.dirname(shot), exist_ok=True)
    q.shot(shot)
    del q
    if not state(work)[0]:
        fail("the broken system reported a successful boot")
    print(f"3. booted from D: start-up did not finish (screenshot: {shot})")

    tool("vm.py", "boot", "--drive", "D")
    pending, good2, head2, tail = state(work)
    if pending or good2 != head2:
        fail("after the second boot the system is not recorded as good")
    d = dump(work, tail)
    if tool("glasssea.py", "check", d, check=False).returncode:
        fail("the partition does not pass glasssea.py check")
    if "failed boot" not in tool("glasssea.py", "log", d).stdout.decode():
        fail('no "failed boot" snapshot')
    stock = tool("redsea.py", "cat", os.environ.get("TOS_ISO") or vm.find_iso(), "HomeSys.HC.Z").stdout
    now = tool("glasssea.py", "cat", d, "HomeSys.HC.Z").stdout
    then = tool("glasssea.py", "cat", d, "HomeSys.HC.Z", "--at", "failed boot").stdout
    if now != stock:
        fail("HomeSys.HC was not restored")
    if then != BROKEN:
        fail("the broken file was not kept in the snapshot")
    report = tool("glasssea.py", "cat", d, "Tmp/GsFallback.TXT", check=False).stdout.decode(errors="replace")
    if "M HomeSys.HC.Z" not in report:
        fail(f"the fall-back report does not name the changed file:\n{report}")
    print("4. booted from D again: fell back to the last good state")
    print('   HomeSys.HC is restored; the broken one is kept in snapshot "failed boot"')
    print("   the report shown in TempleOS says:")
    for line in report.strip().splitlines():
        print("     " + line)

    before = state.live
    guest("if (GsCompactDrv('D')) @DONE@", "compacting D:")
    tool("vm.py", "boot", "--drive", "D")
    pending, good3, head3, tail = state(work)
    if pending or good3 != head3:
        fail("after compacting, the system did not boot from D")
    d = dump(work, tail)
    out = tool("glasssea.py", "check", d, check=False)
    if out.returncode:
        fail("after compacting, the partition does not pass glasssea.py check:\n" + out.stdout.decode(errors="replace"))
    if tool("glasssea.py", "cat", d, "HomeSys.HC.Z").stdout != stock:
        fail("after compacting, HomeSys.HC is wrong")
    print(f"5. compacted the boot volume ({before // 2} KB -> {state.live // 2} KB in the log) and booted from D again")

    kernel = tool("glasssea.py", "cat", d, "Kernel.BIN.C").stdout
    guest("U8 *gk=MAlloc(100000);MemSet(gk,0xF4,100000);"      # 100 KB of HLT instructions
          "if (GsFileWrite(GsVol('D'),\"/Kernel.BIN.C\",gk,100000) && GsBootCodeIns(GsVol('D'))) @DONE@",
          "installing the broken kernel")
    q = vm.Qmp()
    q.cmd("system_reset")
    tmp = os.path.join(work, "k.ppm")
    for _ in range(60):                                   # until the boot loader's text screen is up
        time.sleep(0.5)
        q.shot(tmp)
        with open(tmp, "rb") as f:
            if f.read(15).split()[1:3] != [b"640", b"480"]:
                break
    vm.settle(q, 1.5, 60)
    q.keys(["2"])
    time.sleep(20)
    shot = os.path.join(ROOT, "build", "broken-kernel.png")
    q.shot(shot)
    q.shot(tmp)
    with open(tmp, "rb") as f:
        if f.read(15).split()[1:3] == [b"640", b"480"]:
            fail("the broken kernel started TempleOS")
    del q
    print(f"6. installed a kernel that cannot start; booting from D hangs (screenshot: {shot})")
    tool("vm.py", "boot", "--drive", "D")
    pending, good4, head4, tail = state(work)
    if pending or good4 != head4:
        fail("after the kernel fall-back the system is not recorded as good")
    d = dump(work, tail)
    if tool("glasssea.py", "check", d, check=False).returncode:
        fail("after the kernel fall-back the partition does not pass glasssea.py check")
    if tool("glasssea.py", "cat", d, "Kernel.BIN.C").stdout != kernel:
        fail("the previous kernel was not put back as /Kernel.BIN.C")
    if "failed kernel" not in tool("glasssea.py", "log", d).stdout.decode():
        fail('no "failed kernel" snapshot')
    with open(d, "rb") as f:
        f.seek(4 * 512)
        tbl = f.read(512)
    if tbl[:4] != b"GSKT" or struct.unpack_from("<H", tbl, 4)[0] != 0:
        fail("the kernel table does not show a finished boot")
    print("   booted from D again: the boot block loaded the previous kernel,")
    print('   which is /Kernel.BIN.C again; the broken one is kept in snapshot "failed kernel"')
    print("PASS")


if __name__ == "__main__":
    main()
