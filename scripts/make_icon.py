#!/usr/bin/env python3
"""Generate a small original vector-style app icon as an RGBA PNG."""
import math, struct, sys, zlib
from pathlib import Path
N=1024

def shape(x,y,x0,y0,x1,y1,r):
    cx=(x0+x1)/2; cy=(y0+y1)/2
    a=abs(x-cx)-(x1-x0)/2+r; b=abs(y-cy)-(y1-y0)/2+r
    dist=math.hypot(max(a,0),max(b,0))+min(max(a,b),0)-r
    return max(0.,min(1.,.5-dist))

def blend(p,c,a):
    if a<=0: return p
    oa=p[3]/255; alpha=a+oa*(1-a)
    return tuple(round((c[i]*a+p[i]*oa*(1-a))/alpha) for i in range(3))+(round(alpha*255),)

rows=bytearray()
for y in range(N):
    rows.append(0)
    t=max(0.,min(1.,(y-70)/884))
    color=(round(30+9*t),round(135-68*t),round(246-16*t))
    for x in range(N):
        a=shape(x,y,64,64,960,960,204)
        p=color+(round(a*255),)
        outer=shape(x,y,312,178,712,846,82)
        inner=shape(x,y,345,213,679,811,52)
        p=blend(p,(245,249,255),outer)
        p=blend(p,(23,73,156),inner)
        p=blend(p,(164,217,255),shape(x,y,448,235,576,251,8))
        p=blend(p,(238,250,255),shape(x,y,431,729,593,744,8))
        # Cable/socket mark with two soft bars in the display.
        p=blend(p,(116,205,255),shape(x,y,424,438,600,480,21))
        p=blend(p,(230,250,255),shape(x,y,475,397,549,523,22))
        rows.extend(p)

def chunk(kind,data):
    return struct.pack('>I',len(data))+kind+data+struct.pack('>I',zlib.crc32(kind+data)&0xffffffff)
Path(sys.argv[1]).write_bytes(b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',N,N,8,6,0,0,0))+chunk(b'IDAT',zlib.compress(rows,9))+chunk(b'IEND',b''))
