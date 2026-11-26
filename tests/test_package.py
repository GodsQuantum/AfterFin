#!/usr/bin/env python3
import json,os,re,struct,unittest,zipfile,plistlib,urllib.request,urllib.error,hashlib
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
class TestAfterFin(unittest.TestCase):
 def test_languages(self):
    def read(p):return {json.loads(k):json.loads(v) for k,v in re.findall(r'("(?:[^"\\]|\\.)*")\s*=\s*("(?:[^"\\]|\\.)*");',p.read_text())}
    langs={l:read(ROOT/"Resources"/(l+".lproj")/"Localizable.strings") for l in ["en","fr","zh-Hans","it"]}
    fmt=lambda s:re.findall(r'%(?:%|(?:\d+\$)?[-+.#0-9]*(?:ll|l|z)?[@diufscx])',s)
    for lang,data in langs.items():
      self.assertEqual(data.keys(),langs["en"].keys())
      for k,v in data.items():self.assertEqual(fmt(k),fmt(v),(lang,k))
      for p in ROOT.glob("*.m"):
        for m in re.finditer(r'AFText\((@"(?:[^"\\]|\\.)*"(?:\s+@?"(?:[^"\\]|\\.)*")*)\)',p.read_text()):
          k="".join(json.loads('"'+x+'"') for x in re.findall(r'"((?:[^"\\]|\\.)*)"',m.group(1)));self.assertIn(k,data,(lang,p.name))
    self.assertGreaterEqual(len(langs["en"]),170)
 def test_ipa(self):
    with zipfile.ZipFile(ROOT/"packages/AfterFin_1.1.0_iphoneos-arm.ipa") as z:
      self.assertIsNone(z.testzip());p="Payload/NineFin.app/"
      d=plistlib.loads(z.read(p+"Info.plist"))
      self.assertEqual(d["CFBundleIdentifier"],"com.godsquantum.afterfin");self.assertEqual(d["MinimumOSVersion"],"9.0")
      for l in ["en","fr","zh-Hans","it"]:self.assertIn(p+l+".lproj/Localizable.strings",z.namelist())
      for icon in sorted((ROOT/"Resources").glob("Icon*.png")):
        data=z.read(p+icon.name);self.assertEqual(data,icon.read_bytes());self.assertEqual(data[25],2)
      self.assertEqual(d["CFBundleShortVersionString"],"1.1.0")
      for name,sha in {"gts-root-r4":"349dfa4058c5e263123b398ae795573c4e1313c83fe68f93556cd5e8031b3c7d","isrg-root-x1":"96bcec06264976f37460779acf28c5a7cfe8a3c0aae11a8ffcee05c0bddf08c6"}.items():
        self.assertEqual(hashlib.sha256(z.read(p+"certificates/"+name+".der")).hexdigest(),sha)
      b=z.read(p+"NineFin");self.assertEqual(struct.unpack_from("<4I",b),(0xfeedface,12,9,2))
      _,_,_,_,count,length,_=struct.unpack_from("<7I",b);off=28;minimum=None;signature=False
      for _ in range(count):
        cmd,n=struct.unpack_from("<II",b,off);self.assertGreaterEqual(n,8);self.assertLessEqual(off+n,28+length)
        if cmd==0x25:minimum=struct.unpack_from("<I",b,off+8)[0]
        if cmd==0x1d:
          i,sz=struct.unpack_from("<II",b,off+8);signature=sz>0 and i+sz<=len(b)
        off+=n
      self.assertEqual(minimum,0x90000);self.assertTrue(signature)
 def test_playback_source_contract(self):
    s=(ROOT/"main.m").read_text()
    for item in ['@"Method":@"Encode"','@"AlwaysBurnInSubtitleWhenTranscoding":wantsSubtitles?@YES:@NO','AFCodecLimit(@"VideoBitDepth",@"8")','AFCodecLimit(@"Width",@"1280")','AFCodecLimit(@"Height",@"720")','@"EnableDirectPlay":direct?@YES:@NO','@"EnableDirectStream":remux?@YES:@NO','@"EnableTranscoding":transcode?@YES:@NO','body[@"MediaSourceId"]=sourceId','body[@"SubtitleStreamIndex"]=subtitle','source[@"TranscodingUrl"]','AFSameOrigin(url,origin)','setDelegate:playerVC.playbackTrust']:
      self.assertIn(item,s)
    self.assertNotIn('@"SubtitleMethod"]=@"Encode"',s)
 def test_profile_isolation_contract(self):
    s=(ROOT/"main.m").read_text()
    for item in ['@"profile|%@|%@"','NFReadSession(NFProfileKey(server,user))','[v[@"user"] isEqual:user]','NFProfileSession(matchedServer,meta[@"user"])','[meta[@"user"] isEqual:NFUser]','NFDownloadBelongsToActiveProfile','CC_SHA256','requestToken?:@""']:
      self.assertIn(item,s)
    self.assertIn('AFDownloadVisible',(ROOT/"NFDownloadsController.m").read_text())
 def test_tls_contract(self):
    s=(ROOT/"AFTransport.m").read_text()
    for item in ['SecPolicyCreateSSL(true','SecTrustSetAnchorCertificatesOnly(checked,true)','SecTrustEvaluate(checked,&result)','kSecTrustResultUnspecified','AFSameOrigin(task.originalRequest.URL,request.URL)']:
      self.assertIn(item,s)
 @unittest.skipUnless(os.getenv("JF_API_BASE"),"Set JF_API_BASE for read-only server discovery")
 def test_live_public_info(self):
    u=os.environ["JF_API_BASE"].rstrip("/")+"/System/Info/Public"
    with urllib.request.urlopen(u,timeout=8) as r:info=json.load(r)
    self.assertTrue(info.get("Version"));print("Live Jellyfin",info["Version"])
if __name__=="__main__":unittest.main(verbosity=2)
