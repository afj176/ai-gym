"""Refuses work that this computer's free memory or disk cannot hold, with a reason, instead of running out part way.

Mirrors Capacity in windows/src/AiGym/GymDatasets.cs; shared/CONTRACTS.md ("Memory") gives the messages.
"""
from __future__ import annotations

import ctypes
import gc
import shutil
import sys
from pathlib import Path
from typing import Callable

from .errors import DatasetError

# Left free for the rest of the computer.
RESERVE = 512 << 20
# Memory needed to open, map and check a text file, and to import AI Gym JSONL or load a saved dataset, as multiples of the
# file's size. Measured here with 90,000 and 900,000 rows: 2 to 4 times to open, 1.3 to 2.9 times to load. Very short rows take
# more than that for their size, and guard() catches them.
OPEN_FACTOR = 5
# A single JSON document is parsed whole before its rows are taken: 5.7 times its size at its peak.
DOCUMENT_FACTOR = 7
LOAD_FACTOR = 3
# How many rows or conversations pass between two looks at free memory.
EVERY = 8192
UNLIMITED = sys.maxsize


def _number(path: Path) -> int | None:
    try:
        return int(path.read_text().strip())
    except (OSError, ValueError):  # "max" is no limit
        return None


def _cgroup_free(root: Path = Path("/sys/fs/cgroup"), membership: Path = Path("/proc/self/cgroup")) -> int:
    """What this process's control groups (a container, a systemd slice) still allow. File cache they can drop counts as free."""
    try:
        own = next((line[3:] for line in membership.read_text().splitlines() if line.startswith("0::")), "/")
    except OSError:
        return UNLIMITED
    free = UNLIMITED
    folder = root / own.strip().lstrip("/")
    for group in (folder, *folder.parents):
        if group != root and root not in group.parents:
            break
        limit, used = _number(group / "memory.max"), _number(group / "memory.current")
        if limit is None or used is None:
            continue
        try:
            for line in (group / "memory.stat").read_text().splitlines():
                if line.startswith("inactive_file "):
                    used -= int(line.split()[1])
                    break
        except (OSError, ValueError):
            pass
        free = min(free, limit - used)
    return free


def read_free() -> int:
    """MemAvailable, or what the control group leaves when that is less; unlimited when neither can be read."""
    available = UNLIMITED
    try:
        with open("/proc/meminfo", encoding="ascii", errors="replace") as stream:
            for line in stream:
                if line.startswith("MemAvailable:"):
                    available = int(line.split()[1]) * 1024
                    break
    except (OSError, ValueError, IndexError):
        pass
    return min(available, _cgroup_free())


# Free memory in bytes. Replaceable by the checks.
free: Callable[[], int] = read_free


def size(count: int) -> str:
    return f"{count / (1 << 30):.1f} GB" if count >= 1 << 30 else f"{max(0, count >> 20)} MB"


def require(what: str, count: int) -> None:
    """Before starting: the estimate must fit in free memory with the reserve left over."""
    room = free() - RESERVE
    if room < count:
        _collect()
        room = free() - RESERVE
    if room < count:
        raise DatasetError(f"{what} needs about {size(count)} of memory, and {size(max(0, room))} is available. "
                           "Close other apps, stop a running model, or split the file.")


def guard(what: str) -> None:
    """During long work: stops while there is still memory to say so."""
    if free() >= RESERVE // 2:
        return
    _collect()
    if free() >= RESERVE // 2:
        return
    raise DatasetError(f"{what} was stopped because this computer is almost out of memory. "
                       "Close other apps, stop a running model, or use a smaller file.")


def _collect() -> None:
    """Returns what Python no longer uses to the system."""
    gc.collect()
    try:
        ctypes.CDLL(None).malloc_trim(0)
    except (OSError, AttributeError):  # not glibc
        pass


def require_disk(folder: str | Path, count: int) -> None:
    folder = Path(folder)
    while not folder.exists() and folder != folder.parent:
        folder = folder.parent
    try:
        room = shutil.disk_usage(folder).free
    except OSError:
        return
    if room < count:
        raise OSError(f"This needs about {size(count)} of disk space, and {size(room)} is free. Nothing was saved.")


def explain(error: BaseException) -> str:
    """What to show for an error; Python's MemoryError has no message of its own."""
    if isinstance(error, MemoryError):
        return "This computer ran out of memory. Close other apps, stop a running model, or use a smaller file."
    return str(error) or type(error).__name__
