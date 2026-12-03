//Guest half of the drive test in tests/guest_test.py: a GlassSea volume
//mounted as drive Q and used through ordinary TempleOS file commands.
//Needs the kernel patch from kpatch.py.
#include "T:/RunId"

U8 *gd_out,*gd_o;
gd_out=MAlloc(0x100000);
gd_o=gd_out;
*gd_o=0;
gd_o+=StrLen(StrPrint(gd_o,"RUN %d\n",GS_RUN_ID));

#ifdef FSt_GLASSSEA
#include "T:/Sha256"
#include "T:/GlassSea"
#include "T:/GsDrv"

U0 GdSetup()
{
  CGsVol *v;
  U8 *text=MAlloc(8192),*buf,sum[32],hex[65];
  CDirEntry de;
  I64 i,size;
  if (GsVol('Q'))
    GsUnmount('Q');
  if (!(v=GsFmt("C:/Home/GsD.BIN.C",16384))) {
    gd_o+=StrLen(StrPrint(gd_o,"ERROR fmt\n"));
    return;
  }
  GsClose(v);
  gd_o+=StrLen(StrPrint(gd_o,"MOUNT %c\n",GsMount("C:/Home/GsD.BIN.C",'Q')));
  CopyTree("T:/Tree","Q:/Tree");
  FileWrite("Q:/New.TXT","direct",6);
  *text=0;
  for (i=0;i<200;i++)
    CatPrint(text,"GlassSea is a sea of glass. ");
  FileWrite("Q:/Z.TXT.Z",text,StrLen(text));
  if (buf=FileRead("Q:/Z.TXT.Z",&size)) {
    Sha256(buf,size,sum);
    gd_o+=StrLen(StrPrint(gd_o,"ZREAD %d %s\n",size,Sha256Hex(sum,hex)));
    Free(buf);
  }
  i=FileFind("Q:/Tree/Sub/Note.TXT",&de);
  if (i)
    Free(de.full_name);
  gd_o+=StrLen(StrPrint(gd_o,"FIND %d %d\n",i,FileFind("Q:/Tree/Nope.TXT")));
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
  Del("Q:/New.TXT");
  GsSnap(GsVol('Q'),"drive");
  DelTree("Q:/Tree/Sub/Deep");
  Del("Q:/Tree/Sub/*");
  tmpde=FilesFind("Q:/*",FUF_RECURSE|FUF_JUST_FILES);
  gd_o+=StrLen(StrPrint(gd_o,"COUNT %d\n",GdCnt(tmpde)));
  DirTreeDel(tmpde);
  ok=0;
  if (f=FOpen("Q:/Tree/Text.TXT","r")) {//Block reads work; block writes are refused.
    if (FBlkRead(f,blk,0,1) && !MemCmp(blk,"GlassSea is",11))
      ok=1;
    FClose(f);
  }
  f=FOpen("Q:/Tree/W.TXT","w");
  gd_o+=StrLen(StrPrint(gd_o,"CFILE %d %d\n",ok,f!=NULL));
  Copy("Q:/Tree/Hello.HC","C:/Home/GsBack.HC");
  Cd("C:/Home");
  GsUnmount('Q');
  Free(blk);
}

GdSetup;
ExeFile("Q:/Tree/Hello.HC");	//Compile and run a file that lives on the drive
gd_o+=StrLen(StrPrint(gd_o,"EXE %d\n",gs_d_probe));
GdRest;
#else
gd_o+=StrLen(StrPrint(gd_o,"NOPATCH\n"));
#endif

gd_o+=StrLen(StrPrint(gd_o,"DONE\n"));
FileWrite("C:/Home/GsDOut.TXT",gd_out,StrLen(gd_out));
Free(gd_out);
"GlassSea guest drive test finished.\n";
