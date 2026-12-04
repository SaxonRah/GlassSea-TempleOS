//Loaded by tests/torture_test.py. Works a small GlassSea volume, mounted as
//drive R, as hard and as variously as it can, for ever. The host stops the
//VM at moments of its choosing and checks what is on the disk just then.
Adam("#include \"T:/GsTLoad\"");;
#include "T:/RunId"

I64 gt_cnt[8];	//rounds, writes, failed writes, deletes, snapshots, compactions, failed ones, rollbacks

U0 GtStat()
{//Tell the host how far this has got.
  U8 *st=MStrPrint("RUN %d\n%d %d %d %d %d %d %d %d\n",GS_RUN_ID,
	gt_cnt[0],gt_cnt[1],gt_cnt[2],gt_cnt[3],gt_cnt[4],gt_cnt[5],gt_cnt[6],gt_cnt[7]);
  FileWrite(GS_SCRATCH "/GsTStat.TXT",st,StrLen(st));
  GsTFlush;	//The host reads the disk, not TempleOS's cache
  Free(st);
}

U0 GtRun()
{
  CGsVol *v;
  U8 name[64],*buf=MAlloc(0x60000);
  I64 i,k,what;
  for (i=0;i<0x60000;i++)
    buf[i]=i*7+i>>9;
  MemSet(gt_cnt,0,8*sizeof(I64));
  GsUnmount('R');
  v=GsFmt(GS_SCRATCH "/GsT.BIN.C",GS_T_BLOCKS);	//Small, so it fills and wraps quickly
  GsClose(v);
  GsMount(GS_SCRATCH "/GsT.BIN.C",'R');
  GsTFlush;
  DirMk("R:/A");
  DirMk("R:/B");
  DirMk("R:/B/Deep");
  while (TRUE) {
    gt_cnt[0]++;
    what=RandU16%20;
    v=GsVol('R');
    if (what<9) {//A file of some size, new or over an old one
      StrPrint(name,"R:/A/F%d.BIN",RandU16%30);
      gt_cnt[1]++;
      if (!FileWrite(name,buf+RandU16,RandU32%180000))
	gt_cnt[2]++;
    } else if (what<11) {
      StrPrint(name,"R:/A/F%d.BIN",RandU16%30);
      Del(name);
      gt_cnt[3]++;
    } else if (what<13) {
      GsSnap(v,"torture","one of many");
      gt_cnt[4]++;
    } else if (what<15) {//Many small files as one batch
      GsBegin(v);
      k=RandU16%20+2;
      for (i=0;i<k;i++) {
	StrPrint(name,"R:/B/Deep/S%d.TXT",RandU16%60);
	FileWrite(name,buf+RandU16,RandU16%3000);
      }
      GsEnd(v);
    } else if (what<16) {
      gt_cnt[5]++;
      if (!GsCompactDrv('R',RandU16%4+1))
	gt_cnt[6]++;
    } else if (what<17) {
      if (GsRollback(v,"~1"))
	gt_cnt[7]++;
    } else if (what<18) {
      Del("R:/B/Deep/S1*");
      gt_cnt[3]++;
    } else {
      StrPrint(name,"R:/B/D%d",RandU16%5);
      DirMk(name);
      CatPrint(name,"/In.TXT");
      FileWrite(name,buf,RandU16%900);
    }
    if (!(gt_cnt[0]%25)) {
      DocClear;
      "round %d\n",gt_cnt[0];
      GtStat;
    }
  }
}

GtRun;
