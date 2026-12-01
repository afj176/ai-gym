"""JSON text that matches what the Windows reference (System.Text.Json defaults) writes.

Hashes in AI Gym are taken over serialized JSON, so the escaping has to match byte for byte:
quotes and HTML-sensitive characters become \\u00XX escapes, every non-ASCII character is
escaped with upper-case hex (non-BMP characters as surrogate pairs), and only \\b \\t \\n \\f \\r
and \\\\ use short escapes. See shared/fixtures/datasets for the golden cases.
"""
from __future__ import annotations

import json
import math
from typing import Any

_SHORT = {"\\": "\\\\", "\b": "\\b", "\t": "\\t", "\n": "\\n", "\f": "\\f", "\r": "\\r"}
_HTML = set("\"&'+<>`")


def _escape(text: str) -> str:
    out: list[str] = []
    for ch in text:
        code = ord(ch)
        if ch in _SHORT:
            out.append(_SHORT[ch])
        elif ch in _HTML or code < 0x20 or code == 0x7F:
            out.append("\\u%04X" % code)
        elif code < 0x7F:
            out.append(ch)
        elif code < 0x10000:
            out.append("\\u%04X" % code)
        else:
            code -= 0x10000
            out.append("\\u%04X\\u%04X" % (0xD800 + (code >> 10), 0xDC00 + (code & 0x3FF)))
    return '"' + "".join(out) + '"'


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
    return len(text.encode("utf-16-le")) // 2
