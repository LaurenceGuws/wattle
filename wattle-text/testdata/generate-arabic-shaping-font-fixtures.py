# Original CC0 geometric Arabic shaping fixtures, no third-party outlines.
from pathlib import Path
from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.feaLib.builder import addOpenTypeFeaturesFromString

letters = ("beh", "teh")
forms = ("isol", "init", "medi", "fina")
names = [".notdef", "space"] + [n for letter in letters for n in (letter, *(letter + "." + f for f in forms))]
for name, cmap in (
    ("item-full.ttf", {32:"space",0x628:"beh",0x62a:"teh"}),
    ("item-beh.ttf", {32:"space",0x628:"beh"}),
    ("item-teh.ttf", {32:"space",0x62a:"teh"}),
):
    b = FontBuilder(1000, isTTF=True)
    b.setupGlyphOrder(names)
    b.setupCharacterMap(cmap)
    glyphs = {}
    for index, glyph in enumerate(names):
        pen = TTGlyphPen(None)
        if glyph not in (".notdef", "space"):
            # Distinct, deliberately simple geometric ink for each form.
            x = 40 + 15 * index
            pen.moveTo((x, 0))
            pen.lineTo((x+200, 0))
            pen.lineTo((x+200, 600))
            pen.lineTo((x, 600))
            pen.closePath()
        glyphs[glyph] = pen.glyph()
    b.setupGlyf(glyphs)
    b.setupHorizontalMetrics({n:(500 if n != "space" else 250,0) for n in names})
    b.setupHorizontalHeader(ascent=800, descent=-200)
    b.setupOS2(sTypoAscender=800,sTypoDescender=-200,usWinAscent=800,usWinDescent=200)
    b.setupNameTable({"familyName":"Wattle Item Fixture","styleName":"Regular",
                      "uniqueFontIdentifier":"WattleItemFixture-"+name,"fullName":"Wattle Item Fixture "+name,
                      "psName":"WattleItemFixture-"+name.removesuffix(".ttf")})
    b.setupPost()
    b.setupMaxp()
    features="languagesystem DFLT dflt;\nlanguagesystem arab dflt;\n"
    for form in forms:
        features+=f"feature {form} {{ "+ " ".join(f"sub {letter} by {letter}.{form};" for letter in letters)+f" }} {form};\n"
    addOpenTypeFeaturesFromString(b.font,features)
    b.font["head"].created = b.font["head"].modified = 0
    b.save(Path(__file__).with_name(name))
