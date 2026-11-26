#!/usr/bin/env python3
"""Generate all upstream-sized icons and splash images from a single original mark."""
from pathlib import Path
import struct,zlib
ROOT=Path(__file__).resolve().parents[1]
def tri(x,y,a,b,c):
    d=lambda u,v:(x-v[0])*(u[1]-v[1])-(u[0]-v[0])*(y-v[1])
    q=[d(a,b),d(b,c),d(c,a)]
    return not(min(q)<0<max(q))
def sample(x,y):
    if tri(x,y,(265,290),(348,242),(344,339)):return (241,251,249)
    if tri(x,y,(106,352),(244,110),(385,352)) and not tri(x,y,(183,352),(244,246),(302,352)):return (102,219,204)
    return (9,20,33)
def png(w,h,launch):
    bg=(9,20,33); mark=min(w,h)*(.34 if launch else 1)
    ox=(w-mark)/2;oy=(h-mark)/2
    raw=bytearray()
    for y in range(h):
        raw.append(0)
        for x in range(w):
            if x<ox or y<oy or x>=ox+mark or y>=oy+mark:raw.extend(bg);continue
            n=2 if w<300 else 1
            colors=[sample((x+(i+.5)/n-ox)*512/mark,(y+(j+.5)/n-oy)*512/mark) for i in range(n) for j in range(n)]
            raw.extend(round(sum(c[k] for c in colors)/len(colors)) for k in range(3))
    def chunk(t,d):return struct.pack(">I",len(d))+t+d+struct.pack(">I",zlib.crc32(t+d)&0xffffffff)
    return b"\x89PNG\r\n\x1a\n"+chunk(b"IHDR",struct.pack(">IIBBBBB",w,h,8,2,0,0,0))+chunk(b"IDAT",zlib.compress(raw,9))+chunk(b"IEND",b"")
for p in sorted((ROOT/"Resources").glob("*.png")):
    w,h=struct.unpack_from(">II",p.read_bytes(),16);p.write_bytes(png(w,h,p.name.startswith("Default")))
(ROOT/"assets/afterfin-mark.png").write_bytes(png(512,512,False))
