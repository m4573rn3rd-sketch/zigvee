"""Rebuilds the Windows icon files from the Mac app icon. Only needed when the Mac artwork changes.

    python windows/make-icon.py        (needs Pillow)
"""
from pathlib import Path
from PIL import Image, ImageChops, ImageDraw, ImageFilter

repo = Path(__file__).resolve().parent.parent
art = Image.open(repo / "ZigveeGUI/Assets.xcassets/AppIcon.appiconset/icon_512x512@2x.png").convert("RGBA")
# Mac icons carry a wide margin and a drop shadow; Windows icons fill their square.
art = art.crop((100, 100, 924, 924))
corners = Image.new("L", art.size, 0)
ImageDraw.Draw(corners).rounded_rectangle((0, 0, 823, 823), radius=184, fill=255)
art.putalpha(ImageChops.multiply(art.getchannel("A"), corners))  # drops the shadow left in the corners
small = art.crop((130, 130, 694, 694))  # the chip alone: the only part that reads at 16-24 px


def at(size):
    source = small if size <= 24 else art
    image = source.resize((size, size), Image.LANCZOS)
    return image.filter(ImageFilter.UnsharpMask(0.6, 60, 0)) if size <= 48 else image


sizes = [16, 20, 24, 32, 40, 48, 64, 128, 256]
frames = [at(s) for s in sizes]
frames[-1].save(repo / "windows/zigvee.ico", sizes=[(s, s) for s in sizes], append_images=frames[:-1])
frames[-1].save(repo / "desktop/icon.png", optimize=True)
