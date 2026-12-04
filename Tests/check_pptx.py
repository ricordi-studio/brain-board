# Swift 側が作った out.pptx / out.zip を、別の実装（Python）で開いて確かめる
import zipfile
from pptx import Presentation
from pptx.enum.shapes import MSO_SHAPE_TYPE

z = zipfile.ZipFile("out.zip")
assert z.testzip() is None, "zip が壊れている"
names = z.namelist()
assert "日本語の名前.txt" in names, names
assert len(z.read("日本語の名前.txt")) == 100000

p = zipfile.ZipFile("out.pptx")
assert p.testzip() is None, "pptx の zip が壊れている"
assert p.namelist()[0] == "[Content_Types].xml"

prs = Presentation("out.pptx")
slides = list(prs.slides)
assert len(slides) == 2, len(slides)
for s in slides:
    assert len(s.shapes) == 1
    assert s.shapes[0].shape_type == MSO_SHAPE_TYPE.PICTURE
# 横長の画像はスライド幅いっぱい、縦長の画像は高さいっぱいになる
assert slides[0].shapes[0].width == prs.slide_width
assert slides[1].shapes[0].height == prs.slide_height
assert slides[1].shapes[0].width < prs.slide_width
prs.save("resaved.pptx")
print("pptx OK:", len(slides), "slides")
