"""Scope, the five palettes and appearance preferences, read from shared/brand."""
from __future__ import annotations

import json
import os
from dataclasses import dataclass
from functools import lru_cache
from pathlib import Path

from . import store


@lru_cache(maxsize=1)
def brand_dir() -> Path:
    """Installed builds keep the brand folder beside the package; a checkout uses shared/brand."""
    here = Path(__file__).resolve().parent
    for candidate in (
        Path(os.environ["AIGYM_BRAND_DIR"]) if os.environ.get("AIGYM_BRAND_DIR") else None,
        here / "brand",
        here.parent.parent / "shared" / "brand",
        Path("/usr/share/aigym/brand"),
    ):
        if candidate and (candidate / "scope.json").exists():
            return candidate
    raise FileNotFoundError("Scope's brand folder was not found. Set AIGYM_BRAND_DIR.")


@lru_cache(maxsize=1)
def scope() -> dict:
    return json.loads((brand_dir() / "scope.json").read_text(encoding="utf-8"))


@lru_cache(maxsize=1)
def moments() -> dict[str, str]:
    return {moment: pose["file"] for pose in scope()["poses"] for moment in pose["moments"]}


def pose_path(pose: str) -> Path:
    return brand_dir() / "scope" / f"{pose}.png"


def moment_path(moment: str, fallback: str = "home.welcome") -> Path:
    table = moments()
    return pose_path(table.get(moment) or table[fallback])


def icon_path() -> Path:
    return brand_dir() / scope()["icon"]


def training_state_moment(state: str) -> str:
    known = {"Ready", "Interrupted", "Resuming", "Training", "Starting", "Completed", "Error"}
    return f"training.state.{state if state in known else 'other'}"


@dataclass(frozen=True)
class Palette:
    name: str
    description: str
    light: dict[str, str]
    dark: dict[str, str]


@lru_cache(maxsize=1)
def palettes() -> tuple[Palette, ...]:
    data = json.loads((brand_dir() / "palettes.json").read_text(encoding="utf-8"))
    return tuple(Palette(p["name"], p["description"], p["light"], p["dark"]) for p in data["palettes"])


def find_palette(name: str | None) -> Palette:
    return next((p for p in palettes() if p.name == name), palettes()[0])


# appearance.json is shared with Windows (AppPreferences): Theme is Default (follow the system), Light or Dark.
THEMES = ("Default", "Light", "Dark")


@dataclass
class Appearance:
    theme: str = "Default"
    palette: str = "Studio"
    reduced_motion: bool = False
    extra: dict | None = None
    # The saved window placement, as Windows writes it: {"X", "Y", "Width", "Height", "Maximized"}.
    window: dict | None = None
    # Why appearance.json could not be read. An unreadable file is kept as it is and never overwritten.
    error: str | None = None

    @property
    def readable(self) -> bool:
        return self.error is None

    @classmethod
    def load(cls) -> "Appearance":
        try:
            raw = store.read_json("appearance.json", {})
            if raw is None:
                raw = {}
            if not isinstance(raw, dict):
                raise ValueError("appearance.json does not hold an object.")
        except (OSError, ValueError, UnicodeDecodeError) as error:
            return cls(error=str(error) or type(error).__name__)
        theme = raw.get("Theme") if raw.get("Theme") in THEMES else "Default"
        return cls(theme, find_palette(raw.get("Palette")).name, bool(raw.get("ReducedMotion", False)), raw, placement(raw.get("Window")))

    def save(self) -> None:
        if not self.readable:
            raise ValueError("Repair appearance.json before changing appearance.")
        # Keep fields this client does not use (FontSize) so Windows reads its own values back.
        value = dict(self.extra or {"FontSize": 14, "Window": None})
        value.update({"Theme": self.theme, "ReducedMotion": self.reduced_motion, "Palette": self.palette})
        if self.window is not None:
            value["Window"] = self.window
        order = ["Theme", "FontSize", "ReducedMotion", "Window", "Palette"]
        store.write_json("appearance.json", {k: value[k] for k in order if k in value} | {k: v for k, v in value.items() if k not in order})


def placement(raw) -> dict | None:
    """A saved WindowPlacement worth restoring (Windows restores only sizes above 400 × 300)."""
    if not isinstance(raw, dict):
        return None
    try:
        value = {"X": int(raw.get("X", 0)), "Y": int(raw.get("Y", 0)), "Width": int(raw["Width"]), "Height": int(raw["Height"]),
                 "Maximized": bool(raw.get("Maximized", False))}
    except (KeyError, TypeError, ValueError):
        return None
    return value if value["Width"] > 400 and value["Height"] > 300 else None
