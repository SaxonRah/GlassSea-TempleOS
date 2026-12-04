//Guest half of tests/guest_test.py. Results go to GsOut.TXT on the scratch drive,
//which the host reads back and compares with its own view of the volume.
#include "T:/RunId"
Adam("#include \"T:/GsTLoad\";");	//Put the library under test in the Adam task

U8 *gs_out,*gs_o;
gs_out=MAlloc(0x100000);
gs_o=gs_out;
*gs_o=0;

U0 GsTestHash(U8 *label,U8 *data,I64 size)
{
  U8 sum[32],hex[65];
  Sha256(data,size,sum);
  gs_o+=StrLen(StrPrint(gs_o,"SHA %s %s\n",label,Sha256Hex(sum,hex)));
}

U0 GsTestWalk(CGsVol *v,CGsPtr *p,U8 *prefix)
{//Visit everything under a tree, loading (and so verifying) every object.
  U8 *tree,*path,*sub,*blob,hex[65];
  CGsEntry *e;
  CGsPtr q;
  I64 i,n=p->size/128;
  if (!(tree=GsLoad(v,p,GS_TREE))) {
    gs_o+=StrLen(StrPrint(gs_o,"ERROR tree %s\n",prefix));
    return;
  }
  e=tree;
  for (i=0;i<n;i++) {
    path=MStrPrint("%s%s",prefix,e[i].name);
    GsEntryPtr(&e[i],&q);
    Sha256Hex(e[i].hash,hex);
    if (e[i].attr&RS_ATTR_DIR) {
      gs_o+=StrLen(StrPrint(gs_o,"D %s/ %s\n",path,hex));
      sub=MStrPrint("%s/",path);
      GsTestWalk(v,&q,sub);
      Free(sub);
    } else {
      if (blob=GsLoad(v,&q,GS_BLOB)) {
	gs_o+=StrLen(StrPrint(gs_o,"F %s %d %s\n",path,e[i].size,hex));
	Free(blob);
      } else
	gs_o+=StrLen(StrPrint(gs_o,"ERROR blob %s\n",path));
    }
    Free(path);
  }
  Free(tree);
}

U0 GsTestText(CGsVol *v,U8 *path)
{
  I64 size;
  U8 *buf=GsFileRead(v,path,&size);
  if (buf) {
    gs_o+=StrLen(StrPrint(gs_o,"TEXT %s %d [%s]\n",path,size,buf));
    Free(buf);
  } else
    gs_o+=StrLen(StrPrint(gs_o,"ERROR read %s\n",path));
}

U0 GsTestNotes(CGsVol *v)
{//The note of every snapshot, newest first.
  CGsPtr p;
  CGsCommit *c;
  U8 *sep="";
  gs_o+=StrLen(StrPrint(gs_o,"NOTES "));
  MemCpy(&p,&v->commit,sizeof(CGsPtr));
  while (p.addr && (c=GsLoad(v,&p,GS_COMMIT))) {
    gs_o+=StrLen(StrPrint(gs_o,"%s%s",sep,c->note));
    sep="|";
    MemCpy(&p,&c->parent,sizeof(CGsPtr));
    Free(c);
  }
  gs_o+=StrLen(StrPrint(gs_o,"\n"));
}

U0 GsTestMain()
{
  CGsVol *v;
  U8 hex[65],*pat=MAlloc(1000);
  I64 i;
  gs_o+=StrLen(StrPrint(gs_o,"RUN %d\n",GS_RUN_ID));
  GsTestHash("empty","",0);
  GsTestHash("abc","abc",3);
  for (i=0;i<1000;i++)
    pat[i]=(i*7)&0xFF;
  GsTestHash("pat55",pat,55);
  GsTestHash("pat56",pat,56);
  GsTestHash("pat64",pat,64);
  GsTestHash("pat1000",pat,1000);
  Free(pat);
  if (v=GsOpen("T:/Gs.BIN")) {
    gs_o+=StrLen(StrPrint(gs_o,"HEAD %d %d %s\n",v->seq,v->tail,Sha256Hex(v->root.hash,hex)));
    GsTestNotes(v);
    GsTestWalk(v,&v->root,"");
    GsTestText(v,"/Hello.HC");
    GsTestText(v,"Sub/Note.TXT");
    GsTestText(v,"/Sub/Packed.TXT.Z");
    GsTestText(v,"/Empty.TXT");
    if (GsFileRead(v,"/Missing.TXT"))
      gs_o+=StrLen(StrPrint(gs_o,"ERROR found a missing file\n"));
    GsDir(v);
    GsDir(v,"/Sub");
    GsLog(v);
    GsExe(v,"/Hello.HC");
    GsClose(v);
  } else
    gs_o+=StrLen(StrPrint(gs_o,"ERROR open\n"));
}

U0 GsTestCheck(U8 *name)
{//GsCheck() on a volume the host made, healthy or damaged on purpose.
  CGsVol *v;
  I64 errs;
  U8 *file=MStrPrint("T:/%s",name);
  if (v=GsOpen(file)) {
    Silent;
    errs=GsCheck(v);
    Silent(OFF);
    gs_o+=StrLen(StrPrint(gs_o,"CHECK %s %d %d %d %d %d %d\n",name,errs,
	  gs_ck_cnt[0],gs_ck_cnt[GS_BLOB],gs_ck_cnt[GS_TREE],gs_ck_cnt[GS_COMMIT],
	  gs_ck_cnt[0]-gs_ck_seen));
    GsClose(v);
  } else
    gs_o+=StrLen(StrPrint(gs_o,"CHECK %s cannot open\n",name));
  Free(file);
}

GsTestMain;
GsTestCheck("Gs.BIN");
GsTestCheck("GsBad1.BIN");
GsTestCheck("GsBad2.BIN");
GsTestCheck("GsBad3.BIN");
GsTestCheck("GsSpare.BIN");	//Both head slots are noise: the spare is read
gs_o+=StrLen(StrPrint(gs_o,"EXE %d\n",gs_exe_probe));
gs_o+=StrLen(StrPrint(gs_o,"DONE\n"));
FileWrite(GS_SCRATCH "/GsOut.TXT",gs_out,StrLen(gs_out));
GsTFlush;	//The host reads the disk, not TempleOS's cache
Free(gs_out);
"GlassSea guest test finished.\n";
