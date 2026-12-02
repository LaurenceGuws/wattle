#!/usr/bin/env python3
"""Generate a bounded Unicode 17 grapheme DFA from UCD, not terminal policy."""
from pathlib import Path
import hashlib
import json
import struct
import sys

# UAX29 rev47. The data encoder's names are private, not a terminal ABI.
gcb = ["Other", "CR", "LF", "Control", "Extend", "ZWJ", "Regional_Indicator",
       "Prepend", "SpacingMark", "L", "V", "T", "LV", "LVT"]
incb = ["None", "Consonant", "Extend", "Linker"]
ucd = Path(sys.argv[1])
out = Path(sys.argv[2])
out.mkdir(parents=True, exist_ok=True)

# All generator input is pinned Unicode 17.0.0 source. No network or
# rolling UCD lookup is part of generation.
expected_inputs = {'DerivedCoreProperties.txt': '24c7fed1195c482faaefd5c1e7eb821c5ee1fb6de07ecdbaa64b56a99da22c08', 'GraphemeBreakProperty.txt': 'd6b51d1d2ae5c33b451b7ed994b48f1f4dc62b2272a5831e7fd418514a6bae89', 'GraphemeBreakTest.txt': 'e2d134d2c52919bace503ebb6a551c1855fe1a1faec18478c78fff254a1793ec', 'LICENSE.txt': 'e7a93b009565cfce55919a381437ac4db883e9da2126fa28b91d12732bc53d96', 'emoji-data.txt': '2cb2bb9455cda83e8481541ecf5b6dfda66a3bb89efa3fa7c5297eccf607b72b'}
for name, digest in expected_inputs.items():
    if hashlib.sha256((ucd / name).read_bytes()).hexdigest() != digest:
        raise SystemExit(f"Unicode 17 input identity differs: {name}")


def records(name):
    for line in (ucd / name).read_text(encoding="utf-8").splitlines():
        fields = [s.strip() for s in line.split("#", 1)[0].split(";")]
        if len(fields) < 2 or not fields[0]:
            continue
        a, _, b = fields[0].partition("..")
        yield int(a, 16), int(b or a, 16), fields[1:]

props = bytearray(0x110000)
for a, b, f in records("GraphemeBreakProperty.txt"):
    props[a:b+1] = bytes([gcb.index(f[0])]) * (b-a+1)
for a, b, f in records("DerivedCoreProperties.txt"):
    if f[0] == "InCB":
        for cp in range(a, b+1):
            props[cp] |= incb.index(f[1]) << 4
for a, b, f in records("emoji-data.txt"):
    if f[0] == "Extended_Pictographic":
        for cp in range(a, b+1):
            props[cp] |= 0x40
alphabet = sorted(set(props))
assert len(alphabet) < 128
symbols = {v:i for i,v in enumerate(alphabet)}
encoded = bytes(props).translate(bytes(symbols.get(i, 0) for i in range(256)))

# State: previous GCB (or start), RI parity, EP context (0, EP Extend*,
# EP Extend* ZWJ), and InCB context (0, consonant, consonant...linker).
# A break flag is independent of successor state. UAX29 rules evaluate
# in their specified order. This is the sole rule encoder.
start = (-1, False, 0, 0)
def step(state, value):
    prev, ri, emoji, indic = state
    name = gcb[value & 15]
    prior = gcb[prev] if prev >= 0 else None
    indic_class = incb[(value >> 4) & 3]
    ep = bool(value & 0x40)
    controls = ("CR", "LF", "Control")
    if prior is None:
        br = True                               # GB1
    elif prior == "CR" and name == "LF":
        br = False                              # GB3
    elif prior in controls or name in controls:
        br = True                               # GB4/5
    elif prior == "L" and name in ("L","V","LV","LVT"):
        br = False                              # GB6
    elif prior in ("LV","V") and name in ("V","T"):
        br = False                              # GB7
    elif prior in ("LVT","T") and name == "T":
        br = False                              # GB8
    elif name in ("Extend","ZWJ","SpacingMark") or prior == "Prepend":
        br = False                              # GB9,9a,9b
    elif indic == 2 and indic_class == "Consonant":
        br = False                              # GB9c (Unicode 17)
    elif emoji == 2 and ep:
        br = False                              # GB11
    elif prior == "Regional_Indicator" and name == "Regional_Indicator" and ri:
        br = False                              # GB12/13
    else:
        br = True                               # GB999
    if name == "Regional_Indicator":
        next_ri = not ri if prior == "Regional_Indicator" else True
    else:
        next_ri = False
    if ep:
        next_emoji = 1
    elif name == "Extend" and emoji == 1:
        next_emoji = 1
    elif name == "ZWJ" and emoji == 1:
        next_emoji = 2
    else:
        next_emoji = 0
    if indic_class == "Consonant":
        next_indic = 1
    elif indic_class == "Extend":
        next_indic = indic
    elif indic_class == "Linker" and indic != 0:
        next_indic = 2
    else:
        next_indic = 0
    return br, (value & 15, next_ri, next_emoji, next_indic)

states = [start]
indices = {start:0}
rows = []
for state in states:
    row = bytearray()
    for value in alphabet:
        br, nxt = step(state, value)
        if nxt not in indices:
            indices[nxt] = len(states)
            states.append(nxt)
        row.append(indices[nxt] | (0x80 if br else 0))
    rows.append(row)
assert len(states) < 128

# Minimize equivalent future behavior, keeping start state index zero.
classes = [0] * len(states)
while True:
    keys = {}
    updated = []
    for row in rows:
        key = tuple((x & 0x80, classes[x & 127]) for x in row)
        updated.append(keys.setdefault(key, len(keys)))
    if updated == classes:
        break
    classes = updated
count = max(classes)+1
dfa = bytearray()
for k in range(count):
    row = rows[classes.index(k)]
    dfa += bytes((x & 0x80) | classes[x & 127] for x in row)
assert classes[0] == 0

# Choose the smallest exact deduplicated page representation. All lookup
# offsets are derived from generated bounds; use u16 only if needed.
choices = []
for shift in range(5,10):
    size = 1 << shift
    unique = {}
    pages = []
    for i in range(0,len(encoded),size):
        page = encoded[i:i+size]
        pages.append(unique.setdefault(page, len(unique)))
    width = 1 if len(unique) <= 256 else 2
    table = bytes(pages) if width == 1 else struct.pack("<%dH"%len(pages), *pages)
    contents = b"".join(unique)
    choices.append((len(table)+len(contents),shift,width,table,contents))
_,shift,width,page_index,page_data = min(choices,key=lambda x:x[0])
assert width == 1, "review wider table representation explicitly"
(out/"properties.bin").write_bytes(page_index+page_data)
(out/"transitions.bin").write_bytes(dfa)
# Exhaustive independent input fixture for all scalar properties.
property_digest = hashlib.sha256(props).hexdigest()

# Preserve official corpus as complete compact cases, with explicit breaks
# before each scalar. Corpus is not used to generate transitions.
test_cases = []
for line in (ucd/"GraphemeBreakTest.txt").read_text(encoding="utf-8").splitlines():
    tokens = line.split("#",1)[0].split()
    if not tokens: continue
    assert tokens[0]=="÷" and tokens[-1]=="÷"
    case = []
    for marker,cp in zip(tokens[::2],tokens[1::2]):
        assert marker in ("÷","×")
        case.append((int(cp,16),marker=="÷"))
    test_cases.append(case)
data=bytearray(struct.pack("<H",len(test_cases)))
for case in test_cases:
    assert len(case)<256
    data.append(len(case))
    for cp,br in case:
        data+=struct.pack("<I",cp | (int(br)<<31))
(out/"tests.bin").write_bytes(data)
# These IDs are stable only for the exact generated Unicode version.
# Named enum tags make invalid table indices unrepresentable normally.
names = ["other", "cr", "lf", "control", "extend", "regional_indicator",
         "prepend", "spacing_mark", "l", "v", "t", "lv", "lvt",
         "indic_consonant", "indic_extend", "indic_zwj",
         "indic_linker", "extended_pictographic"]
assert alphabet == [0, 1, 2, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 16, 36, 37, 52, 64]
(out/"tables.zig").write_text(
    "//! Generated from pinned Unicode 17.0.0 UCD by tools/generate.py.\n"
    +f"/// Shift of the two-level property lookup.\npub const page_shift = {shift};\n"
    +f"/// Number of property-page indices.\npub const page_count = {len(page_index)};\n"
    +f"/// Exact property-table byte extent.\npub const property_bytes = {len(page_index)+len(page_data)};\n"
    +f"/// Number of actual UCD property combinations.\npub const symbol_count = {len(alphabet)};\n"
    +f"/// Number of minimized streaming states.\npub const state_count = {count};\n"
    +"/// Raw UCD property combinations in generated ID order.\npub const symbols = [_]u8{ "+", ".join(map(str,alphabet))+" };\n"
    +"/// Complete uncompressed UCD property inventory SHA-256.\npub const property_digest = \""+property_digest+"\";\n"
    +"/// Version-bound exact generated property IDs.\npub const Property = enum(u8) { "+", ".join(names)+" };\n"
    +"/// Complete finite streaming state inventory.\npub const State = enum(u8) { "+", ".join("s%d"%i for i in range(count))+" };\n"
)
meta={"unicode":"17.0.0","uax29_revision":47,"alphabet":alphabet,
      "reachable_states":len(states),"minimized_states":count,
      "page_choices":[{"bytes":x[0],"shift":x[1],"index_width":x[2]} for x in choices],
      "property_bytes":len(page_index)+len(page_data),"transition_bytes":len(dfa),
      "property_inventory_sha256":property_digest,"tests":len(test_cases),"test_scalars":sum(map(len,test_cases)),
      "input_sha256":expected_inputs,
      "output_sha256":{p.name:hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(out.iterdir()) if p.is_file() and p.name!="manifest.json"}}
(out/"manifest.json").write_text(json.dumps(meta,indent=2)+"\n")
print(json.dumps({k:v for k,v in meta.items() if not k.endswith("sha256")},indent=2))
