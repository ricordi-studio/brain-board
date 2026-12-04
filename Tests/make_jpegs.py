# 自動テスト用の画像を2枚作る（横長と縦長）
from PIL import Image

Image.new("RGB", (1600, 900), (200, 220, 255)).save("a.jpg", "JPEG")
Image.new("RGB", (800, 1200), (255, 230, 200)).save("b.jpg", "JPEG")
print("jpegs ready")
