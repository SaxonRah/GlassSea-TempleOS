#!/usr/bin/env python3
"""vm.py - run and script a TempleOS VM under QEMU (stdlib only; Windows, Linux, macOS).

  vm.py install [--headless]   boot the disc with a new blank disk attached (run the installer)
  vm.py start [--headless] [--cd X]  boot from the installed disk
  vm.py boot [--headless] [--drive D]
                               start (or reset) and wait at the TempleOS command prompt:
                               picks the drive in the boot loader (C by default),
                               declines the tour
  vm.py status | stop | reset
  vm.py cd disc.iso            swap the CD (then DskChg('T'); in the guest)
  vm.py shot out.png           screenshot the guest display
  vm.py type "Dir;\\n"          type text into the guest (\\n = Enter)
  vm.py start --disc           start from the disc, with the hard disk as it is
  vm.py disk2 [SIZE]           give the VM a blank second hard disk (default 1G), for backups
  vm.py key ctrl-alt-c         press one key combo (QEMU qcode names)
  vm.py settle [--quiet 2]     block until the screen stops changing
  vm.py snap save|load|del NAME    whole-VM snapshots (disk + RAM)
  vm.py snap list
  vm.py qmp "{\\"execute\\":\\"query-status\\"}"   raw QMP escape hatch

Several VMs can exist side by side. Each has a name, a folder vms/NAME/ for
its disk and state, and its own ports:

  vm.py --vm test boot         or set TOS_VM=test

The default is "main". build.py uses "build" and the tests use "test".

install boots TOS_ISO if set, else build/TempleOS-GlassSea.ISO if you have
built it, else TempleOS.ISO next to this file.

Control goes through QMP on 127.0.0.1 (port 4444 for "main", 4454 for
"build", 4464 for "test"), so any of this can be driven from other scripts.
The guest's COM1 is on the next port up and the live disk is served
read-only over NBD on the one after that, for redsea.py. Other env: TOS_MEM
(MB), TOS_CPUS, TOS_DISK_SIZE, TOS_ACCEL (e.g. whpx, kvm, hvf, tcg), TOS_AUDIO
(e.g. dsound, pa), TOS_QEMU_DIR (folder holding qemu-system-x86_64), and
TOS_DISK, TOS_RUN, TOS_QMP_PORT, TOS_SERIAL_PORT, TOS_NBD_PORT to override
where a VM lives.
"""
import argparse, json, os, shutil, socket, subprocess, sys, time, zlib

WIN = os.name == "nt"
HERE = os.path.dirname(os.path.abspath(__file__))
if __name__ == "__main__" and "--vm" in sys.argv[1:-1]:      # before anything reads the environment
    _i = sys.argv.index("--vm")
    os.environ["TOS_VM"] = sys.argv[_i + 1]
    del sys.argv[_i:_i + 2]
E = os.environ.get
VM = E("TOS_VM") or "main"
_SLOT = {"main": 0, "build": 1, "test": 2}.get(VM, 3 + zlib.crc32(VM.encode()) % 40)
RUN = E("TOS_RUN") or os.path.join(HERE, "vms", VM, "run")
DISK = E("TOS_DISK") or os.path.join(HERE, "vms", VM, "disk.qcow2")
DISK2 = os.path.join(os.path.dirname(DISK), "disk2.qcow2")
MEM, CPUS, DISK_SIZE = E("TOS_MEM", "2048"), E("TOS_CPUS", "2"), E("TOS_DISK_SIZE", "2G")
QMP_PORT = int(E("TOS_QMP_PORT") or 4444 + 10 * _SLOT)
SERIAL_PORT = int(E("TOS_SERIAL_PORT") or QMP_PORT + 1)
NBD_PORT = int(E("TOS_NBD_PORT") or QMP_PORT + 2)
DISC = os.path.join(HERE, "build", "TempleOS-GlassSea.ISO")
LOG = os.path.join(RUN, "qemu.log")

SYMS = {" ": "spc", "\n": "ret", "\t": "tab", "-": "minus", "=": "equal",
        "[": "bracket_left", "]": "bracket_right", ";": "semicolon",
        "'": "apostrophe", "`": "grave_accent", "\\": "backslash",
        ",": "comma", ".": "dot", "/": "slash"}
SHIFTED = dict(zip('~!@#$%^&*()_+{}|:"<>?', "`1234567890-=[]\\;',./"))


def die(msg):
    sys.exit(f"vm: {msg}")


def stock_iso():
    """The TempleOS V5.03 disc everything is built from."""
    for p in (os.path.join(HERE, "TempleOS.ISO"), os.path.join(HERE, "iso", "TempleOS.ISO")):
        if os.path.exists(p):
            return p
    return None


def find_iso():
    for p in (E("TOS_ISO"), DISC, stock_iso()):
        if p and os.path.exists(p):
            return p
    return None


def tool(name):
    dirs = [E("TOS_QEMU_DIR"), r"C:\Program Files\qemu", "/opt/homebrew/bin", "/usr/local/bin"]
    for d in dirs:
        if d:
            p = os.path.join(d, name + (".exe" if WIN else ""))
            if os.path.exists(p):
                return p
    return shutil.which(name) or die(f"{name} not found; add QEMU's folder to PATH or set TOS_QEMU_DIR")


def connect():
    try:
        return socket.create_connection(("127.0.0.1", QMP_PORT), timeout=2)
    except OSError:
        return None


def running():
    s = connect()
    if s:
        s.close()
    return bool(s)


class Qmp:
    def __init__(self):
        self.s = connect() or die("VM is not running (vm.py start)")
        self.s.settimeout(120)
        self.f = self.s.makefile("rw", encoding="utf-8", newline="\n")
        self._read()                       # greeting
        self.cmd("qmp_capabilities")

    def _read(self):
        while True:
            msg = json.loads(self.f.readline())
            if "event" not in msg:         # skip async events
                return msg

    def raw(self, obj):
        self.f.write(json.dumps(obj) + "\n")
        self.f.flush()
        return self._read()

    def cmd(self, execute, **args):
        r = self.raw({"execute": execute, "arguments": args} if args else {"execute": execute})
        if "error" in r:
            die(f"{execute}: {r['error']['desc']}")
        return r["return"]

    def hmp(self, line):
        return self.cmd("human-monitor-command", **{"command-line": line})

    def keys(self, names, hold=40):
        """Press the keys together, then let go. Down and up are sent as separate
        events: QEMU's send-key lets go on the guest's clock, which runs late when
        the guest is busy, and a Shift still down then changes the next key."""
        def send(down, key):
            self.cmd("input-send-event", events=[
                {"type": "key", "data": {"down": down, "key": {"type": "qcode", "data": key}}}])
        for k in names:                       # one at a time, so Shift is down before the letter
            send(True, k)                     # and still down when the letter comes up
            if len(names) > 1:
                time.sleep(0.03)
        time.sleep(hold / 1000)
        for k in names[::-1]:
            send(False, k)
            if len(names) > 1:
                time.sleep(0.03)
        time.sleep(0.02)

    def hmp(self, line):
        return self.cmd("human-monitor-command", **{"command-line": line})

    def keys(self, names, hold=40):
        """Press the keys together, then let go. Down and up are sent as separate
        events: QEMU's send-key lets go on the guest's clock, which runs late when
        the guest is busy, and a Shift still down then changes the next key."""
        def send(down, order):
            self.cmd("input-send-event", events=[
                {"type": "key", "data": {"down": down, "key": {"type": "qcode", "data": k}}} for k in order])
        send(True, names)
        time.sleep(hold / 1000)
        send(False, names[::-1])
        time.sleep(0.02)

    def shot(self, path):
        self.cmd("screendump", filename=os.path.abspath(path),
                 format="png" if path.lower().endswith(".png") else "ppm")


def launch(a, install):
    if running():
        die("VM already running (vm.py stop)")
    qemu, iso = tool("qemu-system-x86_64"), find_iso()
    os.makedirs(RUN, exist_ok=True)
    os.makedirs(os.path.dirname(DISK), exist_ok=True)
    if install:
        if not iso:
            die("no disc to install from: put TempleOS.ISO next to vm.py and run build.py")
        if os.path.exists(DISK) and not a.force:
            die(f"{DISK} exists; use --force to wipe it")
        subprocess.run([tool("qemu-img"), "create", "-q", "-f", "qcow2", DISK, DISK_SIZE], check=True)
        if os.path.exists(DISK2):          # a new VM starts with one disk
            os.remove(DISK2)
    elif not os.path.exists(DISK):
        die(f"no disk at {DISK} (run vm.py install first)")
    accel = E("TOS_ACCEL") or ("kvm" if os.path.exists("/dev/kvm") else "tcg")
    cmd = [qemu, "-name", f"TempleOS ({VM})", "-machine", "pc",
           "-accel", accel, "-m", MEM, "-smp", CPUS, "-rtc", "base=localtime",
           "-drive", f"file={DISK},format=qcow2,if=ide,index=0,media=disk,node-name=disk0",
           "-audiodev", f"{E('TOS_AUDIO', 'none')},id=snd", "-machine", "pcspk-audiodev=snd",
           "-qmp", f"tcp:127.0.0.1:{QMP_PORT},server=on,wait=off",
           "-serial", f"tcp:127.0.0.1:{SERIAL_PORT},server=on,wait=off"]
    if os.path.exists(DISK2):                # a second hard disk, if "vm.py disk2" made one
        cmd += ["-drive", f"file={DISK2},format=qcow2,if=ide,index=2,media=disk"]
    if a.headless:
        cmd += ["-display", "none"]
    cd = getattr(a, "cd", None) or iso
    if cd:
        cmd += ["-drive", f"file={cd},format=raw,if=ide,index=1,media=cdrom,readonly=on,id=cd0"]
    # once=d: the installer's reboot lands on the disk. --disc: the same for a disk that is installed already
    cmd += ["-boot", "once=d" if install or getattr(a, "disc", False) else "c"]
    if a.fg:                               # debugging: QEMU owns this console until it exits
        print(subprocess.list2cmdline(cmd))
        rc = subprocess.run(cmd).returncode
        sys.exit(f"vm: QEMU exited with code {rc} (0x{rc & 0xFFFFFFFF:08X})")
    log = open(LOG, "w")
    kw = ({"creationflags": subprocess.CREATE_NEW_PROCESS_GROUP | (subprocess.CREATE_NO_WINDOW if a.headless else 0)}
          if WIN else {"start_new_session": True})
    proc = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=log, stderr=log, **kw)
    deadline = time.time() + 30
    while time.time() < deadline and proc.poll() is None:
        if running():
            export_disk(Qmp())
            return print(f"started (pid {proc.pid}); control on 127.0.0.1:{QMP_PORT}")
        time.sleep(0.1)
    rc = proc.poll()
    log.close()
    if rc is None:
        proc.kill()
    if install:
        try:
            os.remove(DISK)                # don't leave a blank disk behind
        except OSError:
            pass
    die(("QEMU never opened its control port" if rc is None else
         f"QEMU exited with code {rc} (0x{rc & 0xFFFFFFFF:08X})") +
        f"\n--- command ---\n{subprocess.list2cmdline(cmd)}\n--- output ---\n{open(LOG).read() or '(none)'}"
        "\nRe-run with --fg to see QEMU's own messages in this console.")


def export_disk(q):
    """Serve the live disk read-only over NBD so redsea.py can read it while the VM runs."""
    q.cmd("nbd-server-start", addr={"type": "inet", "data": {"host": "127.0.0.1", "port": str(NBD_PORT)}})
    q.cmd("block-export-add", type="nbd", id="disk0-export", **{"node-name": "disk0"}, name="disk0")


def type_text(q, text):
    for ch in text.encode().decode("unicode_escape"):
        shift = ch.isupper() or ch in SHIFTED
        base = SHIFTED.get(ch, ch).lower()
        code = SYMS.get(base, base)
        if not (code in SYMS.values() or (len(code) == 1 and code.isalnum())):
            die(f"can't type {ch!r}")
        q.keys((["shift"] if shift else []) + [code])


def settle(q, quiet, timeout, tol=0.01):
    """Wait until less than `tol` of the screen changes for `quiet` seconds
    (the tolerance absorbs blinking cursors and the clock)."""
    tmp = os.path.join(RUN, "settle.ppm")
    last, since, t0 = None, time.time(), time.time()
    while time.time() - t0 < timeout:
        q.shot(tmp)
        cur = open(tmp, "rb").read()
        if last is None or len(cur) != len(last) or \
                sum(x != y for x, y in zip(cur, last)) > tol * len(cur):
            last, since = cur, time.time()
        elif time.time() - since >= quiet:
            return
        time.sleep(0.25)
    die(f"screen still changing after {timeout}s")


def press(q, key, what, tmp=None):
    """Press a key and make sure the screen reacted to it."""
    tmp = tmp or os.path.join(RUN, "press.ppm")

    def frame():
        q.shot(tmp)
        with open(tmp, "rb") as f:
            return f.read()

    for _ in range(6):
        before = frame()
        q.keys([key])
        time.sleep(1.5)
        after = frame()
        if len(before) != len(after) or sum(x != y for x, y in zip(before, after)) > 0.002 * len(before):
            return
    die(f"no reaction to the key for: {what}")


def idle(q, state, need=3):
    """Call repeatedly: True once the screen has stopped changing, apart from the clock in the
    top line and a blinking cursor, for need calls in a row. state is a list this function
    keeps its last frame in."""
    tmp = os.path.join(RUN, "idle.ppm")
    q.shot(tmp)
    with open(tmp, "rb") as f:
        frame = f.read()
    body = frame[len(frame) - 640 * 3 * (480 - 8):]         # without the top text line
    same = bool(state) and len(state[0]) == len(body) and \
        sum(x != y for x, y in zip(state[0], body)) < 600
    state[:] = [body, (state[1] + 1 if same else 0) if len(state) > 1 else 0]
    return state[1] >= need


def wait_graphics(q, secs=120):
    """Wait until the guest is in TempleOS's 640x480 mode (out of the BIOS and boot loader)."""
    tmp = os.path.join(RUN, "wait.ppm")
    deadline = time.time() + secs
    while time.time() < deadline:
        time.sleep(0.5)
        q.shot(tmp)
        with open(tmp, "rb") as f:
            if f.read(15).split()[1:3] == [b"640", b"480"]:
                return True
    return False


def pick_drive(q, key="1"):
    """From power-on or reset: choose an entry in the TempleOS boot loader and
    wait until TempleOS has switched to graphics mode."""
    tmp = os.path.join(RUN, "boot.ppm")

    def frame():
        q.shot(tmp)
        with open(tmp, "rb") as f:
            return f.read()

    def graphics():                         # TempleOS runs at 640x480; BIOS and boot loader are text mode
        return frame()[:15].split()[1:3] == [b"640", b"480"]

    def wait(cond, secs):
        t0 = time.time()
        while time.time() - t0 < secs:
            if cond():
                return True
            time.sleep(0.5)
        return False

    wait(lambda: not graphics(), 30)        # until the screen from before a reset is gone
    for _ in range(6):                      # one key press per try: a burst of keys jams the guest keyboard
        settle(q, 1.5, 60)                  # the boot loader menu is up and waiting
        q.keys([key])                       # "1. Drive C", "2. Drive D"
        if wait(graphics, 20):
            break
    else:
        die("TempleOS did not start; is it installed on this disk?")


def to_prompt(q, timeout=600, key="1"):
    """From power-on or reset to the TempleOS command line, hands-free."""
    tmp = os.path.join(RUN, "boot.ppm")

    def frame():
        q.shot(tmp)
        with open(tmp, "rb") as f:
            return f.read()

    pick_drive(q, key)
    started = time.time()
    settle(q, 3, timeout)                   # desktop is up and waiting at "Take Tour(y or n)?"
    # TempleOS resets the keyboard while it installs its mouse driver in the
    # background, and keys typed during that are lost. Give it time to finish.
    time.sleep(max(0, 20 - (time.time() - started)))
    for _ in range(6):
        before = frame()
        type_text(q, "n")
        time.sleep(1.5)
        after = frame()
        if sum(x != y for x, y in zip(before, after)) > 0.002 * len(before):
            break                           # the screen reacted, so the key arrived
    else:
        die("TempleOS is not responding to the keyboard")
    settle(q, 2, 120)
    q.keys(["backspace"])                   # if the "n" landed on a command line instead, take it back
    time.sleep(1)


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="c", required=True)
    s = sub.add_parser("install"); s.add_argument("--headless", action="store_true"); s.add_argument("--fg", action="store_true"); s.add_argument("--force", action="store_true")
    s = sub.add_parser("start"); s.add_argument("--headless", action="store_true"); s.add_argument("--fg", action="store_true"); s.add_argument("--cd", help="disc image to insert instead of TempleOS.ISO")
    s.add_argument("--disc", action="store_true", help="boot from the disc this once, not the hard disk")
    s = sub.add_parser("disk2"); s.add_argument("size", nargs="?", default="1G")
    s = sub.add_parser("boot"); s.add_argument("--headless", action="store_true")
    s.add_argument("--drive", default="C", help="boot loader entry: C or D")
    for n in ("status", "stop", "reset"):
        sub.add_parser(n)
    sub.add_parser("cd").add_argument("path")
    sub.add_parser("shot").add_argument("path")
    sub.add_parser("type").add_argument("text")
    sub.add_parser("key").add_argument("combo")
    s = sub.add_parser("settle"); s.add_argument("--quiet", type=float, default=2); s.add_argument("--timeout", type=float, default=120)
    s = sub.add_parser("snap"); s.add_argument("op", choices=["save", "load", "del", "list"]); s.add_argument("name", nargs="?")
    sub.add_parser("qmp").add_argument("json")
    a = p.parse_args()

    if a.c in ("install", "start"):
        return launch(a, a.c == "install")
    if a.c == "disk2":                     # a blank second hard disk, there from the next start on
        if running():
            die("stop the VM first (vm.py stop)")
        subprocess.run([tool("qemu-img"), "create", "-q", "-f", "qcow2", DISK2, a.size], check=True)
        return print(f"{DISK2}: {a.size}; in TempleOS, GsDiskNew; makes it a GlassSea drive")
    if a.c == "boot":
        if running():
            Qmp().cmd("system_reset")
        else:
            a.fg = a.force = False
            launch(a, False)
        to_prompt(Qmp(), key=str(ord(a.drive.upper()) - ord("C") + 1))
        return print(f"TempleOS is at the command prompt (boot loader entry: drive {a.drive.upper()})")
    if a.c == "status":
        return print(Qmp().cmd("query-status")["status"] if running() else "stopped")
    q = Qmp()
    if a.c == "stop":
        try:
            q.raw({"execute": "quit"})
        except (OSError, ValueError):      # QEMU may drop the socket before replying
            pass
    elif a.c == "reset":
        q.cmd("system_reset")
    elif a.c == "cd":                      # swap the disc; in the guest run DskChg('T');
        path = os.path.abspath(a.path)
        q.cmd("blockdev-change-medium", device="cd0", filename=path, format="raw")
        for _ in range(50):                 # wait for the drive to close on the new disc
            cd = [b for b in q.cmd("query-block") if b.get("device") == "cd0"]
            if cd and not cd[0].get("tray_open") and cd[0].get("inserted", {}).get("file") == path:
                break
            time.sleep(0.2)
        time.sleep(3)                       # and for the guest to be able to notice
    elif a.c == "shot":
        q.shot(a.path)
    elif a.c == "type":
        type_text(q, a.text)
    elif a.c == "key":
        q.keys(a.combo.split("-"))
    elif a.c == "settle":
        settle(q, a.quiet, a.timeout)
    elif a.c == "snap":
        if a.op == "list":
            return print(q.hmp("info snapshots"), end="")
        if not a.name:
            die("snap needs a NAME")
        out = q.hmp({"save": "savevm", "load": "loadvm", "del": "delvm"}[a.op] + " " + a.name)
        if out.strip():
            die(out.strip())
    elif a.c == "qmp":
        print(json.dumps(q.raw(json.loads(a.json)), indent=1))


if __name__ == "__main__":
    main()
