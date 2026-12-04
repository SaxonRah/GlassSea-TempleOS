//Guest half of the partition test in tests/guest_test.py: a GlassSea
//partition (GS_PART, normally D). It only touches its GsTest directory.
#include "T:/RunId"
Adam("#include \"T:/GsTLoad\";");	//Put the library under test in the Adam task

U8 *gp_out,*gp_o;
gp_out=MAlloc(0x100000);
gp_o=gp_out;
*gp_o=0;
gp_o+=StrLen(StrPrint(gp_o,"RUN %d\n",GS_RUN_ID));

#ifdef FSt_GLASSSEA
Bool gp_have=GsVol(GS_PART)!=NULL;

U0 GpMain()
{
  CGsVol *v=GsVol(GS_PART);
  CFile *f;
  U8 *text=MAlloc(8192),*buf,*blk=MAlloc(512),sum[32],hex[65],name[64];
  I64 i,size,ok=0;
  gp_o+=StrLen(StrPrint(gp_o,"PART %d\n",Let2Drv(GS_PART)->bd->type==BDT_ATA));
  if (FileFind(GS_PDIR,,FUF_JUST_DIRS))
    DelTree(GS_PDIR);
  GsBegin(v);
  CopyTree("T:/Tree",GS_PDIR);
  GsEnd(v);
  *text=0;
  for (i=0;i<200;i++)
    CatPrint(text,"GlassSea is a sea of glass. ");
  FileWrite(GS_PDIR "/Z.TXT.Z",text,StrLen(text));
  if (buf=FileRead(GS_PDIR "/Z.TXT.Z",&size)) {
    Sha256(buf,size,sum);
    gp_o+=StrLen(StrPrint(gp_o,"ZREAD %d %s\n",size,Sha256Hex(sum,hex)));
    Free(buf);
  }
  if (f=FOpen(GS_PDIR "/Text.TXT","r")) {//Block reads need the partition's offset
    if (FBlkRead(f,blk,0,1) && !MemCmp(blk,"GlassSea is",11))
      ok=1;
    FClose(f);
  }
  gp_o+=StrLen(StrPrint(gp_o,"CFILE %d\n",ok));
  StrPrint(name,"ptest %d",GS_RUN_ID);
  GsSnap(v,name);
  gp_o+=StrLen(StrPrint(gp_o,"P %d %d %s\n",v->seq,v->tail,Sha256Hex(v->root.hash,hex)));
  Free(text);
  Free(blk);
}

if (gp_have) {
  GpMain;
  ExeFile(GS_PDIR "/Hello.HC");
} else
  gp_o+=StrLen(StrPrint(gp_o,"NOPART\n"));
if (gp_have)
  gp_o+=StrLen(StrPrint(gp_o,"EXE %d\n",gs_d_probe));
#else
gp_o+=StrLen(StrPrint(gp_o,"NOPART\n"));
#endif

gp_o+=StrLen(StrPrint(gp_o,"DONE\n"));
FileWrite(GS_SCRATCH "/GsPOut.TXT",gp_out,StrLen(gp_out));
GsTFlush;	//The host reads the disk, not TempleOS's cache
Free(gp_out);
"GlassSea guest partition test finished.\n";
