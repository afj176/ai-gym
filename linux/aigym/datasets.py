"""Datasets: JSONL import, the deterministic entity split and training-bundle export.

Mirrors windows/src/AiGym/GymDatasets.cs. shared/fixtures/datasets holds the golden cases.
"""
from __future__ import annotations

import math
import re
import shutil
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from . import netjson, store

MAX_SOURCE_BYTES = 128 * 1024 * 1024
MAX_SAVED_BYTES = 256 * 1024 * 1024
MAX_EXAMPLES = 50_000
ROLES = ("system", "user", "assistant")
SPLIT_POLICY = "Exact entity SHA-256 order; first ceil(20%) held out. Semantic duplicates require review."
OWN_SPLIT_POLICY = "The entities of a held-out file the user supplied. Semantic duplicates require review."

# char.IsWhiteSpace: Unicode White_Space (Python's isspace also counts U+001C..U+001F, which .NET does not).
_WHITESPACE = {chr(c) for c in (0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, *range(0x2000, 0x200B))}


def is_blank(text: str | None) -> bool:
    return text is None or all(ch in _WHITESPACE for ch in text)


class DatasetError(ValueError):
    """The equivalent of InvalidDataException: the message is shown to the user as is."""


@dataclass(frozen=True)
class Message:
    role: str
    content: str
    # Optional, assistant messages only: 0 keeps the reply as context without learning from it.
    weight: int | None = None

    def to_json(self) -> dict[str, Any]:
        value: dict[str, Any] = {"role": self.role, "content": self.content}
        if self.weight is not None:
            value["weight"] = self.weight
        return value


@dataclass(frozen=True)
class Example:
    entity: str
    messages: tuple[Message, ...]
    # Optional: "generated" marks a row a model wrote.
    origin: str | None = None

    def to_json(self) -> dict[str, Any]:
        value: dict[str, Any] = {"entity": self.entity, "messages": [m.to_json() for m in self.messages]}
        if self.origin is not None:
            value["origin"] = self.origin
        return value


@dataclass
class Dataset:
    id: str
    name: str
    imported: datetime
    source_hash: str
    examples: tuple[Example, ...]
    content_hash: str = ""
    # Optional: the entities a held-out file of the user's own supplied. When present it replaces the 80/20 split; absent, it is not written.
    held_out: list[str] | None = None
    file: Path | None = field(default=None, compare=False)
    imported_text: str | None = field(default=None, compare=False)

    @property
    def entities(self) -> int:
        return len({x.entity for x in self.examples})

    def to_json(self) -> dict[str, Any]:
        return {
            "Id": self.id,
            "Name": self.name,
            "Imported": netjson.Verbatim(self.imported_text) if self.imported_text else format_time(self.imported),
            "SourceHash": self.source_hash,
            "Examples": [x.to_json() for x in self.examples],
            "ContentHash": self.content_hash,
            **({"HeldOut": list(self.held_out)} if self.held_out is not None else {}),
        }


_TIME = re.compile(r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.(\d+))?(Z|[+-]\d{2}:\d{2})?$")


def format_time(value: datetime) -> netjson.Verbatim:
    """DateTimeOffset as System.Text.Json writes it: seven fractional digits and an explicit offset."""
    value = value.astimezone(timezone.utc)
    return netjson.Verbatim(value.strftime("%Y-%m-%dT%H:%M:%S") + f".{value.microsecond * 10:07d}+00:00")


def parse_time(text: str) -> datetime:
    match = _TIME.match(text)
    if not match:
        raise DatasetError(f"Unrecognized time {text!r}.")
    whole, fraction, offset = match.groups()
    micro = (fraction or "").ljust(6, "0")[:6]
    zone = "+00:00" if offset in (None, "Z") else offset
    return datetime.fromisoformat(f"{whole}.{micro}{zone}")


def content_hash(examples: tuple[Example, ...] | list[Example]) -> str:
    return store.sha256_hex(netjson.dumps([x.to_json() for x in examples]))


def _string(value: Any) -> str | None:
    if value is None or isinstance(value, str):
        return value
    raise TypeError("expected a string")


def _int32(value: Any) -> int | None:
    """A nullable Int32 as System.Text.Json reads it: an integer literal in range; 1.0 or true is a JSON error."""
    if value is None:
        return None
    if isinstance(value, bool) or not isinstance(value, int) or not -2**31 <= value < 2**31:
        raise TypeError("expected an integer")
    return value


def _parse_row(line: str) -> Example | None:
    """JsonSerializer.Deserialize<GymExample>: exact property names, wrong types are a JSON error."""
    value = netjson.loads(line)
    if value is None:
        return None
    if not isinstance(value, dict):
        raise TypeError("expected an object")
    entity = _string(value.get("entity"))
    raw = value.get("messages")
    if raw is not None and not isinstance(raw, list):
        raise TypeError("messages must be an array")
    messages: list[Message | None] | None = None
    if raw is not None:
        messages = []
        for item in raw:
            if item is None:
                messages.append(None)
                continue
            if not isinstance(item, dict):
                raise TypeError("each message must be an object")
            messages.append(Message(_string(item.get("role")), _string(item.get("content")), _int32(item.get("weight"))))  # type: ignore[arg-type]
    return Example(entity, tuple(messages) if messages is not None else None, _string(value.get("origin")))  # type: ignore[arg-type]


def _valid(row: Example) -> bool:
    m = row.messages
    if is_blank(row.entity) or netjson.utf16_length(row.entity) > 500:
        return False
    if m is None or not 1 < len(m) <= 64 or any(x is None for x in m):
        return False
    if m[-1].role != "assistant" or not any(x.role == "user" for x in m):
        return False
    if not all(x.role in ROLES and not is_blank(x.content) and netjson.utf16_length(x.content) <= 32000 for x in m):
        return False
    if any(x.weight not in (None, 0, 1) or (x.weight is not None and x.role != "assistant") for x in m):
        return False
    return any(x.role == "assistant" and x.weight != 0 for x in m) and row.origin in (None, "generated")


def import_jsonl(path: Path) -> Dataset:
    path = Path(path)
    if path.stat().st_size > MAX_SOURCE_BYTES:
        raise DatasetError("Dataset exceeds 128 MiB.")
    # File.ReadAllText: a UTF-8 byte order mark is dropped and invalid bytes become U+FFFD.
    text = path.read_bytes().decode("utf-8-sig", errors="replace")
    examples: list[Example] = []
    for line in text.split("\n"):
        if is_blank(line):
            continue
        if len(examples) >= MAX_EXAMPLES:
            raise DatasetError("Use at most 50,000 examples.")
        try:
            row = _parse_row(line)
        except (ValueError, TypeError) as error:
            raise DatasetError(
                f"Row {len(examples) + 1} of {path.name} is not valid JSON. "
                f"Choose a JSONL file with one conversation per line. ({error})") from error
        if row is None:
            raise DatasetError("Empty example.")
        if not _valid(row):
            raise DatasetError(
                f"Invalid example at row {len(examples) + 1}. Each needs an entity and bounded "
                "user/assistant messages, ending with assistant, with at least one assistant reply to learn from.")
        examples.append(row)
    if len(examples) < 2 or len({x.entity for x in examples}) < 2:
        raise DatasetError("Use at least two examples from distinct entities.")
    rows = tuple(examples)
    return Dataset(str(uuid.uuid4()), path.stem, datetime.now(timezone.utc), store.sha256_hex(text), rows, content_hash(rows))


def validate(dataset: Dataset) -> None:
    ok = (
        dataset.id and dataset.id != "00000000-0000-0000-0000-000000000000"
        and dataset.name is not None and dataset.source_hash is not None
        and 2 <= len(dataset.examples) <= MAX_EXAMPLES
        and all(x.entity is not None and x.messages is not None and all(m.role is not None and m.content is not None for m in x.messages) for x in dataset.examples)
        and dataset.content_hash == content_hash(dataset.examples)
    )
    if not ok:
        raise DatasetError("Saved dataset content changed or is invalid. Re-import the reviewed source.")
    held = dataset.held_out
    if held is not None:
        entities = {x.entity for x in dataset.examples}
        if (not isinstance(held, (list, tuple)) or not held or any(not isinstance(x, str) or x not in entities for x in held)
                or len(set(held)) != len(held) or len(held) >= len(entities)):
            raise DatasetError("The saved dataset's held-out list does not match its conversations. Re-import the reviewed source.")


def save(root: Path, dataset: Dataset) -> Path:
    validate(dataset)
    path = Path(root) / "datasets" / f"{dataset.id}.json"
    store.atomic_json(path, dataset.to_json())
    dataset.file = path
    return path


def from_json(value: dict[str, Any]) -> Dataset:
    examples = []
    for row in value.get("Examples") or []:
        messages = tuple(Message(m.get("role"), m.get("content"), m.get("weight")) for m in (row.get("messages") or []))
        examples.append(Example(row.get("entity"), messages, row.get("origin")))
    held = value.get("HeldOut")
    return Dataset(str(value.get("Id", "")).lower(), value.get("Name"), parse_time(value["Imported"]),
                   value.get("SourceHash"), tuple(examples), value.get("ContentHash", ""), held_out=list(held) if isinstance(held, list) else held,
                   imported_text=value["Imported"])


@dataclass(frozen=True)
class Skipped:
    file: str
    reason: str


def load(root: Path) -> tuple[list[Dataset], list[Skipped]]:
    """Every saved dataset; an unreadable file is left on disk and reported, never hiding the others."""
    folder = Path(root) / "datasets"
    if not folder.is_dir():
        return [], []
    datasets: list[Dataset] = []
    skipped: list[Skipped] = []
    for file in sorted(folder.glob("*.json")):
        try:
            if file.stat().st_size > MAX_SAVED_BYTES:
                raise DatasetError("Saved dataset exceeds its 256 MiB size bound.")
            value = netjson.loads(file.read_text(encoding="utf-8-sig"))
            if not isinstance(value, dict):
                raise DatasetError("The file holds no dataset.")
            data = from_json(value)
            validate(data)
            data.file = file
            datasets.append(data)
        except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
            skipped.append(Skipped(file.name, str(error) or type(error).__name__))
    return datasets, skipped


def held_out(dataset: Dataset) -> set[str]:
    """The dataset's own held-out list when it has one; otherwise the first ceil(20%) of entities in SHA-256 order."""
    own = getattr(dataset, "held_out", None)
    if own is not None:
        return set(own)
    entities = sorted({x.entity for x in dataset.examples}, key=store.sha256_hex)
    return set(entities[: max(1, math.ceil(len(entities) * 0.2))])


def bundle_lines(dataset: Dataset, held: set[str], evaluation: bool) -> str:
    return "".join(netjson.dumps({"messages": x.to_json()["messages"]}) + "\n"
                   for x in dataset.examples if (x.entity in held) == evaluation)


def export(dataset: Dataset, destination: Path) -> Path:
    """Write train.jsonl, evaluation.jsonl and manifest.json into a new folder, staged then renamed."""
    validate(dataset)
    destination = Path(destination).resolve()
    if destination.exists():
        raise DatasetError("Export needs a new folder; existing bundles are preserved.")
    destination.parent.mkdir(parents=True, exist_ok=True)
    stage = destination.parent / f".aigym-{uuid.uuid4()}"
    stage.mkdir()
    try:
        held = held_out(dataset)
        train, evaluation = bundle_lines(dataset, held, False), bundle_lines(dataset, held, True)
        for name, text in (("train.jsonl", train), ("evaluation.jsonl", evaluation)):
            with open(stage / name, "w", encoding="utf-8", newline="") as stream:
                stream.write(text)
        store.atomic_json(stage / "manifest.json", {
            "Version": 1,
            "Kind": "ai-gym-training-handoff",
            "Id": dataset.id,
            "Name": dataset.name,
            "SourceHash": dataset.source_hash,
            "CreatedUtc": format_time(datetime.now(timezone.utc)),
            "SplitPolicy": SPLIT_POLICY if dataset.held_out is None else OWN_SPLIT_POLICY,
            "Examples": [{"EntityHash": store.sha256_hex(x.entity), "Split": "evaluation" if x.entity in held else "train"} for x in dataset.examples],
            "Files": {"TrainSha256": store.sha256_hex(train), "EvaluationSha256": store.sha256_hex(evaluation)},
        })
        stage.rename(destination)
    finally:
        if stage.exists():
            shutil.rmtree(stage, ignore_errors=True)
    return destination


def verify_bundle(folder: Path) -> dict[str, Any]:
    """Read a bundle's manifest and confirm both files still hash to what it records."""
    folder = Path(folder)
    manifest = netjson.loads((folder / "manifest.json").read_text(encoding="utf-8-sig"))
    if manifest.get("Kind") != "ai-gym-training-handoff" or manifest.get("Version") != 1:
        raise DatasetError("This folder is not an AI Gym training bundle.")
    files = manifest.get("Files") or {}
    for name, key in (("train.jsonl", "TrainSha256"), ("evaluation.jsonl", "EvaluationSha256")):
        text = (folder / name).read_bytes().decode("utf-8-sig", errors="replace")
        if store.sha256_hex(text) != str(files.get(key, "")).upper():
            raise DatasetError(f"{name} no longer matches its manifest. Export the bundle again.")
    return manifest
