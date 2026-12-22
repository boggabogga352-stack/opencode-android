#!/usr/bin/env python3
"""OpenCode CLI v2.2 icon: modern black 3D tile, violet open ring, prompt.
Renders legacy mipmaps, adaptive foreground/background, monochrome, preview."""
from PIL import Image, ImageDraw, ImageFilter
import math, os

S = 1024
RES = os.path.join(os.path.dirname(__file__), "termux-app/app/src/main/res")

def lerp(a, b, t): return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))

def vgrad(size, top, bottom):
    img = Image.new("RGB", (1, size))
    for y in range(size):
        img.putpixel((0, y), lerp(top, bottom, y / max(size - 1, 1)))
    return img.resize((size, size))

def radial_glow(size, center, radius, color, alpha):
    glow = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    d = ImageDraw.Draw(glow)
    cx, cy = center
    d.ellipse([cx - radius, cy - radius, cx + radius, cy + radius], fill=color + (alpha,))
    return glow.filter(ImageFilter.GaussianBlur(radius // 2))

def rounded_mask(size, box, radius):
    m = Image.new("L", (size, size), 0)
    ImageDraw.Draw(m).rounded_rectangle(box, radius=radius, fill=255)
    return m

def draw_motif(img, cx, cy, scale, mono=False):
    """Open ring + chevron + cursor with extruded 3D depth."""
    d = ImageDraw.Draw(img, "RGBA")
    R = 300 * scale
    ring_w = int(74 * scale)
    box = [cx - R, cy - R, cx + R, cy + R]
    # extrusion layers (depth going down-right, darkest first)
    depth = int(26 * scale)
    for i in range(depth, 0, -2):
        t = i / depth
        col = (255, 255, 255, 255) if mono else lerp((124, 58, 237), (46, 16, 101), t) + (255,)
        d.arc([box[0] + i * 0.45, box[1] + i, box[2] + i * 0.45, box[3] + i],
              start=52, end=308, fill=col, width=ring_w)
    # main ring face with vertical violet gradient (drawn in slices)
    face = Image.new("RGBA", img.size, (0, 0, 0, 0))
    fd = ImageDraw.Draw(face)
    fd.arc(box, start=52, end=308, fill=(255, 255, 255, 255), width=ring_w)
    if mono:
        img.alpha_composite(face)
    else:
        grad = vgrad(img.size[0], (196, 181, 253), (109, 40, 217)).convert("RGBA")
        grad.putalpha(face.split()[3])
        img.alpha_composite(grad)
    d = ImageDraw.Draw(img, "RGBA")
    # top highlight on ring
    if not mono:
        d.arc([box[0], box[1] - 6 * scale, box[2], box[3] - 6 * scale],
              start=190, end=300, fill=(237, 233, 255, 95), width=max(5, int(11 * scale)))
    # round caps at ring ends
    for ang in (52, 308):
        ex = cx + R * math.cos(math.radians(ang)); ey = cy + R * math.sin(math.radians(ang))
        r = ring_w / 2
        col = (255, 255, 255, 255) if mono else ((139, 92, 246, 255) if ang == 52 else (167, 139, 250, 255))
        d.ellipse([ex - r, ey - r, ex + r, ey + r], fill=col)
    # chevron > extruded
    pts = [(cx - 104 * scale, cy - 134 * scale), (cx + 34 * scale, cy),
           (cx - 104 * scale, cy + 134 * scale)]
    cw = int(82 * scale)
    for i in range(depth, 0, -2):
        t = i / depth
        col = (255, 255, 255, 255) if mono else lerp((148, 148, 168), (52, 52, 66), t) + (255,)
        p = [(x + i * 0.45, y + i) for x, y in pts]
        d.line(p, fill=col, width=cw, joint="curve")
        for x, y in p:
            d.ellipse([x - cw / 2, y - cw / 2, x + cw / 2, y + cw / 2], fill=col)
    d.line(pts, fill=(255, 255, 255, 255), width=cw, joint="curve")
    for x, y in pts:
        d.ellipse([x - cw / 2, y - cw / 2, x + cw / 2, y + cw / 2], fill=(250, 250, 252, 255))
    if not mono:  # chevron top sheen
        sheen = [(x, y - cw * 0.28) for x, y in pts]
        d.line(sheen, fill=(255, 255, 255, 90), width=max(4, int(14 * scale)), joint="curve")
    # cursor underscore
    cur = [cx + 62 * scale, cy + 104 * scale, cx + 178 * scale, cy + 104 * scale + cw * 0.92]
    for i in range(depth, 0, -2):
        t = i / depth
        col = (255, 255, 255, 255) if mono else lerp((124, 58, 237), (46, 16, 101), t) + (255,)
        d.rounded_rectangle([cur[0] + i * 0.45, cur[1] + i, cur[2] + i * 0.45, cur[3] + i],
                            radius=cw * 0.46, fill=col)
    d.rounded_rectangle(cur, radius=cw * 0.46,
                        fill=(255, 255, 255, 255) if mono else (167, 139, 250, 255))
    return img

def tile(img, box, radius):
    """Glossy black 3D tile: shadow, extrusion, gradient face, bevel, gloss."""
    x0, y0, x1, y1 = box
    shadow = Image.new("RGBA", img.size, (0, 0, 0, 0))
    ImageDraw.Draw(shadow).rounded_rectangle([x0, y0 + 34, x1, y1 + 34], radius=radius,
                                             fill=(0, 0, 0, 190))
    img.alpha_composite(shadow.filter(ImageFilter.GaussianBlur(36)))
    d = ImageDraw.Draw(img, "RGBA")
    for i in range(30, 0, -3):  # side extrusion
        t = i / 30
        d.rounded_rectangle([x0 + i * 0.35, y0 + i, x1 + i * 0.35, y1 + i], radius=radius,
                            fill=lerp((38, 38, 52), (8, 8, 12), t) + (255,))
    face = vgrad(img.size[0], (34, 34, 46), (9, 9, 14)).convert("RGBA")
    face.putalpha(rounded_mask(img.size[0], box, radius))
    img.alpha_composite(face)
    img.alpha_composite(radial_glow(img.size[0], (512, 330), 430, (124, 58, 237), 66))
    d = ImageDraw.Draw(img, "RGBA")
    d.rounded_rectangle(box, radius=radius, outline=(255, 255, 255, 46), width=3)
    d.rounded_rectangle([x0 + 10, y0 + 10, x1 - 10, y1 - 10], radius=radius - 10,
                        outline=(167, 139, 250, 55), width=2)
    # diagonal glass gloss, clipped to tile
    gloss = Image.new("RGBA", img.size, (0, 0, 0, 0))
    gd = ImageDraw.Draw(gloss)
    gd.polygon([(x0, y0), (x1 * 0.78, y0), (x0 + (x1 - x0) * 0.34, y1), (x0, y1)],
               fill=(255, 255, 255, 26))
    gloss = gloss.filter(ImageFilter.GaussianBlur(24))
    gloss.putalpha(Image.composite(gloss.split()[3], Image.new("L", img.size, 0),
                                   rounded_mask(img.size[0], box, radius)))
    img.alpha_composite(gloss)
    return img

def full_icon():
    img = vgrad(S, (10, 10, 16), (3, 3, 6)).convert("RGBA")
    img.alpha_composite(radial_glow(S, (512, 300), 520, (109, 40, 217), 52))
    tile(img, [92, 78, 932, 918], 210)
    draw_motif(img, 500, 492, 0.94)
    return img

def foreground():
    # Adaptive safe zone is the central 66/108: keep tile inside it.
    img = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    tile(img, [196, 182, 828, 814], 158)
    draw_motif(img, 504, 492, 0.70)
    return img

def background():
    img = vgrad(S, (12, 12, 20), (4, 4, 8)).convert("RGBA")
    img.alpha_composite(radial_glow(S, (512, 320), 560, (109, 40, 217), 64))
    return img

def monochrome():
    img = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    draw_motif(img, 512, 512, 0.86, mono=True)
    return img

def save(img, path, size):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    img.resize((size, size), Image.LANCZOS).save(path, optimize=True)
    print(path, size, os.path.getsize(path))

if __name__ == "__main__":
    full, fg, bg, mono = full_icon(), foreground(), background(), monochrome()
    for name, size in [("mdpi", 48), ("hdpi", 72), ("xhdpi", 96),
                       ("xxhdpi", 144), ("xxxhdpi", 192)]:
        save(full, f"{RES}/mipmap-{name}/ic_launcher.png", size)
        circ = full.copy()
        circ.putalpha(rounded_mask(S, [0, 0, S, S], S // 2))
        save(circ, f"{RES}/mipmap-{name}/ic_launcher_round.png", size)
    save(fg, f"{RES}/drawable-xxxhdpi/ic_foreground.png", 432)
    save(bg, f"{RES}/drawable-xxxhdpi/ic_launcher_background.png", 432)
    save(mono, f"{RES}/drawable-xxxhdpi/ic_monochrome.png", 432)
    full.save(os.path.expanduser("~/workspace/your_files/OpenCode-CLI-icon-v2.2.0.png"),
              optimize=True)
    print("preview saved")
