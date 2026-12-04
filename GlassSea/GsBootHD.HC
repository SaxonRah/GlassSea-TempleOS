//GlassSea boot block code, with a way back from a kernel that will not start.
//
//TempleOS's own boot block code loads the kernel from a disk address that
//is patched into it. This is that code with one step added in front. Block
//4 of the volume holds a small table:
//
//  state     0 = the last boot finished
//            1 = a boot has started with the current kernel
//            2 = this boot is using the last good kernel instead
//  good_blk  where the last kernel that booted is, and
//  good_cnt  how many blocks long
//
//On each boot the code reads the table. If state is not 0 and a good
//kernel is recorded, the kernel tried last never reported success: load the
//good one and set state to 2. Otherwise set state to 1 and load the current
//kernel. Either way the table is written back before the kernel is loaded,
//so a kernel that dies at once is still caught. GsBootOk() in GsDrv.HC
//sets state back to 0 when start-up has finished.
//
//The code runs in 16-bit real mode and has 420 bytes at most. It sticks to
//the instruction forms TempleOS's assembler is known to get right there.

#define GS_KT_BLK	4	//The table's block within the volume
#define GS_KT_MAGIC	0x5347	//"GS", checked by the boot code

class CGsKernTbl
{
  U32	magic;	//'GSKT'
  U16	state,pad;
  I64	good_blk,good_cnt;
  U8	reserved[488];
};

//Assembly labels cannot be defined twice, so when this file is loaded again
//(GsLoad.HC can be, to pick up a changed library) the boot code already in
//memory stays. A change to the code below takes a reboot.
#ifndef GBHD_CODE
asm {
USE16
GBHD_CODE::

#define GBHD_START (GBHD_CODE-offset(CFAT32Boot.code))

	CLD

	MOV	AX,BOOT_HIGH_LOC_HD
	MOV	ES,AX

	CLI
	MOV	SS,AX
	MOV	SP,BOOT_STK_SIZE+MODULE_SIZE
	STI

	CALL	GBHD_GET_RIP
GBHD_GET_RIP:
	POP	BX
	SUB	BX,GBHD_GET_RIP-GBHD_START
	SHR	BX,4
	MOV	AX,CS
	ADD	AX,BX
	MOV	DS,AX
	MOV	CX,MODULE_SIZE
	XOR	SI,SI
	XOR	DI,DI
	REP_MOVSB

	MOV	AX,BOOT_HIGH_LOC_HD
	MOV	DS,AX

	DU8	0xEA;	//JMP BOOT_HIGH_LOC_HD:GBHD_HISTART
	DU16	GBHD_HISTART-GBHD_START,BOOT_HIGH_LOC_HD;

GBHD_BIOS_DRV_NUM: DU8	0;

//Patched by GsBootCodeIns(): the current kernel.
GBHD_BLK_CNT::	DU16	0;

GBHD_DAP:	DU8	16,0,1,0; //One blk at a time
GBHD_DAP_BUF:	DU16	0,0;
GBHD_DAP_BLK::	DU32	0,0;

//For reading and writing the table, at BOOT_RAM_BASE.
GBHD_TDAP:	DU8	16,0,1,0;
		DU16	0,BOOT_RAM_BASE/16;
//Patched by GsBootCodeIns(): where the table is on the disk.
GBHD_TBL_BLK::	DU32	0,0;

GBHD_HISTART:
	MOV	U8 [GBHD_BIOS_DRV_NUM-GBHD_START],DL //Passed in by BIOS

	MOV	SI,GBHD_TDAP-GBHD_START	//Read the table
	MOV	AH,0x42
	INT	0x13

	PUSH	DS
	MOV	AX,BOOT_RAM_BASE/16
	MOV	DS,AX
	MOV	AX,U16 [0]	//magic
	MOV	BX,U16 [4]	//state
	MOV	CX,U16 [8]	//good_blk, four words
	MOV	DX,U16 [10]
	MOV	SI,U16 [12]
	MOV	DI,U16 [14]
	MOV	BP,U16 [16]	//good_cnt
	POP	DS

	CMP	AX,GS_KT_MAGIC
	JNZ	@@20		//No table: just load the current kernel
	MOV	AX,1
	OR	BP,BP
	JZ	@@15		//No good kernel known yet
	OR	BX,BX
	JZ	@@15		//The last boot finished
//The kernel tried last never reported success. Load the good one.
	MOV	U16 [GBHD_DAP_BLK-GBHD_START],CX
	MOV	U16 [GBHD_DAP_BLK+2-GBHD_START],DX
	MOV	U16 [GBHD_DAP_BLK+4-GBHD_START],SI
	MOV	U16 [GBHD_DAP_BLK+6-GBHD_START],DI
	MOV	U16 [GBHD_BLK_CNT-GBHD_START],BP
	MOV	AX,2

@@15:	PUSH	DS		//Write the new state back
	MOV	BX,BOOT_RAM_BASE/16
	MOV	DS,BX
	MOV	U16 [4],AX
	POP	DS
	MOV	SI,GBHD_TDAP-GBHD_START
	MOV	AX,0x4300
	MOV	DL,U8 [GBHD_BIOS_DRV_NUM-GBHD_START]
	INT	0x13

@@20:	MOV	AX,BOOT_RAM_BASE/16	//From here on, as TempleOS does it
	MOV	ES,AX
	XOR	ECX,ECX
	MOV	CX,U16 [GBHD_BLK_CNT-GBHD_START]

@@25:	PUSH	CX	//Blk cnt

	PUSH	ES	//Buf seg
	MOV	AX,ES
	MOV	U16 [GBHD_DAP_BUF+2-GBHD_START],AX //ES:0000
	MOV	SI,GBHD_DAP-GBHD_START //DS:SI=DAP
	MOV	AH,0x42
	MOV	DL,U8 [GBHD_BIOS_DRV_NUM-GBHD_START]
	INT	0x13

	POP	AX	//ES
	ADD	AX,BLK_SIZE/16
	MOV	ES,AX
	INC	U32 [GBHD_DAP_BLK-GBHD_START]
	JNZ	@@30
	INC	U32 [GBHD_DAP_BLK+4-GBHD_START]

@@30:	POP	CX
	LOOP	@@25

	XOR	EBX,EBX
	MOV	EAX,BOOT_SRC_HARDDRV
	DU8	0xEA;	//JMP BOOT_RAM_BASE:0000
	DU16	0,BOOT_RAM_BASE/16;
GBHD_END::
#assert GBHD_END-GBHD_CODE<=sizeof(CFAT32Boot.code)
}
#endif

Bool GsKernTblRead(CGsVol *v,CGsKernTbl *t)
{
  GsBlkRead(v,t,GS_KT_BLK,1);
  return t->magic=='GSKT';
}

U0 GsKernTblWrite(CGsVol *v,CGsKernTbl *t)
{
  t->magic='GSKT';
  GsBlkWrite(v,t,GS_KT_BLK,1);
}

Bool GsBootable(CGsVol *v)
{//Does this volume's first block hold boot code (TempleOS's or this)?
  U8 *blk=MAlloc(512);
  Bool res;
  GsBlkRead(v,blk,0,1);
  res=blk[0]==OC_JMP_REL8 && blk[1]==offset(CFAT32Boot.code)-2;
  Free(blk);
  return res;
}

U0 GsBootCodeAt(CGsVol *v,CGsEntry *kern)
{//Put the boot code above into the volume's first block, pointed at a
//kernel: the blob a directory entry leads to.
  U8 *blk,*src=GBHD_CODE;
  U16 *cnt=GBHD_BLK_CNT;
  I64 *lba=GBHD_DAP_BLK,*tbl=GBHD_TBL_BLK,i;
  *cnt=(kern->size+511)>>9;
  *lba=v->base+kern->addr+1;	//A file's data follows its header block
  *tbl=v->base+GS_KT_BLK;
  blk=MAlloc(512);
  GsBlkRead(v,blk,0,1);
  blk[0]=OC_JMP_REL8;
  blk[1]=offset(CFAT32Boot.code)-2;
  blk[2]=OC_NOP;
  for (i=0;i<sizeof(CFAT32Boot.code);i++)
    if (i<GBHD_END-GBHD_CODE)
      blk[offset(CFAT32Boot.code)+i]=src[i];
    else
      blk[offset(CFAT32Boot.code)+i]=0;
  GsBlkWrite(v,blk,0,1);
  Free(blk);
}

public Bool GsBootCodeIns(CGsVol *v)
{//Point the volume's boot code at the kernel file /Kernel.BIN.C where it
//is now. Call after anything that writes or moves that file.
  CGsEntry e;
  if (!v->pdv || !GsFind(v,"/" KERNEL_BIN_C,&e) || (e.attr&RS_ATTR_DIR)) {
    "GlassSea: no /" KERNEL_BIN_C " on this partition\n";
    return FALSE;
  }
  GsBootCodeAt(v,&e);
  return TRUE;
}

public U0 GsKernGood(CGsVol *v)
{//Record the kernel file as it is now as the last good kernel, and the last
//boot as finished.
  CGsEntry e;
  CGsKernTbl *t=CAlloc(512);
  if (GsFind(v,"/" KERNEL_BIN_C,&e) && !(e.attr&RS_ATTR_DIR)) {
    GsKernTblRead(v,t);
    t->state=0;
    t->good_blk=v->base+e.addr+1;
    t->good_cnt=(e.size+511)>>9;
    GsKernTblWrite(v,t);
  }
  Free(t);
}
