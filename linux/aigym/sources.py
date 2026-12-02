"""Bring-your-own data: read a local file, detect its shape, turn its rows into conversations, then check and
size the result. The output is an ordinary dataset, so review, the entity split and export are unchanged.

Mirrors windows/src/AiGym/DatasetSources.cs; Parquet is read by parquet.py, a port of DatasetSources.Parquet.cs.
shared/CONTRACTS.md ("Adding a dataset from your own files") describes the rules; shared/fixtures/sources holds
the golden cases that this module reproduces byte for byte.

.NET details that matter for parity: strings are UTF-16 (lengths and ordinal order count code units), cells keep
the raw JSON text of numbers, booleans, lists and objects, and name lookups use OrdinalIgnoreCase.
"""
from __future__ import annotations

import functools
import hashlib
import math
import re
import unicodedata
import uuid
from dataclasses import dataclass, field, replace
from datetime import datetime, timedelta, timezone
from json.decoder import scanstring
from pathlib import Path
from types import SimpleNamespace
from typing import Any, Iterable, Iterator

import json

from . import datasets, netjson, parquet, store, web
from .datasets import DatasetError, Example, Message, is_blank

MAX_FILE_BYTES = 4096 * 1024 * 1024
# Text files larger than this are read from their start only, and no file gives more than MAX_ROWS rows.
MAX_TEXT_BYTES = 96 * 1024 * 1024
MAX_ROWS = 200_000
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

    Strings are plain str, null is None and a missing cell is MISSING.
    """
    __slots__ = ("kind", "raw", "items", "_props")

    def __init__(self, kind: str, raw: str, items: list | None = None):
        self.kind = kind  # "number", "true", "false", "array" or "object"
        self.raw = raw
        self.items = items  # array: values; object: (name, value) pairs in file order, duplicates included
        self._props: dict | None = None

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


_JSON_WS = " \t\n\r"
_JSON_NUMBER = re.compile(r"-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][-+]?[0-9]+)?")
_MAX_DEPTH = 64


def _skip(s: str, i: int) -> int:
    n = len(s)
    while i < n and s[i] in _JSON_WS:
        i += 1
    return i


def _value(s: str, i: int, depth: int, limit: int = _MAX_DEPTH) -> tuple[Any, int]:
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
                value, i = _value(s, _skip(s, i + 1), depth + 1, limit)
                items.append((name, value))
            else:
                value, i = _value(s, i, depth + 1, limit)
                items.append(value)
            i = _skip(s, i)
            if i < len(s) and s[i] == ",":
                i = _skip(s, i + 1)
                continue
            if i < len(s) and s[i] == close:
                return Node("object" if c == "{" else "array", s[start:i + 1], items), i + 1
            raise JsonError(f"Expected ',' or '{close}' at {i}.")
    if s.startswith("true", i):
        return Node("true", "true"), i + 4
    if s.startswith("false", i):
        return Node("false", "false"), i + 5
    if s.startswith("null", i):
        return None, i + 4
    match = _JSON_NUMBER.match(s, i)
    if match:
        return Node("number", match.group()), match.end()
    raise JsonError(f"Unexpected character at {i}.")


def parse_json(text: str, max_depth: int = _MAX_DEPTH) -> Any:
    """JsonDocument.Parse: strict JSON, depth at most 64 (or max_depth), raw text kept for every non-string value."""
    value, i = _value(text, _skip(text, 0), 0, max_depth)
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
    rows: list[list[Any]]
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
    return replace(_table(path, format, encoding, "", sha, size, list(rows), [], 0, truncated), label=label, origin=origin)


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
    if extension == ".json" and size > MAX_TEXT_BYTES:
        raise DatasetError(f"{info.name} is a single JSON document larger than 96 MiB. Save it as JSONL, one row per line, so it can be read from the start.")
    text, encoding, sha, cut = _load(path)
    if extension in (".jsonl", ".ndjson"):
        return _read_lines(path, text, encoding, sha, size, cut)
    if extension == ".json":
        return _read_array(path, text, encoding, sha, size)
    return _read_delimited(path, text, encoding, sha, size, "\t" if extension == ".tsv" else None, True, cut)


read = read_file


# Parquet: nested columns are at most 32 deep, and a map adds two JSON levels for each of its own.
_PARQUET_DEPTH = 256
MAX_PARQUET_ROWS = parquet.MAX_ROWS


def _parquet_cell(text: str) -> Any:
    """One cell's JSON text from the Parquet reader as a cell, its raw text kept as Windows keeps it."""
    c = text[0]
    if c == '"':
        return json.loads(text)
    if c == "n":
        return None
    if c == "t" or c == "f":
        return Node(text, text)
    if c == "[" or c == "{":
        return parse_json(text, _PARQUET_DEPTH)
    return Node("number", text)


def _read_parquet(path: str, size: int, cancel: web.Cancel = None) -> SourceTable:
    name = Path(path).name
    digest = hashlib.sha256()
    with open(path, "rb") as stream:
        for block in iter(lambda: stream.read(1 << 20), b""):
            digest.update(block)
        rows: list[list[Any]] = []
        reader = parquet.ParquetReader(stream, cancel)
        try:
            reader.read(parquet.MAX_ROWS, lambda cells: rows.append([_parquet_cell(c) for c in cells]))
        except parquet.ParquetError as error:
            raise DatasetError(parquet.message(name, error)) from error
        except JsonError as error:
            raise DatasetError(parquet.message(name, parquet.ParquetError(parquet.ParquetError.DAMAGED, "a value is nested too deeply"))) from error
    if not rows:
        raise DatasetError(f"{name} holds no rows.")
    return SourceTable(path=path, format="Parquet", encoding="Parquet", sha256=digest.hexdigest().upper(), bytes=size,
                       columns=list(reader.columns), rows=rows, truncated=reader.truncated)


def read_parts(paths: list[str | Path], label: str, origin: str, cancel: web.Cancel = None) -> SourceTable:
    """Reads the Parquet files of one split as a single table, up to 200,000 rows (ReadParts)."""
    parts: list[SourceTable] = []
    rows, truncated = 0, False
    for path in paths:
        if rows >= MAX_PARQUET_ROWS:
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
    every: list[list[Any]] = []
    for part in parts:
        for row in part.rows:
            if len(every) >= MAX_PARQUET_ROWS:
                truncated = True
                break
            every.append(row)
    sha = parts[0].sha256 if len(parts) == 1 else hashlib.sha256("\n".join(p.sha256 for p in parts).encode("utf-8")).hexdigest().upper()
    return SourceTable(path=parts[0].path, format="Parquet", encoding="Parquet", sha256=sha, bytes=sum(p.bytes for p in parts),
                       columns=parts[0].columns, rows=every, truncated=truncated, label=label, origin=origin)


def _load(path: str) -> tuple[str, str, str, bool]:
    """The file's text and the hash of the whole file. A file over 96 MiB is read from its start up to the last complete line."""
    digest = hashlib.sha256()
    with open(path, "rb") as stream:
        head = stream.read(MAX_TEXT_BYTES)
        digest.update(head)
        cut = False
        for block in iter(lambda: stream.read(1 << 20), b""):
            digest.update(block)
            cut = True
    data = head
    if cut:
        wide = len(data) >= 2 and (data[:2] == b"\xff\xfe" or data[:2] == b"\xfe\xff")
        # In UTF-8 and Latin-1 a line feed is always one byte, so cutting after it never splits a character.
        end = len(data) & ~1 if wide else data.rfind(b"\n") + 1
        if end <= 0:
            raise DatasetError(f"{Path(path).name} has no line breaks in its first 96 MiB.")
        data = data[:end]
    text, encoding = _decode(data)
    if cut:
        last = text.rfind("\n")
        if last > 0:
            text = text[:last + 1]
    return text, encoding, digest.hexdigest().upper(), cut


def _decode(data: bytes) -> tuple[str, str]:
    """UTF-8 and UTF-16 by byte order mark, then UTF-8 if every byte is valid, otherwise Latin-1."""
    if data[:3] == b"\xef\xbb\xbf":
        return data[3:].decode("utf-8", "replace"), "UTF-8"
    if data[:2] == b"\xff\xfe":
        return data[2:].decode("utf-16-le", "replace"), "UTF-16"
    if data[:2] == b"\xfe\xff":
        return data[2:].decode("utf-16-be", "replace"), "UTF-16"
    try:
        return data.decode("utf-8"), "UTF-8"
    except UnicodeDecodeError:
        return data.decode("latin-1"), "Latin-1"


def _table(path: str, format: str, encoding: str, delimiter: str, sha: str, size: int, objects: list[dict[str, Any]],
           issues: list[SourceIssue], issue_count: int, cut: bool = False) -> SourceTable:
    if len(objects) > MAX_ROWS:
        del objects[MAX_ROWS:]
        cut = True
    columns: list[str] = []
    seen: dict[str, int] = {}
    for row in objects:
        for key in row:
            if key not in seen:
                seen[key] = len(columns)
                columns.append(key)
    name = Path(path).name
    if len(columns) > 500:
        raise DatasetError(f"{name} has more than 500 columns.")
    rows = []
    for row in objects:
        cells: list[Any] = [MISSING] * len(columns)
        for key, value in row.items():
            cells[seen[key]] = value
        rows.append(cells)
    if not rows:
        raise DatasetError(f"No row of {name} could be read. {issues[0].message}" if issue_count > 0 else f"{name} holds no rows.")
    return SourceTable(path=path, format=format, encoding=encoding, delimiter=delimiter, sha256=sha, bytes=size,
                       columns=columns, rows=rows, issues=issues, issue_count=issue_count, truncated=cut)


def _object(value: Any) -> dict[str, Any] | None:
    if not isinstance(value, Node) or value.kind != "object":
        return None
    row: dict[str, Any] = {}
    for name, item in value.items:
        row[name] = item
    return row


def _read_lines(path: str, text: str, encoding: str, sha: str, size: int, cut: bool) -> SourceTable:
    objects: list[dict[str, Any]] = []
    issues: list[SourceIssue] = []
    issue_count = 0
    for number, line in enumerate(text.split("\n"), 1):
        if len(objects) > MAX_ROWS:
            break
        if is_blank(line):
            continue
        problem = None
        try:
            row = _object(parse_json(line))
            if row is not None:
                objects.append(row)
            else:
                problem = "Not a JSON object."
        except JsonError:
            problem = "Not valid JSON."
        if problem is not None:
            if issue_count < MAX_ISSUES:
                issues.append(SourceIssue(number, problem))
            issue_count += 1
    return _table(path, "JSONL", encoding, "", sha, size, objects, issues, issue_count, cut)


def _read_array(path: str, text: str, encoding: str, sha: str, size: int) -> SourceTable:
    name = Path(path).name
    try:
        root = parse_json(text)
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
    objects: list[dict[str, Any]] = []
    issues: list[SourceIssue] = []
    issue_count = 0
    for number, item in enumerate(root.items, 1):
        row = _object(item)
        if row is not None:
            objects.append(row)
        else:
            if issue_count < MAX_ISSUES:
                issues.append(SourceIssue(number, "Item is not a JSON object."))
            issue_count += 1
    return _table(path, "JSON", encoding, "", sha, size, objects, issues, issue_count)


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
        counts = []
        for fields, _ in records(sample, candidate):
            counts.append(len(fields))
            if len(counts) == 20:
                break
        if not counts or counts[0] < 2:
            continue
        score = sum(1 for c in counts if c == counts[0]) * counts[0]
        if score > best_score:
            best, best_score = candidate, score
    return best


def records(text: str, delimiter: str) -> Iterator[tuple[list[str], int]]:
    """RFC 4180 records: quoted fields may hold the delimiter, doubled quotes and line breaks."""
    special = re.compile("[" + re.escape(delimiter) + '\n\r"]')
    n = len(text)
    i = 0
    fields: list[str] = []
    parts: list[str] = []
    length = 0
    quoted = any_ = False
    line = start = 1
    while i < n:
        if quoted:
            j = text.find('"', i)
            if j < 0:
                chunk = text[i:]
                parts.append(chunk)
                length += len(chunk)
                line += chunk.count("\n")
                break
            if j > i:
                chunk = text[i:j]
                parts.append(chunk)
                length += len(chunk)
                line += chunk.count("\n")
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


def read_delimited(path: str | Path, delimiter: str | None, header: bool) -> SourceTable:
    """Reads a CSV or TSV again with a chosen delimiter or without a header row."""
    path = str(path)
    text, encoding, sha, cut = _load(path)
    return _read_delimited(path, text, encoding, sha, Path(path).stat().st_size, delimiter, header, cut)


_DELIMITER_LABELS = {",": "Comma", "\t": "Tab", ";": "Semicolon", "|": "Pipe"}


def _read_delimited(path: str, text: str, encoding: str, sha: str, size: int, chosen: str | None, header: bool, cut: bool) -> SourceTable:
    delimiter = chosen if chosen is not None else sniff(text)
    names: list[str] | None = None
    objects: list[dict[str, Any]] = []
    issues: list[SourceIssue] = []
    issue_count = 0
    for fields, line in records(text, delimiter):
        if len(objects) > MAX_ROWS:
            break
        if names is None:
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
        objects.append({names[i]: value for i, value in enumerate(fields)})
    label = _DELIMITER_LABELS.get(delimiter, delimiter)
    # A file cut at a line break may end inside a quoted field, so its last record is not trusted.
    if cut and len(objects) > 1:
        objects.pop()
    table = _table(path, "TSV" if delimiter == "\t" else "CSV", encoding, label, sha, size, objects, issues, issue_count, cut)
    # Rows shorter than the header keep their missing cells undefined; make sure every header column exists.
    if names is not None and len(table.columns) < len(names):
        where = [names.index(c) for c in table.columns]
        rows = []
        for row in table.rows:
            cells: list[Any] = [MISSING] * len(names)
            for i, at in enumerate(where):
                cells[at] = row[i]
            rows.append(cells)
        table.columns, table.rows = list(names), rows
    return table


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


def convert(table: SourceTable, mapping: SourceMapping) -> SourceConversion:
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
        rows = table.rows
        if mapping.shape == THREADS:
            id_, up = table.column(mapping.id_column), table.column(mapping.parent_column)
            speaker, said = table.column(mapping.speaker_column), table.column(mapping.text_column)
            if id_ < 0 or up < 0 or speaker < 0 or said < 0:
                raise DatasetError("Choose the message ID, parent ID, speaker and text columns.")
            by_id: dict[str, int] = {}
            answered: set[str] = set()
            for i, row in enumerate(rows):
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
            groups: dict[str, list[tuple[list[Any], int]]] = {}
            for i, row in enumerate(rows):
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
            entity = text(row[entity_column]) if entity_column >= 0 else table.file + " · row " + str(i + 1)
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

    for entity, messages, problem in drafts():
        conversations += 1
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


def normal(example: Example) -> str:
    """The text of a conversation without case, spacing or punctuation, for spotting copies across the split."""
    out: list[str] = []
    length = 0
    for message in example.messages:
        gap = False
        for ch in message.content:
            if ch.isascii() and ch.isalnum() or not ch.isascii() and _letter_or_digit(ch):
                if gap and length > 0:
                    out.append(" ")
                    length += 1
                out.append(ch.lower() if ch.isascii() else _lower_char(ch))
                length += 1
                gap = False
            else:
                gap = True
        out.append("\n")
        length += 1
    return "".join(out)


def held_out_entities(examples: Iterable[Example]) -> set[str]:
    """The held-out entities of these conversations, by the same rule as datasets.held_out."""
    return datasets.held_out(SimpleNamespace(examples=list(examples)))  # type: ignore[arg-type]


def _sample(unique: list[tuple[Example, str]], keep: int, seed: str) -> list[tuple[Example, str]]:
    """Sampling without a random number generator: order by a hash of the seed, then deal one conversation per entity in turn."""
    if len(unique) <= keep:
        return unique
    groups: dict[str, list[tuple[Example, str]]] = {}
    for item in unique:
        groups.setdefault(item[0].entity, []).append(item)
    ordered = sorted(groups.items(), key=lambda g: _hash(seed + "\n" + g[0]))
    queues = [sorted(members, key=lambda x: _hash(seed + "\n" + x[1])) for _, members in ordered]
    positions = [0] * len(queues)
    picked: set[str] = set()
    while len(picked) < keep:
        for q, queue in enumerate(queues):
            if positions[q] < len(queue) and len(picked) < keep:
                picked.add(queue[positions[q]][1])
                positions[q] += 1
    return [x for x in unique if x[1] in picked]


def _measure(examples: list[Example]) -> tuple[int, int]:
    size = longest = 0
    for example in examples:
        size += len(netjson.dumps(example.to_json()).encode("utf-8", "surrogatepass")) + 1
        longest = max(longest, sum(utf16_len(m.content) for m in example.messages))
    return size, longest


def _check_own(unique: list[tuple[Example, str]], from_file: set[str], converted: int, passed: int, keep: int, emails: int, phones: int,
               options: CheckOptions) -> CheckReport:
    held_entities = {x[0].entity for x in unique if x[1] in from_file}
    training = [x for x in unique if x[1] not in from_file]
    before = len(training)
    training = [x for x in training if x[0].entity not in held_entities]
    same_entity = before - len(training)
    # The size choice applies to training; the held-out file is kept whole.
    size_left_out = max(0, len(training) - keep)
    training = _sample(training, keep, options.seed)
    training_text = {normal(x[0]) for x in training}
    held = [x[0] for x in unique if x[1] in from_file]
    before = len(held)
    held = [x for x in held if normal(x) not in training_text]
    leaks = before - len(held)
    examples = [x[0] for x in training] + held
    own = sorted({x.entity for x in held}, key=ordinal_key)
    size, longest = _measure(examples)
    return CheckReport(examples, converted, converted - passed, passed, leaks, emails, phones, len({x.entity for x in examples}), len(own),
                       len(training), len(held), size, longest, own, same_entity, size_left_out)


def check(converted: list[Example], options: CheckOptions, held_out_file: list[Example] | None = None) -> CheckReport:
    """Removes exact duplicates, optionally masks emails and phone numbers, keeps at most options.keep conversations
    spread evenly across entities, then removes held-out conversations that also appear in training.
    The same input, options and seed give the same result on every computer.

    With held_out_file (the conversations of a held-out file of the user's own), they are the whole held-out side:
    duplicates are removed across both, a training conversation whose entity is also in the held-out file is removed,
    the size choice applies to training only, and held-out conversations that repeat a training one are removed."""
    keep = min(max(options.keep, 2), datasets.MAX_EXAMPLES)
    emails = phones = 0
    unique: list[tuple[Example, str]] = []
    seen: set[str] = set()
    from_file: set[str] = set()
    for index, source in enumerate(list(converted) + list(held_out_file or [])):
        example = source
        for message in source.messages:
            emails += sum(1 for _ in EMAIL.finditer(message.content))
            phones += sum(1 for _ in PHONE.finditer(EMAIL.sub(" ", message.content)))
        if options.mask_personal:
            example = replace(source, messages=tuple(replace(m, content=PHONE.sub("[PHONE]", EMAIL.sub("[EMAIL]", m.content))) for m in source.messages))
        # Two conversations with the same messages are duplicates even under different entities.
        key = _hash(_messages_json(example.messages))
        if key not in seen:
            seen.add(key)
            unique.append((example, key))
            if index >= len(converted):
                from_file.add(key)
    passed = len(unique)
    if held_out_file is not None:
        return _check_own(unique, from_file, len(converted) + len(held_out_file), passed, keep, emails, phones, options)

    examples = [x[0] for x in _sample(unique, keep, options.seed)]

    # A held-out conversation whose text also sits in training would make the test easier than it is.
    leaks = 0
    for _ in range(8):
        held = held_out_entities(examples)
        training = {normal(x) for x in examples if x.entity not in held}
        before = len(examples)
        examples = [x for x in examples if not (x.entity in held and normal(x) in training)]
        leaks += before - len(examples)
        # Removing every conversation of an entity changes which entities are held out, so look again.
        if before == len(examples) or held_out_entities(examples) == held:
            break

    held_out = held_out_entities(examples) if examples else set()
    held_count = sum(1 for x in examples if x.entity in held_out)
    size, longest = _measure(examples)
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
        return "Training and held-out conversations together are over 50,000. Keep fewer for training."
    if report.bytes > datasets.MAX_SOURCE_BYTES:
        return "The result is larger than 128 MiB. Keep fewer conversations."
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
