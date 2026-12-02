#!/usr/bin/env python3
"""Encode pinned UCD17 bidi properties and both official conformance suites."""
from pathlib import Path
import hashlib
import gzip
import json
import re
import struct
import sys

source = Path(sys.argv[1])
out = Path(sys.argv[2])
out.mkdir(parents=True, exist_ok=True)
pins = {
    "BidiBrackets.txt": "dadbaf38a0d0246e5b805bf8725cb81b7c621f93d030595635f5ba2c2f179428",
    "BidiCharacterTest.txt": "a3e6e905ab5afbe318a96df5401d0372a04cd73ef139ab5e3cf0ae241c255488",
    "BidiTest.txt": "888bdfc8090652272d1f859cdb00ae659e2dc6c26740be61ef1d03998a687620",
    "DerivedBidiClass.txt": "4867b4b7f0731ed1bfcd34cc6251211ff1542541fce0734b6fbda139ee80b3a4",
}
for name, digest in pins.items():
    if hashlib.sha256((source / name).read_bytes()).hexdigest() != digest:
        raise SystemExit(f"pinned Unicode input identity differs: {name}")
names = "L R AL EN ES ET AN CS NSM BN B S WS ON LRE LRO RLE RLO PDF LRI RLI FSI PDI".split()
ids = {n:i for i,n in enumerate(names)}
aliases = {"Left_To_Right":"L","Right_To_Left":"R","Arabic_Letter":"AL","European_Terminator":"ET"}
props = bytearray(0x110000)
def put(r, value):
    a, _, b = r.strip().partition("..")
    lo, hi = int(a,16), int(b or a,16)
    props[lo:hi+1] = bytes([ids[aliases.get(value,value)]])*(hi-lo+1)
raw = (source/"DerivedBidiClass.txt").read_text()
# The ordered @missing defaults precede explicit code-point entries.
for m in re.finditer(r"^# @missing: ([0-9A-F.]+); (\w+)",raw,re.M):
    put(m[1],m[2])
for l in raw.splitlines():
    l=l.split("#",1)[0].strip()
    if l:
        a,b=map(str.strip,l.split(";"))
        put(a,b)
choices=[]
for shift in range(5,10):
    pages={}
    ix=[]
    for i in range(0,len(props),1<<shift):
        p=bytes(props[i:i+(1<<shift)])
        ix.append(pages.setdefault(p,len(pages)))
    width=1 if len(pages)<=256 else 2
    data=bytes(ix) if width==1 else struct.pack("<%dH"%len(ix),*ix)
    data+=b"".join(pages)
    choices.append((len(data),shift,width,len(ix),data))
size,shift,width,count,data=min(choices,key=lambda x:x[0])
assert width==1
(out/"bidi-properties.bin").write_bytes(data)
brackets=[]
for l in (source/"BidiBrackets.txt").read_text().splitlines():
    l=l.split("#",1)[0].strip()
    if not l:continue
    a,b,c=map(str.strip,l.split(";"))
    cp=int(a,16);pair=int(b,16)
    # BD16 canonical equivalents use a single closing-bracket identity.
    if pair==0x232a:pair=0x3009
    if c=="c":pair=0x3009 if cp==0x232a else cp
    brackets.append((cp,pair,c=="o"))
assert brackets==sorted(brackets)
(out/"bidi-brackets.bin").write_bytes(b"".join(struct.pack("<IIB",a,b,o) for a,b,o in brackets))
(out/"bidi_tables.zig").write_text(
    "//! Generated from exact Unicode 17.0.0 data.\n"
    +"/// Unicode bidi class.\npub const Class = enum(u8) { "+", ".join(n.lower() for n in names)+" };\n"
    +f"/// Property lookup page shift.\npub const page_shift = {shift};\n"
    +f"/// Number of property page indices.\npub const page_count = {count};\n"
    +f"/// Exact runtime property extent.\npub const property_bytes = {size};\n"
    +f"/// Number of paired bracket records.\npub const bracket_count = {len(brackets)};\n"
    +'/// SHA-256 of the complete uncompressed property inventory.\npub const property_digest = "'+hashlib.sha256(props).hexdigest()+'";\n')
# Corpus compact streaming records: n, direction flags, expected base
# (255 for class corpus), input, expected levels (255 = removed), order.
proofs = {}
def write_proof(name, data):
    raw = bytes(data)
    packed = bytearray(gzip.compress(raw, compresslevel=9, mtime=0))
    packed[9] = 255  # deterministic OS header, independent of generator host
    (out/name).write_bytes(packed)
    proofs[name] = {"raw_bytes":len(raw), "raw_sha256":hashlib.sha256(raw).hexdigest(),
                    "compressed_bytes":len(packed), "compressed_sha256":hashlib.sha256(packed).hexdigest()}

cases=bytearray();class_count=class_runs=scalar_count=0
def levels(s):return bytes(255 if x=="x" else int(x) for x in s.split())
for l in (source/"BidiTest.txt").read_text().splitlines():
    l=l.split("#",1)[0].strip()
    if not l:continue
    if l.startswith("@Levels:"):lev=levels(l.split(":",1)[1]);continue
    if l.startswith("@Reorder:"):order=bytes(map(int,l.split(":",1)[1].split()));continue
    if l.startswith("@"):continue
    a,b=l.split(";")
    seq=bytes(ids[x] for x in a.split());mask=int(b,16)
    assert len(seq)==len(lev) and len(order)==sum(x!=255 for x in lev)
    cases+=bytes([len(seq),mask,255])+seq+lev+order
    class_count+=1;class_runs+=mask.bit_count()
write_proof("bidi-class-tests.bin.gz", cases)
cases=bytearray()
for l in (source/"BidiCharacterTest.txt").read_text().splitlines():
    l=l.split("#",1)[0].strip()
    if not l:continue
    a,b,c,d,e=l.split(";")
    seq=[int(x,16) for x in a.split()]
    lev=levels(d);order=bytes(map(int,e.split()))
    assert len(seq)==len(lev) and len(order)==sum(x!=255 for x in lev)
    cases+=bytes([len(seq),int(b),int(c)])+struct.pack("<%dI"%len(seq),*seq)+lev+order
    scalar_count+=1
write_proof("bidi-character-tests.bin.gz", cases)
# The test root admits only exact bounded decompression of these fixtures.
with (out/"bidi_tables.zig").open("a") as f:
    for name, kind in (("bidi-class-tests.bin.gz","class"),("bidi-character-tests.bin.gz","character")):
        record=proofs[name]
        f.write(f"/// Exact decoded {kind} corpus byte count.\npub const {kind}_proof_bytes = {record['raw_bytes']};\n")
        f.write(f'/// Exact decoded {kind} corpus SHA-256.\npub const {kind}_proof_sha256 = "{record["raw_sha256"]}";\n')
meta={"unicode":"17.0.0","uax9_revision":51,"input_sha256":pins,"proofs":proofs,"class_cases":class_count,"class_runs":class_runs,"character_cases":scalar_count,"property_bytes":size,"bracket_records":len(brackets),"property_inventory_sha256":hashlib.sha256(props).hexdigest(),"output_sha256":{p.name:hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(out.iterdir()) if p.is_file() and p.name!="bidi-manifest.json"}}
(out/"bidi-manifest.json").write_text(json.dumps(meta,indent=2)+"\n")
print(json.dumps(meta,indent=2))
