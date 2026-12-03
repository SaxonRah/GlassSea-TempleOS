//GlassSea: read-only access to a GlassSea volume stored in a file.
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
};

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

public CGsVol *GsOpen(U8 *filename)
{//Open a volume file. Returns NULL if it is not a usable GlassSea volume.
  CGsVol *v=CAlloc(sizeof(CGsVol));
  CGsBoot *boot=MAlloc(512);
  CGsHead *a=MAlloc(512),*b=MAlloc(512),*best=NULL;
  v->verify=TRUE;
  if (sizeof(CGsEntry)!=128 || sizeof(CGsHead)!=512 || sizeof(CGsHdr)!=512 ||
	sizeof(CGsBoot)!=512 || sizeof(CGsCommit)!=512 || sizeof(CGsPtr)!=48)
    "GlassSea: structure sizes are wrong\n";
  else if (!(v->f=FOpen(filename,"r")))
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
