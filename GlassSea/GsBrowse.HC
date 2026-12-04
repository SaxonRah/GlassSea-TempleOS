//GlassSea history, to click through.
//
//  GsBrowse;                               //Every snapshot of this drive
//  GsHist(GsVol('C'),"/Kernel/KMain.HC.Z"); //The snapshots in which one file changed
//
//Both print into the window they are run in. Words in brackets are links:
//[files] lists a snapshot's directory, [changes] says what changed in it,
//[boot once] makes the next boot run it, read-only, without rolling back,
//[lines] shows a file's changes line by line, [old], [new] and [open] open
//a version of a file, [roll back] asks and then makes a snapshot current.
//What a link opens is a window of its own; ESC closes it.
//
//Needs GsDrv.HC: the links go through the snapshot directories under /.snap.

U8 gs_br_let;		//What GsBrowseLine() needs to know about the two sides
U8 *gs_br_a,*gs_br_b;
I64 gs_br_cnt;

U0 GsBrowseLine(U8 *kind,U8 *prefix,CGsEntry *e,U8 *slash)
{//One changed file, with links to both versions and to the line-by-line diff.
  U8 *path=MStrPrint("%s%s",prefix,e->name);
  gs_br_cnt++;
  "%s %s%s",kind,path,slash;
  if (!*slash) {
    "\n ";
    if (*kind!='A')
      " $$LK,\"[old]\",A=\"FI:%C:/.snap/%s/%s\"$$",gs_br_let,gs_br_a,path;
    if (*kind!='D') {
      if (StrCmp(gs_br_b,"head"))
	" $$LK,\"[new]\",A=\"FI:%C:/.snap/%s/%s\"$$",gs_br_let,gs_br_b,path;
      else
	" $$LK,\"[new]\",A=\"FI:%C:/%s\"$$",gs_br_let,path;
    }
    if (*kind=='M')
      " $$MA-X+PU,\"[lines]\",LM=\"GsDiffFile(GsVol(%d),\\\"/%s\\\",\\\"%s\\\",\\\"%s\\\");View;\\n\"$$",
	    gs_br_let,path,gs_br_a,gs_br_b;
  }
  '\n';
  Free(path);
}

public I64 GsBrowseChg(U8 drv_let,U8 *ref_a,U8 *ref_b="head")
{//What changed from a to b on a drive, as GsDiff() shows it, with links.
//Returns how many files and directories differ.
  CGsVol *v=GsVol(drv_let);
  CGsPtr a,b;
  Bool unlock;
  if (!v) {
    "GlassSea: %C is not a GlassSea drive\n",drv_let;
    return 0;
  }
  unlock=GsLock(v);
  GsSync(v);
  if (!GsResolve(v,ref_a,&a) || !GsResolve(v,ref_b,&b)) {
    GsUnlock(v,unlock);
    return 0;
  }
  "$$PURPLE$$Drive %C: from %s to %s$$FG$$\n"
	"A=added, D=deleted, M=modified\n\n",drv_let,ref_a,ref_b;
  gs_br_let=drv_let;
  gs_br_a=ref_a;
  gs_br_b=ref_b;
  gs_br_cnt=0;
  gs_diff_fp=&GsBrowseLine;
  GsDiffTree(v,&a,&b,"");
  gs_diff_fp=NULL;
  GsUnlock(v,unlock);
  if (!gs_br_cnt)
    "Nothing changed.\n";
  return gs_br_cnt;
}

public Bool GsBrowseBack(U8 drv_let,U8 *ref)
{//Ask, then make a snapshot's files current again.
  CGsVol *v=GsVol(drv_let);
  Bool res=FALSE;
  if (!v)
    return FALSE;
  "Roll every file on drive %C back to \"%s\"?\n"
	"The files as they are now are kept as the snapshot \"before rollback\".\n",
	drv_let,ref;
  if (YorN) {
    if (res=GsRollback(v,ref))
      "\nDone.  What is already loaded stays loaded until you reboot.\n";
    else
      "\nNothing was changed.\n";
  }
  return res;
}

U8 GsBrowseLet(U8 drv_let)
{//The drive meant: the one given, else the current one, else the boot drive.
  if (drv_let && GsVol(drv_let))
    return drv_let;
  if (!drv_let && GsVol(Drv2Let))
    return Drv2Let;
  if (!drv_let && GsVol(blkdev.boot_drv_let))
    return blkdev.boot_drv_let;
  "GlassSea: not a GlassSea drive\n";
  return 0;
}

public I64 GsBrowse(U8 drv_let=0)
{//Every snapshot of a drive, newest first, with links. Returns how many.
  CGsVol *v;
  CGsEntry *e;
  CGsCommit *c;
  CGsPtr p;
  I64 i,n=0;
  Bool unlock;
  if (!(drv_let=GsBrowseLet(drv_let)))
    return 0;
  v=GsVol(drv_let);
  unlock=GsLock(v);
  GsSync(v);
  e=GsSnapList(v,&n);
  MemCpy(&p,&v->commit,sizeof(CGsPtr));
  "$$PURPLE$$History of drive %C$$FG$$\n"
	"Click a word in brackets.\n"
	"ESC closes what it opens.\n\n"
	"$$PURPLE$$now$$FG$$\n  ",drv_let;
  if (n)
    "$$MA-X+PU,\"[changes]\",LM=\"GsBrowseChg(%d,\\\"%s\\\");View;\\n\"$$"
	  " since the newest snapshot\n",drv_let,e[0].name;
  else
    "no snapshots yet:\n  GsSnap(GsVol('%C'),\"name\");\n",drv_let;
  for (i=0;i<n;i++) {
    "$$PURPLE$$%s$$FG$$  %D %T\n  "
	  "$$MA-X+PU,\"[files]\",LM=\"Cd(\\\"%C:/.snap/%s\\\");Dir;View;\\n\"$$ ",
	  e[i].name,e[i].datetime,e[i].datetime,drv_let,e[i].name;
    if (i+1<n)
      "$$MA-X+PU,\"[changes]\",LM=\"GsBrowseChg(%d,\\\"%s\\\",\\\"%s\\\");View;\\n\"$$ ",
	    drv_let,e[i+1].name,e[i].name;
    "$$MA-X+PU,\"[roll back]\",LM=\"GsBrowseBack(%d,\\\"%s\\\");View;\\n\"$$\n  "
	  "$$MA-X+PU,\"[boot once]\",LM=\"GsBootOnce(\\\"%s\\\",%d);View;\\n\"$$\n",
	  drv_let,e[i].name,e[i].name,drv_let;
    if (p.addr && (c=GsLoad(v,&p,GS_COMMIT))) {//Same order as the list
      if (*c->note)
	"  %s\n",c->note;
      MemCpy(&p,&c->parent,sizeof(CGsPtr));
      Free(c);
    } else
      p.addr=0;
  }
  Free(e);
  GsUnlock(v,unlock);
  return n;
}

U0 GsHistLine(CGsVol *v,U8 *kind,U8 *path,CGsEntry *dirs,I64 n,I64 j,
	U8 *name,CDate when)
{//The file changed in snapshot j (-1: in the current files, since the newest).
  U8 drv_let=0,*here="head";
  if (gs_diff_out) {
    CatPrint(gs_diff_out,"%s %s\n",kind,name);
    return;
  }
  if (v->dv)
    drv_let=v->dv->drv_let;
  if (j<0)
    "%s now, not in a snapshot yet\n  ",kind;
  else {
    "%s %s  %D %T\n  ",kind,name,when,when;
    here=dirs[j].name;
  }
  if (drv_let) {
    while (*path=='/')
      path++;
    if (*kind!='D') {
      if (j<0)
	"$$LK,\"[open]\",A=\"FI:%C:/%s\"$$ ",drv_let,path;
      else
	"$$LK,\"[open]\",A=\"FI:%C:/.snap/%s/%s\"$$ ",drv_let,here,path;
    }
    if (*kind=='M' && j+1<n)
      "$$MA-X+PU,\"[lines]\",LM=\"GsDiffFile(GsVol(%d),\\\"/%s\\\",\\\"%s\\\",\\\"%s\\\");View;\\n\"$$ ",
	    drv_let,path,dirs[j+1].name,here;
  }
  '\n';
}

I64 GsHistU(CGsVol *v,U8 *path)
{//The history of one file or directory: the snapshots in which it was
//added (A), modified (M) or deleted (D), newest first, and whether it has
//changed since the newest. Returns the number of lines.
  CGsPtr p;
  CGsCommit *c;
  CGsEntry cur,old,*dirs;
  U8 name[144];
  CDate when=0;
  I64 n=0,k,res=0;
  Bool hc,ho;
  GsSync(v);
  dirs=GsSnapList(v,&n);
  hc=GsFindFrom(v,&v->root,path,&cur) && *cur.name;
  StrCpy(name,"head");
  MemCpy(&p,&v->commit,sizeof(CGsPtr));
  for (k=0;k<=n;k++) {//cur is the file in snapshot k-1, old in snapshot k
    c=NULL;
    ho=FALSE;
    if (k<n && (c=GsLoad(v,&p,GS_COMMIT)))
      ho=GsFindFrom(v,&c->root,path,&old) && *old.name;
    if (hc!=ho || hc && MemCmp(cur.hash,old.hash,32)) {
      if (!ho)
	GsHistLine(v,"A",path,dirs,n,k-1,name,when);
      else if (!hc)
	GsHistLine(v,"D",path,dirs,n,k-1,name,when);
      else
	GsHistLine(v,"M",path,dirs,n,k-1,name,when);
      res++;
    }
    if (c) {
      StrCpy(name,c->name);
      when=c->datetime;
      MemCpy(&p,&c->parent,sizeof(CGsPtr));
      Free(c);
    }
    MemCpy(&cur,&old,sizeof(CGsEntry));
    hc=ho;
  }
  if (!res && !gs_diff_out)
    "GlassSea: %s is not in the current files or in any snapshot\n",path;
  Free(dirs);
  return res;
}

public I64 GsHist(CGsVol *v,U8 *path)
{//See GsHistU(). This takes the drive's lock, if the volume is mounted.
  Bool lock_=GsLock(v);
  I64 res_=GsHistU(v,path);
  GsUnlock(v,lock_);
  return res_;
}
