"""Writes the Parquet inputs for the golden source cases into shared/tools/FixtureGen/parquet, each with its pyarrow sidecar.

The inputs are written with pyarrow, as Hugging Face and Kaggle files usually are, and cover what AI Gym's own reader
supports (shared/CONTRACTS.md, "Reading Parquet"): data page v1 and v2, dictionary and plain pages, RLE booleans,
the delta and byte-stream-split encodings, every physical type and the logical types, nested lists, maps and structs
with nulls at every level, legacy two-level lists, several row groups and pages, and the snappy, gzip, zstd and
uncompressed codecs. One file (legacy-lists) is written by hand, as older writers did, since pyarrow cannot.

Beside each input, <name>.pyarrow.jsonl holds what pyarrow reads from it, turned into JSON by the contract's rules:
a header line {"columns","rows","sha256"} (sha256: upper-case hex of the row lines joined with "\\n"), then one line
per row, a JSON array of its cells. The Windows checks compare AI Gym's reader with these, so the reader is proven
against pyarrow, and FixtureGen makes every input a golden case that macOS and Linux must reproduce.

The files are committed; run this only to change them (pyarrow 25 and numpy):

    python shared/tools/make_parquet_inputs.py
"""
from __future__ import annotations

import base64
import datetime
import decimal
import hashlib
import json
import math
import struct
from pathlib import Path

import numpy as np
import pyarrow as pa
import pyarrow.parquet as pq

OUT = Path(__file__).resolve().parent / "FixtureGen" / "parquet"


def main() -> None:
    OUT.mkdir(parents=True, exist_ok=True)
    for old in list(OUT.glob("*.parquet")) + list(OUT.glob("*.pyarrow.jsonl")):
        old.unlink()

    # Chat rows as Hugging Face stores them: a list of role/content structs, two row groups, snappy, dictionary pages.
    message = pa.struct([("role", pa.string()), ("content", pa.string())])
    chats = pa.table({
        "prompt_id": [f"p{i}" for i in range(6)],
        "messages": [
            [{"role": "user", "content": f"Question {i}: café \U0001F642?"}, {"role": "assistant", "content": f"Answer {i}"}]
            for i in range(6)
        ],
        "category": ["Chat", "Brainstorm", "Chat", "Chat", "Brainstorm", "Coding"],
    }, schema=pa.schema([("prompt_id", pa.string()), ("messages", pa.list_(message)), ("category", pa.string())]))
    pq.write_table(chats, OUT / "chat-snappy.parquet", compression="snappy", use_dictionary=True, row_group_size=4, data_page_version="1.0")

    # Prompt and response columns with nulls and other types, zstd, data page v2.
    pairs = pa.table({
        "question": ["How do I reset?", None, "Where is my order?", "Can I pay later?"],
        "answer": ["Hold the button.", "No question here", "It ships today.", "Yes, within 30 days."],
        "ticket": pa.array([101, 102, None, 104], pa.int64()),
        "score": pa.array([4.5, None, 3.0, 5.0], pa.float64()),
    })
    pq.write_table(pairs, OUT / "pairs-zstd.parquet", compression="zstd", use_dictionary=True, data_page_version="2.0")

    # Plain pages, gzip, a small int and a nested struct.
    alpaca = pa.table({
        "instruction": ["Translate to French", "Name a colour", "Translate to French"],
        "input": ["cheese", "", "bread"],
        "output": ["fromage", "Blue", "pain"],
        "meta": [{"lang": "fr", "level": 1}, {"lang": "en", "level": 2}, {"lang": "fr", "level": 1}],
        "votes": pa.array([3, 0, 7], pa.int32()),
        "checked": pa.array([True, None, False], pa.bool_()),
    })
    pq.write_table(alpaca, OUT / "alpaca-gzip.parquet", compression="gzip", use_dictionary=False, data_page_version="1.0")

    # Uncompressed, one row per turn with timestamps.
    base = datetime.datetime(2025, 7, 1, 9, 14, 2)
    turns = pa.table({
        "ticket_id": ["T-1", "T-1", "T-2", "T-2"],
        "sent_at": pa.array([base + datetime.timedelta(minutes=m) for m in (0, 2, 10, 12)], pa.timestamp("ms")),
        "speaker": ["customer", "agent", "customer", "agent"],
        "text": ["My router drops", "Which lights are on?", "Charged twice", "Refunded"],
    })
    pq.write_table(turns, OUT / "turns-none.parquet", compression="none", use_dictionary=True, data_page_version="1.0")

    # True/false columns in version 2 data pages, which pyarrow writes RLE encoded: many small pages, three row groups.
    n = 3000
    bools = pa.table({
        "prompt": [f"Is {i} even?" for i in range(n)],
        "response": ["Yes" if i % 2 == 0 else "No" for i in range(n)],
        "even": pa.array([i % 2 == 0 for i in range(n)], pa.bool_()),
        "flagged": pa.array([None if i % 7 == 0 else (i % 3 == 0) for i in range(n)], pa.bool_()),
        "constant": pa.array([True] * n, pa.bool_()),
    })
    pq.write_table(bools, OUT / "bools-v2-snappy.parquet", compression="snappy", data_page_version="2.0", row_group_size=1200, data_page_size=200, write_batch_size=50)
    pq.write_table(bools.slice(0, 300), OUT / "bools-v1-none.parquet", compression="none", data_page_version="1.0", use_dictionary=False, data_page_size=40, write_batch_size=16)

    # Every physical and logical type, with nulls, written plain and gzip in v1 pages, then dictionary and zstd in v2.
    scalars = scalar_table()
    pq.write_table(scalars, OUT / "scalars-plain-gzip.parquet", compression="gzip", use_dictionary=False, data_page_version="1.0")
    pq.write_table(scalars, OUT / "scalars-dict-zstd.parquet", compression="zstd", use_dictionary=True, data_page_version="2.0", store_decimal_as_integer=True)

    # INT96 timestamps, as older Spark and Hive files have.
    int96 = pa.table({
        "event": ["launch", "before 1970", "missing", "nanos"],
        "at": pa.array([1_751_361_242_123_456_789, -86_400_000_000_001, None, 7], pa.timestamp("ns")),
    })
    pq.write_table(int96, OUT / "int96-snappy.parquet", compression="snappy", use_deprecated_int96_timestamps=True)

    # Delta and byte-stream-split encodings, several pages, with nulls, in v1 and v2 pages.
    deltas = delta_table(700)
    encodings = {
        "small": "DELTA_BINARY_PACKED", "big": "DELTA_BINARY_PACKED", "lengths": "DELTA_LENGTH_BYTE_ARRAY",
        "prefixed": "DELTA_BYTE_ARRAY", "codes": "DELTA_BYTE_ARRAY", "ratio": "BYTE_STREAM_SPLIT", "weight": "BYTE_STREAM_SPLIT",
        "count": "BYTE_STREAM_SPLIT", "stamp": "BYTE_STREAM_SPLIT", "tag": "BYTE_STREAM_SPLIT",
    }
    pq.write_table(deltas, OUT / "delta-v1-snappy.parquet", compression="snappy", use_dictionary=False, column_encoding=encodings, data_page_version="1.0", data_page_size=1024, row_group_size=300)
    pq.write_table(deltas, OUT / "delta-v2-none.parquet", compression="none", use_dictionary=False, column_encoding=encodings, data_page_version="2.0", data_page_size=1024)

    # Lists, maps and structs, nested, with nulls and empties at every level.
    nested = nested_table(210)
    pq.write_table(nested, OUT / "nested-v2-gzip.parquet", compression="gzip", data_page_version="2.0", row_group_size=70, data_page_size=512, write_batch_size=20)
    pq.write_table(nested, OUT / "nested-v1-zstd.parquet", compression="zstd", data_page_version="1.0", use_dictionary=False, row_group_size=100, data_page_size=300, write_batch_size=20)

    # Two-level lists and older converted types, as Hive, Impala and old parquet-mr wrote them.
    (OUT / "legacy-lists.parquet").write_bytes(legacy_lists())

    for path in sorted(OUT.glob("*.parquet")):
        write_sidecar(path)
        meta = pq.ParquetFile(path).metadata
        encodings_seen = sorted({e for g in range(meta.num_row_groups) for c in range(meta.num_columns) for e in meta.row_group(g).column(c).encodings})
        print(path.name, path.stat().st_size, "bytes,", meta.num_rows, "rows,", meta.num_row_groups, "row groups,", ", ".join(encodings_seen))


def scalar_table() -> pa.Table:
    epoch = datetime.datetime(1970, 1, 1)
    text = ['plain', 'quote " backslash \\ slash /', "tab\tnew\nline\rcr \x01\x1f\x7f", "café 🙂   日本", "", None]
    rows = len(text)
    def col(values, kind):
        return pa.array(values, kind)
    columns = {
        "text": col(text, pa.string()),
        "large_text": col(list(reversed(text)), pa.large_string()),
        "i8": col([-128, 127, 0, None, 5, -1], pa.int8()),
        "i16": col([-32768, 32767, 0, None, 5, -1], pa.int16()),
        "i32": col([-2147483648, 2147483647, 0, None, 5, -1], pa.int32()),
        "i64": col([-9223372036854775808, 9223372036854775807, 0, None, 9007199254740993, -1], pa.int64()),
        "u8": col([0, 255, 1, None, 128, 7], pa.uint8()),
        "u16": col([0, 65535, 1, None, 32768, 7], pa.uint16()),
        "u32": col([0, 4294967295, 1, None, 2147483648, 7], pa.uint32()),
        "u64": col([0, 18446744073709551615, 1, None, 9223372036854775808, 7], pa.uint64()),
        "f32": col([0.1, -0.0, float("nan"), None, float("inf"), 3.4028234663852886e38], pa.float32()),
        "f32b": col([1e-7, 1.5e-45, -float("inf"), 16777216.0, 123456.7890625, 1e21], pa.float32()),
        "f64": col([0.1, -0.0, float("nan"), None, 1e21, 1e-7], pa.float64()),
        "f64b": col([123456789012345678901.0, 1e-6, 5e-324, 1.7976931348623157e308, -2.5, 100.0], pa.float64()),
        "f16": col([np.float16(0.1), np.float16(-2.5), None, np.float16(65504), np.float16(0), np.float16(1e-7)], pa.float16()),
        "flag": col([True, False, None, True, True, False], pa.bool_()),
        "day": col([0, -1, -719162, 2932896, None, 3000000], pa.date32()),
        "clock_ms": col([0, 86399999, 45296789, None, 1, 7], pa.time32("ms")),
        "clock_us": col([0, 86399999999, 45296789012, None, 1, 7], pa.time64("us")),
        "clock_ns": col([0, 86399999999999, 45296789012345, None, 1, 7], pa.time64("ns")),
        "at_ms": col([0, -1, 1751361242123, None, 253402300799999, 300000000000000], pa.timestamp("ms")),
        "at_us": col([0, -1, 1751361242123456, None, -62135596800000000, 7], pa.timestamp("us", tz="UTC")),
        "at_ns": col([0, -1, 1751361242123456789, None, 5, 7], pa.timestamp("ns", tz="Europe/Paris")),
        "price": col([decimal.Decimal("1.50"), decimal.Decimal("-0.05"), decimal.Decimal("999.99"), None, decimal.Decimal("0.00"), decimal.Decimal("-999.99")], pa.decimal128(5, 2)),
        "amount": col([decimal.Decimal("123456789012.345678"), decimal.Decimal("-1.000001"), decimal.Decimal("0"), None, decimal.Decimal("1"), decimal.Decimal("-0.000001")], pa.decimal128(18, 6)),
        "big": col([decimal.Decimal("12345678901234567890123456.789012345678"), decimal.Decimal("-1E-12"), decimal.Decimal("0"), None, decimal.Decimal("99999999999999999999999999.999999999999"), decimal.Decimal("-0.5")], pa.decimal128(38, 12)),
        "huge": col([decimal.Decimal("1" * 46 + ".1234"), decimal.Decimal("-12345.6789"), None, decimal.Decimal("0"), decimal.Decimal("1"), decimal.Decimal("-" + "9" * 46 + ".9999")], pa.decimal256(50, 4)),
        "blob": col([b"", b"\x00\xff\x10", b"hello", None, bytes(range(40)), b"\xc3\x28"], pa.binary()),
        "large_blob": col([b"x", None, b"", b"\x01\x02", b"yz", b"\xff"], pa.large_binary()),
        "code": col([b"abc", b"\x00\x00\x00", None, b"xyz", b"\xff\xfe\xfd", b"abc"], pa.binary(3)),
        "id": pa.ExtensionArray.from_storage(pa.uuid(), col([bytes(range(16)), bytes([255] * 16), None, bytes(16), bytes(range(16, 32)), bytes(range(16))], pa.binary(16))),
        "doc": pa.ExtensionArray.from_storage(pa.json_(), col(['{"a": 1}', "[1,2]", None, '"x"', "null", '{"b": "\\u00e9"}'], pa.string())),
        "nothing": pa.nulls(rows),
    }
    del epoch
    return pa.table(columns)


def delta_table(n: int) -> pa.Table:
    words = ["alpha", "alphabet", "alphanumeric", "beta", "betamax", "", "gamma", "gamma ray", "café", "caféine"]
    return pa.table({
        "small": pa.array([None if i % 11 == 5 else (i * 7919) % 1000 - 500 for i in range(n)], pa.int32()),
        "big": pa.array([[-9223372036854775808, 9223372036854775807, 0, -1, 1 << 40, None][i % 6] if i % 3 == 0 else i * 1_000_003 - (1 << 33) for i in range(n)], pa.int64()),
        "lengths": pa.array([None if i % 13 == 0 else "x" * (i % 37) + str(i) for i in range(n)], pa.string()),
        "prefixed": pa.array([None if i % 17 == 3 else words[i % len(words)] + str(i // 10) for i in range(n)], pa.string()),
        "codes": pa.array([None if i % 19 == 2 else f"{i % 100:04d}".encode() for i in range(n)], pa.binary(4)),
        "ratio": pa.array([None if i % 23 == 1 else (i / 7.0 if i % 5 else -i / 3.0) for i in range(n)], pa.float32()),
        "weight": pa.array([None if i % 29 == 4 else (i * 0.1 if i % 4 else -1e300 / (i + 1)) for i in range(n)], pa.float64()),
        "count": pa.array([None if i % 31 == 6 else i * 65537 - 1_000_000 for i in range(n)], pa.int32()),
        "stamp": pa.array([None if i % 37 == 8 else 1_700_000_000_000 + i * 86_400_000 for i in range(n)], pa.timestamp("ms", tz="UTC")),
        "tag": pa.array([None if i % 41 == 9 else bytes([i % 256, (i * 7) % 256]) for i in range(n)], pa.binary(2)),
    })


def nested_table(n: int) -> pa.Table:
    def pick(i, options):
        return options[i % len(options)]
    ints = [[1, 2], None, [], [None, 3], [4], [5, None, 6, 7]]
    strings = [[["a"], []], None, [None, ["b", None]], [], [["c", "d"], ["e"]], [[]], [None]]
    structs = [
        {"a": 1, "b": {"c": "x", "d": [1.5, None]}}, None, {"a": None, "b": None}, {"a": 2, "b": {"c": None, "d": None}},
        {"a": 3, "b": {"c": "y", "d": []}},
    ]
    maps = [[("k1", 1), ("k2", None)], None, [], [("only", 3)], [("k1", 5), ("k1", 6)]]
    turns = [
        [{"role": "user", "content": "Hi"}, {"role": "assistant", "content": "Hello"}], None, [], [None, {"role": "user", "content": None}],
        [{"role": "system", "content": "Be brief."}, {"role": "user", "content": "Ping"}, {"role": "assistant", "content": "Pong"}],
    ]
    required = [[1], [], [2, 3], [4, 5, 6]]
    deep = [[[[1]]], None, [[None, [2, 3]]], [[[]]], [], [None]]
    keyed = [[(1, ["a", None]), (2, None)], None, [(3, [])], []]
    struct_type = pa.struct([("a", pa.int32()), ("b", pa.struct([("c", pa.string()), ("d", pa.list_(pa.float64()))]))])
    schema = pa.schema([
        ("row", pa.int32()),
        ("ints", pa.list_(pa.int64())),
        ("strings", pa.list_(pa.list_(pa.string()))),
        ("record", struct_type),
        ("scores", pa.map_(pa.string(), pa.int32())),
        ("messages", pa.list_(pa.struct([("role", pa.string()), ("content", pa.string())]))),
        pa.field("required", pa.list_(pa.field("item", pa.int32(), nullable=False)), nullable=False),
        ("deep", pa.list_(pa.list_(pa.list_(pa.int16())))),
        ("keyed", pa.map_(pa.int32(), pa.list_(pa.string()))),
        ("words", pa.large_list(pa.string())),
    ])
    return pa.table({
        "row": list(range(n)),
        "ints": [pick(i, ints) for i in range(n)],
        "strings": [pick(i, strings) for i in range(n)],
        "record": [pick(i, structs) for i in range(n)],
        "scores": [pick(i, maps) for i in range(n)],
        "messages": [pick(i, turns) for i in range(n)],
        "required": [pick(i, required) for i in range(n)],
        "deep": [pick(i, deep) for i in range(n)],
        "keyed": [pick(i, keyed) for i in range(n)],
        "words": [None if i % 9 == 0 else [f"w{j}" for j in range(i % 4)] for i in range(n)],
    }, schema=schema)


# ---------------------------------------------------------------------------------------------- a hand-written file

class Compact:
    """Just enough of Thrift's compact protocol to write Parquet metadata. A structure is a list of (id, kind, value)."""

    def __init__(self) -> None:
        self.out = bytearray()

    def varint(self, n: int) -> None:
        while True:
            byte = n & 0x7F
            n >>= 7
            if n:
                self.out.append(byte | 0x80)
            else:
                self.out.append(byte)
                return

    def zigzag(self, n: int) -> None:
        self.varint((n << 1) ^ (n >> 63))

    TYPES = {"bool": 1, "i32": 5, "i64": 6, "bin": 8, "list": 9, "struct": 12}

    def struct(self, fields) -> None:
        last = 0
        for fid, kind, value in sorted(fields, key=lambda f: f[0]):
            code = (1 if value else 2) if kind == "bool" else self.TYPES[kind.split(":")[0]]
            delta = fid - last
            if 0 < delta <= 15:
                self.out.append((delta << 4) | code)
            else:
                self.out.append(code)
                self.zigzag(fid)
            last = fid
            if kind != "bool":
                self.value(kind, value)
        self.out.append(0)

    def value(self, kind: str, value) -> None:
        if kind in ("i32", "i64"):
            self.zigzag(value)
        elif kind == "bin":
            data = value.encode() if isinstance(value, str) else value
            self.varint(len(data))
            self.out += data
        elif kind == "struct":
            self.struct(value)
        elif kind.startswith("list:"):
            element = kind.split(":", 1)[1]
            code = self.TYPES[element]
            if len(value) < 15:
                self.out.append((len(value) << 4) | code)
            else:
                self.out.append(0xF0 | code)
                self.varint(len(value))
            for item in value:
                self.value(element, item)


def rle(levels: list[int]) -> bytes:
    """Levels as RLE runs (bit width at most 8), prefixed with their length as version 1 pages have them."""
    out = Compact()
    i = 0
    while i < len(levels):
        j = i
        while j < len(levels) and levels[j] == levels[i]:
            j += 1
        out.varint((j - i) << 1)
        out.out.append(levels[i])
        i = j
    return struct.pack("<I", len(out.out)) + bytes(out.out)


def legacy_lists() -> bytes:
    def plain(kind, values):
        if kind == "i32":
            return b"".join(struct.pack("<i", v) for v in values)
        if kind == "i64":
            return b"".join(struct.pack("<q", v) for v in values)
        return b"".join(struct.pack("<I", len(v)) + v for v in values)

    # (path, physical type, kind, rep levels or None, def levels or None, present values)
    columns = [
        (["id"], 1, "i32", None, None, [1, 2, 3, 4]),
        (["tags", "element"], 6, "bin", [0, 1, 0, 0, 0], [2, 2, 0, 1, 2], [b"a", b"b", b"c"]),
        (["pairs", "array", "name"], 6, "bin", [0, 0, 0, 0, 1], [2, 1, 0, 2, 2], [b"p", b"q", b"r"]),
        (["nums"], 1, "i32", [0, 1, 1, 0, 0, 0], [1, 1, 1, 0, 1, 0], [1, 2, 3, 7]),
        (["points", "point", "x"], 1, "i32", [0, 0, 0, 1, 0], [1, 0, 1, 1, 1], [1, 3, 4, 6]),
        (["points", "point", "y"], 1, "i32", [0, 0, 0, 1, 0], [2, 0, 1, 2, 2], [2, 5, 7]),
        (["when"], 2, "i64", None, None, [0, 1751361242123, -1, 86400000]),
        (["amount"], 1, "i32", None, None, [150, -5, 0, 123456]),
        (["label"], 6, "bin", None, [1, 0, 1, 1], [b"utf8 only", "café".encode(), b""]),
        (["raw"], 6, "bin", None, None, [b"\x00\x01", b"", b"raw", b"\xff"]),
    ]
    schema = [
        [(4, "bin", "schema"), (5, "i32", 9)],
        [(1, "i32", 1), (3, "i32", 0), (4, "bin", "id")],
        [(3, "i32", 1), (4, "bin", "tags"), (5, "i32", 1), (6, "i32", 3)],
        [(1, "i32", 6), (3, "i32", 2), (4, "bin", "element"), (6, "i32", 0)],
        [(3, "i32", 1), (4, "bin", "pairs"), (5, "i32", 1), (6, "i32", 3)],
        [(3, "i32", 2), (4, "bin", "array"), (5, "i32", 1)],
        [(1, "i32", 6), (3, "i32", 0), (4, "bin", "name"), (6, "i32", 0)],
        [(1, "i32", 1), (3, "i32", 2), (4, "bin", "nums")],
        [(3, "i32", 0), (4, "bin", "points"), (5, "i32", 1), (6, "i32", 3)],
        [(3, "i32", 2), (4, "bin", "point"), (5, "i32", 2)],
        [(1, "i32", 1), (3, "i32", 0), (4, "bin", "x")],
        [(1, "i32", 1), (3, "i32", 1), (4, "bin", "y")],
        [(1, "i32", 2), (3, "i32", 0), (4, "bin", "when"), (6, "i32", 9)],
        [(1, "i32", 1), (3, "i32", 0), (4, "bin", "amount"), (6, "i32", 5), (7, "i32", 2), (8, "i32", 9)],
        [(1, "i32", 6), (3, "i32", 1), (4, "bin", "label"), (6, "i32", 0)],
        [(1, "i32", 6), (3, "i32", 0), (4, "bin", "raw")],
    ]
    out = bytearray(b"PAR1")
    chunks = []
    for path, physical, kind, reps, defs, values in columns:
        count = len(defs) if defs is not None else len(values)
        body = (rle(reps) if reps is not None else b"") + (rle(defs) if defs is not None else b"") + plain(kind, values)
        header = Compact()
        header.struct([(1, "i32", 0), (2, "i32", len(body)), (3, "i32", len(body)),
                       (5, "struct", [(1, "i32", count), (2, "i32", 0), (3, "i32", 3), (4, "i32", 3)])])
        offset = len(out)
        out += header.out + body
        size = len(header.out) + len(body)
        meta = [(1, "i32", physical), (2, "list:i32", [0, 3]), (3, "list:bin", path), (4, "i32", 0), (5, "i64", count),
                (6, "i64", size), (7, "i64", size), (9, "i64", offset)]
        chunks.append([(2, "i64", offset), (3, "struct", meta)])
    footer = Compact()
    footer.struct([
        (1, "i32", 1), (2, "list:struct", schema), (3, "i64", 4),
        (4, "list:struct", [[(1, "list:struct", chunks), (2, "i64", len(out) - 4), (3, "i64", 4)]]),
        (6, "bin", "AI Gym make_parquet_inputs.py"),
    ])
    out += footer.out + struct.pack("<I", len(footer.out)) + b"PAR1"
    return bytes(out)


# ---------------------------------------------------------------------------------------------- the contract's JSON rules

FIRST_DAY, LAST_DAY = -719162, 2932896


def es_number(text: str) -> str:
    """A shortest round-trip number, in any notation, written as ECMAScript's Number::toString writes it."""
    negative = text.startswith("-")
    text = text.lstrip("-")
    exponent = 0
    if "e" in text.lower():
        text, exp = text.lower().split("e")
        exponent = int(exp)
    whole, _, fraction = text.partition(".")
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
        result = "0." + "0" * (-n) + digits
    else:
        result = (digits if k == 1 else digits[0] + "." + digits[1:]) + "e" + ("-" if n - 1 < 0 else "+") + str(abs(n - 1))
    return "-" + result if negative else result


def number(x: float, single: bool) -> str:
    if math.isnan(x):
        return '"NaN"'
    if math.isinf(x):
        return '"Infinity"' if x > 0 else '"-Infinity"'
    if x == 0:
        return "-0" if math.copysign(1.0, x) < 0 else "0"
    return es_number(np.format_float_scientific(np.float32(x), unique=True) if single else repr(x))


def date_text(z: int) -> str:
    z += 719468
    era = (z if z >= 0 else z - 146096) // 146097
    doe = z - era * 146097
    yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    mp = (5 * doy + 2) // 153
    day = doy - (153 * mp + 2) // 5 + 1
    month = mp + 3 if mp < 10 else mp - 9
    year = yoe + era * 400 + (1 if month <= 2 else 0)
    return f"{year:04d}-{month:02d}-{day:02d}"


def clock(days: int, rest: int, digits: int) -> str:
    per = 10 ** digits
    seconds = rest // per
    return f"{date_text(days)}T{seconds // 3600:02d}:{seconds // 60 % 60:02d}:{seconds % 60:02d}.{rest % per:0{digits}d}"


def text(s: str) -> str:
    return json.dumps(s, ensure_ascii=False)


UNIT_DIGITS = {"ms": 3, "us": 6, "ns": 9}


def cells(arr) -> list[str]:
    """Every value of an Arrow array as JSON text, by the contract's rules; nulls are null."""
    if isinstance(arr, pa.ChunkedArray):
        arr = pa.concat_arrays(arr.chunks) if arr.num_chunks else pa.array([], arr.type)
    t = arr.type
    if pa.types.is_dictionary(t):
        arr = arr.dictionary_decode()
        t = arr.type
    valid = arr.is_valid().to_pylist()
    if isinstance(t, pa.BaseExtensionType):
        storage = arr.storage
        if t.extension_name == "arrow.uuid":
            out = []
            for v in storage.to_pylist():
                h = v.hex() if v is not None else ""
                out.append(text(f"{h[:8]}-{h[8:12]}-{h[12:16]}-{h[16:20]}-{h[20:]}") if v is not None else "null")
            return out
        return cells(storage)

    def each(convert, values):
        return [convert(v) if ok else "null" for v, ok in zip(values, valid)]

    if pa.types.is_null(t):
        return ["null"] * len(arr)
    if pa.types.is_boolean(t):
        return each(lambda v: "true" if v else "false", arr.to_pylist())
    if pa.types.is_integer(t):
        return each(str, arr.to_pylist())
    if pa.types.is_float16(t):
        return each(lambda v: number(float(v), True), arr.to_pylist())
    if pa.types.is_float32(t):
        return each(lambda v: number(v, True), arr.to_pylist())
    if pa.types.is_float64(t):
        return each(lambda v: number(v, False), arr.to_pylist())
    if pa.types.is_string(t) or pa.types.is_large_string(t):
        return each(text, arr.to_pylist())
    if pa.types.is_binary(t) or pa.types.is_large_binary(t) or pa.types.is_fixed_size_binary(t):
        return each(lambda v: text(base64.b64encode(v).decode()), arr.to_pylist())
    if pa.types.is_decimal(t):
        def dec(v: decimal.Decimal) -> str:
            sign, digits, exponent = v.as_tuple()
            unscaled = int("".join(map(str, digits)) or "0") * 10 ** (exponent + t.scale)
            body = str(unscaled)
            if t.scale > 0:
                body = body.rjust(t.scale + 1, "0")
                body = body[:-t.scale] + "." + body[-t.scale:]
            return text(("-" if sign and unscaled else "-" if sign else "") + body)
        return each(dec, arr.to_pylist())
    if pa.types.is_date32(t):
        return each(lambda v: str(v) if v < FIRST_DAY or v > LAST_DAY else text(date_text(v)), arr.cast(pa.int32()).to_pylist())
    if pa.types.is_time(t):
        digits = UNIT_DIGITS[t.unit]
        per = 10 ** digits
        def time(v: int) -> str:
            if v < 0 or v >= 86400 * per:
                return str(v)
            s = v // per
            return text(f"{s // 3600:02d}:{s // 60 % 60:02d}:{s % 60:02d}.{v % per:0{digits}d}")
        return each(time, arr.cast(pa.int32() if t.bit_width == 32 else pa.int64()).to_pylist())
    if pa.types.is_timestamp(t):
        digits = UNIT_DIGITS[t.unit]
        per_day = 86400 * 10 ** digits
        def stamp(v: int) -> str:
            days, rest = divmod(v, per_day)
            if days < FIRST_DAY or days > LAST_DAY:
                return str(v)
            return text(clock(days, rest, digits) + ("Z" if t.tz is not None else ""))
        return each(stamp, arr.cast(pa.int64()).to_pylist())
    if pa.types.is_map(t):
        out = []
        for i in range(len(arr)):
            if not valid[i]:
                out.append("null")
                continue
            pairs = arr[i].values
            if pairs is None or len(pairs) == 0:
                out.append("[]")
                continue
            keys, values = cells(pairs.field(0)), cells(pairs.field(1))
            out.append("[" + ",".join('{"key":' + k + ',"value":' + v + "}" for k, v in zip(keys, values)) + "]")
        return out
    if pa.types.is_list(t) or pa.types.is_large_list(t):
        out = []
        for i in range(len(arr)):
            if not valid[i]:
                out.append("null")
                continue
            out.append("[" + ",".join(cells(arr[i].values)) + "]")
        return out
    if pa.types.is_struct(t):
        children = [cells(arr.field(j)) for j in range(t.num_fields)]
        keys = [text(t.field(j).name) for j in range(t.num_fields)]
        return ["{" + ",".join(k + ":" + c[i] for k, c in zip(keys, children)) + "}" if valid[i] else "null" for i in range(len(arr))]
    raise TypeError(f"no JSON rule for {t}")


def write_sidecar(path: Path) -> None:
    table = pq.read_table(path)
    columns = [cells(table.column(i)) for i in range(table.num_columns)]
    rows = ["[" + ",".join(c[r] for c in columns) + "]" for r in range(table.num_rows)]
    header = {"columns": table.column_names, "rows": len(rows), "sha256": hashlib.sha256("\n".join(rows).encode()).hexdigest().upper()}
    lines = [json.dumps(header, ensure_ascii=False)] + rows
    path.with_name(path.stem + ".pyarrow.jsonl").write_text("\n".join(lines) + "\n", encoding="utf-8", newline="\n")


if __name__ == "__main__":
    main()
