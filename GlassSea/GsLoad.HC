//Loads GlassSea into the Adam task, mounts the main volume as drive Q, and,
//when TempleOS was booted from a GlassSea partition, records that the boot
//succeeded. One line in ~/MakeHome.HC runs this at every boot.
//To load a changed copy of the library without rebooting:
//  Adam("#include \"::/GlassSea/GsLoad\"");
U8 *gs_load_dir;
gs_load_dir=DirCur;
Cd(__DIR__);;
#include "Sha256"
#include "GlassSea"

#ifdef FSt_GLASSSEA
#include "GsBootHD"
#include "GsDrv"

#define GS_MAIN_VOL	"C:/GlassSea/Main.BIN.C"
#define GS_MAIN_BLKS	0x80000	//256 MB

U0 GsMainMount()
{//On a FAT32 system with GlassSea added to it: create the main volume the
//first time, then mount it if it is not already.
  CGsVol *v;
  CDrv *dv=Let2Drv('C',FALSE);
  if (!GsVol('Q') && dv && dv->fs_type==FSt_FAT32 &&	//Only where C: is FAT32
	FileFind("C:/GlassSea",,FUF_JUST_DIRS)) {
    if (!FileFind(GS_MAIN_VOL)) {
      "GlassSea: creating " GS_MAIN_VOL "\n";
      if (v=GsFmt(GS_MAIN_VOL,GS_MAIN_BLKS))
	GsClose(v);
    }
    if (FileFind(GS_MAIN_VOL))
      GsMount(GS_MAIN_VOL,'Q');
  }
}
GsMainMount;
#endif

Cd(gs_load_dir);;
Free(gs_load_dir);

#ifdef FSt_GLASSSEA
GsBootOk;	//Start-up got this far: this state boots
#endif

I64 gs_loaded;	//Its existence tells the installer the library is all there
gs_loaded=1;
