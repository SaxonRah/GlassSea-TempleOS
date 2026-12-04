//GlassSea: a GlassSea volume stored in a file or filling a disk partition.
//Reading and writing files, snapshots, diff, rollback, compaction (GsCompact),
//checking (GsCheck) and copying to a second volume (GsBackup).
//A volume file that will be written to must be contiguous: on a FAT32 drive
//give it a name ending in ".C" (for example C:/Home/Vol.BIN.C).
//The format is described in docs/FORMAT.md of the GlassSea repository.
//Needs Sha256.HC.

#define GS_BLOB		1
#define GS_TREE		2
#define GS_COMMIT	3

class CGsPtr
{
  I64	addr,size;
  U8	hash[32];
};

class CGsEntry
{//First 64 bytes match RedSea's on-disk dir entry.
  U16	attr;
  U8	name[38];
  I64	addr,size;
  CDate	datetime;
  U8	hash[32],reserved[32];
};

class CGsHdr
{
  U8	magic[8];
  I64	type,size,seq;
  U8	hash[32],hdr_check[32];
  I64	vol;	//The volume's unique_id: tells its objects from those of a
		//volume that was on the disk before. Not covered by hdr_check
  U8	reserved[408];
};

class CGsHead
{
  U8	magic[8];
  I64	seq,tail;
  CGsPtr root,commit;
  I64	policy,
	start,	//First block of the live log (0 on old volumes: means 16)
	wrap;	//Where the log went round the end of the volume, or 0
  U8	reserved[336],check[32];
};

class CGsBoot
{
  U8	jump[3],signature,reserved[4],magic[8];
  I64	version,blocks,log_start,unique_id;
  CDate	created;
  U8	stamped,	//1: every object header has unique_id in its vol field
	reserved2[453];
  U16	sig2;
};

class CGsCommit
{
  CGsPtr root,parent;
  CDate	datetime;
  I64	flags;
  U8	name[144],
	note[256];	//Empty on volumes written before notes existed
};

class CGsDirty
{//A directory changed in memory and not yet written. See GsBegin().
  CGsDirty *next;
  U8	*path;	//"" for the root, else "A/B" with no leading slash
  I64	id;	//Stands in for the tree's block address until it is written
  CGsEntry *e;
  I64	n;
};

class CGsVol
{
  CFile	*f;	//The volume file, or NULL when the volume is a partition:
  CDrv	*pdv;	//then this is the partition
  I64	base;	//and this its first block on the disk
  I64	blocks,uid,seq,tail,policy,slot,
	start,wrap;	//The live log is start..tail, round the end at wrap
  CGsPtr root,commit;
  Bool	verify;	//Check every hash on read
  Bool	writable;
  CDrv	*dv;	//Set while mounted as a drive: see GsDrv.HC
  CTask	*mem_task;	//Owns everything that outlives one call
  I64	batch,next_fake;	//GsBegin() depth; counter for CGsDirty.id
  Bool	failed;
  CGsDirty *dirty;
  I64	b_tail,b_wrap;	//State to return to if the batch fails
  CGsPtr b_root,b_commit;
  I64	spend;		//Not 0: may write into the reserve (compaction)
  Bool	rec_need;	//The next head write is not a plain write's: record it
  Bool	del_pending;	//A delete is waiting to be written: its directories may too
};

//**************** One task at a time ****************
//A mounted volume is used by every task, through the drive letter and
//through the functions in this file, and tasks change places whenever one
//of them waits for the disk. Everything public that reads or changes a
//volume therefore takes the drive's lock first: FooU() does the work,
//Foo() is FooU() with the lock held. The lock may be taken again by the
//task that has it, so these can call each other.

Bool GsLock(CGsVol *v)
{
  if (v && v->dv)
    return DrvLock(v->dv);
  return FALSE;
}

U0 GsUnlock(CGsVol *v,Bool unlock)
{
  if (unlock)
    DrvUnlock(v->dv);
}

I64 GsUsed(CGsVol *v)
{//Blocks in the log, live or not.
  if (v->wrap)
    return v->wrap-v->start+v->tail-16;
  return v->tail-v->start;
}

public I64 GsFree(CGsVol *v)
{//Blocks not in the log. Some of what is in the log may be reclaimable:
//only compaction finds out how much.
  return v->blocks-16-GsUsed(v);
}

public I64 GsReserve(CGsVol *v)
{//Blocks that ordinary writes leave free: an eighth of the volume. An
//append-only volume that is allowed to fill completely is stuck. It cannot
//delete, because a delete writes new directories, and it cannot compact,
//because compacting moves live objects into free space. Deleting may use
//half of this; compacting all of it. Compaction can move any object that
//is smaller than the free space, so with this kept free, nothing smaller
//than a sixteenth of the volume can block it.
  return MaxI64(v->blocks>>3,8);
}

extern Bool GsFlush(CGsVol *v,U8 *label=NULL,U8 *note=NULL);

Bool GsBlkRead(CGsVol *v,U8 *buf,I64 blk,I64 cnt)
{//All volume I/O goes through these two. blk counts from the volume start.
  if (v->f)
    return FBlkRead(v->f,buf,blk,cnt);
  return BlkRead(v->pdv,buf,v->base+blk,cnt);
}

Bool GsBlkWrite(CGsVol *v,U8 *buf,I64 blk,I64 cnt)
{
  if (v->f)
    return FBlkWrite(v->f,buf,blk,cnt);
  return BlkWrite(v->pdv,buf,v->base+blk,cnt);
}

#define GS_POLICY_EVERY_WRITE	1
#define GS_POLICY_ON_BOOT	2	//Snapshot after each successful boot
#define GS_COMMIT_AUTO		1
#define GS_COMMIT_HEAD		2	//A head record, not a snapshot: FORMAT.md section 9
#define GS_COMMIT_PASS		4	//With it: written as a compaction pass begins
#define GS_SPARE		8	//Block of the third copy of the head

U0 GsEntryPtr(CGsEntry *e,CGsPtr *p)
{
  p->addr=e->addr;
  p->size=e->size;
  MemCpy(p->hash,e->hash,32);
}

Bool GsHeadOk(CGsHead *h)
{
  U8 sum[32];
  Sha256(h,480,sum);
  return !MemCmp(h->magic,"GSHEAD",6) && !h->magic[6] && !h->magic[7] &&
	!MemCmp(sum,h->check,32);
}

public U0 GsClose(CGsVol *v)
{//Anything still pending in a batch is written first.
  if (v) {
    if (v->batch) {
      v->batch=0;
      GsFlush(v);
    }
    if (v->f)
      FClose(v->f);
    Free(v);
  }
}

Bool GsOpenHead(CGsVol *v,U8 *what)
{//Read the boot block and pick the newest valid copy of the head: slot A,
//slot B, or the spare, which is in another part of the disk in case what
//damages one slot damages its neighbour.
  CGsBoot *boot=MAlloc(512);
  CGsHead *a=MAlloc(512),*b=MAlloc(512),*sp=MAlloc(512),*best=NULL;
  CGsHdr *hdr;
  U8 sum[32];
  if (sizeof(CGsEntry)!=128 || sizeof(CGsHead)!=512 || sizeof(CGsHdr)!=512 ||
	sizeof(CGsBoot)!=512 || sizeof(CGsCommit)!=512 || sizeof(CGsPtr)!=48)
    "GlassSea: structure sizes are wrong\n";
  else {
    GsBlkRead(v,boot,0,1);
    if (MemCmp(boot->magic,"GLASSSEA",8) || boot->signature!=0x47 ||
	  boot->sig2!=0xAA55 || boot->version!=1)
      "GlassSea: %s is not a version 1 GlassSea volume\n",what;
    else {
      v->blocks=boot->blocks;
      v->uid=boot->unique_id;
      GsBlkRead(v,a,1,1);
      GsBlkRead(v,b,2,1);
      if (GsHeadOk(a)) {
	best=a;
	v->slot=1;
      }
      if (GsHeadOk(b) && (!best || b->seq>best->seq)) {
	best=b;
	v->slot=2;
      }
      GsBlkRead(v,sp,GS_SPARE,1);
      if (GsHeadOk(sp) && (!best || sp->seq>best->seq)) {
	best=sp;
	v->slot=2;	//The next write goes to slot A
      }
      if (!best)
	"GlassSea: every copy of the head is damaged.  GsRecoverDrv(), or\n"
	      "GsRecover() for a volume file, rebuilds it from the log.\n";
      else {
	v->seq=best->seq;
	v->tail=best->tail;
	v->policy=best->policy;
	v->start=best->start;
	if (!v->start)
	  v->start=16;
	v->wrap=best->wrap;
	MemCpy(&v->root,&best->root,sizeof(CGsPtr));
	MemCpy(&v->commit,&best->commit,sizeof(CGsPtr));
	if (v->writable && v->tail<v->blocks) {
//A write that was interrupted has left objects at the tail. Number what
//is written from now on higher than those, so that the two can be told
//apart for as long as any of them has not been written over.
	  GsBlkRead(v,boot,v->tail,1);	//(boot has been read: its block is free)
	  hdr=boot;
	  Sha256(hdr,64,sum);
	  if (!MemCmp(hdr->magic,"GSOBJECT",8) &&
		!MemCmp(sum,hdr->hdr_check,32) && hdr->vol==v->uid &&
		hdr->seq>v->seq)
	    v->seq=hdr->seq;
	}
      }
    }
  }
  Free(boot);
  Free(a);
  Free(b);
  Free(sp);
  return best!=NULL;
}

public CGsVol *GsOpen(U8 *filename,Bool write=FALSE)
{//Open a volume file. Returns NULL if it is not a usable GlassSea volume.
  U8 *flags="r";
  CGsVol *v=CAlloc(sizeof(CGsVol));
  v->verify=TRUE;
  v->writable=write;
  v->mem_task=Fs;
  if (write)
    flags="wc+";
  else if (IsDotC(filename))
    flags="rc";
  if (!(v->f=FOpen(filename,flags)))
    "GlassSea: can't open %s\n",filename;
  else if (GsOpenHead(v,filename))
    return v;
  GsClose(v);
  return NULL;
}

public Bool GsIsVolume(CDrv *dv)
{//Does this partition hold a GlassSea volume?
  CGsBoot *boot=MAlloc(512);
  Bool res=FALSE;
  try {
    BlkRead(dv,boot,dv->drv_offset,1);
    res=!MemCmp(boot->magic,"GLASSSEA",8) && boot->signature==0x47 &&
	  boot->sig2==0xAA55;
  } catch
    Fs->catch_except=TRUE;
  Free(boot);
  return res;
}

public CGsVol *GsOpenDrv(CDrv *dv)
{//Open the volume that fills a disk partition.
  CGsVol *v=CAlloc(sizeof(CGsVol));
  v->verify=TRUE;
  v->writable=TRUE;
  v->mem_task=Fs;
  v->pdv=dv;
  v->base=dv->drv_offset;
  if (GsOpenHead(v,"the partition") && v->blocks<=dv->size)
    return v;
  Free(v);
  return NULL;
}

U0 GsHash(I64 type,U8 *data,I64 size,U8 *out)
{//Hash an object's payload. Addresses are left out: see FORMAT.md section 6.
  U8 *tmp;
  CGsEntry *e;
  CGsCommit *c;
  I64 i;
  if (type==GS_BLOB)
    Sha256(data,size,out);
  else {
    tmp=MAlloc(size+1);
    MemCpy(tmp,data,size);
    if (type==GS_TREE) {
      e=tmp;
      for (i=0;i<size/128;i++)
	e[i].addr=0;
    } else {
      c=tmp;
      c->root.addr=0;
      c->parent.addr=0;
    }
    Sha256(tmp,size,out);
    Free(tmp);
  }
}

public U8 *GsLoad(CGsVol *v,CGsPtr *p,I64 type)
{//Follow a pointer. Returns the payload (MAlloced, zero terminated) or NULL.
  CGsHdr *hdr=MAlloc(512);
  U8 sum[32],*buf=NULL;
  I64 blks=(p->size+511)>>9;
  GsBlkRead(v,hdr,p->addr,1);
  Sha256(hdr,64,sum);
  if (MemCmp(hdr->magic,"GSOBJECT",8) || MemCmp(sum,hdr->hdr_check,32))
    "GlassSea: block %d is not an object header\n",p->addr;
  else if (hdr->type!=type || hdr->size!=p->size || MemCmp(hdr->hash,p->hash,32))
    "GlassSea: object at block %d does not match the pointer to it\n",p->addr;
  else {
    buf=MAlloc((blks<<9)+1);
    if (blks)
      GsBlkRead(v,buf,p->addr+1,blks);
    buf[p->size]=0;
    if (v->verify) {
      GsHash(type,buf,p->size,sum);
      if (MemCmp(sum,p->hash,32)) {
	"GlassSea: contents at block %d do not match their hash\n",p->addr;
	Free(buf);
	buf=NULL;
      }
    }
  }
  Free(hdr);
  return buf;
}

public Bool GsPtrAt(CGsVol *v,I64 addr,I64 type,CGsPtr *p)
{//Make a full pointer to the object at addr from its own header.
  CGsHdr *hdr=MAlloc(512);
  U8 sum[32];
  Bool res=FALSE;
  if (0<addr<v->blocks) {
    GsBlkRead(v,hdr,addr,1);
    Sha256(hdr,64,sum);
    if (!MemCmp(hdr->magic,"GSOBJECT",8) && !MemCmp(sum,hdr->hdr_check,32) &&
	  hdr->type==type) {
      p->addr=addr;
      p->size=hdr->size;
      MemCpy(p->hash,hdr->hash,32);
      res=TRUE;
    }
  }
  Free(hdr);
  return res;
}

public U8 *GsLoadAt(CGsVol *v,I64 addr,I64 type,I64 *_size=NULL)
{//Load an object knowing only its address, trusting its own header.
  CGsPtr p;
  if (!GsPtrAt(v,addr,type,&p))
    return NULL;
  if (_size)
    *_size=p.size;
  return GsLoad(v,&p,type);
}

CGsDirty *GsDirtyById(CGsVol *v,I64 id)
{
  CGsDirty *d=v->dirty;
  while (d && d->id!=id)
    d=d->next;
  return d;
}

public CGsEntry *GsTreeAt(CGsVol *v,I64 addr,I64 *_n)
{//Entries of the directory whose tree is at addr. A directory changed in
//the current batch is answered from memory.
  CGsDirty *d;
  CGsEntry *res;
  I64 size;
  if (d=GsDirtyById(v,addr)) {
    res=MAlloc((d->n+1)*128);
    MemCpy(res,d->e,d->n*128);
    *_n=d->n;
  } else {
    res=GsLoadAt(v,addr,GS_TREE,&size);
    *_n=size/128;
  }
  return res;
}

public CGsEntry *GsTreeP(CGsVol *v,CGsPtr *p,I64 *_n)
{//Like GsTreeAt() but verified against a full pointer when read from disk.
  if (GsDirtyById(v,p->addr))
    return GsTreeAt(v,p->addr,_n);
  *_n=p->size/128;
  return GsLoad(v,p,GS_TREE);
}

public Bool GsFindFrom(CGsVol *v,CGsPtr *root,U8 *path,CGsEntry *res)
{//Look up a path below a root directory, which need not be the current
//one. The root itself comes back as a directory entry.
  U8 name[64],*tree;
  CGsEntry *e;
  CGsPtr p;
  I64 i,n;
  Bool found;
  MemSet(res,0,sizeof(CGsEntry));
  res->attr=RS_ATTR_DIR|RS_ATTR_CONTIGUOUS;
  res->addr=root->addr;
  res->size=root->size;
  MemCpy(res->hash,root->hash,32);
  while (TRUE) {
    while (*path=='/')
      path++;
    if (!*path)
      return TRUE;
    i=0;
    while (*path && *path!='/' && i<63)
      name[i++]=*path++;
    name[i]=0;
    if (!(res->attr&RS_ATTR_DIR))
      return FALSE;
    GsEntryPtr(res,&p);
    if (!(tree=GsTreeP(v,&p,&n)))
      return FALSE;
    found=FALSE;
    e=tree;
    for (i=0;i<n && !found;i++)
      if (!StrCmp(e[i].name,name)) {
	MemCpy(res,&e[i],sizeof(CGsEntry));
	found=TRUE;
      }
    Free(tree);
    if (!found)
      return FALSE;
  }
}

Bool GsFindU(CGsVol *v,U8 *path,CGsEntry *res)
{//Look up a path in the current files.
  return GsFindFrom(v,&v->root,path,res);
}

public Bool GsFind(CGsVol *v,U8 *path,CGsEntry *res)
{//See GsFindU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  Bool res_=GsFindU(v,path,res);
  GsUnlock(v,lock_);
  return res_;
}

U8 *GsFileReadU(CGsVol *v,U8 *path,I64 *_size=NULL,Bool raw=FALSE)
{//Read a whole file. Files named *.Z are expanded unless raw.
  CGsEntry e;
  CGsPtr p;
  U8 *buf,*buf2;
  if (_size)
    *_size=0;
  if (!GsFind(v,path,&e) || e.attr&RS_ATTR_DIR) {
    "GlassSea: no file %s\n",path;
    return NULL;
  }
  GsEntryPtr(&e,&p);
  if (!(buf=GsLoad(v,&p,GS_BLOB)))
    return NULL;
  if (!raw && IsDotZ(e.name)) {
    buf2=ExpandBuf(buf);
    if (_size)
      *_size=buf(CArcCompress *)->expanded_size;
    Free(buf);
    return buf2;
  }
  if (_size)
    *_size=e.size;
  return buf;
}

public U8 *GsFileRead(CGsVol *v,U8 *path,I64 *_size=NULL,Bool raw=FALSE)
{//See GsFileReadU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  U8 *res_=GsFileReadU(v,path,_size,raw);
  GsUnlock(v,lock_);
  return res_;
}

U0 GsDirU(CGsVol *v,U8 *path="/")
{//List a directory.
  CGsEntry d,*e;
  CGsPtr p;
  U8 *tree,hex[65];
  I64 i,n;
  if (!GsFind(v,path,&d) || !(d.attr&RS_ATTR_DIR)) {
    "GlassSea: no directory %s\n",path;
    return;
  }
  GsEntryPtr(&d,&p);
  if (!(tree=GsTreeP(v,&p,&n)))
    return;
  e=tree;
  "DATE_ TIME_ ____SIZE HASH________ NAME\n";
  for (i=0;i<n;i++) {
    Sha256Hex(e[i].hash,hex);
    hex[12]=0;
    "%D %T %8d %s %s",e[i].datetime,e[i].datetime,e[i].size,hex,e[i].name;
    if (e[i].attr&RS_ATTR_DIR)
      "/";
    "\n";
  }
  Free(tree);
}

public U0 GsDir(CGsVol *v,U8 *path="/")
{//See GsDirU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  GsDirU(v,path);
  GsUnlock(v,lock_);
}

public U0 GsType(CGsVol *v,U8 *path)
{//Print a text file.
  U8 *buf;
  if (buf=GsFileRead(v,path)) {
    "%s",buf;
    Free(buf);
  }
}

public I64 GsExe(CGsVol *v,U8 *path)
{//Compile and run a HolyC file straight from the volume.
  U8 *buf;
  I64 res=0;
  if (buf=GsFileRead(v,path)) {
    res=ExePutS(buf,path);
    Free(buf);
  }
  return res;
}

U0 GsLogU(CGsVol *v)
{//List snapshots, newest first.
  CGsPtr p;
  CGsCommit *c;
  U8 hex[65];
  MemCpy(&p,&v->commit,sizeof(CGsPtr));
  while (p.addr) {
    if (!(c=GsLoad(v,&p,GS_COMMIT)))
      return;
    Sha256Hex(p.hash,hex);
    hex[12]=0;
    "%s %D %T %s\n",hex,c->datetime,c->datetime,c->name;
    if (*c->note)
      "	     %s\n",c->note;
    MemCpy(&p,&c->parent,sizeof(CGsPtr));
    Free(c);
  }
}

public U0 GsLog(CGsVol *v)
{//See GsLogU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  GsLogU(v);
  GsUnlock(v,lock_);
}

//**************** Writing ****************
//Rule: objects first, head last. Nothing is ever overwritten except the
//head: two slots that alternate, and a spare copy.

Bool GsAppend(CGsVol *v,I64 type,U8 *payload,I64 size,U8 *hash,CGsPtr *out)
{//Add one object at the end of the log.
  CGsHdr *hdr;
  U8 *buf;
  I64 blks=(size+511)>>9,left;
  if (!v->writable) {
    "GlassSea: volume is open read-only\n";
    return FALSE;
  }
//The live log runs from start to tail and may go round the end of the
//volume once (wrap marks where). Free space is whatever is not in it.
  if (!v->spend) {
    left=GsFree(v)-1-blks;
    if (v->del_pending && type==GS_TREE)
      left+=GsReserve(v)>>1;
    if (left<GsReserve(v)) {
      "GlassSea: volume full.  %d KB are free, and %d KB are kept free for\n"
	    "deleting and compacting.  Delete files or forget old snapshots,\n"
	    "then compact: see GsCompactDrv().\n",GsFree(v)>>1,GsReserve(v)>>1;
      return FALSE;
    }
  }
  if (v->tail>=v->start && !v->wrap) {
    if (v->tail+1+blks>v->blocks) {
      if (16+1+blks>v->start) {
	"GlassSea: volume full\n";
	return FALSE;
      }
      v->wrap=v->tail;
      v->tail=16;
    }
  } else if (v->tail+1+blks>v->start) {
    "GlassSea: volume full\n";
    return FALSE;
  }
  hdr=CAlloc(512);
  MemCpy(hdr->magic,"GSOBJECT",8);
  hdr->type=type;
  hdr->size=size;
  hdr->seq=v->seq+1;
  hdr->vol=v->uid;
  MemCpy(hdr->hash,hash,32);
  Sha256(hdr,64,hdr->hdr_check);
  GsBlkWrite(v,hdr,v->tail,1);
  Free(hdr);
  if (blks) {
    buf=CAlloc(blks<<9);
    MemCpy(buf,payload,size);
    GsBlkWrite(v,buf,v->tail+1,blks);
    Free(buf);
  }
  out->addr=v->tail;
  out->size=size;
  MemCpy(out->hash,hash,32);
  v->tail+=1+blks;
  return TRUE;
}

U0 GsHeadRec(CGsVol *v,I64 flags=0)
{//A plain write leaves its root directory as the last thing in the log, so
//the log alone says what the head was. A rollback, a change of policy and
//compaction do not. They add a head record first: a snapshot object
//nothing points at, flagged GS_COMMIT_HEAD, holding the root, the newest
//snapshot and the policy. GsRecover() and "glasssea.py recover" read these
//if every copy of the head is lost. A volume too full for one goes without.
//A compaction pass adds one as it begins as well, flagged GS_COMMIT_PASS:
//what follows that in the log is copies, and until the pass has finished
//and added its second record the head is still what the first one says.
  CGsCommit *c=CAlloc(512);
  CGsPtr p;
  U8 sum[32];
  Bool old;
  MemCpy(&c->root,&v->root,sizeof(CGsPtr));
  MemCpy(&c->parent,&v->commit,sizeof(CGsPtr));
  c->datetime=Now;
  c->flags=GS_COMMIT_HEAD|flags|v->policy<<8;
  MemCpy(c->name,"head",4);
  GsHash(GS_COMMIT,c,512,sum);
  v->spend++;
  old=Silent;
  GsAppend(v,GS_COMMIT,c,512,sum,&p);
  Silent(old);
  v->spend--;
  Free(c);
}

U0 GsHeadWrite(CGsVol *v)
{//Publish the current root, commit, tail and policy: in the slot that does
//not hold the head now, and then in the spare.
  CGsHead *h;
  if (v->rec_need) {
    GsHeadRec(v);
    v->rec_need=FALSE;
  }
  h=CAlloc(512);
  MemCpy(h->magic,"GSHEAD",6);
  h->seq=v->seq+1;
  h->tail=v->tail;
  MemCpy(&h->root,&v->root,sizeof(CGsPtr));
  MemCpy(&h->commit,&v->commit,sizeof(CGsPtr));
  h->policy=v->policy;
  h->start=v->start;
  h->wrap=v->wrap;
  Sha256(h,480,h->check);
  v->slot=3-v->slot;
  GsBlkWrite(v,h,v->slot,1);
  GsBlkWrite(v,h,GS_SPARE,1);
  v->seq++;
  if (v->dv)
    v->dv->root_clus=v->root.addr;
  Free(h);
}

Bool GsCommitAppend(CGsVol *v,U8 *name,Bool is_auto,U8 *note=NULL)
{//Snapshot the current root. Moves v->commit; the caller writes the head.
  CGsCommit *c=CAlloc(512);
  U8 sum[32];
  Bool res;
  MemCpy(&c->root,&v->root,sizeof(CGsPtr));
  MemCpy(&c->parent,&v->commit,sizeof(CGsPtr));
  c->datetime=Now;
  if (is_auto)
    c->flags=GS_COMMIT_AUTO;
  if (name)
    MemCpy(c->name,name,MinI64(StrLen(name),143));
  if (note)
    MemCpy(c->note,note,MinI64(StrLen(note),255));
  GsHash(GS_COMMIT,c,512,sum);
  res=GsAppend(v,GS_COMMIT,c,512,sum,&v->commit);
  Free(c);
  return res;
}

//**************** Batches ****************
//Changing a file means changing its directory, that directory's parent, and
//so on up to the root. Written one at a time, each change appends a fresh
//copy of every directory on the path. Inside a batch the changed directories
//are kept in memory and each is written once, when the batch ends:
//
//  GsBegin(v);  ...any number of writes and deletes...  GsEnd(v);
//
//Nothing in a batch is on disk until GsEnd() returns, and if it fails the
//volume is exactly as it was at GsBegin(). Batches nest. A change made
//outside any batch is simply a batch of one.

U8 *GsNorm(U8 *path)
{//"/A//B/" -> "A/B"
  U8 *res=MAlloc(StrLen(path)+1),*dst=res;
  while (*path) {
    while (*path=='/')
      path++;
    if (*path && dst!=res)
      *dst++='/';
    while (*path && *path!='/')
      *dst++=*path++;
  }
  *dst=0;
  return res;
}

U0 GsParent(U8 *norm,U8 **_parent,U8 **_name)
{//MAlloced copies of the parent path and the last name of a normal path.
  U8 *p=norm+StrLen(norm),*parent;
  while (p>norm && *p!='/')
    p--;
  if (*p=='/') {
    *_name=StrNew(p+1);
    parent=StrNew(norm);
    parent[p-norm]=0;
    *_parent=parent;
  } else {
    *_name=StrNew(norm);
    *_parent=StrNew("");
  }
}

CGsDirty *GsDirtyByPath(CGsVol *v,U8 *norm)
{
  CGsDirty *d=v->dirty;
  while (d && StrCmp(d->path,norm))
    d=d->next;
  return d;
}

I64 GsEntIdx(CGsDirty *d,U8 *name)
{
  I64 i;
  for (i=0;i<d->n;i++)
    if (!StrCmp(d->e[i].name,name))
      return i;
  return -1;
}

U0 GsEntDel(CGsDirty *d,I64 i)
{
  for (;i<d->n-1;i++)
    MemCpy(&d->e[i],&d->e[i+1],sizeof(CGsEntry));
  d->n--;
}

U0 GsEntIns(CGsVol *v,CGsDirty *d,CGsEntry *ne)
{//Add an entry, keeping names in byte order.
  CGsEntry *e=MAlloc((d->n+1)*128,v->mem_task);
  I64 i,k=d->n;
  for (i=d->n-1;i>=0;i--)
    if (StrCmp(d->e[i].name,ne->name)>0)
      k=i;
  MemCpy(e,d->e,k*128);
  MemCpy(&e[k],ne,128);
  MemCpy(&e[k+1],&d->e[k],(d->n-k)*128);
  Free(d->e);
  d->e=e;
  d->n++;
}

CGsDirty *GsDirtyNew(CGsVol *v,U8 *norm,I64 id,CGsEntry *e,I64 n)
{
  CGsDirty *d=CAlloc(sizeof(CGsDirty),v->mem_task);
  d->path=StrNew(norm,v->mem_task);
  d->id=id;
  d->e=MAlloc((n+1)*128,v->mem_task);
  if (n)
    MemCpy(d->e,e,n*128);
  d->n=n;
  d->next=v->dirty;
  v->dirty=d;
  return d;
}

U0 GsDirtyFree(CGsVol *v,CGsDirty *d)
{//Unlink and free one record.
  CGsDirty *prev=v->dirty;
  if (prev==d)
    v->dirty=d->next;
  else {
    while (prev && prev->next!=d)
      prev=prev->next;
    if (prev)
      prev->next=d->next;
  }
  Free(d->path);
  Free(d->e);
  Free(d);
}

U0 GsDirtyDrop(CGsVol *v,U8 *norm)
{//Forget pending changes to a directory and everything under it.
  CGsDirty *d=v->dirty,*d1;
  I64 len=StrLen(norm);
  while (d) {
    d1=d->next;
    if (!StrNCmp(d->path,norm,len) && (!d->path[len] || d->path[len]=='/'))
      GsDirtyFree(v,d);
    d=d1;
  }
}

CGsDirty *GsDirtyGet(CGsVol *v,U8 *norm,Bool create)
{//The in-memory copy of a directory, loading it (and with create, making
//it and its parents) as needed.
  CGsDirty *d,*pd;
  CGsEntry *e,ne;
  CGsPtr p;
  U8 *parent,*name;
  I64 i,n;
  if (d=GsDirtyByPath(v,norm))
    return d;
  if (!*norm) {
    if (!(e=GsLoad(v,&v->root,GS_TREE)))
      return NULL;
    d=GsDirtyNew(v,norm,v->root.addr,e,v->root.size/128);
    Free(e);
    return d;
  }
  GsParent(norm,&parent,&name);
  d=NULL;
  if (StrLen(name)>37)
    "GlassSea: name too long: %s\n",name;
  else if (pd=GsDirtyGet(v,parent,create)) {
    i=GsEntIdx(pd,name);
    if (i>=0) {
      if (!(pd->e[i].attr&RS_ATTR_DIR))
	"GlassSea: %s is a file, not a directory\n",name;
      else {
	GsEntryPtr(&pd->e[i],&p);
	if (e=GsTreeP(v,&p,&n)) {
	  d=GsDirtyNew(v,norm,p.addr,e,n);
	  Free(e);
	}
      }
    } else if (create) {//A new directory: give it a stand-in address
      v->next_fake++;
      d=GsDirtyNew(v,norm,v->blocks+v->next_fake,NULL,0);
      MemSet(&ne,0,sizeof(CGsEntry));
      ne.attr=RS_ATTR_DIR|RS_ATTR_CONTIGUOUS;
      StrCpy(ne.name,name);
      ne.addr=d->id;
      ne.datetime=Now;
      GsEntIns(v,pd,&ne);
    }
  }
  Free(parent);
  Free(name);
  return d;
}

Bool GsApply(CGsVol *v,U8 *path,CGsEntry *leaf)
{//Replace the entry at path with leaf, or remove it if leaf is NULL.
  U8 *norm=GsNorm(path),*parent,*name;
  CGsDirty *d;
  I64 i;
  Bool res=FALSE;
  if (!*norm) {
    Free(norm);
    return FALSE;
  }
  GsParent(norm,&parent,&name);
  if (StrLen(name)>37)
    "GlassSea: name too long: %s\n",name;
  else if (d=GsDirtyGet(v,parent,leaf!=NULL)) {
    i=GsEntIdx(d,name);
    if (i>=0) {
      if (d->e[i].attr&RS_ATTR_DIR)
	GsDirtyDrop(v,norm);
      GsEntDel(d,i);
      res=TRUE;
    }
    if (leaf) {
      MemSet(leaf->name,0,38);
      StrCpy(leaf->name,name);
      GsEntIns(v,d,leaf);
      res=TRUE;
    }
  }
  Free(parent);
  Free(name);
  Free(norm);
  return res;
}

U0 GsBatchSave(CGsVol *v)
{
  v->b_tail=v->tail;
  v->b_wrap=v->wrap;
  MemCpy(&v->b_root,&v->root,sizeof(CGsPtr));
  MemCpy(&v->b_commit,&v->commit,sizeof(CGsPtr));
  v->failed=FALSE;
  v->del_pending=FALSE;
}

U0 GsBatchUndo(CGsVol *v)
{//Back to where the batch began. Nothing it appended is reachable.
  while (v->dirty)
    GsDirtyFree(v,v->dirty);
  if (v->tail!=v->b_tail)
    v->seq++;	//What it appended stays on the disk until written over. Number
//what comes next higher, so that it is never taken for older than those.
  v->tail=v->b_tail;
  v->wrap=v->b_wrap;
  MemCpy(&v->root,&v->b_root,sizeof(CGsPtr));
  MemCpy(&v->commit,&v->b_commit,sizeof(CGsPtr));
  v->failed=FALSE;
}

I64 GsDepth(U8 *norm)
{
  I64 res=0;
  if (*norm)
    res=1+StrOcc(norm,'/');
  return res;
}

Bool GsFlush(CGsVol *v,U8 *label=NULL,U8 *note=NULL)
{//Write every changed directory once, deepest first, then the head.
//With a label, also take a snapshot.
  CGsDirty *d,*best,*pd;
  CGsPtr p,new_root;
  U8 sum[32],*parent,*name;
  I64 i;
  Bool ok=!v->failed;
  MemCpy(&new_root,&v->root,sizeof(CGsPtr));
  while (ok && v->dirty) {
    best=v->dirty;
    for (d=v->dirty;d;d=d->next)
      if (GsDepth(d->path)>GsDepth(best->path))
	best=d;
    d=best;
    GsHash(GS_TREE,d->e,d->n*128,sum);
    if (!*d->path) {
      if (MemCmp(sum,v->root.hash,32))
	ok=GsAppend(v,GS_TREE,d->e,d->n*128,sum,&new_root);
    } else {
      GsParent(d->path,&parent,&name);
      if (!(pd=GsDirtyGet(v,parent,FALSE)) || (i=GsEntIdx(pd,name))<0)
	ok=FALSE;
      else if (pd->e[i].addr>=v->blocks || MemCmp(pd->e[i].hash,sum,32)) {
	if (ok=GsAppend(v,GS_TREE,d->e,d->n*128,sum,&p)) {
	  pd->e[i].addr=p.addr;
	  pd->e[i].size=p.size;
	  MemCpy(pd->e[i].hash,sum,32);
	  pd->e[i].datetime=Now;
	}
      }
      Free(parent);
      Free(name);
    }
    if (ok)
      GsDirtyFree(v,d);
  }
  if (!ok) {
    GsBatchUndo(v);
    return FALSE;
  }
  if (!label && !MemCmp(new_root.hash,v->root.hash,32))
    return TRUE;	//Nothing changed, nothing written
  MemCpy(&v->root,&new_root,sizeof(CGsPtr));
  if (label)
    ok=GsCommitAppend(v,label,FALSE,note);
  else if (v->policy&GS_POLICY_EVERY_WRITE)
    ok=GsCommitAppend(v,"",TRUE);
  if (!ok) {
    GsBatchUndo(v);
    return FALSE;
  }
  GsHeadWrite(v);
  GsBatchSave(v);
  return TRUE;
}

U0 GsBeginU(CGsVol *v)
{//Start a batch: see the note above.
  if (!v->batch++)
    GsBatchSave(v);
}

public U0 GsBegin(CGsVol *v)
{//See GsBeginU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  GsBeginU(v);
  GsUnlock(v,lock_);
}

Bool GsEndU(CGsVol *v)
{//End a batch. The outermost GsEnd() writes it; FALSE means it was undone.
  if (v->batch>0 && --v->batch)
    return TRUE;
  return GsFlush(v);
}

public Bool GsEnd(CGsVol *v)
{//See GsEndU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  Bool res_=GsEndU(v);
  GsUnlock(v,lock_);
  return res_;
}

Bool GsDone(CGsVol *v,Bool ok)
{//End an operation's own batch. A failed batch-of-one is undone entirely.
  if (!ok && v->batch==1)
    v->failed=TRUE;
  return GsEnd(v) && ok;
}

Bool GsSync(CGsVol *v)
{//Write what is pending without ending the batch.
  if (v->batch)
    return GsFlush(v);
  return TRUE;
}

Bool GsBlobWriteU(CGsVol *v,U8 *path,U8 *buf,I64 size,I64 attr=0,CDate cdt=0)
{//Store bytes exactly as given under path.
  CGsEntry e,old;
  CGsPtr p;
  Bool ok;
  MemSet(&e,0,sizeof(CGsEntry));
  e.attr=(attr&~RS_ATTR_DIR)|RS_ATTR_CONTIGUOUS;
  Sha256(buf,size,e.hash);
  if (GsFind(v,path,&old)) {
    if (old.attr&RS_ATTR_DIR) {//Never a file in place of a directory and all in it
      "GlassSea: %s is a directory\n",path;
      return FALSE;
    }
    if (old.size==size && !MemCmp(old.hash,e.hash,32))
      return TRUE;	//Same contents already there: nothing to do.
  }
  GsBegin(v);
  if (ok=GsAppend(v,GS_BLOB,buf,size,e.hash,&p)) {
    e.addr=p.addr;
    e.size=size;
    if (cdt)
      e.datetime=cdt;
    else
      e.datetime=Now;
    ok=GsApply(v,path,&e);
  }
  return GsDone(v,ok);
}

public Bool GsBlobWrite(CGsVol *v,U8 *path,U8 *buf,I64 size,I64 attr=0,CDate cdt=0)
{//See GsBlobWriteU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  Bool res_=GsBlobWriteU(v,path,buf,size,attr,cdt);
  GsUnlock(v,lock_);
  return res_;
}

public Bool GsFileWrite(CGsVol *v,U8 *path,U8 *buf,I64 size)
{//Write a whole file. Files named *.Z are compressed, as TempleOS does.
  CArcCompress *arc;
  Bool res;
  if (!IsDotZ(path))
    return GsBlobWrite(v,path,buf,size);
  arc=CompressBuf(buf,size);
  res=GsBlobWrite(v,path,arc,arc->compressed_size,RS_ATTR_COMPRESSED);
  Free(arc);
  return res;
}

Bool GsDelU(CGsVol *v,U8 *path,Bool quiet=FALSE)
{//Remove a file or a whole directory.
  Bool ok;
  if (!v->writable)
    ok=FALSE;
  else {
    GsBegin(v);
    v->del_pending=TRUE;	//Until the batch this is part of has been written
    ok=GsDone(v,GsApply(v,path,NULL));
  }
  if (!ok && !quiet)
    "GlassSea: can't delete %s\n",path;
  return ok;
}

public Bool GsDel(CGsVol *v,U8 *path,Bool quiet=FALSE)
{//See GsDelU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  Bool res_=GsDelU(v,path,quiet);
  GsUnlock(v,lock_);
  return res_;
}

Bool GsMkDirU(CGsVol *v,U8 *path)
{//Make an empty directory (and any missing parents).
  CGsEntry e;
  U8 *norm;
  Bool ok;
  if (GsFind(v,path,&e))
    return (e.attr&RS_ATTR_DIR)!=0;
  if (!v->writable)
    return FALSE;
  norm=GsNorm(path);
  GsBegin(v);
  ok=GsDone(v,GsDirtyGet(v,norm,TRUE)!=NULL);
  Free(norm);
  return ok;
}

public Bool GsMkDir(CGsVol *v,U8 *path)
{//See GsMkDirU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  Bool res_=GsMkDirU(v,path);
  GsUnlock(v,lock_);
  return res_;
}

Bool GsSnapU(CGsVol *v,U8 *name,U8 *note=NULL)
{//Take a named snapshot of the current files, pending ones included. The
//note is a line or two (up to 255 characters) on what the snapshot is for;
//GsLog() and GsBrowse() show it.
  if (!v->writable)
    return FALSE;
  if (!v->batch)
    GsBatchSave(v);
  return GsFlush(v,name,note);
}

public Bool GsSnap(CGsVol *v,U8 *name,U8 *note=NULL)
{//See GsSnapU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  Bool res_=GsSnapU(v,name,note);
  GsUnlock(v,lock_);
  return res_;
}

U0 GsPolicySetU(CGsVol *v,I64 policy)
{//When snapshots are taken unasked: 0=never, GS_POLICY_EVERY_WRITE=after
//every write, GS_POLICY_ON_BOOT=after each successful boot from this volume.
  if (v->writable && GsSync(v)) {
    v->policy=policy;
    v->rec_need=TRUE;
    GsHeadWrite(v);
    GsBatchSave(v);
  }
}

public U0 GsPolicySet(CGsVol *v,I64 policy)
{//See GsPolicySetU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  GsPolicySetU(v,policy);
  GsUnlock(v,lock_);
}

extern Bool GsSnapDirRoot(CGsVol *v,U8 *name,CGsPtr *root);

Bool GsResolveU(CGsVol *v,U8 *ref,CGsPtr *root,Bool quiet=FALSE)
{//ref is "head", a snapshot name, "~N" for the Nth snapshot back, or the
//name of a snapshot's directory under /.snap.
  CGsPtr p;
  CGsCommit *c;
  I64 i=0,want=-1;
  Bool found=FALSE;
  if (!ref || !StrCmp(ref,"head")) {
    MemCpy(root,&v->root,sizeof(CGsPtr));
    return TRUE;
  }
  if (*ref=='~')
    want=Str2I64(ref+1);
  MemCpy(&p,&v->commit,sizeof(CGsPtr));
  while (p.addr && !found) {
    if (!(c=GsLoad(v,&p,GS_COMMIT)))
      return FALSE;
    if (i==want || (want<0 && !StrCmp(c->name,ref))) {
      MemCpy(root,&c->root,sizeof(CGsPtr));
      found=TRUE;
    }
    MemCpy(&p,&c->parent,sizeof(CGsPtr));
    Free(c);
    i++;
  }
  if (!found)
    found=GsSnapDirRoot(v,ref,root);	//The name its directory has under /.snap
  if (!found && !quiet)
    "GlassSea: no snapshot matches '%s'\n",ref;
  return found;
}

public Bool GsResolve(CGsVol *v,U8 *ref,CGsPtr *root,Bool quiet=FALSE)
{//See GsResolveU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  Bool res_=GsResolveU(v,ref,root,quiet);
  GsUnlock(v,lock_);
  return res_;
}

//**************** Snapshots as directories ****************
//Every snapshot can be read as a directory under /.snap, so that Dir, Ed,
//Copy, #include and Diff work on old versions:
//
//  Dir("C:/.snap");  Ed("C:/.snap/installed/Kernel/KMain.HC.Z");
//
//A snapshot's directory is named after it, with anything that cannot be in
//a file name turned into '_'. Where that name is taken by a newer snapshot,
//or there is no name, "~" and the first digits of the snapshot's hash are
//added. A path may also use any reference GsResolve() takes, such as "~1".
///.snap itself is not listed in the root, so nothing that walks the whole
//drive wanders into history. Nothing under it can be written.

#define GS_SNAP_DIR	".snap"
#define GS_SNAP_CLUS	1	//Its "cluster": block 1 is a head slot, never a directory

CGsEntry *GsSnapListU(CGsVol *v,I64 *_n)
{//One directory entry per snapshot, newest first.
  CGsPtr p;
  CGsCommit *c;
  CGsEntry *res=NULL,*e;
  U8 hex[65],*src;
  I64 i,j,n=0,max=0,digits;
  Bool taken;
  MemCpy(&p,&v->commit,sizeof(CGsPtr));
  while (p.addr && (c=GsLoad(v,&p,GS_COMMIT))) {
    if (n==max) {
      max=2*max+16;
      e=CAlloc(max*sizeof(CGsEntry));
      if (res) {
	MemCpy(e,res,n*sizeof(CGsEntry));
	Free(res);
      }
      res=e;
    }
    e=&res[n];
    e->attr=RS_ATTR_DIR|RS_ATTR_CONTIGUOUS;
    e->addr=c->root.addr;
    e->size=c->root.size;
    e->datetime=c->datetime;
    MemCpy(e->hash,c->root.hash,32);
    src=c->name;
    for (i=0;i<28 && src[i];i++)
      if ('0'<=src[i]<='9' || 'A'<=src[i]<='Z' || 'a'<=src[i]<='z' ||
	    src[i]=='-' || src[i]=='.' && i)
	e->name[i]=src[i];
      else
	e->name[i]='_';
    e->name[i]=0;
    Sha256Hex(p.hash,hex);
    digits=0;
    do {
      taken=!*e->name;
      for (j=0;j<n && !taken;j++)
	taken=!StrCmp(res[j].name,e->name);
      if (taken) {//Add (more of) the hash until the name is free
	digits+=4;
	if (!i && digits==4) {
	  StrCpy(e->name,"snap");
	  i=4;
	}
	e->name[i]='~';
	MemCpy(e->name+i+1,hex,digits);
	e->name[i+1+digits]=0;
      }
    } while (taken && digits<8);
    MemCpy(&p,&c->parent,sizeof(CGsPtr));
    Free(c);
    n++;
  }
  *_n=n;
  return res;
}

public CGsEntry *GsSnapList(CGsVol *v,I64 *_n)
{//See GsSnapListU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  CGsEntry *res_=GsSnapListU(v,_n);
  GsUnlock(v,lock_);
  return res_;
}

Bool GsSnapDirRoot(CGsVol *v,U8 *name,CGsPtr *root)
{//The root of the snapshot whose directory under /.snap has this name.
  CGsEntry *e;
  I64 i,n;
  Bool res=FALSE;
  if (e=GsSnapList(v,&n)) {
    for (i=0;i<n && !res;i++)
      if (!StrCmp(e[i].name,name)) {
	GsEntryPtr(&e[i],root);
	res=TRUE;
      }
    Free(e);
  }
  return res;
}

Bool GsSnapRootU(CGsVol *v,U8 *name,CGsPtr *root,CGsEntry *_e=NULL)
{//The root directory of the snapshot whose directory under /.snap is name.
  CGsEntry *e,tmp;
  I64 i,n;
  Bool res=FALSE;
  MemSet(&tmp,0,sizeof(CGsEntry));
  if (e=GsSnapList(v,&n)) {
    for (i=0;i<n && !res;i++)
      if (!StrCmp(e[i].name,name)) {
	MemCpy(&tmp,&e[i],sizeof(CGsEntry));
	res=TRUE;
      }
    Free(e);
  }
  if (res)
    GsEntryPtr(&tmp,root);
  else if (StrCmp(name,"head") && StrLen(name)<38 &&
	(res=GsResolve(v,name,root,TRUE))) {
    tmp.attr=RS_ATTR_DIR|RS_ATTR_CONTIGUOUS;
    StrCpy(tmp.name,name);
    tmp.addr=root->addr;
    tmp.size=root->size;
    MemCpy(tmp.hash,root->hash,32);
  }
  if (res && _e)
    MemCpy(_e,&tmp,sizeof(CGsEntry));
  return res;
}

public Bool GsSnapRoot(CGsVol *v,U8 *name,CGsPtr *root,CGsEntry *_e=NULL)
{//See GsSnapRootU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  Bool res_=GsSnapRootU(v,name,root,_e);
  GsUnlock(v,lock_);
  return res_;
}

public U8 *GsSnapPath(U8 *path)
{//If path is /.snap or below it, the part after ".snap"; else NULL.
  while (*path=='/')
    path++;
  if (StrNCmp(path,GS_SNAP_DIR,5) || path[5] && path[5]!='/')
    return NULL;
  return path+5;
}

Bool GsLookupU(CGsVol *v,U8 *path,CGsEntry *res)
{//GsFind() that also understands paths under /.snap.
  U8 name[64],*rest=GsSnapPath(path);
  CGsPtr root;
  I64 i=0;
  if (!rest)
    return GsFind(v,path,res);
  while (*rest=='/')
    rest++;
  if (!*rest) {//The .snap directory itself
    MemSet(res,0,sizeof(CGsEntry));
    res->attr=RS_ATTR_DIR|RS_ATTR_CONTIGUOUS;
    StrCpy(res->name,GS_SNAP_DIR);
    res->addr=GS_SNAP_CLUS;
    return TRUE;
  }
  while (*rest && *rest!='/' && i<63)
    name[i++]=*rest++;
  name[i]=0;
  if (!GsSnapRoot(v,name,&root,res))
    return FALSE;
  while (*rest=='/')
    rest++;
  if (!*rest)
    return TRUE;
  return GsFindFrom(v,&root,rest,res);
}

public Bool GsLookup(CGsVol *v,U8 *path,CGsEntry *res)
{//See GsLookupU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  Bool res_=GsLookupU(v,path,res);
  GsUnlock(v,lock_);
  return res_;
}

Bool GsRollbackU(CGsVol *v,U8 *ref)
{//Make a snapshot's files current again. The state being left is
//snapshotted first, so a rollback can itself be rolled back.
  CGsPtr target;
  CGsCommit *c;
  Bool saved=FALSE;
  if (!v->writable || !GsSync(v) || !GsResolve(v,ref,&target))
    return FALSE;
  if (!MemCmp(target.hash,v->root.hash,32))
    return TRUE;
  GsBatchSave(v);
  if (v->commit.addr && (c=GsLoad(v,&v->commit,GS_COMMIT))) {
    saved=!MemCmp(c->root.hash,v->root.hash,32);
    Free(c);
  }
  if (!saved && !GsCommitAppend(v,"before rollback",TRUE)) {
    GsBatchUndo(v);
    return FALSE;
  }
  MemCpy(&v->root,&target,sizeof(CGsPtr));
  v->rec_need=TRUE;
  GsHeadWrite(v);
  GsBatchSave(v);
  return TRUE;
}

public Bool GsRollback(CGsVol *v,U8 *ref)
{//See GsRollbackU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  Bool res_=GsRollbackU(v,ref);
  GsUnlock(v,lock_);
  return res_;
}

Bool GsRestoreU(CGsVol *v,U8 *path,U8 *ref)
{//Bring one file back as it was in a snapshot. The rest stays as it is.
  CGsPtr at,p;
  CGsEntry e;
  U8 *buf;
  Bool ok;
  if (!v->writable || !GsSync(v) || !GsResolve(v,ref,&at))
    return FALSE;
  ok=GsFindFrom(v,&at,path,&e) && *e.name && !(e.attr&RS_ATTR_DIR);
  if (!ok) {
    "GlassSea: no file %s in '%s'\n",path,ref;
    return FALSE;
  }
  GsEntryPtr(&e,&p);
  if (!(buf=GsLoad(v,&p,GS_BLOB)))
    return FALSE;
  ok=GsBlobWrite(v,path,buf,e.size,e.attr,e.datetime);
  Free(buf);
  return ok;
}

public Bool GsRestore(CGsVol *v,U8 *path,U8 *ref)
{//See GsRestoreU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  Bool res_=GsRestoreU(v,path,ref);
  GsUnlock(v,lock_);
  return res_;
}

Bool GsRootSetU(CGsVol *v,CGsPtr *root)
{//Make a root directory current, as GsRollback() does, given its pointer.
  if (!v->writable || !GsSync(v))
    return FALSE;
  GsBatchSave(v);
  MemCpy(&v->root,root,sizeof(CGsPtr));
  v->rec_need=TRUE;
  GsHeadWrite(v);
  GsBatchSave(v);
  return TRUE;
}

public Bool GsRootSet(CGsVol *v,CGsPtr *root)
{//See GsRootSetU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  Bool res_=GsRootSetU(v,root);
  GsUnlock(v,lock_);
  return res_;
}

//**************** Reclaiming space ****************
//Nothing is ever freed in place. GsCompact() copies what can still be
//reached to the free end of the log, then lets go of the old copies with a
//single head write. Hashes do not change, because they never covered
//addresses; only the addresses inside trees and commits do. If it fails
//part way, nothing has been published and the volume is as it was.
//
//Copying everything at once needs as much free space as there is live
//data. When there is less, the log is cleaned in parts, oldest first: one
//pass moves the live objects out of a stretch at the start of the log,
//writes anew the directories and snapshots that point at them, leaves
//everything else where it is, and moves the start of the log past the
//stretch. Each pass is one head write, as safe as the whole.

class CGsMemo
{//Old address -> new address of every object dealt with so far (the same
//address, for one that stays where it is). A hash table.
  I64	n,cap,*old,*neu,
	first,	//Address of the first copy
	r_start,r_wrap,r_len;	//The stretch to clear: r_len blocks from r_start
  Bool	ok;
};

I64 GsMemoSlot(CGsMemo *m,I64 old)
{
  I64 i=(old*0x9E3779B1>>7)&(m->cap-1);
  while (m->old[i] && m->old[i]!=old)
    i=(i+1)&(m->cap-1);
  return i;
}

I64 GsMemoGet(CGsMemo *m,I64 old)
{
  I64 i;
  if (!m->cap)
    return -1;
  i=GsMemoSlot(m,old);
  if (m->old[i])
    return m->neu[i];
  return -1;
}

U0 GsMemoPut(CGsMemo *m,I64 old,I64 neu)
{
  I64 *a=m->old,*b=m->neu,i,j,cap=m->cap;
  if (m->n*2>=m->cap) {
    m->cap=m->cap*2;
    if (!m->cap)
      m->cap=256;
    m->old=CAlloc(m->cap*8);
    m->neu=CAlloc(m->cap*8);
    for (i=0;i<cap;i++)
      if (a[i]) {
	j=GsMemoSlot(m,a[i]);
	m->old[j]=a[i];
	m->neu[j]=b[i];
      }
    Free(a);
    Free(b);
  }
  i=GsMemoSlot(m,old);
  if (!m->old[i])
    m->n++;
  m->old[i]=old;
  m->neu[i]=neu;
}

Bool GsCpIn(CGsMemo *m,I64 addr)
{//Is the object at addr in the stretch being cleared?
  if (addr>=m->r_start)
    return addr-m->r_start<m->r_len;
  return m->r_wrap-m->r_start+addr-16<m->r_len;
}

I64 GsCpPut(CGsVol *v,CGsMemo *m,I64 type,U8 *payload,CGsPtr *p)
{//Append a copy of the object p points to; returns its new address.
  CGsPtr q;
  if (!GsAppend(v,type,payload,p->size,p->hash,&q)) {
    m->ok=FALSE;
    return 0;
  }
  if (m->first<0)
    m->first=q.addr;
  GsMemoPut(m,p->addr,q.addr);
  return q.addr;
}

I64 GsCpBlob(CGsVol *v,CGsMemo *m,CGsPtr *p)
{
  U8 *buf;
  I64 res=GsMemoGet(m,p->addr);
  if (res<0) {
    if (!GsCpIn(m,p->addr)) {//Stays where it is
      GsMemoPut(m,p->addr,p->addr);
      return p->addr;
    }
    res=0;
    if (buf=GsLoad(v,p,GS_BLOB)) {
      res=GsCpPut(v,m,GS_BLOB,buf,p);
      Free(buf);
    } else
      m->ok=FALSE;
  }
  return res;
}

I64 GsCpTree(CGsVol *v,CGsMemo *m,CGsPtr *p)
{//Children first, so that a copy can carry their new addresses. A
//directory is written anew if it is in the stretch being cleared or if
//anything below it has moved.
  CGsEntry *e;
  CGsPtr q;
  I64 i,addr,res=GsMemoGet(m,p->addr);
  Bool moved=GsCpIn(m,p->addr);
  if (res>=0)
    return res;
  if (!(e=GsLoad(v,p,GS_TREE))) {
    m->ok=FALSE;
    return 0;
  }
  for (i=0;i<p->size/128 && m->ok;i++) {
    GsEntryPtr(&e[i],&q);
    if (e[i].attr&RS_ATTR_DIR)
      addr=GsCpTree(v,m,&q);
    else
      addr=GsCpBlob(v,m,&q);
    if (addr!=e[i].addr)
      moved=TRUE;
    e[i].addr=addr;
  }
  res=0;
  if (m->ok) {
    if (moved)
      res=GsCpPut(v,m,GS_TREE,e,p);
    else {
      res=p->addr;
      GsMemoPut(m,res,res);
    }
  }
  Free(e);
  return res;
}

I64 GsLogCut(CGsVol *v,I64 want,I64 *_next)
{//Walk the log from its start, object by object, until at least want
//blocks have been passed or it ends. Returns the blocks passed and where
//that leaves off; -1 if the log cannot be followed.
  CGsHdr *hdr=MAlloc(512);
  U8 sum[32];
  I64 addr=v->start,n,acc=0,guard=0;
  while (acc<want && addr!=v->tail && acc>=0) {
    if (v->wrap && addr==v->wrap)
      addr=16;
    else {
      GsBlkRead(v,hdr,addr,1);
      Sha256(hdr,64,sum);
      if (MemCmp(hdr->magic,"GSOBJECT",8) || MemCmp(sum,hdr->hdr_check,32) ||
	    guard++>v->blocks)
	acc=-1;
      else {
	n=1+(hdr->size+511)>>9;
	addr+=n;
	acc+=n;
      }
    }
  }
  if (v->wrap && addr==v->wrap && addr!=v->tail)
    addr=16;
  Free(hdr);
  *_next=addr;
  return acc;
}

public I64 GsLive(CGsVol *v)
{//Blocks in the log, live or not.
  return GsUsed(v);
}

//**************** Checking a volume ****************

#define GS_CK_SEEN	0x80	//In the map: a pointer has led here
#define GS_CK_SHOWN	20	//Problems printed before only counting them

I64 gs_ck_errs,		//Problems found by the last GsCheck()
    gs_ck_seen,		//Objects that something points to
    gs_ck_cnt[4];	//[0] objects, then per type: files, directories, snapshots

U0 GsCkErr(U8 *msg)
{//Report a problem. msg is freed.
  if (gs_ck_errs<GS_CK_SHOWN)
    "$$RED$$ERROR:$$FG$$ %s\n",msg;
  else if (gs_ck_errs==GS_CK_SHOWN)
    "(more problems, not listed)\n";
  gs_ck_errs++;
  Free(msg);
}

Bool GsCkPtr(CGsVol *v,U8 *map,CGsPtr *p,I64 type,U8 *what,Bool *_first)
{//Does p lead to an object of this type with the size and hash p says?
//*_first: nothing led here before.
  CGsHdr *hdr;
  Bool res=FALSE;
  *_first=FALSE;
  if (!(0<p->addr<v->blocks)) {
    GsCkErr(MStrPrint("%s: pointer to block %d, which is outside the volume",
	  what,p->addr));
    return FALSE;
  }
  if (map[p->addr]&GS_CK_SEEN)
    return TRUE;
  *_first=TRUE;
  gs_ck_seen++;
  if (map[p->addr]==type) {
    hdr=MAlloc(512);
    GsBlkRead(v,hdr,p->addr,1);
    res=hdr->size==p->size && !MemCmp(hdr->hash,p->hash,32);
    Free(hdr);
  }
  map[p->addr]|=GS_CK_SEEN;
  if (!res)
    GsCkErr(MStrPrint("%s: pointer to block %d does not match an object",
	  what,p->addr));
  return res;
}

U0 GsCkTree(CGsVol *v,U8 *map,CGsPtr *p,U8 *what)
{//Follow every pointer below a directory. what is its path, for messages.
  CGsEntry *e;
  CGsPtr q;
  U8 *sub;
  I64 i,n=p->size/128,blks=(p->size+511)>>9;
  Bool first,sorted=TRUE;
  if (!GsCkPtr(v,map,p,GS_TREE,what,&first) || !first || !n)
    return;
  e=MAlloc(blks<<9);
  GsBlkRead(v,e,p->addr+1,blks);
  for (i=1;i<n;i++)
    if (StrCmp(e[i-1].name,e[i].name)>=0)
      sorted=FALSE;
  if (!sorted)
    GsCkErr(MStrPrint("%s: entries are not sorted and unique",what));
  for (i=0;i<n;i++) {
    GsEntryPtr(&e[i],&q);
    if (e[i].attr&RS_ATTR_DIR) {
      sub=MStrPrint("%s%s/",what,e[i].name);
      GsCkTree(v,map,&q,sub);
    } else {
      sub=MStrPrint("%s%s",what,e[i].name);
      GsCkPtr(v,map,&q,GS_BLOB,sub,&first);
    }
    Free(sub);
  }
  Free(e);
}

I64 GsCheckU(CGsVol *v)
{//Verify a whole volume, as "glasssea.py check" does on the host. First
//walk the log from object to object and check every header and every
//content hash. Then follow every pointer from the current files and from
//every snapshot, and check that it lands on the object it describes.
//Returns the number of problems; 0 means the volume is healthy.
  CGsHdr *hdr=MAlloc(512);
  CGsCommit *c=MAlloc(512);
  CGsPtr root,p;
  U8 *map,*buf,sum[32];
  I64 addr,tail,wrap,blks,done=0,used=0,recs=0,lost=0;
  Bool stop=FALSE,first,is_rec;
  GsSync(v);
  map=CAlloc(v->blocks);
  MemCpy(&root,&v->root,sizeof(CGsPtr));	//The volume as it is now; what is
  MemCpy(&p,&v->commit,sizeof(CGsPtr));	//written while this runs is not checked
  addr=v->start;
  tail=v->tail;
  wrap=v->wrap;
  gs_ck_errs=0;
  gs_ck_seen=0;
  MemSet(gs_ck_cnt,0,4*sizeof(I64));
  "Checking %d KB ",GsLive(v)>>1;
  while (addr!=tail && !stop) {
    if (wrap && addr==wrap)	//The log may go round the end once
      addr=16;
    else if (addr>=v->blocks || gs_ck_cnt[0]>v->blocks) {
      GsCkErr(StrNew("the log does not lead from its start to its end"));
      stop=TRUE;
    } else {
      GsBlkRead(v,hdr,addr,1);
      Sha256(hdr,64,sum);
      if (MemCmp(hdr->magic,"GSOBJECT",8) || MemCmp(sum,hdr->hdr_check,32)) {
	GsCkErr(MStrPrint("block %d: not a valid object header",addr));
	stop=TRUE;
      } else {
	blks=(hdr->size+511)>>9;
	is_rec=FALSE;
	if (!(GS_BLOB<=hdr->type<=GS_COMMIT) ||
	      hdr->type==GS_TREE && hdr->size&127 ||
	      hdr->type==GS_COMMIT && hdr->size!=512)
	  GsCkErr(MStrPrint("block %d: bad type or size",addr));
	else if (addr+1+blks>v->blocks)
	  GsCkErr(MStrPrint("block %d: contents do not match their hash",addr));
	else {
	  buf=MAlloc((blks<<9)+1);
	  if (blks)
	    GsBlkRead(v,buf,addr+1,blks);
	  GsHash(hdr->type,buf,hdr->size,sum);
	  if (hdr->type==GS_COMMIT) {
	    MemCpy(c,buf,512);
	    if (c->flags&GS_COMMIT_HEAD)
	      is_rec=TRUE;	//A head record: nothing points at those
	  }
	  Free(buf);
	  if (MemCmp(sum,hdr->hash,32))
	    GsCkErr(MStrPrint("block %d: contents do not match their hash",addr));
	}
	if (is_rec)
	  recs++;
	else
	  gs_ck_cnt[0]++;
	if (!is_rec && GS_BLOB<=hdr->type<=GS_COMMIT) {
	  map[addr]=hdr->type;
	  gs_ck_cnt[hdr->type]++;
	}
	addr+=1+blks;
	used+=1+blks;
	if (used>>13>done) {//A dot for every 4 MB
	  done=used>>13;
	  '.';
	}
      }
    }
  }
  '\n';
  GsCkTree(v,map,&root,"/");
  stop=FALSE;
  while (p.addr && !stop) {//The snapshots, newest first
    if (!GsCkPtr(v,map,&p,GS_COMMIT,"snapshot",&first) || !first)
      stop=TRUE;
    else {
      GsBlkRead(v,c,p.addr+1,1);
      GsCkTree(v,map,&c->root,"snapshot root /");
      MemCpy(&p,&c->parent,sizeof(CGsPtr));	//Address 0: older history was dropped
    }
  }
  "%d objects (%d files, %d directories, %d snapshots), %d unreachable\n",
	gs_ck_cnt[0],gs_ck_cnt[GS_BLOB],gs_ck_cnt[GS_TREE],gs_ck_cnt[GS_COMMIT],
	gs_ck_cnt[0]-gs_ck_seen;
  if (recs)
    "%d head record(s)\n",recs;
  GsBlkRead(v,hdr,1,1);	//The three copies of the head
  if (!GsHeadOk(hdr))
    lost|=1;
  GsBlkRead(v,hdr,2,1);
  if (!GsHeadOk(hdr))
    lost|=2;
  GsBlkRead(v,hdr,GS_SPARE,1);
  if (!GsHeadOk(hdr))
    lost|=4;
//No spare alone: written before there was one. No B: just formatted.
  if (lost && lost!=4 && v->seq>1) {
    "Head copies that cannot be read:";
    if (lost&1)
      " A";
    if (lost&2)
      " B";
    if (lost&4)
      " spare";
    " (the next writes replace them)\n";
  }
  if (gs_ck_errs)
    "$$RED$$%d problem(s) found$$FG$$\n",gs_ck_errs;
  else
    "The volume is healthy.\n";
  Free(map);
  Free(hdr);
  Free(c);
  return gs_ck_errs;
}

public I64 GsCheck(CGsVol *v)
{//See GsCheckU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  I64 res_=GsCheckU(v);
  GsUnlock(v,lock_);
  return res_;
}

Bool GsCpPass(CGsVol *v,I64 keep,CGsPtr *trees,I64 tree_cnt,
	CGsPtr *blobs,I64 blob_cnt,I64 len,I64 next,Bool whole)
{//One pass: clear the first len blocks of the log, which end at next.
//whole: that is all of it. FALSE if there is not the space, and then
//nothing has changed.
  CGsMemo m;
  CGsCommit **cs,*c;
  CGsPtr p,*ps,*xt,*xb,new_root,new_commit;
  I64 i,n=0,addr,prev=0,old_tail=v->tail,old_wrap=v->wrap;
  MemSet(&m,0,sizeof(CGsMemo));
  m.first=-1;
  m.ok=TRUE;
  m.r_start=v->start;
  m.r_wrap=v->wrap;
  m.r_len=len;
  xt=MAlloc((tree_cnt+1)*sizeof(CGsPtr));	//Only a pass that succeeds
  xb=MAlloc((blob_cnt+1)*sizeof(CGsPtr));	//may change the caller's
  MemCpy(xt,trees,tree_cnt*sizeof(CGsPtr));
  MemCpy(xb,blobs,blob_cnt*sizeof(CGsPtr));

  MemCpy(&p,&v->commit,sizeof(CGsPtr));	//Count the snapshots to keep
  while (p.addr && n!=keep && (c=GsLoad(v,&p,GS_COMMIT))) {
    n++;
    MemCpy(&p,&c->parent,sizeof(CGsPtr));
    Free(c);
  }
  cs=CAlloc((n+1)*sizeof(U8 *));
  ps=CAlloc((n+1)*sizeof(CGsPtr));
  MemCpy(&p,&v->commit,sizeof(CGsPtr));
  for (i=0;i<n;i++) {//Newest first
    MemCpy(&ps[i],&p,sizeof(CGsPtr));
    cs[i]=GsLoad(v,&p,GS_COMMIT);
    MemCpy(&p,&cs[i]->parent,sizeof(CGsPtr));
  }

  v->spend++;
  GsHeadRec(v,GS_COMMIT_PASS);
  MemCpy(&new_root,&v->root,sizeof(CGsPtr));
  new_root.addr=GsCpTree(v,&m,&v->root);
  for (i=n-1;i>=0 && m.ok;i--) {//Oldest kept first
    addr=GsCpTree(v,&m,&cs[i]->root);
//prev is 0 for the oldest: its parent's hash stays, so its own hash
//does, but history ends here.
    if (m.ok) {
      if (addr!=cs[i]->root.addr || prev!=cs[i]->parent.addr ||
	    GsCpIn(&m,ps[i].addr)) {
	cs[i]->root.addr=addr;
	cs[i]->parent.addr=prev;
	prev=GsCpPut(v,&m,GS_COMMIT,cs[i],&ps[i]);
      } else
	prev=ps[i].addr;	//Nothing about it has changed
    }
  }
  for (i=0;i<tree_cnt && m.ok;i++)
    if (xt[i].addr) {
      addr=GsCpTree(v,&m,&xt[i]);
      xt[i].addr=addr;
    }
  for (i=0;i<blob_cnt && m.ok;i++)
    if (xb[i].addr) {
      addr=GsCpBlob(v,&m,&xb[i]);
      xb[i].addr=addr;
    }
  v->spend--;
  MemSet(&new_commit,0,sizeof(CGsPtr));
  if (n) {
    MemCpy(&new_commit,&v->commit,sizeof(CGsPtr));
    new_commit.addr=prev;
  }
  for (i=0;i<n;i++)
    Free(cs[i]);
  Free(cs);
  Free(ps);
  Free(m.old);
  Free(m.neu);
  if (m.ok) {
    MemCpy(trees,xt,tree_cnt*sizeof(CGsPtr));
    MemCpy(blobs,xb,blob_cnt*sizeof(CGsPtr));
    MemCpy(&v->root,&new_root,sizeof(CGsPtr));
    MemCpy(&v->commit,&new_commit,sizeof(CGsPtr));
    if (whole && m.first>=0)
      v->start=m.first;	//Everything was copied: the log is the copies
    else
      v->start=next;
    if (v->start<=v->tail)
      v->wrap=0;	//What is left does not go round the end
    v->rec_need=TRUE;
    GsHeadWrite(v);
    GsBatchSave(v);
  } else {
    if (v->tail!=old_tail)
      v->seq++;	//As in GsBatchUndo()
    v->tail=old_tail;
    v->wrap=old_wrap;
  }
  Free(xt);
  Free(xb);
  return m.ok;
}

Bool GsCompactU(CGsVol *v,I64 keep=-1,CGsPtr *trees=NULL,I64 tree_cnt=0,
	CGsPtr *blobs=NULL,I64 blob_cnt=0,I64 *_left=NULL)
{//Reclaim space. keep=N forgets all but the newest N snapshots (-1 keeps
//them all). trees and blobs are further things to keep that nothing in the
//volume points to; their addresses are updated in place.
//Everything is copied at once if there is room, else the log is cleaned
//in parts. With _left, one part is done per call: start with *_left=0 and
//call again while it comes back above 0. (A caller that keeps addresses
//elsewhere, as a boot volume does, must update them after each part.)
  I64 left=0,len,want,acc,last,next;
  Bool ok,quiet;
  if (!v->writable || !GsSync(v))
    return FALSE;
  if (_left)
    left=*_left;
  if (left<=0)
    left=GsUsed(v);
  do {
    len=GsUsed(v);
    want=MinI64(left,len);
    ok=FALSE;
    last=0;
    while (!ok && want>0) {
      acc=GsLogCut(v,want,&next);
      if (acc<0) {
	"GlassSea: the log cannot be followed; see GsCheck()\n";
	return FALSE;
      }
      if (acc==last)	//Asking for less made no difference: one object is in the way
	want=0;
      else {
	quiet=Silent;	//A pass that does not fit says "volume full"
	ok=GsCpPass(v,keep,trees,tree_cnt,blobs,blob_cnt,acc,next,acc>=len);
	Silent(quiet);
	last=acc;
	if (!ok)
	  want=acc/2;
      }
    }
    if (!ok) {
      "GlassSea: not enough free space to compact (%d KB free).\n"
	    "Moving the oldest part of the log needs more than that: delete\n"
	    "files, or keep fewer snapshots, and try again.\n",GsFree(v)>>1;
      if (_left)
	*_left=left;
      return FALSE;
    }
    left-=acc;
  } while (left>0 && !_left);
  if (_left)
    *_left=left;
  return TRUE;
}

public Bool GsCompact(CGsVol *v,I64 keep=-1,CGsPtr *trees=NULL,I64 tree_cnt=0,
	CGsPtr *blobs=NULL,I64 blob_cnt=0,I64 *_left=NULL)
{//See GsCompactU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  Bool res_=GsCompactU(v,keep,trees,tree_cnt,blobs,blob_cnt,_left);
  GsUnlock(v,lock_);
  return res_;
}

U8 *gs_diff_out=NULL;	//If set, GsDiff appends here instead of printing.
I64 gs_diff_room=-1,	//Characters gs_diff_out may still take; -1: no limit
    gs_diff_cut=0;	//Lines left out because it was full

U0 (*gs_diff_fp)(U8 *kind,U8 *prefix,CGsEntry *e,U8 *slash);	//If set, called for
gs_diff_fp=NULL;		//each difference; nothing is printed or appended

U0 GsDiffLine(U8 *kind,U8 *prefix,CGsEntry *e)
{
  U8 *slash="";
  I64 need;
  if ((e->attr&RS_ATTR_DIR) && *kind!='M')
    slash="/";
  if (gs_diff_fp)
    (*gs_diff_fp)(kind,prefix,e,slash);
  else if (gs_diff_out) {
    need=StrLen(prefix)+StrLen(e->name)+4;
    if (gs_diff_room<0)
      CatPrint(gs_diff_out,"%s %s%s%s\n",kind,prefix,e->name,slash);
    else if (gs_diff_room>=need) {
      CatPrint(gs_diff_out,"%s %s%s%s\n",kind,prefix,e->name,slash);
      gs_diff_room-=need;
    } else
      gs_diff_cut++;
  } else
    "%s %s%s%s\n",kind,prefix,e->name,slash;
}

U0 GsDiffTree(CGsVol *v,CGsPtr *a,CGsPtr *b,U8 *prefix)
{//Same hash means same contents, so identical subtrees are never opened.
  CGsEntry *ea,*eb;
  CGsPtr pa,pb;
  U8 *ta,*tb,*sub;
  I64 i=0,j=0,na=a->size/128,nb=b->size/128,cmp;
  if (!MemCmp(a->hash,b->hash,32))
    return;
  ta=GsLoad(v,a,GS_TREE);
  tb=GsLoad(v,b,GS_TREE);
  if (ta && tb) {
    ea=ta;
    eb=tb;
    while (i<na || j<nb) {
      if (i>=na)
	cmp=1;
      else if (j>=nb)
	cmp=-1;
      else
	cmp=StrCmp(ea[i].name,eb[j].name);
      if (cmp<0)
	GsDiffLine("D",prefix,&ea[i++]);
      else if (cmp>0)
	GsDiffLine("A",prefix,&eb[j++]);
      else {
	if ((ea[i].attr&RS_ATTR_DIR) && (eb[j].attr&RS_ATTR_DIR)) {
	  GsEntryPtr(&ea[i],&pa);
	  GsEntryPtr(&eb[j],&pb);
	  sub=MStrPrint("%s%s/",prefix,ea[i].name);
	  GsDiffTree(v,&pa,&pb,sub);
	  Free(sub);
	} else if (MemCmp(ea[i].hash,eb[j].hash,32) ||
	      ((ea[i].attr^eb[j].attr)&RS_ATTR_DIR))
	  GsDiffLine("M",prefix,&eb[j]);
	i++;
	j++;
      }
    }
  }
  Free(ta);
  Free(tb);
}

U0 GsDiffU(CGsVol *v,U8 *ref_a,U8 *ref_b="head")
{//Show what changed from a to b: A=added, D=deleted, M=modified.
  CGsPtr a,b;
  GsSync(v);	//Compare what is on disk, so write anything pending first
  if (GsResolve(v,ref_a,&a) && GsResolve(v,ref_b,&b))
    GsDiffTree(v,&a,&b,"");
}

public U0 GsDiff(CGsVol *v,U8 *ref_a,U8 *ref_b="head")
{//See GsDiffU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  GsDiffU(v,ref_a,ref_b);
  GsUnlock(v,lock_);
}

//**************** A second copy ****************
//GsBackup(src,dst) makes volume dst hold everything src has: the current
//files and every snapshot. An object is named by the hash of its contents,
//so what dst already has is found by comparing hashes, directory by
//directory, and a second backup copies only what has changed since the first. Snapshots keep their hashes
//on the way, so the history in dst is the history in src, and a backup of
//the backup onto a newly formatted drive is the restore.

Bool GsBkTree(CGsVol *s,CGsVol *d,CGsPtr *sp,CGsPtr *ref,CGsPtr *out)
{//Copy the directory at sp in s into d; out is where it is in d. ref is a
//directory in d, or NULL: whatever is the same in it is used where it is.
//Both are sorted by name, so they are walked side by side.
  CGsEntry *e,*re=NULL;
  CGsPtr p,rp,np,*sub;
  U8 *buf;
  I64 i,j=0,n=sp->size/sizeof(CGsEntry),rn=0;
  Bool ok=TRUE,same;
  if (ref && !MemCmp(ref->hash,sp->hash,32)) {
    MemCpy(out,ref,sizeof(CGsPtr));
    return TRUE;
  }
  if (!(e=GsLoad(s,sp,GS_TREE)))
    return FALSE;
  if (ref)
    if (re=GsLoad(d,ref,GS_TREE))
      rn=ref->size/sizeof(CGsEntry);
  for (i=0;i<n && ok;i++) {
    while (j<rn && StrCmp(re[j].name,e[i].name)<0)
      j++;
    GsEntryPtr(&e[i],&p);
    same=FALSE;
    sub=NULL;
    if (j<rn)
      if (!StrCmp(re[j].name,e[i].name) &&
	    !((re[j].attr^e[i].attr)&RS_ATTR_DIR)) {
	GsEntryPtr(&re[j],&rp);
	if (rp.size==p.size && !MemCmp(rp.hash,p.hash,32)) {
	  e[i].addr=rp.addr;	//d has it already
	  same=TRUE;
	} else if (e[i].attr&RS_ATTR_DIR)
	  sub=&rp;
      }
    if (!same) {
      if (e[i].attr&RS_ATTR_DIR)
	ok=GsBkTree(s,d,&p,sub,&np);
      else if (buf=GsLoad(s,&p,GS_BLOB)) {
	ok=GsAppend(d,GS_BLOB,buf,p.size,p.hash,&np);
	Free(buf);
      } else
	ok=FALSE;
      e[i].addr=np.addr;
    }
  }
  if (ok)
    ok=GsAppend(d,GS_TREE,e,sp->size,sp->hash,out);
  Free(e);
  Free(re);
  return ok;
}

I64 GsBkChain(CGsVol *v,CGsPtr **_ps,CGsCommit ***_cs)
{//A volume's snapshots, newest first: how many, where they are and what
//they hold.
  CGsCommit *c,**cs;
  CGsPtr p,*ps;
  I64 i,n=0;
  MemCpy(&p,&v->commit,sizeof(CGsPtr));
  while (p.addr && (c=GsLoad(v,&p,GS_COMMIT))) {
    n++;
    MemCpy(&p,&c->parent,sizeof(CGsPtr));
    Free(c);
  }
  cs=CAlloc((n+1)*sizeof(U8 *));
  ps=CAlloc((n+1)*sizeof(CGsPtr));
  MemCpy(&p,&v->commit,sizeof(CGsPtr));
  for (i=0;i<n;i++) {
    MemCpy(&ps[i],&p,sizeof(CGsPtr));
    cs[i]=GsLoad(v,&p,GS_COMMIT);
    MemCpy(&p,&cs[i]->parent,sizeof(CGsPtr));
  }
  *_ps=ps;
  *_cs=cs;
  return n;
}

Bool GsBackupU(CGsVol *s,CGsVol *d)
{//Make d hold everything s has. d must be empty, or an earlier backup of
//s; it keeps the snapshots s has forgotten since. What is backed up is
//always a snapshot: if the files of s have changed since its newest one,
//a snapshot called "backup" is taken first. If the copy does not fit, d
//is left as it was.
  CGsCommit **cs,**dcs;
  CGsPtr *ps,*dps,ref,prev,nr,np;
  I64 i,j,n,m,todo,link=-1,old_tail=d->tail,old_wrap=d->wrap,live;
  Bool ok=TRUE,saved=FALSE,has_ref;
  if (s==d || !d->writable) {
    "GlassSea: the copy has to be another volume, and writable\n";
    return FALSE;
  }
  if (!GsSync(s) || !GsSync(d))
    return FALSE;
  n=GsBkChain(s,&ps,&cs);
  if (n)
    saved=!MemCmp(cs[0]->root.hash,s->root.hash,32);
  if (!saved) {
    for (i=0;i<n;i++)
      Free(cs[i]);
    Free(cs);
    Free(ps);
    if (!s->writable) {
      "GlassSea: the files have changed since the newest snapshot, and the\n"
	    "volume is read-only, so one cannot be taken to back up\n";
      return FALSE;
    }
    GsBatchSave(s);
    if (!GsCommitAppend(s,"backup",TRUE)) {
      GsBatchUndo(s);
      return FALSE;
    }
    GsHeadWrite(s);
    GsBatchSave(s);
    n=GsBkChain(s,&ps,&cs);
  }
  m=GsBkChain(d,&dps,&dcs);
  todo=n;
  for (i=0;i<n && link<0;i++)	//The newest snapshot both have
    for (j=0;j<m && link<0;j++)
      if (!MemCmp(ps[i].hash,dps[j].hash,32)) {
	link=j;
	todo=i;
      }
  for (j=0;j<m && link<0;j++)	//Or the one the history of s now ends after
    if (!MemCmp(cs[n-1]->parent.hash,dps[j].hash,32))
      link=j;
  if (link<0 && (d->commit.addr || d->root.size)) {
    "GlassSea: the destination is not empty and is not a backup of this\n"
	  "volume.  Nothing was copied.\n";
    ok=FALSE;
  } else if (link>0) {
    "GlassSea: the destination has snapshots this volume does not: it is\n"
	  "not a backup of it as it is now.  Nothing was copied.\n";
    ok=FALSE;
  } else if (!todo)
    "GlassSea: the copy is already up to date\n";
  else {
    live=GsLive(d);
    MemCpy(&ref,&d->root,sizeof(CGsPtr));
    has_ref=d->root.size!=0;
    if (!link)
      MemCpy(&prev,&dps[0],sizeof(CGsPtr));
    else {//History starts where that of s does
      MemCpy(&prev,&cs[n-1]->parent,sizeof(CGsPtr));
      prev.addr=0;
    }
    for (i=todo-1;i>=0 && ok;i--) {//Oldest first
      if (has_ref)
	ok=GsBkTree(s,d,&cs[i]->root,&ref,&nr);
      else
	ok=GsBkTree(s,d,&cs[i]->root,NULL,&nr);
      if (ok) {
	cs[i]->root.addr=nr.addr;
	cs[i]->parent.addr=prev.addr;
	ok=GsAppend(d,GS_COMMIT,cs[i],512,ps[i].hash,&np);
	MemCpy(&prev,&np,sizeof(CGsPtr));
	MemCpy(&ref,&nr,sizeof(CGsPtr));
	has_ref=TRUE;
      }
    }
    if (ok) {
      MemCpy(&d->root,&ref,sizeof(CGsPtr));
      MemCpy(&d->commit,&prev,sizeof(CGsPtr));
      GsHeadWrite(d);
      GsBatchSave(d);
      "GlassSea: %d snapshot(s) copied, %d KB\n",todo,(GsLive(d)-live)>>1;
    } else {
      if (d->tail!=old_tail)
	d->seq++;	//As in GsBatchUndo()
      d->tail=old_tail;
      d->wrap=old_wrap;
      "GlassSea: the backup failed.  The copy is as it was before.\n";
    }
  }
  for (i=0;i<n;i++)
    Free(cs[i]);
  for (i=0;i<m;i++)
    Free(dcs[i]);
  Free(cs);
  Free(ps);
  Free(dcs);
  Free(dps);
  return ok;
}

public Bool GsBackup(CGsVol *src,CGsVol *dst)
{//See GsBackupU(). This takes both drives' locks, if they are mounted.
//  GsBackup(GsVol('C'),GsVol('E'));
  Bool lock_=GsLock(src),lock2_=GsLock(dst);
  Bool res_=GsBackupU(src,dst);
  GsUnlock(dst,lock2_);
  GsUnlock(src,lock_);
  return res_;
}

//**************** Line by line ****************

U8 *GsTextAt(CGsVol *v,CGsPtr *root,U8 *path)
{//A file below a root as zero-terminated text, expanded if it is a .Z file.
//NULL if it is not there.
  CGsEntry e;
  CGsPtr p;
  U8 *buf,*buf2;
  if (!GsFindFrom(v,root,path,&e) || !*e.name || e.attr&RS_ATTR_DIR)
    return NULL;
  GsEntryPtr(&e,&p);
  if ((buf=GsLoad(v,&p,GS_BLOB)) && IsDotZ(e.name)) {
    buf2=ExpandBuf(buf);
    Free(buf);
    buf=buf2;
  }
  return buf;
}

U8 **GsLines(U8 *buf,I64 *_n)
{//Cut text into lines where it lies. Returns pointers to them.
  U8 **res,*p=buf;
  I64 n=0;
  while (*p) {
    n++;
    while (*p && *p!='\n')
      p++;
    if (*p)
      p++;
  }
  res=MAlloc((n+1)*sizeof(U8 *));
  n=0;
  p=buf;
  while (*p) {
    res[n++]=p;
    while (*p && *p!='\n')
      p++;
    if (*p)
      *p++=0;
  }
  *_n=n;
  return res;
}

U0 GsDiffText(U8 mark,I64 num,U8 *line)
{//One line of a line-by-line diff. A dollar sign is doubled, so that it
//shows as itself and does not start a document command.
  U8 *esc=MAlloc(2*StrLen(line)+1),*d=esc;
  if (gs_diff_out)
    CatPrint(gs_diff_out,"%c%d %s\n",mark,num,line);
  else {
    while (*line) {
      if (*line=='$$')
	*d++='$$';
      *d++=*line++;
    }
    *d=0;
    if (mark=='-')
      "$$RED$$-%4d %s$$FG$$\n",num,esc;
    else
      "$$GREEN$$+%4d %s$$FG$$\n",num,esc;
  }
  Free(esc);
}

#define GS_DIFF_CELLS	8000000	//Largest table of changed old lines x new lines

I64 GsDiffFileU(CGsVol *v,U8 *path,U8 *ref_a,U8 *ref_b="head")
{//Show what changed inside one text file from a to b, line by line:
//"-" and the old line number for a line that went, "+" and the new line
//number for a line that came. Returns the number of such lines, 0 if the
//two are the same, -1 if it cannot tell.
  CGsPtr ra,rb;
  U8 *ta=NULL,*tb=NULL,**a=NULL,**b=NULL;
  U16 *t=NULL;
  I64 na=0,nb=0,pre=0,i,j,w,x,y,res=-1;
  GsSync(v);
  if (!GsResolve(v,ref_a,&ra) || !GsResolve(v,ref_b,&rb))
    return -1;
  ta=GsTextAt(v,&ra,path);
  tb=GsTextAt(v,&rb,path);
  if (!ta && !tb) {
    "GlassSea: no file %s in either\n",path;
    return -1;
  }
  if (!ta)
    ta=StrNew("");
  if (!tb)
    tb=StrNew("");
  a=GsLines(ta,&na);
  b=GsLines(tb,&nb);
  while (pre<na && pre<nb && !StrCmp(a[pre],b[pre]))	//Lines the same at the start
    pre++;
  while (na>pre && nb>pre && !StrCmp(a[na-1],b[nb-1])) {	//and at the end
    na--;
    nb--;
  }
  na-=pre;
  nb-=pre;
  w=nb+1;
  if (na*nb>GS_DIFF_CELLS || na>65000 || nb>65000) {
    if (gs_diff_out)
      CatPrint(gs_diff_out,"!%d %d\n",na,nb);
    else
      "%s: %d lines replaced by %d, too many to match up\n",path,na,nb;
    res=na+nb;
  } else {
//t[i*w+j] = how many lines a[pre+i...] and b[pre+j...] can keep in common
    t=CAlloc((na+1)*w*sizeof(U16));
    for (i=na-1;i>=0;i--)
      for (j=nb-1;j>=0;j--)
	if (!StrCmp(a[pre+i],b[pre+j]))
	  t[i*w+j]=t[(i+1)*w+j+1]+1;
	else {
	  x=t[(i+1)*w+j];
	  y=t[i*w+j+1];
	  if (x>=y)
	    t[i*w+j]=x;
	  else
	    t[i*w+j]=y;
	}
    res=0;
    i=0;
    j=0;
    while (i<na || j<nb) {
      if (i<na && j<nb && !StrCmp(a[pre+i],b[pre+j])) {
	i++;
	j++;
      } else if (j==nb || i<na && t[(i+1)*w+j]>=t[i*w+j+1]) {
	GsDiffText('-',pre+i+1,a[pre+i]);
	i++;
	res++;
      } else {
	GsDiffText('+',pre+j+1,b[pre+j]);
	j++;
	res++;
      }
    }
    Free(t);
    if (!res && !gs_diff_out)
      "%s: no differences\n",path;
  }
  Free(a);
  Free(b);
  Free(ta);
  Free(tb);
  return res;
}

public I64 GsDiffFile(CGsVol *v,U8 *path,U8 *ref_a,U8 *ref_b="head")
{//See GsDiffFileU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  I64 res_=GsDiffFileU(v,path,ref_a,ref_b);
  GsUnlock(v,lock_);
  return res_;
}

U0 GsFmtBlocks(CGsVol *t,I64 blocks,I64 policy)
{//Lay down an empty volume through t, which needs only f or pdv/base set.
  CGsBoot *boot;
  CGsHdr *hdr;
  CGsHead *h;
  U8 *zero=CAlloc(512);
  I64 i,uid;
  for (i=1;i<=16;i++)
    GsBlkWrite(t,zero,i,1);
  Free(zero);
  boot=CAlloc(512);
  boot->jump[0]=0xEB;
  boot->jump[1]=0xFE;
  boot->jump[2]=0x90;
  boot->signature=0x47;
  MemCpy(boot->magic,"GLASSSEA",8);
  boot->version=1;
  boot->blocks=blocks;
  boot->log_start=16;
  uid=GetTSC^Now;
  boot->unique_id=uid;
  boot->created=Now;
  boot->stamped=1;
  boot->sig2=0xAA55;
  GsBlkWrite(t,boot,0,1);
  Free(boot);
  hdr=CAlloc(512);	//The first root: an empty directory.
  MemCpy(hdr->magic,"GSOBJECT",8);
  hdr->type=GS_TREE;
  hdr->seq=1;
  hdr->vol=uid;
  Sha256("",0,hdr->hash);
  Sha256(hdr,64,hdr->hdr_check);
  GsBlkWrite(t,hdr,16,1);
  h=CAlloc(512);
  MemCpy(h->magic,"GSHEAD",6);
  h->seq=1;
  h->tail=17;
  h->root.addr=16;
  MemCpy(h->root.hash,hdr->hash,32);
  h->policy=policy;
  h->start=16;
  Sha256(h,480,h->check);
  GsBlkWrite(t,h,1,1);
  GsBlkWrite(t,h,GS_SPARE,1);
  Free(hdr);
  Free(h);
}

public CGsVol *GsFmt(U8 *filename,I64 blocks,I64 policy=0)
{//Create a new, empty volume file and open it for writing.
//On FAT32 the name must end in ".C" so the file is contiguous.
  CGsVol t;
  if (blocks<32)
    return NULL;
  MemSet(&t,0,sizeof(CGsVol));
  if (!(t.f=FOpen(filename,"wc",blocks))) {
    "GlassSea: can't create %s\n",filename;
    return NULL;
  }
  GsFmtBlocks(&t,blocks,policy);
  FClose(t.f);
  return GsOpen(filename,TRUE);
}
