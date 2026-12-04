//GlassSea as a drive letter.
//Needs a kernel built with the GlassSea patch (kpatch.py), which adds
//FSt_GLASSSEA and the fp_gs_ hooks this file fills in. Needs Sha256.HC and
//GlassSea.HC.
//
//  GsMount("C:/Home/Vol.BIN.C");	//Becomes drive Q, R or S
//  Dir("Q:/");  Copy("C:/Home/*","Q:/Home");  Ed("Q:/Home/Notes.TXT");
//  GsSnap(GsVol('Q'),"before I break it");
//  GsBegin(GsVol('Q'));  CopyTree("C:/Demo","Q:/Demo");  GsEnd(GsVol('Q'));
//  GsUnmount('Q');
//
//TempleOS reserves letters Q to S for writable file-backed drives.
//
//A volume can also fill a hard disk partition, which then keeps its own
//drive letter:
//
//  GsFmtDrv('D');			//Erases D and makes it GlassSea
//
//Such a partition is picked up again at every boot, when this file loads.
//
//On any GlassSea drive, each snapshot can be read as a directory under
///.snap (see GlassSea.HC).
//
//This file belongs in the Adam task (it is loaded there at boot by
//::/GlassSea/GsLoad.HC): the kernel calls into it from every task, so it
//must not disappear when the window that loaded it is closed. It can be
//loaded again at any time; drives that are mounted are taken over by the
//new code.

//Loading again: detach the drives the old code was serving. They are
//mounted again, by the new code, at the bottom of this file.
U8 *gs_remount[DRVS_NUM];
U0 GsDetachAll()
{
  I64 i;
  CDrv *dv;
  for (i=0;i<DRVS_NUM;i++) {
    gs_remount[i]=NULL;
    dv=&blkdev.drvs[i];
    if (dv->dv_signature==DRV_SIGNATURE_VAL && dv->fs_type==FSt_GLASSSEA) {
      if (dv->bd->type!=BDT_ATA) {
	gs_remount[i]=AStrNew(dv->bd->file_dsk_name);
	BlkDevDel(dv->bd);	//Closes the volume file
      }	//A partition is left as it is and taken over by GsAttachAll(). It may
	//be the boot drive, which must stay readable while this file loads.
    }
  }
}
GsDetachAll;

CGsVol *gs_drv_vols[32];
MemSet(gs_drv_vols,0,sizeof(gs_drv_vols));	//JIT globals do not start at zero
U8 gs_mount_res=0;

public CGsVol *GsVol(U8 drv_let)
{//The volume behind a mounted drive letter, for GsSnap() and friends.
  return gs_drv_vols[(ToUpper(drv_let)-'A')&31];
}

CGsVol *GsDrvVol(CDrv *dv)
{
  return gs_drv_vols[(dv->drv_let-'A')&31];
}

U8 *GsDrvPath(U8 *cur_dir,U8 *name)
{
  return MStrPrint("%s/%s",cur_dir,name);
}

Bool GsDrvReadOnly(CGsVol *v,U8 *path)
{//Nothing under /.snap can be written: snapshots do not change. Nor can
//anything on a drive that is running a snapshot booted once.
  if (GsSnapPath(path))
    "GlassSea: snapshots are read-only\n";
  else if (!v->writable)
    "GlassSea: this drive is read-only: %s not written\n",path;
  else
    return FALSE;
  return TRUE;
}

U8 *GsDrvFileRead(CDrv *dv,U8 *cur_dir,U8 *filename,I64 *_size,I64 *_attr)
{//Returns the stored bytes; the kernel expands *.Z itself.
  CGsVol *v=GsDrvVol(dv);
  CGsEntry e;
  CGsPtr p;
  U8 *path=GsDrvPath(cur_dir,filename),*buf=NULL;
  Bool unlock=DrvLock(dv);
  if (GsLookup(v,path,&e) && !(e.attr&RS_ATTR_DIR)) {
    GsEntryPtr(&e,&p);
    if (buf=GsLoad(v,&p,GS_BLOB)) {
      *_size=e.size;
      *_attr=FileAttr(e.name,e.attr);
    }
  }
  if (unlock)
    DrvUnlock(dv);
  Free(path);
  return buf;
}

I64 GsDrvFileWrite(CDrv *dv,U8 *cur_dir,U8 *name,U8 *buf,I64 size,
	CDate cdt,I64 attr)
{//The kernel has already compressed *.Z files.
  CGsVol *v=GsDrvVol(dv);
  U8 *path=GsDrvPath(cur_dir,name);
  I64 res=0;
  Bool unlock=DrvLock(dv);
  if (!GsDrvReadOnly(v,path) && GsBlobWrite(v,path,buf,size,attr,cdt))
    res=v->root.addr;
  if (unlock)
    DrvUnlock(dv);
  Free(path);
  return res;
}

Bool GsDrvFileFind(CDrv *dv,I64 cur_dir_clus,U8 *name,
	CDirEntry *_res,I64 fuf_flags)
{//A directory's "cluster" is the block address of its tree object, or,
//for a directory changed in the current batch, its stand-in id.
  CGsVol *v=GsDrvVol(dv);
  CGsEntry *e,snap;
  CGsPtr p;
  I64 i,n;
  Bool res=FALSE,unlock=DrvLock(dv);
  MemSet(_res,0,sizeof(CDirEntry));
  if (cur_dir_clus==GS_SNAP_CLUS) {//In /.snap: name is a snapshot
    if (!(fuf_flags&FUF_JUST_FILES) && GsSnapRoot(v,name,&p,&snap)) {
      MemCpy(&_res->attr,&snap,CDIR_SIZE);
      res=TRUE;
    }
  } else if (cur_dir_clus==dv->root_clus && !StrCmp(name,GS_SNAP_DIR)) {
    if (!(fuf_flags&FUF_JUST_FILES) && GsLookup(v,GS_SNAP_DIR,&snap)) {
      MemCpy(&_res->attr,&snap,CDIR_SIZE);
      res=TRUE;
    }
  } else if (e=GsTreeAt(v,cur_dir_clus,&n)) {
    for (i=0;i<n && !res;i++)
      if (!StrCmp(e[i].name,name) &&
	    !((fuf_flags&FUF_JUST_DIRS) && !(e[i].attr&RS_ATTR_DIR)) &&
	    !((fuf_flags&FUF_JUST_FILES) && (e[i].attr&RS_ATTR_DIR))) {
	MemCpy(&_res->attr,&e[i],CDIR_SIZE);
	res=TRUE;
      }
    Free(e);
  }
  if (unlock)
    DrvUnlock(dv);
  return res;
}

Bool GsDrvCd(U8 *name,I64 cur_dir_clus)
{
  CDirEntry de;
  return GsDrvFileFind(Fs->cur_dv,cur_dir_clus,name,&de,FUF_JUST_DIRS);
}

Bool GsDrvMkDir(CDrv *dv,U8 *cur_dir,U8 *name,I64 entry_cnt)
{
  U8 *path=GsDrvPath(cur_dir,name);
  Bool unlock=DrvLock(dv),res=FALSE;
  no_warn entry_cnt;
  if (!GsDrvReadOnly(GsDrvVol(dv),path))
    res=GsMkDir(GsDrvVol(dv),path);
  if (unlock)
    DrvUnlock(dv);
  Free(path);
  return res;
}

CDirEntry *GsDrvFilesFind2(U8 *files_find_mask,I64 fuf_flags,CDirEntry *parent)
{//Same contract as RedSeaFilesFind(): entries of Fs->cur_dir, newest link
//first, with "." and ".." included.
  CDrv *dv=Fs->cur_dv;
  CGsVol *v=GsDrvVol(dv);
  CGsEntry d,*e,*tmp;
  CGsPtr p;
  CDirEntry *res=NULL,*tmpde;
  I64 i,n;
  if (!GsLookup(v,Fs->cur_dir,&d) || !(d.attr&RS_ATTR_DIR))
    return NULL;
  GsEntryPtr(&d,&p);
  if (d.addr==GS_SNAP_CLUS) {//Listing /.snap: one directory per snapshot
    if (!(e=GsSnapList(v,&n))) {
      e=CAlloc(128);
      n=0;
    }
  } else if (!(e=GsTreeP(v,&p,&n)))
    return NULL;
  tmp=CAlloc((n+2)*128);	//".", "..", then the real entries
  tmp[0].attr=RS_ATTR_DIR|RS_ATTR_CONTIGUOUS;
  StrCpy(tmp[0].name,".");
  tmp[0].addr=d.addr;
  tmp[0].size=n*128;
  tmp[0].datetime=d.datetime;
  tmp[1].attr=RS_ATTR_DIR|RS_ATTR_CONTIGUOUS;
  StrCpy(tmp[1].name,"..");
  tmp[1].addr=Name2ParentDirClus(dv,Fs->cur_dir);
  MemCpy(&tmp[2],e,n*128);
  Free(e);
  e=tmp;
  for (i=0;i<n+2;i++) {
    tmpde=CAlloc(sizeof(CDirEntry));
    MemCpy(&tmpde->attr,&e[i],CDIR_SIZE);
    tmpde->parent=parent;
    if (Bt(&fuf_flags,FUf_RECURSE) && (tmpde->attr&RS_ATTR_DIR) &&
	  *tmpde->name!='.') {
      tmpde->next=res;
      res=tmpde;
      tmpde->full_name=DirNameAbs(tmpde->name);
      if (Cd(tmpde->name)) {
	tmpde->sub=GsDrvFilesFind2(files_find_mask,fuf_flags,tmpde);
	Cd("..");
      }
    } else {
      tmpde->full_name=FileNameAbs(tmpde->name);
      if (((tmpde->attr&RS_ATTR_DIR) || !Bt(&fuf_flags,FUf_JUST_DIRS)) &&
	    !(Bt(&fuf_flags,FUf_RECURSE) && *tmpde->name=='.' &&
	    (tmpde->attr&RS_ATTR_DIR)) &&
	    FilesFindMatch(tmpde->full_name,files_find_mask,fuf_flags)) {
	tmpde->next=res;
	res=tmpde;
      } else
	DirEntryDel(tmpde);
    }
  }
  Free(tmp);
  return res;
}

CDirEntry *GsDrvFilesFind(U8 *files_find_mask,I64 fuf_flags)
{
  return GsDrvFilesFind2(files_find_mask,fuf_flags,NULL);
}

I64 GsDrvFilesDel(CDrv *dv,U8 *cur_dir,U8 *files_find_mask,
	I64 fuf_flags,Bool del_dir,Bool print_msg)
{
  CGsVol *v=GsDrvVol(dv);
  CGsEntry d,*e;
  CGsPtr p;
  U8 *path;
  I64 i,n,res=0;
  Bool unlock;
  if (GsDrvReadOnly(v,cur_dir) || !GsFind(v,cur_dir,&d) || !(d.attr&RS_ATTR_DIR))
    return 0;
  GsEntryPtr(&d,&p);
  if (!(e=GsTreeP(v,&p,&n)))
    return 0;
  unlock=DrvLock(dv);
  GsBegin(v);	//One write for the whole directory, however many files go
  for (i=0;i<n;i++)
    if ((del_dir || !(e[i].attr&RS_ATTR_DIR)) &&
	  FilesFindMatch(e[i].name,files_find_mask,fuf_flags)) {
      path=GsDrvPath(cur_dir,e[i].name);
      if (GsDel(v,path,TRUE)) {
	if (!(e[i].attr&RS_ATTR_DIR))
	  res++;
	if (print_msg)
	  "Del %s\n",e[i].name;
      }
      Free(path);
    }
  if (!GsEnd(v))
    res=0;
  if (unlock)
    DrvUnlock(dv);
  Free(e);
  return res;
}

public U0 GsUnmount(U8 drv_let)
{//Take a GlassSea drive away again. Anything pending is written first.
  CGsVol *v=GsVol(drv_let);
  if (v) {
    if (v->batch) {
      v->batch=0;
      GsFlush(v);
    }
    gs_drv_vols[(ToUpper(drv_let)-'A')&31]=NULL;
    if (v->f)
      BlkDevDel(Let2BlkDev(drv_let));	//Closes the volume file too
    else
      v->pdv->fs_type=FSt_UNKNOWN;	//A partition keeps its letter
    Free(v);
  }
}

U8 GsMountA(U8 *filename,U8 drv_let)
{//The real mount. Runs in the Adam task so nothing it allocates belongs
//to a window that might be closed.
  CGsVol *v;
  CDrv *dv;
  CBlkDev *bd;
  if (!(v=GsOpen(filename,TRUE)))
    return 0;
  if (!drv_let)
    drv_let=DrvNextFreeLet('Q');
  drv_let=ToUpper(drv_let);
  dv=DrvMakeFreeSlot(drv_let);
  bd=BlkDevNextFreeSlot(drv_let,BDT_ISO_FILE_WRITE);
  bd->flags&=~BDF_READ_CACHE;	//The driver reads through its own CFile
  LBts(&bd->flags,BDf_INITIALIZED);
  bd->max_blk=v->blocks-1;
  bd->file_dsk_name=AStrNew(filename);
  bd->file_dsk=v->f;
  bd->bd_signature=BD_SIGNATURE_VAL;
  dv->bd=bd;
  dv->size=v->blocks;
  dv->spc=1;
  dv->fs_type=FSt_GLASSSEA;
  dv->root_clus=v->root.addr;
  dv->dv_signature=DRV_SIGNATURE_VAL;
  v->dv=dv;
  gs_drv_vols[drv_let-'A']=v;
  return drv_let;
}

public U8 GsMount(U8 *filename,U8 drv_let=0)
{//Mount a volume file as a drive. Returns the drive letter, 0 on failure.
//drv_let, if given, must be Q, R or S.
  U8 *abs_name=FileNameAbs(filename);
  I64 res;
  if (Fs==adam_task)
    res=GsMountA(abs_name,drv_let);
  else {
    Adam("gs_mount_res=GsMountA(\"%s\",%d);",abs_name,drv_let);
    res=gs_mount_res;
  }
  Free(abs_name);
  return res;
}

#define GS_MBR_TYPE	0x47	//Partition type byte: "not FAT, not RedSea"

class CGsBootRec
{//Block 3 of a volume TempleOS boots from. Same layout as CGsKBootRec.
  U8	magic[8];
  I64	pending,boots;
  CGsPtr good_root,try_root;
  CDate	last_ok;
  I64	once;	//1: the next boot runs once_root, once. 2: the last boot to start did
  CGsPtr once_root;
  U8	once_name[64],reserved[232],check[32];
};

Bool GsBootRecRead(CGsVol *v,CGsBootRec *rec)
{
  U8 sum[32];
  GsBlkRead(v,rec,3,1);
  Sha256(rec,480,sum);
  return !MemCmp(rec->magic,"GSBOOT",6) && !MemCmp(sum,rec->check,32);
}

Bool gs_fb_done=FALSE;	//This boot fell back to the last good state
CGsPtr gs_fb_good,gs_fb_failed;

U0 GsFallback(CGsVol *v)
{//The kernel booted from the last good root because the previous boot never
//finished. Make that permanent: keep the state that failed as a snapshot,
//then make the good root current.
  CGsBootRec *rec=MAlloc(512);
  if (GsBootRecRead(v,rec) && MemCmp(rec->good_root.hash,v->root.hash,32)) {
    MemCpy(&gs_fb_failed,&v->root,sizeof(CGsPtr));
    MemCpy(&gs_fb_good,&rec->good_root,sizeof(CGsPtr));
    if (GsSnap(v,"failed boot") && GsRootSet(v,&gs_fb_good))
      gs_fb_done=TRUE;
  }
  Free(rec);
}

//**************** Booting a snapshot once ****************
//GsBootOnce("name") makes the next boot run a snapshot: its files and its
//kernel. The files as they are stay the current ones and nothing is
//written to the drive during that boot. The boot after it is an ordinary
//one again, whether or not the snapshot managed to start.

Bool gs_once=FALSE;	//This boot is running a snapshot
U8 gs_once_name[64];

CGsPtr gs_once_head;	//The current files, which this boot is not running

U0 GsOnceEnter(CGsVol *v)
{//The kernel mounted the snapshot's root. Serve that, read-only.
  CGsBootRec *rec=MAlloc(512);
  if (GsBootRecRead(v,rec) && rec->once_root.addr) {
    MemCpy(&gs_once_head,&v->root,sizeof(CGsPtr));
    MemCpy(&v->root,&rec->once_root,sizeof(CGsPtr));
    v->writable=FALSE;
    MemCpy(gs_once_name,rec->once_name,64);
    gs_once_name[63]=0;
    gs_once=TRUE;
  }
  Free(rec);
}

U0 GsOnceDrop(CGsVol *v)
{//Forget a boot of a snapshot that was asked for and has not happened.
  CGsBootRec *rec=MAlloc(512);
  if (GsBootRecRead(v,rec) && rec->once==1) {
    rec->once=0;
    Sha256(rec,480,rec->check);
    GsBlkWrite(v,rec,3,1);
    "GlassSea: the boot of a snapshot that was asked for is cancelled.\n";
  }
  Free(rec);
}

public U0 GsOnceMsg()
{//What a boot of a snapshot shows.
  "$$PURPLE$$GlassSea: this is the snapshot \"%s\".$$FG$$\n\n"
	"TempleOS was started from it for this boot only, with the kernel\n"
	"and the files it had.  The drive is read-only: nothing here can be\n"
	"changed, and your current files are untouched.\n\n"
	"Reboot to return to them.  To make this state the current one,\n"
	"reboot and then:  GsRollback(GsVol('%C'),\"%s\");\n",
	gs_once_name,blkdev.boot_drv_let,gs_once_name;
}

public Bool GsBootOnce(U8 *ref=NULL,U8 drv_let=0)
{//Make the next boot from a GlassSea drive run a snapshot, once: its files
//and its kernel, read-only. ref is anything GsResolve() takes. No ref
//cancels a boot that was asked for. drv_let defaults to the drive TempleOS
//booted from; from the rescue system, name the GlassSea drive.
  CGsVol *v;
  CGsBootRec *rec=CAlloc(512);
  CGsKernTbl *t=CAlloc(512);
  CGsPtr root;
  CGsEntry e;
  U8 *txt=NULL;
  Bool res=FALSE;
  if (!drv_let)
    drv_let=blkdev.boot_drv_let;
  if (!(v=GsVol(drv_let)) || !v->pdv || !GsBootable(v))
    "GlassSea: %C is not a GlassSea drive that TempleOS boots from\n",drv_let;
  else if (!v->writable)
    "GlassSea: drive %C is read-only\n",drv_let;
  else if (!GsBootRecRead(v,rec) || !GsKernTblRead(v,t))
    "GlassSea: drive %C has not finished a boot yet\n",drv_let;
  else if (!ref || !*ref) {
    rec->once=0;
    Sha256(rec,480,rec->check);
    GsBlkWrite(v,rec,3,1);
    GsBootCodeIns(v);	//Back to the current kernel
    "The next boot from drive %C is an ordinary one.\n",drv_let;
    res=TRUE;
  } else if (GsSync(v) && GsResolve(v,ref,&root)) {
    if (!(txt=GsTextAt(v,&root,"/GlassSea/GsDrv.HC")))
      txt=GsTextAt(v,&root,"/GlassSea/GsDrv.HC.Z");
    if (!GsFindFrom(v,&root,"/" KERNEL_BIN_C,&e) || e.attr&RS_ATTR_DIR)
      "GlassSea: there is no /" KERNEL_BIN_C " in '%s'\n",ref;
    else if (!txt || !StrFind("GsOnceEnter",txt))
//The snapshot runs its own copy of this file, which has to know that it
//is being booted once and must leave the drive alone.
      "GlassSea: '%s' holds a GlassSea from before GsBootOnce() existed,\n"
	    "and cannot be booted this way.  Its files can be read under\n"
	    "%C:/.snap, and GsRollback() can make it current.\n",ref,drv_let;
    else {
      GsBootCodeAt(v,&e);	//The next boot loads the snapshot's kernel
      rec->once=1;
      MemCpy(&rec->once_root,&root,sizeof(CGsPtr));
      MemSet(rec->once_name,0,64);
      MemCpy(rec->once_name,ref,MinI64(StrLen(ref),63));
      Sha256(rec,480,rec->check);
      GsBlkWrite(v,rec,3,1);
      "The next boot from drive %C runs the snapshot \"%s\", read-only.\n"
	    "The boot after that is an ordinary one again.\n"
	    "To cancel:  GsBootOnce(,'%C');\n",drv_let,ref,drv_let;
      res=TRUE;
    }
  }
  Free(txt);
  Free(rec);
  Free(t);
  return res;
}

Bool GsAttachA(U8 drv_let)
{//Start serving the GlassSea volume on a partition. Runs in Adam.
  CDrv *dv=Let2Drv(drv_let,FALSE);
  CGsVol *v;
  if (!dv || dv->bd->type!=BDT_ATA || !GsIsVolume(dv) || !(v=GsOpenDrv(dv)))
    return FALSE;
  if (gs_boot_fallback==2 && dv->drv_let==blkdev.boot_drv_let) {
    GsFallback(v);
    gs_boot_fallback=1;	//Dealt with
  }
  if (gs_boot_fallback==4 && dv->drv_let==blkdev.boot_drv_let)
    GsOnceEnter(v);
  dv->spc=1;
  dv->root_clus=v->root.addr;
  dv->fs_type=FSt_GLASSSEA;
  v->dv=dv;
  gs_drv_vols[(dv->drv_let-'A')&31]=v;
  return TRUE;
}

Bool GsAttach(U8 drv_let)
{
  if (Fs==adam_task)
    gs_mount_res=GsAttachA(drv_let);
  else
    Adam("gs_mount_res=GsAttachA(%d);",drv_let);
  return gs_mount_res;
}

U0 GsAttachAll()
{//Take over every hard disk partition that holds a GlassSea volume and is
//not yet served by this copy of the driver: ones the kernel made readable
//at boot, ones an older copy of this file was serving, and ones the kernel
//did not recognise.
  I64 i;
  CDrv *dv;
  for (i=0;i<DRVS_NUM;i++) {
    dv=&blkdev.drvs[i];
    if (dv->dv_signature==DRV_SIGNATURE_VAL && dv->bd && dv->bd->type==BDT_ATA &&
	  (dv->fs_type==FSt_UNKNOWN || dv->fs_type==FSt_GLASSSEA) &&
	  !gs_drv_vols[i])
      GsAttachA(dv->drv_let);
  }
}

Bool gs_once_said=FALSE;

extern U0 GsAutoBackup(CGsVol *v);	//Below, with the other backup code

public U0 GsBootOk()
{//Called when start-up has finished (by MakeHome.HC, after HomeSys.HC). If
//TempleOS booted from GlassSea, record that this state boots, so a later
//boot that fails can come back to it. After a fall-back, say what happened.
  CDrv *dv=Let2Drv(':',FALSE);
  CGsVol *v;
  CGsBootRec *rec;
  CGsKernTbl *t;
  CGsPtr failed;
  CGsEntry e;
  U8 *txt,*buf;
  I64 size;
  Bool had,once_failed;
  if (!dv || dv->fs_type!=FSt_GLASSSEA || !(v=GsDrvVol(dv)) || !v->pdv ||
	gs_boot_fallback==3)	//Once per boot: loading this file again later
    return;			//says nothing about whether the system boots
  t=CAlloc(512);
  if (gs_once) {
//A snapshot booted once. It is not the system's new good state: point the
//boot code back at the current kernel, and record only that this kernel
//started, so the next boot does not take it for one that failed.
    if (!gs_once_said && GsKernTblRead(v,t)) {
      if (GsFindFrom(v,&gs_once_head,"/" KERNEL_BIN_C,&e) && !(e.attr&RS_ATTR_DIR))
	GsBootCodeAt(v,&e);
      t->state=0;
      GsKernTblWrite(v,t);
      User("GsOnceMsg;\n");
      gs_once_said=TRUE;
    }
    Free(t);
    return;
  }
  rec=CAlloc(512);
  once_failed=GsKernTblRead(v,t) && t->state==2 && GsBootRecRead(v,rec) && rec->once==2;
  Free(rec);
  if (once_failed) {
//The snapshot booted once never finished starting, and the boot code took
//that for a failed kernel. Nothing is wrong with the current one.
    t->state=0;
    GsKernTblWrite(v,t);
    User("\"GlassSea: the snapshot that was to boot once did not start.\\n\"\n"
	  "\"This is the current system again; nothing was changed.\\n\";\n");
  }
  if (GsKernTblRead(v,t) && t->state==2 && t->good_cnt) {
//The boot code loaded the last good kernel because the one installed
//since never finished a boot. Put the good one back as the kernel file.
    if (buf=GsLoadAt(v,t->good_blk-v->base-1,GS_BLOB,&size)) {
      GsSnap(v,"failed kernel");
      MemCpy(&failed,&v->root,sizeof(CGsPtr));
      GsBlobWrite(v,"/" KERNEL_BIN_C,buf,size);
      Free(buf);
      txt=MAlloc(0x10000);
      StrPrint(txt,"GlassSea: the kernel installed last did not start.\n\n"
	    "TempleOS was started with the previous kernel instead, and that\n"
	    "kernel has been put back as /Kernel.BIN.C.  Your other files are\n"
	    "as you left them.  The state that failed is kept as the snapshot\n"
	    "\"failed kernel\".\n");
      rec=CAlloc(512);
      if (GsBootRecRead(v,rec)) {
	CatPrint(txt,"\nWhat had changed since the last good boot\n"
	      "(A=added, D=deleted, M=modified):\n\n");
	gs_diff_out=txt;
	gs_diff_room=0xE000;	//txt is 0x10000 long
	gs_diff_cut=0;
	GsDiffTree(v,&rec->good_root,&failed,"");
	gs_diff_out=NULL;
	gs_diff_room=-1;
	if (gs_diff_cut)
	  CatPrint(txt,"... and %d more; GsDiff() lists them all\n",gs_diff_cut);
	CatPrint(txt,"\nGsLog(GsVol('%C')); lists the snapshots.  To get one file back\n"
	      "as it was in one of them:\n"
	      "  GsRestore(GsVol('%C'),\"/Kernel/KMain.HC.Z\",\"name\");\n",
	      dv->drv_let,dv->drv_let);
      }
      Free(rec);
      FileWrite("::/Tmp/GsKernel.TXT",txt,StrLen(txt));
      Free(txt);
      User("Type(\"::/Tmp/GsKernel.TXT\");\n");
    }
  }
  Free(t);
  if (GsBootable(v)) {//This kernel got all the way here: it is the good one.
    GsBootCodeIns(v);
    GsKernGood(v);
  }
  if (gs_fb_done) {
    txt=MAlloc(0x10000);
    StrPrint(txt,"GlassSea: the last boot from this drive did not finish.\n\n"
	  "The system has been rolled back to the last state that booted.\n"
	  "Nothing is lost: the state that failed is kept as the snapshot\n"
	  "\"failed boot\".  To go back to it:  GsRollback(GsVol('%C'),\"failed boot\");\n\n"
	  "What had changed since the last good boot\n"
	  "(A=added, D=deleted, M=modified):\n\n",dv->drv_let);
    gs_diff_out=txt;
    gs_diff_room=0xE000;	//txt is 0x10000 long
    gs_diff_cut=0;
    GsDiffTree(v,&gs_fb_good,&gs_fb_failed,"");
    gs_diff_out=NULL;
    gs_diff_room=-1;
    if (gs_diff_cut)
      CatPrint(txt,"... and %d more; GsDiff() lists them all\n",gs_diff_cut);
    FileWrite("::/Tmp/GsFallback.TXT",txt,StrLen(txt));
    Free(txt);
    User("Type(\"::/Tmp/GsFallback.TXT\");\n");
    gs_fb_done=FALSE;
  }
  rec=CAlloc(512);
  had=GsBootRecRead(v,rec);
  if (!had)
    MemSet(rec,0,512);
  if ((v->policy&GS_POLICY_ON_BOOT) &&
	(!had || MemCmp(rec->good_root.hash,v->root.hash,32)))
    GsSnap(v,"booted");
  MemCpy(rec->magic,"GSBOOT",6);
  rec->pending=0;
  if (rec->once==2)
    rec->once=0;
  rec->boots++;
  rec->last_ok=Now;
  MemCpy(&rec->good_root,&v->root,sizeof(CGsPtr));
  Sha256(rec,480,rec->check);
  GsBlkWrite(v,rec,3,1);
  Free(rec);
  gs_boot_fallback=3;
  GsAutoBackup(v);
}

public Bool GsKernelPost(U8 drv_let)
{//BootHDIns() has just put a new kernel and TempleOS's own boot code on a
//GlassSea partition. Put the GlassSea boot code back, so that if the new
//kernel does not start, the next boot goes back to the one running now.
//BootHDIns() calls this itself (the GlassSea patch adds the call), so a
//kernel installed that way is protected like one installed with GsKernel().
  CGsVol *v=GsVol(drv_let);
  CGsKernTbl *t;
  if (!v || !v->pdv || !GsBootCodeIns(v))
    return FALSE;
  GsOnceDrop(v);	//The boot code no longer points at a snapshot's kernel
  t=CAlloc(512);
  GsKernTblRead(v,t);	//Keep the good kernel it names, if any
  t->state=0;
  GsKernTblWrite(v,t);
  Free(t);
  return TRUE;
}

public Bool GsKernelIns(U8 drv_let)
{//Rebuild and install the kernel on a GlassSea boot partition: BootHDIns(),
//and a check that the GlassSea boot code is in place after it.
  CGsVol *v=GsVol(drv_let);
  if (!v || !v->pdv) {
    "GlassSea: %C is not a GlassSea partition\n",drv_let;
    return FALSE;
  }
  BootHDIns(drv_let);
  return GsKernelPost(drv_let);
}

#define GS_KCFG_FILE	":/GlassSea/KCfg.TXT"	//After the drive letter

public Bool GsKernel(U8 drv_let=0)
{//Compile the kernel from /Kernel on a GlassSea drive and install it there:
//the drive TempleOS booted from, or the one named (from the rescue system,
//after restoring a drive from a backup). The questions the kernel build
//asks (which drives, which ports) are answered as they were when TempleOS
//was installed; the answers are in /GlassSea/KCfg.TXT on that drive. If the
//new kernel does not start, the next boot uses the one that last did.
  U8 *cfg,*name;
  Bool res;
  if (!drv_let)
    drv_let=blkdev.boot_drv_let;
  if (!GsVol(drv_let)) {
    "GlassSea: %C is not a GlassSea drive\n",drv_let;
    return FALSE;
  }
  name=MStrPrint("%C" GS_KCFG_FILE,drv_let);
  if (cfg=FileRead(name)) {
    In("%s",cfg);
    Free(cfg);
  }
  Free(name);
  res=GsKernelIns(drv_let);
  if (res)
    "\nGlassSea: kernel installed.  Reboot to use it.\n";
  return res;
}

U0 GsMbrFix(CGsVol *v)
{//TempleOS's master boot loader keeps its second stage in a file and the
//file's disk address in the master boot record. If that file is on this
//volume and has moved, install the boot loader again.
  CMasterBoot mbr;
  CGsEntry e;
  I64 *lba;
  if (!v->pdv || !GsFind(v,BOOT_DIR_BOOTMHD2_BIN_C,&e))
    return;
  ATAReadBlks(v->pdv->bd,&mbr,0,1);
  lba=mbr.code+(BMHD_DAP_BLK-BMHD_CODE);
  if (v->base<=*lba<v->base+v->blocks && *lba!=v->base+e.addr+1)
    BootMHDIns(v->pdv->drv_let);
}

public Bool GsCompactDrv(U8 drv_let,I64 keep=-1)
{//Reclaim space on a mounted GlassSea drive. keep=N forgets all but the
//newest N snapshots. On a volume TempleOS boots from, the states the boot
//fall-back needs are kept too, and the boot code is pointed at the kernel's
//new place.
  CGsVol *v=GsVol(drv_let);
  CGsBootRec *rec;
  CGsKernTbl *t;
  CGsPtr x[2],kern;
  I64 before,left;
  Bool unlock,had=FALSE,had_kern=FALSE,res;
  if (!v) {
    "GlassSea: %C is not a mounted GlassSea drive\n",drv_let;
    return FALSE;
  }
  t=CAlloc(512);
  MemSet(&kern,0,sizeof(CGsPtr));
  if (v->pdv && GsKernTblRead(v,t) && t->good_cnt)	//The last good kernel may be
    had_kern=GsPtrAt(v,t->good_blk-v->base-1,GS_BLOB,&kern);	//in no directory any more
  unlock=DrvLock(v->dv);
  before=GsLive(v);
  rec=CAlloc(512);
  MemSet(x,0,sizeof(CGsPtr)*2);
  if (v->pdv && (had=GsBootRecRead(v,rec))) {
    MemCpy(&x[0],&rec->good_root,sizeof(CGsPtr));
    MemCpy(&x[1],&rec->try_root,sizeof(CGsPtr));
  }
  left=0;
  do {//In as many parts as the free space makes necessary
    if (res=GsCompact(v,keep,x,2,&kern,1,&left)) {
      if (had) {//After the head: until this is written the record points at
	//the old copies, which stay intact until something is appended.
	MemCpy(&rec->good_root,&x[0],sizeof(CGsPtr));
	MemCpy(&rec->try_root,&x[1],sizeof(CGsPtr));
	if (rec->once==1) {//A boot of a snapshot was asked for; its kernel has moved
	  rec->once=0;
	  "GlassSea: the boot of a snapshot that was asked for is cancelled.\n";
	}
	Sha256(rec,480,rec->check);
	GsBlkWrite(v,rec,3,1);
      }
      if (had_kern) {
	t->good_blk=v->base+kern.addr+1;
	GsKernTblWrite(v,t);
      }
      if (v->pdv && GsBootable(v))
	GsBootCodeIns(v);	//The kernel file may have moved
      GsMbrFix(v);		//and so may the boot menu's
    }
  } while (res && left>0);
  "%C: %d KB in the log before, %d KB after\n",drv_let,before>>1,GsLive(v)>>1;
  Free(rec);
  Free(t);
  if (unlock)
    DrvUnlock(v->dv);
  return res;
}

CDrv *GsPrtTake(U8 drv_let)
{//Get a hard disk partition ready to become GlassSea: checks, marks its
//partition table entry, and drops whatever file system state it had.
  CDrv *dv=Let2Drv(drv_let,FALSE);
  CMasterBoot mbr;
  I64 i,found=-1;
  if (!dv || dv->bd->type!=BDT_ATA) {
    "GlassSea: %C is not a hard disk partition\n",drv_let;
    return NULL;
  }
  if (dv->drv_let==blkdev.boot_drv_let || dv==Let2Drv(':',FALSE)) {
    "GlassSea: %C is the drive TempleOS booted from\n",drv_let;
    return NULL;
  }
  ATAReadBlks(dv->bd,&mbr,0,1);
  for (i=0;i<4;i++)
    if (mbr.p[i].type && mbr.p[i].offset==dv->drv_offset)
      found=i;
  if (found<0) {
    "GlassSea: %C is not a primary partition\n",drv_let;
    return NULL;
  }
  if (GsVol(drv_let))
    GsUnmount(drv_let);
  mbr.p[found].type=GS_MBR_TYPE;
  ATAWriteBlks(dv->bd,&mbr,0,1);
  DskCacheInvalidate(dv);
  dv->fs_type=FSt_UNKNOWN;
  return dv;
}

public Bool GsFmtDrv(U8 drv_let,Bool confirm=TRUE,I64 policy=0)
{//Erase a hard disk partition and make it an empty GlassSea volume.
  CDrv *dv;
  CGsVol t;
  if (confirm) {
    "This erases everything on drive %C.\n",drv_let;
    if (!AreYouSure)
      return FALSE;
  }
  if (!(dv=GsPrtTake(drv_let)))
    return FALSE;
  MemSet(&t,0,sizeof(CGsVol));
  t.pdv=dv;
  t.base=dv->drv_offset;
  GsFmtBlocks(&t,dv->size,policy);
  return GsAttach(drv_let);
}

//**************** More hard disks ****************
//TempleOS knows the drives its kernel was built for. A second hard disk,
//for backups say, has no letter until it is mounted. Mount() does that by
//asking for I/O ports; these two find the disk themselves.
//
//  GsDiskNew;	//Erase a hard disk that has no letter: one GlassSea drive
//  GsDisks;	//After a reboot: give such disks their letters again

CATARep *GsDiskFind(CATARep *head)
{//The first hard disk in a list from ATARep() that no drive letter is on.
  CBlkDev *bd;
  I64 i;
  Bool used;
  while (head) {
    if (head->type==BDT_ATA) {
      used=FALSE;
      for (i=0;i<BLKDEVS_NUM;i++) {
	bd=&blkdev.blkdevs[i];
	if (bd->bd_signature==BD_SIGNATURE_VAL && bd->type==BDT_ATA &&
	      bd->base0==head->base0 && bd->unit==head->unit)
	  used=TRUE;
      }
      if (!used)
	return head;
    }
    head=head->next;
  }
  return NULL;
}

public I64 GsDisks()
{//Give a drive letter to every partition of every hard disk that has none
//yet, and start serving the GlassSea ones. Returns how many drives that
//made. A disk with no partitions is left alone: see GsDiskNew().
  CATARep *head=NULL,*t;
  CBlkDev *bd;
  I64 i,n,let,res=0;
  Bool old=Silent,more=TRUE;
  ATARep(FALSE,TRUE,&head);
  Silent(old);
  while (more) {
    more=FALSE;
    if (t=GsDiskFind(head)) {
      let=DrvNextFreeLet('C');
      bd=BlkDevNextFreeSlot(let,BDT_ATA);
      bd->unit=t->unit;
      bd->base0=t->base0;
      bd->base1=t->base1;
      n=BlkDevAdd(bd,,FALSE,TRUE);
      if (n) {
	"Hard disk %d: drive %C",t->num,let;
	if (n>1)
	  " to %C",let+n-1;
	'\n';
	for (i=0;i<n;i++)
	  GsAttach(let+i);	//The GlassSea ones among them
	res+=n;
	more=TRUE;	//bd is in use now: look for the next disk
      } else {
	BlkDevDel(bd);
	"Hard disk %d has no partitions TempleOS knows.  GsDiskNew() erases\n"
	      "it and makes it a GlassSea drive.\n",t->num;
      }
    }
  }
  LinkedLstDel(head);
  return res;
}

public U8 GsDiskNew(Bool confirm=TRUE)
{//Erase the first hard disk that has no drive letter and make all of it
//one GlassSea drive. Returns its letter, 0 if nothing was done.
  CATARep *head=NULL,*t;
  I64 let=0;
  Bool old=Silent;
  ATARep(FALSE,TRUE,&head);
  Silent(old);
  if (!(t=GsDiskFind(head)))
    "GlassSea: there is no hard disk without a drive letter\n";
  else {
    let=DrvNextFreeLet('C');
    "Hard disk %d will become drive %C.  This erases all of it.\n",t->num,let;
    if (confirm)
      if (!AreYouSure)
	let=0;
    if (let) {
      In("%C\np%d\nY",let,t->num);	//Mount()'s questions, as the installer answers them
      DskPrt(,1.0);
      if (!GsFmtDrv(let,FALSE))
	let=0;
    }
  }
  LinkedLstDel(head);
  return let;
}

//**************** Backups that run by themselves ****************
//GsBackupTo('E') names the drive that backups of the boot drive go to, and
//makes the first one. From then on, each time start-up has finished, that
//drive is looked for (among the hard disks without a letter, too) and
//brought up to date. It is known by its volume's number, not its letter.
//GsBackupTo(0) stops that.

#define GS_BKP_FILE	"::/GlassSea/Backup.TXT"

CGsVol *GsVolById(I64 uid)
{//The mounted volume with this number, if there is one.
  I64 i;
  for (i=0;i<32;i++)
    if (gs_drv_vols[i])
      if (gs_drv_vols[i]->uid==uid)
	return gs_drv_vols[i];
  return NULL;
}

U0 GsAutoBackup(CGsVol *v)
{//The end of GsBootOk(): bring the backup drive up to date, if one is named.
  U8 *st;
  CGsVol *k;
  I64 uid;
  Bool old;
  if (!FileFind(GS_BKP_FILE))
    return;
  st=FileRead(GS_BKP_FILE);
  uid=Str2I64(st,16);
  Free(st);
  if (!(k=GsVolById(uid))) {
    old=Silent;
    GsDisks;
    Silent(old);
    k=GsVolById(uid);
  }
  if (k && k!=v)
    GsBackup(v,k);
  else
    "GlassSea: the backup drive is not there; no backup was made.\n"
	  "(GsBackupTo(0); stops looking for it.)\n";
}

public Bool GsBackupTo(U8 drv_let=0)
{//Name the drive backups of the drive TempleOS booted from go to, and make
//one now. After that one is made after every boot that finishes. No drive
//letter: stop.
  CGsVol *v=GsVol(blkdev.boot_drv_let),*k;
  U8 *st;
  if (!drv_let) {
    Del(GS_BKP_FILE);
    return TRUE;
  }
  k=GsVol(drv_let);
  if (!v || !k || v==k) {
    "GlassSea: this needs TempleOS booted from a GlassSea drive, and another\n"
	  "GlassSea drive to copy to (GsDiskNew() makes one of a blank disk)\n";
    return FALSE;
  }
  st=MStrPrint("%X",k->uid);	//First, so that the copy has it too: a drive
  FileWrite(GS_BKP_FILE,st,StrLen(st));	//restored from it goes on backing up
  Free(st);
  if (!GsBackup(v,k)) {
    Del(GS_BKP_FILE);
    return FALSE;
  }
  "GlassSea: drive %C will be brought up to date after every boot.\n",drv_let;
  return TRUE;
}

U0 GsReattachAll()
{
  I64 i;
  for (i=0;i<DRVS_NUM;i++)
    if (gs_remount[i]) {
      GsMount(gs_remount[i],'A'+i);
      Free(gs_remount[i]);
      gs_remount[i]=NULL;
    }
}
GsReattachAll;
GsAttachAll;

//Only now, with every drive attached to this copy, point the kernel here.
fp_gs_file_read=&GsDrvFileRead;
fp_gs_file_write=&GsDrvFileWrite;
fp_gs_files_find=&GsDrvFilesFind;
fp_gs_file_find=&GsDrvFileFind;
fp_gs_cd=&GsDrvCd;
fp_gs_mk_dir=&GsDrvMkDir;
fp_gs_files_del=&GsDrvFilesDel;

