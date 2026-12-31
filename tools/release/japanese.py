"""Rebuild the web fallback with uv run tools/release/japanese.py."""
# /// script
# dependencies = ["fonttools==4.69.1", "brotli==1.2.1"]
# ///
from hashlib import sha256
from io import BytesIO
from pathlib import Path
from urllib.request import urlopen

from fontTools import subset
from fontTools.ttLib import TTFont
from fontTools.varLib.instancer import instantiateVariableFont

source = "https://raw.githubusercontent.com/google/fonts/66a36c8c94b1a5d992ee4e7f392fccfe4945767c/ofl/notosansjp/"
out = Path(__file__).resolve().parents[2] / "apps/client/web/assets/japanese"
data = urlopen(source + "NotoSansJP%5Bwght%5D.ttf").read()
if sha256(data).hexdigest() != "c2f3b4d463500a2ddcd3849cded1fceeb9fd6d1c32e6cbecd568453ba50fc68f":
    raise ValueError("Unexpected Noto Sans JP source")
font = TTFont(BytesIO(data), recalcTimestamp=False)

# JIS X 0208 rows 16–84 plus the four Jōyō kanji outside them.
kanji = {
    ord(bytes([row + 160, column + 160]).decode("euc_jp"))
    for row in range(16, 85)
    for column in range(1, {47: 51, 84: 6}.get(row, 94) + 1)
} | set(map(ord, "剝塡頰𠮟"))
if len(kanji) != 6359 or not kanji <= font.getBestCmap().keys():
    raise ValueError("Missing kanji")
options = subset.Options()
options.hinting = False
options.layout_features = ["ccmp"]
options.name_IDs = ["*"]
subsetter = subset.Subsetter(options=options)
subsetter.populate(
    unicodes=kanji | set(range(0x3000, 0x3100)) | set(range(0x31F0, 0x3200)) | set(range(0xFF01, 0xFFF0)),
    text=" ―‥…※−★☆♪♫",
)
subsetter.subset(font)
instantiateVariableFont(font, {"wght": 400}, inplace=True, updateFontNames=True)
font.flavor = "woff2"
out.mkdir(parents=True, exist_ok=True)
font.save(out / "regular.woff2")
notice = urlopen(source + "OFL.txt").read().splitlines()
(out / "NOTICES").write_bytes(b"".join(line.rstrip() + b"\n" for line in notice))
