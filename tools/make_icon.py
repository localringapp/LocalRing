# The app icon in the "night instrument" look: ink ground, a watch-bezel of 60 ticks,
# a brass progress arc and a brushed titanium ring. Drawn at 4x and scaled down; no alpha.
# Usage: python3 -I tools/make_icon.py ios/App/Assets.xcassets/AppIcon.appiconset/icon.png (needs Pillow and numpy).
import math, sys
import numpy as np
from PIL import Image, ImageDraw, ImageFilter

S = 4096; k = S / 1024; c = S / 2
def hexrgb(h): return tuple(int(h[i:i+2], 16) for i in (0, 2, 4))

# Ground: ink with a faint warm glow from the top.
y, x = np.mgrid[0:S, 0:S].astype(np.float32)
ink = np.array(hexrgb("0F0E0D"), np.float32)
brass = np.array(hexrgb("D9A35B"), np.float32)
d = np.hypot(x - c, y - 0.12 * S) / (0.85 * S)
glow = np.clip(1 - d, 0, 1) ** 2 * 0.16
img = ink[None, None, :] * (1 - glow[..., None]) + brass[None, None, :] * glow[..., None]
base = Image.fromarray(img.clip(0, 255).astype(np.uint8), "RGB")

draw = ImageDraw.Draw(base, "RGBA")
# Bezel ticks: 60, every fifth longer and brighter.
R = 392 * k
for i in range(60):
    a = math.radians(i * 6 - 90)
    major = i % 5 == 0
    r0 = R - (40 if major else 22) * k
    w = (9 if major else 5) * k
    col = (242, 238, 231, 150 if major else 70)
    draw.line([(c + r0 * math.cos(a), c + r0 * math.sin(a)), (c + R * math.cos(a), c + R * math.sin(a))], fill=col, width=int(w))

# Brass arc, from the top clockwise, with round caps and a soft glow.
arcR, arcW, frac = 318 * k, 26 * k, 0.72
arc = Image.new("RGBA", (S, S), (0, 0, 0, 0))
ad = ImageDraw.Draw(arc)
track = (242, 238, 231, 26)
ImageDraw.Draw(base, "RGBA").ellipse([c - arcR, c - arcR, c + arcR, c + arcR], outline=track, width=int(arcW))
ad.arc([c - arcR, c - arcR, c + arcR, c + arcR], -90, -90 + 360 * frac, fill=hexrgb("D9A35B") + (255,), width=int(arcW))
for ang in (-90, -90 + 360 * frac):
    a = math.radians(ang); px, py = c + (arcR - arcW / 2) * math.cos(a), c + (arcR - arcW / 2) * math.sin(a)
    ad.ellipse([px - arcW / 2, py - arcW / 2, px + arcW / 2, py + arcW / 2], fill=hexrgb("D9A35B") + (255,))
glow_layer = arc.filter(ImageFilter.GaussianBlur(28 * k))
g = np.array(glow_layer, np.float32); g[..., 3] *= 0.45
base = Image.alpha_composite(base.convert("RGBA"), Image.fromarray(g.astype(np.uint8), "RGBA"))
base = Image.alpha_composite(base, arc)

# Titanium ring: an annulus with an angular brushed-metal gradient and a soft shadow.
ro, ri = 205 * k, 142 * k
r = np.hypot(x - c, y - c)
theta = (np.arctan2(y - c, x - c) + math.pi / 2) % (2 * math.pi) / (2 * math.pi)
stops = [(0.0, 0.42), (0.18, 0.86), (0.36, 0.50), (0.58, 0.93), (0.80, 0.46), (1.0, 0.42)]
lum = np.interp(theta, [s for s, _ in stops], [v for _, v in stops])
radial = 1 - 0.10 * np.abs((r - (ro + ri) / 2) / ((ro - ri) / 2))   # slightly brighter mid-band
lum = (lum * radial).clip(0, 1)
metal = np.stack([lum * 236, lum * 233, lum * 228], -1)
aa = 1.5 * k
mask = np.clip((ro - r) / aa + 0.5, 0, 1) * np.clip((r - ri) / aa + 0.5, 0, 1)
shadow = Image.fromarray((np.clip((ro + 6 * k - r) / aa, 0, 1) * np.clip((r - ri) / aa, 0, 1) * 150).astype(np.uint8), "L")
shadow = shadow.filter(ImageFilter.GaussianBlur(24 * k))
sh = Image.new("RGBA", (S, S), (0, 0, 0, 0)); sh.putalpha(shadow)
sh = sh.transform((S, S), Image.AFFINE, (1, 0, 0, 0, 1, -18 * k))
base = Image.alpha_composite(base, sh)
ring = Image.fromarray(np.dstack([metal, mask * 255]).clip(0, 255).astype(np.uint8), "RGBA")
base = Image.alpha_composite(base, ring)
# Hairline edges on the ring.
ed = ImageDraw.Draw(base, "RGBA")
ed.ellipse([c - ro, c - ro, c + ro, c + ro], outline=(255, 255, 255, 34), width=int(2 * k))
ed.ellipse([c - ri, c - ri, c + ri, c + ri], outline=(0, 0, 0, 110), width=int(3 * k))

out = base.convert("RGB").resize((1024, 1024), Image.LANCZOS)
out.save(sys.argv[1], "PNG")
