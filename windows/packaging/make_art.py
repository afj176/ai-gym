"""Draw the installer's Scope art from shared/brand (needs Pillow).

    python windows/packaging/make_art.py

Setup shows Scope on every wizard page. Which pose marks which page comes from the installer.
moments in shared/brand/scope.json; this script crops each pose to the character and writes the
PNG files AiGym.iss includes. Run it again after a pose or a moment changes and commit the result.
"""
from __future__ import annotations

import json
from pathlib import Path

from PIL import Image

HERE = Path(__file__).resolve().parent
BRAND = HERE.parents[1] / "shared" / "brand"
OUT = HERE / "art"

# file name -> (installer moment, canvas size in pixels, share of the canvas the character may fill)
SIDE = (492, 942)      # the tall panel on the Welcome and Finished pages (164 x 314 at 100%)
HEADER = (174, 174)    # the square at the right of the page header (58 x 58 at 100%)
STAGE = (720, 480)     # the art under the progress bar while files are installed (240 x 160 at 100%)
ART = {
    "welcome.png": ("installer.welcome", SIDE, 0.94),
    "finished.png": ("installer.finished", SIDE, 0.94),
    "page-choose-folder.png": ("installer.choose-folder", HEADER, 1.0),
    "page-ready.png": ("installer.ready", HEADER, 1.0),
    "page-preparing.png": ("installer.preparing", HEADER, 1.0),
    "installing-1.png": ("installer.installing", STAGE, 1.0),
    "installing-2.png": ("installer.installing.copying", STAGE, 1.0),
    "installing-3.png": ("installer.installing.finishing", STAGE, 1.0),
}


def main() -> None:
    scope = json.loads((BRAND / "scope.json").read_text(encoding="utf-8"))
    poses = {moment: pose["file"] for pose in scope["poses"] for moment in pose["moments"]}
    OUT.mkdir(exist_ok=True)
    for name, (moment, size, fill) in ART.items():
        pose = Image.open(BRAND / "scope" / f"{poses[moment]}.png").convert("RGBA")
        character = pose.crop(pose.getchannel("A").point(lambda a: 255 if a > 8 else 0).getbbox())
        scale = min(size[0] * fill / character.width, size[1] * fill / character.height)
        character = character.resize((round(character.width * scale), round(character.height * scale)), Image.LANCZOS)
        canvas = Image.new("RGBA", size, (0, 0, 0, 0))
        canvas.paste(character, ((size[0] - character.width) // 2, (size[1] - character.height) // 2), character)
        canvas.save(OUT / name, optimize=True)
        print(f"{name}: {poses[moment]} for {moment}")
    icon = Image.open(BRAND / scope["icon"]).convert("RGBA").resize(HEADER, Image.LANCZOS)
    icon.save(OUT / "header.png", optimize=True)
    print("header.png: " + scope["icon"])


if __name__ == "__main__":
    main()
