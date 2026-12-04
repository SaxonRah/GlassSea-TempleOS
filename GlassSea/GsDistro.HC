//Build the GlassSea TempleOS install disc.
//  #include "C:/GlassSea/GsDistro";  GsDistro("C:/Tmp/GlassSea.ISO.C");
//build.py on the host does this for you and pulls the ISO out.
//
//Run it on a FAT32 TempleOS that has the GlassSea kernel patch and library
//installed (build.py does that). It follows TempleOS's own ::/Misc/DoDistro.HC:
//build a CD kernel, gather the tree in /Distro, and write a RedSea ISO. The
//differences are that the tree carries the GlassSea library, the kernel
//patch (already in /Kernel), the GlassSea installer in place of TempleOS's,
//and a start-up file (MakeHome.HC) that loads GlassSea.

U8 *GsDistroIns(U8 *buf,U8 *before,U8 *line)
{//A copy of buf with line put in front of the first place before occurs.
  U8 *p=StrFind(before,buf),*res;
  I64 ch;
  if (!p)
    return NULL;
  ch=*p;
  *p=0;
  res=MStrPrint("%s%s",buf,line);
  *p=ch;
  p=MStrPrint("%s%s",res,p);
  Free(res);
  return p;
}

Bool GsDistroHome(U8 *name)
{//Make a MakeHome.HC load GlassSea: the library before HomeSys.HC, which
//opens the terminals, and the note that the boot succeeded after it.
  U8 *buf=FileRead(name),*a=NULL,*b=NULL;
  Bool res=FALSE;
  if (buf && !StrFind("GlassSea",buf) &&
	(a=GsDistroIns(buf,"#include \"~/HomeSys\"","#include \"::/GlassSea/GsLoad\"\n")) &&
	(b=GsDistroIns(a,"Cd(\"..\");;","GsBootOk;\n"))) {
    FileWrite(name,b,StrLen(b));
    res=TRUE;
  }
  Free(buf);
  Free(a);
  Free(b);
  return res;
}

U0 GsDistroTree(U8 *name)
{
  U8 *a=MStrPrint("/%s",name),*b=MStrPrint("/Distro/%s",name);
  if (FileFind(a,,FUF_JUST_DIRS))
    CopyTree(a,b);
  Free(a);
  Free(b);
}

public Bool GsDistro(U8 *_out="C:/Tmp/GlassSea.ISO.C")
{
  U8 *out=FileNameAbs(_out);
  CDrv *dv;
  Bool res;
  Drv('C');
  Cd("/");
  DelTree("/Distro");
  Del(out);
  DirMk("/Distro");

  In(STD_DISTRO_DVD_CFG);	//The kernel that boots the disc
  BootDVDIns('C');

  Copy("/*","/Distro");
  Del("/Distro/" KERNEL_BIN_C);
  GsDistroTree("0000Boot");
  GsDistroTree("Adam");
  GsDistroTree("Apps");
  GsDistroTree("Compiler");
  GsDistroTree("Demo");
  GsDistroTree("Doc");
  GsDistroTree("Kernel");
  GsDistroTree("Misc");
  GsDistroTree("Downloads");
  DelTree("/Distro/Kernel/Stock");	//Backups made by the kernel patch installer
  DirMk("/Distro/Home");
  DirMk("/Distro/Tmp");
  DirMk("/Distro/Tmp/ScrnShots");
  DirMk("/Distro/GlassSea");
  Copy("/GlassSea/*.HC","/Distro/GlassSea");

  if (FileFind("/Distro/Adam/AutoComplete/ACDefs.DATA"))	//Expanded on first use; pack it again
    Move("/Distro/Adam/AutoComplete/ACDefs.DATA","/Distro/Adam/AutoComplete/ACDefs.DATA.Z");
  Move("/Distro/Misc/OSInstall.HC.Z","/Distro/Misc/OSInstallStock.HC.Z");
  Copy("/GlassSea/GsInstall.HC","/Distro/Misc/OSInstall.HC.Z");
  if (!GsDistroHome("/Distro/MakeHome.HC.Z")) {
    "GsDistro: /MakeHome.HC is not as TempleOS V5.03 has it\n";
    DelTree("/Distro");
    Free(out);
    return FALSE;
  }

  RedSeaISO(out,"/Distro","/Distro" BOOT_DIR_KERNEL_BIN_C);
  DelTree("/Distro");
  Cd("C:/Home");
  res=FileFind(out);
//TempleOS keeps the FAT block it changed last in memory. Whoever copies the
//ISO out of a running VM reads the disk itself, so write that block out.
  dv=Let2Drv(*out);
  if (dv->fs_type==FSt_FAT32 && Bt(&dv->fat_blk_dirty,0)) {
    BlkWrite(dv,dv->cur_fat_blk,dv->fat1+dv->cur_fat_blk_num,1);
    if (dv->fat2!=dv->fat1)
      BlkWrite(dv,dv->cur_fat_blk,dv->fat2+dv->cur_fat_blk_num,1);
    LBtr(&dv->fat_blk_dirty,0);
  }
  Free(out);
  return res;
}
