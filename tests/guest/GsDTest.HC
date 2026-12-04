//Guest half of the drive test in tests/guest_test.py: a GlassSea volume
//mounted as drive R and used through ordinary TempleOS file commands.
//(R, so that a volume you have mounted yourself as Q is left alone.)
//Needs the kernel patch from kpatch.py.
#include "T:/RunId"

U8 *gd_out,*gd_o;
gd_out=MAlloc(0x100000);
gd_o=gd_out;
*gd_o=0;
gd_o+=StrLen(StrPrint(gd_o,"RUN %d\n",GS_RUN_ID));

Adam("#include \"T:/GsTLoad\";");	//Put the library under test in the Adam task

#ifdef FSt_GLASSSEA

U0 GdBlkWrites()
{//A file opened for writing is kept in memory and written whole by FClose().
  CFile *f;
  CDirEntry de;
  U8 blk[512],*buf;
  I64 seq,size,a=0,b=0,c=0,d=0,e=0;
  if (f=FOpen("R:/DB.BIN","w",10))	//Ten blocks of zeros, as Demo/Dsk/DataBase.HC starts
    FClose(f);
  if (FileFind("R:/DB.BIN",&de)) {
    a=de.size==5120;
    Free(de.full_name);
  }
  seq=GsVol('R')->seq;
  if (f=FOpen("R:/DB.BIN","w+")) {//Change one block of it
    MemSet(blk,'q',512);
    b=FBlkWrite(f,blk,3,1) && GsVol('R')->seq==seq;	//Nothing is on the disk yet
    FClose(f);
    b+=GsVol('R')->seq==seq+1;	//Now it is: one head write
  }
  if (f=FOpen("R:/DB.BIN","r")) {
    c=FBlkRead(f,blk,3,1) && blk[0]=='q' && blk[511]=='q';
    c+=FBlkRead(f,blk,2,1) && !blk[0] && !blk[511];
    c+=!FBlkRead(f,blk,10,1);	//Past the end
    FClose(f);
  }
  if (f=FOpen("R:/Seq.BIN","w")) {//No size given: it grows as it is written
    MemSet(blk,'a',512);
    FBlkWrite(f,blk);
    MemSet(blk,'b',512);
    FBlkWrite(f,blk);
    MemSet(blk,'c',512);
    FBlkWrite(f,blk);
    d=FBlkRead(f,blk,1,1) && blk[7]=='b';	//Reading back what is not written yet
    FClose(f);
  }
  if (buf=FileRead("R:/Seq.BIN",&size)) {
    d+=size==1536 && buf[0]=='a' && buf[512]=='b' && buf[1535]=='c';
    Free(buf);
  }
  if (f=FOpen("R:/Never.BIN","w")) {//Never closed: never written
    FBlkWrite(f,blk);
    e=!FileFind("R:/Never.BIN");
  }
  gd_o+=StrLen(StrPrint(gd_o,"CFILEW %d %d %d %d %d\n",a,b,c,d,e));
}

U0 GdSetup()
{
  CGsVol *v;
  U8 *text=MAlloc(8192),*buf,sum[32],hex[65];
  CDirEntry de;
  I64 i,size,seq,ok;
  if (GsVol('R'))
    GsUnmount('R');
  if (!(v=GsFmt(GS_SCRATCH "/GsD.BIN.C",16384))) {
    gd_o+=StrLen(StrPrint(gd_o,"ERROR fmt\n"));
    return;
  }
  GsClose(v);
  gd_o+=StrLen(StrPrint(gd_o,"MOUNT %c\n",GsMount(GS_SCRATCH "/GsD.BIN.C",'R')));
  GsBegin(GsVol('R'));	//The whole copy as one batch
  CopyTree("T:/Tree","R:/Tree");
  seq=GsVol('R')->seq;	//Still the freshly formatted head: nothing written yet
  ok=GsEnd(GsVol('R'));
  gd_o+=StrLen(StrPrint(gd_o,"BATCH %d %d\n",seq,ok));
  FileWrite("R:/New.TXT","direct",6);
  *text=0;
  for (i=0;i<200;i++)
    CatPrint(text,"GlassSea is a sea of glass. ");
  FileWrite("R:/Z.TXT.Z",text,StrLen(text));
  if (buf=FileRead("R:/Z.TXT.Z",&size)) {
    Sha256(buf,size,sum);
    gd_o+=StrLen(StrPrint(gd_o,"ZREAD %d %s\n",size,Sha256Hex(sum,hex)));
    Free(buf);
  }
  i=FileFind("R:/Tree/Sub/Note.TXT",&de);
  if (i)
    Free(de.full_name);
  gd_o+=StrLen(StrPrint(gd_o,"FIND %d %d\n",i,FileFind("R:/Tree/Nope.TXT")));
  Free(text);
}

I64 GdCnt(CDirEntry *tmpde)
{//Count files in a FilesFind() result.
  I64 res=0;
  while (tmpde) {
    if (tmpde->attr&RS_ATTR_DIR)
      res+=GdCnt(tmpde->sub);
    else
      res++;
    tmpde=tmpde->next;
  }
  return res;
}

U0 GdSnapDirs()
{//Snapshots as directories under /.snap, and the line-by-line diff.
  CDirEntry *tmpde,*de;
  U8 *buf,*out=CAlloc(4096),*p;
  I64 size,a,b,c;
  a=FileFind("R:/.snap/drive/Tree/Sub/Note.TXT");	//By directory name
  b=FileFind("R:/.snap/~2/Tree/Sub/Note.TXT");		//By reference: two snapshots back
  c=FileFind("R:/.snap/nope/Tree/Sub/Note.TXT");
  gd_o+=StrLen(StrPrint(gd_o,"SNAPFIND %d %d %d\n",a,b,c));
  a=0;
  if (buf=FileRead("R:/.snap/drive/Tree/Sub/Note.TXT",&size)) {
    a=size==15 && !MemCmp(buf,"plain text file",15);
    Free(buf);
  }
  b=Cd("R:/.snap/drive/Tree");
  c=FileFind("Sub/Note.TXT");
  gd_o+=StrLen(StrPrint(gd_o,"SNAPREAD %d %d %d %s\n",a,b,c,Fs->cur_dir));
  Cd("R:/");
  a=FileWrite("R:/.snap/drive/Hack.TXT","x",1);	//All three must be refused
  b=DirMk("R:/.snap/drive/NewDir");
  c=Del("R:/.snap/drive/Tree/Text.TXT");
  gd_o+=StrLen(StrPrint(gd_o,"SNAPWRITE %d %d %d\n",a,b,c));
  a=0;	//.snap is not listed in the root
  tmpde=FilesFind("R:/*");
  for (de=tmpde;de;de=de->next)
    if (!StrCmp(de->name,".snap"))
      a++;
  DirTreeDel(tmpde);
  gd_o+=StrLen(StrPrint(gd_o,"SNAPLIST %d",a));
  tmpde=FilesFind("R:/.snap/*",FUF_JUST_DIRS);
  for (de=tmpde;de;de=de->next)
    if (*de->name!='.')
      gd_o+=StrLen(StrPrint(gd_o," %s",de->name));
  DirTreeDel(tmpde);
  gd_o+=StrLen(StrPrint(gd_o,"\n"));
  FileWrite("R:/L.TXT","a\nB\nc\nd\ne\n",10);
  gs_diff_out=out;
  a=GsDiffFile(GsVol('R'),"/L.TXT","drive");
  b=GsDiffFile(GsVol('R'),"/Tree/Text.TXT","drive");
  gs_diff_out=NULL;
  for (p=out;*p;p++)
    if (*p=='\n')
      *p='|';
  gd_o+=StrLen(StrPrint(gd_o,"DIFFFILE %d %d %s\n",a,b,out));
  *out=0;	//History of a changed file, a deleted one, and one that never was
  gs_diff_out=out;
  a=GsHist(GsVol('R'),"/L.TXT");
  CatPrint(out,"; ");
  b=GsHist(GsVol('R'),"/Tree/Sub/Note.TXT");
  CatPrint(out,"; ");
  c=GsHist(GsVol('R'),"/Nope.TXT");
  gs_diff_out=NULL;
  for (p=out;*p;p++)
    if (*p=='\n')
      *p='|';
  gd_o+=StrLen(StrPrint(gd_o,"HIST %d %d %d %s\n",a,b,c,out));
  a=GsDiffFile(GsVol('R'),"/L.TXT","after_del");	//A directory name as a reference
  Silent;
  b=GsBrowse('R');		//The clickable pages: that they run, and what they count
  c=GsBrowseChg('R',"drive","after_del");
  Silent(OFF);
  gd_o+=StrLen(StrPrint(gd_o,"BROWSE %d %d %d\n",a,b,c));
  Free(out);
}

U0 GdRest()
{
  CDirEntry *tmpde;
  CFile *f;
  U8 *blk=MAlloc(512);
  I64 ok;
  Del("R:/New.TXT");
  FileWrite("R:/L.TXT","a\nb\nc\nd\n",8);
  GsSnap(GsVol('R'),"drive");
  DelTree("R:/Tree/Sub/Deep");
  Del("R:/Tree/Sub/*");
  tmpde=FilesFind("R:/*",FUF_RECURSE|FUF_JUST_FILES);
  gd_o+=StrLen(StrPrint(gd_o,"COUNT %d\n",GdCnt(tmpde)));
  DirTreeDel(tmpde);
  ok=0;
  if (f=FOpen("R:/Tree/Text.TXT","r")) {//Block reads
    if (FBlkRead(f,blk,0,1) && !MemCmp(blk,"GlassSea is",11))
      ok=1;
    FClose(f);
  }
  gd_o+=StrLen(StrPrint(gd_o,"CFILE %d\n",ok));
  GsSnap(GsVol('R'),"after del");
  FileWrite("R:/X.TXT","x",1);
  GsSnap(GsVol('R'),"after del");	//Same name twice
  GdSnapDirs;
  Copy("R:/Tree/Hello.HC",GS_SCRATCH "/GsBack.HC");
  GdBlkWrites;
  Cd(GS_SCRATCH);
  GsUnmount('R');
  Free(blk);
}

GdSetup;
ExeFile("R:/Tree/Hello.HC");	//Compile and run a file that lives on the drive
gd_o+=StrLen(StrPrint(gd_o,"EXE %d\n",gs_d_probe));
GdRest;
#else
gd_o+=StrLen(StrPrint(gd_o,"NOPATCH\n"));
#endif

gd_o+=StrLen(StrPrint(gd_o,"DONE\n"));
FileWrite(GS_SCRATCH "/GsDOut.TXT",gd_out,StrLen(gd_out));
GsTFlush;	//The host reads the disk, not TempleOS's cache
Free(gd_out);
"GlassSea guest drive test finished.\n";
