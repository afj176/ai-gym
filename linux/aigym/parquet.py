"""AI Gym's own Parquet reader, standard library only.

A line-for-line port of windows/src/AiGym/DatasetSources.Parquet.cs; the specification is "Reading Parquet" in
shared/CONTRACTS.md and pyarrow is the reference it is checked against. Every row comes out as the JSON text of its
cells, exactly as Windows writes them. Every length and offset is checked against the bytes that hold it, so a damaged
file ends in a ParquetError, never a crash or a hang.
"""
from __future__ import annotations

import base64
import json
import math
import struct
import zlib
from fractions import Fraction
from typing import BinaryIO, Callable

from . import web, zstd

MAX_UNPACKED_BYTES = 1 << 30
MAX_VALUES = 1 << 25


class ParquetError(Exception):
    """Why a Parquet file could not be read; detail is the damage or the feature."""
    DAMAGED, NOT_PARQUET, UNSUPPORTED, UNPACKED, VALUES, COLUMNS = range(6)

    def __init__(self, kind: int, detail: str = ""):
        super().__init__(detail)
        self.kind = kind
        self.detail = detail


def message(name: str, error: ParquetError) -> str:
    """What the user is told, as Windows words it."""
    if error.kind == ParquetError.NOT_PARQUET:
        return f"{name} is not a Parquet file."
    if error.kind == ParquetError.UNSUPPORTED:
        return (f"{name} could not be read as Parquet. It uses {error.detail}, which AI Gym does not read. "
                "Save it again with pyarrow's defaults, or as JSONL or CSV.")
    if error.kind == ParquetError.UNPACKED:
        return f"{name} could not be read as Parquet. Its first rows unpack to more than 1 GiB."
    if error.kind == ParquetError.VALUES:
        return f"{name} could not be read as Parquet. Its first rows hold more than 33,554,432 values."
    if error.kind == ParquetError.COLUMNS:
        return f"{name} has more than 500 columns."
    return f"{name} could not be read as Parquet. It looks damaged: {error.detail}."


def _damaged(detail: str) -> ParquetError:
    return ParquetError(ParquetError.DAMAGED, detail)


def _unsupported(feature: str) -> ParquetError:
    return ParquetError(ParquetError.UNSUPPORTED, feature)


# Physical types, repetitions and annotations (what a leaf's values mean).
BOOLEAN, INT32, INT64, INT96, FLOAT, DOUBLE, BYTE_ARRAY, FIXED = range(8)
REQUIRED, OPTIONAL, REPEATED = range(3)
AS_PLAIN, AS_STRING, AS_DECIMAL, AS_DATE, AS_TIME, AS_TIMESTAMP, AS_UNSIGNED, AS_UUID, AS_FLOAT16 = range(9)
MAX_DEPTH, MAX_FOOTER_BYTES, MAX_HEADER_BYTES, MAX_COLUMNS, MAX_DECIMAL_BYTES = 32, 64 << 20, 16 << 20, 500, 32
# Days from 1970-01-01 to 0001-01-01 and to 9999-12-31: dates outside them stay numbers.
FIRST_DAY, LAST_DAY = -719162, 2932896
INT_MAX = 2**31 - 1
INT_MIN = -2**31
LONG_MAX = 2**63 - 1


class _Field:
    __slots__ = ("name", "repetition", "type", "length", "converted", "scale", "definition", "repetition_level",
                 "logical", "group", "children", "leaf")

    def __init__(self) -> None:
        self.name = ""
        self.repetition = REQUIRED
        self.type = -1
        self.length = 0
        self.converted = -1
        self.scale = 0
        self.definition = 0
        self.repetition_level = 0
        self.logical: dict | None = None
        self.group = False
        self.children: list[_Field] = []
        self.leaf: _Leaf | None = None


class _Leaf:
    __slots__ = ("path", "type", "length", "max_def", "max_rep", "as_", "scale", "digits", "utc", "defs", "reps", "cells",
                 "starts", "index")

    def __init__(self, path: list[str], type_: int, length: int, max_def: int, max_rep: int):
        self.path = path
        self.type = type_
        self.length = length
        self.max_def = max_def
        self.max_rep = max_rep
        self.as_ = AS_PLAIN
        self.scale = 0
        self.digits = 0
        self.utc = False
        # The entries of the row group being read: levels and, where the value is present, its JSON text.
        self.defs: list[int] = []
        self.reps: list[int] = []
        self.cells: list[str | None] = []
        self.starts: list[int] = []
        self.index = 0


class _Node:
    """What a schema node becomes in JSON. Leaves under one node are numbered first .. first + count - 1."""
    __slots__ = ("kind", "key", "null_def", "rep_level", "rep_def", "first", "count", "children")

    def __init__(self, kind: int, first: int, count: int, children: list | None = None, rep_level: int = 0, rep_def: int = 0):
        self.kind = kind  # 0 value, 1 struct, 2 list, 3 map
        self.key = ""
        self.null_def = -1  # when not -1, the node is null where the first leaf's definition level is below it
        self.rep_level = rep_level
        self.rep_def = rep_def
        self.first = first
        self.count = count
        self.children = children or []


def _add(a: int, b: int) -> int:
    return LONG_MAX if a > LONG_MAX - b else a + b


# ---------------------------------------------------------------- Thrift metadata


def _int(s: dict, key: int) -> int | None:
    if key not in s:
        return None
    v = s[key]
    if isinstance(v, bool) or not isinstance(v, int):
        raise _damaged("its metadata has a field of the wrong type")
    return v


def _int32(s: dict, key: int) -> int | None:
    v = _int(s, key)
    if v is None:
        return None
    if v < INT_MIN or v > INT_MAX:
        raise _damaged("its metadata has a number out of range")
    return v


def _bool(s: dict, key: int) -> bool | None:
    if key not in s:
        return None
    v = s[key]
    if not isinstance(v, bool):
        raise _damaged("its metadata has a field of the wrong type")
    return v


def _bytes(s: dict, key: int) -> bytes | None:
    if key not in s:
        return None
    v = s[key]
    if not isinstance(v, bytes):
        raise _damaged("its metadata has a field of the wrong type")
    return v


def _list(s: dict, key: int) -> list | None:
    if key not in s:
        return None
    v = s[key]
    if not isinstance(v, list):
        raise _damaged("its metadata has a field of the wrong type")
    return v


def _struct(s: dict, key: int) -> dict | None:
    if key not in s:
        return None
    v = s[key]
    if not isinstance(v, dict):
        raise _damaged("its metadata has a field of the wrong type")
    return v


class _CompactEnd(Exception):
    pass


def _zigzag(v: int) -> int:
    return (v >> 1) ^ -(v & 1)


class _Compact:
    """Thrift's compact protocol, read without a schema: a structure is a dict from field id to value; integers are int,
    binary is bytes, lists and sets are lists, maps are a list of keys and values."""

    def __init__(self, data: bytes):
        self.data = data
        self.pos = 0

    def next(self) -> int:
        if self.pos >= len(self.data):
            raise _CompactEnd()
        b = self.data[self.pos]
        self.pos += 1
        return b

    def varint(self) -> int:
        value = 0
        for i in range(10):
            b = self.next()
            value |= (b & 0x7F) << (7 * i)
            if not b & 0x80:
                return value & 0xFFFFFFFFFFFFFFFF
        raise _damaged("a number in its metadata is too long")

    def zigzag(self) -> int:
        return _zigzag(self.varint())

    def struct(self, depth: int) -> dict:
        if depth > MAX_DEPTH:
            raise _damaged("its metadata is nested too deeply")
        fields: dict = {}
        last = 0
        while True:
            header = self.next()
            if header == 0:
                return fields
            kind, delta = header & 0x0F, header >> 4
            if delta == 0:
                ident = self.zigzag()
                if ident < -32768 or ident > 32767:
                    raise _damaged("its metadata has a field id out of range")
                last = ident
            else:
                last += delta
            fields[last] = True if kind == 1 else False if kind == 2 else self.value(kind, depth)

    def value(self, kind: int, depth: int):
        if kind == 3:
            b = self.next()
            return b - 256 if b > 127 else b
        if kind in (4, 5, 6):
            return self.zigzag()
        if kind == 7:
            if 8 > len(self.data) - self.pos:
                raise _CompactEnd()
            d = struct.unpack_from("<d", self.data, self.pos)[0]
            self.pos += 8
            return d
        if kind == 8:
            n = self.varint()
            if n > len(self.data) - self.pos:
                raise _CompactEnd()
            b = bytes(self.data[self.pos:self.pos + n])
            self.pos += n
            return b
        if kind in (9, 10):
            if depth >= MAX_DEPTH:
                raise _damaged("its metadata is nested too deeply")
            header = self.next()
            n, element = header >> 4, header & 0x0F
            if n == 15:
                n = self.varint()
            # Every element takes at least one byte, so a longer list cannot fit.
            if n > len(self.data) - self.pos:
                raise _CompactEnd()
            return [self.element(element, depth + 1) for _ in range(n)]
        if kind == 11:
            if depth >= MAX_DEPTH:
                raise _damaged("its metadata is nested too deeply")
            n = self.varint()
            items: list = []
            if n == 0:
                return items
            if n > len(self.data) - self.pos:
                raise _CompactEnd()
            types = self.next()
            for _ in range(n):
                items.append(self.element(types >> 4, depth + 1))
                items.append(self.element(types & 0x0F, depth + 1))
            return items
        if kind == 12:
            return self.struct(depth + 1)
        raise _damaged("its metadata has a value of unknown type")

    # Inside lists and maps a boolean is one byte, 1 for true.
    def element(self, kind: int, depth: int):
        return self.next() == 1 if kind in (1, 2) else self.value(kind, depth)


# ---------------------------------------------------------------- levels and values


def _bit_width(value: int) -> int:
    return value.bit_length() if value > 0 else 0


def _varint(data, p: int, end: int) -> tuple[int, int]:
    value = 0
    for i in range(10):
        if p >= end:
            raise _damaged("a number is cut short")
        b = data[p]
        p += 1
        value |= (b & 0x7F) << (7 * i)
        if not b & 0x80:
            return value & 0xFFFFFFFFFFFFFFFF, p
    raise _damaged("a number is too long")


def _unpack_bits(data, p: int, width: int, count: int) -> list[int]:
    """`count` values of `width` bits packed least significant bit first from byte p (checked by the caller)."""
    if width == 0:
        return [0] * count
    mask = (1 << width) - 1
    groups = (count + 7) // 8
    chunk = bytes(data[p:p + groups * width])
    if len(chunk) < groups * width:
        chunk += bytes(groups * width - len(chunk))
    out: list[int] = []
    shifts = [j * width for j in range(8)]
    for g in range(groups):
        v = int.from_bytes(chunk[g * width:(g + 1) * width], "little")
        out.extend([(v >> s) & mask for s in shifts])
    del out[count:]
    return out


def _hybrid(data, width: int, count: int, maximum: int) -> list[int]:
    """The RLE / bit-packed hybrid: runs of one repeated value, and groups of 8 values packed least significant bit first."""
    out: list[int] = []
    p, end = 0, len(data)
    size = (width + 7) // 8
    while len(out) < count:
        if p >= end:
            raise _damaged("levels or indices are cut short")
        header, p = _varint(data, p, end)
        if not header & 1:
            run = header >> 1
            if size > end - p:
                raise _damaged("levels or indices are cut short")
            value = int.from_bytes(data[p:p + size], "little")
            p += size
            if value > maximum:
                raise _damaged("a level or index is out of range")
            take = min(run, count - len(out))
            out.extend([value] * take)
        else:
            groups = header >> 1
            take = min(count - len(out), groups * 8)
            if take > 0 and width > 0 and p + (take * width + 7) // 8 > end:
                raise _damaged("packed values are cut short")
            values = _unpack_bits(data, p, width, take)
            if values and max(values) > maximum:
                raise _damaged("a level or index is out of range")
            out.extend(values)
            p = min(end, p + groups * width)
    return out


_ENCODINGS = ("PLAIN", "GROUP_VAR_INT", "PLAIN_DICTIONARY", "RLE", "BIT_PACKED", "DELTA_BINARY_PACKED",
              "DELTA_LENGTH_BYTE_ARRAY", "DELTA_BYTE_ARRAY", "RLE_DICTIONARY", "BYTE_STREAM_SPLIT")
_TYPES = ("BOOLEAN", "INT32", "INT64", "INT96", "FLOAT", "DOUBLE", "BYTE_ARRAY", "FIXED_LEN_BYTE_ARRAY")


def _feature(encoding: int) -> str:
    return f"the {_ENCODINGS[encoding]} encoding" if 0 <= encoding < len(_ENCODINGS) else f"an unknown encoding ({encoding})"


def _width(leaf: _Leaf) -> int:
    return {INT32: 4, FLOAT: 4, INT64: 8, DOUBLE: 8, INT96: 12}.get(leaf.type, leaf.length)


def _levels_v1(page, at: int, encoding: int, maximum: int, count: int) -> tuple[list[int], int]:
    """Version 1 pages prefix each level run with its length in 4 bytes."""
    if encoding != 3:
        raise _unsupported(f"{_feature(encoding)} for levels")
    if 4 > len(page) - at:
        raise _damaged("levels are cut short")
    length = int.from_bytes(page[at:at + 4], "little")
    if length > len(page) - at - 4:
        raise _damaged("levels are cut short")
    levels = _hybrid(page[at + 4:at + 4 + length], _bit_width(maximum), count, maximum)
    return levels, at + 4 + length


def _delta_binary(data, p: int, end: int, expected: int, is32: bool) -> tuple[list[int], int]:
    """DELTA_BINARY_PACKED: a header, the first value, then blocks of a minimum delta, one bit width per miniblock and the
    miniblocks, each packed to its full size. 32-bit values wrap around as 32-bit integers do."""
    block_size, p = _varint(data, p, end)
    miniblocks, p = _varint(data, p, end)
    total, p = _varint(data, p, end)
    first, p = _varint(data, p, end)
    first = _zigzag(first)
    if (block_size == 0 or block_size % 128 != 0 or block_size > 1 << 20 or miniblocks == 0 or block_size % miniblocks != 0
            or block_size // miniblocks % 32 != 0):
        raise _damaged("a delta-encoded block has an invalid size")
    if total != expected:
        raise _damaged("a delta-encoded run does not hold the values its page says")
    result: list[int] = []
    if expected == 0:
        return result, p
    result.append(_wrap32(first) if is32 else first)
    per_miniblock = block_size // miniblocks
    while len(result) < expected:
        min_delta, p = _varint(data, p, end)
        min_delta = _zigzag(min_delta)
        if miniblocks > end - p:
            raise _damaged("a delta-encoded block is cut short")
        widths = p
        p += miniblocks
        for m in range(miniblocks):
            if len(result) >= expected:
                break
            width = data[widths + m]
            if width > (32 if is32 else 64):
                raise _damaged("a delta-encoded miniblock is too wide")
            size = per_miniblock * width // 8
            if size > end - p:
                raise _damaged("a delta-encoded miniblock is cut short")
            take = min(per_miniblock, expected - len(result))
            previous = result[-1]
            for delta in _unpack_bits(data, p, width, take):
                value = (previous + min_delta + delta) & 0xFFFFFFFFFFFFFFFF
                value = _wrap32(value) if is32 else (value - (1 << 64) if value > LONG_MAX else value)
                result.append(value)
                previous = value
            p += size
    return result, p


def _wrap32(value: int) -> int:
    value &= 0xFFFFFFFF
    return value - (1 << 32) if value > INT_MAX else value


# ---------------------------------------------------------------- values as JSON


def _string(s: str) -> str:
    """A JSON string: quote, backslash and control characters escaped, everything else as it is."""
    return json.dumps(s, ensure_ascii=False)


def _shortest(text: str) -> str:
    """Rewrites a shortest round-trip number (any notation) the way ECMAScript's Number::toString does."""
    negative = text.startswith("-")
    if negative:
        text = text[1:]
    exponent = 0
    e = max(text.find("e"), text.find("E"))
    if e >= 0:
        exponent = int(text[e + 1:])
        text = text[:e]
    dot = text.find(".")
    whole, fraction = (text, "") if dot < 0 else (text[:dot], text[dot + 1:])
    digits = whole + fraction
    n = len(whole) + exponent
    while len(digits) > 1 and digits[0] == "0":
        digits = digits[1:]
        n -= 1
    digits = digits.rstrip("0")
    k = len(digits)
    if k <= n <= 21:
        result = digits + "0" * (n - k)
    elif 0 < n <= 21:
        result = digits[:n] + "." + digits[n:]
    elif -6 < n <= 0:
        result = "0." + "0" * -n + digits
    else:
        result = (digits if k == 1 else digits[0] + "." + digits[1:]) + "e" + ("-" if n - 1 < 0 else "+") + str(abs(n - 1))
    return "-" + result if negative else result


def _double(x: float) -> str:
    if math.isnan(x):
        return '"NaN"'
    if math.isinf(x):
        return '"Infinity"' if x > 0 else '"-Infinity"'
    if x == 0:
        return "-0" if math.copysign(1.0, x) < 0 else "0"
    return _shortest(repr(x))


def _float(x: float) -> str:
    """A 32-bit float: the shortest decimal that packs to the same bits, the closest when several have that length."""
    if math.isnan(x):
        return '"NaN"'
    if math.isinf(x):
        return '"Infinity"' if x > 0 else '"-Infinity"'
    if x == 0:
        return "-0" if math.copysign(1.0, x) < 0 else "0"
    negative = x < 0
    a = -x if negative else x
    bits = struct.pack("<f", a)
    for p in range(1, 10):
        mantissa, exp = f"{a:.{p - 1}e}".split("e")
        m, e = int(mantissa.replace(".", "")), int(exp) - p + 1
        fits = []
        for candidate in (m, m - 1, m + 1):
            if candidate <= 0:
                continue
            try:
                if struct.pack("<f", float(f"{candidate}e{e}")) == bits:
                    fits.append(candidate)
            except OverflowError:
                pass
        if fits:
            best = fits[0]
            if len(fits) > 1:
                exact = Fraction(a)
                best = min(fits, key=lambda c: abs(Fraction(c) * Fraction(10) ** e - exact))
            text = _shortest(f"{best}e{e}")
            return "-" + text if negative else text
    return _shortest(repr(a)) if not negative else "-" + _shortest(repr(a))


def _date_text(z: int) -> str:
    """Days since 1970-01-01 to a proleptic Gregorian date (Howard Hinnant's civil_from_days)."""
    z += 719468
    era = z // 146097
    doe = z - era * 146097
    yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    mp = (5 * doy + 2) // 153
    day = doy - (153 * mp + 2) // 5 + 1
    month = mp + 3 if mp < 10 else mp - 9
    year = yoe + era * 400 + (1 if month <= 2 else 0)
    return f"{year:04d}-{month:02d}-{day:02d}"


def _clock(days: int, rest: int, digits: int, utc: bool) -> str:
    per_second = 10 ** digits
    seconds = rest // per_second
    return (f"{_date_text(days)}T{seconds // 3600:02d}:{seconds // 60 % 60:02d}:{seconds % 60:02d}."
            f"{str(rest % per_second).rjust(digits, '0')}{'Z' if utc else ''}")


def _timestamp(x: int, digits: int, utc: bool) -> str:
    per_day = 86400 * 10 ** digits
    days = x // per_day
    if days < FIRST_DAY or days > LAST_DAY:
        return str(x)
    return _string(_clock(days, x - days * per_day, digits, utc))


def _time_text(x: int, digits: int) -> str:
    per_second = 10 ** digits
    if x < 0 or x >= 86400 * per_second:
        return str(x)
    seconds = x // per_second
    return _string(f"{seconds // 3600:02d}:{seconds // 60 % 60:02d}:{seconds % 60:02d}.{str(x % per_second).rjust(digits, '0')}")


def _decimal_text(unscaled: int, scale: int) -> str:
    digits = str(abs(unscaled))
    if scale > 0:
        digits = digits.rjust(scale + 1, "0")
        digits = digits[:-scale] + "." + digits[-scale:]
    return "-" + digits if unscaled < 0 else digits


def _int_json(leaf: _Leaf, x: int) -> str:
    """An INT32 or INT64 value (already signed) as JSON text."""
    a = leaf.as_
    if a == AS_PLAIN:
        return str(x)
    if a == AS_DECIMAL:
        return _string(_decimal_text(x, leaf.scale))
    if leaf.type == INT32:
        if a == AS_DATE:
            return str(x) if x < FIRST_DAY or x > LAST_DAY else _string(_date_text(x))
        if a == AS_TIME:
            return _time_text(x, leaf.digits)
        if a == AS_UNSIGNED:
            return str(x & 0xFFFFFFFF)
        return str(x)
    if a == AS_TIMESTAMP:
        return _timestamp(x, leaf.digits, leaf.utc)
    if a == AS_TIME:
        return _time_text(x, leaf.digits)
    if a == AS_UNSIGNED:
        return str(x & 0xFFFFFFFFFFFFFFFF)
    return str(x)


def _json(leaf: _Leaf, v: bytes) -> str:
    """One value, in its PLAIN little-endian bytes, as JSON text."""
    t = leaf.type
    if t == BOOLEAN:
        return "true" if v[0] != 0 else "false"
    if t == INT32:
        return _int_json(leaf, int.from_bytes(v[:4], "little", signed=True))
    if t == INT64:
        return _int_json(leaf, int.from_bytes(v[:8], "little", signed=True))
    if t == INT96:
        # Nanoseconds of the day, then the Julian day number; 2440588 is 1970-01-01.
        nanos, per_day = int.from_bytes(v[:8], "little", signed=True), 86_400_000_000_000
        days = int.from_bytes(v[8:12], "little", signed=True) - 2440588 + nanos // per_day
        rest = nanos - (nanos // per_day) * per_day
        return "null" if days < FIRST_DAY or days > LAST_DAY else _string(_clock(days, rest, 9, False))
    if t == FLOAT:
        return _float(struct.unpack("<f", v[:4])[0])
    if t == DOUBLE:
        return _double(struct.unpack("<d", v[:8])[0])
    a = leaf.as_
    if a == AS_DECIMAL:
        if len(v) > MAX_DECIMAL_BYTES:
            raise _damaged("a decimal value is wider than 32 bytes")
        return _string(_decimal_text(int.from_bytes(v, "big", signed=True) if v else 0, leaf.scale))
    if a == AS_STRING:
        return _string(bytes(v).decode("utf-8", "replace"))
    if a == AS_UUID:
        h = bytes(v).hex()
        return _string(f"{h[:8]}-{h[8:12]}-{h[12:16]}-{h[16:20]}-{h[20:]}")
    if a == AS_FLOAT16:
        return _float(struct.unpack("<e", v[:2])[0])
    return _string(base64.b64encode(bytes(v)).decode("ascii"))


def _plain(leaf: _Leaf, data, p: int, end: int, count: int) -> list[str]:
    t = leaf.type
    if t == BOOLEAN:
        if (count + 7) // 8 > end - p:
            raise _damaged("values are cut short")
        return ["true" if (data[p + i // 8] >> (i % 8)) & 1 else "false" for i in range(count)]
    if t == BYTE_ARRAY:
        out: list[str] = []
        text = leaf.as_ == AS_STRING
        for _ in range(count):
            if 4 > end - p:
                raise _damaged("values are cut short")
            length = int.from_bytes(data[p:p + 4], "little")
            if length > end - p - 4:
                raise _damaged("values are cut short")
            value = data[p + 4:p + 4 + length]
            out.append(json.dumps(bytes(value).decode("utf-8", "replace"), ensure_ascii=False) if text else _json(leaf, value))
            p += 4 + length
        return out
    width = _width(leaf)
    if width * count > end - p:
        raise _damaged("values are cut short")
    if leaf.as_ == AS_PLAIN and t in (INT32, INT64):
        return [str(x) for x in struct.unpack_from(f"<{count}{'i' if t == INT32 else 'q'}", data, p)]
    if t == DOUBLE:
        return [_double(x) for x in struct.unpack_from(f"<{count}d", data, p)]
    return [_json(leaf, data[p + i * width:p + (i + 1) * width]) for i in range(count)]


def _decode(leaf: _Leaf, encoding: int, data, p: int, end: int, count: int, dictionary: list[str] | None) -> list[str]:
    """Decodes `count` present values of one page into their JSON text."""
    if count == 0:
        return []

    def wrong() -> ParquetError:
        return _unsupported(f"{_feature(encoding)} for {_TYPES[leaf.type]} values")

    if encoding == 0:
        return _plain(leaf, data, p, end, count)
    if encoding in (2, 8):
        if dictionary is None:
            raise _damaged("a page uses a dictionary its column does not have")
        if p >= end:
            raise _damaged("dictionary indices are cut short")
        width = data[p]
        if width > 32:
            raise _damaged("dictionary indices are wider than 32 bits")
        indices = _hybrid(data[p + 1:end], width, count, INT_MAX)
        size = len(dictionary)
        if indices and max(indices) >= size:
            raise _damaged("a dictionary index is out of range")
        return [dictionary[i] for i in indices]
    if encoding == 3:
        if leaf.type != BOOLEAN:
            raise wrong()
        if 4 > end - p:
            raise _damaged("values are cut short")
        length = int.from_bytes(data[p:p + 4], "little")
        if length > end - p - 4:
            raise _damaged("values are cut short")
        bits = _hybrid(data[p + 4:p + 4 + length], 1, count, 1)
        return ["true" if b else "false" for b in bits]
    if encoding == 5:
        if leaf.type not in (INT32, INT64):
            raise wrong()
        numbers, _ = _delta_binary(data, p, end, count, leaf.type == INT32)
        return [_int_json(leaf, n) for n in numbers]
    if encoding == 6:
        if leaf.type != BYTE_ARRAY:
            raise wrong()
        lengths, p = _delta_binary(data, p, end, count, True)
        out = []
        for n in lengths:
            if n < 0 or n > end - p:
                raise _damaged("values are cut short")
            out.append(_json(leaf, data[p:p + n]))
            p += n
        return out
    if encoding == 7:
        if leaf.type not in (BYTE_ARRAY, FIXED):
            raise wrong()
        prefixes, p = _delta_binary(data, p, end, count, True)
        lengths, p = _delta_binary(data, p, end, count, True)
        previous = b""
        out = []
        for i in range(count):
            if prefixes[i] < 0 or prefixes[i] > len(previous):
                raise _damaged("a shared prefix is longer than the value before it")
            if lengths[i] < 0 or lengths[i] > end - p:
                raise _damaged("values are cut short")
            value = previous[:prefixes[i]] + bytes(data[p:p + lengths[i]])
            p += lengths[i]
            if leaf.type == FIXED and len(value) != leaf.length:
                raise _damaged("a fixed-length value has the wrong length")
            out.append(_json(leaf, value))
            previous = value
        return out
    if encoding == 9:
        if leaf.type not in (FLOAT, DOUBLE, INT32, INT64, FIXED):
            raise wrong()
        width = _width(leaf)
        if width * count > end - p:
            raise _damaged("values are cut short")
        streams = [bytes(data[p + b * count:p + (b + 1) * count]) for b in range(width)]
        return [_json(leaf, bytes(s[i] for s in streams)) for i in range(count)]
    raise _unsupported(_feature(encoding))


# ---------------------------------------------------------------- compression


def _snappy(data, output: bytearray, full: int) -> None:
    """Snappy's raw block format, after its unpacked length: literals and copies of earlier output."""
    p, n = 0, len(data)
    while p < n:
        tag = data[p]
        p += 1
        kind = tag & 3
        if kind == 0:
            length = tag >> 2
            if length >= 60:
                extra = length - 59
                if extra > n - p:
                    raise _damaged("a snappy page is cut short")
                length = int.from_bytes(data[p:p + extra], "little")
                p += extra
            length += 1
            if length > n - p or length > full - len(output):
                raise _damaged("a snappy page is broken")
            output += data[p:p + length]
            p += length
            continue
        if kind == 1:
            if p >= n:
                raise _damaged("a snappy page is cut short")
            length, offset = 4 + ((tag >> 2) & 7), ((tag >> 5) << 8) | data[p]
            p += 1
        elif kind == 2:
            if 2 > n - p:
                raise _damaged("a snappy page is cut short")
            length, offset = (tag >> 2) + 1, int.from_bytes(data[p:p + 2], "little")
            p += 2
        else:
            if 4 > n - p:
                raise _damaged("a snappy page is cut short")
            length, offset = (tag >> 2) + 1, int.from_bytes(data[p:p + 4], "little")
            p += 4
        o = len(output)
        if offset == 0 or offset > o or length > full - o:
            raise _damaged("a snappy page is broken")
        start = o - offset
        if offset >= length:
            output += output[start:start + length]
        else:
            piece = output[start:]
            whole, part = divmod(length, offset)
            output += piece * whole + piece[:part]
    if len(output) != full:
        raise _damaged("a snappy page does not unpack to the size its header says")


# Set by the checks to prove the standard-library zstd decoder whichever path the system has.
FORCE_PURE_ZSTD = False


def _decompress(codec: int, data: bytes, full: int) -> bytes:
    """The unpacked size comes from the page header; it is checked against what the packed data says before the output
    is made, so a damaged header cannot make a large buffer for nothing."""
    if full < 0:
        raise _damaged("a page has a negative size")
    if len(data) == 0 and full == 0:
        return b""
    if codec == 1:
        declared, p = _varint(data, 0, len(data))
        if declared != full:
            raise _damaged("a snappy page does not unpack to the size its header says")
        output = bytearray()
        _snappy(memoryview(data)[p:], output, full)
        return bytes(output)
    if codec == 2:
        try:
            output = bytearray()
            rest = bytes(data)
            while True:
                d = zlib.decompressobj(31)
                output += d.decompress(rest, full + 1 - len(output))
                if len(output) > full:
                    raise _damaged("a page does not unpack to the size its header says")
                if not d.eof:
                    if d.unconsumed_tail:
                        raise _damaged("a page does not unpack to the size its header says")
                    raise _damaged("a gzip page is broken")
                rest = d.unused_data
                if not rest:
                    break
            if len(output) != full:
                raise _damaged("a page does not unpack to the size its header says")
            return bytes(output)
        except zlib.error:
            raise _damaged("a gzip page is broken") from None
    try:
        return zstd.decompress(bytes(data), full, FORCE_PURE_ZSTD)
    except zstd.ZstdError as error:
        detail = str(error)
        raise _damaged(detail if detail.startswith("a page") else "a zstd page is broken or unpacks to more than its header says") from None
    except Exception:  # whatever a damaged frame makes the library or the decoder raise
        raise _damaged("a zstd page is broken or unpacks to more than its header says") from None


# ---------------------------------------------------------------- the reader


class ParquetReader:
    """Reads the rows of one Parquet file as JSON text, one list of cell texts per row."""

    def __init__(self, stream: BinaryIO, cancel: web.Cancel = None, guard: Callable[[], None] = lambda: None):
        self.stream = stream
        self.cancel = cancel
        self.guard = guard  # looks at free memory before each page
        self.columns: list[str] = []
        self.truncated = False
        self.file_length = 0
        self.footer_start = 0
        self.unpacked = 0
        self.values = 0

    def _read_at(self, offset: int, count: int) -> bytes:
        self.stream.seek(offset)
        data = self.stream.read(count)
        if len(data) != count:
            raise _damaged("it is cut short")
        return data

    # ------------------------------------------------------------ file and footer

    def read(self, max_rows: int, row: Callable[[list[str]], None]) -> None:
        self.stream.seek(0, 2)
        self.file_length = self.stream.tell()
        if self.file_length < 12:
            raise ParquetError(ParquetError.NOT_PARQUET)
        head, tail = self._read_at(0, 4), self._read_at(self.file_length - 8, 8)
        if tail[4:] == b"PARE":
            raise _unsupported("encryption")
        if head != b"PAR1" or tail[4:] != b"PAR1":
            raise ParquetError(ParquetError.NOT_PARQUET)
        footer_length = int.from_bytes(tail[:4], "little")
        if footer_length > self.file_length - 12:
            raise _damaged("its footer is longer than the file")
        if footer_length > MAX_FOOTER_BYTES:
            raise _unsupported("a footer over 64 MiB")
        self.footer_start = self.file_length - 8 - footer_length
        footer = self._read_at(self.footer_start, footer_length)
        try:
            meta = _Compact(footer).struct(0)
        except _CompactEnd:
            raise _damaged("its footer is cut short") from None
        if 8 in meta:
            raise _unsupported("encryption")

        # The schema is a tree written depth first; its leaves are the columns of every row group, in order.
        elements = _list(meta, 2)
        if not elements:
            raise _damaged("it has no schema")
        leaves: list[_Leaf] = []
        index = [0]
        root = self._element(elements, index, 0, 0, 0, [], leaves)
        if index[0] != len(elements):
            raise _damaged("its schema has elements outside the tree")
        if not root.group:
            raise _damaged("its schema has no columns")
        if len(root.children) > MAX_COLUMNS:
            raise ParquetError(ParquetError.COLUMNS)
        top: list[_Node] = []
        names: set[str] = set()
        for child in root.children:
            if child.name in names:
                raise _damaged(f"two columns are named {child.name}")
            names.add(child.name)
            top.append(_value(child))
        self.columns = [c.name for c in root.children]

        groups = _list(meta, 4) or []
        total, read = 0, 0
        for item in groups:
            if not isinstance(item, dict):
                raise _damaged("a row group is not a structure")
            count = _int(item, 3)
            if count is None:
                raise _damaged("a row group has no row count")
            if count < 0:
                raise _damaged("a row group has a negative row count")
            total = _add(total, count)
        for group in groups:
            count = _int(group, 3)
            chunks = _list(group, 1)
            if chunks is None:
                raise _damaged("a row group has no columns")
            if len(chunks) != len(leaves):
                raise _damaged("a row group does not match the schema")
            if count == 0:
                continue
            if read >= max_rows:
                break
            metas: list[dict] = []
            group_bytes = group_values = 0
            for c, leaf in enumerate(leaves):
                chunk = chunks[c]
                if not isinstance(chunk, dict):
                    raise _damaged("a column is not a structure")
                if 8 in chunk or 9 in chunk:
                    raise _unsupported("encryption")
                if 1 in chunk:
                    raise _unsupported("columns kept in another file")
                cm = _struct(chunk, 3)
                if cm is None:
                    raise _damaged("a column has no metadata")
                path = _list(cm, 3)
                if path is None:
                    raise _damaged("a column has no path")
                if len(path) != len(leaf.path) or any(not isinstance(p, bytes) or p.decode("utf-8", "replace") != leaf.path[i]
                                                      for i, p in enumerate(path)):
                    raise _damaged("a column does not match the schema")
                if _int(cm, 1) != leaf.type:
                    raise _damaged("a column's type does not match the schema")
                group_bytes = _add(group_bytes, max(0, _int(cm, 6) or 0))
                group_values = _add(group_values, max(0, _int(cm, 5) or 0))
                metas.append(cm)
            # A later row group that would pass a limit is left out, and the table is marked as cut short.
            if read > 0 and (_add(self.unpacked, group_bytes) > MAX_UNPACKED_BYTES or _add(self.values, group_values) > MAX_VALUES):
                break
            need = min(count, max_rows - read)
            for c, leaf in enumerate(leaves):
                self._chunk(leaf, metas[c], need)
            frm, to = [0] * len(leaves), [0] * len(leaves)
            for r in range(need):
                if (r & 1023) == 0:
                    web.stop_if(self.cancel)
                for c, leaf in enumerate(leaves):
                    frm[c], to[c] = leaf.starts[r], leaf.starts[r + 1]
                cells = []
                for node in top:
                    out: list[str] = []
                    _write(out, node, leaves, frm, to)
                    cells.append("".join(out))
                row(cells)
            read += need
            for leaf in leaves:
                leaf.defs, leaf.reps, leaf.cells, leaf.starts = [], [], [], []
        self.truncated = total > read

    # ------------------------------------------------------------ schema

    def _element(self, elements: list, index: list[int], depth: int, parent_def: int, parent_rep: int, parent_path: list[str],
                 leaves: list[_Leaf]) -> _Field:
        if index[0] >= len(elements):
            raise _damaged("its schema is cut short")
        if depth > MAX_DEPTH:
            raise _unsupported("columns nested more than 32 deep")
        e = elements[index[0]]
        index[0] += 1
        if not isinstance(e, dict):
            raise _damaged("a schema element is not a structure")
        f = _Field()
        name = _bytes(e, 4)
        if name is None:
            raise _damaged("a schema element has no name")
        f.name = name.decode("utf-8", "replace")
        repetition = None if depth == 0 else _int32(e, 3)
        f.repetition = REQUIRED if repetition is None else repetition
        t, length, converted, scale = _int32(e, 1), _int32(e, 2), _int32(e, 6), _int32(e, 7)
        f.type = -1 if t is None else t
        f.length = length or 0
        f.converted = -1 if converted is None else converted
        f.scale = scale or 0
        f.logical = _struct(e, 10)
        if f.repetition < REQUIRED or f.repetition > REPEATED:
            raise _damaged("a schema element has an unknown repetition")
        f.definition = parent_def + (0 if f.repetition == REQUIRED else 1)
        f.repetition_level = parent_rep + (1 if f.repetition == REPEATED else 0)
        path = [] if depth == 0 else parent_path + [f.name]
        children = _int32(e, 5)
        if children is not None or depth == 0:
            f.group = True
            if children is None or children <= 0:
                raise _damaged("a group in its schema has no fields")
            for _ in range(children):
                f.children.append(self._element(elements, index, depth + 1, f.definition, f.repetition_level, path, leaves))
            return f
        if f.type < BOOLEAN or f.type > FIXED:
            raise _damaged("a column has an unknown type")
        if f.type == FIXED and f.length <= 0:
            raise _damaged("a fixed-length column has no length")
        leaf = _Leaf(path, f.type, f.length, f.definition, f.repetition_level)
        _annotate(f, leaf)
        leaf.index = len(leaves)
        f.leaf = leaf
        leaves.append(leaf)
        return f

    # ------------------------------------------------------------ column chunks and pages

    def _chunk(self, leaf: _Leaf, meta: dict, need: int) -> None:
        """Reads the pages of one column chunk until it holds `need` whole rows, then notes where each row starts."""
        codec = _int32(meta, 4) or 0
        if codec not in (0, 1, 2, 6):
            raise _unsupported({3: "LZO compression", 4: "Brotli compression", 5: "LZ4 compression", 7: "LZ4 compression"}
                               .get(codec, f"compression codec {codec}"))
        start = _int(meta, 9)
        if start is None:
            raise _damaged("a column has no data offset")
        dictionary_at = _int(meta, 11)
        if dictionary_at is not None and 0 < dictionary_at < start:
            start = dictionary_at
        size = _int(meta, 7)
        if size is None:
            raise _damaged("a column has no size")
        if start < 4 or size < 0 or start > self.footer_start or size > self.footer_start - start:
            raise _damaged("a column lies outside the file")
        pos, end = start, start + size
        dictionary: list[str] | None = None
        rows = 0
        while pos < end and (rows < need or (leaf.max_rep > 0 and rows == need)):
            web.stop_if(self.cancel)
            self.guard()
            header, header_length = self._page_header(pos, end)
            pos += header_length
            kind = _int32(header, 1)
            if kind is None:
                raise _damaged("a page has no type")
            full, packed = _int32(header, 2), _int32(header, 3)
            if full is None or packed is None:
                raise _damaged("a page has no size")
            if full < 0 or packed < 0 or packed > end - pos:
                raise _damaged("a page is larger than its column")
            body = pos
            pos += packed
            if kind == 1:
                continue  # index pages are not needed
            if kind == 2:
                if dictionary is not None or leaf.defs:
                    raise _damaged("a dictionary page is out of place")
                dh = _struct(header, 7)
                if dh is None:
                    raise _damaged("a dictionary page has no header")
                n = _int32(dh, 1)
                if n is None:
                    raise _damaged("a dictionary page has no count")
                encoding = _int32(dh, 2) or 0
                if encoding not in (0, 2):
                    raise _unsupported(f"{_feature(encoding)} for dictionary pages")
                if n < 0:
                    raise _damaged("a dictionary page has a negative count")
                self._count(n)
                data = self._unpack(codec, body, packed, full)
                dictionary = _plain(leaf, data, 0, len(data), n) if n else []
                continue
            if kind not in (0, 3):
                raise _damaged(f"a page has unknown type {kind}")
            if kind == 0:
                dh = _struct(header, 5)
                if dh is None:
                    raise _damaged("a data page has no header")
                count = _int32(dh, 1)
                if count is None:
                    raise _damaged("a data page has no count")
                value_encoding = _int32(dh, 2)
                if value_encoding is None:
                    raise _damaged("a data page has no encoding")
                if count < 0:
                    raise _damaged("a data page has a negative count")
                self._count(count)
                values = self._unpack(codec, body, packed, full)
                at = 0
                rep = def_ = None
                if leaf.max_rep > 0:
                    level = _int32(dh, 4)
                    rep, at = _levels_v1(values, at, 3 if level is None else level, leaf.max_rep, count)
                if leaf.max_def > 0:
                    level = _int32(dh, 3)
                    def_, at = _levels_v1(values, at, 3 if level is None else level, leaf.max_def, count)
            else:
                dh = _struct(header, 8)
                if dh is None:
                    raise _damaged("a data page has no header")
                count = _int32(dh, 1)
                if count is None:
                    raise _damaged("a data page has no count")
                value_encoding = _int32(dh, 4)
                if value_encoding is None:
                    raise _damaged("a data page has no encoding")
                def_length, rep_length = _int32(dh, 5) or 0, _int32(dh, 6) or 0
                compressed = _bool(dh, 7)
                compressed = True if compressed is None else compressed
                if (count < 0 or def_length < 0 or rep_length < 0 or def_length + rep_length > packed
                        or def_length + rep_length > full):
                    raise _damaged("a page's levels do not fit in it")
                self._count(count)
                self._budget(full)
                raw = self._read_at(body, packed)
                rep = def_ = None
                if leaf.max_rep > 0:
                    rep = _hybrid(raw[:rep_length], _bit_width(leaf.max_rep), count, leaf.max_rep)
                if leaf.max_def > 0:
                    def_ = _hybrid(raw[rep_length:rep_length + def_length], _bit_width(leaf.max_def), count, leaf.max_def)
                levels = rep_length + def_length
                if compressed and codec != 0:
                    values = _decompress(codec, raw[levels:], full - levels)
                elif packed == full:
                    values = raw[levels:]
                else:
                    raise _damaged("a page is not the size its header says")
                at = 0
            if rep is None:
                rep = [0] * count
            if def_ is None:
                def_ = [0] * count
            top = leaf.max_def
            present = def_.count(top)
            cells = _decode(leaf, value_encoding, values, at, len(values), present, dictionary)
            if not leaf.defs and count and rep[0] != 0:
                raise _damaged("a column does not start at a row")
            rows += rep.count(0)
            leaf.reps.extend(rep)
            leaf.defs.extend(def_)
            if present == count:
                leaf.cells.extend(cells)
            else:
                it = iter(cells)
                leaf.cells.extend([next(it) if d == top else None for d in def_])
        if rows < need:
            raise _damaged("a column has fewer rows than its row group")
        # Note where each of the first `need` rows starts; the entries after them are not needed.
        reps = leaf.reps
        if leaf.max_rep == 0:
            leaf.starts = list(range(need + 1))
            return
        starts = []
        cut = len(reps)
        for i, r in enumerate(reps):
            if r != 0:
                continue
            if len(starts) == need:
                cut = i
                break
            starts.append(i)
        starts.append(cut)
        leaf.starts = starts

    def _count(self, n: int) -> None:
        if n > MAX_VALUES - self.values:
            raise ParquetError(ParquetError.VALUES)
        self.values += n

    def _budget(self, size: int) -> None:
        if size > MAX_UNPACKED_BYTES - self.unpacked:
            raise ParquetError(ParquetError.UNPACKED)
        self.unpacked += size

    def _page_header(self, pos: int, end: int) -> tuple[dict, int]:
        """A page header's length is only known once it is parsed, so it is parsed from a window that grows until it fits."""
        window = min(end - pos, 1 << 16)
        while True:
            data = self._read_at(pos, window)
            try:
                reader = _Compact(data)
                header = reader.struct(0)
                return header, reader.pos
            except _CompactEnd:
                if window >= end - pos:
                    raise _damaged("a page header is cut short") from None
                if window >= MAX_HEADER_BYTES:
                    raise _unsupported("a page header over 16 MiB") from None
                window = min(end - pos, MAX_HEADER_BYTES, window * 4)

    def _unpack(self, codec: int, at: int, packed: int, full: int) -> bytes:
        self._budget(full)
        raw = self._read_at(at, packed)
        if codec == 0:
            if packed != full:
                raise _damaged("a page is not the size its header says")
            return raw
        return _decompress(codec, raw, full)


# ---------------------------------------------------------------- schema to JSON shape


def _annotate(f: _Field, leaf: _Leaf) -> None:
    """The logical type, when there is one, says what the values mean; otherwise the older converted type does."""
    t = f.type
    logical = f.logical
    if logical is not None:
        if 1 in logical or 4 in logical or 12 in logical:
            if t == BYTE_ARRAY:
                leaf.as_ = AS_STRING
        elif (dec := _struct(logical, 5)) is not None:
            _decimal(leaf, t, _int32(dec, 1) or 0)
        elif 6 in logical:
            if t == INT32:
                leaf.as_ = AS_DATE
        elif (time := _struct(logical, 7)) is not None:
            d = _unit(time)
            if (d == 3 and t == INT32) or (d >= 6 and t == INT64):
                leaf.as_, leaf.digits = AS_TIME, d
        elif (stamp := _struct(logical, 8)) is not None:
            d = _unit(stamp)
            if d > 0 and t == INT64:
                leaf.as_, leaf.digits, leaf.utc = AS_TIMESTAMP, d, bool(_bool(stamp, 1))
        elif (integer := _struct(logical, 10)) is not None:
            if _bool(integer, 2) is False and t in (INT32, INT64):
                leaf.as_ = AS_UNSIGNED
        elif 14 in logical:
            if t == FIXED and f.length == 16:
                leaf.as_ = AS_UUID
        elif 15 in logical:
            if t == FIXED and f.length == 2:
                leaf.as_ = AS_FLOAT16
        return
    c = f.converted
    if c in (0, 4, 19):
        if t == BYTE_ARRAY:
            leaf.as_ = AS_STRING
    elif c == 5:
        _decimal(leaf, t, f.scale)
    elif c == 6:
        if t == INT32:
            leaf.as_ = AS_DATE
    elif c == 7:
        if t == INT32:
            leaf.as_, leaf.digits = AS_TIME, 3
    elif c == 8:
        if t == INT64:
            leaf.as_, leaf.digits = AS_TIME, 6
    elif c in (9, 10):
        if t == INT64:
            leaf.as_, leaf.digits, leaf.utc = AS_TIMESTAMP, 3 if c == 9 else 6, True
    elif c in (11, 12, 13, 14):
        if t in (INT32, INT64):
            leaf.as_ = AS_UNSIGNED


def _decimal(leaf: _Leaf, t: int, scale: int) -> None:
    if t in (INT32, INT64, BYTE_ARRAY, FIXED) and 0 <= scale <= 1000:
        leaf.as_, leaf.scale = AS_DECIMAL, scale


def _unit(time: dict) -> int:
    unit = _struct(time, 2)
    if unit is None:
        return 0
    return 3 if 1 in unit else 6 if 2 in unit else 9 if 3 in unit else 0


def _is_list(f: _Field) -> bool:
    return 3 in f.logical if f.logical is not None else f.converted == 3


def _is_map(f: _Field) -> bool:
    return 2 in f.logical if f.logical is not None else f.converted in (1, 2)


def _value(f: _Field) -> _Node:
    """A field as it appears in its parent: a repeated field is a list of its values, which are never null."""
    if f.repetition == REPEATED:
        element = _inner(f)
        node = _Node(2, element.first, element.count, [element], f.repetition_level, f.definition)
        node.key = _string(f.name)
        return node
    node = _inner(f)
    node.key = _string(f.name)
    node.null_def = f.definition if f.repetition == OPTIONAL else -1
    return node


def _inner(f: _Field) -> _Node:
    """What a field holds, leaving aside whether it is optional or repeated."""
    if not f.group:
        return _Node(0, f.leaf.index, 1)
    if _is_list(f) and len(f.children) == 1 and f.children[0].repetition == REPEATED:
        r = f.children[0]
        # Older writers put the element itself in the repeated field (two-level lists); the rules are parquet-format's.
        two_level = not r.group or len(r.children) > 1 or r.name == "array" or r.name == f.name + "_tuple"
        element = _inner(r) if two_level else _value(r.children[0])
        return _Node(2, element.first, element.count, [element], r.repetition_level, r.definition)
    if (_is_map(f) and len(f.children) == 1 and f.children[0].repetition == REPEATED and f.children[0].group
            and len(f.children[0].children) == 2):
        kv = f.children[0]
        key, value = _value(kv.children[0]), _value(kv.children[1])
        return _Node(3, key.first, key.count + value.count, [key, value], kv.repetition_level, kv.definition)
    fields = [_value(c) for c in f.children]
    return _Node(1, fields[0].first, sum(c.count for c in fields), fields)


def _write(out: list[str], node: _Node, leaves: list[_Leaf], frm: list[int], to: list[int]) -> None:
    """Writes the value of one node for the entries frm[c] .. to[c] - 1 of each leaf c beneath it."""
    first = leaves[node.first]
    at = frm[node.first]
    if at >= to[node.first]:
        raise _damaged("its nested columns do not agree")
    d = first.defs[at]
    if node.null_def >= 0 and d < node.null_def:
        out.append("null")
        return
    if node.kind == 0:
        cell = first.cells[at]
        out.append("null" if cell is None else cell)
        return
    if node.kind == 1:
        out.append("{")
        for i, child in enumerate(node.children):
            if i > 0:
                out.append(",")
            out.append(child.key)
            out.append(":")
            _write(out, child, leaves, frm, to)
        out.append("}")
        return
    if d < node.rep_def:
        out.append("[]")
        return
    out.append("[")
    lo, hi = node.first, node.first + node.count
    cursor, sub_from, sub_to = list(frm), list(frm), list(to)
    first_element = True
    while cursor[lo] < to[lo]:
        # An element runs until the next entry repeated at this list's level.
        for c in range(lo, hi):
            if cursor[c] >= to[c]:
                raise _damaged("its nested columns do not agree")
            reps, limit, level = leaves[c].reps, to[c], node.rep_level
            e = cursor[c] + 1
            while e < limit and reps[e] > level:
                e += 1
            sub_from[c], sub_to[c] = cursor[c], e
        if not first_element:
            out.append(",")
        first_element = False
        if node.kind == 2:
            _write(out, node.children[0], leaves, sub_from, sub_to)
        else:
            out.append('{"key":')
            _write(out, node.children[0], leaves, sub_from, sub_to)
            out.append(',"value":')
            _write(out, node.children[1], leaves, sub_from, sub_to)
            out.append("}")
        for c in range(lo, hi):
            cursor[c] = sub_to[c]
    for c in range(lo, hi):
        if cursor[c] != to[c]:
            raise _damaged("its nested columns do not agree")
    out.append("]")

