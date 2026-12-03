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

U0 GdRest()
{
  CDirEntry *tmpde;
  CFile *f;
  U8 *blk=MAlloc(512);
  I64 ok;
  Del("R:/New.TXT");
  GsSnap(GsVol('R'),"drive");
  DelTree("R:/Tree/Sub/Deep");
  Del("R:/Tree/Sub/*");
  tmpde=FilesFind("R:/*",FUF_RECURSE|FUF_JUST_FILES);
  gd_o+=StrLen(StrPrint(gd_o,"COUNT %d\n",GdCnt(tmpde)));
  DirTreeDel(tmpde);
  ok=0;
  if (f=FOpen("R:/Tree/Text.TXT","r")) {//Block reads work; block writes are refused.
    if (FBlkRead(f,blk,0,1) && !MemCmp(blk,"GlassSea is",11))
      ok=1;
    FClose(f);
  }
  f=FOpen("R:/Tree/W.TXT","w");
  gd_o+=StrLen(StrPrint(gd_o,"CFILE %d %d\n",ok,f!=NULL));
  Copy("R:/Tree/Hello.HC",GS_SCRATCH "/GsBack.HC");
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
Free(gd_out);
"GlassSea guest drive test finished.\n";
