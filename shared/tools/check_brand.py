"""Keep the shared brand data in step with the Windows reference.

    python shared/tools/check_brand.py            # verify
    python shared/tools/check_brand.py --write    # regenerate shared/brand/palettes.json from GymTheme.cs

palettes.json and scope.json are read by the macOS and Linux apps at run time. Windows keeps
its palettes in GymTheme.cs and its pose list in MainWindow.Brand.cs; this check fails when
either drifts from the shared files, or when a pose image is missing.
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
BRAND = REPO / "shared" / "brand"
APP = REPO / "windows" / "src" / "AiGym"
ROLES = ["canvas", "chrome", "panel", "raised", "ink", "muted", "border", "accent", "onAccent", "tint", "heldOut", "success", "warning"]


def expand(hex_color: str) -> str:
    value = hex_color.upper()
    return "#" + "".join(c * 2 for c in value[1:]) if len(value) == 4 else value


def windows_palettes() -> list[dict]:
    source = (APP / "GymTheme.cs").read_text(encoding="utf-8")
    pattern = re.compile(r'new\("(?P<name>[^"]+)", "(?P<description>[^"]+)",\s*new\((?P<light>[^)]*)\),\s*new\((?P<dark>[^)]*)\)\)', re.S)
    palettes = []
    for match in pattern.finditer(source):
        def colors(group: str) -> dict:
            values = re.findall(r'"(#[0-9A-Fa-f]+)"', match.group(group))
            if len(values) != len(ROLES):
                raise SystemExit(f"Unexpected color count in palette {match.group('name')}")
            return dict(zip(ROLES, (expand(v) for v in values)))
        palettes.append({"name": match.group("name"), "description": match.group("description"), "light": colors("light"), "dark": colors("dark")})
    danger = re.search(r'"GymDangerBrush"\] = key == "Light" \? "(#[0-9A-Fa-f]+)" : "(#[0-9A-Fa-f]+)"', source)
    for palette in palettes:
        palette["light"]["danger"], palette["dark"]["danger"] = expand(danger.group(1)), expand(danger.group(2))
    return palettes


def windows_poses() -> list[str]:
    source = (APP / "MainWindow.Brand.cs").read_text(encoding="utf-8")
    block = re.search(r"ScopePoses =\s*\[(.*?)\];", source, re.S).group(1)
    return re.findall(r'"([0-9]{2}-[a-z-]+)"', block)


def main() -> None:
    palettes = {"version": 1, "default": "Studio", "palettes": windows_palettes()}
    if "--write" in sys.argv:
        (BRAND / "palettes.json").write_text(json.dumps(palettes, indent=2) + "\n", encoding="utf-8")
    shared = json.loads((BRAND / "palettes.json").read_text(encoding="utf-8"))
    problems = []
    if shared != palettes:
        problems.append("shared/brand/palettes.json differs from GymTheme.cs (run with --write after a deliberate change)")
    scope = json.loads((BRAND / "scope.json").read_text(encoding="utf-8"))
    poses = [p["file"] for p in scope["poses"]]
    if poses != windows_poses():
        problems.append("shared/brand/scope.json pose list differs from ScopePoses in MainWindow.Brand.cs")
    for pose in poses:
        if not (BRAND / "scope" / f"{pose}.png").exists():
            problems.append(f"missing pose image shared/brand/scope/{pose}.png")
    moments = {m: p for p, ms in ((p["file"], p["moments"]) for p in scope["poses"]) for m in ms}
    for pose in set(moments.values()):
        if pose not in poses:
            problems.append(f"moment refers to unknown pose {pose}")
    # Every pose earns its place: each one marks a moment and is shown somewhere in the Windows app.
    windows_source = "".join(f.read_text(encoding="utf-8") for f in APP.glob("*.cs") if f.name != "MainWindow.Brand.cs")
    for entry in scope["poses"]:
        if not any(not m.startswith("installer.") for m in entry["moments"]):
            problems.append(f"pose {entry['file']} marks no moment in the app")
        if f'"{entry["file"]}"' not in windows_source:
            problems.append(f"pose {entry['file']} is never shown by the Windows app")
    for pose in set(re.findall(r'"([0-9]{2}-[a-z-]+)"', windows_source)) - set(poses):
        problems.append(f"the Windows app shows unknown pose {pose}")
    # macOS and Linux name moments, not files; every moment they name must exist.
    named = set()
    for folder, suffix in ((REPO / "linux" / "aigym", "*.py"), (REPO / "macos" / "Sources", "*.swift")):
        for source in folder.rglob(suffix):
            named.update(re.findall(r'"((?:home|datasets|training|compare|lab|models|appearance|runtime)\.[A-Za-z.-]+)"', source.read_text(encoding="utf-8")))
    known_prefixes = ("home.latest.", "training.state.")
    for moment in sorted(named):
        if moment.rsplit(".", 1)[-1] in ("json", "jsonl", "log", "py", "txt"):
            continue
        if moment not in moments and not moment.endswith(".") and not (moment.startswith(known_prefixes) and moment.rsplit(".", 1)[0] + ".other" in moments):
            problems.append(f"macOS or Linux names unknown moment {moment}")
    # The installer's pose per wizard page comes from the installer. moments.
    for moment in ("welcome", "choose-folder", "ready", "preparing", "installing", "installing.copying", "installing.finishing", "finished"):
        if "installer." + moment not in moments:
            problems.append(f"missing installer moment installer.{moment}")
    if problems:
        raise SystemExit("\n".join("FAIL " + p for p in problems))
    print(f"PASS {len(palettes['palettes'])} palettes and {len(poses)} Scope poses match the Windows reference")


if __name__ == "__main__":
    main()
