//SHA-256 (FIPS 180-4) for GlassSea.
//Everything is done in I64 and masked to 32 bits.

U32 sha256_k[64]={
0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2};

I64 ShaRor(I64 x,I64 n)
{//Rotate a 32-bit value right.
  return ((x>>n)|(x<<(32-n)))&0xFFFFFFFF;
}

U0 Sha256Blk(I64 *h,U8 *p)
{//Mix one 64-byte block into the state.
  I64 w[64],i,a,b,c,d,e,f,g,hh,t1,t2,s0,s1;
  for (i=0;i<16;i++)
    w[i]=(p[i*4]<<24)|(p[i*4+1]<<16)|(p[i*4+2]<<8)|p[i*4+3];
  for (i=16;i<64;i++) {
    s0=ShaRor(w[i-15],7)^ShaRor(w[i-15],18)^(w[i-15]>>3);
    s1=ShaRor(w[i-2],17)^ShaRor(w[i-2],19)^(w[i-2]>>10);
    w[i]=(w[i-16]+s0+w[i-7]+s1)&0xFFFFFFFF;
  }
  a=h[0]; b=h[1]; c=h[2]; d=h[3];
  e=h[4]; f=h[5]; g=h[6]; hh=h[7];
  for (i=0;i<64;i++) {
    s1=ShaRor(e,6)^ShaRor(e,11)^ShaRor(e,25);
    t1=(hh+s1+((e&f)^((~e)&g))+sha256_k[i]+w[i])&0xFFFFFFFF;
    s0=ShaRor(a,2)^ShaRor(a,13)^ShaRor(a,22);
    t2=(s0+((a&b)^(a&c)^(b&c)))&0xFFFFFFFF;
    hh=g; g=f; f=e;
    e=(d+t1)&0xFFFFFFFF;
    d=c; c=b; b=a;
    a=(t1+t2)&0xFFFFFFFF;
  }
  h[0]=(h[0]+a)&0xFFFFFFFF; h[1]=(h[1]+b)&0xFFFFFFFF;
  h[2]=(h[2]+c)&0xFFFFFFFF; h[3]=(h[3]+d)&0xFFFFFFFF;
  h[4]=(h[4]+e)&0xFFFFFFFF; h[5]=(h[5]+f)&0xFFFFFFFF;
  h[6]=(h[6]+g)&0xFFFFFFFF; h[7]=(h[7]+hh)&0xFFFFFFFF;
}

public U0 Sha256(U8 *data,I64 size,U8 *out)
{//Hash size bytes at data. out receives 32 bytes.
  I64 h[8],i,j,n=size,bits=size*8;
  U8 tail[128];
  h[0]=0x6a09e667; h[1]=0xbb67ae85; h[2]=0x3c6ef372; h[3]=0xa54ff53a;
  h[4]=0x510e527f; h[5]=0x9b05688c; h[6]=0x1f83d9ab; h[7]=0x5be0cd19;
  while (n>=64) {
    Sha256Blk(h,data);
    data+=64;
    n-=64;
  }
  MemSet(tail,0,128);
  MemCpy(tail,data,n);
  tail[n]=0x80;
  if (n<56)
    i=64;
  else
    i=128;
  for (j=0;j<8;j++)
    tail[i-1-j]=(bits>>(j*8))&0xFF;
  Sha256Blk(h,tail);
  if (i==128)
    Sha256Blk(h,tail+64);
  for (i=0;i<8;i++) {
    out[i*4]  =(h[i]>>24)&0xFF;
    out[i*4+1]=(h[i]>>16)&0xFF;
    out[i*4+2]=(h[i]>>8)&0xFF;
    out[i*4+3]=h[i]&0xFF;
  }
}

public U8 *Sha256Hex(U8 *hash,U8 *dst)
{//Write 64 hex digits plus a terminator to dst.
  I64 i;
  for (i=0;i<32;i++)
    StrPrint(dst+i*2,"%02x",hash[i]);
  return dst;
}
