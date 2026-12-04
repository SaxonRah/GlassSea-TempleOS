//GlassSea, the part that lives in the kernel.
//Installed as /Kernel/BlkDev/FileSysGlassSea.HC by the GlassSea kernel patch.
//
//TempleOS compiles most of itself from source files on the boot drive, so
//to boot from a GlassSea partition the kernel has to read one before any
//loadable code exists. This file is that reader, and little more: find,
//read, list, and files opened for block writes (at the end). Every object
//it reads is checked against its hash, so a file damaged on the disk is
//not loaded: the boot stops, and the one after falls back as it does for
//any boot that fails. Writing, snapshots and batches come from GlassSea.HC
//and GsDrv.HC, which replace these functions (through the fp_gs_ hooks)
//when they load.
//
//Names here are kept apart from the library's (GsK, CGsK) so both can be
//loaded at once.

#define GSK_BLOB	1
#define GSK_TREE	2

class CGsKPtr
{
  I64	addr,size;
  U8	hash[32];
};

class CGsKEntry
{
  U16	attr;
  U8	name[38];
  I64	addr,size;
  CDate	datetime;
  U8	hash[32],reserved[32];
};

class CGsKHdr
{
  U8	magic[8];
  I64	type,size,seq;
  U8	hash[32],hdr_check[32],reserved[416];
};

class CGsKHead
{
  U8	magic[8];
  I64	seq,tail;
  CGsKPtr root,commit;
  I64	policy;
  U8	reserved[352],check[32];
};

class CGsKBootRec
{//Block 3 of a volume TempleOS boots from. See docs/FORMAT.md section 10.
  U8	magic[8];
  I64	pending,boots;
  CGsKPtr good_root,try_root;
  CDate	last_ok;
  I64	once;	//1: the next boot runs once_root, once. 2: the last boot to start did
  CGsKPtr once_root;
  U8	once_name[64],reserved[232],check[32];
};

class CGsKBoot
{
  U8	jump[3],signature,reserved[4],magic[8];
  I64	version,blocks,log_start,unique_id;
  CDate	created;
  U8	reserved2[454];
  U16	sig2;
};

U32 gsk_sha_k[64]={
0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2};

//HolyC's operators, tightest first:  << >>   * / %   &   ^   |   + -
//then comparisons, && and ||. The kernel is compiled with a warning for
//parentheses that order makes unnecessary, so this file has none.
I64 GsKRor(I64 x,I64 n)
{//Rotate a 32-bit value right.
  return (x>>n|x<<(32-n))&0xFFFFFFFF;
}

U0 GsKShaBlk(I64 *h,U8 *p)
{//Mix one 64-byte block into the state.
  I64 w[64],i,a,b,c,d,e,f,g,hh,t1,t2,s0,s1;
  for (i=0;i<16;i++)
    w[i]=p[i*4]<<24|p[i*4+1]<<16|p[i*4+2]<<8|p[i*4+3];
  for (i=16;i<64;i++) {
    s0=GsKRor(w[i-15],7)^GsKRor(w[i-15],18)^w[i-15]>>3;
    s1=GsKRor(w[i-2],17)^GsKRor(w[i-2],19)^w[i-2]>>10;
    w[i]=(w[i-16]+s0+w[i-7]+s1)&0xFFFFFFFF;
  }
  a=h[0]; b=h[1]; c=h[2]; d=h[3];
  e=h[4]; f=h[5]; g=h[6]; hh=h[7];
  for (i=0;i<64;i++) {
    s1=GsKRor(e,6)^GsKRor(e,11)^GsKRor(e,25);
    t1=(hh+s1+e&f^~e&g+gsk_sha_k[i]+w[i])&0xFFFFFFFF;
    s0=GsKRor(a,2)^GsKRor(a,13)^GsKRor(a,22);
    t2=(s0+a&b^a&c^b&c)&0xFFFFFFFF;
    hh=g; g=f; f=e;
    e=(d+t1)&0xFFFFFFFF;
    d=c; c=b; b=a;
    a=(t1+t2)&0xFFFFFFFF;
  }
  h[0]=(h[0]+a)&0xFFFFFFFF; h[1]=(h[1]+b)&0xFFFFFFFF;
  h[2]=(h[2]+c)&0xFFFFFFFF; h[3]=(h[3]+d)&0xFFFFFFFF;
  h[4]=(h[4]+e)&0xFFFFFFFF; h[5]=(h[5]+f)&0xFFFFFFFF;
  h[6]=(h[6]+g)&0xFFFFFFFF; h[7]=(h[7]+hh)&0xFFFFFFFF;
}

U0 GsKSha256(U8 *data,I64 size,U8 *out)
{//Hash size bytes at data. out receives 32 bytes.
  I64 h[8],i,j,n=size,bits=size*8;
  U8 tail[128];
  h[0]=0x6a09e667; h[1]=0xbb67ae85; h[2]=0x3c6ef372; h[3]=0xa54ff53a;
  h[4]=0x510e527f; h[5]=0x9b05688c; h[6]=0x1f83d9ab; h[7]=0x5be0cd19;
  while (n>=64) {
    GsKShaBlk(h,data);
    data+=64;
    n-=64;
  }
  MemSet(tail,0,128);
  MemCpy(tail,data,n);
  tail[n]=0x80;
  if (n<56)
    i=64;
  else
    i=128;
  for (j=0;j<8;j++)
    tail[i-1-j]=bits>>(j*8)&0xFF;
  GsKShaBlk(h,tail);
  if (i==128)
    GsKShaBlk(h,tail+64);
  for (i=0;i<8;i++) {
    out[i*4]  =h[i]>>24&0xFF;
    out[i*4+1]=h[i]>>16&0xFF;
    out[i*4+2]=h[i]>>8&0xFF;
    out[i*4+3]=h[i]&0xFF;
  }
}


//Directories that have been checked, so that walking a path does not hash
//the same ones again for every file. Nothing changes on the drive while
//this reader serves it, and it serves one drive: the one booted from.
#define GSK_OK_CNT	64
I64 gsk_ok[GSK_OK_CNT],gsk_ok_num=0;

Bool GsKObjOk(I64 addr,CGsKHdr *hdr,U8 *buf)
{//Do the header and the contents match their hashes? A directory is
//hashed with the addresses in it set to zero: FORMAT.md section 6.
  CGsKEntry *e;
  U8 sum[32],*tmp;
  I64 i;
  if (hdr->type==GSK_TREE)
    for (i=0;i<GSK_OK_CNT;i++)
      if (gsk_ok[i]==addr)
	return TRUE;
  GsKSha256(hdr,64,sum);
  if (MemCmp(sum,hdr->hdr_check,32))
    return FALSE;
  if (hdr->type==GSK_TREE) {
    tmp=MAlloc(hdr->size+1);
    MemCpy(tmp,buf,hdr->size);
    e=tmp;
    for (i=0;i<hdr->size/sizeof(CGsKEntry);i++)
      e[i].addr=0;
    GsKSha256(tmp,hdr->size,sum);
    Free(tmp);
  } else
    GsKSha256(buf,hdr->size,sum);
  if (MemCmp(sum,hdr->hash,32))
    return FALSE;
  if (hdr->type==GSK_TREE)
    gsk_ok[gsk_ok_num++%GSK_OK_CNT]=addr;
  return TRUE;
}

U8 *GsKObj(CDrv *dv,I64 addr,I64 type,I64 *_size=NULL)
{//Payload of the object whose header is at addr (counted from the volume
//start), MAlloced and zero terminated. NULL if it is not such an object,
//or does not match its hash.
  CGsKHdr *hdr=MAlloc(BLK_SIZE);
  U8 *buf=NULL;
  I64 blks;
  if (0<addr<dv->size) {
    BlkRead(dv,hdr,dv->drv_offset+addr,1);
    blks=(hdr->size+BLK_SIZE-1)>>BLK_SIZE_BITS;
    if (!MemCmp(hdr->magic,"GSOBJECT",8) && hdr->type==type &&
	  0<=hdr->size && addr+blks<dv->size) {
      buf=MAlloc(blks<<BLK_SIZE_BITS+1);
      if (blks)
	BlkRead(dv,buf,dv->drv_offset+addr+1,blks);
      buf[hdr->size]=0;
      if (_size)
	*_size=hdr->size;
      if (!GsKObjOk(addr,hdr,buf)) {
	"GlassSea: the object at block %d does not match its hash.\n",addr;
	Free(buf);
	buf=NULL;
      }
    }
  }
  Free(hdr);
  return buf;
}

Bool GsKFileFind(CDrv *dv,I64 cur_dir_clus,U8 *name,
	CDirEntry *_res,I64 fuf_flags)
{//A directory's "cluster" is the address of its tree object.
  CGsKEntry *e;
  I64 i,n;
  Bool res=FALSE;
  MemSet(_res,0,sizeof(CDirEntry));
  if (e=GsKObj(dv,cur_dir_clus,GSK_TREE,&n)) {
    n/=sizeof(CGsKEntry);
    for (i=0;i<n && !res;i++)
      if (!StrCmp(e[i].name,name) &&
	    !(fuf_flags&FUF_JUST_DIRS && !(e[i].attr&RS_ATTR_DIR)) &&
	    !(fuf_flags&FUF_JUST_FILES && e[i].attr&RS_ATTR_DIR)) {
	MemCpy(&_res->attr,&e[i],CDIR_SIZE);
	res=TRUE;
      }
    Free(e);
  }
  return res;
}

U8 *GsKFileRead(CDrv *dv,U8 *cur_dir,U8 *filename,I64 *_size,I64 *_attr)
{
  CDirEntry de;
  U8 *buf=NULL;
  if (GsKFileFind(dv,Name2DirClus(dv,cur_dir),filename,&de,FUF_JUST_FILES))
    if (buf=GsKObj(dv,de.clus,GSK_BLOB)) {
      *_size=de.size;
      *_attr=FileAttr(de.name,de.attr);
    }
  return buf;
}

Bool GsKCd(U8 *name,I64 cur_dir_clus)
{
  CDirEntry de;
  return GsKFileFind(Fs->cur_dv,cur_dir_clus,name,&de,FUF_JUST_DIRS);
}

CDirEntry *GsKFilesFind2(U8 *files_find_mask,I64 fuf_flags,CDirEntry *parent)
{//Same contract as RedSeaFilesFind().
  CDrv *dv=Fs->cur_dv;
  CGsKEntry *e,*tmp;
  CDirEntry *res=NULL,*tmpde;
  I64 i,n,clus=Name2DirClus(dv,Fs->cur_dir);
  if (!(e=GsKObj(dv,clus,GSK_TREE,&n)))
    return NULL;
  n/=sizeof(CGsKEntry);
  tmp=CAlloc((n+2)*sizeof(CGsKEntry));	//".", "..", then the real entries
  tmp[0].attr=RS_ATTR_DIR|RS_ATTR_CONTIGUOUS;
  StrCpy(tmp[0].name,".");
  tmp[0].addr=clus;
  tmp[0].size=n*sizeof(CGsKEntry);
  tmp[1].attr=RS_ATTR_DIR|RS_ATTR_CONTIGUOUS;
  StrCpy(tmp[1].name,"..");
  tmp[1].addr=Name2ParentDirClus(dv,Fs->cur_dir);
  MemCpy(&tmp[2],e,n*sizeof(CGsKEntry));
  Free(e);
  for (i=0;i<n+2;i++) {
    tmpde=CAlloc(sizeof(CDirEntry));
    MemCpy(&tmpde->attr,&tmp[i],CDIR_SIZE);
    tmpde->parent=parent;
    if (Bt(&fuf_flags,FUf_RECURSE) && tmpde->attr&RS_ATTR_DIR &&
	  *tmpde->name!='.') {
      tmpde->next=res;
      res=tmpde;
      tmpde->full_name=DirNameAbs(tmpde->name);
      if (Cd(tmpde->name)) {
	tmpde->sub=GsKFilesFind2(files_find_mask,fuf_flags,tmpde);
	Cd("..");
      }
    } else {
      tmpde->full_name=FileNameAbs(tmpde->name);
      if ((tmpde->attr&RS_ATTR_DIR || !Bt(&fuf_flags,FUf_JUST_DIRS)) &&
	    !(Bt(&fuf_flags,FUf_RECURSE) && *tmpde->name=='.' &&
	    tmpde->attr&RS_ATTR_DIR) &&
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

CDirEntry *GsKFilesFind(U8 *files_find_mask,I64 fuf_flags)
{
  return GsKFilesFind2(files_find_mask,fuf_flags,NULL);
}

//**************** Files opened for writing ****************
//FOpen(), FBlkRead(), FBlkWrite() and FClose() treat a file as blocks on
//the disk that can be changed one at a time. A GlassSea file cannot: its
//blocks are covered by its hash, and nothing written is ever changed. So
//a file opened with "w" is kept in memory: block reads and writes work on
//that copy, and FClose() writes it as one new file. Until FClose() the
//disk has the file as it was, or no file; a file that is never closed is
//never written. /Kernel/BlkDev/DskCFile.HC calls these three (the patch
//adds the calls); f->clus_buf is the copy and f->clus its length in blocks.

#define FF_GS_MEM	64	//With FF_WRITE and the others in KernelA.HH

extern CDirContext *DirContextNew(U8 *_mask,Bool make_mask=FALSE,
	Bool make_dirs=FALSE,Bool no_mask=FALSE);
extern U0 DirContextDel(CDirContext *dirc,Bool restore=TRUE);

CFile *GsKFOpenW(CFile *f,U8 *full_name,U8 *flags,I64 cnt)
{//The rest of FOpen() for "w" and "w+" on a GlassSea drive. f->dv and
//f->max_blk are set. "w+" starts from the file as it is, "w" from cnt
//blocks of zeros.
  CDirContext *dirc;
  I64 blks;
  f->flags=FF_WRITE|FF_GS_MEM;
  if (StrOcc(flags,'+') && FileFind(full_name,&f->de,FUF_JUST_FILES)) {
    Free(full_name);
    blks=(f->de.size+BLK_SIZE-1)>>BLK_SIZE_BITS;
    f->clus=blks+1;
    f->clus_buf=CAlloc(f->clus<<BLK_SIZE_BITS);
    if (blks)
      BlkRead(f->dv,f->clus_buf,Clus2Blk(f->dv,f->de.clus),blks);
    return f;
  }
  if (dirc=DirContextNew(full_name)) {
    StrCpy(f->de.name,dirc->mask);
    DirContextDel(dirc);
    f->de.full_name=full_name;
    f->flags|=FF_NEEDS_WRITE;
    if (cnt<0)
      cnt=0;
    f->clus=cnt+1;
    f->clus_buf=CAlloc(f->clus<<BLK_SIZE_BITS);
    f->de.size=cnt<<BLK_SIZE_BITS;
    return f;
  }
  Free(full_name);
  Free(f);
  return NULL;
}

Bool GsKFBlk(CFile *f,U8 *buf,I64 blk,I64 cnt,Bool write)
{//FBlkRead() or FBlkWrite() on the copy in memory.
  U8 *b;
  I64 need;
  if (blk==FFB_NEXT_BLK)
    blk=f->fblk_num;
  if (blk<0 || blk+cnt-1>f->max_blk)
    return FALSE;
  if (cnt<=0)
    return TRUE;
  need=blk+cnt;
  if (write) {
    if (need>f->clus) {//Grow, to at least twice the size
      if (need<f->clus*2)
	need=f->clus*2;
      b=CAlloc(need<<BLK_SIZE_BITS);
      MemCpy(b,f->clus_buf,f->clus<<BLK_SIZE_BITS);
      Free(f->clus_buf);
      f->clus_buf=b;
      f->clus=need;
      need=blk+cnt;
    }
    MemCpy(f->clus_buf+blk<<BLK_SIZE_BITS,buf,cnt<<BLK_SIZE_BITS);
    if (f->de.size<need<<BLK_SIZE_BITS)
      f->de.size=need<<BLK_SIZE_BITS;
    f->flags|=FF_NEEDS_WRITE;
  } else {
    if (need>(f->de.size+BLK_SIZE-1)>>BLK_SIZE_BITS)
      return FALSE;	//Past the end of the file
    MemCpy(buf,f->clus_buf+blk<<BLK_SIZE_BITS,cnt<<BLK_SIZE_BITS);
  }
  f->fblk_num=need;
  return TRUE;
}

U0 GsKFClose(CFile *f)
{//FClose(): if anything was written, the copy becomes the file.
  CDirContext *dirc;
  if (f->flags&FF_NEEDS_WRITE) {
    if (dirc=DirContextNew(f->de.full_name)) {
      if (!(f->flags&FF_USE_OLD_DATETIME))
	f->de.datetime=Now;
      (*fp_gs_file_write)(dirc->dv,Fs->cur_dir,dirc->mask,f->clus_buf,
	    f->de.size,f->de.datetime,FileAttr(dirc->mask,f->de.attr));
      DirContextDel(dirc);
    } else
      PrintErr("GlassSea: no directory for %s\n",f->de.full_name);
  }
  Free(f->clus_buf);
  Free(f->de.full_name);
  Free(f);
}

//Until GsDrv.HC loads, a GlassSea drive is read-only.
I64 GsKFileWrite(CDrv *dv,U8 *cur_dir,U8 *name,U8 *buf,I64 size,
	CDate cdt,I64 attr)
{
  no_warn dv;
  no_warn cur_dir;
  no_warn buf;
  no_warn size;
  no_warn cdt;
  no_warn attr;
  PrintErr("GlassSea is read-only until its driver loads: %s\n",name);
  return 0;
}

Bool GsKMkDir(CDrv *dv,U8 *cur_dir,U8 *name,I64 entry_cnt)
{
  no_warn dv;
  no_warn cur_dir;
  no_warn name;
  no_warn entry_cnt;
  return FALSE;
}

I64 GsKFilesDel(CDrv *dv,U8 *cur_dir,U8 *files_find_mask,
	I64 fuf_flags,Bool del_dir,Bool print_msg)
{
  no_warn dv;
  no_warn cur_dir;
  no_warn files_find_mask;
  no_warn fuf_flags;
  no_warn del_dir;
  no_warn print_msg;
  return 0;
}

Bool GsKIsTree(CDrv *dv,CGsKPtr *p)
{//Is there a directory at p with the hash p says? Its header says so: a
//check that a pointer kept outside the log, in the boot record, has not
//been left behind by the objects moving.
  CGsKHdr *hdr=MAlloc(BLK_SIZE);
  U8 sum[32];
  Bool res=FALSE;
  if (0<p->addr<dv->size-1) {
    BlkRead(dv,hdr,dv->drv_offset+p->addr,1);
    GsKSha256(hdr,64,sum);
    res=!MemCmp(hdr->magic,"GSOBJECT",8) && hdr->type==GSK_TREE &&
	  hdr->size==p->size && !MemCmp(hdr->hash,p->hash,32) &&
	  !MemCmp(sum,hdr->hdr_check,32);
  }
  Free(hdr);
  return res;
}

Bool GsKHeadOk(CGsKHead *h)
{
  U8 sum[32];
  GsKSha256(h,480,sum);
  return !MemCmp(h->magic,"GSHEAD",6) && !h->magic[6] && !h->magic[7] &&
	!MemCmp(sum,h->check,32);
}

I64 GsKBootRoot(CDrv *dv,CGsKHead *head)
{//Called once, for the drive being booted from. Decide which root
//directory this boot uses, and note on disk that a boot has started.
//
//If the previous boot started but never reported success, and the files
//have changed since the last boot that did, use that last good root
//instead of the newest one. GsDrv.HC makes the roll-back permanent, and
//reports it, when it loads.
//
//gs_boot_fallback says which it was: 1 the newest files, 2 the last good
//ones, 4 a snapshot asked for with GsBootOnce(). (3: GsBootOk() has run.)
  CGsKBootRec *rec=MAlloc(BLK_SIZE);
  U32 *tbl=MAlloc(BLK_SIZE);
  U8 sum[32];
  I64 res=head->root.addr;
  gs_boot_fallback=1;
  BlkRead(dv,rec,dv->drv_offset+3,1);
  GsKSha256(rec,480,sum);
  if (!MemCmp(rec->magic,"GSBOOT",6) && !MemCmp(sum,rec->check,32)) {
    if (rec->once==1) {
//GsBootOnce() asked for a boot that runs a snapshot. Note at once that the
//request has been used, so that whatever happens the boot after this is a
//normal one. It is this boot if the boot code loaded the kernel its block
//points at, which GsBootOnce() made the snapshot's (state 1 in the kernel
//table, block 4). If it loaded the last good kernel instead (state 2), the
//snapshot's kernel was tried and never got here: carry on as usual.
      rec->once=2;
      GsKSha256(rec,480,rec->check);
      BlkWrite(dv,rec,dv->drv_offset+3,1);
      BlkRead(dv,tbl,dv->drv_offset+4,1);
      if (tbl[0]=='GSKT' && tbl[1]&0xFFFF==1 && GsKIsTree(dv,&rec->once_root)) {
	res=rec->once_root.addr;	//This boot is not judged: pending stays
	gs_boot_fallback=4;
      }
    }
    if (gs_boot_fallback!=4) {
      if (rec->pending && MemCmp(rec->good_root.hash,head->root.hash,32) &&
	    GsKIsTree(dv,&rec->good_root)) {
	res=rec->good_root.addr;
	gs_boot_fallback=2;
      } else {
	rec->pending=1;
	MemCpy(&rec->try_root,&head->root,sizeof(CGsKPtr));
	GsKSha256(rec,480,rec->check);
	BlkWrite(dv,rec,dv->drv_offset+3,1);
      }
    }
  }	//No record yet: GsDrv.HC writes the first one after a good boot.
  Free(tbl);
  Free(rec);
  return res;
}

Bool GsKInit(CDrv *dv)
{//Called for a partition of type MBR_PT_GLASSSEA while drives are mounted.
//If it holds a volume, make the drive readable.
  CGsKBoot *boot=MAlloc(BLK_SIZE);
  CGsKHead *a=MAlloc(BLK_SIZE),*b=MAlloc(BLK_SIZE),*sp=MAlloc(BLK_SIZE),
	*best=NULL;
  BlkRead(dv,boot,dv->drv_offset,1);
  if (!MemCmp(boot->magic,"GLASSSEA",8) && boot->signature==0x47 &&
	boot->sig2==0xAA55 && boot->version==1) {
    BlkRead(dv,a,dv->drv_offset+1,1);
    BlkRead(dv,b,dv->drv_offset+2,1);
    if (GsKHeadOk(a))
      best=a;
    if (GsKHeadOk(b) && (!best || b->seq>best->seq))
      best=b;
    BlkRead(dv,sp,dv->drv_offset+8,1);	//The spare copy
    if (GsKHeadOk(sp) && (!best || sp->seq>best->seq))
      best=sp;
    if (best) {
      dv->spc=1;
      dv->root_clus=best->root.addr;
      if (dv->drv_let==blkdev.boot_drv_let && !gs_boot_fallback)
	dv->root_clus=GsKBootRoot(dv,best);
      dv->fs_type=FSt_GLASSSEA;
      if (!fp_gs_file_read) {
	fp_gs_file_read=&GsKFileRead;
	fp_gs_file_write=&GsKFileWrite;
	fp_gs_files_find=&GsKFilesFind;
	fp_gs_file_find=&GsKFileFind;
	fp_gs_cd=&GsKCd;
	fp_gs_mk_dir=&GsKMkDir;
	fp_gs_files_del=&GsKFilesDel;
      }
    }
  }
  Free(boot);
  Free(a);
  Free(b);
  Free(sp);
  return best!=NULL;
}
