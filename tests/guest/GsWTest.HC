//Guest half of the write test in tests/guest_test.py.
//Creates and changes volumes on the scratch drive, which the host then pulls out and checks.
#include "T:/RunId"
Adam("#include \"T:/GsTLoad\";");	//Put the library under test in the Adam task

U8 *gw_out,*gw_o;
gw_out=MAlloc(0x100000);
gw_o=gw_out;
*gw_o=0;

U0 GwReport(U8 *label,CGsVol *v)
{
  U8 hex[65];
  gw_o+=StrLen(StrPrint(gw_o,"%s %d %d %s\n",label,v->seq,v->tail,Sha256Hex(v->root.hash,hex)));
}

I64 GwRecover(U8 *name,I64 wipe)
{//Copy a volume, wipe every copy of its head (and with wipe 16, its boot
//block and all), and have GsRecover() rebuild it: 1 if the head is the one
//that was wiped.
  U8 *src=MStrPrint(GS_SCRATCH "/%s",name),*zero=CAlloc(512);
  CGsVol *a,*b;
  CFile *f;
  I64 i,res=0;
  Copy(src,GS_SCRATCH "/GsR.BIN.C");
  if (f=FOpen(GS_SCRATCH "/GsR.BIN.C","wc+")) {
    for (i=0;i<16;i++)
      if (i<wipe || i==1 || i==2 || i==8)
	FBlkWrite(f,zero,i,1);
    FClose(f);
  }
  Silent;
  i=GsRecover(GS_SCRATCH "/GsR.BIN.C");
  Silent(OFF);
  if (i) {
    a=GsOpen(src);
    b=GsOpen(GS_SCRATCH "/GsR.BIN.C");
    if (a && b)
      res=!MemCmp(&a->root,&b->root,sizeof(CGsPtr)) &&
	    !MemCmp(&a->commit,&b->commit,sizeof(CGsPtr)) &&
	    a->policy==b->policy && a->tail==b->tail && a->wrap==b->wrap &&
	    b->seq>a->seq;
    GsClose(a);
    GsClose(b);
  }
  Free(src);
  Free(zero);
  return res;
}

U0 GwRepair(CGsVol *v,CGsVol *k)
{//Damage three objects of v (a file's contents, a directory, a file's
//header) and have GsRepair() put them back from the copy k.
  CGsEntry e;
  U8 *blk=MAlloc(512);
  I64 lost,errs;
  if (GsFind(v,"/Sub/Deep/Big.BIN",&e)) {
    GsBlkRead(v,blk,e.addr+3,1);
    blk[100]^=0x5A;
    GsBlkWrite(v,blk,e.addr+3,1);
  }
  if (GsFind(v,"/Sub",&e)) {
    GsBlkRead(v,blk,e.addr+1,1);
    blk[64]^=0x5A;
    GsBlkWrite(v,blk,e.addr+1,1);
  }
  if (GsFind(v,"/Hello.HC",&e)) {
    MemSet(blk,0,512);
    GsBlkWrite(v,blk,e.addr,1);
  }
  Silent;
  errs=GsCheck(v);
  lost=GsRepair(v,k);
  errs=10*(errs>0)+GsCheck(v);	//10: damaged before, and nothing wrong after
  Silent(OFF);
  gw_o+=StrLen(StrPrint(gw_o,"REPAIR %d %d %d\n",lost,gs_rp_done,errs));
  Free(blk);
}

U0 GwBackup(CGsVol *v)
{//GsBackup(): onto an empty volume, again, onto a volume that is something
//else, and from the copy onto another empty volume (the restore).
  CGsVol *k,*k2,*f;
  I64 seq,a=0,b=0,c=1,d=0;
  if (k=GsFmt(GS_SCRATCH "/GsK.BIN.C",8192)) {
    a=GsBackup(v,k);
    seq=k->seq;
    b=GsBackup(v,k) && k->seq==seq;	//Nothing new: nothing written
    if (f=GsOpen(GS_SCRATCH "/GsF.BIN.C",TRUE)) {
      c=GsBackup(v,f);
      GsClose(f);
    }
    if (k2=GsFmt(GS_SCRATCH "/GsK2.BIN.C",8192)) {
      d=GsBackup(k,k2);
      GsClose(k2);
    }
    GwRepair(v,k);
    GsClose(k);
  }
  gw_o+=StrLen(StrPrint(gw_o,"BACKUP %d %d %d %d\n",a,b,c,d));
}

U0 GwTestMain()
{
  CGsVol *v;
  U8 *big=MAlloc(70000),*text=MAlloc(8192),*buf,sum[32],hex[65],name[64];
  CGsEntry e;
  I64 i,seq,size;
  Bool r1,r2;
  gw_o+=StrLen(StrPrint(gw_o,"RUN %d\n",GS_RUN_ID));
  for (i=0;i<70000;i++)
    big[i]=(i*13)&0xFF;
  *text=0;
  for (i=0;i<200;i++)
    CatPrint(text,"GlassSea is a sea of glass. ");

  if (!(v=GsFmt(GS_SCRATCH "/GsW.BIN.C",8192))) {
    gw_o+=StrLen(StrPrint(gw_o,"ERROR fmt\n"));
    return;
  }
  GsFileWrite(v,"/A.TXT","alpha",5);
  GsFileWrite(v,"/Dir/Sub/B.HC","I64 gs_w_probe=7;\n",18);
  GsFileWrite(v,"/Dir/Big.BIN",big,70000);
  GsFileWrite(v,"/Dir/Text.TXT.Z",text,StrLen(text));
  seq=v->seq;
  GsFileWrite(v,"/A.TXT","alpha",5);
  gw_o+=StrLen(StrPrint(gw_o,"NOOP %d\n",v->seq==seq));
  GsSnap(v,"one");
  GsFileWrite(v,"/A.TXT","beta",4);
  GsDel(v,"/Dir/Sub/B.HC");
  GsMkDir(v,"/New/Empty");
  GsFileWrite(v,"/Dir/Sub2/C.TXT","c",1);
  GsSnap(v,"two","why two: Sub2 and New");
  gw_o+=StrLen(StrPrint(gw_o,"DIFF\n"));
  gs_diff_out=gw_o;
  GsDiff(v,"one","two");
  gs_diff_out=NULL;
  gw_o+=StrLen(gw_o);
  gw_o+=StrLen(StrPrint(gw_o,"ENDDIFF\n"));
  GsPolicySet(v,GS_POLICY_EVERY_WRITE);
  GsFileWrite(v,"/P.TXT","p",1);
  GsFileWrite(v,"/Q.TXT","q",1);
  GsPolicySet(v,0);
  GsRollback(v,"one");
  if (buf=GsFileRead(v,"/A.TXT")) {
    gw_o+=StrLen(StrPrint(gw_o,"AFTERROLLBACK [%s]\n",buf));
    Free(buf);
  }
  GsFileWrite(v,"/Z.TXT","post",4);
  gw_o+=StrLen(StrPrint(gw_o,"DELMISSING %d\n",GsDel(v,"/Nope")));
  GwReport("W",v);
  GsClose(v);

  if (v=GsOpen(GS_SCRATCH "/GsW.BIN.C")) {//Read back what was written.
    if (buf=GsFileRead(v,"/Dir/Text.TXT.Z",&size)) {
      Sha256(buf,size,sum);
      gw_o+=StrLen(StrPrint(gw_o,"ZREAD %d %s\n",size,Sha256Hex(sum,hex)));
      Free(buf);
    }
    gw_o+=StrLen(StrPrint(gw_o,"READONLY %d\n",GsFileWrite(v,"/X.TXT","x",1)));
    GsClose(v);
  }

  if (v=GsFmt(GS_SCRATCH "/GsF.BIN.C",64)) {//A volume too small for the big file.
    r1=GsFileWrite(v,"/Big.BIN",big,70000);
    r2=GsFileWrite(v,"/Small.TXT","fits",4);
    gw_o+=StrLen(StrPrint(gw_o,"FULL %d %d\n",r1,r2));
    GwReport("F",v);
    GsClose(v);
  }

  if (v=GsFmt(GS_SCRATCH "/GsB.BIN.C",4096)) {//Many changes, one batch.
    GsBegin(v);
    for (i=0;i<40;i++) {
      StrPrint(name,"/D/F%02d.TXT",i);
      GsFileWrite(v,name,name,StrLen(name));
    }
    GsFileWrite(v,"/D/E/X.TXT","x",1);
    GsDel(v,"/D/F05.TXT");
    GsMkDir(v,"/M");
    gw_o+=StrLen(StrPrint(gw_o,"PENDING %d %d %d\n",GsFind(v,"/D/F06.TXT",&e),
	  GsFind(v,"/D/F05.TXT",&e),v->seq));
    gw_o+=StrLen(StrPrint(gw_o,"BATCH %d\n",GsEnd(v)));
    GwReport("B",v);
    GsClose(v);
  }

  if (v=GsFmt(GS_SCRATCH "/GsC.BIN.C",4096)) {//Churn, then reclaim the space.
    for (i=0;i<30;i++) {
      big[0]=i;
      GsFileWrite(v,"/Dir/Churn.BIN",big,20000);
    }
    GsFileWrite(v,"/Keep.TXT","keep",4);
    GsSnap(v,"a");
    for (i=30;i<40;i++) {
      big[0]=i;
      GsFileWrite(v,"/Dir/Churn.BIN",big,20000);
    }
    GsSnap(v,"b","kept through every compaction");
    size=GsLive(v);
    r1=GsCompact(v);
    gw_o+=StrLen(StrPrint(gw_o,"COMPACT %d %d\n",r1,GsLive(v)*3<size));
    seq=0;
    for (i=0;i<10;i++) {//A 2 MB volume and 600 KB a round: the log must go round
      big[0]=100+i;
      GsFileWrite(v,"/Dir/Churn.BIN",big,70000);
      big[1]=i;
      GsFileWrite(v,"/Dir/Churn.BIN",big,70000);
      GsFileWrite(v,"/Dir/Other.BIN",big,60000);
      if (v->wrap)
	seq++;
      r1=GsCompact(v,1);
      if (v->wrap)
	seq++;
    }
    big[1]=(1*13)&0xFF;
    gw_o+=StrLen(StrPrint(gw_o,"WRAPPED %d %d\n",seq>0,r1));
    GwReport("C",v);
    GsClose(v);
    big[0]=0;
  }

  Copy("T:/Gs.BIN",GS_SCRATCH "/GsH.BIN.C");	//A volume made on the host.
  if (v=GsOpen(GS_SCRATCH "/GsH.BIN.C",TRUE)) {
    GsFileWrite(v,"/Guest.TXT","from guest",10);
    GsSnap(v,"guest");
    GwReport("H",v);
    GwBackup(v);
    GsClose(v);
  } else
    gw_o+=StrLen(StrPrint(gw_o,"ERROR open host volume\n"));
  Free(big);
  Free(text);
}

GwTestMain;
gw_o+=StrLen(StrPrint(gw_o,"RECOVER %d %d %d %d %d\n",GwRecover("GsW.BIN.C",0),
      GwRecover("GsC.BIN.C",0),GwRecover("GsH.BIN.C",0),
      GwRecover("GsK.BIN.C",0),GwRecover("GsW.BIN.C",16)));
gw_o+=StrLen(StrPrint(gw_o,"DONE\n"));
FileWrite(GS_SCRATCH "/GsWOut.TXT",gw_out,StrLen(gw_out));
GsTFlush;	//The host reads the disk, not TempleOS's cache
Free(gw_out);
"GlassSea guest write test finished.\n";
