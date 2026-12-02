"""Datasets: JSONL import, the deterministic entity split and training-bundle export.

Mirrors windows/src/AiGym/GymDatasets.cs. shared/fixtures/datasets holds the golden cases.
"""
from __future__ import annotations

import hashlib
import json
import math
import re
import shutil
import threading
import uuid
import weakref
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Iterable, Iterator, TextIO

from . import capacity, netjson, store
from .errors import DatasetError as DatasetError

MAX_SOURCE_BYTES = 1 << 30
MAX_SAVED_BYTES = 2 << 30
MAX_EXAMPLES = 1_000_000
ROLES = ("system", "user", "assistant")
SPLIT_POLICY = "Exact entity SHA-256 order; first ceil(20%) held out. Semantic duplicates require review."
OWN_SPLIT_POLICY = "The entities of a held-out file the user supplied. Semantic duplicates require review."

# char.IsWhiteSpace: Unicode White_Space (Python's isspace also counts U+001C..U+001F, which .NET does not).
_WHITESPACE = {chr(c) for c in (0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, *range(0x2000, 0x200B))}


def is_blank(text: str | None) -> bool:
    if not text:
        return True
    return text[0] in _WHITESPACE and all(ch in _WHITESPACE for ch in text)


@dataclass(frozen=True, slots=True)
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


@dataclass(frozen=True, slots=True)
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
    # Asked for by every page that lists datasets, and slow to work out for a large one. Kept for the examples and list they came from.
    _facts: dict = field(default_factory=dict, init=False, repr=False, compare=False)

    def fact(self, name: str, work: Callable[[], Any]) -> Any:
        known = self._facts.get(name)
        if known is None or known[0] is not self.examples or known[1] is not self.held_out:
            known = self._facts[name] = (self.examples, self.held_out, work())
        return known[2]

    @property
    def entities(self) -> int:
        return self.fact("entities", lambda: len({x.entity for x in self.examples}))

    def to_json(self, lazy: bool = False) -> dict[str, Any]:
        """The saved file's content; with lazy=True the examples are made as they are written (netjson.chunks)."""
        return {
            "Id": self.id,
            "Name": self.name,
            "Imported": netjson.Verbatim(self.imported_text) if self.imported_text else format_time(self.imported),
            "SourceHash": self.source_hash,
            "Examples": netjson.Lazy(x.to_json() for x in self.examples) if lazy else [x.to_json() for x in self.examples],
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
    digest = hashlib.sha256(b"[")
    lead = ""
    for x in examples:
        digest.update((lead + netjson.dumps(x.to_json())).encode("ascii"))
        lead = ","
    digest.update(b"]")
    return digest.hexdigest().upper()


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


# One copy of each role, however many messages have it.
_ROLE = {role: role for role in ROLES}


def _parse_row(line: str, share: dict[str, str] | None = None) -> Example | None:
    """JsonSerializer.Deserialize<GymExample>: exact property names, wrong types are a JSON error.
    Equal entities are kept once when a dictionary to share them in is given."""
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
            role = _string(item.get("role"))
            messages.append(Message(_ROLE.get(role, role), _string(item.get("content")), _int32(item.get("weight"))))  # type: ignore[arg-type]
    if share is not None and entity is not None:
        entity = share.setdefault(entity, entity)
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


def text_lines(reader: TextIO, hashed: Any = None, limit: int = 1 << 24) -> Iterator[str]:
    """The text between line feeds, one line at a time. A hash, when given, receives the whole text as UTF-8."""
    parts: list[str] = []
    while True:
        line = reader.readline(limit)
        if hashed is not None:
            hashed.update(line.encode("utf-8", "surrogatepass"))
        if line.endswith("\n"):
            yield "".join(parts) + line[:-1] if parts else line[:-1]
            parts = []
        elif not line:
            yield "".join(parts)
            return
        else:
            parts.append(line)


def import_jsonl(path: Path) -> Dataset:
    path = Path(path)
    length = path.stat().st_size
    if length > MAX_SOURCE_BYTES:
        raise DatasetError("Dataset exceeds 1 GiB.")
    capacity.require(path.name, length * capacity.LOAD_FACTOR)
    examples: list[Example] = []
    share: dict[str, str] = {}
    digest = hashlib.sha256()
    # File.ReadAllText: a UTF-8 byte order mark is dropped and invalid bytes become U+FFFD.
    with open(path, encoding="utf-8-sig", errors="replace", newline="\n") as reader:
        for number, line in enumerate(text_lines(reader, digest), 1):
            if number % capacity.EVERY == 0:
                capacity.guard("Reading " + path.name)
            if is_blank(line):
                continue
            if len(examples) >= MAX_EXAMPLES:
                raise DatasetError(f"Use at most {MAX_EXAMPLES:,} examples.")
            try:
                row = _parse_row(line, share)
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
    return Dataset(str(uuid.uuid4()), path.stem, datetime.now(timezone.utc), digest.hexdigest().upper(), rows, content_hash(rows))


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

    def bounded() -> Iterator[str]:
        written = 0
        for piece in netjson.chunks(dataset.to_json(lazy=True), indent=True):
            written += len(piece)  # ASCII, so characters are bytes
            if written > MAX_SAVED_BYTES:
                raise DatasetError(f"The saved dataset would exceed its {_bound()} size bound. Keep fewer conversations.")
            yield piece
    store.atomic_write(path, bounded())
    dataset.file = path
    _remember(path, dataset)
    return path


def _bound() -> str:
    return f"{MAX_SAVED_BYTES / (1 << 30):g} GiB"


def _example(row: dict[str, Any], share: dict[str, str]) -> Example:
    messages = tuple(Message(_ROLE.get(m.get("role"), m.get("role")), m.get("content"), m.get("weight")) for m in (row.get("messages") or []))
    entity = row.get("entity")
    return Example(share.setdefault(entity, entity) if isinstance(entity, str) else entity, messages, row.get("origin"))


def from_json(value: dict[str, Any]) -> Dataset:
    share: dict[str, str] = {}
    return _from_json(value, tuple(_example(row, share) for row in value.get("Examples") or []))


def _from_json(value: dict[str, Any], examples: tuple[Example, ...]) -> Dataset:
    held = value.get("HeldOut")
    return Dataset(str(value.get("Id", "")).lower(), value.get("Name"), parse_time(value["Imported"]),
                   value.get("SourceHash"), examples, value.get("ContentHash", ""), held_out=list(held) if isinstance(held, list) else held,
                   imported_text=value["Imported"])


class _JsonReader:
    """Reads one JSON document a piece at a time, so a large saved dataset is never held as one string."""
    _decode = json.JSONDecoder(parse_constant=netjson._reject_constant).raw_decode

    def __init__(self, stream: TextIO, step: int = 1 << 20) -> None:
        self.stream, self.step = stream, step
        self.buffer, self.at, self.ended = "", 0, False

    def _more(self) -> bool:
        if self.ended:
            return False
        rest = self.buffer[self.at:]
        # A value longer than the buffer doubles it, so it is not parsed again for every step.
        piece = self.stream.read(max(self.step, len(rest)))
        self.ended = not piece
        self.buffer, self.at = rest + piece, 0
        return not self.ended

    def peek(self) -> str:
        """The next character that is not white space, or "" at the end."""
        while True:
            while self.at < len(self.buffer):
                if self.buffer[self.at] not in " \t\n\r":
                    return self.buffer[self.at]
                self.at += 1
            if not self._more():
                return ""

    def expect(self, wanted: str) -> None:
        if self.peek() != wanted:
            raise ValueError(f"Expected '{wanted}'.")
        self.at += 1

    def value(self) -> Any:
        if not self.peek():
            raise ValueError("The file is cut short.")
        while True:
            try:
                found, end = self._decode(self.buffer, self.at)
            except json.JSONDecodeError:
                if not self._more():
                    raise
                continue
            # A number that reaches the end of the buffer may go on in the next piece.
            if end == len(self.buffer) and self._more():
                continue
            self.at = end
            return found

    def items(self, close: str) -> Iterator[None]:
        """Stops before each item of the list or object just opened."""
        if self.peek() != close:
            while True:
                yield
                if self.peek() == close:
                    break
                self.expect(",")
        self.at += 1


def _read_saved(file: Path) -> Dataset:
    share: dict[str, str] = {}
    value: dict[str, Any] = {}
    examples: list[Example] = []
    with open(file, encoding="utf-8-sig") as stream:
        reader = _JsonReader(stream)
        if reader.peek() != "{":
            reader.value()
            raise DatasetError("The file holds no dataset.")
        reader.expect("{")
        for _ in reader.items("}"):
            if reader.peek() != '"':
                raise ValueError("Expected a property name.")
            key = reader.value()
            reader.expect(":")
            if key == "Examples" and reader.peek() == "[":
                reader.expect("[")
                examples = []
                for _ in reader.items("]"):
                    examples.append(_example(reader.value(), share))
                    if len(examples) % capacity.EVERY == 0:
                        capacity.guard("This dataset")
                    if len(examples) > MAX_EXAMPLES:
                        raise DatasetError("Saved dataset content changed or is invalid. Re-import the reviewed source.")
            else:
                value[key] = reader.value()
                if key == "Examples":
                    share.clear()
                    examples = [_example(row, share) for row in value[key] or []]
        if reader.peek():
            raise ValueError("There is text after the dataset.")
    return _from_json(value, tuple(examples))


@dataclass(frozen=True)
class Skipped:
    file: str
    reason: str


# Pages list datasets often. A file that has not changed since it was verified is not read again while something still holds it,
# and two pages never read it at once.
_verified: dict[str, tuple[tuple[int, int, int], weakref.ref]] = {}
_loading = threading.Lock()


def _remember(path: Path, dataset: Dataset, info: Any = None) -> None:
    info = info or path.stat()
    _verified[str(path)] = ((info.st_ino, info.st_size, info.st_mtime_ns), weakref.ref(dataset))


def load(root: Path) -> tuple[list[Dataset], list[Skipped]]:
    """Every saved dataset; an unreadable file is left on disk and reported, never hiding the others."""
    with _loading:
        return _load(root)


def _load(root: Path) -> tuple[list[Dataset], list[Skipped]]:
    folder = Path(root) / "datasets"
    if not folder.is_dir():
        return [], []
    datasets: list[Dataset] = []
    skipped: list[Skipped] = []
    for file in sorted(folder.glob("*.json")):
        try:
            info = file.stat()
            if info.st_size > MAX_SAVED_BYTES:
                raise DatasetError(f"Saved dataset exceeds its {_bound()} size bound.")
            known = _verified.get(str(file))
            data = known[1]() if known is not None and known[0] == (info.st_ino, info.st_size, info.st_mtime_ns) else None
            if data is None:
                capacity.require("This dataset", info.st_size * capacity.LOAD_FACTOR)
                data = _read_saved(file)
                validate(data)
                data.file = file
                # The pages show these, and working them out belongs on this thread rather than theirs.
                data.entities, held_out(data)
                _remember(file, data, info)
            datasets.append(data)
        except (OSError, ValueError, KeyError, TypeError, AttributeError, RecursionError, MemoryError) as error:
            skipped.append(Skipped(file.name, capacity.explain(error)))
    return datasets, skipped


def held_out(dataset: Dataset) -> set[str]:
    """The dataset's own held-out list when it has one; otherwise the first ceil(20%) of entities in SHA-256 order."""
    return dataset.fact("held", lambda: _held_out(dataset))


def _held_out(dataset: Dataset) -> set[str]:
    if dataset.held_out is not None:
        return set(dataset.held_out)
    return first_fifth(x.entity for x in dataset.examples)


def first_fifth(entities: Iterable[str]) -> set[str]:
    # Bytes sort as their upper-case hex does, in half the memory.
    ordered = sorted(set(entities), key=lambda x: hashlib.sha256(x.encode("utf-8", "surrogatepass")).digest())
    return set(ordered[: max(1, math.ceil(len(ordered) * 0.2))])


def bundle_rows(dataset: Dataset, held: set[str], evaluation: bool) -> Iterator[str]:
    for x in dataset.examples:
        if (x.entity in held) == evaluation:
            yield netjson.dumps({"messages": [m.to_json() for m in x.messages]}) + "\n"


def bundle_lines(dataset: Dataset, held: set[str], evaluation: bool) -> str:
    return "".join(bundle_rows(dataset, held, evaluation))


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
        hashes = []
        for name, evaluation in (("train.jsonl", False), ("evaluation.jsonl", True)):
            with open(stage / name, "w", encoding="utf-8", newline="") as stream:
                stream.writelines(bundle_rows(dataset, held, evaluation))
            hashes.append(store.sha256_file(stage / name))
        store.atomic_json(stage / "manifest.json", {
            "Version": 1,
            "Kind": "ai-gym-training-handoff",
            "Id": dataset.id,
            "Name": dataset.name,
            "SourceHash": dataset.source_hash,
            "CreatedUtc": format_time(datetime.now(timezone.utc)),
            "SplitPolicy": SPLIT_POLICY if dataset.held_out is None else OWN_SPLIT_POLICY,
            "Examples": netjson.Lazy({"EntityHash": store.sha256_hex(x.entity), "Split": "evaluation" if x.entity in held else "train"}
                                     for x in dataset.examples),
            "Files": {"TrainSha256": hashes[0], "EvaluationSha256": hashes[1]},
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
        digest = hashlib.sha256()
        with open(folder / name, encoding="utf-8-sig", errors="replace", newline="") as stream:
            for piece in iter(lambda: stream.read(1 << 20), ""):
                digest.update(piece.encode("utf-8"))
        if digest.hexdigest().upper() != str(files.get(key, "")).upper():
            raise DatasetError(f"{name} no longer matches its manifest. Export the bundle again.")
    return manifest
