//Loads GlassSea into the Adam task and mounts the main volume as drive Q.
//GsKInst adds a line to C:/Home/MakeHome.HC so this runs at every boot.
//To load a changed copy of the library without rebooting:
//  Adam("#include \"C:/GlassSea/GsLoad\"");
#include "C:/GlassSea/Sha256"
#include "C:/GlassSea/GlassSea"

#ifdef FSt_GLASSSEA
#include "C:/GlassSea/GsDrv"

#define GS_MAIN_VOL	"C:/GlassSea/Main.BIN.C"
#define GS_MAIN_BLKS	0x80000	//256 MB

U0 GsMainMount()
{//Create the main volume the first time, then mount it if it is not already.
  CGsVol *v;
  if (!GsVol('Q')) {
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
