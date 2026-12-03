//Install TempleOS onto a GlassSea partition and make it bootable.
//  #include "C:/GlassSea/GsOsInst";  GsOsInst('D');
//gs_boot.py on the host does this for you.
//
//The files come from C:. The kernel is then rebuilt from the sources now on
//the GlassSea drive, with that drive as its boot drive, and TempleOS's own
//BootHDIns() puts the boot code into the partition's first block. That
//works unchanged because GlassSea keeps the same bytes free there as FAT32
//does, and because a file's data is one contiguous run of blocks.

U0 GsOsTree(U8 dst,U8 *name)
{
  U8 *a=MStrPrint("C:/%s",name),*b=MStrPrint("%C:/%s",dst,name);
  if (FileFind(a,,FUF_JUST_DIRS))
    CopyTree(a,b);
  Free(a);
  Free(b);
}

public Bool GsOsInst(U8 drv_let='D')
{
  CGsVol *v=GsVol(drv_let);
  CATARep *head=NULL,*ata_drv=NULL,*atapi_drv=NULL;
  U8 *st,*buf,*p;
  drv_let=ToUpper(drv_let);
  if (!v || !v->pdv) {
    "GsOsInst: %C is not a GlassSea partition\n",drv_let;
    return FALSE;
  }
  GsBegin(v);	//One batch: each directory is written once
  GsOsTree(drv_let,"0000Boot");
  GsOsTree(drv_let,"Adam");
  GsOsTree(drv_let,"Apps");
  GsOsTree(drv_let,"Compiler");
  GsOsTree(drv_let,"Demo");
  GsOsTree(drv_let,"Doc");
  GsOsTree(drv_let,"Kernel");
  GsOsTree(drv_let,"Misc");
  st=MStrPrint("%C:/",drv_let);
  Copy("C:/*.HC.Z",st);
  Copy("C:/*.DD.Z",st);
  Free(st);
  st=MStrPrint("%C:/Home",drv_let);
  DirMk(st);
  Copy("C:/Home/*.HC.Z",st);
  Free(st);
  st=MStrPrint("%C:/Tmp",drv_let);
  DirMk(st);
  Free(st);
  st=MStrPrint("%C:/GlassSea",drv_let);	//Its own copy of the driver
  DirMk(st);
  Copy("C:/GlassSea/*.HC",st);
  Free(st);
  st=MStrPrint("%C:/Home/MakeHome.HC.Z",drv_let);
  if (buf=FileRead(st)) {//Load the driver from the boot drive, not from C:
    if (p=StrFind("C:/GlassSea/GsLoad",buf)) {
      p[0]=':';
      FileWrite(st,buf,StrLen(buf));
    }
    Free(buf);
  }
  Free(st);
  if (!GsEnd(v)) {
    "GsOsInst: copying failed; nothing was changed\n";
    return FALSE;
  }
  GsSnap(v,"TempleOS files copied");

  //Rebuild the kernel on the GlassSea drive and install its boot code,
  //answering the configuration questions as the TempleOS VM installer does.
  ATARep(FALSE,TRUE,&head);
  ATAIDDrvs(head,&ata_drv,&atapi_drv);
  if (!ata_drv) {
    "GsOsInst: no hard drive found\n";
    return FALSE;
  }
  if (atapi_drv)
    In("\nB\n0x20000\nC\np%d\nTp%d\n\n\n\n",ata_drv->num,atapi_drv->num);
  else
    In("\nB\n0x20000\nC\np%d\n\n\n\n",ata_drv->num);
  if (!GsKernelIns(drv_let))	//BootHDIns() plus the GlassSea boot code
    return FALSE;
  LinkedLstDel(head);
  Cd("C:/Home");
  GsPolicySet(v,v->policy|GS_POLICY_ON_BOOT);
  GsSnap(v,"bootable");
  return TRUE;
}
