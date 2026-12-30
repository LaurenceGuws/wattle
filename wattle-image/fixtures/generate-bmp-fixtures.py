"""Original uncompressed BMP fixtures and independent expected RGBA.

Run explicitly to regenerate the checked-in corpora. No external encoder
or decoder is needed; input samples and expected pixels share only the
declared mask/packing semantics. Not a normal build dependency.
"""
from pathlib import Path
import struct

ROOT = Path(__file__).resolve().parent


def extend(value, bits):
    # Repeat the original sample bits until an 8-bit channel is filled.
    result = value
    filled = bits
    while filled < 8:
        result = (result << bits) | value
        filled += bits
    return result >> (filled - 8)


def fixture(header, depth, top=False, masks=None, gap=0, zero_alpha=False,
            w=13, h=7, partial=False):
    palette = []
    if depth <= 8:
        count = min(1 << depth, 5 if partial else 1 << depth)
        palette = [(i * 31 % 256, i * 73 % 256, (i * 113 + 19) % 256, 255)
                   for i in range(count)]
    expected = bytearray()
    rows = []
    for y in range(h):
        row = bytearray()
        if depth <= 8:
            row = bytearray((w * depth + 7) // 8)
        for x in range(w):
            rgb = ((x * 31 + y * 7) % 256, (x * 73 + y * 23) % 256,
                   (x * 113 + y * 47 + 19) % 256)
            alpha = 0 if zero_alpha else (x * 61 + y * 17) % 256
            if depth <= 8:
                index = (x + y * 3) % len(palette)
                bit = x * depth
                row[bit // 8] |= index << (8 - depth - bit % 8)
                expected.extend(palette[index])
            elif depth == 24:
                row.extend(rgb[::-1])
                expected.extend(rgb + (255,))
            elif masks is None and depth == 32:
                row.extend(rgb[::-1] + (alpha,))
                expected.extend(rgb + (255 if zero_alpha else alpha,))
            else:
                use_masks = masks or (0x7c00, 0x03e0, 0x001f, 0)
                word = 0
                rgba = []
                for j, mask in enumerate(use_masks):
                    if not mask:
                        rgba.append(255)
                        continue
                    shift = (mask & -mask).bit_length() - 1
                    bits = mask.bit_count()
                    v = (rgb + (alpha,))[j] >> (8 - bits)
                    word |= v << shift
                    rgba.append(extend(v, bits))
                row.extend(word.to_bytes(depth // 8, 'little'))
                expected.extend(rgba)
        row.extend(b'\xa5' * (-len(row) % 4))
        rows.append(row)
    if depth == 32 and masks is None and not any(expected[3::4]):
        expected[3::4] = b"\xff" * (w * h)
    payload = b''.join(rows if top else reversed(rows))
    if header == 12:
        dib = struct.pack('<IHHHH', header, w, h, 1, depth)
    else:
        dib = struct.pack('<IiiHHIIiiII', header, w, -h if top else h, 1, depth,
                          3 if masks else 0, len(payload), 0, 0,
                          len(palette) if partial else 0, 0)
        if header > 40:
            dib += struct.pack('<IIII', *(masks or (0, 0, 0, 0)))
            dib += bytes(header - len(dib))
    external = struct.pack('<III', *masks[:3]) if masks and header == 40 else b''
    table = b''.join(bytes((b, g, r) if header == 12 else (b, g, r, 0))
                     for r, g, b, _ in palette)
    prefix = dib + external + table + b'\x5a' * gap
    offset = 14 + len(prefix)
    bmp = struct.pack('<2sIHHI', b'BM', offset + len(payload), 0, 0, offset)
    return bmp + prefix + payload, bytes(expected), w, h


def main():
    records = []
    for header in (12, 40, 56, 108, 124):
        depths = (1, 4, 8, 24) if header == 12 else (1, 4, 8, 16, 24, 32)
        for depth in depths:
            for top in ((False,) if header == 12 else (False, True)):
                records.append(fixture(header, depth, top, partial=depth <= 8))
                if depth > 8:
                    records.append(fixture(header, depth, top, gap=11, w=3, h=5))
                if depth == 32:
                    records.append(fixture(header, depth, top, zero_alpha=True))
    for header in (40, 56, 108, 124):
        mask_cases = [(16, (0xf800, 0x07e0, 0x001f, 0)),
                      (32, (0x000000ff, 0x0000ff00, 0x00ff0000, 0))]
        if header != 40:
            mask_cases.extend([(16, (0x7c00, 0x03e0, 0x001f, 0x8000)),
                               (16, (0x0f00, 0x00f0, 0x000f, 0xf000)),
                               (32, (0xff, 0xff00, 0xff0000, 0xff000000))])
        for depth, masks in mask_cases:
            for top in (False, True):
                records.append(fixture(header, depth, top, masks=masks, gap=7))
                if masks[3]:
                    records.append(fixture(header, depth, top, masks=masks, zero_alpha=True))
    for depth in (1, 4, 8, 16, 24, 32):
        records.append(fixture(40, depth, True, w=1, h=1))
    # Full 256-entry palette, including index 255, and uncommon
    # contiguous 7/3/2/4-bit masks exercise the remaining sample widths.
    records.append(fixture(12, 8, w=257, h=3))
    records.append(fixture(40, 8, top=True, w=257, h=3))
    records.append(fixture(56, 16, top=True, masks=(0xfe00, 0x01c0, 0x0030, 0x000f)))
    data = bytearray()
    for encoded, expected, w, h in records:
        data += struct.pack('<IIII', w, h, len(encoded), len(expected)) + encoded + expected
    (ROOT / 'bmp-valid.bin').write_bytes(data)
    base = fixture(40, 24)[0]
    indexed = fixture(40, 4, partial=True)[0]
    bitfields = fixture(40, 16, masks=(0xf800, 0x07e0, 0x1f, 0))[0]
    v5 = fixture(124, 24)[0]
    def edit(data, offset, value, size=4):
        return data[:offset] + value.to_bytes(size, 'little') + data[offset + size:]
    def resize(data):
        return edit(data, 2, len(data))
    idx_offset = int.from_bytes(indexed[10:14], 'little')
    negative = [
        ('signature', b'ZZ' + base[2:]),
        ('file size', edit(base, 2, 0)),
        ('truncated row', resize(base[:-1])),
        ('extra pixel byte', resize(base + b'!')),
        ('unsupported DIB', edit(base, 14, 64)),
        ('offset before header', edit(base, 10, 20)),
        ('offset beyond input', edit(base, 10, len(base) + 1)),
        ('zero width', edit(base, 18, 0)),
        ('negative width', edit(base, 18, 0xffffffff)),
        ('zero height', edit(base, 22, 0)),
        ('INT_MIN height', edit(base, 22, 0x80000000)),
        ('planes', edit(base, 26, 2, 2)),
        ('unsupported depth', edit(base, 28, 2, 2)),
        ('RLE', edit(base, 30, 1)),
        ('embedded PNG', edit(base, 30, 5)),
        ('wrong declared raster bytes', edit(base, 34, 1)),
        ('colors-used mismatch', edit(indexed, 46, 2)),
        ('palette index', edit(indexed, idx_offset, 0xff, 1)),
        ('palette fraction', edit(indexed, 10, idx_offset - 1)),
        ('missing palette', edit(indexed, 10, 54)),
        ('bitfields wrong depth', edit(bitfields, 28, 24, 2)),
        ('zero mask', edit(bitfields, 54, 0)),
        ('overlapping mask', edit(bitfields, 54, 0x7e0)),
        ('noncontiguous mask', edit(bitfields, 54, 0xa000)),
        ('mask outside depth', edit(bitfields, 54, 0x10000)),
        ('profile', edit(v5, 126, 1)),
    ]
    out = bytearray()
    for name, encoded in negative:
        name = name.encode()
        out += struct.pack('<II', len(name), len(encoded)) + name + encoded
    (ROOT / 'bmp-invalid.bin').write_bytes(out)
    print(len(records), 'valid', len(negative), 'negative')


if __name__ == '__main__':
    main()
