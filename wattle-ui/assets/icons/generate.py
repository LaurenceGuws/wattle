"""Explicit offline raster preparation. Ordinary builds need no tools.

Usage: python3 generate.py --output FRESH_DIRECTORY
Source SVGs are pinned beside this script. Output is one tightly packed
blob per icon, sizes in SIZES order, plus exact manifest. All source
and output files are hashed. No runtime parser or package-manager step.
"""
if not __debug__:
    raise SystemExit("This generator requires Python assertions; disable optimization")

import argparse
import hashlib
import json
from pathlib import Path
import struct
import subprocess

ROOT = Path(__file__).resolve().parent
SIZES = (16,18,20,23,24,25,27,28,30,32,35,36,40,48,64)
LUCIDE = ("search","x","plus","chevron-right","chevron-up","chevron-down","ellipsis","minus","pencil","layout-grid","clipboard","bell")
WATTLE = ("video","stop","hourglass")
DEVICON = ("git-original","neovim-original")

def digest(data):
    return hashlib.sha256(data).hexdigest()

def main():
    parser=argparse.ArgumentParser()
    parser.add_argument("--output", type=Path, required=True)
    args=parser.parse_args()
    args.output.mkdir(parents=True,exist_ok=False)
    versions={name:subprocess.check_output([name,"--version"],text=True).strip()
              for name in ("rsvg-convert","magick")}
    if not versions["rsvg-convert"].startswith("rsvg-convert version 2.63.4"):
        raise RuntimeError("unqualified rsvg-convert version")
    manifest={"sizes":SIZES,"tools":versions,"assets":[]}
    for pack,names,bpp in (("lucide",LUCIDE,1),("devicon",DEVICON,4),("wattle",WATTLE,1)):
        for name in names:
            source=ROOT/pack/(name+".svg")
            blob=bytearray()
            variants=[]
            for size in SIZES:
                png=subprocess.check_output(["rsvg-convert","--width",str(size),"--height",str(size),"--keep-aspect-ratio",str(source)])
                assert png[:8]==b"\x89PNG\r\n\x1a\n" and struct.unpack(">II",png[16:24])==(size,size)
                raw=subprocess.check_output(["magick","png:-","-depth","8","RGBA:-"],input=png)
                assert len(raw)==size*size*4
                alpha=raw[3::4]
                assert min(alpha)<255 and max(alpha)>0 and any(0<a<255 for a in alpha)
                if bpp==1:
                    assert all(raw[i:i+3]==b"\0\0\0" for i in range(0,len(raw),4))
                    pixels=alpha
                else:
                    pixels=bytearray(raw)
                    for i in range(0,len(pixels),4):
                        if pixels[i+3]==0:pixels[i:i+3]=b"\0\0\0"
                    pixels=bytes(pixels)
                variants.append({"size":size,"offset":len(blob),"bytes":len(pixels),"sha256":digest(pixels)})
                blob.extend(pixels)
            file=pack+"_"+name.replace("-","_")+".bin"
            (args.output/file).write_bytes(blob)
            manifest["assets"].append({"name":file[:-4],"format":"alpha8" if bpp==1 else "rgba8","source":str(source.relative_to(ROOT)),"source_sha256":digest(source.read_bytes()),"file":file,"bytes":len(blob),"sha256":digest(blob),"variants":variants})
    (args.output/"manifest.json").write_text(json.dumps(manifest,indent=2)+"\n")
    print(len(manifest["assets"]),"icons,",len(SIZES),"sizes,",sum(a["bytes"] for a in manifest["assets"]),"raw bytes")

if __name__=="__main__":main()
