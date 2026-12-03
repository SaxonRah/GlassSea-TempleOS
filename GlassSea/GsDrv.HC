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
//This file belongs in the Adam task (it is loaded there at boot by
//C:/GlassSea/GsLoad.HC): the kernel calls into it from every task, so it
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
      gs_remount[i]=AStrNew(dv->bd->file_dsk_name);
      BlkDevDel(dv->bd);	//Closes the volume file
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

U8 *GsDrvFileRead(CDrv *dv,U8 *cur_dir,U8 *filename,I64 *_size,I64 *_attr)
{//Returns the stored bytes; the kernel expands *.Z itself.
  CGsVol *v=GsDrvVol(dv);
  CGsEntry e;
  CGsPtr p;
  U8 *path=GsDrvPath(cur_dir,filename),*buf=NULL;
  Bool unlock=DrvLock(dv);
  if (GsFind(v,path,&e) && !(e.attr&RS_ATTR_DIR)) {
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
  if (GsBlobWrite(v,path,buf,size,attr,cdt))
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
  CGsEntry *e;
  I64 i,n;
  Bool res=FALSE,unlock=DrvLock(dv);
  MemSet(_res,0,sizeof(CDirEntry));
  if (e=GsTreeAt(v,cur_dir_clus,&n)) {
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
  Bool unlock=DrvLock(dv),res=GsMkDir(GsDrvVol(dv),path);
  no_warn entry_cnt;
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
  if (!GsFind(v,Fs->cur_dir,&d) || !(d.attr&RS_ATTR_DIR))
    return NULL;
  GsEntryPtr(&d,&p);
  if (!(e=GsTreeP(v,&p,&n)))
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
  if (!GsFind(v,cur_dir,&d) || !(d.attr&RS_ATTR_DIR))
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
    BlkDevDel(Let2BlkDev(drv_let));	//Closes the volume file too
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
  U8 *abs_name=FileNameAbs(filename),res;
  if (Fs==adam_task)
    res=GsMountA(abs_name,drv_let);
  else {
    Adam("gs_mount_res=GsMountA(\"%s\",%d);",abs_name,drv_let);
    res=gs_mount_res;
  }
  Free(abs_name);
  return res;
}

fp_gs_file_read=&GsDrvFileRead;
fp_gs_file_write=&GsDrvFileWrite;
fp_gs_files_find=&GsDrvFilesFind;
fp_gs_file_find=&GsDrvFileFind;
fp_gs_cd=&GsDrvCd;
fp_gs_mk_dir=&GsDrvMkDir;
fp_gs_files_del=&GsDrvFilesDel;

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
