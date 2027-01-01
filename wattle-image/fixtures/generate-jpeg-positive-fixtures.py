"""Explicit offline fixture generator. Requires cjpeg, ImageMagick, C compiler
and the exact unmodified STB snapshot. Use a fresh scratch directory, not the
source tree. Normal package checks consume only the committed corpora.
Usage: python generate-jpeg-positive-fixtures.py SCRATCH ORIGINAL_STB_DIRECTORY
"""
if not __debug__:
    raise SystemExit("This generator requires Python assertions; disable optimization")

from pathlib import Path
import subprocess,struct,hashlib,sys
r=Path(sys.argv[1]).resolve()
r.mkdir(parents=True,exist_ok=False)
original=Path(sys.argv[2]).resolve()
assert hashlib.sha256((original/"stb_image.h").read_bytes()).hexdigest()=="594c2fe35d49488b4382dbfaec8f98366defca819d916ac95becf3e75f4200b3"
reference=r/"stb-jpeg-fixture-reference"
subprocess.run(["cc","-O3","-DNDEBUG","-I",str(original),str(Path(__file__).resolve().parent/"stb-jpeg-fixture-reference.c"),"-lm","-o",str(reference)],check=True)
w,h=37,29
rgb=bytes(c for y in range(h) for x in range(w) for c in ((x*17+y*31)%256,(x*7+y*47)%256,(x*53+y*13)%256))
(r/'source.ppm').write_bytes(f'P6\n{w} {h}\n255\n'.encode()+rgb)
(r/'source.pgm').write_bytes(f'P5\n{w} {h}\n255\n'.encode()+bytes((x*7+y*11)%256 for y in range(h) for x in range(w)))
cases=[]
for sampling in ('1x1','2x1','2x2','4x1'):
 for progressive in (False,True):
  for restart in (False,True):
   name=f'color-{sampling}-{"progressive" if progressive else "baseline"}-{"restart" if restart else "plain"}'
   cmd=['cjpeg','-quality','89','-sample',sampling]
   if progressive:cmd+=['-progressive']
   if restart:cmd+=['-restart','2B']
   cmd+=['-outfile',str(r/(name+'.jpg')),str(r/'source.ppm')]
   subprocess.run(cmd,check=True)
   cases.append(name)
for progressive in (False,True):
 name='gray-'+('progressive' if progressive else 'baseline')
 cmd=['cjpeg','-quality','91','-grayscale']
 if progressive:cmd+=['-progressive']
 subprocess.run(cmd+['-outfile',str(r/(name+'.jpg')),str(r/'source.pgm')],check=True)
 cases.append(name)
for progressive in (False,True):
 name='cmyk-'+('progressive' if progressive else 'baseline')
 subprocess.run(['magick',str(r/'source.ppm'),'-colorspace','CMYK','-sampling-factor','1x1','-interlace','Plane' if progressive else 'None','-quality','90',str(r/(name+'.jpg'))],check=True)
 cases.append(name)
data=bytearray()
for name in cases:
 p=r/(name+'.jpg'); encoded=p.read_bytes()
 raw=subprocess.check_output([str(reference),str(p)])
 width,height=struct.unpack('<II',raw[:8])
 rgba=raw[8:]
 assert len(rgba)==width*height*4 and rgba[3::4]==b'\xff'*(width*height)
 label=name.encode()
 data+=struct.pack('<IIIII',width,height,len(encoded),len(rgba),len(label))+label+encoded+rgba
(r/'jpeg-valid.bin').write_bytes(data)
print(len(cases),'cases',len(data),'bytes',hashlib.sha256(data).hexdigest())
