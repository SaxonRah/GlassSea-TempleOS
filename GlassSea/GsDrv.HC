//GlassSea as a drive letter.
//Needs a kernel built with the GlassSea patch (kpatch.py), which adds
//FSt_GLASSSEA and the fp_gs_ hooks this file fills in. Needs Sha256.HC and
//GlassSea.HC.
//
//  U8 let=GsMount("C:/Home/Vol.BIN.C");	//Becomes drive Q, R or S
//  Dir("Q:/");  Copy("C:/Home/*","Q:/Home");  Ed("Q:/Home/Notes.TXT");
//  GsSnap(GsVol('Q'),"before I break it");
//  GsUnmount('Q');
//TempleOS reserves letters Q to S for writable file-backed drives.

CGsVol *gs_drv_vols[32];
MemSet(gs_drv_vols,0,sizeof(gs_drv_vols));	//JIT globals do not start at zero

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
  if (GsFind(v,path,&e) && !(e.attr&RS_ATTR_DIR)) {
    GsEntryPtr(&e,&p);
    if (buf=GsLoad(v,&p,GS_BLOB)) {
      *_size=e.size;
      *_attr=FileAttr(e.name,e.attr);
    }
  }
  Free(path);
  return buf;
}

I64 GsDrvFileWrite(CDrv *dv,U8 *cur_dir,U8 *name,U8 *buf,I64 size,
	CDate cdt,I64 attr)
{//The kernel has already compressed *.Z files.
  CGsVol *v=GsDrvVol(dv);
  U8 *path=GsDrvPath(cur_dir,name);
  I64 res=0;
  if (GsBlobWrite(v,path,buf,size,attr,cdt))
    res=v->root.addr;
  Free(path);
  return res;
}

Bool GsDrvFileFind(CDrv *dv,I64 cur_dir_clus,U8 *name,
	CDirEntry *_res,I64 fuf_flags)
{//A directory's "cluster" is the block address of its tree object.
  CGsVol *v=GsDrvVol(dv);
  CGsEntry *e;
  U8 *tree;
  I64 i,n;
  Bool res=FALSE;
  MemSet(_res,0,sizeof(CDirEntry));
  if (tree=GsLoadAt(v,cur_dir_clus,GS_TREE,&n)) {
    n/=128;
    e=tree;
    for (i=0;i<n && !res;i++)
      if (!StrCmp(e[i].name,name) &&
	    !((fuf_flags&FUF_JUST_DIRS) && !(e[i].attr&RS_ATTR_DIR)) &&
	    !((fuf_flags&FUF_JUST_FILES) && (e[i].attr&RS_ATTR_DIR))) {
	MemCpy(&_res->attr,&e[i],CDIR_SIZE);
	res=TRUE;
      }
    Free(tree);
  }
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
  Bool res=GsMkDir(GsDrvVol(dv),path);
  no_warn entry_cnt;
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
  U8 *tree;
  I64 i,n;
  if (!GsFind(v,Fs->cur_dir,&d) || !(d.attr&RS_ATTR_DIR))
    return NULL;
  GsEntryPtr(&d,&p);
  if (!(tree=GsLoad(v,&p,GS_TREE)))
    return NULL;
  n=p.size/128;
  tmp=CAlloc((n+2)*128);	//".", "..", then the real entries
  tmp[0].attr=RS_ATTR_DIR|RS_ATTR_CONTIGUOUS;
  StrCpy(tmp[0].name,".");
  tmp[0].addr=d.addr;
  tmp[0].size=d.size;
  tmp[0].datetime=d.datetime;
  tmp[1].attr=RS_ATTR_DIR|RS_ATTR_CONTIGUOUS;
  StrCpy(tmp[1].name,"..");
  tmp[1].addr=Name2ParentDirClus(dv,Fs->cur_dir);
  MemCpy(&tmp[2],tree,n*128);
  Free(tree);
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
  U8 *tree,*path;
  I64 i,n,res=0;
  if (!GsFind(v,cur_dir,&d) || !(d.attr&RS_ATTR_DIR))
    return 0;
  GsEntryPtr(&d,&p);
  if (!(tree=GsLoad(v,&p,GS_TREE)))
    return 0;
  n=p.size/128;
  e=tree;
  for (i=0;i<n;i++)
    if ((del_dir || !(e[i].attr&RS_ATTR_DIR)) &&
	  FilesFindMatch(e[i].name,files_find_mask,fuf_flags)) {
      path=GsDrvPath(cur_dir,e[i].name);
      if (GsChange(v,path,NULL)) {
	if (!(e[i].attr&RS_ATTR_DIR))
	  res++;
	if (print_msg)
	  "Del %s\n",e[i].name;
      }
      Free(path);
    }
  Free(tree);
  return res;
}

public U0 GsUnmount(U8 drv_let)
{//Take a GlassSea drive away again.
  CGsVol *v=GsVol(drv_let);
  if (v) {
    gs_drv_vols[(ToUpper(drv_let)-'A')&31]=NULL;
    BlkDevDel(Let2BlkDev(drv_let));	//Closes the volume file too
    Free(v);
  }
}

public U8 GsMount(U8 *filename,U8 drv_let=0)
{//Mount a volume file as a drive. Returns the drive letter, 0 on failure.
//drv_let, if given, must be Q, R or S.
  CGsVol *v;
  CDrv *dv;
  CBlkDev *bd;
  U8 *abs_name;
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
  abs_name=FileNameAbs(filename);
  bd->file_dsk_name=AStrNew(abs_name);
  Free(abs_name);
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

fp_gs_file_read=&GsDrvFileRead;
fp_gs_file_write=&GsDrvFileWrite;
fp_gs_files_find=&GsDrvFilesFind;
fp_gs_file_find=&GsDrvFileFind;
fp_gs_cd=&GsDrvCd;
fp_gs_mk_dir=&GsDrvMkDir;
fp_gs_files_del=&GsDrvFilesDel;
