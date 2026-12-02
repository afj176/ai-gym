"""Bring-your-own data: read a local file, detect its shape, turn its rows into conversations, then check and
size the result. The output is an ordinary dataset, so review, the entity split and export are unchanged.

Mirrors windows/src/AiGym/DatasetSources.cs; Parquet is read by parquet.py, a port of DatasetSources.Parquet.cs.
shared/CONTRACTS.md ("Adding a dataset from your own files") describes the rules; shared/fixtures/sources holds
the golden cases that this module reproduces byte for byte.

.NET details that matter for parity: strings are UTF-16 (lengths and ordinal order count code units), cells keep
the raw JSON text of numbers, booleans, lists and objects, and name lookups use OrdinalIgnoreCase.
"""
from __future__ import annotations

import codecs
import functools
import hashlib
import io
import itertools
import math
import re
import unicodedata
import uuid
from dataclasses import dataclass, field, replace
from datetime import datetime, timedelta, timezone
from json.decoder import scanstring
from pathlib import Path
from typing import Any, BinaryIO, Iterable, Iterator

import json

from . import capacity, datasets, netjson, parquet, store, web
from .datasets import DatasetError, Example, Message, is_blank

MAX_FILE_BYTES = 4096 * 1024 * 1024
# Text files larger than this are read from their start only, and no file gives more than MAX_ROWS rows.
MAX_TEXT_BYTES = 1 << 30
MAX_ROWS = 1_000_000
MAX_DOCUMENT_BYTES = 96 * 1024 * 1024
DEFAULT_KEEP = 10_000
MAX_ISSUES = 50
PROFILE_ROWS = 10_000
DISTINCT_CAP = 1000
EXTENSIONS = (".jsonl", ".ndjson", ".json", ".csv", ".tsv", ".parquet")

AIGYM, MESSAGES, SHAREGPT, ALPACA, PROMPT_RESPONSE, TURN_PER_ROW, THREADS = (
    "AiGym", "Messages", "ShareGPT", "Alpaca", "PromptResponse", "TurnPerRow", "Threads")
SHAPES = (
    (AIGYM, "AI Gym rows", "entity and messages"),
    (MESSAGES, "Messages", "role / content lists"),
    (SHAREGPT, "ShareGPT", "from / value lists"),
    (ALPACA, "Alpaca", "instruction, input, output"),
    (PROMPT_RESPONSE, "Prompt + response", "one turn each per row"),
    (TURN_PER_ROW, "One row per turn", "grouped by a conversation ID"),
    (THREADS, "Threads by parent ID", "each reply points at the message it answers"),
)

# ---------------------------------------------------------------- .NET string helpers

_WHITESPACE = datasets._WHITESPACE  # char.IsWhiteSpace


def trim(text: str) -> str:
    """String.Trim(): removes char.IsWhiteSpace characters from both ends."""
    start, end = 0, len(text)
    while start < end and text[start] in _WHITESPACE:
        start += 1
    while end > start and text[end - 1] in _WHITESPACE:
        end -= 1
    return text[start:end]


@functools.lru_cache(maxsize=4096)
def _upper_char(ch: str) -> str:
    # OrdinalIgnoreCase upper-cases one character at a time with the simple mapping; dotless i and long s stay.
    if ch in ("ı", "ſ"):
        return ch
    up = ch.upper()
    return up if len(up) == 1 else ch


def fold(text: str) -> str:
    """A key that compares like StringComparer.OrdinalIgnoreCase."""
    if text.isascii():
        return text.upper()
    return "".join(_upper_char(ch) for ch in text)


def ordinal_key(text: str) -> bytes:
    """Sort key for string.CompareOrdinal: UTF-16 code units."""
    return text.encode("utf-16-be", "surrogatepass")


def utf16_len(text: str) -> int:
    return netjson.utf16_length(text) if not text.isascii() else len(text)


_NUMBER_TEXT = re.compile(r"[ \t\n\v\f\r]*([+-]?(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]+)?)[ \t\n\v\f\r]*\Z")
_SYMBOL_TEXT = re.compile(r"[ \t\n\v\f\r]*([+-]?)(infinity|nan|∞)[ \t\n\v\f\r]*\Z", re.IGNORECASE)


def parse_double(text: str) -> float | None:
    """double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture): the value, or None."""
    match = _NUMBER_TEXT.match(text)
    if match:
        return float(match.group(1))
    match = _SYMBOL_TEXT.match(text)
    if match:
        value = math.nan if match.group(2).lower() == "nan" else math.inf
        return -value if match.group(1) == "-" else value
    return None


def _compare_double(x: float, y: float) -> int:
    # Double.CompareTo: NaN sorts first and equals itself.
    if math.isnan(x) or math.isnan(y):
        return 0 if math.isnan(x) and math.isnan(y) else (-1 if math.isnan(x) else 1)
    return (x > y) - (x < y)


_MONTHS = {m: i + 1 for i, m in enumerate(("jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"))}
_TIME_PART = r"(?:[T ]+(\d{1,2}):(\d{2})(?::(\d{2})(?:\.(\d{1,7}))?)?(?:\s*([AaPp][Mm]))?)?"
_ZONE_PART = r"\s*(Z|GMT|UTC|[+-]\d{1,2}(?::?\d{2})?)?"
_DATE_FORMS = (
    ("ymd", re.compile(r"\s*(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})" + _TIME_PART + _ZONE_PART + r"\s*\Z", re.ASCII | re.IGNORECASE)),
    ("mdy", re.compile(r"\s*(\d{1,2})/(\d{1,2})/(\d{4})" + _TIME_PART + _ZONE_PART + r"\s*\Z", re.ASCII | re.IGNORECASE)),
)
_RFC1123 = re.compile(r"\s*(?:[A-Za-z]{3},\s*)?(\d{1,2})\s+([A-Za-z]{3})\s+(\d{4})\s+(\d{1,2}):(\d{2})(?::(\d{2}))?\s*(GMT|UTC|Z|[+-]\d{2}:?\d{2})?\s*\Z", re.ASCII)
_TIME_ONLY = re.compile(r"\s*(\d{1,2}):(\d{2})(?::(\d{2})(?:\.(\d{1,7}))?)?(?:\s*([AaPp][Mm]))?" + _ZONE_PART + r"\s*\Z", re.ASCII | re.IGNORECASE)
_EPOCH = datetime(1, 1, 1, tzinfo=timezone.utc)


def _offset(zone: str | None) -> timedelta | None:
    if not zone or zone.upper() in ("Z", "GMT", "UTC"):
        return timedelta(0)
    sign = -1 if zone[0] == "-" else 1
    digits = zone[1:].replace(":", "")
    hours, minutes = (int(digits), 0) if len(digits) <= 2 else (int(digits[:-2]), int(digits[-2:]))
    if hours > 14 or minutes > 59 or hours * 60 + minutes > 14 * 60:
        return None
    return sign * timedelta(hours=hours, minutes=minutes)


def _ticks(year: int, month: int, day: int, hour: int, minute: int, second: int, fraction: str | None,
           meridiem: str | None, zone: str | None) -> int | None:
    if meridiem:
        if not 1 <= hour <= 12:
            return None
        hour = hour % 12 + (12 if meridiem.lower() == "pm" else 0)
    offset = _offset(zone)
    if offset is None:
        return None
    try:
        local = datetime(year, month, day, hour, minute, second, tzinfo=timezone.utc)
    except ValueError:
        return None
    seconds = (local - _EPOCH) // timedelta(seconds=1) - offset // timedelta(seconds=1)
    return seconds * 10_000_000 + int((fraction or "").ljust(7, "0"))


def parse_time(text: str) -> int | None:
    """DateTimeOffset.TryParse(text, InvariantCulture, AssumeUniversal) for the common forms, as UTC ticks.

    Covers ISO 8601 dates and date-times (T or space, fractions, Z or an offset), yyyy/MM/dd, the invariant
    MM/dd/yyyy, RFC 1123 and a time of day alone (today, in UTC). Anything else is not a time here.
    """
    for kind, pattern in _DATE_FORMS:
        match = pattern.match(text)
        if match:
            a, b, c, hour, minute, second, fraction, meridiem, zone = match.groups()
            year, month, day = (int(a), int(b), int(c)) if kind == "ymd" else (int(c), int(a), int(b))
            return _ticks(year, month, day, int(hour or 0), int(minute or 0), int(second or 0), fraction, meridiem, zone)
    match = _RFC1123.match(text)
    if match:
        day, month, year, hour, minute, second, zone = match.groups()
        if month.lower() not in _MONTHS:
            return None
        return _ticks(int(year), _MONTHS[month.lower()], int(day), int(hour), int(minute), int(second or 0), None, None, zone)
    match = _TIME_ONLY.match(text)
    if match:
        hour, minute, second, fraction, meridiem, zone = match.groups()
        today = datetime.now(timezone.utc)
        return _ticks(today.year, today.month, today.day, int(hour), int(minute), int(second or 0), fraction, meridiem, zone)
    return None


def order(a: str, b: str) -> int:
    """How turns are ordered: as numbers when both are numbers, as times when both are times, else ordinally."""
    x, y = parse_double(a), parse_double(b)
    if x is not None and y is not None:
        return _compare_double(x, y)
    s, t = parse_time(a), parse_time(b)
    if s is not None and t is not None:
        return (s > t) - (s < t)
    ka, kb = ordinal_key(a), ordinal_key(b)
    return (ka > kb) - (ka < kb)


# ---------------------------------------------------------------- JSON with raw text


class _Missing:
    """A cell that the row does not have (JsonValueKind.Undefined)."""
    __slots__ = ()

    def __repr__(self) -> str:
        return "MISSING"


MISSING = _Missing()


class Node:
    """A JSON value that is not a string or null: number, true, false, array or object, with its raw text.

    Strings are plain str, null is None and a missing cell is MISSING. A cell keeps only its raw text; a list or object
    is parsed again when its items are asked for, which takes a fraction of the memory.
    """
    __slots__ = ("kind", "raw", "_items", "_props")

    def __init__(self, kind: str, raw: str, items: list | None = None):
        self.kind = kind  # "number", "true", "false", "array" or "object"
        self.raw = raw
        self._items = items
        self._props: dict | None = None

    @property
    def items(self) -> list | None:
        """Array: values; object: (name, value) pairs in file order, duplicates included."""
        if self._items is None and self.kind in ("array", "object"):
            return parse_json(self.raw, _DEEPEST)._items
        return self._items

    def compact(self) -> "Node":
        self._items = self._props = None
        return self

    def props(self) -> dict:
        if self._props is None:
            self._props = dict(self.items or [])
        return self._props

    def has(self, name: str) -> bool:
        return self.kind == "object" and name in self.props()

    def get(self, name: str) -> Any:
        return self.props().get(name, MISSING) if self.kind == "object" else MISSING

    def __repr__(self) -> str:
        return f"Node({self.kind}, {self.raw!r})"


class JsonError(ValueError):
    pass


_TRUE, _FALSE = Node("true", "true"), Node("false", "false")


_JSON_WS = " \t\n\r"
_JSON_NUMBER = re.compile(r"-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][-+]?[0-9]+)?")
_MAX_DEPTH = 64
# Cells were within their reader's limit when they were first parsed; Parquet's is the deepest.
_DEEPEST = 256


def _skip(s: str, i: int) -> int:
    n = len(s)
    while i < n and s[i] in _JSON_WS:
        i += 1
    return i


def _value(s: str, i: int, depth: int, limit: int = _MAX_DEPTH, keep: int = _DEEPEST) -> tuple[Any, int]:
    """The value at i. Lists and objects nested `keep` deep or more are checked, but hold only their raw text; those well
    above them hold only their items, as their raw text would be one more copy of the document."""
    if i >= len(s):
        raise JsonError(f"Unexpected end of data at {i}.")
    c = s[i]
    if c == '"':
        try:
            return scanstring(s, i + 1, True)
        except ValueError as error:
            raise JsonError(str(error)) from error
    if c == "{" or c == "[":
        if depth >= limit:
            raise JsonError(f"The maximum depth of {limit} is exceeded.")
        start, close, items = i, "}" if c == "{" else "]", []
        i = _skip(s, i + 1)
        if i < len(s) and s[i] == close:
            return Node("object" if c == "{" else "array", s[start:i + 1], items), i + 1
        while True:
            if c == "{":
                if i >= len(s) or s[i] != '"':
                    raise JsonError(f"Expected a property name at {i}.")
                try:
                    name, i = scanstring(s, i + 1, True)
                except ValueError as error:
                    raise JsonError(str(error)) from error
                i = _skip(s, i)
                if i >= len(s) or s[i] != ":":
                    raise JsonError(f"Expected ':' at {i}.")
                value, i = _value(s, _skip(s, i + 1), depth + 1, limit, keep)
                if depth < keep:
                    items.append((name, value))
            else:
                value, i = _value(s, i, depth + 1, limit, keep)
                if depth < keep:
                    items.append(value)
            i = _skip(s, i)
            if i < len(s) and s[i] == ",":
                i = _skip(s, i + 1)
                continue
            if i < len(s) and s[i] == close:
                raw = "" if keep != _DEEPEST and depth <= keep - 2 else s[start:i + 1]
                return Node("object" if c == "{" else "array", raw, items if depth < keep else None), i + 1
            raise JsonError(f"Expected ',' or '{close}' at {i}.")
    if s.startswith("true", i):
        return _TRUE, i + 4
    if s.startswith("false", i):
        return _FALSE, i + 5
    if s.startswith("null", i):
        return None, i + 4
    match = _JSON_NUMBER.match(s, i)
    if match:
        return Node("number", match.group()), match.end()
    raise JsonError(f"Unexpected character at {i}.")


def parse_json(text: str, max_depth: int = _MAX_DEPTH, keep: int = _DEEPEST) -> Any:
    """JsonDocument.Parse: strict JSON, depth at most 64 (or max_depth), raw text kept for every non-string value."""
    value, i = _value(text, _skip(text, 0), 0, max_depth, keep)
    if _skip(text, i) != len(text):
        raise JsonError(f"Unexpected data after the value at {i}.")
    return value


def to_node(value: Any) -> Any:
    """A plain Python value (from netjson.loads or code) as a cell, with the raw text .NET would have."""
    if value is None or isinstance(value, (str, _Missing, Node)):
        return value
    if isinstance(value, bool):
        return Node("true" if value else "false", "true" if value else "false")
    if isinstance(value, (int, float)):
        return Node("number", netjson.dumps(value))
    if isinstance(value, dict):
        return Node("object", netjson.dumps(value), [(k, to_node(v)) for k, v in value.items()])
    if isinstance(value, (list, tuple)):
        return Node("array", netjson.dumps(list(value)), [to_node(v) for v in value])
    raise TypeError(f"Cannot hold {type(value).__name__} in a cell")


# ---------------------------------------------------------------- tables


@dataclass(frozen=True)
class SourceIssue:
    line: int
    message: str

    def to_json(self) -> dict[str, Any]:
        return {"Line": self.line, "Message": self.message}


@dataclass(frozen=True)
class SourceColumn:
    """What a column holds, for the preview: its kind, how many distinct values, how many blanks."""
    name: str
    kind: str
    distinct: int
    distinct_capped: bool
    empty: int
    median_length: int

    def to_json(self) -> dict[str, Any]:
        return {"Name": self.name, "Kind": self.kind, "Distinct": self.distinct, "DistinctCapped": self.distinct_capped,
                "Empty": self.empty, "MedianLength": self.median_length}


@dataclass
class SourceTable:
    """One local file as a table. A cell that the row does not have is MISSING."""
    path: str
    format: str
    encoding: str
    sha256: str
    bytes: int
    columns: list[str]
    rows: list[tuple[Any, ...]]
    delimiter: str = ""
    issues: list[SourceIssue] = field(default_factory=list)
    issue_count: int = 0
    truncated: bool = False
    label: str | None = None
    origin: str = ""

    @property
    def file(self) -> str:
        return self.label if self.label is not None else Path(self.path).name

    def column(self, name: str | None) -> int:
        if name is None:
            return -1
        try:
            return self.columns.index(name)
        except ValueError:
            return -1


def named(table: SourceTable, label: str, origin: str) -> SourceTable:
    """The same table under a display name and with a note of where it was downloaded from."""
    return replace(table, label=label, origin=origin)


def table_from_rows(path: str, format: str, encoding: str, sha: str, size: int, rows: list[dict[str, Any]],
                    truncated: bool = False, label: str | None = None, origin: str = "") -> SourceTable:
    """Rows that did not come from a local file, such as the Hub's first-rows preview, as one table.

    Each row maps column names to cells (str, None or Node), in the order they first appear."""
    collected = _Rows(Path(path).name)
    for row in rows:
        if not collected.add(row.items()):
            break
    cells = collected.finish([], 0)
    return SourceTable(path=path, format=format, encoding=encoding, sha256=sha, bytes=size, columns=list(collected.seen), rows=cells,
                       truncated=truncated or collected.over, label=label, origin=origin)


def read_file(path: str | Path, cancel: web.Cancel = None) -> SourceTable:
    path = str(path)
    info = Path(path)
    if not info.is_file():
        raise FileNotFoundError("The file is no longer there.")
    size = info.stat().st_size
    if size > MAX_FILE_BYTES:
        raise DatasetError(f"{info.name} is larger than 4 GiB. Split it into smaller files first.")
    if size == 0:
        raise DatasetError(f"{info.name} is empty.")
    extension = info.suffix.lower()
    if extension not in EXTENSIONS:
        raise DatasetError(f"{info.name} is not a JSONL, JSON, CSV, TSV or Parquet file.")
    if extension == ".parquet":
        return _read_parquet(path, size, cancel)
    if extension == ".json" and size > MAX_DOCUMENT_BYTES:
        raise DatasetError(f"{info.name} is a single JSON document larger than 96 MiB. Save it as JSONL, one row per line, so it can be read from the start.")
    source = _load(path, cancel)
    if extension in (".jsonl", ".ndjson"):
        return _read_lines(source, cancel)
    if extension == ".json":
        return _read_array(source, cancel)
    return _read_delimited(source, "\t" if extension == ".tsv" else None, True, cancel)


read = read_file


# Parquet: nested columns are at most 32 deep, and a map adds two JSON levels for each of its own.
_PARQUET_DEPTH = _DEEPEST


def _parquet_cell(text: str) -> Any:
    """One cell's JSON text from the Parquet reader as a cell, its raw text kept as Windows keeps it."""
    c = text[0]
    if c == '"':
        return json.loads(text)
    if c == "n":
        return None
    if c == "t" or c == "f":
        return _TRUE if c == "t" else _FALSE
    if c == "[" or c == "{":
        return parse_json(text, _PARQUET_DEPTH).compact()
    return Node("number", text)


def _read_parquet(path: str, size: int, cancel: web.Cancel = None) -> SourceTable:
    name = Path(path).name
    digest = hashlib.sha256()
    with open(path, "rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            web.stop_if(cancel)
            digest.update(block)
        rows: list[tuple[Any, ...]] = []

        def add(cells: list[str]) -> None:
            if len(rows) % capacity.EVERY == capacity.EVERY - 1:
                capacity.guard("Reading " + name)
            rows.append(tuple([_parquet_cell(c) for c in cells]))
        reader = parquet.ParquetReader(stream, cancel, lambda: capacity.guard("Reading " + name))
        try:
            reader.read(MAX_ROWS, add)
        except parquet.ParquetError as error:
            raise DatasetError(parquet.message(name, error)) from error
        except JsonError as error:
            raise DatasetError(parquet.message(name, parquet.ParquetError(parquet.ParquetError.DAMAGED, "a value is nested too deeply"))) from error
    if not rows:
        raise DatasetError(f"{name} holds no rows.")
    return SourceTable(path=path, format="Parquet", encoding="Parquet", sha256=digest.hexdigest().upper(), bytes=size,
                       columns=list(reader.columns), rows=rows, truncated=reader.truncated)


def read_parts(paths: list[str | Path], label: str, origin: str, cancel: web.Cancel = None) -> SourceTable:
    """Reads the Parquet files of one split as a single table, up to MAX_ROWS rows (ReadParts)."""
    parts: list[SourceTable] = []
    rows, truncated = 0, False
    for path in paths:
        if rows >= MAX_ROWS:
            truncated = True
            break
        part = read_file(path, cancel)
        if parts and part.columns != parts[0].columns:
            raise DatasetError("The files of this split do not have the same columns.")
        parts.append(part)
        rows += len(part.rows)
        truncated |= part.truncated
    if not parts:
        raise DatasetError("There are no files to read.")
    every = parts[0].rows
    for part in parts[1:]:
        every.extend(part.rows)
        part.rows = []
    if len(every) > MAX_ROWS:
        del every[MAX_ROWS:]
        truncated = True
    sha = parts[0].sha256 if len(parts) == 1 else hashlib.sha256("\n".join(p.sha256 for p in parts).encode("utf-8")).hexdigest().upper()
    return SourceTable(path=parts[0].path, format="Parquet", encoding="Parquet", sha256=sha, bytes=sum(p.bytes for p in parts),
                       columns=parts[0].columns, rows=every, truncated=truncated, label=label, origin=origin)


class _Slice(io.RawIOBase):
    """The bytes of a file from one offset to another."""

    def __init__(self, path: str, start: int, end: int) -> None:
        super().__init__()
        self._file = open(path, "rb", buffering=0)
        self._file.seek(start)
        self._left = end - start

    def readable(self) -> bool:
        return True

    def readinto(self, buffer: Any) -> int:
        got = self._file.readinto(memoryview(buffer)[:max(0, min(len(buffer), self._left))]) or 0
        self._left -= got
        return got

    def close(self) -> None:
        if not self.closed:
            self._file.close()
        super().close()


@dataclass(frozen=True)
class _SourceText:
    """What a pass over the file found. open() streams its text, so the file is never held whole."""
    path: str
    label: str
    sha256: str
    bytes: int
    codec: str
    start: int
    end: int
    cut: bool

    @property
    def name(self) -> str:
        return Path(self.path).name

    def open(self) -> io.TextIOWrapper:
        raw = io.BufferedReader(_Slice(self.path, self.start, self.end), 1 << 20)
        return io.TextIOWrapper(raw, encoding=self.codec, errors="replace", newline="\n")


_utf8_decoder = codecs.getincrementaldecoder("utf-8")


def _load(path: str, cancel: web.Cancel = None) -> _SourceText:
    """The file's encoding and the hash of the whole file: UTF-8 and UTF-16 by byte order mark, then UTF-8 if every byte is
    valid, otherwise Latin-1. A file over the text limit is read from its start up to the last complete line."""
    name = Path(path).name
    with open(path, "rb") as stream:
        size = stream.seek(0, 2)
        end = min(size, MAX_TEXT_BYTES)
        capacity.require(name, end * (capacity.DOCUMENT_FACTOR if path.lower().endswith(".json") else capacity.OPEN_FACTOR))
        stream.seek(0)
        head = stream.read(3)
        codec = {b"\xff\xfe": "utf-16-le", b"\xfe\xff": "utf-16-be"}.get(head[:2], "utf-8")
        wide = codec if codec != "utf-8" else None
        mark = head == b"\xef\xbb\xbf"
        cut = size > MAX_TEXT_BYTES
        if cut:
            # In UTF-8 and Latin-1 a line feed is always one byte, so cutting after it never splits a character.
            end = _last_line(stream, end & ~1 if wide else end, wide)
            if end <= 0:
                raise DatasetError(f"{name} has no line breaks in its first {capacity.size(MAX_TEXT_BYTES)}.")
        stream.seek(0)
        digest = hashlib.sha256()
        decoder = None if wide or mark else _utf8_decoder("strict")
        at = 0
        for block in iter(lambda: stream.read(1 << 20), b""):
            web.stop_if(cancel)
            digest.update(block)
            if decoder is not None and at < end:
                try:
                    decoder.decode(block if len(block) <= end - at else block[:end - at], at + len(block) >= end)
                except UnicodeDecodeError:
                    decoder, codec = None, "latin-1"
            at += len(block)
    label = {"utf-8": "UTF-8", "latin-1": "Latin-1"}.get(codec, "UTF-16")
    return _SourceText(path, label, digest.hexdigest().upper(), size, codec, 3 if mark else 2 if wide else 0, end, cut)


def _last_line(stream: BinaryIO, end: int, wide: str | None) -> int:
    """The offset after the last line feed before `end`, or 0."""
    to = end
    while to > 0:
        count = min(1 << 16, to)
        to -= count
        stream.seek(to)
        block = stream.read(count)
        if wide is None:
            at = block.rfind(b"\n")
            if at >= 0:
                return to + at + 1
            continue
        feed = b"\n\0" if wide == "utf-16-le" else b"\0\n"
        at = block.rfind(feed)
        while at > 0 and at % 2:
            at = block.rfind(feed, 0, at + 1)
        if at >= 0 and at % 2 == 0:
            return to + at + 2
    return 0


def _no_rows(name: str, issues: list[SourceIssue], issue_count: int) -> DatasetError:
    return DatasetError(f"No row of {name} could be read. {issues[0].message}" if issue_count > 0 else f"{name} holds no rows.")


class _Rows:
    """Collects JSON rows, adding each new key as a column. A cell keeps one copy of its own JSON."""

    def __init__(self, name: str) -> None:
        self.name = name
        self.seen: dict[str, int] = {}
        self.rows: list[tuple[Any, ...]] = []
        self.over = False

    def add(self, pairs: Iterable[tuple[str, Any]]) -> bool:
        """False when the row limit was already reached, which marks the table as cut short."""
        if len(self.rows) >= MAX_ROWS:
            self.over = True
            return False
        if len(self.rows) % capacity.EVERY == capacity.EVERY - 1:
            capacity.guard("Reading " + self.name)
        seen = self.seen
        cells: list[Any] = [MISSING] * len(seen)
        for key, value in pairs:
            if type(value) is Node:
                value.compact()
            at = seen.setdefault(key, len(seen))
            if at < len(cells):
                cells[at] = value
            else:
                cells.append(value)
        if len(seen) > 500:
            raise DatasetError(f"{self.name} has more than 500 columns.")
        self.rows.append(tuple(cells))
        return True

    def finish(self, issues: list[SourceIssue], issue_count: int) -> list[tuple[Any, ...]]:
        if not self.rows:
            raise _no_rows(self.name, issues, issue_count)
        width = len(self.seen)
        for i, row in enumerate(self.rows):
            if len(row) < width:
                self.rows[i] = row + (MISSING,) * (width - len(row))
        return self.rows


def _json_table(source: _SourceText, format: str, rows: _Rows, issues: list[SourceIssue], issue_count: int) -> SourceTable:
    cells = rows.finish(issues, issue_count)
    return SourceTable(path=source.path, format=format, encoding=source.label, sha256=source.sha256, bytes=source.bytes,
                       columns=list(rows.seen), rows=cells, issues=issues, issue_count=issue_count, truncated=source.cut or rows.over)


def _read_lines(source: _SourceText, cancel: web.Cancel = None) -> SourceTable:
    rows = _Rows(source.name)
    issues: list[SourceIssue] = []
    issue_count = 0
    with source.open() as reader:
        for number, line in enumerate(datasets.text_lines(reader), 1):
            if number % 1024 == 0:
                web.stop_if(cancel)
            if is_blank(line):
                continue
            try:
                value = parse_json(line, keep=1)
            except JsonError:
                problem = "Not valid JSON."
            else:
                if isinstance(value, Node) and value.kind == "object":
                    if not rows.add(value.items):
                        break
                    continue
                problem = "Not a JSON object."
            if issue_count < MAX_ISSUES:
                issues.append(SourceIssue(number, problem))
            issue_count += 1
    return _json_table(source, "JSONL", rows, issues, issue_count)


def _read_array(source: _SourceText, cancel: web.Cancel = None) -> SourceTable:
    name = source.name
    try:
        with source.open() as reader:
            root = parse_json(reader.read(), keep=3)
    except JsonError as error:
        raise DatasetError(f"{name} is not valid JSON. {error}") from error
    # A top-level object that wraps the rows in one list, such as {"data":[...]}, is unwrapped.
    if isinstance(root, Node) and root.kind == "object":
        lists = [v for _, v in root.items if isinstance(v, Node) and v.kind == "array"]
        if len(lists) != 1:
            raise DatasetError(f"{name} needs to be a list of rows, or an object holding one list of rows.")
        root = lists[0]
    if not isinstance(root, Node) or root.kind != "array":
        raise DatasetError(f"{name} needs to be a list of rows.")
    rows = _Rows(name)
    issues: list[SourceIssue] = []
    issue_count = 0
    for number, item in enumerate(root.items, 1):
        if number % 1024 == 0:
            web.stop_if(cancel)
        if isinstance(item, Node) and item.kind == "object":
            if not rows.add(item.items):
                break
            continue
        if issue_count < MAX_ISSUES:
            issues.append(SourceIssue(number, "Item is not a JSON object."))
        issue_count += 1
    return _json_table(source, "JSON", rows, issues, issue_count)


def _utf16_prefix(text: str, units: int) -> str:
    if len(text) <= units // 2:
        return text
    prefix = text[:units]
    while utf16_len(prefix) > units:
        # .NET would keep half a surrogate pair here; the last record of the sample is all that can differ.
        excess = utf16_len(prefix) - units
        prefix = prefix[:len(prefix) - max(1, excess // 2)]
    return prefix


def sniff(text: str) -> str:
    """The delimiter that splits the first lines into the same number of fields, more than one, wins."""
    sample = _utf16_prefix(text, 65536)
    best, best_score = ",", 0
    for candidate in (",", "\t", ";", "|"):
        counts = [len(fields) for fields, _ in itertools.islice(records(io.StringIO(sample, newline="\n"), candidate), 20)]
        if not counts or counts[0] < 2:
            continue
        score = sum(1 for c in counts if c == counts[0]) * counts[0]
        if score > best_score:
            best, best_score = candidate, score
    return best


def _pieces(reader: io.TextIOBase) -> Iterator[str]:
    """The text in pieces that end after a line feed, or at least not between two characters that are read together ("" and CR LF)."""
    while piece := reader.readline(1 << 20):
        while piece[-1] in '"\r' and (more := reader.read(1)):
            piece += more
        yield piece


def records(reader: io.TextIOBase, delimiter: str) -> Iterator[tuple[list[str], int]]:
    """RFC 4180 records: quoted fields may hold the delimiter, doubled quotes and line breaks."""
    special = re.compile("[" + re.escape(delimiter) + '\n\r"]')
    fields: list[str] = []
    parts: list[str] = []
    length = 0
    quoted = any_ = False
    line = start = 1
    for text in _pieces(reader):
        # A whole line without quotes is one record, and needs no reading character by character.
        if not (quoted or any_ or fields or length) and '"' not in text and text[-1] == "\n":
            body = text[:-2] if text.endswith("\r\n") else text[:-1]
            if "\r" not in body:
                if body:
                    yield body.split(delimiter), start
                line += 1
                start = line
                continue
        n = len(text)
        i = 0
        while i < n:
            if quoted:
                j = text.find('"', i)
                if j < 0:
                    j = n
                if j > i:
                    chunk = text[i:j]
                    parts.append(chunk)
                    length += len(chunk)
                    line += chunk.count("\n")
                if j == n:
                    break
                if j + 1 < n and text[j + 1] == '"':
                    parts.append('"')
                    length += 1
                    i = j + 2
                else:
                    quoted = False
                    i = j + 1
                continue
            match = special.search(text, i)
            j = match.start() if match else n
            if j > i:
                chunk = text[i:j]
                parts.append(chunk)
                length += len(chunk)
                any_ = True
                i = j
                continue
            c = text[i]
            if c == '"' and length == 0:
                quoted = any_ = True
            elif c == delimiter:
                fields.append("".join(parts))
                parts, length, any_ = [], 0, True
            elif c == "\n" or c == "\r":
                if c == "\r" and i + 1 < n and text[i + 1] == "\n":
                    i += 1
                if any_ or length > 0:
                    fields.append("".join(parts))
                    yield fields, start
                    fields = []
                parts, length, any_ = [], 0, False
                line += 1
                start = line
            else:
                parts.append(c)
                length += 1
                any_ = True
            i += 1
    if any_ or length > 0:
        fields.append("".join(parts))
        yield fields, start


def read_delimited(path: str | Path, delimiter: str | None, header: bool, cancel: web.Cancel = None) -> SourceTable:
    """Reads a CSV or TSV again with a chosen delimiter or without a header row."""
    return _read_delimited(_load(str(path), cancel), delimiter, header, cancel)


_DELIMITER_LABELS = {",": "Comma", "\t": "Tab", ";": "Semicolon", "|": "Pipe"}


def _read_delimited(source: _SourceText, chosen: str | None, header: bool, cancel: web.Cancel = None) -> SourceTable:
    if chosen is None:
        with source.open() as reader:
            chosen = sniff(reader.read(65536))
    delimiter, name = chosen, source.name
    names: list[str] | None = None
    rows: list[tuple[Any, ...]] = []
    issues: list[SourceIssue] = []
    issue_count = 0
    over = False
    with source.open() as reader:
        for count, (fields, line) in enumerate(records(reader, delimiter), 1):
            if count % 1024 == 0:
                web.stop_if(cancel)
                if count % capacity.EVERY == 0:
                    capacity.guard("Reading " + name)
            if names is None:
                if len(fields) > 500:
                    raise DatasetError(f"{name} has more than 500 columns.")
                if header:
                    names = ["column" + str(i + 1) if is_blank(f) else trim(f) for i, f in enumerate(fields)]
                else:
                    names = ["column" + str(i + 1) for i in range(len(fields))]
                # Two columns with one name would silently lose data.
                for i in range(len(names)):
                    n = 2
                    while names.index(names[i]) != i:
                        names[i] = names[i] + " (" + str(n) + ")"
                        n += 1
                if header:
                    continue
            if len(fields) > len(names):
                if issue_count < MAX_ISSUES:
                    issues.append(SourceIssue(line, f"Has {len(fields)} fields but the header has {len(names)}."))
                issue_count += 1
                continue
            if len(rows) >= MAX_ROWS:
                over = True
                break
            # Rows shorter than the header keep their missing cells undefined.
            rows.append(tuple(fields) if len(fields) == len(names) else tuple(fields) + (MISSING,) * (len(names) - len(fields)))
    # A file cut at a line break may end inside a quoted field, so its last record is not trusted.
    if source.cut and not over and len(rows) > 1:
        rows.pop()
    if not rows:
        raise _no_rows(name, issues, issue_count)
    return SourceTable(path=source.path, format="TSV" if delimiter == "\t" else "CSV", encoding=source.label,
                       delimiter=_DELIMITER_LABELS.get(delimiter, delimiter), sha256=source.sha256, bytes=source.bytes,
                       columns=names or [], rows=rows, issues=issues, issue_count=issue_count, truncated=source.cut or over)


# ---------------------------------------------------------------- cells and columns


def text(value: Any) -> str:
    """A cell as text: strings as they are, numbers and booleans as written, lists and objects as JSON."""
    if isinstance(value, str):
        return value
    if isinstance(value, Node):
        return value.raw
    return ""


def _is_array(value: Any) -> bool:
    return isinstance(value, Node) and value.kind == "array"


def _is_object(value: Any) -> bool:
    return isinstance(value, Node) and value.kind == "object"


def profile(table: SourceTable) -> list[SourceColumn]:
    take = min(len(table.rows), PROFILE_ROWS)
    result = []
    for c, name in enumerate(table.columns):
        distinct: set[str] = set()
        lengths: list[int] = []
        kinds: set[str] = set()
        empty = 0
        capped = False
        for r in range(take):
            cell = table.rows[r][c]
            value = text(cell)
            if is_blank(value):
                empty += 1
                continue
            if isinstance(cell, Node):
                kinds.add({"array": "list", "object": "object", "number": "number"}.get(cell.kind, "yes/no"))
            else:
                kinds.add("number" if parse_double(value) is not None else "text")
            lengths.append(utf16_len(value))
            if len(distinct) < DISTINCT_CAP:
                distinct.add(value)
            elif value not in distinct:
                capped = True
        lengths.sort()
        kind = "empty" if not kinds else next(iter(kinds)) if len(kinds) == 1 else "text" if "text" in kinds else "mixed"
        result.append(SourceColumn(name, kind, len(distinct), capped, empty, lengths[len(lengths) // 2] if lengths else 0))
    return result


# ---------------------------------------------------------------- mappings


class Roles:
    """Source speaker or role name to system, user, assistant or skip.

    Detection builds these with OrdinalIgnoreCase, as Windows does; a mapping read back from JSON compares
    ordinally, as a Dictionary<string, string> that System.Text.Json creates. Insertion order and the first
    spelling of each name are kept.
    """

    def __init__(self, items: dict[str, str] | Iterable[tuple[str, str]] | None = None, ignore_case: bool = False):
        self.ignore_case = ignore_case
        self._data: dict[str, tuple[str, str]] = {}
        for name, role in (items.items() if isinstance(items, dict) else items or ()):
            self[name] = role

    def _key(self, name: str) -> str:
        return fold(name) if self.ignore_case else name

    def __setitem__(self, name: str, role: str) -> None:
        key = self._key(name)
        original = self._data[key][0] if key in self._data else name
        self._data[key] = (original, role)

    def get(self, name: str, default: str | None = None) -> str | None:
        found = self._data.get(self._key(name))
        return found[1] if found else default

    def __getitem__(self, name: str) -> str:
        found = self._data.get(self._key(name))
        if found is None:
            raise KeyError(name)
        return found[1]

    def __contains__(self, name: str) -> bool:
        return self._key(name) in self._data

    def __len__(self) -> int:
        return len(self._data)

    def items(self) -> list[tuple[str, str]]:
        return list(self._data.values())

    def to_json(self) -> dict[str, str]:
        return dict(self.items())

    def __eq__(self, other: object) -> bool:
        return isinstance(other, Roles) and self.items() == other.items() and self.ignore_case == other.ignore_case

    def __repr__(self) -> str:
        return f"Roles({self.to_json()!r}, ignore_case={self.ignore_case})"


@dataclass(frozen=True)
class SourceRule:
    column: str
    op: str
    value: str = ""

    def to_json(self) -> dict[str, Any]:
        return {"Column": self.column, "Op": self.op, "Value": self.value}

    @staticmethod
    def from_json(value: dict[str, Any] | None) -> "SourceRule | None":
        return None if value is None else SourceRule(value.get("Column"), value.get("Op"), value.get("Value", ""))


@dataclass(frozen=True)
class SourceMapping:
    """How one file becomes conversations. Saved beside the dataset so the same import can be repeated."""
    shape: str = PROMPT_RESPONSE
    messages_column: str | None = None
    user_column: str | None = None
    input_column: str | None = None
    assistant_column: str | None = None
    system_column: str | None = None
    conversation_column: str | None = None
    order_column: str | None = None
    speaker_column: str | None = None
    text_column: str | None = None
    id_column: str | None = None
    parent_column: str | None = None
    roles: Roles = field(default_factory=Roles)
    entity_column: str | None = None
    system_prompt: str = ""
    join_turns: bool = True
    trim_trailing: bool = True
    split_long: bool = True
    exclude: SourceRule | None = None
    context_only: SourceRule | None = None

    _FIELDS = (("Shape", "shape"), ("MessagesColumn", "messages_column"), ("UserColumn", "user_column"),
               ("InputColumn", "input_column"), ("AssistantColumn", "assistant_column"), ("SystemColumn", "system_column"),
               ("ConversationColumn", "conversation_column"), ("OrderColumn", "order_column"),
               ("SpeakerColumn", "speaker_column"), ("TextColumn", "text_column"), ("IdColumn", "id_column"),
               ("ParentColumn", "parent_column"), ("Roles", "roles"), ("EntityColumn", "entity_column"),
               ("SystemPrompt", "system_prompt"), ("JoinTurns", "join_turns"), ("TrimTrailing", "trim_trailing"),
               ("SplitLong", "split_long"), ("Exclude", "exclude"), ("ContextOnly", "context_only"))

    def to_json(self) -> dict[str, Any]:
        value: dict[str, Any] = {}
        for name, attribute in self._FIELDS:
            item = getattr(self, attribute)
            value[name] = item.to_json() if isinstance(item, (Roles, SourceRule)) else item
        return value

    @staticmethod
    def from_json(value: dict[str, Any], ignore_case_roles: bool = False) -> "SourceMapping":
        known = {name: attribute for name, attribute in SourceMapping._FIELDS}
        kwargs: dict[str, Any] = {}
        for name, item in value.items():
            attribute = known.get(name)
            if attribute is None:
                continue
            if attribute == "roles":
                item = Roles(item or {}, ignore_case_roles)
            elif attribute in ("exclude", "context_only"):
                item = SourceRule.from_json(item)
            kwargs[attribute] = item
        return SourceMapping(**kwargs)


# ---------------------------------------------------------------- detection

_KNOWN_ROLES = {fold(k): v for k, v in {
    "system": "system", "user": "user", "human": "user", "customer": "user", "client": "user", "prompter": "user", "question": "user",
    "assistant": "assistant", "gpt": "assistant", "bot": "assistant", "model": "assistant", "agent": "assistant", "support": "assistant",
    "answer": "assistant", "chatgpt": "assistant", "bard": "assistant",
}.items()}


def known_role(name: str) -> str | None:
    return _KNOWN_ROLES.get(fold(name))


def _find(columns: list[SourceColumn], *names: str) -> str | None:
    for n in names:
        key = fold(n)
        for c in columns:
            if fold(c.name) == key:
                return c.name
    return None


def _is_turn_list(table: SourceTable, column: str, role: str, content: str) -> bool:
    index, seen = table.column(column), 0
    for row in table.rows[:200]:
        cell = row[index]
        if cell is MISSING or cell is None:
            continue
        if not _is_array(cell):
            return False
        for item in cell.items:
            if not _is_object(item) or not item.has(role) or not item.has(content):
                return False
        seen += 1
    return seen > 0


def _roles_in(names: Iterable[str]) -> Roles:
    roles = Roles(ignore_case=True)
    seen: set[str] = set()
    for name in names:
        if is_blank(name):
            continue
        key = fold(name)
        if key in seen:
            continue
        seen.add(key)
        roles[name] = known_role(trim(name)) or "skip"
        if len(seen) == 12:
            break
    return roles


def _turn_roles(table: SourceTable, column: str, key: str) -> Iterator[str]:
    index = table.column(column)
    for row in table.rows[:2000]:
        if _is_array(row[index]):
            for item in row[index].items:
                if _is_object(item) and item.has(key):
                    yield text(item.get(key))


_PARENT = re.compile(r"^(parent(_?id)?|in_response_to.*id|in_reply_to.*id|reply_to.*id|parent_message_id)$", re.IGNORECASE)
_CONVERSATION = re.compile(r"(conversation|ticket|thread|chat|session|dialog|case).*(id|key|number|no)$|^(conversation|ticket|thread|chat|session|dialogue?)$", re.IGNORECASE)
_DERIVED = re.compile("refined|summary|rewritten|cleaned", re.IGNORECASE)
_GROUP_WORDS = tuple(fold(w) for w in ("intent", "category", "topic", "product", "label", "type", "source", "task"))


def detect(table: SourceTable, columns: list[SourceColumn]) -> tuple[SourceMapping, str, bool]:
    """The best guess at how this file maps to conversations, a sentence saying why, and whether it is sure."""
    limit = min(len(table.rows), PROFILE_ROWS)

    # An entity is worth suggesting only when values repeat, so that the split has groups to work with.
    def group(*skip: str) -> str | None:
        candidates = [c for c in columns if c.name not in skip and c.kind in ("text", "number") and 2 <= c.distinct <= 200
                      and c.distinct < limit and not c.distinct_capped and c.empty == 0 and c.median_length <= 60]

        def rank(c: SourceColumn) -> int:
            name = fold(c.name)
            return next((i for i, w in enumerate(_GROUP_WORDS) if w in name), 99)
        candidates.sort(key=lambda c: (rank(c), -c.distinct))
        return candidates[0].name if candidates else None

    messages = _find(columns, "messages")
    if messages is not None and _is_turn_list(table, messages, "role", "content"):
        roles = _roles_in(_turn_roles(table, messages, "role"))
        entity = _find(columns, "entity")
        if entity is not None:
            return (SourceMapping(shape=AIGYM, messages_column=messages, entity_column=entity, roles=roles),
                    "Rows already have an entity and a list of role / content messages.", True)
        return (SourceMapping(shape=MESSAGES, messages_column=messages, entity_column=group(messages), roles=roles),
                "The messages column holds lists of role / content turns.", True)
    for name in ("conversations", "conversation", "messages", "dialog", "dialogue"):
        found = _find(columns, name)
        if found is not None and _is_turn_list(table, found, "from", "value"):
            return (SourceMapping(shape=SHAREGPT, messages_column=found, entity_column=group(found), roles=_roles_in(_turn_roles(table, found, "from"))),
                    f"The {found} column holds lists of from / value turns.", True)

    text_column = _find(columns, "text", "content", "message", "body", "utterance", "tweet")
    speaker = _find(columns, "speaker", "role", "sender", "author", "from", "author_type", "sender_type")
    parent = next((c for c in columns if _PARENT.search(c.name)), None)
    own = _find(columns, "message_id", "tweet_id", "id", "post_id", "comment_id")
    # "inbound" is how support exports mark who wrote a message: true is the customer.
    if speaker is None:
        speaker = _find(columns, "inbound")
    if text_column is not None and speaker is not None and parent is not None and own is not None and own != parent.name:
        index = table.column(speaker)
        roles = _roles_in(text(r[index]) for r in table.rows[:PROFILE_ROWS])
        if fold(speaker) == fold("inbound"):
            roles = Roles({"True": "user", "False": "assistant"}, ignore_case=True)
        return (SourceMapping(shape=THREADS, id_column=own, parent_column=parent.name, speaker_column=speaker, text_column=text_column,
                              roles=roles, entity_column=group(own, parent.name, speaker, text_column)),
                f"Each row has its own {own} and a {parent.name} naming the message it answers, so replies form threads.", True)
    conversation = next((c for c in columns if _CONVERSATION.search(c.name) and (c.distinct_capped or c.distinct < limit)), None)
    if text_column is not None and speaker is not None and conversation is not None and 2 <= next(c for c in columns if c.name == speaker).distinct <= 12:
        order_column = _find(columns, "sent_at", "created_at", "timestamp", "time", "date", "datetime", "turn", "turn_index",
                             "position", "sequence", "order", "index", "message_index")
        index = table.column(speaker)
        return (SourceMapping(shape=TURN_PER_ROW, conversation_column=conversation.name, order_column=order_column, speaker_column=speaker,
                              text_column=text_column, entity_column=group(conversation.name, speaker, text_column, order_column or ""),
                              roles=_roles_in(text(r[index]) for r in table.rows[:PROFILE_ROWS])),
                f"{conversation.name} repeats and {speaker} says who is talking, so each row looks like one turn of a conversation.", True)

    instruction = _find(columns, "instruction")
    output = _find(columns, "output", "response")
    if instruction is not None and output is not None:
        return (SourceMapping(shape=ALPACA, user_column=instruction, input_column=_find(columns, "input", "context"), assistant_column=output,
                              system_column=_find(columns, "system"), entity_column=group(instruction, output)),
                f"{instruction} and {output} columns: an instruction dataset.", True)
    user = _find(columns, "prompt", "question", "query", "input", "user", "human", "request", "instruction", "source")
    assistant = _find(columns, "response", "answer", "completion", "output", "assistant", "reply", "target", "gpt")

    # Names such as client_question and agent_answer: a text column whose name contains a prompt word, and one with a reply word.
    # A "refined" or "summary" column is a derived copy, so the plain one is preferred.
    def containing(*words: str) -> str | None:
        keys = [fold(w) for w in words]
        found = [c for c in columns if c.kind == "text" and any(k in fold(c.name) for k in keys)]
        found.sort(key=lambda c: (1 if _DERIVED.search(c.name) else 0, utf16_len(c.name)))
        return found[0].name if found else None

    system = _find(columns, "system", "system_prompt")
    if user is None or assistant is None:
        # "instruction" beside a question-like column is usually the system prompt, not what the person asked.
        asked = containing("question", "prompt", "query", "request", "customer", "client", "user", "human")
        if user in ("instruction", "Instruction", "input", "source") and asked is not None and asked != user and system is None:
            system, user = user, asked
        if user is None:
            user = asked
        if assistant is None:
            assistant = containing("answer", "response", "reply", "completion", "agent", "assistant")
    if user is not None and assistant is not None and user != assistant:
        tail = f", with {system} as the system prompt." if system is not None and system != "system" and system != "system_prompt" else "."
        return (SourceMapping(shape=PROMPT_RESPONSE, user_column=user, assistant_column=assistant, system_column=system,
                              entity_column=group(user, assistant)),
                f"{user} looks like the prompt and {assistant} like the reply" + tail, True)

    # Nothing recognised: offer the two longest text columns so the form starts filled in.
    longest = [c.name for c in sorted((c for c in columns if c.kind == "text"), key=lambda c: -c.median_length)][:2]
    first = next((c for c in table.columns if c in longest), None)
    second = next((c for c in reversed(table.columns) if c in longest), None)
    return (SourceMapping(shape=PROMPT_RESPONSE, user_column=first, assistant_column=None if second == first else second,
                          entity_column=group(*longest)),
            "The columns were not recognised. Choose which column is the prompt and which is the reply.", False)


# ---------------------------------------------------------------- conversion


@dataclass
class SourceConversion:
    examples: list[Example]
    removed: dict[str, int]  # sorted ordinally, as a SortedDictionary
    conversations: int


def _matches(rule: SourceRule | None, table: SourceTable, row: list[Any]) -> bool:
    if rule is None:
        return False
    index = table.column(rule.column)
    if index < 0:
        return False
    cell, value = trim(text(row[index])), trim(rule.value or "")
    a, b = parse_double(cell), parse_double(value)
    numeric = a is not None and b is not None
    op = rule.op
    if op == "empty":
        return len(cell) == 0
    if op == "not empty":
        return len(cell) > 0
    if op == "=":
        return a == b if numeric else fold(cell) == fold(value)
    if op == "!=":
        return a != b if numeric else fold(cell) != fold(value)
    if op == "<=":
        return numeric and a <= b
    if op == ">=":
        return numeric and a >= b
    return False


_INT32 = re.compile(r"-?[0-9]+\Z")


def _weight(item: Node) -> int | None:
    # JsonElement.TryGetInt32: an integer literal that fits in Int32; only 0 and 1 are weights.
    value = item.get("weight")
    if isinstance(value, Node) and value.kind == "number" and _INT32.match(value.raw):
        n = int(value.raw)
        if n in (0, 1):
            return n
    return None


def convert(table: SourceTable, mapping: SourceMapping, cancel: web.Cancel = None) -> SourceConversion:
    removed: dict[str, int] = {}
    examples: list[Example] = []
    conversations = 0

    def remove(reason: str) -> None:
        removed[reason] = removed.get(reason, 0) + 1

    def role_of(name: str) -> str | None:
        name = trim(name)
        found = mapping.roles.get(name)
        return found if found is not None else known_role(name)

    entity_column = table.column(mapping.entity_column)

    def cell(row: list[Any], column: str | None) -> str:
        i = table.column(column)
        return text(row[i]) if i >= 0 else ""

    def turns(rows: Iterable[list[Any]], speaker: int, said: int) -> tuple[list[Message], str | None]:
        messages: list[Message] = []
        for row in rows:
            role = role_of(text(row[speaker])) or ""
            if role == "skip":
                continue
            if role not in ("system", "user", "assistant"):
                return messages, "Speaker has no role"
            messages.append(Message(role, text(row[said]), 0 if role == "assistant" and _matches(mapping.context_only, table, row) else None))
        return messages, None

    def drafts() -> Iterator[tuple[str, list[Message], str | None]]:
        rows, file = table.rows, table.file
        if mapping.shape == THREADS:
            id_, up = table.column(mapping.id_column), table.column(mapping.parent_column)
            speaker, said = table.column(mapping.speaker_column), table.column(mapping.text_column)
            if id_ < 0 or up < 0 or speaker < 0 or said < 0:
                raise DatasetError("Choose the message ID, parent ID, speaker and text columns.")
            by_id: dict[str, int] = {}
            answered: set[str] = set()
            for i, row in enumerate(rows):
                if i % 1024 == 0:
                    web.stop_if(cancel)
                key = trim(text(row[id_]))
                if key:
                    by_id.setdefault(key, i)
                above = trim(text(row[up]))
                if above:
                    answered.add(above)
            # One conversation per message that nothing replies to: the path from the first message down to it.
            for leaf, row in enumerate(rows):
                key = trim(text(row[id_]))
                if not key or key in answered or by_id[key] != leaf:
                    continue
                path: list[int] = []
                seen: set[int] = set()
                at = leaf
                while len(path) < 512 and at not in seen:
                    seen.add(at)
                    path.append(at)
                    above = trim(text(rows[at][up]))
                    if not above or above not in by_id:
                        break
                    at = by_id[above]
                path.reverse()
                if any(_matches(mapping.exclude, table, rows[i]) for i in path):
                    yield "", [], "Left out by your filter"
                    continue
                messages, problem = turns((rows[i] for i in path), speaker, said)
                first = rows[path[0]]
                yield (text(first[entity_column]) if entity_column >= 0 else trim(text(first[id_]))), messages, problem
            return
        if mapping.shape == TURN_PER_ROW:
            key, speaker = table.column(mapping.conversation_column), table.column(mapping.speaker_column)
            said, order_at = table.column(mapping.text_column), table.column(mapping.order_column)
            if key < 0 or speaker < 0 or said < 0:
                raise DatasetError("Choose the conversation ID, speaker and text columns.")
            groups: dict[str, list[tuple[tuple[Any, ...], int]]] = {}
            for i, row in enumerate(rows):
                if i % 1024 == 0:
                    web.stop_if(cancel)
                groups.setdefault(text(row[key]), []).append((row, i))
            for id_, members in groups.items():
                if is_blank(id_):
                    yield "", [], "No conversation ID"
                    continue
                if any(_matches(mapping.exclude, table, r) for r, _ in members):
                    yield "", [], "Left out by your filter"
                    continue
                if order_at >= 0:
                    members = sorted(members, key=functools.cmp_to_key(
                        lambda x, y: order(text(x[0][order_at]), text(y[0][order_at])) or (x[1] > y[1]) - (x[1] < y[1])))
                messages, problem = turns((r for r, _ in members), speaker, said)
                yield (text(members[0][0][entity_column]) if entity_column >= 0 else id_), messages, problem
            return
        for i, row in enumerate(rows):
            if _matches(mapping.exclude, table, row):
                yield "", [], "Left out by your filter"
                continue
            entity = text(row[entity_column]) if entity_column >= 0 else file + " · row " + str(i + 1)
            messages = []
            problem = None
            if mapping.shape in (AIGYM, MESSAGES, SHAREGPT):
                share = mapping.shape == SHAREGPT
                column = table.column(mapping.messages_column)
                if column < 0:
                    raise DatasetError("Choose the column that holds the messages.")
                if not _is_array(row[column]):
                    problem = "Not a list of messages"
                else:
                    for item in row[column].items:
                        who_key, said_key = ("from", "value") if share else ("role", "content")
                        if not _is_object(item) or not item.has(who_key) or not item.has(said_key):
                            problem = "Not a list of messages"
                            break
                        role = role_of(text(item.get(who_key))) or ""
                        if role == "skip":
                            continue
                        if role not in ("system", "user", "assistant"):
                            problem = "Speaker has no role"
                            break
                        messages.append(Message(role, text(item.get(said_key)), _weight(item) if role == "assistant" else None))
            else:
                if table.column(mapping.user_column) < 0 or table.column(mapping.assistant_column) < 0:
                    raise DatasetError("Choose the prompt and reply columns.")
                system, prompt, extra = cell(row, mapping.system_column), cell(row, mapping.user_column), cell(row, mapping.input_column)
                if not is_blank(system):
                    messages.append(Message("system", system))
                messages.append(Message("user", prompt if is_blank(extra) else extra if is_blank(prompt) else prompt + "\n\n" + extra))
                messages.append(Message("assistant", cell(row, mapping.assistant_column)))
            yield entity, messages, problem

    share: dict[str, str] = {}
    for entity, messages, problem in drafts():
        conversations += 1
        if conversations % 1024 == 0:
            web.stop_if(cancel)
            if conversations % capacity.EVERY == 0:
                capacity.guard("Turning rows into conversations")
        if problem is not None:
            remove(problem)
            continue
        if not is_blank(mapping.system_prompt) and (not messages or messages[0].role != "system"):
            messages.insert(0, Message("system", trim(mapping.system_prompt)))
        if mapping.join_turns:
            for i in range(len(messages) - 1, 0, -1):
                this, before = messages[i], messages[i - 1]
                if this.role == before.role and not is_blank(this.content) and not is_blank(before.content):
                    # A joined reply is context only when every part of it was.
                    weight = 0 if this.weight == 0 and before.weight == 0 else this.weight if before.weight == 0 else before.weight
                    messages[i - 1] = Message(this.role, before.content + "\n" + this.content, weight)
                    del messages[i]
        if mapping.trim_trailing:
            while messages and messages[-1].role != "assistant":
                messages.pop()
        if is_blank(entity):
            remove("No entity")
            continue
        if utf16_len(entity) > 500:
            remove("Entity is over 500 characters")
            continue
        for part in _parts(messages, mapping.split_long):
            reason = ("No assistant reply" if not any(m.role == "assistant" for m in part)
                      else "Last message is not from the assistant" if part[-1].role != "assistant"
                      else "No user message" if not any(m.role == "user" for m in part)
                      else "A message is blank" if any(is_blank(m.content) for m in part)
                      else "A message is over 32,000 characters" if any(utf16_len(m.content) > 32000 for m in part)
                      else "More than 64 messages" if len(part) > 64
                      else "No reply to learn from" if not any(m.role == "assistant" and m.weight != 0 for m in part)
                      else None)
            if reason is not None:
                remove(reason)
            else:
                # Equal entities are kept once; a column of distinct ones is not worth a dictionary of them all.
                if entity_column >= 0 and (entity in share or len(share) < 65536):
                    entity = share.setdefault(entity, entity)
                examples.append(Example(entity, tuple(part)))
    return SourceConversion(examples, dict(sorted(removed.items(), key=lambda kv: ordinal_key(kv[0]))), conversations)


def _parts(messages: list[Message], split: bool) -> Iterator[list[Message]]:
    """A conversation of up to 64 messages is one part. A longer one is cut after assistant replies, repeating its system message."""
    if len(messages) <= 64 or not split:
        yield messages
        return
    system = messages[0] if messages[0].role == "system" else None
    start, room = (0, 64) if system is None else (1, 63)
    while start < len(messages):
        end = min(len(messages), start + room)
        cut = end
        if end < len(messages):
            cut = next((i for i in range(end - 1, start - 1, -1) if messages[i].role == "assistant"), -1) + 1
            if cut <= start:
                cut = end
        part = messages[start:cut]
        if system is not None:
            part.insert(0, system)
        yield part
        start = cut


# ---------------------------------------------------------------- check


def _bmp_class(predicate) -> str:
    """A regex character class body for the BMP characters that match: .NET regexes see UTF-16 code units."""
    out, start = [], None
    for code in range(0x10001):
        ok = code < 0x10000 and not 0xD800 <= code <= 0xDFFF and predicate(chr(code))
        if ok and start is None:
            start = code
        elif not ok and start is not None:
            out.append(f"\\u{start:04x}" if start == code - 1 else f"\\u{start:04x}-\\u{code - 1:04x}")
            start = None
    return "".join(out)


# .NET: \w = [\p{L}\p{Mn}\p{Nd}\p{Pc}], \d = \p{Nd}, \s = [\f\n\r\t\v\x85\p{Z}].
_WORD = _bmp_class(lambda ch: unicodedata.category(ch)[0] == "L" or unicodedata.category(ch) in ("Mn", "Nd", "Pc"))
_DIGIT = _bmp_class(lambda ch: unicodedata.category(ch) == "Nd")
_SPACE = _bmp_class(lambda ch: ch in "\f\n\r\t\v\x85" or unicodedata.category(ch) in ("Zs", "Zl", "Zp"))
EMAIL = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}")
PHONE = re.compile(rf"(?<![{_WORD}.+\-])\+?\(?[{_DIGIT}](?:[{_SPACE}().\-]{{0,2}}[{_DIGIT}]){{9,14}}(?![{_WORD}\-])")


@dataclass(frozen=True)
class CheckOptions:
    keep: int = DEFAULT_KEEP
    seed: str = "42"
    mask_personal: bool = False

    def to_json(self) -> dict[str, Any]:
        return {"Keep": self.keep, "Seed": self.seed, "MaskPersonal": self.mask_personal}

    @staticmethod
    def from_json(value: dict[str, Any]) -> "CheckOptions":
        return CheckOptions(value.get("Keep", DEFAULT_KEEP), value.get("Seed", "42"), value.get("MaskPersonal", False))


@dataclass
class CheckReport:
    examples: list[Example]
    converted: int
    duplicates: int
    passed: int
    leaks: int
    emails: int
    phones: int
    entities: int
    held_out_entities: int
    training: int
    held_out: int
    bytes: int
    longest_characters: int
    # With a held-out file of the user's own: its entities in ordinal order, saved as the dataset's held-out list. None for the 80/20 split.
    own_held_out: list[str] | None = None
    # With a held-out file: training conversations removed because their entity is also in the held-out file.
    same_entity: int = 0
    # With a held-out file: training conversations left out by the size choice.
    size_left_out: int = 0

    def to_json(self) -> dict[str, Any]:
        return {"Converted": self.converted, "Duplicates": self.duplicates, "Passed": self.passed, "Leaks": self.leaks,
                "Emails": self.emails, "Phones": self.phones, "Entities": self.entities, "HeldOutEntities": self.held_out_entities,
                "Training": self.training, "HeldOut": self.held_out, "Bytes": self.bytes, "LongestCharacters": self.longest_characters}


def _hash(value: str) -> str:
    return store.sha256_hex(value)


def _messages_json(messages: Iterable[Message]) -> str:
    return netjson.dumps([m.to_json() for m in messages])


def _lower_char(ch: str) -> str:
    low = ch.lower()
    return low if len(low) == 1 else "i" if ch == "İ" else ch


def _letter_or_digit(ch: str) -> bool:
    # char.IsLetterOrDigit on a UTF-16 code unit: a character outside the BMP is two surrogates, neither a letter.
    if ord(ch) > 0xFFFF:
        return False
    category = unicodedata.category(ch)
    return category[0] == "L" or category == "Nd"


@functools.cache
def _letters() -> re.Pattern:
    return re.compile("[" + _bmp_class(_letter_or_digit) + "]+")


_ASCII_LETTERS = re.compile("[0-9A-Za-z]+")


def normal(example: Example) -> str:
    """The text of a conversation without case, spacing or punctuation, for spotting copies across the split."""
    out: list[str] = []
    for message in example.messages:
        content = message.content
        plain = content.isascii()
        words = (_ASCII_LETTERS if plain else _letters()).findall(content)
        if words:
            joined = " ".join(words)
            # A gap before the first word counts only after an earlier message.
            if out and not content.startswith(words[0]):
                out.append(" ")
            out.append(joined.lower() if plain else "".join([c.lower() if c.isascii() else _lower_char(c) for c in joined]))
        out.append("\n")
    return "".join(out)


def _digest(value: str) -> bytes:
    # Bytes sort as their upper-case hex does.
    return hashlib.sha256(value.encode("utf-8", "surrogatepass")).digest()


def _normal_key(example: Example) -> bytes:
    """Only equality matters, and a hash is far smaller than a second copy of every conversation."""
    return _digest(normal(example))


def _normal_keys(examples: list[Example], cancel: web.Cancel) -> list[bytes]:
    keys = []
    for i, x in enumerate(examples):
        if i % 1024 == 0:
            web.stop_if(cancel)
            if i % capacity.EVERY == 0:
                capacity.guard("The check")
        keys.append(_normal_key(x))
    return keys


def held_out_entities(examples: Iterable[Example]) -> set[str]:
    """The held-out entities of these conversations, by the same rule as datasets.held_out."""
    return datasets.first_fifth(x.entity for x in examples)


def _sample(examples: list[Example], keys: list[bytes], keep: int, seed: str, cancel: web.Cancel = None) -> list[int]:
    """Which conversations to keep, in order. Sampling without a random number generator: order by a hash of the seed, then
    deal one conversation per entity in turn. Entities that run out leave the round."""
    if len(examples) <= keep:
        return list(range(len(examples)))
    capacity.guard("The check")
    groups: dict[str, list[int]] = {}
    for i, x in enumerate(examples):
        if i % capacity.EVERY == 0:
            capacity.guard("The check")
        groups.setdefault(x.entity, []).append(i)
    queues = []
    for at, entity in enumerate(sorted(groups, key=lambda e: _digest(seed + "\n" + e))):
        if at % 1024 == 0:
            web.stop_if(cancel)
            if at % capacity.EVERY == 0:
                capacity.guard("The check")
        members = groups[entity]
        if len(members) > 1:
            members.sort(key=lambda i: _digest(seed + "\n" + keys[i].hex().upper()))
        queues.append(members)
    picked: list[int] = []
    turn = 0
    while len(picked) < keep and queues:
        picked.extend(itertools.islice((q[turn] for q in queues), keep - len(picked)))
        turn += 1
        queues = [q for q in queues if len(q) > turn]
    picked.sort()
    return picked


def _measure(examples: list[Example], cancel: web.Cancel = None) -> tuple[int, int]:
    size = longest = 0
    for i, example in enumerate(examples):
        if i % 1024 == 0:
            web.stop_if(cancel)
        size += len(netjson.dumps(example.to_json())) + 1  # ASCII, so characters are bytes
        longest = max(longest, sum(utf16_len(m.content) for m in example.messages))
    return size, longest


def _check_own(unique: list[Example], keys: list[bytes], boundary: int, converted: int, keep: int, emails: int, phones: int,
               options: CheckOptions, cancel: web.Cancel) -> CheckReport:
    # Conversations from `boundary` on are the held-out file's.
    passed = len(unique)
    held_entities = {x.entity for x in unique[boundary:]}
    training = [i for i in range(boundary) if unique[i].entity not in held_entities]
    same_entity = boundary - len(training)
    # The size choice applies to training; the held-out file is kept whole.
    size_left_out = max(0, len(training) - keep)
    left = [unique[i] for i in training]
    chosen = [left[i] for i in _sample(left, [keys[i] for i in training], keep, options.seed, cancel)]
    training_text = set(_normal_keys(chosen, cancel))
    held = unique[boundary:]
    texts = _normal_keys(held, cancel)
    held = [x for x, t in zip(held, texts) if t not in training_text]
    leaks = len(texts) - len(held)
    examples = chosen + held
    own = sorted({x.entity for x in held}, key=ordinal_key)
    size, longest = _measure(examples, cancel)
    return CheckReport(examples, converted, converted - passed, passed, leaks, emails, phones, len({x.entity for x in examples}), len(own),
                       len(chosen), len(held), size, longest, own, same_entity, size_left_out)


# Ten digits with at most two other characters between them: anything PHONE finds holds this, and most text does not.
_TEN_DIGITS = re.compile(rf"[{_DIGIT}](?:[^{_DIGIT}]{{0,2}}[{_DIGIT}]){{9}}")


def _personal(content: str, mask: bool) -> tuple[int, int, str]:
    """How many emails and phone numbers a text holds, and the text, masked when asked."""
    mailed = "@" in content
    rest = EMAIL.sub(" ", content) if mailed else content
    emails = sum(1 for _ in EMAIL.finditer(content)) if mailed else 0
    phones = sum(1 for _ in PHONE.finditer(rest)) if _TEN_DIGITS.search(rest) else 0
    if mask and (emails or phones):
        content = PHONE.sub("[PHONE]", EMAIL.sub("[EMAIL]", content))
    return emails, phones, content


def check(converted: list[Example], options: CheckOptions, held_out_file: list[Example] | None = None, cancel: web.Cancel = None) -> CheckReport:
    """Removes exact duplicates, optionally masks emails and phone numbers, keeps at most options.keep conversations
    spread evenly across entities, then removes held-out conversations that also appear in training.
    The same input, options and seed give the same result on every computer.

    With held_out_file (the conversations of a held-out file of the user's own), they are the whole held-out side:
    duplicates are removed across both, a training conversation whose entity is also in the held-out file is removed,
    the size choice applies to training only, and held-out conversations that repeat a training one are removed."""
    keep = min(max(options.keep, 2), datasets.MAX_EXAMPLES)
    emails = phones = 0
    unique: list[Example] = []
    keys: list[bytes] = []
    seen: set[bytes] = set()
    boundary = None
    for index, example in enumerate(itertools.chain(converted, held_out_file or ())):
        if index % 1024 == 0:
            web.stop_if(cancel)
            if index and index % capacity.EVERY == 0:
                capacity.guard("The check")
        if index == len(converted):
            boundary = len(unique)
        texts = []
        for message in example.messages:
            mail, phone, content = _personal(message.content, options.mask_personal)
            emails += mail
            phones += phone
            texts.append(content)
        if any(content is not m.content for content, m in zip(texts, example.messages)):
            example = replace(example, messages=tuple([replace(m, content=content) for m, content in zip(example.messages, texts)]))
        # Two conversations with the same messages are duplicates even under different entities.
        key = _digest(_messages_json(example.messages))
        if key not in seen:
            seen.add(key)
            unique.append(example)
            keys.append(key)
    del seen
    passed = len(unique)
    if held_out_file is not None:
        return _check_own(unique, keys, passed if boundary is None else boundary, len(converted) + len(held_out_file), keep, emails, phones,
                          options, cancel)

    examples = unique if passed <= keep else [unique[i] for i in _sample(unique, keys, keep, options.seed, cancel)]
    del unique, keys

    # A held-out conversation whose text also sits in training would make the test easier than it is.
    leaks = 0
    normals = _normal_keys(examples, cancel)
    for _ in range(8):
        held = held_out_entities(examples)
        training = {t for x, t in zip(examples, normals) if x.entity not in held}
        left = [i for i, x in enumerate(examples) if not (x.entity in held and normals[i] in training)]
        removed = len(examples) - len(left)
        if removed == 0:
            break
        leaks += removed
        examples, normals = [examples[i] for i in left], [normals[i] for i in left]
        # Removing every conversation of an entity changes which entities are held out, so look again.
        if held_out_entities(examples) == held:
            break
    del normals

    held_out = held_out_entities(examples)
    held_count = sum(1 for x in examples if x.entity in held_out)
    size, longest = _measure(examples, cancel)
    return CheckReport(examples, len(converted), len(converted) - passed, passed, leaks, emails, phones,
                       len({x.entity for x in examples}), len(held_out), len(examples) - held_count, held_count, size, longest)


# ---------------------------------------------------------------- save


def blocker(report: CheckReport) -> str | None:
    """Why this result cannot be saved yet, or None when it can."""
    if len(report.examples) < 2:
        return "Fewer than two conversations are left. Check the mapping."
    if report.entities < 2:
        return "Every conversation has the same entity. Choose an entity column with at least two values, or none."
    if report.own_held_out is not None and report.held_out == 0:
        return "No held-out conversations are left. Check the held-out file's mapping, or that it does not repeat training."
    if report.own_held_out is not None and report.training == 0:
        return ("No training conversations are left: each one shares its entity with the held-out file. In the mapping, choose an entity "
                "whose values differ between the files, or none.")
    if len(report.examples) > datasets.MAX_EXAMPLES:
        return f"Training and held-out conversations together are over {datasets.MAX_EXAMPLES:,}. Keep fewer for training."
    if report.bytes > datasets.MAX_SOURCE_BYTES:
        return f"The result is larger than {datasets.MAX_SOURCE_BYTES / (1 << 30):g} GiB. Keep fewer conversations."
    return None


# Path.GetInvalidFileNameChars() on Windows, so a name saved here can be saved there too.
_INVALID_NAME = set('"<>|:*?\\/') | {chr(c) for c in range(32)}


def save(root: str | Path, name: str, sources: list[tuple[SourceTable, SourceMapping, SourceConversion]],
         options: CheckOptions, report: CheckReport, held_out_file: str | None = None,
         token_limit: tuple[int, int, str] | None = None) -> datasets.Dataset:
    """Saves the checked conversations as a dataset, with a record of where they came from beside it.
    held_out_file names the file chosen as held out, when the report was checked with one. token_limit is the training
    length, how many conversations over it were left out before the check, and the tokenizer that counted them."""
    reason = blocker(report)
    if reason is not None:
        raise DatasetError(reason)
    name = trim(name)
    if utf16_len(name) == 0 or utf16_len(name) > 120 or any(ch in _INVALID_NAME for ch in name):
        raise DatasetError('Give the dataset a name of up to 120 characters without \\ / : * ? " < > |.')
    rows = tuple(report.examples)
    capacity.require_disk(root, report.bytes * 2)
    dataset = datasets.Dataset(str(uuid.uuid4()), name, datetime.now(timezone.utc),
                               store.sha256_hex("\n".join(t.sha256 for t, _, _ in sources)), rows, datasets.content_hash(rows),
                               held_out=list(report.own_held_out) if report.own_held_out is not None else None)
    datasets.save(Path(root), dataset)
    store.atomic_json(Path(root) / "datasets" / f"{dataset.id}.source", {
        "Version": 1,
        "Kind": "ai-gym-dataset-source",
        "DatasetId": dataset.id,
        "Files": [{
            "Name": t.file, "Origin": t.origin, "Path": t.path, "Sha256": t.sha256, "Bytes": t.bytes, "Format": t.format,
            "Encoding": t.encoding, "Delimiter": t.delimiter, "Rows": len(t.rows), "Mapping": m.to_json(),
            "Conversations": c.conversations, "Converted": len(c.examples), "Removed": c.removed,
        } for t, m, c in sources],
        "Check": {"Keep": options.keep, "Seed": options.seed, "MaskPersonal": options.mask_personal, "Converted": report.converted,
                  "Duplicates": report.duplicates, "Leaks": report.leaks, "Saved": len(rows),
                  "Split": "entity" if report.own_held_out is None else "file",
                  "HeldOutFile": None if report.own_held_out is None else held_out_file, "SameEntity": report.same_entity},
        "Tokens": None if token_limit is None else {"Limit": token_limit[0], "LeftOut": token_limit[1], "Tokenizer": token_limit[2]},
    })
    return dataset
