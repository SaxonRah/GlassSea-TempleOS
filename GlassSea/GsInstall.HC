//The GlassSea TempleOS installer. On the GlassSea ISO this file is
///Misc/OSInstall.HC, which the live disc runs when you answer yes to
//"Install onto hard drive". TempleOS's own installer is kept beside it as
///Misc/OSInstallStock.HC.
//
//It shows one page of settings, then: partitions the hard disk, makes C: a
//GlassSea volume, copies TempleOS onto it as one batch, builds its kernel
//there and installs the GlassSea boot code, and optionally installs a plain
//FAT32 copy of TempleOS on D: to fall back on.
//
//It finds the hard disk and CD drive by itself, as TempleOS's installer does
//for virtual machines.

//The live disc starts its terminals, and so this file, before start-up has
//finished loading GlassSea into Adam.  Wait for it.
I64 gsi_wait;
gsi_wait=0;
"\nLoading GlassSea ";
while (!HashFind("gs_loaded",adam_task->hash_table,-1) && gsi_wait++<1200) {
  if (!(gsi_wait%10))
    '.';
  Sleep(100);
};;
if (!HashFind("gs_loaded",adam_task->hash_table,-1))
  Adam("#include \"::/GlassSea/GsLoad\"");;
'\n';;

I64 gsi_layout,	//0=GlassSea plus rescue partition, 1=GlassSea only
    gsi_rescue,	//Rescue partition, percent of the disk
    gsi_policy,	//0=snapshots on request, 1=after every write, 2=after each good boot
    gsi_tour;	//Offer the tour at start-up
gsi_layout=0;
gsi_rescue=25;
gsi_policy=2;
gsi_tour=0;

Bool GsiPage()
{//The settings page. TRUE to go ahead.
  I64 ch;
  while (TRUE) {
    DocClear;
    "\n$$PURPLE$$GlassSea TempleOS setup$$FG$$\n\n"
	  "$$PURPLE$$1$$FG$$) Disk layout  ";
    if (gsi_layout)
      "GlassSea only\n";
    else
      "GlassSea + rescue\n";
    "$$PURPLE$$2$$FG$$) Rescue size  ";
    if (gsi_layout)
      "none\n";
    else
      "%d%% of the disk\n",gsi_rescue;
    "$$PURPLE$$3$$FG$$) Snapshots    ";
    switch (gsi_policy) {
      case 0: "only when you ask\n"; break;
      case 1: "after every write\n"; break;
      case 2: "after each good boot\n"; break;
    }
    "$$PURPLE$$4$$FG$$) Start-up tour ";
    if (gsi_tour)
      "offer it\n";
    else
      "don't ask\n";
    "\nTempleOS boots from GlassSea, on\n"
	  "drive C.  The rescue partition is\n"
	  "a plain FAT32 copy of TempleOS on\n"
	  "drive D, to boot if GlassSea ever\n"
	  "cannot.  GsSnap() takes a snapshot\n"
	  "at any time.\n"
	  "\n$$PURPLE$$1$$FG$$-$$PURPLE$$4$$FG$$ change a setting\n"
	  "$$PURPLE$$ENTER$$FG$$ install\n"
	  "$$PURPLE$$ESC$$FG$$ cancel\n";
    ch=GetChar(,FALSE);
    switch (ch) {
      case '1':
	gsi_layout^=1;
	break;
      case '2':
	if (gsi_rescue==10)
	  gsi_rescue=25;
	else if (gsi_rescue==25)
	  gsi_rescue=50;
	else
	  gsi_rescue=10;
	break;
      case '3':
	gsi_policy=(gsi_policy+1)%3;
	break;
      case '4':
	gsi_tour^=1;
	break;
      case '\n':
	return TRUE;
      case CH_ESC:
      case CH_SHIFT_ESC:
	return FALSE;
    }
  }
}

U0 GsiFiles(U8 drv_let)
{//Copy TempleOS from the disc, as TempleOS's installer does.
  U8 *st;
  ExePrint("CopyTree(\"::/\",\"%C:/\");",drv_let);
  ExePrint("DirMk(\"%C:/Tmp\");",drv_let);
  ExePrint("DirMk(\"%C:/Tmp/ScrnShots\");",drv_let);
  ExePrint("DirMk(\"%C:/Home\");",drv_let);
  st=MStrPrint("%C:/Home/DoDistro.HC.Z",drv_let);
  if (!FileFind(st))
    Copy("::/Misc/DoDistro.HC.Z",st);
  Free(st);
  st=MStrPrint("%C:/Home/MakeHome.HC.Z",drv_let);
  if (!FileFind(st))
    Copy("::/MakeHome.HC.Z",st);
  Free(st);
//The disc carries the AutoComplete dictionary packed. Unpack it now, or the
//first boot spends a minute on it.
  st=MStrPrint("%C:/Adam/AutoComplete/ACDefs.DATA",drv_let);
  ExePrint("if (FileFind(\"%s.Z\")) Move(\"%s.Z\",\"%s\");",st,st,st);
  Free(st);
}

Bool GsiInstall()
{
  CATARep *head=NULL,*ata_drv=NULL,*atapi_drv=NULL;
  CGsVol *v;
  U8 *cfg,*once;
  F64 r;
  I64 bits=0;
  if (!GsiPage) {
    "\nNothing was changed.\n";
    return FALSE;
  }
  "\n$$RED$$This erases the whole hard disk.$$FG$$\nContinue ";
  if (!YorN) {
    "\nNothing was changed.\n";
    return FALSE;
  }
  '\n';
  ATARep(FALSE,TRUE,&head);
  ATAIDDrvs(head,&ata_drv,&atapi_drv);
  if (!ata_drv) {
    "\nNo hard disk was found.  TempleOS's own installer can be given\n"
	  "the drive's I/O ports by hand:  #include \"::/Misc/OSInstallStock\";\n";
    return FALSE;
  }
//The answers to the questions asked when a kernel is built: boot from the
//drive being installed, a RAM drive B, the hard disk at C, the CD at T.
  if (atapi_drv)
    cfg=MStrPrint("\nB\n0x20000\nC\np%d\nTp%d\n\n\n\n",ata_drv->num,atapi_drv->num);
  else
    cfg=MStrPrint("\nB\n0x20000\nC\np%d\n\n\n\n",ata_drv->num);

  "\n$$PURPLE$$Partitioning the hard disk$$FG$$\n";
  In("C\np%d\nY",ata_drv->num);
  if (gsi_layout)
    DskPrt(,1.0);
  else {
    r=gsi_rescue/100.0;
    DskPrt(,1.0-r,r);
  }

  "\n$$PURPLE$$Making drive C a GlassSea volume$$FG$$\n";
  if (!GsFmtDrv('C',FALSE) || !(v=GsVol('C'))) {
    "\nCould not make drive C a GlassSea volume.\n";
    return FALSE;
  }
  "\n$$PURPLE$$Copying TempleOS to drive C$$FG$$\n";
  GsBegin(v);	//One batch: each directory is written once
  GsiFiles('C');
  if (!gsi_tour) {
    once="//Written by the GlassSea installer: start-up without the tour question.\n"
	  "//Delete this file to get TempleOS's own ::/Once.HC back.\n"
	  "U0 Tmp()\n{\n  OnceExe;\n  TipOfDay;\n  Type(\"::/Doc/Customize.DD\");\n}\n\nTmp;\n";
    FileWrite("C:/Home/Once.HC.Z",once,StrLen(once));
  }
  if (!GsEnd(v)) {
    "\nCopying failed.\n";
    return FALSE;
  }
  "\n$$PURPLE$$Building the kernel on drive C$$FG$$\n";
  FileWrite("C:/GlassSea/KCfg.TXT",cfg,StrLen(cfg));	//For GsKernel()
  In("%s",cfg);
  if (!GsKernelIns('C'))
    return FALSE;
  if (gsi_policy==1)
    bits=GS_POLICY_EVERY_WRITE;
  else if (gsi_policy==2)
    bits=GS_POLICY_ON_BOOT;
  GsPolicySet(v,bits);
  GsSnap(v,"installed");

  if (gsi_layout)
    BootMHDIns('C');
  else {
    "\n$$PURPLE$$Installing the rescue system on drive D$$FG$$\n";
    GsiFiles('D');
    In("%s",cfg);
    BootHDIns('D');
    BootMHDIns('D');	//The boot menu's own files live on the rescue partition
  }
  Free(cfg);
  LinkedLstDel(head);
  Cd("C:/Home");
  once="installed";
  FileWrite("C:/Tmp/GsInstalled.TXT",once,StrLen(once));
  "\n$$PURPLE$$GlassSea TempleOS is installed.$$FG$$\n\n"
	"Drive C is GlassSea and is the first choice in the boot menu.\n";
  if (!gsi_layout)
    "Drive D is the rescue system.\n";
  return TRUE;
}

if (GsiInstall) {
  "\nReboot Now ";
  if (YorN)
    Reboot;
}
