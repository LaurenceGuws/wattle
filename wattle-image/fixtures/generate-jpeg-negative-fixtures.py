"""Generate structural negative JPEG corpus from the explicit fixture scratch.
Usage: python generate-jpeg-negative-fixtures.py SCRATCH
"""
if not __debug__:
    raise SystemExit("This generator requires Python assertions; disable optimization")

from pathlib import Path
import struct,sys
r=Path(sys.argv[1]).resolve()
baseline=(r/'color-2x2-baseline-plain.jpg').read_bytes()
progressive=(r/'color-2x2-progressive-plain.jpg').read_bytes()
restart=(r/'color-2x2-baseline-restart.jpg').read_bytes()
def parts(p):
 i=2
 while i<len(p):
  start=i
  assert p[i]==255
  while p[i]==255:i+=1
  code=p[i];i+=1
  if code==0xd9:
   yield code,start,i,i,None;return
  size=int.from_bytes(p[i:i+2],'big')
  content=i+2;end=i+size
  i=end
  entropy=None
  if code==0xda:
   while i<len(p):
    if p[i]!=255:i+=1;continue
    j=i
    while p[j]==255:j+=1
    if p[j]==0 or 0xd0<=p[j]<=0xd7:i=j+1;continue
    break
   entropy=(end,i)
  yield code,start,content,end,entropy
def first(p,code):return next(x for x in parts(p) if x[0]==code)
def mutate(p,offset,value):
 a=bytearray(p);a[offset]=value;return bytes(a)
def remove(p,part):return p[:part[1]]+p[part[3]:]
sof=first(baseline,0xc0);sos=first(baseline,0xda);dqt=first(baseline,0xdb);dht=first(baseline,0xc4)
psos=list(x for x in parts(progressive) if x[0]==0xda)
ri=next(i for i in range(len(restart)-1) if restart[i:i+2]==b'\xff\xd0')
start,end=sos[4]
cases=[
 ('no SOI',baseline[2:]),
 ('no EOI',baseline[:-2]),
 ('trailing byte',baseline+b'!'),
 ('duplicate SOF',baseline[:sof[3]]+baseline[sof[1]:sof[3]]+baseline[sof[3]:]),
 ('duplicate component id',mutate(baseline,sof[2]+9,baseline[sof[2]+6])),
 ('zero sampling',mutate(baseline,sof[2]+7,0)),
 ('12bit precision',mutate(baseline,sof[2],12)),
 ('zero height',baseline[:sof[2]+1]+b'\0\0'+baseline[sof[2]+3:]),
 ('zero quantization',mutate(baseline,dqt[2]+1,0)),
 ('missing quantization',remove(baseline,dqt)),
 ('missing Huffman',remove(baseline,dht)),
 ('invalid Huffman count',mutate(baseline,dht[2]+1,255)),
 ('invalid scan component',mutate(baseline,sos[2]+1,253)),
 ('duplicate scan component',mutate(baseline,sos[2]+3,baseline[sos[2]+1])),
 ('wrong sequential spectral band',mutate(baseline,sos[3]-2,62)),
 ('missing scan',baseline[:sos[1]]+b'\xff\xd9'),
 ('empty entropy',baseline[:start]+baseline[end:]),
 ('early EOI',baseline[:start+1]+b'\xff\xd9'),
 ('entropy missing final MCU',baseline[:start+(end-start)//2]+baseline[end:]),
 ('extra entropy',baseline[:end]+b'\x11\x22\x33'+baseline[end:]),
 ('wrong restart sequence',mutate(restart,ri+1,0xd2)),
 ('missing restart marker',restart[:ri]+restart[ri+2:]),
 ('progressive refinement without prior',mutate(progressive,psos[0][3]-1,0x21)),
 ('duplicate progressive DC scan',progressive[:psos[0][4][1]]+progressive[psos[0][1]:psos[0][4][1]]+progressive[psos[0][4][1]:]),
 ('unknown critical marker',baseline[:sos[1]]+b'\xff\xcc\x00\x02'+baseline[sos[1]:]),
]
# Widen the first quantization table and force large nonzero values.
# The resulting coefficient products exceed STB's signed-short storage.
q=dqt
quant=bytes([16|(baseline[q[2]]&15)])+b"\xff\xff"*64
large_quant=baseline[:q[1]]+b"\xff\xdb"+struct.pack(">H",len(quant)+2)+quant+baseline[q[3]:]
cases.append(("out-of-range dequantized coefficient",large_quant))
out=bytearray()
for label,encoded in cases:
 name=label.encode();out+=struct.pack('<II',len(name),len(encoded))+name+encoded
(r/'jpeg-invalid.bin').write_bytes(out)
print(len(cases),'negative cases')
