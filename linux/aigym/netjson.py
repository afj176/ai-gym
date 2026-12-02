"""JSON text that matches what the Windows reference (System.Text.Json defaults) writes.

Hashes in AI Gym are taken over serialized JSON, so the escaping has to match byte for byte:
quotes and HTML-sensitive characters become \\u00XX escapes, every non-ASCII character is
escaped with upper-case hex (non-BMP characters as surrogate pairs), and only \\b \\t \\n \\f \\r
and \\\\ use short escapes. See shared/fixtures/datasets for the golden cases.
"""
from __future__ import annotations

import json
import math
import re
from typing import Any, Iterable, Iterator

_SHORT = {"\\": "\\\\", "\b": "\\b", "\t": "\\t", "\n": "\\n", "\f": "\\f", "\r": "\\r"}
# Everything but printable ASCII that HTML leaves alone.
_SPECIAL = re.compile(r"""[^ !#$%()*,\-./0-9:;=?@A-Z\[\]^_a-z{|}~]""")


def _escape_char(match: re.Match) -> str:
    ch = match.group()
    short = _SHORT.get(ch)
    if short is not None:
        return short
    code = ord(ch)
    if code < 0x10000:
        return "\\u%04X" % code
    code -= 0x10000
    return "\\u%04X\\u%04X" % (0xD800 + (code >> 10), 0xDC00 + (code & 0x3FF))


def _escape(text: str) -> str:
    return '"' + _SPECIAL.sub(_escape_char, text) + '"'


class Verbatim(str):
    """Text written inside quotes without escaping, as .NET writes dates, times and GUIDs."""


def _number(value: float | int) -> str:
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, int):
        return str(value)
    if not math.isfinite(value):
        raise ValueError("JSON cannot hold NaN or infinity")
    if value == int(value) and abs(value) < 1e15:
        return str(int(value))
    # .NET writes the shortest round-trippable form, like Python's repr.
    text = repr(value)
    return text.replace("e+", "E+").replace("e-", "E-")


def dumps(value: Any, indent: bool = False) -> str:
    """Serialize like JsonSerializer.Serialize(value) or, with indent, WriteIndented = true."""
    return _write(value, 0 if indent else None)


class Lazy:
    """A list whose items are made and written one at a time, for chunks()."""

    def __init__(self, items: Iterable[Any]) -> None:
        self.items = items


def chunks(value: Any, indent: bool = False) -> Iterator[str]:
    """The text dumps() gives, in pieces, so that a Lazy list (the value itself or in a dict) is never held as one string."""
    yield from _chunks(value, 0 if indent else None)


def _chunks(value: Any, depth: int | None) -> Iterator[str]:
    pad, inner = ("", "") if depth is None else ("\n" + "  " * depth, "\n" + "  " * (depth + 1))
    deeper = None if depth is None else depth + 1
    if isinstance(value, Lazy):
        lead = "[" + inner
        for item in value.items:
            yield lead + _write(item, deeper)
            lead = "," + inner
        yield "[]" if lead[0] == "[" else pad + "]"
    elif isinstance(value, dict) and any(isinstance(v, (Lazy, dict)) for v in value.values()):
        lead, colon = "{" + inner, ":" if depth is None else ": "
        for key, item in value.items():
            yield lead + _escape(str(key)) + colon
            yield from _chunks(item, deeper)
            lead = "," + inner
        yield pad + "}"
    else:
        yield _write(value, depth)


def _write(value: Any, depth: int | None) -> str:
    if value is None:
        return "null"
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return _number(value)
    if isinstance(value, Verbatim):
        return '"' + value + '"'
    if isinstance(value, str):
        return _escape(value)
    if isinstance(value, dict):
        if not value:
            return "{}"
        items = [(_escape(str(k)), v) for k, v in value.items()]
        if depth is None:
            return "{" + ",".join(f"{k}:{_write(v, None)}" for k, v in items) + "}"
        pad, inner = "  " * depth, "  " * (depth + 1)
        return "{\n" + ",\n".join(f"{inner}{k}: {_write(v, depth + 1)}" for k, v in items) + "\n" + pad + "}"
    if isinstance(value, (list, tuple)):
        if not value:
            return "[]"
        if depth is None:
            return "[" + ",".join(_write(v, None) for v in value) + "]"
        pad, inner = "  " * depth, "  " * (depth + 1)
        return "[\n" + ",\n".join(inner + _write(v, depth + 1) for v in value) + "\n" + pad + "]"
    raise TypeError(f"Cannot serialize {type(value).__name__}")


def _reject_constant(name: str) -> Any:
    raise ValueError(f"'{name}' is not valid JSON")


def loads(text: str) -> Any:
    """Parse strict JSON: NaN and Infinity are rejected, as System.Text.Json does by default."""
    return json.loads(text, parse_constant=_reject_constant)


def utf16_length(text: str) -> int:
    """String.Length in .NET counts UTF-16 code units; the Windows limits are written in those units."""
    return len(text) if text.isascii() else len(text.encode("utf-16-le")) // 2
