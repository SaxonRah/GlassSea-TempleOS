#!/usr/bin/env python3
"""kpatch.py - produce the patched TempleOS kernel sources GlassSea needs.

  kpatch.py TempleOS.ISO OUTDIR [TAG]

(build.py runs this and everything after it for you.)

Reads the stock V5.03 kernel sources out of the ISO, applies the edits below,
and writes only the changed files to OUTDIR/Kernel/..., together with a copy
of the GlassSea HolyC library and two scripts to run inside TempleOS:
GsKInst.HC installs everything and rebuilds the kernel, GsKUndo.HC puts the
stock kernel back. Stock TempleOS sources are not kept in this repository;
the patch is this file.

What the patch does: it adds a file system type, FSt_GLASSSEA, and at each
place where the kernel chooses between RedSea and FAT32 it adds a third case
that calls through a function pointer (fp_gs_...). The pointers are filled in
by GlassSea/GsDrv.HC after boot, so the driver itself stays ordinary HolyC
that can be edited and reloaded without rebuilding the kernel again.

One new file goes into the kernel: GlassSea/GsKernel.HC, installed as
/Kernel/BlkDev/FileSysGlassSea.HC. It is a small reader, there so the kernel
can boot from a GlassSea partition before any driver is loaded, and it keeps
files opened for block writes in memory until they are closed.

Two files outside the kernel, in /Adam/Opt/Boot, are patched as well:
BootMHDIns.HC accepts GlassSea partitions, and BootHDIns.HC hands over to the
driver after installing a kernel on one.
"""
import os, re, shutil, sys

import redsea

HOOKS = '''
//GlassSea file system hooks, set by GsDrv.HC. See FSt_GLASSSEA.
U8 *(*fp_gs_file_read)(CDrv *dv,U8 *cur_dir,U8 *filename,I64 *_size,I64 *_attr);
I64 (*fp_gs_file_write)(CDrv *dv,U8 *cur_dir,U8 *name,U8 *buf,I64 size,
	CDate cdt,I64 attr);
CDirEntry *(*fp_gs_files_find)(U8 *files_find_mask,I64 fuf_flags);
Bool (*fp_gs_file_find)(CDrv *dv,I64 cur_dir_clus,U8 *name,
	CDirEntry *_res,I64 fuf_flags);
Bool (*fp_gs_cd)(U8 *name,I64 cur_dir_clus);
Bool (*fp_gs_mk_dir)(CDrv *dv,U8 *cur_dir,U8 *name,I64 entry_cnt);
I64 (*fp_gs_files_del)(CDrv *dv,U8 *cur_dir,U8 *files_find_mask,
	I64 fuf_flags,Bool del_dir,Bool print_msg);
I64 gs_boot_fallback; //0=not booted from GlassSea, 1=normal boot, 2=fell back
'''
EXTERNS = "".join("extern " + line + "\n" for line in HOOKS.strip().split("\n")[1:]).replace("extern \t", "\t")

# RedSea routine -> hook. Every "case FSt_REDSEA:" that calls one of these
# gets a twin "case FSt_GLASSSEA:" calling the hook with the same arguments.
TWINS = {"RedSeaFileRead": "(*fp_gs_file_read)", "RedSeaFileWrite": "(*fp_gs_file_write)",
         "RedSeaFilesFind": "(*fp_gs_files_find)", "RedSeaFileFind": "(*fp_gs_file_find)",
         "RedSeaCd": "(*fp_gs_cd)", "RedSeaMkDir": "(*fp_gs_mk_dir)", "RedSeaFilesDel": "(*fp_gs_files_del)"}
CASE = re.compile(r"(?P<ind>[ \t]*)case FSt_REDSEA:\n(?P<body>(?:(?![ \t]*case ).*\n)+?)(?=(?P=ind)case FSt_FAT32:)")


def twin_cases(text, expected):
    count = 0

    def add(m):
        nonlocal count
        body = m.group("body")
        for old, new in TWINS.items():
            if old + "(" in body:
                count += 1
                return m.group(0) + m.group("ind") + "case FSt_GLASSSEA:\n" + body.replace(old, new)
        return m.group(0)
    text = CASE.sub(add, text)
    if count != expected:
        sys.exit(f"kpatch: expected {expected} RedSea call sites, found {count}; is this TempleOS V5.03?")
    return text


def swap(text, old, new):
    if text.count(old) != 1:
        sys.exit(f"kpatch: expected exactly one match for:\n{old}\nIs this TempleOS V5.03?")
    return text.replace(old, new)


def patch(name, t):
    if name == "KernelA.HH":
        t = swap(t, "#define MBR_PT_REDSEA\t0x88", "#define MBR_PT_REDSEA\t0x88\n#define MBR_PT_GLASSSEA\t0x47")
        return swap(t, "#define FSt_TYPES_NUM\t6", "#define FSt_GLASSSEA\t6 //Through the fp_gs_ hooks\n#define FSt_TYPES_NUM\t7")
    if name == "KExts.HC":
        return swap(t, "extern U0 RedSeaInit(CDrv *dv);\n", "extern U0 RedSeaInit(CDrv *dv);\nextern Bool GsKInit(CDrv *dv);\n")
    if name == "BlkDev/MakeBlkDev.HC":
        return swap(t, '#include "FileSysFAT"\n', '#include "FileSysFAT"\n#include "FileSysGlassSea"\n')
    if name == "BlkDev/DskAddDev.HC":
        # A partition of our type: make it readable at once if it holds a volume.
        return swap(t, "\t\tcase MBR_PT_NTFS:\n",
                    "\t\tcase MBR_PT_GLASSSEA:\n\t\t  dv->dv_signature=DRV_SIGNATURE_VAL;\n\t\t  dv->prt_num=num;\n"
                    "\t\t  res++;\n\t\t  dv->fs_type=FSt_UNKNOWN;\n\t\t  GsKInit(dv);\n\t\t  break;\n"
                    "\t\tcase MBR_PT_NTFS:\n")
    if name == "KernelC.HH":
        return swap(t, "extern CDoc *(*fp_doc_put)(CTask *task=NULL);",
                    "extern CDoc *(*fp_doc_put)(CTask *task=NULL);\n" + EXTERNS.rstrip("\n"))
    if name == "KDefine.HC":
        return swap(t, '"NULL\\0REDSEA\\0FAT32\\0ISO9660\\0NTFS\\0UNKNOWN\\0"',
                    '"NULL\\0REDSEA\\0FAT32\\0ISO9660\\0NTFS\\0UNKNOWN\\0GLASSSEA\\0"')
    if name == "KGlbls.HC":
        return swap(t, "U0 (*fp_set_std_palette)();\n", "U0 (*fp_set_std_palette)();\n" + HOOKS)
    if name == "BlkDev/DskFile.HC":
        return twin_cases(t, 3)
    if name == "BlkDev/DskFind.HC":
        return twin_cases(t, 3)
    if name == "BlkDev/DskDirB.HC":
        return twin_cases(t, 2)
    if name == "BlkDev/DskStrB.HC":
        return twin_cases(t, 2)
    if name == "BlkDev/DskCopy.HC":
        t = twin_cases(t, 1)
        # Copy takes files to or from GlassSea whole, not block by block.
        return swap(t, "  Free(absf1);\n  Free(absf2);\n  if (attr1!=attr2)\n    return CopySingleZ(f1,f2);",
                    "  i=Let2Drv(*absf1)->fs_type==FSt_GLASSSEA ||\n\tLet2Drv(*absf2)->fs_type==FSt_GLASSSEA;\n"
                    "  Free(absf1);\n  Free(absf2);\n  if (attr1!=attr2 || i)\n    return CopySingleZ(f1,f2);")
    if name == "BlkDev/DskDrv.HC":
        return swap(t, "    case FSt_REDSEA:\n    case FSt_FAT32:\n      return TRUE;",
                    "    case FSt_REDSEA:\n    case FSt_FAT32:\n    case FSt_GLASSSEA:\n      return TRUE;")
    if name == "BlkDev/DskClus.HC":
        # A GlassSea "cluster" is an object's header block, counted from the volume's
        # start; its data follows it.
        return swap(t, "    case FSt_REDSEA:\n      return c;\n    case FSt_FAT32:\n      return dv->data_area+c*dv->spc;",
                    "    case FSt_REDSEA:\n      return c;\n    case FSt_GLASSSEA:\n      return dv->drv_offset+c+1;\n"
                    "    case FSt_FAT32:\n      return dv->data_area+c*dv->spc;")
    if name == "BlkDev/DskCFile.HC":
        # A GlassSea file opened for writing is kept in memory and written whole when
        # it is closed: see "Files opened for writing" in GlassSea/GsKernel.HC.
        t = swap(t, "  if (f->dv->fs_type==FSt_REDSEA)\n    contiguous=TRUE;",
                 "  if (f->dv->fs_type==FSt_GLASSSEA && StrOcc(flags,'w'))\n"
                 "    return GsKFOpenW(f,full_name,flags,cnt);\n"
                 "  if (f->dv->fs_type==FSt_REDSEA || f->dv->fs_type==FSt_GLASSSEA)\n    contiguous=TRUE;")
        t = swap(t, "  CDirContext *dirc;\n  if (f) {\n",
                 "  CDirContext *dirc;\n  if (f) {\n    if (f->flags & FF_GS_MEM) {\n      GsKFClose(f);\n      return;\n    }\n")
        for rw, flag in (("Read", "FALSE"), ("Write", "TRUE")):
            t = swap(t, f"Bool FBlk{rw}(CFile *f,U8 *buf,I64 blk=FFB_NEXT_BLK,I64 cnt=1)\n"
                     f"{{//{rw} [nth,n+cnt) blks of file.\n  CDrv *dv=f->dv;\n"
                     "  I64 spc=dv->spc,i,j,c=f->de.clus" + (",c1" if rw == "Write" else "") + ";\n"
                     "  if (!f || !dv) return FALSE;\n",
                     f"Bool FBlk{rw}(CFile *f,U8 *buf,I64 blk=FFB_NEXT_BLK,I64 cnt=1)\n"
                     f"{{//{rw} [nth,n+cnt) blks of file.\n  CDrv *dv=f->dv;\n"
                     "  I64 spc=dv->spc,i,j,c=f->de.clus" + (",c1" if rw == "Write" else "") + ";\n"
                     "  if (!f || !dv) return FALSE;\n"
                     f"  if (f->flags & FF_GS_MEM)\n    return GsKFBlk(f,buf,blk,cnt,{flag});\n")
        return swap(t, "    if (f->dv->fs_type!=FSt_REDSEA &&\n", "    if (f->dv->fs_type!=FSt_REDSEA && f->dv->fs_type!=FSt_GLASSSEA &&\n")
    raise KeyError(name)


# Outside the kernel: compiled from source at boot, so no rebuild is needed.
def patch_bootmhd(t):
    old = "dv->fs_type!=FSt_REDSEA && dv->fs_type!=FSt_FAT32"
    if t.count(old) != 2:
        sys.exit("kpatch: BootMHDIns.HC is not as expected; is this TempleOS V5.03?")
    return t.replace(old, old + " &&\n\tdv->fs_type!=FSt_GLASSSEA")


def patch_boothd(t):
    """BootHDIns writes TempleOS's boot code. On a GlassSea drive, have it hand
    over to the driver afterwards, which puts back the boot code that can fall
    back to the last good kernel. The driver is found by name: this file is
    compiled before the driver is loaded."""
    old = "\t  BlkWrite(dv,&br,dv->drv_offset,1);\n"
    if t.count(old) != 1:
        sys.exit("kpatch: BootHDIns.HC is not as expected; is this TempleOS V5.03?")
    return t.replace(old, old + "\t  if (dv->fs_type==FSt_GLASSSEA &&\n"
                     "\t\tHashFind(\"GsKernelPost\",adam_task->hash_table,HTT_FUN))\n"
                     "\t    ExePrint(\"GsKernelPost('%C');\",dv->drv_let);\n")


ADAM_FILES = {"BootMHDIns.HC": patch_bootmhd, "BootHDIns.HC": patch_boothd}     # in /Adam/Opt/Boot


FILES = ["KernelA.HH", "KernelC.HH", "KDefine.HC", "KGlbls.HC", "KExts.HC", "BlkDev/MakeBlkDev.HC",
         "BlkDev/DskAddDev.HC", "BlkDev/DskFile.HC", "BlkDev/DskFind.HC",
         "BlkDev/DskDirB.HC", "BlkDev/DskStrB.HC", "BlkDev/DskCopy.HC", "BlkDev/DskDrv.HC", "BlkDev/DskClus.HC",
         "BlkDev/DskCFile.HC"]

INSTALL = '''//Installs the GlassSea kernel patch and library and rebuilds the kernel.
//Made by kpatch.py. Run once:  #include "T:/GsKInst";  then reboot.
//The stock files are kept in C:/Kernel/Stock.

U0 GsKCopy(U8 *name)
{
  U8 *src=MStrPrint("T:/Kernel/%s",name),
     *dst=MStrPrint("C:/Kernel/%s.Z",name),
     *bak=MStrPrint("C:/Kernel/Stock/%s.Z",name);
  if (!FileFind(bak))
    Copy(dst,bak);
  Copy(src,dst);
  Free(src);
  Free(dst);
  Free(bak);
}

U0 GsKHome()
{//Load GlassSea at every boot: add one line to the home start-up file,
//ahead of HomeSys.HC, which opens the terminals.
  U8 *buf=FileRead("C:/Home/MakeHome.HC.Z"),*p,*res;
  if (buf && !StrFind("GlassSea",buf)) {
    if (p=StrFind("#include \\"~/HomeSys\\"",buf)) {
      *p=0;
      res=MStrPrint("%s#include \\"::/GlassSea/GsLoad\\"\\n#%s",buf,p+1);
    } else
      res=MStrPrint("%s\\n#include \\"::/GlassSea/GsLoad\\"\\n",buf);
    FileWrite("C:/Home/MakeHome.HC.Z",res,StrLen(res));
    Free(res);
  }
  Free(buf);
}

U0 GsKRebuild()
{//Answer BootHDIns's questions the way the TempleOS VM installer does.
  CATARep *head=NULL,*ata_drv=NULL,*atapi_drv=NULL;
  ATARep(FALSE,TRUE,&head);
  ATAIDDrvs(head,&ata_drv,&atapi_drv);
  if (!ata_drv) {
    "GsKInst: no hard drive found\\n";
    return;
  }
  if (atapi_drv)
    In("\\nB\\n0x20000\\nC\\np%d\\nTp%d\\n\\n\\n\\n",ata_drv->num,atapi_drv->num);
  else
    In("\\nB\\n0x20000\\nC\\np%d\\n\\n\\n\\n",ata_drv->num);
  BootHDIns('C');
  LinkedLstDel(head);
}

DirMk("C:/Kernel/Stock");
DirMk("C:/Kernel/Stock/BlkDev");
DelTree("C:/GlassSea");
DirMk("C:/GlassSea");
Copy("T:/GlassSea/*","C:/GlassSea");
GsKHome;
@COPIES@
Copy("T:/GlassSea/GsKernel.HC","C:/Kernel/BlkDev/FileSysGlassSea.HC.Z");
@ADAM@
GsKRebuild;
FileWrite("C:/Home/GsKDone.TXT","@TAG@",StrLen("@TAG@"));
"\\nGlassSea kernel patch installed.Reboot to use it.\\n";
'''

def main():
    if len(sys.argv) not in (3, 4):
        sys.exit(__doc__)
    iso, out = sys.argv[1], sys.argv[2]
    tag = sys.argv[3] if len(sys.argv) == 4 else "done"    # written to C:/Home/GsKDone.TXT when a script finishes
    v = redsea.Volume(iso)
    try:
        for name in FILES:
            src = v.read(v.find("Kernel/" + name + ".Z")).decode("latin-1")
            dest = os.path.join(out, "Kernel", *name.split("/"))
            os.makedirs(os.path.dirname(dest), exist_ok=True)
            with open(dest, "wb") as f:
                f.write(patch(name, src).encode("latin-1"))
        for name, fn in ADAM_FILES.items():
            src = v.read(v.find(f"Adam/Opt/Boot/{name}.Z")).decode("latin-1")
            dest = os.path.join(out, "Adam", "Opt", "Boot", name)
            os.makedirs(os.path.dirname(dest), exist_ok=True)
            with open(dest, "wb") as f:
                f.write(fn(src).encode("latin-1"))
    finally:
        v.close()
    lib = os.path.join(os.path.dirname(os.path.abspath(__file__)), "GlassSea")
    shutil.rmtree(os.path.join(out, "GlassSea"), ignore_errors=True)   # no files from an earlier checkout
    os.makedirs(os.path.join(out, "GlassSea"), exist_ok=True)
    for n in sorted(os.listdir(lib)):
        shutil.copy(os.path.join(lib, n), os.path.join(out, "GlassSea", n))
    with open(os.path.join(out, "GsKInst.HC"), "w", newline="\n") as f:
        adam = "".join(f'if (!FileFind("C:/Kernel/Stock/{n}.Z"))\n'
                       f'  Copy("C:/Adam/Opt/Boot/{n}.Z","C:/Kernel/Stock/{n}.Z");\n'
                       f'Copy("T:/Adam/Opt/Boot/{n}","C:/Adam/Opt/Boot/{n}.Z");\n' for n in ADAM_FILES)
        f.write(INSTALL.replace("@COPIES@", "\n".join(f'GsKCopy("{n}");' for n in FILES))
                .replace("@ADAM@\n", adam).replace("@TAG@", tag))
    undo = INSTALL[INSTALL.index("U0 GsKRebuild()"):INSTALL.index('DirMk("C:/Kernel/Stock");')]
    with open(os.path.join(out, "GsKUndo.HC"), "w", newline="\n") as f:
        f.write("//Puts back the stock kernel files saved by GsKInst and rebuilds the kernel.\n"
                "//Made by kpatch.py. Run:  #include \"T:/GsKUndo\";  then reboot.\n\n" + undo
                + "".join(f'Copy("C:/Kernel/Stock/{n}.Z","C:/Kernel/{n}.Z");\n' for n in FILES)
                + "".join(f'Copy("C:/Kernel/Stock/{n}.Z","C:/Adam/Opt/Boot/{n}.Z");\n' for n in ADAM_FILES)
                + f'GsKRebuild;\nFileWrite("C:/Home/GsKDone.TXT","{tag}",{len(tag)});\n'
                + '"\\nStock kernel restored.Reboot to use it.\\n";\n')
    print(f"{len(FILES)} patched kernel files, GsKInst.HC and GsKUndo.HC written to {out}")


if __name__ == "__main__":
    main()
