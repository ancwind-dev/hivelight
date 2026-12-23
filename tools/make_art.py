"""Placeholder art for Hivelight: poster and icon for the mod list, preview for the Workshop.

    python tools/make_art.py

Writes mod/42/poster.png (1024), mod/42/icon.png (64) and workshop/preview.png (512).
Day on the left, night on the right, one row of houses: by day the street is empty and the windows
are dark, by night the zombies are out. Replace with real art any time; file names stay the same.
"""
import math
import os
import random

from PIL import Image, ImageDraw, ImageFilter, ImageFont

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
S = 1024
FONT_DIR = os.path.join(os.environ.get("WINDIR", r"C:\Windows"), "Fonts")


def font(name, size):
    try:
        return ImageFont.truetype(os.path.join(FONT_DIR, name), size)
    except OSError:
        return ImageFont.load_default()


def lerp(a, b, t):
    return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))


def sky():
    img = Image.new("RGB", (S, S))
    px = img.load()
    day_top, day_low = (150, 186, 214), (236, 214, 170)
    night_top, night_low = (8, 10, 26), (38, 30, 58)
    for y in range(S):
        ty = y / S
        d, n = lerp(day_top, day_low, ty), lerp(night_top, night_low, ty)
        for x in range(S):
            # soft diagonal border between day and night
            t = min(1, max(0, (x - S * 0.42 + (y - S / 2) * 0.35) / (S * 0.16)))
            px[x, y] = lerp(d, n, t)
    return img


def draw_sun_moon(img):
    glow = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    g = ImageDraw.Draw(glow)
    g.ellipse((120, 150, 300, 330), fill=(255, 236, 170, 120))
    g.ellipse((700, 110, 900, 310), fill=(200, 210, 255, 70))
    glow = glow.filter(ImageFilter.GaussianBlur(40))
    img.paste(glow, (0, 0), glow)
    d = ImageDraw.Draw(img)
    d.ellipse((160, 190, 260, 290), fill=(255, 244, 205))
    moon = Image.new("L", (S, S), 0)            # crescent: the moon disk minus a shifted disk
    m = ImageDraw.Draw(moon)
    m.ellipse((740, 150, 860, 270), fill=255)
    m.ellipse((772, 140, 892, 260), fill=0)
    img.paste((232, 236, 250), (0, 0), moon)
    rnd = random.Random(7)
    for _ in range(90):
        x, y = rnd.randint(560, S), rnd.randint(0, 560)
        if x - S * 0.42 + (y - S / 2) * 0.35 > S * 0.2:
            r = rnd.choice((1, 1, 2))
            d.ellipse((x - r, y - r, x + r, y + r), fill=(220, 220, 240))


def house(d, x, w, h, ground, color):
    top = ground - h
    d.rectangle((x, top, x + w, ground), fill=color)
    d.polygon([(x - 14, top), (x + w / 2, top - h * 0.42), (x + w + 14, top)], fill=color)
    return top


def zombie(d, x, ground, h, color, lean):
    head = h * 0.13
    body_top = ground - h + head * 2
    d.ellipse((x - head + lean, ground - h, x + head + lean, ground - h + head * 2), fill=color)
    d.polygon([(x - h * 0.11 + lean * 0.6, body_top), (x + h * 0.11 + lean * 0.6, body_top),
               (x + h * 0.09, ground - h * 0.45), (x - h * 0.09, ground - h * 0.45)], fill=color)
    # arms forward
    d.line([(x + lean * 0.6, body_top + h * 0.06), (x + h * 0.32 + lean, body_top + h * 0.12)],
           fill=color, width=max(2, int(h * 0.07)))
    d.line([(x + lean * 0.6, body_top + h * 0.12), (x + h * 0.28 + lean, body_top + h * 0.2)],
           fill=color, width=max(2, int(h * 0.06)))
    # legs
    d.line([(x - h * 0.04, ground - h * 0.46), (x - h * 0.12, ground)], fill=color, width=max(2, int(h * 0.08)))
    d.line([(x + h * 0.04, ground - h * 0.46), (x + h * 0.1, ground)], fill=color, width=max(2, int(h * 0.08)))


def street(img):
    d = ImageDraw.Draw(img)
    ground = int(S * 0.78)
    houses = [(40, 150, 170), (230, 130, 220), (400, 170, 160), (600, 140, 210), (780, 180, 175)]
    for i, (x, w, h) in enumerate(houses):
        night = x > S * 0.45
        color = (20, 18, 30) if night else (74, 70, 78)
        top = house(d, x, w, h, ground, color)
        # windows: by day dark, sleepers inside ("z"); by night one lit window here and there
        for wx in (x + w * 0.2, x + w * 0.62):
            box = (wx, top + h * 0.22, wx + w * 0.18, top + h * 0.22 + h * 0.2)
            lit = night and i % 2 == 1 and wx < x + w * 0.5
            d.rectangle(box, fill=(250, 200, 110) if lit else ((44, 42, 56) if night else (40, 38, 46)))
        d.rectangle((x + w * 0.42, ground - h * 0.42, x + w * 0.58, ground), fill=(30, 28, 36) if not night else (12, 10, 18))
    for x in range(S):
        t = min(1, max(0, (x - S * 0.36) / (S * 0.14)))
        d.line([(x, ground), (x, S)], fill=lerp((92, 88, 86), (34, 32, 40), t))
    # night street: zombies out
    for x, h, lean in ((600, 120, 8), (690, 100, -4), (820, 135, 10), (930, 110, 4), (520, 90, 6)):
        zombie(d, x, ground + 70, h, (6, 6, 10), lean)
    # day: "z z z" over the houses
    zf = font("segoeuib.ttf", 46)
    for i, (x, y) in enumerate(((150, 470), (300, 430), (470, 480))):
        d.text((x, y), "z", font=zf, fill=(255, 255, 255, 200))
        d.text((x + 22, y - 28), "z", font=font("segoeuib.ttf", 32), fill=(255, 255, 255))


def title(img):
    d = ImageDraw.Draw(img)
    big = font("impact.ttf", 136)
    w = d.textlength("HIVELIGHT", font=big)
    x, y = (S - w) / 2, 852
    shadow = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    ImageDraw.Draw(shadow).text((x + 6, y + 6), "HIVELIGHT", font=big, fill=(0, 0, 0, 200))
    shadow = shadow.filter(ImageFilter.GaussianBlur(6))
    img.paste(shadow, (0, 0), shadow)
    d.text((x, y), "HIVELIGHT", font=big, fill=(244, 200, 96))
    sub = font("segoeuib.ttf", 40)
    text = "They sleep by day. They roam by night."
    d.text(((S - d.textlength(text, font=sub)) / 2, 30), text, font=sub, fill=(255, 255, 255))


def icon(poster):
    # moon and one house, readable at 64 px
    img = Image.new("RGB", (256, 256), (16, 16, 34))
    d = ImageDraw.Draw(img)
    d.ellipse((120, 30, 220, 130), fill=(244, 200, 96))
    d.ellipse((145, 18, 245, 118), fill=(16, 16, 34))
    d.rectangle((40, 150, 170, 230), fill=(74, 70, 78))
    d.polygon([(26, 150), (105, 92), (184, 150)], fill=(74, 70, 78))
    d.rectangle((62, 168, 92, 196), fill=(250, 200, 110))
    d.rectangle((0, 230, 256, 256), fill=(34, 32, 40))
    return img.resize((64, 64), Image.LANCZOS)


def panel_button():
    # the button of the debug panel in the game's left column: the same moon and house, no background
    big = Image.new("RGBA", (512, 512), (0, 0, 0, 0))
    moon = Image.new("L", big.size, 0)
    d = ImageDraw.Draw(moon)
    d.ellipse((250, 20, 480, 250), fill=255)
    d.ellipse((310, -10, 540, 220), fill=0)
    big.paste((244, 200, 96, 255), (0, 0), moon)
    d = ImageDraw.Draw(big)
    d.polygon([(20, 290), (200, 150), (380, 290)], fill=(200, 200, 205, 255))
    d.rectangle((60, 290, 340, 480), fill=(200, 200, 205, 255))
    d.rectangle((110, 335, 180, 405), fill=(250, 170, 60, 255))
    d.rectangle((230, 335, 295, 480), fill=(60, 58, 66, 255))
    return big.resize((128, 128), Image.LANCZOS)


def main():
    img = sky()
    draw_sun_moon(img)
    street(img)
    title(img)
    img.save(os.path.join(ROOT, "mod", "42", "poster.png"), optimize=True)
    icon(img).save(os.path.join(ROOT, "mod", "42", "icon.png"), optimize=True)
    os.makedirs(os.path.join(ROOT, "mod", "42", "media", "ui"), exist_ok=True)
    panel_button().save(os.path.join(ROOT, "mod", "42", "media", "ui", "Hivelight_Panel.png"), optimize=True)
    os.makedirs(os.path.join(ROOT, "workshop"), exist_ok=True)
    img.resize((512, 512), Image.LANCZOS).save(os.path.join(ROOT, "workshop", "preview.png"), optimize=True)
    print("ok")


if __name__ == "__main__":
    main()
