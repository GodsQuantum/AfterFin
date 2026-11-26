#!/usr/bin/env python3
"""Regenerate all iOS icon and splash resources from the original AfterFin RGB master.
Optional design-time dependency: Pillow 12.3.0. Compilation uses committed PNGs.
"""
from pathlib import Path
from PIL import Image
ROOT=Path(__file__).resolve().parents[1]
im=Image.open(ROOT/"assets/afterfin-mark.png").convert("RGB")
assert im.size==(1024,1024)
for p in sorted((ROOT/"Resources").glob("*.png")):
    w,h=Image.open(p).size
    if p.name.startswith("Default"):
        canvas=Image.new("RGB",(w,h),(16,20,38))
        n=round(min(w,h)*.34)
        mark=im.resize((n,n),Image.Resampling.LANCZOS)
        canvas.paste(mark,((w-n)//2,(h-n)//2))
    else:canvas=im.resize((w,h),Image.Resampling.LANCZOS)
    canvas.save(p,optimize=True)
