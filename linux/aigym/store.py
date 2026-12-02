"""The profile folder and atomic JSON files, laid out exactly as the Windows app lays them out."""
from __future__ import annotations

import hashlib
import os
import sys
import uuid
from pathlib import Path
from typing import Any, Iterable

from . import netjson


def app_dir() -> Path:
    return Path(sys.argv[0]).resolve().parent


def root() -> Path:
    """AIGYM_DATA_HOME, then data/ beside the app when portable.flag exists, then the platform data folder."""
    override = os.environ.get("AIGYM_DATA_HOME")
    if override:
        return Path(override)
    if (app_dir() / "portable.flag").exists():
        return app_dir() / "data"
    base = os.environ.get("XDG_DATA_HOME") or str(Path.home() / ".local" / "share")
    return Path(base) / "AiGym"


def sha256_hex(text: str) -> str:
    """GymFiles.Hash: upper-case hex SHA-256 of the UTF-8 text."""
    return hashlib.sha256(text.encode("utf-8", "surrogatepass")).hexdigest().upper()


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest().upper()


def atomic_write_text(path: Path, text: str) -> None:
    atomic_write(path, (text,))


def atomic_write(path: Path, pieces: Iterable[str]) -> None:
    """Text written piece by piece beside its target and renamed into place when complete."""
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_name(f"{path.name}.{uuid.uuid4()}.tmp")
    try:
        with open(temp, "w", encoding="utf-8", newline="") as stream:
            for piece in pieces:
                stream.write(piece)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temp, path)
    finally:
        if temp.exists():
            temp.unlink()


def atomic_json(path: Path, value: Any) -> None:
    """GymFiles.Atomic: indented JSON, UTF-8 without BOM, renamed into place."""
    atomic_write(path, netjson.chunks(value, indent=True))


def read_json(name: str, default: Any = None) -> Any:
    path = root() / name
    if not path.exists():
        return default
    return netjson.loads(path.read_text(encoding="utf-8-sig"))


def write_json(name: str, value: Any) -> None:
    atomic_json(root() / name, value)
