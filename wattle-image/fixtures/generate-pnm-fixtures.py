"""Generate binary P5/P6 fixtures with independent normalized RGBA oracles.
No external codecs. Explicit regeneration only, not part of normal builds.
"""
from pathlib import Path
import struct

ROOT = Path(__file__).resolve().parent


def fixture(channels, maximum, header_kind=0, w=13, h=7):
    magic = b"P5" if channels == 1 else b"P6"
    if header_kind == 0:
        header = magic + f"\n{w} {h}\n{maximum}\n".encode()
    elif header_kind == 1:
        header = magic + f"\r\n# first\r\n{w}\t# width\n{h}\v\f{maximum} ".encode()
    elif header_kind == 2:
        header = magic + f" \t000{w}# width\r000{h}# height\n000{maximum}\r".encode()
    else:
        header = magic + f"\n{w} {h}\n{maximum}\t".encode()
    samples = bytearray()
    expected = bytearray()
    for i in range(w*h):
        # Exercise boundary values, rounding ties, leading '#' and
        # whitespace bytes as data, and high/low byte order independently.
        vals = []
        for c in range(channels):
            seed = i*channels+c
            if seed < 10:
                value = min(maximum, (10, 35, 32, 13, 0, maximum, maximum//2, 255, 256, 257)[seed])
            else:
                value = (seed*131 + 19) % (maximum+1)
            samples.extend(value.to_bytes(2 if maximum > 255 else 1, "big"))
            vals.append((value*255 + maximum//2)//maximum)
        if channels == 1:
            vals *= 3
        expected.extend(vals + [255])
    return header + samples, bytes(expected), w, h


def main():
    records = []
    for channels in (1, 3):
        for maximum in (1, 2, 3, 7, 15, 31, 100, 254, 255, 256, 257, 511, 1023, 4095, 32768, 65534, 65535):
            for kind in range(4):
                records.append(fixture(channels, maximum, kind))
        records.append(fixture(channels, 255, 0, 1, 1))
        records.append(fixture(channels, 65535, 2, 1, 1))
    data = bytearray()
    for encoded, expected, w, h in records:
        data += struct.pack("<IIII", w, h, len(encoded), len(expected)) + encoded + expected
    (ROOT / "pnm-valid.bin").write_bytes(data)

    base = b"P6\n1 1\n255\n\x12\x34\x56"
    negative = [
        ("bad magic", b"Q6"+base[2:]),
        ("plain PGM", b"P2\n1 1\n255\n12"),
        ("plain PPM", b"P3\n1 1\n255\n1 2 3"),
        ("binary PBM", b"P4\n1 1\n\x80"),
        ("plain PBM", b"P1\n1 1\n1"),
        ("PAM", b"P7\nENDHDR\n"),
        ("missing magic delimiter", b"P61 1\n255\n\x12\x34\x56"),
        ("zero width", b"P5\n0 1\n255\n"),
        ("zero height", b"P5\n1 0\n255\n"),
        ("signed width", b"P5\n-1 1\n255\n\0"),
        ("signed maximum", b"P5\n1 1\n+255\n\0"),
        ("overflow width", b"P5\n42949672960 1\n255\n\0"),
        ("overflow maximum", b"P5\n1 1\n999999999999\n\0"),
        ("zero maximum", b"P5\n1 1\n0\n\0"),
        ("maximum outside u16", b"P5\n1 1\n65536\n\0\0"),
        ("missing height", b"P5\n1"),
        ("missing max separator", b"P5\n1 1\n255x\0"),
        ("unterminated comment", b"P5\n# comment"),
        ("invalid token", b"P5\n1,1\n255\n\0"),
        ("raster too short", base[:-1]),
        ("raster too long", base+b"!"),
        ("multiple images", base+base),
        ("noncanonical CRLF raster delimiter", b"P5\n1 1\n255\r\n\x12"),
        ("sample above Maxval8", b"P5\n1 1\n15\n\x10"),
        ("sample above Maxval16", b"P6\n1 1\n256\n\x00\xff\x01\x00\x01\x01"),
        ("short wide sample", b"P5\n1 1\n65535\n\x12"),
    ]
    data = bytearray()
    for label, encoded in negative:
        label = label.encode()
        data += struct.pack("<II", len(label), len(encoded)) + label + encoded
    (ROOT / "pnm-invalid.bin").write_bytes(data)
    print(len(records), "valid", len(negative), "negative")


if __name__ == "__main__":
    main()
