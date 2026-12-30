"""Original TGA raster/packet fixtures with independent RGBA expectations.
Explicit regeneration only; ordinary builds embed the frozen corpora.
"""
from pathlib import Path
import struct

ROOT = Path(__file__).resolve().parent
FOOTER = bytes(8) + b"TRUEVISION-XFILE.\0"


def sample(depth, alpha, gray, seed):
    r, g, b, a = ((seed * k + c) % 256 for k, c in ((31, 5), (73, 11), (113, 19), (61, 0)))
    if gray or depth == 8:
        return bytes((r, a)) if depth == 16 else bytes((r,)), (r, r, r, a if depth == 16 else 255)
    if depth in (15, 16):
        values = (r >> 3, g >> 3, b >> 3)
        word = values[0] << 10 | values[1] << 5 | values[2]
        if alpha and a >= 128:
            word |= 0x8000
        rgba = tuple(v * 255 // 31 for v in values) + (255 if not alpha or a >= 128 else 0,)
        return struct.pack("<H", word), rgba
    return bytes((b, g, r, a) if depth == 32 else (b, g, r)), (r, g, b, a if depth == 32 else 255)


def packets(samples):
    # Mix bounded repeated and literal packets. Include long runs and
    # the exact 128-sample limit when the input has them.
    out = bytearray()
    i = 0
    while i < len(samples):
        run = 1
        while run < 128 and i + run < len(samples) and samples[i + run] == samples[i]:
            run += 1
        if run > 1:
            out.append(128 | (run - 1))
            out += samples[i]
            i += run
        else:
            end = i + 1
            while end - i < 128 and end < len(samples):
                if end + 1 < len(samples) and samples[end] == samples[end + 1]:
                    break
                end += 1
            out.append(end - i - 1)
            out += b"".join(samples[i:end])
            i = end
    return bytes(out)


def fixture(kind, depth, alpha, *, palette_depth=0, first=0, entries=0,
            rle=False, top=True, right=False, footer=False, image_id=b"",
            w=13, h=7, repeated=False):
    palette = [sample(palette_depth, alpha, False, i) for i in range(entries)]
    encoded = []
    expected = bytearray()
    for y in range(h):
        row = []
        for x in range(w):
            seed = 3 if repeated else (x // 3 if y % 2 == 0 else x + y * 13)
            if kind == 1:
                index = seed % entries
                item = ((first + index).to_bytes(depth // 8, "little"), palette[index][1])
            else:
                item = sample(depth, alpha, kind == 3, seed)
            row.append(item[0])
            expected.extend(item[1])
        encoded.append(list(reversed(row)) if right else row)
    samples = [v for row in (encoded if top else reversed(encoded)) for v in row]
    header = struct.pack("<BBBHHBHHHHBB", len(image_id), int(kind == 1),
                         kind + (8 if rle else 0), first, entries,
                         palette_depth, 3, 5, w, h, depth,
                         alpha | (32 if top else 0) | (16 if right else 0))
    body = packets(samples) if rle else b"".join(samples)
    return header + image_id + b"".join(p[0] for p in palette) + body + (FOOTER if footer else b""), bytes(expected), w, h


def main():
    records = []
    for top in (False, True):
        for right in (False, True):
            for rle in (False, True):
                for depth, alpha in ((15, 0), (16, 0), (16, 1), (24, 0), (32, 0), (32, 8)):
                    records.append(fixture(2, depth, alpha, top=top, right=right, rle=rle, footer=right, image_id=b"wattle"))
                for depth, alpha in ((8, 0), (16, 8)):
                    records.append(fixture(3, depth, alpha, top=top, right=right, rle=rle))
                for depth in (8, 16):
                    for pdepth, alpha in ((8, 0), (15, 0), (16, 0), (16, 1), (24, 0), (32, 8)):
                        first = 249 if depth == 8 else 65529
                        records.append(fixture(1, depth, alpha, palette_depth=pdepth, first=first, entries=7,
                                               top=top, right=right, rle=rle, footer=True))
    records.append(fixture(2, 24, 0, w=257, h=2, repeated=True, rle=True))
    records.append(fixture(2, 24, 0, w=257, h=1, rle=True))
    records.append(fixture(1, 8, 0, palette_depth=24, first=255, entries=1, w=1, h=1))
    records.append(fixture(2, 16, 1, w=1, h=1, top=False, right=True))
    records.append(fixture(3, 16, 8, w=1, h=1, rle=True))
    data = bytearray()
    for encoded, expected, w, h in records:
        data += struct.pack("<IIII", w, h, len(encoded), len(expected)) + encoded + expected
    (ROOT / "tga-valid.bin").write_bytes(data)
    raw = fixture(2, 24, 0)[0]
    pal = fixture(1, 8, 0, palette_depth=24, first=4, entries=7)[0]
    rle = fixture(2, 24, 0, w=2, h=1, repeated=True, rle=True)[0]
    def edit(p, off, v, n=1):
        return p[:off] + v.to_bytes(n, "little") + p[off+n:]
    negative = [
        ("short header", raw[:17]),
        ("unsupported type", edit(raw, 2, 0)),
        ("map mismatch", edit(raw, 1, 1)),
        ("zero width", edit(raw, 12, 0, 2)),
        ("zero height", edit(raw, 14, 0, 2)),
        ("interleaving", edit(raw, 17, 0x60)),
        ("bad attributes", edit(raw, 17, 0x28)),
        ("bad depth", edit(raw, 16, 12)),
        ("unexpected map", edit(raw, 5, 1, 2)),
        ("short ID", edit(raw[:20], 0, 255)),
        ("short pixels", raw[:-1]),
        ("trailing data", raw+b"!"),
        ("bad footer", raw+FOOTER[:-1]+b"!"),
        ("unsupported extension", raw+b"\x01"+FOOTER[1:]),
        ("unsupported developer", raw+FOOTER[:4]+b"\x01"+FOOTER[5:]),
        ("empty palette", edit(pal, 5, 0, 2)),
        ("palette range", edit(pal, 3, 253, 2)),
        ("index below origin", edit(pal, 18+21, 3)),
        ("index beyond palette", edit(pal, 18+21, 11)),
        ("short palette", pal[:18+20]),
        ("RLE overshoot", edit(rle, 18, 0x82)),
        ("RLE undershoot", edit(rle, 18, 0x80)),
        ("short repeat sample", rle[:-1]),
        ("short literal packet", edit(rle, 18, 1)),
        ("excess packet", rle+rle[18:]),
        ("missing packets", rle[:18]),
    ]
    out = bytearray()
    for name, encoded in negative:
        name = name.encode()
        out += struct.pack("<II", len(name), len(encoded)) + name + encoded
    (ROOT / "tga-invalid.bin").write_bytes(out)
    print(len(records), "valid", len(negative), "negative")


if __name__ == "__main__":
    main()
