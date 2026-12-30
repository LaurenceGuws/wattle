"""Generate original small PNG conformance fixtures, using Python zlib.

No third-party artwork. The expected pixels come from source samples,
not from another PNG decoder. Regenerate explicitly; normal builds embed
the checked-in byte corpora and do not require Python.
"""
from pathlib import Path
import struct
import zlib

ROOT = Path(__file__).resolve().parent
SIGNATURE = b"\x89PNG\r\n\x1a\n"
ADAM7 = ((0,0,8,8),(4,0,8,8),(0,4,4,8),(2,0,4,4),(0,2,2,4),(1,0,2,2),(0,1,1,2))
TYPES = {0:(1,(1,2,4,8,16)),2:(3,(8,16)),3:(1,(1,2,4,8)),4:(2,(8,16)),6:(4,(8,16))}


def chunk(kind, data=b""):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind+data))


def header(w,h,depth,color,interlace=0):
    return chunk(b"IHDR",struct.pack(">IIBBBBB",w,h,depth,color,0,0,interlace))


def png(w,h,depth,color,raw,interlace=0,pre=b"",post=b"",encoded=None,split=False):
    compressed=zlib.compress(raw) if encoded is None else encoded
    idats=chunk(b"IDAT",compressed)
    if split:
        idats=chunk(b"IDAT")+b"".join(chunk(b"IDAT",bytes([v])) for v in compressed)+chunk(b"IDAT")
    return SIGNATURE+header(w,h,depth,color,interlace)+pre+idats+post+chunk(b"IEND")


def predict(kind, a,b,c):
    if kind==0:return 0
    if kind==1:return a
    if kind==2:return b
    if kind==3:return (a+b)//2
    p=a+b-c
    return min((a,b,c),key=lambda v:abs(p-v))


def pack_row(values, depth):
    if depth==16:return b"".join(struct.pack(">H",v) for v in values)
    if depth==8:return bytes(values)
    result=bytearray((len(values)*depth+7)//8)
    for i,v in enumerate(values):
        bit=i*depth
        result[bit//8]|=v<<(8-depth-bit%8)
    return bytes(result)


def fixture(w,h,depth,color,interlace,filter_kind,transparent):
    channels=TYPES[color][0]
    maximum=(1<<depth)-1
    palette=[((i*47+17)%256,(i*91+31)%256,(i*13+103)%256) for i in range(min(1<<depth,16))] if color==3 else []
    alpha=[(i*73)%256 for i in range(len(palette))] if transparent and color==3 else []
    def samples(x,y):
        if color==3:return ((x*3+y*5)%len(palette),)
        return tuple((x*173+y*97+c*911+((x+y+c)%5)*257)&maximum for c in range(channels))
    key=samples(0,0) if transparent and color in (0,2) else None
    pre=b""
    if palette:
        pre=chunk(b"PLTE",bytes(v for p in palette for v in p))
        if alpha:pre+=chunk(b"tRNS",bytes(alpha))
    if key is not None:pre+=chunk(b"tRNS",b"".join(struct.pack(">H",v) for v in key))
    def to_byte(v):return v>>8 if depth==16 else v*255//maximum
    def rgba(x,y):
        s=samples(x,y)
        a=0 if s==key else 255
        if color==0:return (to_byte(s[0]),)*3+(a,)
        if color==2:return tuple(map(to_byte,s))+(a,)
        if color==3:return palette[s[0]]+((alpha[s[0]] if alpha else 255),)
        if color==4:return (to_byte(s[0]),)*3+(to_byte(s[1]),)
        return tuple(map(to_byte,s))
    raw=bytearray()
    bpp=max(1,(channels*depth+7)//8)
    passes=ADAM7 if interlace else ((0,0,1,1),)
    for sx,sy,dx,dy in passes:
        if sx>=w or sy>=h:continue
        prev=None
        for y in range(sy,h,dy):
            row=pack_row([v for x in range(sx,w,dx) for v in samples(x,y)],depth)
            raw.append(filter_kind)
            for i,v in enumerate(row):
                a=row[i-bpp] if i>=bpp else 0
                b=prev[i] if prev is not None else 0
                c=prev[i-bpp] if prev is not None and i>=bpp else 0
                raw.append((v-predict(filter_kind,a,b,c))&255)
            prev=row
    expected=bytes(v for y in range(h) for x in range(w) for v in rgba(x,y))
    # Cycle stored, fixed and ordinary zlib compression in the matrix.
    compressor=zlib.compressobj(0 if filter_kind==0 else 6,zlib.DEFLATED,15,8,
                                zlib.Z_FIXED if filter_kind==1 else zlib.Z_DEFAULT_STRATEGY)
    compressed=compressor.compress(raw)+compressor.flush()
    encoded=png(w,h,depth,color,raw,interlace,pre,encoded=compressed,split=(filter_kind==2))
    return encoded,expected


def main():
    valid=bytearray()
    count=0
    for color,(_,depths) in TYPES.items():
        for depth in depths:
            for interlace in (0,1):
                for filt in range(5):
                    for transparent in ((False,True) if color in (0,2,3) else (False,)):
                        w,h=13,11
                        encoded,expected=fixture(w,h,depth,color,interlace,filt,transparent)
                        valid+=struct.pack("<IIII",w,h,len(encoded),len(expected))+encoded+expected
                        count+=1
    for w,h in ((1,1),(1,300),(3,300),(300,1)):
        encoded,expected=fixture(w,h,8,6,1,4,False)
        valid+=struct.pack("<IIII",w,h,len(encoded),len(expected))+encoded+expected
        count+=1
    raw=b"\0\x12\x34\x56"
    compressed=zlib.compress(raw)
    simple=png(1,1,8,2,raw)
    bad_header=bytes([compressed[0],compressed[1]^1])+compressed[2:]
    bad_dictionary=bytes([compressed[0],0x20|next(i for i in range(32) if (compressed[0]*256+0x20+i)%31==0)])+compressed[2:]
    bad_window=bytes([0x88,next(i for i in range(32) if (0x8800+i)%31==0)])+compressed[2:]
    bad_adler=compressed[:-1]+bytes([compressed[-1]^1])
    invalid=[
        ("bad CRC",simple[:-1]+bytes([simple[-1]^1])),
        ("missing IEND",simple[:-12]),
        ("trailing bytes",simple+b"!"),
        ("zero width",png(0,1,8,2,raw)),
        ("illegal depth",png(1,1,4,2,raw)),
        ("bad filter",png(1,1,8,2,b"\x05\x12\x34\x56")),
        ("extra inflated byte",png(1,1,8,2,raw+b"!")),
        ("short inflated row",png(1,1,8,2,raw[:-1])),
        ("bad zlib check",png(1,1,8,2,raw,encoded=bad_header)),
        ("preset dictionary",png(1,1,8,2,raw,encoded=bad_dictionary)),
        ("bad window",png(1,1,8,2,raw,encoded=bad_window)),
        ("bad adler",png(1,1,8,2,raw,encoded=bad_adler)),
        ("short zlib footer",png(1,1,8,2,raw,encoded=compressed[:-2])),
        ("trailing zlib",png(1,1,8,2,raw,encoded=compressed+b"!")),
        ("extra compressed stream",png(1,1,8,2,raw,encoded=compressed+compressed)),
        ("missing palette",png(1,1,8,3,b"\0\0")),
        ("palette index outside table",png(1,1,8,3,b"\0\1",pre=chunk(b"PLTE",b"\x11\x22\x33"))),
        ("oversized tRNS",png(1,1,8,3,b"\0\0",pre=chunk(b"PLTE",b"\x11\x22\x33")+chunk(b"tRNS",b"\0\xff"))),
        ("invalid transparency sample",png(1,1,8,0,b"\0\0",pre=chunk(b"tRNS",b"\x01\0"))),
        ("duplicate IHDR",png(1,1,8,2,raw,pre=header(1,1,8,2))),
        ("nonconsecutive IDAT",png(1,1,8,2,raw,post=chunk(b"tEXt",b"k\0v")+chunk(b"IDAT"))),
        ("unknown critical",png(1,1,8,2,raw,pre=chunk(b"ABCD"))),
        ("reserved chunk bit",png(1,1,8,2,raw,pre=chunk(b"texT"))),
    ]
    # A repeated random 300-byte block requires a back-reference outside
    # the 256-byte window falsely advertised by the modified zlib header.
    import random
    block=random.Random(0x504e47).randbytes(300)
    window_raw=b"\0"+block*3
    large_window=zlib.compress(window_raw)
    small_header=bytes([0x08,next(i for i in range(32) if (0x0800+i)%31==0)])
    invalid.append(("distance exceeds declared window",png(300,1,8,2,window_raw,encoded=small_header+large_window[2:])))
    out=bytearray()
    for label,encoded in invalid:
        name=label.encode()
        out+=struct.pack("<II",len(name),len(encoded))+name+encoded
    (ROOT/"png-valid.bin").write_bytes(valid)
    (ROOT/"png-invalid.bin").write_bytes(out)
    print(count,"valid fixtures,",len(invalid),"invalid fixtures")


if __name__=="__main__":main()
