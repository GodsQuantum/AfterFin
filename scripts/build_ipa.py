#!/usr/bin/env python3
"""Compile original native ARMv7 sources using Theos's clang and iOS 9.2 SDK."""
from pathlib import Path
import argparse,subprocess,tempfile,shutil,zipfile,plistlib,hashlib,struct,os
ROOT=Path(__file__).resolve().parents[1]
def run(*a):subprocess.run([str(x) for x in a],check=True)
def build(theos,output):
    sdk=theos/"sdks/iPhoneOS9.2.sdk";tc=theos/"toolchain/linux/iphone/bin"
    with tempfile.TemporaryDirectory(prefix="afterfin-") as t:
        root=Path(t);app=root/"Payload/NineFin.app";app.mkdir(parents=True)
        flags=["-target","armv7-apple-ios9.0","-isysroot",sdk,"-Os","-fobjc-arc","-fblocks","-Wno-deprecated-declarations"]
        objs=[]
        for name in ("main.m","NFDownloadManager.m","NFDownloadsController.m","AFLocalization.m","AFTransport.m"):
            o=root/(name+".o");run(tc/"clang",*flags,"-c",ROOT/name,"-o",o);objs.append(o)
        exe=app/"NineFin"
        run(tc/"clang",*flags,"-Wl,-no_uuid",*objs,*sum((["-framework",x] for x in ["UIKit","Foundation","AVKit","AVFoundation","Security","SystemConfiguration","CoreGraphics","QuartzCore","CoreFoundation","CoreMedia","MediaPlayer"]),[]),"-lobjc","-o",exe)
        run(tc/"ldid","-S"+str(ROOT/"NineFin.entitlements"),exe)
        for p in (ROOT/"Resources").iterdir():
            if p.is_file():shutil.copyfile(p,app/p.name)
            elif p.is_dir() and (p.name.endswith(".lproj") or p.name=="certificates"):shutil.copytree(p,app/p.name)
        info=plistlib.loads((app/"Info.plist").read_bytes());assert info["CFBundleIdentifier"]=="com.godsquantum.afterfin"
        b=exe.read_bytes();magic,cpu,sub,kind,count,size,_=struct.unpack_from("<7I",b);assert (magic,cpu,sub&255,kind)==(0xfeedface,12,9,2)
        off=28;minimum=None;signed=False
        for _ in range(count):
            cmd,n=struct.unpack_from("<II",b,off);assert n>=8 and off+n<=28+size
            if cmd==0x25:minimum=struct.unpack_from("<I",b,off+8)[0]
            if cmd==0x1d:
                start,sz=struct.unpack_from("<II",b,off+8);signed=sz>0 and start+sz<=len(b)
            off+=n
        assert minimum==0x90000 and signed
        output.parent.mkdir(parents=True,exist_ok=True)
        tmp=output.with_suffix(".ipa.part")
        try:
            with zipfile.ZipFile(tmp,"w") as z:
                for f in sorted(app.rglob("*")):
                    if not f.is_file():continue
                    m=zipfile.ZipInfo("Payload/NineFin.app/"+f.relative_to(app).as_posix(),(2026,11,26,0,0,0));m.create_system=3;m.external_attr=(0o100755 if f==exe else 0o100644)<<16
                    z.writestr(m,f.read_bytes(),compress_type=zipfile.ZIP_DEFLATED,compresslevel=9)
            with zipfile.ZipFile(tmp) as z:assert z.testzip() is None
            os.replace(tmp,output)
        finally:
            if tmp.exists():tmp.unlink()
        print("ARMv7 iOS9 signed PASS",output.name,output.stat().st_size,"SHA256",hashlib.sha256(output.read_bytes()).hexdigest(),"EXE",hashlib.sha256(b).hexdigest())
if __name__=="__main__":
    p=argparse.ArgumentParser();p.add_argument("--theos",type=Path,default=Path.home()/".local/share/theos");p.add_argument("--output",type=Path,default=ROOT/"packages/AfterFin_1.1.0_iphoneos-arm.ipa");a=p.parse_args();build(a.theos,a.output)
