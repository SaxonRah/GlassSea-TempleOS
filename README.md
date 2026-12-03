# GlassSea-TempleOS
A new kind of file system for Temple OS.

GlassSea is a content-addressed, append-only file system for TempleOS: every
write is a new hashed block, a snapshot is a single root hash, and rolling the
whole system back is just pointing at an older root. The name is the
counterpart to TempleOS's own RedSea file system: the "sea of glass, like
crystal" of Revelation 4:6, a sea that never moves.

Status: tooling only. The file system itself is not written yet.

## Running TempleOS in a VM

`vm.py` runs stock TempleOS V5.03 under QEMU and lets scripts drive it. It
needs Python 3 and QEMU, and expects `TempleOS.ISO` next to it (the ISO is not
kept in this repo).

    python vm.py install        # boot the ISO with a fresh disk; answer y, y, any key, y
    python vm.py snap save fresh
    python vm.py start          # later boots; press 1 at the boot loader
    python vm.py stop

Scripting commands: `type`, `key`, `shot`, `settle`, `snap`, `qmp`. Run
`python vm.py -h` for the full list and the environment variables.
