//GlassSea: putting damaged objects back from a copy.
//
//  GsRepair(GsVol('C'),GsVol('E'));	//E: a backup of C made with GsBackup()
//
//GsCheck() finds an object that no longer matches its hash; it cannot say
//what the object was. A backup can: an object is known by its hash, so the
//copy's object with that hash is the same one, wherever it is there. A
//file's bytes go back as they are. A directory or a snapshot holds the
//addresses of what it points at, and those have to be this volume's own:
//they are looked up by hash among the headers in this volume's log.
//Everything is written where it was, so nothing that points at it changes.
//"glasssea.py repair" on the host does the same.

class CGsRpE
{//An object, by hash
  U8	hash[32];
  I64	type,addr,size,seq;
};

class CGsRp
{//hash -> object, for one volume
  CGsMemo m;	//First 8 bytes of the hash, and the type -> index in e, plus 1
  CGsRpE *e;
  I64	n,cap;
};

CGsVol *gs_rp_v,*gs_rp_k;	//The volume being repaired and the copy
CGsRp gs_rp_mine,gs_rp_have;	//What each of them has
U8 *gs_rp_seen;			//One byte a block of v: a pointer has led here
I64 gs_rp_done,gs_rp_lost;
Bool gs_rp_grew,gs_rp_bad;

I64 GsRpKey(I64 type,U8 *hash)
{
  I64 *h=hash,k=*h^type<<56;
  if (!k)
    k=1;
  return k;
}

CGsRpE *GsRpGet(CGsRp *r,I64 type,U8 *hash)
{
  I64 i=GsMemoGet(&r->m,GsRpKey(type,hash));
  if (i>0)
    if (r->e[i-1].type==type && !MemCmp(r->e[i-1].hash,hash,32))
      return &r->e[i-1];
  return NULL;
}

U0 GsRpPut(CGsRp *r,I64 type,U8 *hash,I64 addr,I64 size,I64 seq)
{
  CGsRpE *e;
  if (e=GsRpGet(r,type,hash)) {//Seen again: the later place counts
    e->addr=addr;
    e->seq=seq;
    return;
  }
  if (r->n==r->cap) {
    r->cap=r->cap*2+256;
    e=CAlloc(r->cap*sizeof(CGsRpE));
    MemCpy(e,r->e,r->n*sizeof(CGsRpE));
    Free(r->e);
    r->e=e;
  }
  e=&r->e[r->n++];
  MemCpy(e->hash,hash,32);
  e->type=type;
  e->addr=addr;
  e->size=size;
  e->seq=seq;
  GsMemoPut(&r->m,GsRpKey(type,hash),r->n);
}

U0 GsRpFree(CGsRp *r)
{
  Free(r->m.old);
  Free(r->m.neu);
  Free(r->e);
  MemSet(r,0,sizeof(CGsRp));
}

U0 GsRpReach(CGsPtr *p,I64 type)
{//Everything the copy's head leads to goes into gs_rp_have.
  CGsEntry *e;
  CGsCommit *c;
  CGsPtr q;
  I64 i;
  if (gs_rp_bad || GsRpGet(&gs_rp_have,type,p->hash))
    return;
  GsRpPut(&gs_rp_have,type,p->hash,p->addr,p->size,0);
  if (type==GS_TREE) {
    if (!(e=GsLoad(gs_rp_k,p,GS_TREE)))
      gs_rp_bad=TRUE;
    else {
      for (i=0;i<p->size>>7;i++) {
	GsEntryPtr(&e[i],&q);
	if (e[i].attr&RS_ATTR_DIR)
	  GsRpReach(&q,GS_TREE);
	else
	  GsRpReach(&q,GS_BLOB);
      }
      Free(e);
    }
  } else if (type==GS_COMMIT) {
    if (!(c=GsLoad(gs_rp_k,p,GS_COMMIT)))
      gs_rp_bad=TRUE;
    else {
      GsRpReach(&c->root,GS_TREE);
      Free(c);
    }
  }
}

Bool GsRpHdrOk(CGsHdr *hdr)
{
  U8 sum[32];
  Sha256(hdr,64,sum);
  return !MemCmp(hdr->magic,"GSOBJECT",8) && !MemCmp(sum,hdr->hdr_check,32);
}

U0 GsRpHdrPut(I64 addr,I64 type,I64 size,U8 *hash,I64 seq)
{//Write an object's header again.
  CGsHdr *hdr=CAlloc(512);
  MemCpy(hdr->magic,"GSOBJECT",8);
  hdr->type=type;
  hdr->size=size;
  hdr->seq=seq;
  hdr->vol=gs_rp_v->uid;
  MemCpy(hdr->hash,hash,32);
  Sha256(hdr,64,hdr->hdr_check);
  GsBlkWrite(gs_rp_v,hdr,addr,1);
  Free(hdr);
}

I64 GsRpWalk(Bool fix,I64 upto=-1)
{//Go through the volume's log by its headers, putting every object into
//gs_rp_mine. At a header that is not whole, find where the next whole one
//is. If what lies between is an object the copy knows, by its hash, only
//the header was lost: write it again. With fix, anything else there gets a
//header that makes it one unused file, so that the log can be followed.
//With upto, stop there and return the sequence number of the object before
//it (numbers in the log must not go down: FORMAT.md section 9).
  CGsVol *v=gs_rp_v;
  CGsHdr *hdr=MAlloc(512);
  CGsRpE *e;
  U8 *buf,sum[32];
  I64 addr=v->start,seq=0,end,stop,i,guard=0;
  Bool known;
  while (addr!=v->tail && addr!=upto && guard++<=v->blocks) {
    if (v->wrap && addr==v->wrap)
      addr=16;
    else {
      GsBlkRead(v,hdr,addr,1);
      if (GsRpHdrOk(hdr)) {
	seq=hdr->seq;
	if (upto<0)
	  GsRpPut(&gs_rp_mine,hdr->type,hdr->hash,addr,hdr->size,seq);
	addr+=1+(hdr->size+511)>>9;
      } else {
	if (v->wrap && addr>=v->tail)
	  stop=v->wrap;
	else if (addr<v->tail)
	  stop=v->tail;
	else
	  stop=v->blocks;
	if (addr<upto<stop)
	  stop=upto;
	end=addr+1;
	known=FALSE;
	while (end<stop && !known) {
	  GsBlkRead(v,hdr,end,1);
	  if (GsRpHdrOk(hdr))
	    known=TRUE;
	  else
	    end++;
	}
	known=FALSE;
	if (upto<0) {
	  buf=CAlloc(((end-addr-1)<<9)+1);
	  if (end-addr>1)
	    GsBlkRead(v,buf,addr+1,end-addr-1);
	  for (i=0;i<gs_rp_have.n && !known;i++) {
	    e=&gs_rp_have.e[i];
	    if ((e->size+511)>>9==end-addr-1) {
	      GsHash(e->type,buf,e->size,sum);
	      if (!MemCmp(sum,e->hash,32)) {
		GsRpHdrPut(addr,e->type,e->size,e->hash,seq);
		GsRpPut(&gs_rp_mine,e->type,e->hash,addr,e->size,seq);
		"Repaired: the header at block %d\n",addr;
		gs_rp_done++;
		known=TRUE;
	      }
	    }
	  }
	  if (!known && fix) {
	    Sha256(buf,(end-addr-1)<<9,sum);
	    GsRpHdrPut(addr,GS_BLOB,(end-addr-1)<<9,sum,seq);
	  }
	  Free(buf);
	}
	addr=end;
      }
    }
  }
  Free(hdr);
  return seq;
}

extern U8 *GsRpBuilt(I64 type,CGsRpE *src);

I64 GsRpPlace(I64 type,CGsPtr *p)
{//Address in the volume of the object p names (p is the copy's: only its
//hash counts). If no whole header in the log has that hash, the object is
//appended from the copy, so that it has an address. 0: the copy has none.
  CGsRpE *e;
  CGsPtr np;
  U8 *buf;
  if (e=GsRpGet(&gs_rp_mine,type,p->hash))
    return e->addr;
  if (!(e=GsRpGet(&gs_rp_have,type,p->hash)))
    return 0;
  if (!(buf=GsRpBuilt(type,e)))
    return 0;
  np.addr=0;
  gs_rp_v->spend++;
  GsAppend(gs_rp_v,type,buf,e->size,e->hash,&np);
  gs_rp_v->spend--;
  Free(buf);
  if (np.addr) {
    GsRpPut(&gs_rp_mine,type,p->hash,np.addr,e->size,gs_rp_v->seq+1);
    gs_rp_grew=TRUE;
  }
  return np.addr;
}

U8 *GsRpBuilt(I64 type,CGsRpE *src)
{//The copy's object as it has to read in the volume: a file's bytes as
//they are, a directory or snapshot with this volume's addresses in it.
//NULL if something it points at cannot be had.
  CGsPtr p,q;
  CGsEntry *e;
  CGsCommit *c;
  U8 *buf;
  I64 i;
  Bool ok=TRUE;
  p.addr=src->addr;
  p.size=src->size;
  MemCpy(p.hash,src->hash,32);
  if (!(buf=GsLoad(gs_rp_k,&p,type)))
    return NULL;
  if (type==GS_TREE) {
    e=buf;
    for (i=0;i<src->size>>7 && ok;i++) {
      GsEntryPtr(&e[i],&q);
      if (e[i].attr&RS_ATTR_DIR)
	e[i].addr=GsRpPlace(GS_TREE,&q);
      else
	e[i].addr=GsRpPlace(GS_BLOB,&q);
      if (!e[i].addr)
	ok=FALSE;
    }
  } else if (type==GS_COMMIT) {
    c=buf;
    c->root.addr=GsRpPlace(GS_TREE,&c->root);
    if (!c->root.addr)
      ok=FALSE;
    if (c->parent.addr) {
      c->parent.addr=GsRpPlace(GS_COMMIT,&c->parent);
      if (!c->parent.addr)
	ok=FALSE;
    }
  }
  if (!ok) {
    Free(buf);
    buf=NULL;
  }
  return buf;
}

U0 GsRpPtr(CGsPtr *p,I64 type,U8 *what)
{//Follow a pointer in the volume. An object that does not match its hash
//is written again from the copy. Then on to what it points at.
  CGsVol *v=gs_rp_v;
  CGsHdr *hdr;
  CGsRpE *src;
  CGsEntry *e;
  CGsCommit *c;
  CGsPtr q;
  U8 *buf,*name;
  I64 i,seq,blks=(p->size+511)>>9;
  Bool old;
  if (!(16<=p->addr<v->blocks) || gs_rp_seen[p->addr])
    return;
  gs_rp_seen[p->addr]=1;
  old=Silent;
  buf=GsLoad(v,p,type);
  Silent(old);
  if (!buf) {
    src=GsRpGet(&gs_rp_have,type,p->hash);
    if (src)
      if (src->size==p->size && p->addr+1+blks<=v->blocks)
	buf=GsRpBuilt(type,src);
    if (!buf) {
      "Not in the copy: %s\n",what;
      gs_rp_lost++;
      return;
    }
    hdr=MAlloc(512);	//The header's own number, if the header is whole;
    GsBlkRead(v,hdr,p->addr,1);	//else that of the object before it in the log
    if (GsRpHdrOk(hdr))
      seq=hdr->seq;
    else
      seq=GsRpWalk(FALSE,p->addr);
    Free(hdr);
    GsRpHdrPut(p->addr,type,p->size,p->hash,seq);
    if (blks) {
      hdr=CAlloc(blks<<9);
      MemCpy(hdr,buf,p->size);
      GsBlkWrite(v,hdr,p->addr+1,blks);
      Free(hdr);
    }
    GsRpPut(&gs_rp_mine,type,p->hash,p->addr,p->size,seq);
    "Repaired: %s\n",what;
    gs_rp_done++;
  }
  if (type==GS_TREE) {
    e=buf;
    for (i=0;i<p->size>>7;i++) {
      GsEntryPtr(&e[i],&q);
      if (e[i].attr&RS_ATTR_DIR) {
	name=MStrPrint("%s%s/",what,e[i].name);
	GsRpPtr(&q,GS_TREE,name);
      } else {
	name=MStrPrint("%s%s",what,e[i].name);
	GsRpPtr(&q,GS_BLOB,name);
      }
      Free(name);
    }
  } else if (type==GS_COMMIT) {
    c=buf;
    name=MStrPrint("snapshot '%s' /",c->name);
    GsRpPtr(&c->root,GS_TREE,name);	//(The snapshot before it: GsRepairU())
    Free(name);
  }
  Free(buf);
}

I64 GsRepairU(CGsVol *v,CGsVol *copy)
{//Put back, from a backup, every object of v that is damaged. Returns how
//many could not be put back (the copy does not have them: they were
//written after the last backup); -1 if nothing could be done.
  CGsPtr p;
  CGsCommit *c;
  Bool old;
  if (v==copy || !v->writable) {
    "GlassSea: the volume to repair must be writable, and the copy another one\n";
    return -1;
  }
  if (!GsSync(v) || !GsSync(copy))
    return -1;
  gs_rp_v=v;
  gs_rp_k=copy;
  MemSet(&gs_rp_mine,0,sizeof(CGsRp));
  MemSet(&gs_rp_have,0,sizeof(CGsRp));
  gs_rp_done=0;
  gs_rp_lost=0;
  gs_rp_grew=FALSE;
  gs_rp_bad=FALSE;
  GsRpReach(&copy->root,GS_TREE);
  MemCpy(&p,&copy->commit,sizeof(CGsPtr));
  while (p.addr && !gs_rp_bad) {
    GsRpReach(&p,GS_COMMIT);
    if (c=GsLoad(copy,&p,GS_COMMIT)) {
      MemCpy(&p,&c->parent,sizeof(CGsPtr));
      Free(c);
    } else
      gs_rp_bad=TRUE;
  }
  if (gs_rp_bad) {
    "GlassSea: the copy is damaged itself; see GsCheck()\n";
    GsRpFree(&gs_rp_have);
    return -1;
  }
  GsRpWalk(FALSE);
  gs_rp_seen=CAlloc(v->blocks);
  GsRpPtr(&v->root,GS_TREE,"/");
  MemCpy(&p,&v->commit,sizeof(CGsPtr));
  while (p.addr) {//Every snapshot, newest first
    GsRpPtr(&p,GS_COMMIT,"snapshot");
    old=Silent;
    c=GsLoad(v,&p,GS_COMMIT);
    Silent(old);
    if (c) {
      MemCpy(&p,&c->parent,sizeof(CGsPtr));
      Free(c);
    } else
      p.addr=0;	//Not repairable: the ones before it cannot be reached
  }
  Free(gs_rp_seen);
  GsRpWalk(TRUE);	//What could not be put right is closed off
  if (gs_rp_grew) {//What was appended is in the log from here on
    GsHeadWrite(v);
    GsBatchSave(v);
  }
  GsRpFree(&gs_rp_mine);
  GsRpFree(&gs_rp_have);
  "%d object(s) repaired",gs_rp_done;
  if (gs_rp_lost)
    ", %d could not be",gs_rp_lost;
  '\n';
  return gs_rp_lost;
}

public I64 GsRepair(CGsVol *v,CGsVol *copy)
{//See GsRepairU(). This takes both drives' locks, if they are mounted.
  Bool lock_=GsLock(v),lock2_=GsLock(copy);
  I64 res_=GsRepairU(v,copy);
  GsUnlock(copy,lock2_);
  GsUnlock(v,lock_);
  return res_;
}
