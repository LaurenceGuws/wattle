"""Original GIF fixtures and independent first-frame RGBA expectations.

The test-only code packer writes explicit LZW code sequences. It does not
decode GIF or use the production implementation as a pixel oracle.
"""
if not __debug__:
    raise SystemExit("This generator requires Python assertions; disable optimization")

from pathlib import Path
import struct

ROOT = Path(__file__).resolve().parent


def palette(count, salt=0):
    return [((i*31+17+salt)%256, (i*73+29+salt)%256, (i*113+43+salt)%256) for i in range(count)]


def table(colors):
    return bytes(c for rgb in colors for c in rgb)


def flags(colors):
    return 0 if not colors else 128 | (len(colors).bit_length()-2)


def pack(codes, minimum):
    clear = 1 << minimum
    width = minimum+1
    available = clear+2
    previous = False
    bits = used = 0
    result = bytearray()
    for code in codes:
        assert 0 <= code < (1 << width), (code, width)
        bits |= code << used
        used += width
        while used >= 8:
            result.append(bits & 255)
            bits >>= 8
            used -= 8
        if code == clear:
            width = minimum+1
            available = clear+2
            previous = False
        elif code == clear+1:
            pass
        else:
            if previous and available < 4096:
                available += 1
                if available == 1 << width and width < 12:
                    width += 1
            previous = True
    if used:
        result.append(bits)
    return bytes(result)


def subblocks(data, size=255):
    return b"".join(bytes([len(data[i:i+size])])+data[i:i+size]
                    for i in range(0,len(data),size))+b"\0"


def header(w,h,colors,bg,version=b"GIF89a"):
    return version+struct.pack("<HHBBB",w,h,flags(colors),bg,0)+table(colors)


def gce(transparency=None, disposal=0):
    return b"\x21\xf9\x04"+bytes([disposal*4+(transparency is not None),0,0,transparency or 0,0])


def frame(x,y,w,h,colors,interlace,minimum,compressed,split=255):
    return b"," + struct.pack("<HHHHB",x,y,w,h,flags(colors)|(64 if interlace else 0))+table(colors)+bytes([minimum])+subblocks(compressed,split)


def fixture(n,local,interlace,transparent,partial,split,extension=False, later=False):
    sw,sh=(17,15)
    x,y,w,h=(3,2,13,11) if partial else (0,0,sw,sh)
    global_colors=palette(8,0) if local else palette(n)
    local_colors=palette(n,9) if local else []
    colors=local_colors or global_colors
    bg=0 if local else min(2,len(global_colors)-1)
    t=n-1 if transparent else None
    minimum=max(2,n.bit_length()-1)
    clear=1<<minimum
    indices=[(i*7+i//w*3)%n for i in range(w*h)]
    rows=list(range(h)) if not interlace else [j for start,step in ((0,8),(4,8),(2,4),(1,2)) for j in range(start,h,step)]
    sequence=[indices[j*w+i] for j in rows for i in range(w)]
    codes=[clear]+sequence[:len(sequence)//2]+[clear]+sequence[len(sequence)//2:]+[clear+1]
    data=header(sw,sh,global_colors,bg)
    if extension:
        data+=b"\x21\xff\x0bNETSCAPE2.0\x03\x01\x00\x00\x00"
        data+=b"\x21\xfe"+subblocks(b"original test metadata",3)
    if transparent or extension:
        data+=gce(t,2 if extension else 0)
    data+=frame(x,y,w,h,local_colors,interlace,minimum,pack(codes,minimum),split)
    if later:
        # A valid later frame must not alter the first-frame output.
        data+=gce(0,3)+frame(0,0,1,1,[],False,3,pack([8,1,9],3),1)
    data+=b";"
    pixel=bytes((0,0,0,0) if transparent else global_colors[bg]+(255,))
    oracle=bytearray(pixel*(sw*sh))
    for j in range(h):
        for i in range(w):
            index=indices[j*w+i]
            if index!=t:
                off=((y+j)*sw+x+i)*4
                oracle[off:off+4]=bytes(colors[index]+(255,))
    return data,bytes(oracle),sw,sh


def main():
    records=[]
    for n in (2,4,8,16,32,64,128,256):
        for local in (False,True):
            for interlace in (False,True):
                for transparent in (False,True):
                    for partial in (False,True):
                        records.append(fixture(n,local,interlace,transparent,partial,1 if local else 255,True,later=partial))
    # Local-only, no global background: offset remains transparent black.
    colors=palette(2);minimum=2;clear=4
    data=header(3,3,[],0)+frame(1,1,1,1,colors,False,minimum,pack([clear,1,clear+1],minimum))+b";"
    oracle=bytearray(36);oracle[16:20]=bytes(colors[1]+(255,))
    records.append((data,bytes(oracle),3,3))
    # Later entropy is explicitly outside the static API's semantic
    # contract, but its structural envelope still has to be complete.
    first,oracle,sw,sh=fixture(8,False,True,True,True,1)
    records.append((first[:-1]+gce(0,3)+frame(0,0,1,1,[],False,3,b"\xff",1)+b";",oracle,sw,sh))
    # 87a one-pixel and tiny interlaced heights.
    for h in (1,2,3,4,5,6,7):
        data=header(1,h,colors,0,b"GIF87a")+frame(0,0,1,h,[],True,2,pack([4]+[1]*h+[5],2),1)+b";"
        records.append((data,bytes(colors[1]+(255,))*h,1,h))
    # Fill the complete 12-bit dictionary, keep decoding without a
    # clear, then clear and resume. Explicit literal code stream.
    colors=palette(256);w,h=257,17
    samples=[(i*113+i//7)%256 for i in range(w*h)]
    codes=[256]+samples[:4200]+[256]+samples[4200:]+[257]
    data=header(w,h,colors,0)+frame(0,0,w,h,[],False,8,pack(codes,8),17)+b";"
    records.append((data,b"".join(bytes(colors[i]+(255,)) for i in samples),w,h))
    # KwKwK expansion: code == next available, repeated prefix chain.
    colors=palette(2);length=128;total=length*(length+1)//2
    codes=[4,1]+list(range(6,6+length-1))+[5]
    data=header(total//64,64,colors,0)+frame(0,0,total//64,64,[],False,2,pack(codes,2),3)+b";"
    assert total%64==0
    records.append((data,bytes(colors[1]+(255,))*total,total//64,64))
    out=bytearray()
    for encoded,oracle,w,h in records:
        assert len(oracle)==w*h*4
        out+=struct.pack("<IIII",w,h,len(encoded),len(oracle))+encoded+oracle
    (ROOT/"gif-valid.bin").write_bytes(out)

    colors=palette(2)
    base=header(2,2,colors,0)
    correct=pack([4,0,1,0,1,5],2)
    def raster(compressed,minimum=2,**kwargs):
        return base+frame(0,0,2,2,[],False,minimum,compressed,**kwargs)+b";"
    valid=raster(correct)
    def edit(p,off,val):
        return p[:off]+bytes([val])+p[off+1:]
    negative=[
        ("signature",b"GIF90a"+valid[6:]),
        ("short header",valid[:12]),
        ("zero width",valid[:6]+b"\0\0"+valid[8:]),
        ("background index",edit(valid,11,2)),
        ("missing trailer",valid[:-1]),
        ("trailing data",valid+b"!"),
        ("missing image",base+b";"),
        ("unknown block",base+b"\0;"),
        ("plain text extension",base+b"\x21\x01\x00;"),
        ("unknown extension",base+b"\x21\x02\x00;"),
        ("bad graphic control size",base+b"\x21\xf9\x03\0\0\0\0"+valid[len(base):]),
        ("bad GCE terminator",base+gce()[:-1]+b"\1"+valid[len(base):]),
        ("reserved disposal",base+gce(None,7)+valid[len(base):]),
        ("duplicate control",base+gce()+gce()+valid[len(base):]),
        ("unconsumed control",valid[:-1]+gce()+b";"),
        ("bad transparent index",base+gce(2)+valid[len(base):]),
        ("bad application header",base+b"\x21\xff\x01X\0"+valid[len(base):]),
        ("truncated comment",base+b"\x21\xfe\x08abc"),
        ("frame out of screen",base+frame(1,0,2,2,[],False,2,correct)+b";"),
        ("zero frame",base+frame(0,0,0,2,[],False,2,correct)+b";"),
        ("reserved image flag",edit(valid,len(base)+9,0x08)),
        ("no active palette",header(2,2,[],0)+frame(0,0,2,2,[],False,2,correct)+b";"),
        ("bad LZW minimum low",raster(correct,1)),
        ("bad LZW minimum high",raster(correct,9)),
        ("empty raster",raster(b"")),
        ("missing clear",raster(pack([0,1,0,1,5],2))),
        ("missing EOI",raster(pack([4,0,1,0,1],2))),
        ("short raster",raster(pack([4,0,1,5],2))),
        ("excess raster",raster(pack([4,0,1,0,1,1,5],2))),
        ("undefined palette entry",raster(pack([4,2,0,1,0,5],2))),
        ("illegal next code after clear",raster(pack([4,6,5],2))),
        ("undefined dictionary code",raster(pack([4,0,7,5],2))),
        ("extra byte after EOI",raster(correct+b"\0")),
        ("bad later framing",valid[:-1]+b",\0;"),
    ]
    out=bytearray()
    for name,encoded in negative:
        name=name.encode()
        out+=struct.pack("<II",len(name),len(encoded))+name+encoded
    (ROOT/"gif-invalid.bin").write_bytes(out)
    print(len(records),"valid",len(negative),"negative")


if __name__=="__main__":
    main()
