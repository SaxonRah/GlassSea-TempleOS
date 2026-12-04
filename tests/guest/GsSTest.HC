//Guest half of the stress part of tests/guest_test.py: the things file
//systems are known to get wrong. A GlassSea volume mounted as drive R is
//put through limits, odd sizes, many files, many snapshots, several tasks
//writing at once, and filling up and recovering over and over.
//Needs the kernel patch from kpatch.py.
#include "T:/RunId"

U8 *gx_out,*gx_o;
gx_out=MAlloc(0x100000);
gx_o=gx_out;
*gx_o=0;
gx_o+=StrLen(StrPrint(gx_o,"RUN %d\n",GS_RUN_ID));

Adam("#include \"T:/GsTLoad\";");

#ifdef FSt_GLASSSEA

U8 *gx_buf;	//Test pattern, 8 MB
I64 gx_done,gx_bad;

U0 GxFact(U8 *fmt,...)
{
  U8 *st=StrPrintJoin(NULL,fmt,argc,argv);
  gx_o+=StrLen(StrPrint(gx_o,"%s\n",st));
  Free(st);
}

I64 GxSame(U8 *name,U8 *want,I64 size)
{//1 if the file has exactly these contents.
  I64 got,res=0;
  U8 *buf=FileRead(name,&got);
  if (buf) {
    res=got==size && !MemCmp(buf,want,size);
    Free(buf);
  }
  return res;
}

U0 GxNames()
{//Limits on names, and sizes around a block.
  I64 a,b,c,i,ok=0,sizes[8];
  U8 name[128];
  sizes[0]=0;
  sizes[1]=1;
  sizes[2]=511;
  sizes[3]=512;
  sizes[4]=513;
  sizes[5]=1024;
  sizes[6]=65536;
  sizes[7]=65537;
//TempleOS names are at most 37 characters.
  a=FileWrite("R:/N234567890123456789012345678901.TXT.Z","37",2);	//37 with .Z
  b=FileFind("R:/N234567890123456789012345678901.TXT.Z");
  c=GxSame("R:/N234567890123456789012345678901.TXT.Z","37",2);
  GxFact("NAME37 %d %d %d",a!=0,b,c);
  a=FileWrite("R:/N2345678901234567890123456789012.TXT.Z","38",2);
  GxFact("NAME38 %d",a!=0);
  for (i=0;i<8;i++) {
    StrPrint(name,"R:/Size%d.BIN",i);
    FileWrite(name,gx_buf+i,sizes[i]);
    ok+=GxSame(name,gx_buf+i,sizes[i]);
  }
  GxFact("SIZES %d",ok);
}

U0 GxKinds()
{//A name that is a file, then a directory, then a file again.
  I64 a,b,c,d;
  FileWrite("R:/Kind","file",4);
  Del("R:/Kind");
  a=DirMk("R:/Kind");
  b=FileWrite("R:/Kind/In.TXT","inside",6)!=0;
  DelTree("R:/Kind");
  c=FileWrite("R:/Kind","file again",10)!=0;
  d=GxSame("R:/Kind","file again",10) && !FileFind("R:/Kind/In.TXT");
  GxFact("KINDS %d %d %d %d",a,b,c,d);
//Writing a file where a directory is, and a directory where a file is,
//must be refused and leave what was there.
  DirMk("R:/IsDir");
  FileWrite("R:/IsDir/Keep.TXT","keep",4);
  a=FileWrite("R:/IsDir","clobber",7)!=0;
  b=GxSame("R:/IsDir/Keep.TXT","keep",4);
  c=DirMk("R:/Kind");
  d=GxSame("R:/Kind","file again",10);
  GxFact("CLOBBER %d %d %d %d",a,b,c,d);
  Silent;	//And a file is not a place to put files in
  a=GsFileWrite(GsVol('R'),"/Kind/Below.TXT","x",1);
  b=GsMkDir(GsVol('R'),"/Kind/Below");
  Silent(OFF);
  GxFact("UNDERFILE %d %d %d",a,b,GxSame("R:/Kind","file again",10));
}

U0 GxMany()
{//Many files in one directory, deep directories, one big file.
  CDirEntry *tmpde,*de;
  U8 name[256];
  I64 i,n=0,ok=0,t0=cnts.jiffies;
  DirMk("R:/Many");
  GsBegin(GsVol('R'));
  for (i=0;i<1500;i++) {
    StrPrint(name,"R:/Many/F%04d.TXT",i);
    FileWrite(name,gx_buf+i,i%700);
  }
  GsEnd(GsVol('R'));
  GsSnap(GsVol('R'),"many");
  for (i=0;i<60;i++) {//Then one at a time, each a write of the whole directory
    StrPrint(name,"R:/Many/F%04d.TXT",i*25);
    FileWrite(name,gx_buf+i+1,900+i);
  }
  tmpde=FilesFind("R:/Many/*");
  for (de=tmpde;de;de=de->next)
    if (*de->name!='.')
      n++;
  DirTreeDel(tmpde);
  for (i=0;i<1500;i+=7) {
    StrPrint(name,"R:/Many/F%04d.TXT",i);
    if (i%25)
      ok+=GxSame(name,gx_buf+i,i%700);
    else
      ok+=GxSame(name,gx_buf+i/25+1,900+i/25);
  }
  GxFact("MANY %d %d %d",n,ok,(cnts.jiffies-t0)/JIFFY_FREQ);
  StrCpy(name,"R:/Deep");
  for (i=0;i<16;i++) {
    DirMk(name);
    CatPrint(name,"/L%d",i);
  }
  DirMk(name);
  CatPrint(name,"/Leaf.TXT");
  FileWrite(name,"bottom",6);
  GxFact("DEEP %d %d",GxSame(name,"bottom",6),StrLen(name));
  FileWrite("R:/Big.BIN",gx_buf,0x600000);
  GxFact("BIG %d",GxSame("R:/Big.BIN",gx_buf,0x600000));
}

U0 GxTask(I64 id)
{//One of several tasks writing at the same time.
  U8 name[64],text[64];
  I64 i;
  for (i=0;i<40;i++) {
    StrPrint(name,"R:/Conc/T%d_%02d.TXT",id,i);
    StrPrint(text,"task %d file %d",id,i);
    if (!FileWrite(name,text,StrLen(text)))
      gx_bad++;
    if (i%8==id)
      Yield;
  }
  gx_done++;
}

U0 GxConc()
{
  U8 name[64],text[64];
  I64 i,id,ok=0,snaps=0;
  DirMk("R:/Conc");
  gx_done=0;
  gx_bad=0;
  for (id=0;id<4;id++)
    Spawn(&GxTask,id,"GlassSea stress");
  while (gx_done<4) {//Meanwhile: snapshots, and a directory listing
    GsSnap(GsVol('R'),"while writing");
    snaps++;
    DirTreeDel(FilesFind("R:/Conc/*"));
    Sleep(20);
  }
  for (id=0;id<4;id++)
    for (i=0;i<40;i++) {
      StrPrint(name,"R:/Conc/T%d_%02d.TXT",id,i);
      StrPrint(text,"task %d file %d",id,i);
      ok+=GxSame(name,text,StrLen(text));
    }
  GxFact("CONC %d %d %d",ok,gx_bad,snaps>0);
}

U0 GxSnaps()
{//Hundreds of snapshots of one file; then history, and a bounded diff.
  CGsVol *v=GsVol('R');
  U8 text[64],*out=CAlloc(4096);
  I64 i,a,b,c,t0=cnts.jiffies;
  GsPolicySet(v,GS_POLICY_EVERY_WRITE);
  for (i=0;i<300;i++) {
    StrPrint(text,"version %d\n",i);
    FileWrite("R:/Ver.TXT",text,StrLen(text));
  }
  GsPolicySet(v,0);
  a=GxSame("R:/.snap/~0/Ver.TXT","version 299\n",12);
  b=GxSame("R:/.snap/~299/Ver.TXT","version 0\n",10);
  Silent;
  c=GsHist(v,"/Ver.TXT");
  Silent(OFF);
  GxFact("SNAPS %d %d %d %d",a,b,c,(cnts.jiffies-t0)/JIFFY_FREQ);
//A report must not run past its buffer however much has changed.
  GsBegin(v);
  for (i=1000;i<1400;i++) {
    StrPrint(text,"R:/Many/F%04d.TXT",i);
    FileWrite(text,"changed",7);
  }
  GsEnd(v);
  gs_diff_out=out;
  gs_diff_room=2000;
  gs_diff_cut=0;
  Silent;
  GsDiff(v,"many");	//460 files have changed since
  Silent(OFF);
  gs_diff_out=NULL;
  gs_diff_room=-1;
  GxFact("DIFFCUT %d %d",StrLen(out)<=2000,gs_diff_cut>0);
  Free(out);
}

U0 GxFull()
{//Fill a small volume, empty it, compact, over and over.
  CGsVol *v;
  U8 name[64];
  I64 round,i,wrote=0,refused=0,compacted=0,errs=0,first=0;
  if (GsVol('S'))
    GsUnmount('S');
  v=GsFmt(GS_SCRATCH "/GsS2.BIN.C",0x1800);	//3 MB
  GsClose(v);
  GsMount(GS_SCRATCH "/GsS2.BIN.C",'S');
  for (round=0;round<8;round++) {
    Silent;
    for (i=0;i<200;i++) {
      StrPrint(name,"S:/F%03d.BIN",i);
      if (FileWrite(name,gx_buf+round+i,30000+i*7))
	wrote++;
      else {
	refused++;
	if (!first)
	  first=i;
	i=200;
      }
    }
    if (round&1)
      GsSnap(GsVol('S'),"full");
    Del("S:/F*");
    compacted+=GsCompactDrv('S',1);
    errs+=GsCheck(GsVol('S'));
    Silent(OFF);
  }
  GxFact("FULL %d %d %d %d",refused,compacted,errs,wrote>8*30);
  GsUnmount('S');
}

U0 GxMain()
{
  CGsVol *v;
  I64 i;
  gx_buf=MAlloc(0x800000);
  for (i=0;i<0x800000;i++)
    gx_buf[i]=i*31+i>>11;
  if (GsVol('R'))
    GsUnmount('R');
  if (!(v=GsFmt(GS_SCRATCH "/GsX.BIN.C",0x20000))) {	//64 MB
    GxFact("ERROR fmt");
    return;
  }
  GsClose(v);
  GsMount(GS_SCRATCH "/GsX.BIN.C",'R');
  GxNames;
  GxKinds;
  GxMany;
  GxConc;
  GxSnaps;
  Silent;
  i=GsCheck(GsVol('R'));
  Silent(OFF);
  GxFact("CHECK %d",i);
  GsUnmount('R');
  GxFull;
  Free(gx_buf);
}

GxMain;
#else
gx_o+=StrLen(StrPrint(gx_o,"NOPATCH\n"));
#endif

gx_o+=StrLen(StrPrint(gx_o,"DONE\n"));
FileWrite(GS_SCRATCH "/GsXOut.TXT",gx_out,StrLen(gx_out));
GsTFlush;	//The host reads the disk, not TempleOS's cache
Free(gx_out);
"GlassSea guest stress test finished.\n";
