//Loads GlassSea into the Adam task and starts serving every GlassSea
//partition. MakeHome.HC includes this at every boot, before HomeSys.HC opens
//the terminals, so that the boot drive is writable by the time anything
//runs in them. After HomeSys.HC, MakeHome.HC calls GsBootOk() to record
//that the boot succeeded.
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
#include "GsBrowse"
#endif
#include "GsRecover"
#include "GsRepair"

Cd(gs_load_dir);;
Free(gs_load_dir);
