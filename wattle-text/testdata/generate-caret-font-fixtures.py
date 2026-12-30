# Original geometric Wattle fixture, CC0-1.0. No third-party font data.
from pathlib import Path
from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.feaLib.builder import addOpenTypeFeaturesFromString

glyph_names = [".notdef", "space", "f", "i", "e", "acute", "eacute",
               "ffi", "fi", "alef", "bet", "alefbet"]
b = FontBuilder(1000, isTTF=True)
b.setupGlyphOrder(glyph_names)
b.setupCharacterMap({32:"space", 102:"f", 105:"i", 101:"e",
                     0x301:"acute", 0xe9:"eacute", 0x5d0:"alef", 0x5d1:"bet"})
advances = {n: 500 for n in glyph_names}
advances.update(space=250, acute=0, ffi=1200, fi=800, alefbet=1000)
glyphs = {}
for n in glyph_names:
    pen = TTGlyphPen(None)
    if n not in (".notdef", "space"):
        width = advances[n] - 50 if n != "acute" else 100
        y0, y1 = (650, 800) if n == "acute" else (0, 600)
        pen.moveTo((0,y0))
        pen.lineTo((width,y0))
        pen.lineTo((width,y1))
        pen.lineTo((0,y1))
        pen.closePath()
    glyphs[n] = pen.glyph()
b.setupGlyf(glyphs)
b.setupHorizontalMetrics({n:(advances[n],0) for n in glyph_names})
b.setupHorizontalHeader(ascent=800, descent=-200)
b.setupOS2(sTypoAscender=800, sTypoDescender=-200, usWinAscent=800, usWinDescent=200)
b.setupNameTable({"familyName":"Wattle Caret Fixture","styleName":"Regular",
                  "uniqueFontIdentifier":"WattleCaretFixture-1",
                  "fullName":"Wattle Caret Fixture","psName":"WattleCaretFixture"})
b.setupPost()
b.setupMaxp()
addOpenTypeFeaturesFromString(b.font, """
languagesystem DFLT dflt;
languagesystem latn dflt;
languagesystem hebr dflt;
feature ccmp { sub e acute by eacute; } ccmp;
feature liga {
    sub f f i by ffi;
    sub f i by fi;
    sub alef bet by alefbet;
} liga;
table GDEF {
    LigatureCaretByPos ffi 210 730;
    LigatureCaretByPos alefbet 320;
} GDEF;
""")
b.font["head"].created = b.font["head"].modified = 0
b.save(Path(__file__).with_name("carets.ttf"))

# Independent adjusted-ligature fixture; keep original fixture bytes.
addOpenTypeFeaturesFromString(b.font, """
languagesystem DFLT dflt;
languagesystem latn dflt;
languagesystem hebr dflt;
feature ccmp { sub e acute by eacute; } ccmp;
feature liga {
    sub f f i by ffi;
    sub f i by fi;
    sub alef bet by alefbet;
} liga;
table GDEF {
    LigatureCaretByPos ffi 210 730;
    LigatureCaretByPos alefbet 320;
} GDEF;
feature kern { pos ffi e -150; } kern;
""")
b.font["head"].created = b.font["head"].modified = 0
b.save(Path(__file__).with_name("carets-kerned.ttf"))
