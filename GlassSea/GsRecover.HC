//GlassSea: rebuilding a lost head.
//
//The head is kept three times. If none of the three can be read the volume
//does not mount, but the log still holds every file and every snapshot.
//GsRecover() reads the log from end to end and writes a new head:
//
//  GsRecoverDrv('C');                       a partition
//  GsRecover("D:/Home/Vol.BIN.C");          a volume file
//  GsRecoverDrv('C',,TRUE);                 only list the root directories found
//  GsRecoverDrv('C',"3f9a12");              use the one whose hash starts so
//
//docs/FORMAT.md, section 9 ("Recovery"), has the rules. "glasssea.py
//recover" on the host follows the same ones, and the tests hold the two to
//the same answer.

class CGsRObj
{//An object found whole on the disk
  I64	addr,size,seq,vol,
	flags,	//A commit's
	run,	//Index of the first object of the unbroken run this one is in
	rank;	//Place in the log, oldest 0; -1 if it is not in the log
  U8	hash[32];
  U8	type,inner,whole,live,pad[4];
};

#define GS_R_CHUNK	2048	//Blocks read at a time while looking for headers

CGsVol *gs_r_t;		//Where the blocks are read from
CGsRObj *gs_r_o;	//Every object found, by address
I64 gs_r_n,gs_r_cap,gs_r_blocks;

I64 GsREnd(I64 i)
{//The block after object i
  return gs_r_o[i].addr+1+(gs_r_o[i].size+511)>>9;
}

I64 GsRFind(I64 addr)
{//Index of the object at addr, or -1
  I64 lo=0,hi=gs_r_n-1,mid;
  while (lo<=hi) {
    mid=(lo+hi)>>1;
    if (gs_r_o[mid].addr==addr)
      return mid;
    if (gs_r_o[mid].addr<addr)
      lo=mid+1;
    else
      hi=mid-1;
  }
  return -1;
}

I64 GsRHas(CGsPtr *p,I64 type)
{//Index of the object p points at, if it is in the log and is what p
//says; else -1.
  I64 i=GsRFind(p->addr);
  if (i>=0)
    if (gs_r_o[i].type!=type || gs_r_o[i].size!=p->size ||
	  gs_r_o[i].rank<0 || MemCmp(gs_r_o[i].hash,p->hash,32))
      i=-1;
  return i;
}

U8 *GsRLoad(I64 i)
{//Object i's payload
  I64 blks=(gs_r_o[i].size+511)>>9;
  U8 *buf=CAlloc((blks<<9)+1);
  if (blks)
    GsBlkRead(gs_r_t,buf,gs_r_o[i].addr+1,blks);
  return buf;
}

U0 GsRScan()
{//Find every object: a header that matches its check, then contents that
//match the header's hash. What is inside a file is passed over.
  CGsHdr *hdr;
  CGsCommit *c;
  CGsRObj *o;
  U8 *buf,sum[32],*chunk=MAlloc(GS_R_CHUNK<<9);
  I64 addr=16,blks,done=0,base=0,cnt=0;
  Bool ok;
  gs_r_n=0;
  gs_r_cap=1024;
  gs_r_o=CAlloc(gs_r_cap*sizeof(CGsRObj));
  "Reading %d MB ",gs_r_blocks>>11;
  while (addr<gs_r_blocks) {
    ok=FALSE;
    if (addr>=base+cnt) {//Most of a disk is not headers: read it in pieces
      base=addr;
      cnt=MinI64(GS_R_CHUNK,gs_r_blocks-addr);
      GsBlkRead(gs_r_t,chunk,base,cnt);
    }
    hdr=chunk+(addr-base)<<9;
    if (!MemCmp(hdr->magic,"GSOBJECT",8)) {
      Sha256(hdr,64,sum);
      blks=(hdr->size+511)>>9;
      if (!MemCmp(sum,hdr->hdr_check,32) && GS_BLOB<=hdr->type<=GS_COMMIT &&
	    0<=hdr->size && addr+1+blks<=gs_r_blocks &&
	    !(hdr->type==GS_TREE && hdr->size&127) &&
	    !(hdr->type==GS_COMMIT && hdr->size!=512)) {
	buf=CAlloc((blks<<9)+1);
	if (blks)
	  GsBlkRead(gs_r_t,buf,addr+1,blks);
	GsHash(hdr->type,buf,hdr->size,sum);
	if (!MemCmp(sum,hdr->hash,32)) {
	  ok=TRUE;
	  if (gs_r_n==gs_r_cap) {
	    o=CAlloc(gs_r_cap*2*sizeof(CGsRObj));
	    MemCpy(o,gs_r_o,gs_r_cap*sizeof(CGsRObj));
	    Free(gs_r_o);
	    gs_r_o=o;
	    gs_r_cap*=2;
	  }
	  o=&gs_r_o[gs_r_n++];
	  o->addr=addr;
	  o->size=hdr->size;
	  o->seq=hdr->seq;
	  o->vol=hdr->vol;
	  o->type=hdr->type;
	  MemCpy(o->hash,hdr->hash,32);
	  if (hdr->type==GS_COMMIT) {
	    c=buf;
	    o->flags=c->flags;
	  }
	}
	Free(buf);
      }
    }
    if (ok)
      addr+=1+blks;
    else
      addr++;
    if (addr>>15>done) {//A dot for every 16 MB
      done=addr>>15;
      '.';
    }
  }
  '\n';
  Free(chunk);
}

U0 GsRKeep(I64 uid)
{//Drop the objects of other volumes that were on this disk before.
  I64 i,n=0;
  for (i=0;i<gs_r_n;i++)
    if (gs_r_o[i].vol==uid) {
      if (n!=i)
	MemCpy(&gs_r_o[n],&gs_r_o[i],sizeof(CGsRObj));
      n++;
    }
  if (n!=gs_r_n)
    "Left out %d objects of other volumes that were on this disk.\n",gs_r_n-n;
  gs_r_n=n;
}

I64 GsRMostVol()
{//With the boot block gone: the volume most of the numbered objects are
//of. 0 if none is numbered.
  I64 i,j,best=0,best_n=0,n;
  for (i=0;i<gs_r_n;i++)
    if (gs_r_o[i].vol && gs_r_o[i].vol!=best) {
      n=0;
      for (j=i;j<gs_r_n;j++)
	if (gs_r_o[j].vol==gs_r_o[i].vol)
	  n++;
      if (n>best_n) {
	best_n=n;
	best=gs_r_o[i].vol;
      }
      if (best_n*2>gs_r_n)
	i=gs_r_n;	//More than half: no other can have more
    }
  return best;
}

I64 GsRNamed(U8 *want)
{//Index of the newest directory whose hash, in hex, starts with want; -1
//if there is none.
  U8 hex[65];
  I64 i,res=-1;
  for (i=0;i<gs_r_n;i++)
    if (gs_r_o[i].type==GS_TREE) {
      Sha256Hex(gs_r_o[i].hash,hex);
      if (!StrNICmp(hex,want,StrLen(want)))
	if (res<0 || gs_r_o[i].seq>=gs_r_o[res].seq)
	  res=i;
    }
  return res;
}

I64 GsRBack(I64 i,I64 *log,I64 *_n,I64 *_seq)
{//Walk backwards from object i through its run for as long as the
//sequence numbers do not go up, adding to log. Returns the index it
//stopped before: less than the run's first if it took the whole run.
  I64 first=gs_r_o[i].run;
  while (i>=first && gs_r_o[i].seq<=*_seq) {
    log[*_n]=i;
    *_n=*_n+1;
    *_seq=gs_r_o[i].seq;
    i--;
  }
  return i;
}

I64 GsRLog(I64 named,I64 **_log)
{//Which objects are the log: FORMAT.md section 9. It is unbroken and its
//sequence numbers never go down, so start at the newest object and walk
//back while both hold; at block 16 carry on from further up the volume,
//if the log went round. named: an object whose run to start in, or -1.
//Sets every object's rank; returns how many are in the log, newest first
//in *_log.
  I64 *log=CAlloc((gs_r_n+1)*sizeof(I64)),n=0,i,j,top=I64_MIN,first=-1,
	last=-1,seq=I64_MAX,far=-1;
  for (i=0;i<gs_r_n;i++) {
    if (i && GsREnd(i-1)==gs_r_o[i].addr)
      gs_r_o[i].run=gs_r_o[i-1].run;
    else
      gs_r_o[i].run=i;
    gs_r_o[i].rank=-1;
    if (named<0 && gs_r_o[i].seq>top)
      top=gs_r_o[i].seq;
  }
  if (named>=0) {
    first=gs_r_o[named].run;
    for (i=first;i<gs_r_n;i++)
      if (gs_r_o[i].run==first && gs_r_o[i].seq>top)
	top=gs_r_o[i].seq;
  } else
    for (i=0;i<gs_r_n && first<0;i++)	//The first run with the newest number
      if (gs_r_o[i].seq==top)
	first=gs_r_o[i].run;
  for (i=first;i<gs_r_n;i++)
    if (gs_r_o[i].run==first && gs_r_o[i].seq==top)
      last=i;
  if (last>=0) {
    i=GsRBack(last,log,&n,&seq);
    if (i<first && gs_r_o[first].addr==16) {
//The part before block 16 ends with the newest object, among those
//further up, that is not newer than the one at block 16.
      for (j=last+1;j<gs_r_n;j++)
	if (gs_r_o[j].seq<=seq)
	  if (far<0 || gs_r_o[j].seq>=gs_r_o[far].seq)
	    far=j;
      if (far>=0)
	GsRBack(far,log,&n,&seq);
    }
  }
  for (i=0;i<n;i++)
    gs_r_o[log[i]].rank=n-1-i;
  *_log=log;
  return n;
}

U0 GsRInner()
{//Mark every directory another directory holds. Those left are roots.
  CGsEntry *e;
  CGsPtr p;
  I64 i,j,k;
  for (i=0;i<gs_r_n;i++)
    if (gs_r_o[i].type==GS_TREE && gs_r_o[i].rank>=0) {
      e=GsRLoad(i);
      for (j=0;j<gs_r_o[i].size>>7;j++)
	if (e[j].attr&RS_ATTR_DIR) {
	  GsEntryPtr(&e[j],&p);
	  k=GsRHas(&p,GS_TREE);
	  if (k>=0)
	    gs_r_o[k].inner=TRUE;
	}
      Free(e);
    }
}

Bool GsRWhole(CGsPtr *p,I64 type)
{//Is the object there, and if it is a directory, everything under it?
  CGsEntry *e;
  CGsPtr q;
  I64 i=GsRHas(p,type),j;
  Bool ok=TRUE;
  if (i<0)
    return FALSE;
  if (gs_r_o[i].whole)
    return gs_r_o[i].whole==1;
  if (type==GS_TREE) {
    e=GsRLoad(i);
    for (j=0;j<gs_r_o[i].size>>7 && ok;j++) {
      GsEntryPtr(&e[j],&q);
      if (e[j].attr&RS_ATTR_DIR)
	ok=GsRWhole(&q,GS_TREE);
      else
	ok=GsRWhole(&q,GS_BLOB);
    }
    Free(e);
  }
  if (ok)
    gs_r_o[i].whole=1;
  else
    gs_r_o[i].whole=2;
  return ok;
}

U0 GsRLive(CGsPtr *p,I64 type)
{//Mark what the head will still use.
  CGsEntry *e;
  CGsPtr q;
  I64 i=GsRHas(p,type),j;
  if (i<0 || gs_r_o[i].live)
    return;
  gs_r_o[i].live=TRUE;
  if (type==GS_TREE) {
    e=GsRLoad(i);
    for (j=0;j<gs_r_o[i].size>>7;j++) {
      GsEntryPtr(&e[j],&q);
      if (e[j].attr&RS_ATTR_DIR)
	GsRLive(&q,GS_TREE);
      else
	GsRLive(&q,GS_BLOB);
    }
    Free(e);
  }
}

U0 GsRPtr(I64 i,CGsPtr *p)
{
  p->addr=gs_r_o[i].addr;
  p->size=gs_r_o[i].size;
  MemCpy(p->hash,gs_r_o[i].hash,32);
}

Bool GsRShare(I64 a,I64 b)
{//Do directories a and b have a name in common? TRUE too if b is empty:
//then there is nothing to go by.
  CGsEntry *ea=GsRLoad(a),*eb=GsRLoad(b);
  I64 i,j,na=gs_r_o[a].size>>7,nb=gs_r_o[b].size>>7;
  Bool res=!nb;
  for (i=0;i<na && !res;i++)
    for (j=0;j<nb && !res;j++)
      if (!StrCmp(ea[i].name,eb[j].name))
	res=TRUE;
  Free(ea);
  Free(eb);
  return res;
}

U0 GsRList()
{//Every root directory found, for choosing one by hand.
  CGsEntry *e;
  CGsPtr p;
  U8 hex[65];
  I64 i,j,len;
  "hash         volume   seq       holds\n";
  for (i=gs_r_n-1;i>=0;i--)
    if (gs_r_o[i].type==GS_TREE && !gs_r_o[i].inner) {
      GsRPtr(i,&p);
      if (GsRWhole(&p,GS_TREE)) {
	Sha256Hex(gs_r_o[i].hash,hex);
	hex[12]=0;
	"%s %08X %-9d ",hex,gs_r_o[i].vol&0xFFFFFFFF,gs_r_o[i].seq;
	e=GsRLoad(i);
	len=0;
	for (j=0;j<gs_r_o[i].size>>7 && len<36;j++) {
	  "%s ",e[j].name;
	  len+=StrLen(e[j].name)+1;
	}
	'\n';
	Free(e);
      }
    }
}

Bool GsRChain(CGsPtr *p)
{//Is the snapshot at p there, with its files and every snapshot before it?
  CGsCommit *c;
  CGsPtr q;
  I64 i;
  Bool ok=TRUE;
  MemCpy(&q,p,sizeof(CGsPtr));
  while (q.addr && ok) {
    i=GsRHas(&q,GS_COMMIT);
    if (i<0)
      ok=FALSE;
    else {
      c=GsRLoad(i);
      ok=GsRWhole(&c->root,GS_TREE);
      MemCpy(&q,&c->parent,sizeof(CGsPtr));
      Free(c);
    }
  }
  return ok;
}

Bool GsRecoverVol(CGsVol *t,I64 blocks,U8 *want,Bool list,Bool force)
{//The work of GsRecover() and GsRecoverDrv(). t needs only f, or pdv and
//base, set; blocks is the size of what it is in.
  CGsBoot *boot=MAlloc(512);
  CGsHead *h=CAlloc(512);
  CGsCommit *c;
  CGsPtr root,commit,p;
  I64 *log,*cand,i,j,n,cn=0,uid=0,max_seq=0,rec=-1,since=-1,policy=0,
	named=-1,tail,start,wrap=0,snaps=0;
  Bool boot_ok,stamped=FALSE,found=FALSE,ok=FALSE;
  gs_r_t=t;
  GsBlkRead(t,boot,0,1);
  boot_ok=!MemCmp(boot->magic,"GLASSSEA",8) && boot->signature==0x47 &&
	boot->sig2==0xAA55 && boot->version==1;
  gs_r_blocks=blocks;
  if (boot_ok) {
    if (boot->blocks<blocks)
      gs_r_blocks=boot->blocks;
    stamped=boot->stamped==1;
    uid=boot->unique_id;
  }
  for (i=1;i<=GS_SPARE;i++)	//A head that can be read: nothing to rebuild
    if (i==1 || i==2 || i==GS_SPARE) {
      GsBlkRead(t,h,i,1);
      if (GsHeadOk(h)) {
	found=TRUE;
	if (h->seq>max_seq)
	  max_seq=h->seq;
      }
    }
  if (found && boot_ok && !force && !list) {
    "GlassSea: a copy of the head can be read: the volume mounts as it is.\n";
    Free(boot);
    Free(h);
    return FALSE;
  }
  GsRScan;
  for (i=0;i<gs_r_n;i++)
    if (gs_r_o[i].seq>max_seq)
      max_seq=gs_r_o[i].seq;
  if (!list) {
    if (!boot_ok) {
      uid=GsRMostVol;
      stamped=uid!=0;
    }
    if (want) {
      named=GsRNamed(want);
      if (named>=0)
	if (gs_r_o[named].vol) {
	  uid=gs_r_o[named].vol;
	  stamped=TRUE;
	}
    }
    if (stamped) {
      GsRKeep(uid);
      if (want)
	named=GsRNamed(want);	//It has moved
    }
  }
  if (!gs_r_n)
    "GlassSea: no objects found\n";
  else if (list) {
    for (i=0;i<gs_r_n;i++)
      gs_r_o[i].rank=0;	//Everything counts
    GsRInner;
    GsRList;
  } else {
    n=GsRLog(named,&log);
    if (n!=gs_r_n)
      "Left out %d objects that are not in the log.\n",gs_r_n-n;
    GsRInner;
//The newest head record says what the head was when something other than
//a plain write moved it. Since then each write's root directory is the
//last one written and each snapshot the newest. Unless the record was
//written as a compaction pass began: then the pass never finished, and
//the head is what the record says.
    for (i=0;i<n && rec<0;i++)
      if (gs_r_o[log[i]].type==GS_COMMIT &&
	    gs_r_o[log[i]].flags&GS_COMMIT_HEAD) {
	c=GsRLoad(log[i]);
	if (GsRWhole(&c->root,GS_TREE))
	  rec=log[i];
	Free(c);
      }
    if (rec>=0) {
      since=gs_r_o[rec].rank;
      policy=gs_r_o[rec].flags>>8&0xFF;
      if (gs_r_o[rec].flags&GS_COMMIT_PASS && !want)
	since=n;
    }
    cand=CAlloc((n+2)*sizeof(I64));
    for (i=0;i<n;i++) {//Newest first
      j=log[i];
      if (gs_r_o[j].type==GS_TREE && !gs_r_o[j].inner &&
	    (gs_r_o[j].rank>since || want)) {
	GsRPtr(j,&p);
	if (GsRWhole(&p,GS_TREE))
	  cand[cn++]=j;
      }
    }
    if (rec>=0 && !want) {
      c=GsRLoad(rec);
      cand[cn++]=GsRHas(&c->root,GS_TREE);
      Free(c);
    }
    i=0;
    if (want) {
      i=cn;
      for (j=cn-1;j>=0;j--)
	if (cand[j]==named)
	  i=j;
      if (i==cn)
	"GlassSea: no root directory's hash starts with '%s'.\n",want;
    } else
//A write cut short leaves directories with no root above them. One of
//those shares no name with the root before it; a real root nearly always
//does.
      while (i+1<cn && !GsRShare(cand[i],cand[i+1])) {
	"Passing over a directory that does not look like a root directory.\n";
	i++;
      }
    if (i>=cn) {
      if (!want)
	"GlassSea: no whole root directory found\n";
    } else {
      GsRPtr(cand[i],&root);
      MemSet(&commit,0,sizeof(CGsPtr));
      found=FALSE;
      for (i=0;i<n && !found;i++) {//The newest snapshot whose history is whole
	j=log[i];
	if (gs_r_o[j].type==GS_COMMIT && !(gs_r_o[j].flags&GS_COMMIT_HEAD) &&
	      gs_r_o[j].rank>since) {
	  GsRPtr(j,&p);
	  if (GsRChain(&p)) {
	    MemCpy(&commit,&p,sizeof(CGsPtr));
	    found=TRUE;
	  }
	}
      }
      if (!commit.addr && rec>=0) {
	c=GsRLoad(rec);
	if (GsRChain(&c->parent) && c->parent.addr)
	  MemCpy(&commit,&c->parent,sizeof(CGsPtr));
	Free(c);
      }
//The log ends after its newest object and starts at the oldest one still
//in use.
      GsRLive(&root,GS_TREE);
      MemCpy(&p,&commit,sizeof(CGsPtr));
      while (p.addr) {
	j=GsRHas(&p,GS_COMMIT);
	gs_r_o[j].live=TRUE;
	c=GsRLoad(j);
	GsRLive(&c->root,GS_TREE);
	MemCpy(&p,&c->parent,sizeof(CGsPtr));
	Free(c);
	snaps++;
      }
      tail=GsREnd(log[0]);
      start=-1;
      j=-1;
      for (i=0;i<gs_r_n;i++)
	if (gs_r_o[i].live) {
	  if (start<0)
	    start=gs_r_o[i].addr;	//The lowest in use
	  if (gs_r_o[i].addr>=tail) {
	    if (j<0)
	      j=i;	//The lowest in use past the tail: the log went round
	    if (GsREnd(i)>wrap)
	      wrap=GsREnd(i);
	  }
	}
      if (j>=0) {
	start=gs_r_o[j].addr;
	while (j+1<gs_r_n && GsREnd(j)==gs_r_o[j+1].addr &&
	      gs_r_o[j+1].rank>=0)
	  j++;
	if (GsREnd(j)>wrap)
	  wrap=GsREnd(j);
      }
      if (!boot_ok) {
	MemSet(boot,0,512);
	boot->jump[0]=0xEB;
	boot->jump[1]=0xFE;
	boot->jump[2]=0x90;
	boot->signature=0x47;
	MemCpy(boot->magic,"GLASSSEA",8);
	boot->version=1;
	boot->blocks=gs_r_blocks;
	boot->log_start=16;
	if (stamped)
	  boot->unique_id=uid;
	else
	  boot->unique_id=GetTSC^Now;
	boot->created=Now;
	boot->stamped=stamped;
	boot->sig2=0xAA55;
	GsBlkWrite(t,boot,0,1);
	"Boot block rebuilt.  If TempleOS booted from this volume, reinstall\n"
	      "its kernel: GsKernelIns().\n";
      }
      MemSet(h,0,512);
      MemCpy(h->magic,"GSHEAD",6);
      h->tail=tail;
      MemCpy(&h->root,&root,sizeof(CGsPtr));
      MemCpy(&h->commit,&commit,sizeof(CGsPtr));
      h->policy=policy;
      h->start=start;
      h->wrap=wrap;
      h->seq=max_seq+1;
      Sha256(h,480,h->check);
      GsBlkWrite(t,h,1,1);
      h->seq=max_seq+2;
      Sha256(h,480,h->check);
      GsBlkWrite(t,h,2,1);
      GsBlkWrite(t,h,GS_SPARE,1);
      "Head rebuilt: %d entries in the root directory, %d snapshot(s).\n",
	    root.size>>7,snaps;
      if (rec<0)
	"The snapshot setting was not recorded: it is now manual.\n";
      ok=TRUE;
    }
    Free(cand);
    Free(log);
  }
  Free(gs_r_o);
  Free(boot);
  Free(h);
  return ok;
}

public Bool GsRecover(U8 *filename,U8 *root=NULL,Bool list=FALSE,
	Bool force=FALSE)
{//Rebuild the head of a volume file none of whose copies of the head can
//be read. list: only show the root directories found. root: use the one
//whose hash starts with these hex digits, not the newest.
  CGsVol t,*v;
  Bool res;
  MemSet(&t,0,sizeof(CGsVol));
  if (list)
    t.f=FOpen(filename,"rc");
  else
    t.f=FOpen(filename,"wc+");
  if (!t.f) {
    "GlassSea: can't open %s\n",filename;
    return FALSE;
  }
  res=GsRecoverVol(&t,FSize(t.f)>>9,root,list,force);
  FClose(t.f);
  if (res)
    if (v=GsOpen(filename)) {
      if (GsCheck(v))
	"The log has damage in it.  The files that can be read are there to\n"
	      "copy out.\n";
      GsClose(v);
    }
  return res;
}

#ifdef FSt_GLASSSEA
public Bool GsRecoverDrv(U8 drv_let,U8 *root=NULL,Bool list=FALSE,
	Bool force=FALSE)
{//The same for a hard disk partition; then the drive is attached again.
//Run it from another drive: the rescue system, or the install disc.
  CDrv *dv=Let2Drv(drv_let,FALSE);
  CGsVol t;
  Bool res;
  if (!dv || dv->bd->type!=BDT_ATA) {
    "GlassSea: %C is not a hard disk partition\n",drv_let;
    return FALSE;
  }
  if (!list) {
    if (dv->drv_let==blkdev.boot_drv_let || dv==Let2Drv(':',FALSE)) {
      "GlassSea: %C is the drive TempleOS booted from\n",drv_let;
      return FALSE;
    }
    if (GsVol(drv_let))
      GsUnmount(drv_let);
  }
  MemSet(&t,0,sizeof(CGsVol));
  t.pdv=dv;
  t.base=dv->drv_offset;
  res=GsRecoverVol(&t,dv->size,root,list,force);
  if (res) {
    DskCacheInvalidate(dv);
    if (GsAttach(drv_let)) {
      if (GsCheck(GsVol(drv_let)))
	"The log has damage in it.  The files that can be read are there to\n"
	      "copy out.\n";
    } else
      "GlassSea: the head is written, but drive %C would not attach\n",drv_let;
  }
  return res;
}
#endif
