//Included by every guest test, through RunId.HC.
U0 GsTFlush()
{//TempleOS keeps the FAT block it changed last in memory. The host reads
//the disk itself, so write that block out before it looks.
  CDrv *dv=Let2Drv(GS_SLET);
  if (dv->fs_type==FSt_FAT32 && Bt(&dv->fat_blk_dirty,0)) {
    BlkWrite(dv,dv->cur_fat_blk,dv->fat1+dv->cur_fat_blk_num,1);
    if (dv->fat2!=dv->fat1)
      BlkWrite(dv,dv->cur_fat_blk,dv->fat2+dv->cur_fat_blk_num,1);
    LBtr(&dv->fat_blk_dirty,0);
  }
}
