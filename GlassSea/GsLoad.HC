//Loads GlassSea into the Adam task, starts serving every GlassSea partition
//and, when TempleOS was booted from one, records that the boot succeeded.
//One line in MakeHome.HC runs this at every boot.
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
#endif

Cd(gs_load_dir);;
Free(gs_load_dir);

#ifdef FSt_GLASSSEA
GsBootOk;	//Start-up got this far: this state boots
#endif

I64 gs_loaded;	//Its existence tells the installer the library is all there
gs_loaded=1;
