#!/usr/bin/env python3
"""Encode exact Unicode 17 Script and Script_Extensions (UAX24 rev39)."""
from pathlib import Path
import hashlib
import json
import struct
import sys

src, out = map(Path, sys.argv[1:3])
out.mkdir(parents=True, exist_ok=True)
pins = {
    "PropertyValueAliases.txt":"64e9a5f76f7a1e8b5a47d6a1f9a26522a251208f5276bdfa1559dac7cf2e827a",
    "ScriptExtensions.txt":"ec2107e58825a1586acee8e0911ce18260394ac8b87e535ca325f1ccbeb06bc6",
    "Scripts.txt":"9f5e50d3abaee7d6ce09480f325c706f485ae3240912527e651954d2d6b035bf",
}
for f,h in pins.items():
    if hashlib.sha256((src/f).read_bytes()).hexdigest()!=h:
        raise SystemExit("pinned Unicode input identity differs: "+f)

def rows(name):
    for line in (src/name).read_text().splitlines():
        line=line.split("#",1)[0].strip()
        if line:yield [x.strip() for x in line.split(";")]
tags=sorted({r[1] for r in rows("PropertyValueAliases.txt") if r[0]=="sc"})
ids={tag:i for i,tag in enumerate(tags)}
aliases={alias:ids[r[1]] for r in rows("PropertyValueAliases.txt") if r[0]=="sc" for alias in r[1:] if alias}
assert len(tags)<=256 and all(len(t)==4 and t.isalpha() for t in tags)
def bounds(r):
    a,_,b=r.partition("..")
    return int(a,16),int(b or a,16)
primary=bytearray([ids["Zzzz"]])*0x110000
for r,name in rows("Scripts.txt"):
    a,b=bounds(r);primary[a:b+1]=bytes([aliases[name]])*(b-a+1)
# Script_Extensions defaults to the singleton Script value, not a
# wildcard. Explicit SCX sets replace that default even for explicit Sc.
sets={tuple([i]):i for i in range(len(tags))}
extensions=list(sets)
ext_ids=bytearray(primary)
for r,names in rows("ScriptExtensions.txt"):
    v=tuple(sorted(aliases[n] for n in names.split()))
    if v not in sets:sets[v]=len(extensions);extensions.append(v)
    a,b=bounds(r)
    # SCX set indices can exceed a byte, use Python integers for this pass.
    if isinstance(ext_ids,bytearray):ext_ids=list(ext_ids)
    ext_ids[a:b+1]=[sets[v]]*(b-a+1)
records=sorted(set(zip(primary,ext_ids)))
record_ids={v:i for i,v in enumerate(records)}
assert len(records)<=65536
width=1 if len(records)<=256 else 2
def encode(values,w):
    return bytes(values) if w==1 else struct.pack("<%dH"%len(values),*values)
raw=encode([record_ids[v] for v in zip(primary,ext_ids)],width)
choices=[]
for shift in range(5,10):
    pages={}
    ix=[]
    n=(1<<shift)*width
    for i in range(0,len(raw),n):
        page=raw[i:i+n]
        ix.append(pages.setdefault(page,len(pages)))
    iw=1 if len(pages)<=256 else 2
    table=encode(ix,iw)+b"".join(pages)
    choices.append((len(table),shift,iw,len(ix),table))
size,shift,iw,count,data=min(choices,key=lambda x:x[0])
(out/"script-properties.bin").write_bytes(data)
flat=[]
offsets=[]
for ext in extensions:
    offsets.append((len(flat),len(ext)))
    flat.extend(ext)
assert len(flat)<65536 and max(n for _,n in offsets)<256
digest=hashlib.sha256()
for a,b in zip(primary,ext_ids):
    ext=extensions[b]
    digest.update(bytes([a,len(ext),*ext]))
lines=[
    "//! Generated Unicode 17.0.0 script property data.",
    "/// Version-bound script IDs with exact ISO 15924 aliases.",
    "pub const Script = enum(u8) { "+", ".join(t.lower() for t in tags)+" };",
    "/// ISO 15924 canonical short tags, in Script ID order.",
    "pub const tags = [_][4]u8{ "+", ".join('"'+t+'".*' for t in tags)+" };",
    "/// Exact data lookup bounds.",
    f"pub const page_shift = {shift};",
    "/// Width of a generated page index in bytes.",
    f"pub const page_width = {iw};",
    "/// Width of a generated property-record index in bytes.",
    f"pub const record_width = {width};",
    "/// Extent of the first lookup level.",
    f"pub const page_bytes = {count*iw};",
    "/// Complete property-table byte extent.",
    f"pub const property_bytes = {size};",
    "/// SHA-256 of canonical per-codepoint primary and extension IDs.",
    f'pub const property_digest = "{digest.hexdigest()}";',
    "/// One primary script and the exact borrowed extension-set extent.",
    "pub const Record = struct { primary: Script, start: u16, len: u8 };",
    "/// Deduplicated script extension lists.",
    "pub const extensions = [_]Script{ "+", ".join("."+tags[i].lower() for i in flat)+" };",
    "/// Deduplicated primary/extension combinations.",
    "pub const records = [_]Record{",
]
for a,b in records:
    first,n=offsets[b]
    lines.append(f"    .{{ .primary = .{tags[a].lower()}, .start = {first}, .len = {n} }},")
lines.append("};")
(out/"script_tables.zig").write_text("\n".join(lines)+"\n")
meta={"unicode":"17.0.0","uax24_revision":39,"input_sha256":pins,
      "scripts":len(tags),"extension_sets":len(extensions),"records":len(records),
      "lookup_bytes":size,"page_shift":shift,"page_width":iw,"record_width":width,
      "inventory_sha256":digest.hexdigest(),
      "output_sha256":{p.name:hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(out.iterdir()) if p.is_file() and p.name!="script-manifest.json"}}
(out/"script-manifest.json").write_text(json.dumps(meta,indent=2)+"\n")
print(json.dumps(meta,indent=2))
