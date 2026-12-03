//GlassSea: a GlassSea volume stored in a file.
//To be written to, the file must be contiguous: on a FAT32 drive give it a
//name ending in ".C" (for example C:/Home/Vol.BIN.C).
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
  U8	hash[32],hdr_check[32],reserved[416];
};

class CGsHead
{
  U8	magic[8];
  I64	seq,tail;
  CGsPtr root,commit;
  I64	policy;
  U8	reserved[352],check[32];
};

class CGsBoot
{
  U8	jump[3],signature,reserved[4],magic[8];
  I64	version,blocks,log_start,unique_id;
  CDate	created;
  U8	reserved2[454];
  U16	sig2;
};

class CGsCommit
{
  CGsPtr root,parent;
  CDate	datetime;
  I64	flags;
  U8	name[144],reserved[256];
};

class CGsVol
{
  CFile	*f;
  I64	blocks,seq,tail,policy,slot;
  CGsPtr root,commit;
  Bool	verify;	//Check every hash on read
  Bool	writable;
  CDrv	*dv;	//Set while mounted as a drive: see GsDrv.HC
};

#define GS_POLICY_EVERY_WRITE	1
#define GS_COMMIT_AUTO		1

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
{
  if (v) {
    if (v->f)
      FClose(v->f);
    Free(v);
  }
}

public CGsVol *GsOpen(U8 *filename,Bool write=FALSE)
{//Open a volume file. Returns NULL if it is not a usable GlassSea volume.
  U8 *flags="r";
  CGsVol *v=CAlloc(sizeof(CGsVol));
  CGsBoot *boot=MAlloc(512);
  CGsHead *a=MAlloc(512),*b=MAlloc(512),*best=NULL;
  v->verify=TRUE;
  v->writable=write;
  if (write)
    flags="wc+";
  else if (IsDotC(filename))
    flags="rc";
  if (sizeof(CGsEntry)!=128 || sizeof(CGsHead)!=512 || sizeof(CGsHdr)!=512 ||
	sizeof(CGsBoot)!=512 || sizeof(CGsCommit)!=512 || sizeof(CGsPtr)!=48)
    "GlassSea: structure sizes are wrong\n";
  else if (!(v->f=FOpen(filename,flags)))
    "GlassSea: can't open %s\n",filename;
  else {
    FBlkRead(v->f,boot,0,1);
    if (MemCmp(boot->magic,"GLASSSEA",8) || boot->signature!=0x47 ||
	  boot->sig2!=0xAA55 || boot->version!=1)
      "GlassSea: %s is not a version 1 GlassSea volume\n",filename;
    else {
      v->blocks=boot->blocks;
      FBlkRead(v->f,a,1,1);
      FBlkRead(v->f,b,2,1);
      if (GsHeadOk(a)) {
	best=a;
	v->slot=1;
      }
      if (GsHeadOk(b) && (!best || b->seq>best->seq)) {
	best=b;
	v->slot=2;
      }
      if (!best)
	"GlassSea: both head slots are damaged\n";
      else {
	v->seq=best->seq;
	v->tail=best->tail;
	v->policy=best->policy;
	MemCpy(&v->root,&best->root,sizeof(CGsPtr));
	MemCpy(&v->commit,&best->commit,sizeof(CGsPtr));
      }
    }
  }
  Free(boot);
  Free(a);
  Free(b);
  if (!best) {
    GsClose(v);
    return NULL;
  }
  return v;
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
  FBlkRead(v->f,hdr,p->addr,1);
  Sha256(hdr,64,sum);
  if (MemCmp(hdr->magic,"GSOBJECT",8) || MemCmp(sum,hdr->hdr_check,32))
    "GlassSea: block %d is not an object header\n",p->addr;
  else if (hdr->type!=type || hdr->size!=p->size || MemCmp(hdr->hash,p->hash,32))
    "GlassSea: object at block %d does not match the pointer to it\n",p->addr;
  else {
    buf=MAlloc((blks<<9)+1);
    if (blks)
      FBlkRead(v->f,buf,p->addr+1,blks);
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

public U8 *GsLoadAt(CGsVol *v,I64 addr,I64 type,I64 *_size=NULL)
{//Load an object knowing only its address, trusting its own header.
  CGsHdr *hdr=MAlloc(512);
  CGsPtr p;
  U8 sum[32],*res=NULL;
  FBlkRead(v->f,hdr,addr,1);
  Sha256(hdr,64,sum);
  if (!MemCmp(hdr->magic,"GSOBJECT",8) && !MemCmp(sum,hdr->hdr_check,32)) {
    p.addr=addr;
    p.size=hdr->size;
    MemCpy(p.hash,hdr->hash,32);
    if (_size)
      *_size=p.size;
    res=GsLoad(v,&p,type);
  }
  Free(hdr);
  return res;
}

public Bool GsFind(CGsVol *v,U8 *path,CGsEntry *res)
{//Look up a path. The root itself comes back as a directory entry.
  U8 name[64],*tree;
  CGsEntry *e;
  CGsPtr p;
  I64 i,n;
  Bool found;
  MemSet(res,0,sizeof(CGsEntry));
  res->attr=RS_ATTR_DIR|RS_ATTR_CONTIGUOUS;
  res->addr=v->root.addr;
  res->size=v->root.size;
  MemCpy(res->hash,v->root.hash,32);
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
    if (!(tree=GsLoad(v,&p,GS_TREE)))
      return FALSE;
    found=FALSE;
    n=p.size/128;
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

public U8 *GsFileRead(CGsVol *v,U8 *path,I64 *_size=NULL,Bool raw=FALSE)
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

public U0 GsDir(CGsVol *v,U8 *path="/")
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
  if (!(tree=GsLoad(v,&p,GS_TREE)))
    return;
  n=p.size/128;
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

public U0 GsLog(CGsVol *v)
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
    MemCpy(&p,&c->parent,sizeof(CGsPtr));
    Free(c);
  }
}

//**************** Writing ****************
//Rule: objects first, head last. Nothing is ever overwritten except the
//two head slots, and those alternate.

Bool GsAppend(CGsVol *v,I64 type,U8 *payload,I64 size,U8 *hash,CGsPtr *out)
{//Add one object at the end of the log.
  CGsHdr *hdr;
  U8 *buf;
  I64 blks=(size+511)>>9;
  if (!v->writable) {
    "GlassSea: volume is open read-only\n";
    return FALSE;
  }
  if (v->tail+1+blks>v->blocks) {
    "GlassSea: volume full\n";
    return FALSE;
  }
  hdr=CAlloc(512);
  MemCpy(hdr->magic,"GSOBJECT",8);
  hdr->type=type;
  hdr->size=size;
  hdr->seq=v->seq+1;
  MemCpy(hdr->hash,hash,32);
  Sha256(hdr,64,hdr->hdr_check);
  FBlkWrite(v->f,hdr,v->tail,1);
  Free(hdr);
  if (blks) {
    buf=CAlloc(blks<<9);
    MemCpy(buf,payload,size);
    FBlkWrite(v->f,buf,v->tail+1,blks);
    Free(buf);
  }
  out->addr=v->tail;
  out->size=size;
  MemCpy(out->hash,hash,32);
  v->tail+=1+blks;
  return TRUE;
}

U0 GsHeadWrite(CGsVol *v)
{//Publish the current root, commit, tail and policy.
  CGsHead *h=CAlloc(512);
  MemCpy(h->magic,"GSHEAD",6);
  h->seq=v->seq+1;
  h->tail=v->tail;
  MemCpy(&h->root,&v->root,sizeof(CGsPtr));
  MemCpy(&h->commit,&v->commit,sizeof(CGsPtr));
  h->policy=v->policy;
  Sha256(h,480,h->check);
  v->slot=3-v->slot;
  FBlkWrite(v->f,h,v->slot,1);
  v->seq++;
  if (v->dv)
    v->dv->root_clus=v->root.addr;
  Free(h);
}

Bool GsTreeAppend(CGsVol *v,CGsEntry *e,I64 n,CGsPtr *out)
{
  U8 sum[32];
  GsHash(GS_TREE,e,n*128,sum);
  return GsAppend(v,GS_TREE,e,n*128,sum,out);
}

Bool GsCommitAppend(CGsVol *v,U8 *name,Bool is_auto)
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
  GsHash(GS_COMMIT,c,512,sum);
  res=GsAppend(v,GS_COMMIT,c,512,sum,&v->commit);
  Free(c);
  return res;
}

Bool GsEdit(CGsVol *v,CGsPtr *old,U8 *path,CGsEntry *leaf,CGsPtr *out)
{//Make a copy of the tree at old (NULL=no such directory yet) in which the
//entry named by path is replaced by leaf, or removed if leaf is NULL.
//Directories on the way are created as needed.
  U8 name[64],sum[32],*tree=NULL;
  CGsEntry *e,*ne=leaf,de;
  CGsPtr sub,oldsub,*psub=NULL;
  I64 i,j=-1,k,n=0;
  Bool res;
  while (*path=='/')
    path++;
  i=0;
  while (*path && *path!='/' && i<63)
    name[i++]=*path++;
  name[i]=0;
  while (*path=='/')
    path++;
  if (!i || i>37) {
    "GlassSea: bad name '%s'\n",name;
    return FALSE;
  }
  if (old) {
    if (!(tree=GsLoad(v,old,GS_TREE)))
      return FALSE;
    n=old->size/128;
  }
  e=CAlloc((n+1)*128);
  if (tree) {
    MemCpy(e,tree,n*128);
    Free(tree);
  }
  for (i=0;i<n;i++)
    if (!StrCmp(e[i].name,name))
      j=i;
  if (*path) {//More path to go: name is a directory.
    if (j>=0) {
      if (!(e[j].attr&RS_ATTR_DIR)) {
	"GlassSea: %s is a file, not a directory\n",name;
	Free(e);
	return FALSE;
      }
      GsEntryPtr(&e[j],&oldsub);
      psub=&oldsub;
    } else if (!leaf) {
      Free(e);
      return FALSE;
    }
    if (!GsEdit(v,psub,path,leaf,&sub)) {
      Free(e);
      return FALSE;
    }
    if (j>=0 && !MemCmp(e[j].hash,sub.hash,32)) {//Unchanged below.
      MemCpy(out,old,sizeof(CGsPtr));
      Free(e);
      return TRUE;
    }
    MemSet(&de,0,sizeof(CGsEntry));
    de.attr=RS_ATTR_DIR|RS_ATTR_CONTIGUOUS;
    de.addr=sub.addr;
    de.size=sub.size;
    MemCpy(de.hash,sub.hash,32);
    de.datetime=Now;
    ne=&de;
  } else if (!leaf && j<0) {
    Free(e);
    return FALSE;
  }
  if (j>=0) {//Take the old entry out.
    for (i=j;i<n-1;i++)
      MemCpy(&e[i],&e[i+1],sizeof(CGsEntry));
    n--;
  }
  if (ne) {//Put the new one in, keeping names sorted.
    MemSet(ne->name,0,38);
    StrCpy(ne->name,name);
    k=n;
    for (i=n-1;i>=0;i--)
      if (StrCmp(e[i].name,name)>0)
	k=i;
    for (i=n;i>k;i--)
      MemCpy(&e[i],&e[i-1],sizeof(CGsEntry));
    MemCpy(&e[k],ne,sizeof(CGsEntry));
    n++;
  }
  GsHash(GS_TREE,e,n*128,sum);
  if (old && !MemCmp(sum,old->hash,32)) {
    MemCpy(out,old,sizeof(CGsPtr));
    res=TRUE;
  } else
    res=GsAppend(v,GS_TREE,e,n*128,sum,out);
  Free(e);
  return res;
}

Bool GsFinish(CGsVol *v,CGsPtr *new_root,U8 *label=NULL)
{//Complete a change: snapshot if asked or if the policy says so, then
//publish. With no label and no change, nothing is written.
  if (!label && !MemCmp(new_root->hash,v->root.hash,32))
    return TRUE;
  MemCpy(&v->root,new_root,sizeof(CGsPtr));
  if (label) {
    if (!GsCommitAppend(v,label,FALSE))
      return FALSE;
  } else if (v->policy&GS_POLICY_EVERY_WRITE)
    if (!GsCommitAppend(v,"",TRUE))
      return FALSE;
  GsHeadWrite(v);
  return TRUE;
}

Bool GsChange(CGsVol *v,U8 *path,CGsEntry *leaf)
{//Apply one tree edit as a transaction; on failure the volume is untouched.
  CGsPtr new_root,old_root,old_commit;
  I64 old_tail=v->tail;
  MemCpy(&old_root,&v->root,sizeof(CGsPtr));
  MemCpy(&old_commit,&v->commit,sizeof(CGsPtr));
  if (GsEdit(v,&v->root,path,leaf,&new_root) && GsFinish(v,&new_root))
    return TRUE;
  v->tail=old_tail;
  MemCpy(&v->root,&old_root,sizeof(CGsPtr));
  MemCpy(&v->commit,&old_commit,sizeof(CGsPtr));
  return FALSE;
}

public Bool GsBlobWrite(CGsVol *v,U8 *path,U8 *buf,I64 size,I64 attr=0,CDate cdt=0)
{//Store bytes exactly as given under path.
  CGsEntry e,old;
  CGsPtr p;
  I64 old_tail=v->tail;
  Bool res=FALSE;
  MemSet(&e,0,sizeof(CGsEntry));
  e.attr=(attr&~RS_ATTR_DIR)|RS_ATTR_CONTIGUOUS;
  Sha256(buf,size,e.hash);
  if (GsFind(v,path,&old) && *old.name && !(old.attr&RS_ATTR_DIR) &&
	old.size==size && !MemCmp(old.hash,e.hash,32))
    return TRUE;	//Same contents already there: nothing to do.
  if (GsAppend(v,GS_BLOB,buf,size,e.hash,&p)) {
    e.addr=p.addr;
    e.size=size;
    if (cdt)
      e.datetime=cdt;
    else
      e.datetime=Now;
    res=GsChange(v,path,&e);
    if (!res)
      v->tail=old_tail;
  }
  return res;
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

public Bool GsDel(CGsVol *v,U8 *path)
{//Remove a file or a whole directory.
  if (GsChange(v,path,NULL))
    return TRUE;
  "GlassSea: can't delete %s\n",path;
  return FALSE;
}

public Bool GsMkDir(CGsVol *v,U8 *path)
{//Make an empty directory (and any missing parents).
  CGsEntry e;
  CGsPtr p;
  I64 old_tail=v->tail;
  if (GsFind(v,path,&e))
    return (e.attr&RS_ATTR_DIR)!=0;
  MemSet(&e,0,sizeof(CGsEntry));
  e.attr=RS_ATTR_DIR|RS_ATTR_CONTIGUOUS;
  Sha256("",0,e.hash);
  if (!GsAppend(v,GS_TREE,"",0,e.hash,&p))
    return FALSE;
  e.addr=p.addr;
  e.datetime=Now;
  if (GsChange(v,path,&e))
    return TRUE;
  v->tail=old_tail;
  return FALSE;
}

public Bool GsSnap(CGsVol *v,U8 *name)
{//Take a named snapshot of the current files.
  CGsPtr old_commit;
  I64 old_tail=v->tail;
  MemCpy(&old_commit,&v->commit,sizeof(CGsPtr));
  if (GsFinish(v,&v->root,name))
    return TRUE;
  v->tail=old_tail;
  MemCpy(&v->commit,&old_commit,sizeof(CGsPtr));
  return FALSE;
}

public U0 GsPolicySet(CGsVol *v,I64 policy)
{//0=snapshot on request, GS_POLICY_EVERY_WRITE=snapshot after every write.
  if (v->writable) {
    v->policy=policy;
    GsHeadWrite(v);
  }
}

public Bool GsResolve(CGsVol *v,U8 *ref,CGsPtr *root)
{//ref is "head", a snapshot name, or "~N" for the Nth snapshot back.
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
    "GlassSea: no snapshot matches '%s'\n",ref;
  return found;
}

public Bool GsRollback(CGsVol *v,U8 *ref)
{//Make a snapshot's files current again. The state being left is
//snapshotted first, so a rollback can itself be rolled back.
  CGsPtr target,old_root,old_commit;
  CGsCommit *c;
  I64 old_tail=v->tail;
  Bool saved=FALSE;
  if (!GsResolve(v,ref,&target))
    return FALSE;
  if (!MemCmp(target.hash,v->root.hash,32))
    return TRUE;
  MemCpy(&old_root,&v->root,sizeof(CGsPtr));
  MemCpy(&old_commit,&v->commit,sizeof(CGsPtr));
  if (v->commit.addr && (c=GsLoad(v,&v->commit,GS_COMMIT))) {
    saved=!MemCmp(c->root.hash,v->root.hash,32);
    Free(c);
  }
  if (!saved && !GsCommitAppend(v,"before rollback",TRUE)) {
    v->tail=old_tail;
    MemCpy(&v->commit,&old_commit,sizeof(CGsPtr));
    return FALSE;
  }
  MemCpy(&v->root,&target,sizeof(CGsPtr));
  GsHeadWrite(v);
  return TRUE;
}

U8 *gs_diff_out=NULL;	//If set, GsDiff appends here instead of printing.

U0 GsDiffLine(U8 *kind,U8 *prefix,CGsEntry *e)
{
  U8 *slash="";
  if ((e->attr&RS_ATTR_DIR) && *kind!='M')
    slash="/";
  if (gs_diff_out)
    CatPrint(gs_diff_out,"%s %s%s%s\n",kind,prefix,e->name,slash);
  else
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

public U0 GsDiff(CGsVol *v,U8 *ref_a,U8 *ref_b="head")
{//Show what changed from a to b: A=added, D=deleted, M=modified.
  CGsPtr a,b;
  if (GsResolve(v,ref_a,&a) && GsResolve(v,ref_b,&b))
    GsDiffTree(v,&a,&b,"");
}

public CGsVol *GsFmt(U8 *filename,I64 blocks,I64 policy=0)
{//Create a new, empty volume file and open it for writing.
//On FAT32 the name must end in ".C" so the file is contiguous.
  CFile *f;
  CGsBoot *boot;
  CGsHdr *hdr;
  CGsHead *h;
  U8 *zero;
  I64 i;
  if (blocks<32)
    return NULL;
  if (!(f=FOpen(filename,"wc",blocks))) {
    "GlassSea: can't create %s\n",filename;
    return NULL;
  }
  zero=CAlloc(512);
  for (i=0;i<=16;i++)
    FBlkWrite(f,zero,i,1);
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
  boot->unique_id=GetTSC^Now;
  boot->created=Now;
  boot->sig2=0xAA55;
  FBlkWrite(f,boot,0,1);
  Free(boot);
  hdr=CAlloc(512);	//The first root: an empty directory.
  MemCpy(hdr->magic,"GSOBJECT",8);
  hdr->type=GS_TREE;
  hdr->seq=1;
  Sha256("",0,hdr->hash);
  Sha256(hdr,64,hdr->hdr_check);
  FBlkWrite(f,hdr,16,1);
  h=CAlloc(512);
  MemCpy(h->magic,"GSHEAD",6);
  h->seq=1;
  h->tail=17;
  h->root.addr=16;
  MemCpy(h->root.hash,hdr->hash,32);
  h->policy=policy;
  Sha256(h,480,h->check);
  FBlkWrite(f,h,1,1);
  Free(hdr);
  Free(h);
  FClose(f);
  return GsOpen(filename,TRUE);
}
