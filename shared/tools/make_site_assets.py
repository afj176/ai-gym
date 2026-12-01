"""Draw the website's Scope images from shared/brand (needs Pillow).

    python shared/tools/make_site_assets.py

Writes site/assets/scope/<pose>.webp (each pose cropped to the character, 360 px tall),
site/assets/scope-icon.png and site/assets/og-image.png. Run it again after a pose changes.
The script is not part of the published page's behavior; it only prepares images.
"""
from __future__ import annotations

import json
import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

SITE = Path(__file__).resolve().parents[2] / "site"
BRAND = SITE.parent / "shared" / "brand"
OUT = SITE / "assets" / "scope"


def character(pose: str) -> Image.Image:
    image = Image.open(BRAND / "scope" / f"{pose}.png").convert("RGBA")
    return image.crop(image.getchannel("A").point(lambda a: 255 if a > 8 else 0).getbbox())


def font(size: int, bold: bool = True) -> ImageFont.FreeTypeFont:
    for name in (("segoeuib.ttf", "arialbd.ttf", "DejaVuSans-Bold.ttf") if bold else ("segoeui.ttf", "arial.ttf", "DejaVuSans.ttf")):
        try:
            return ImageFont.truetype(name, size)
        except OSError:
            continue
    sys.exit("No usable font found for the social image.")


def main() -> None:
    scope = json.loads((BRAND / "scope.json").read_text(encoding="utf-8"))
    OUT.mkdir(parents=True, exist_ok=True)
    sizes = {}
    for entry in scope["poses"]:
        cut = character(entry["file"])
        cut = cut.resize((round(cut.width * 360 / cut.height), 360), Image.LANCZOS)
        cut.save(OUT / f"{entry['file']}.webp", quality=88, method=6)
        sizes[entry["file"]] = cut.size
    print(json.dumps(sizes))
    Image.open(BRAND / scope["icon"]).convert("RGBA").resize((128, 128), Image.LANCZOS).save(SITE / "assets" / "scope-icon.png", optimize=True)

    # Social card: 1200 x 630, the page's dark ground, the headline and Scope waving.
    card = Image.new("RGB", (1200, 630), "#10131A")
    draw = ImageDraw.Draw(card)
    for x in range(0, 1200, 48):
        draw.line([(x, 0), (x, 630)], fill="#151B24")
    for y in range(0, 630, 48):
        draw.line([(0, y), (1200, y)], fill="#151B24")
    icon = Image.open(BRAND / scope["icon"]).convert("RGBA").resize((64, 64), Image.LANCZOS)
    card.paste(icon, (80, 76), icon)
    draw.text((160, 84), "AI Gym", font=font(40), fill="#EEF1F7")
    draw.text((80, 210), "Teach a local model.", font=font(64), fill="#EEF1F7")
    draw.text((80, 290), "Keep the proof.", font=font(64), fill="#FDC201")
    draw.text((80, 430), "Train LoRA adapters on your own computer,", font=font(30, bold=False), fill="#B9C2D4")
    draw.text((80, 472), "then compare the answers side by side.", font=font(30, bold=False), fill="#B9C2D4")
    wave = character("20-welcome")
    wave = wave.resize((round(wave.width * 380 / wave.height), 380), Image.LANCZOS)
    card.paste(wave, (1200 - wave.width - 60, 140), wave)
    card.save(SITE / "assets" / "og-image.png", optimize=True)


if __name__ == "__main__":
    main()
