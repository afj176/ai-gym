"""Checks for AI Gym's own Parquet reader: run `python3 linux/tests/parquet_checks.py`.

Ports windows/tests/AiGym.DatasetChecks/ParquetChecks.cs: every input in shared/tools/FixtureGen/parquet must read
exactly as pyarrow reads it (the .pyarrow.jsonl sidecars), with the standard-library zstd decoder as well as whichever
path the system has; large files are cut at the row limit; what is not supported is refused with its name; and damaged
files are refused without crashing or hanging.
"""
from __future__ import annotations

import hashlib
import json
import random
import signal
import struct
import sys
import tempfile
import traceback
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
INPUTS = HERE.parent.parent / "shared" / "tools" / "FixtureGen" / "parquet"

from aigym import datasets, parquet, sources, zstd  # noqa: E402

checks = 0


def check(ok: bool, name: str) -> None:
    global checks
    if not ok:
        raise SystemExit("FAIL " + name)
    print("PASS " + name)
    checks += 1


def line(row: list) -> str:
    return "[" + ",".join("null" if c is None or c is sources.MISSING else c.raw if isinstance(c, sources.Node)
                          else json.dumps(c, ensure_ascii=False) for c in row) + "]"


def pyarrow(files: list[Path], pure: bool) -> None:
    parquet.FORCE_PURE_ZSTD = pure
    try:
        for file in files:
            table = sources.read_file(file)
            sidecar = (file.with_suffix("").as_posix() + ".pyarrow.jsonl")
            expected = Path(sidecar).read_text(encoding="utf-8").split("\n")
            header = json.loads(expected[0])
            lines = [line(r) for r in table.rows]
            sha = hashlib.sha256("\n".join(lines).encode("utf-8")).hexdigest().upper()
            for i, text in enumerate(lines[:len(expected) - 1]):
                if text != expected[i + 1]:
                    print(f"  {file.name} row {i}:\n  AI Gym  {text}\n  pyarrow {expected[i + 1]}")
                    break
            how = "the standard-library zstd decoder" if pure else f"zstd through {zstd.PATH}" if zstd.PATH != "pure" else "no zstd library on this system"
            check(table.columns == header["columns"] and len(lines) == header["rows"] and sha == header["sha256"] and not table.truncated
                  and table.format == "Parquet" and table.sha256 == hashlib.sha256(file.read_bytes()).hexdigest().upper(),
                  f"{file.name} reads exactly as pyarrow reads it ({how})")
    finally:
        parquet.FORCE_PURE_ZSTD = False


# ---------------------------------------------------------------- a small writer for the checks


def _varint(out: bytearray, v: int) -> None:
    while v >= 0x80:
        out.append((v & 0x7F) | 0x80)
        v >>= 7
    out.append(v)


def _zigzag(out: bytearray, v: int) -> None:
    _varint(out, ((v << 1) ^ (v >> 63)) & 0xFFFFFFFFFFFFFFFF)


class I32(int):
    pass


class Raw(bytes):
    """An already written structure."""


def _type(value) -> int:
    if isinstance(value, I32):
        return 5
    if isinstance(value, int):
        return 6
    if isinstance(value, str):
        return 8
    if isinstance(value, Raw):
        return 12
    if isinstance(value, list):
        return 9
    raise TypeError(value)


def _write(out: bytearray, value) -> None:
    if isinstance(value, int):
        _zigzag(out, value)
    elif isinstance(value, str):
        b = value.encode("utf-8")
        _varint(out, len(b))
        out += b
    elif isinstance(value, Raw):
        out += value
    elif isinstance(value, list):
        kind = 12 if not value else _type(value[0])
        if len(value) < 15:
            out.append((len(value) << 4) | kind)
        else:
            out.append(0xF0 | kind)
            _varint(out, len(value))
        for item in value:
            _write(out, item)


def thrift(*fields) -> Raw:
    """Thrift compact: I32 is i32, int is i64, str is binary, Raw a nested structure, list a list."""
    out, last = bytearray(), 0
    for ident, value in sorted(fields, key=lambda f: f[0]):
        kind = _type(value)
        if 0 < ident - last <= 15:
            out.append(((ident - last) << 4) | kind)
        else:
            out.append(kind)
            _zigzag(out, ident)
        last = ident
        _write(out, value)
    out.append(0)
    return Raw(out)


def _snappy(data: bytes) -> bytes:
    """Snappy as literals only, at most 65,536 bytes each."""
    out = bytearray()
    _varint(out, len(data))
    for at in range(0, len(data), 65536):
        n = min(65536, len(data) - at)
        out += bytes([61 << 2, (n - 1) & 0xFF, (n - 1) >> 8])
        out += data[at:at + n]
    return bytes(out)


def flat(columns: list[tuple[str, bool]], rows: list[list], group_size: int, codec: int = 0, value_encoding: int = 0,
         level_encoding: int = 3, encrypted_column: bool = False, file_path: str | None = None) -> bytes:
    """Small flat Parquet files: optional INT64 or UTF-8 columns, PLAIN values in version 1 pages, one page per column
    per row group. The codec is only recorded, except snappy, which is written as literals."""
    file = bytearray(b"PAR1")
    groups = []
    for start in range(0, len(rows), group_size):
        count = min(group_size, len(rows) - start)
        group_start = len(file)
        chunks = []
        for c, (name, text) in enumerate(columns):
            values, defs = bytearray(), []
            for r in range(start, start + count):
                value = rows[r][c]
                defs.append(0 if value is None else 1)
                if isinstance(value, int):
                    values += struct.pack("<q", value)
                elif isinstance(value, str):
                    b = value.encode("utf-8")
                    values += struct.pack("<i", len(b)) + b
            runs = bytearray()
            i = 0
            while i < len(defs):
                j = i
                while j < len(defs) and defs[j] == defs[i]:
                    j += 1
                _varint(runs, (j - i) << 1)
                runs.append(defs[i])
                i = j
            body = struct.pack("<i", len(runs)) + bytes(runs) + bytes(values)
            packed = _snappy(body) if codec == 1 else body
            header = thrift((1, I32(0)), (2, I32(len(body))), (3, I32(len(packed))),
                            (5, thrift((1, I32(count)), (2, I32(value_encoding)), (3, I32(level_encoding)), (4, I32(3)))))
            offset = len(file)
            file += header + packed
            meta = thrift((1, I32(6 if text else 2)), (2, [I32(0), I32(3)]), (3, [name]), (4, I32(codec)), (5, count),
                          (6, len(header) + len(body)), (7, len(header) + len(packed)), (9, offset))
            chunk = [(2, offset), (3, meta)]
            if file_path is not None:
                chunk.append((1, file_path))
            if encrypted_column:
                chunk.append((8, thrift((1, thrift()))))
            chunks.append(thrift(*chunk))
        groups.append(thrift((1, chunks), (2, len(file) - group_start), (3, count)))
    schema = [thrift((4, "schema"), (5, I32(len(columns))))]
    for name, text in columns:
        schema.append(thrift((1, I32(6)), (3, I32(1)), (4, name), (6, I32(0)), (10, thrift((1, thrift())))) if text
                      else thrift((1, I32(2)), (3, I32(1)), (4, name)))
    footer = thrift((1, I32(1)), (2, schema), (3, len(rows)), (4, groups))
    file += footer + struct.pack("<i", len(footer)) + b"PAR1"
    return bytes(file)


# ---------------------------------------------------------------- checks


def limits(root: Path) -> None:
    # More rows than are read: three row groups of 100,000, cut at 200,000, also across the files of a split.
    big = root / "big.parquet"
    big.write_bytes(flat([("n", False), ("text", True)], [[i, None if i % 5 == 0 else f"row {i}"] for i in range(300000)], 100000, codec=1))
    row_limit, sources.MAX_ROWS = sources.MAX_ROWS, 200_000
    cut = sources.read_file(big)
    check(len(cut.rows) == sources.MAX_ROWS and cut.truncated and cut.rows[-1][0].raw == "199999" and cut.rows[5][1] is None
          and cut.rows[6][1] == "row 6", "a Parquet file of 300,000 rows is read up to 200,000 and marked as cut short")
    small = root / "small.parquet"
    small.write_bytes(flat([("n", False), ("text", True)], [[i, "x"] for i in range(1000)], 400))
    parts = sources.read_parts([small, big], "split", "test")
    check(len(parts.rows) == sources.MAX_ROWS and parts.truncated and parts.rows[1000][0].raw == "0" and parts.file == "split"
          and parts.origin == "test", "the files of a split are read together up to 200,000 rows")
    sources.MAX_ROWS = row_limit
    whole = sources.read_file(small)
    check(len(whole.rows) == 1000 and not whole.truncated and whole.columns == ["n", "text"], "a Parquet file of several row groups is read whole")
    other = root / "other-columns.parquet"
    other.write_bytes(flat([("m", False)], [[1]], 10))
    try:
        sources.read_parts([small, other], "split", "test")
        check(False, "a split whose files differ in columns is refused")
    except datasets.DatasetError as error:
        check(str(error) == "The files of this split do not have the same columns.", "a split whose files differ in columns is refused")


def refusals(root: Path) -> None:
    def message(name: str, data: bytes) -> str:
        path = root / name
        path.write_bytes(data)
        try:
            sources.read_file(path)
            return ""
        except datasets.DatasetError as error:
            return str(error)

    rows = [[1, "a"], [2, None]]
    columns = [("n", False), ("text", True)]
    check(message("lz4.parquet", flat(columns, rows, 10, codec=5)) == "lz4.parquet could not be read as Parquet. It uses LZ4 compression, which AI Gym does not read. Save it again with pyarrow's defaults, or as JSONL or CSV.", "LZ4 compression is refused by name")
    check("It uses LZ4 compression," in message("lz4raw.parquet", flat(columns, rows, 10, codec=7)), "LZ4_RAW compression is refused by name")
    check("It uses Brotli compression," in message("brotli.parquet", flat(columns, rows, 10, codec=4)), "Brotli compression is refused by name")
    check("It uses LZO compression," in message("lzo.parquet", flat(columns, rows, 10, codec=3)), "LZO compression is refused by name")
    check("It uses compression codec 42," in message("codec.parquet", flat(columns, rows, 10, codec=42)), "an unknown codec is refused by number")
    check("It uses an unknown encoding (12)," in message("encoding.parquet", flat(columns, rows, 10, value_encoding=12)), "an unknown encoding is refused by number")
    check("It uses the BIT_PACKED encoding for levels," in message("bitpacked.parquet", flat(columns, rows, 10, level_encoding=4)), "BIT_PACKED levels are refused by name")
    check("It uses the RLE encoding for BYTE_ARRAY values," in message("rle-text.parquet", flat([("text", True)], [["a"]], 10, value_encoding=3)), "an encoding used on the wrong type is refused by name")
    check("It uses encryption," in message("crypto.parquet", flat(columns, rows, 10, encrypted_column=True)), "an encrypted column is refused")
    sealed = bytearray(flat(columns, rows, 10))
    sealed[-4:] = b"PARE"
    check(message("sealed.parquet", bytes(sealed)) == "sealed.parquet could not be read as Parquet. It uses encryption, which AI Gym does not read. Save it again with pyarrow's defaults, or as JSONL or CSV.", "a file with an encrypted footer is refused")
    check("It uses columns kept in another file," in message("other.parquet", flat(columns, rows, 10, file_path="part-2.parquet")), "columns kept in another file are refused")
    check(message("text.parquet", b"PAR1 not really") == "text.parquet is not a Parquet file.", "a file that is not Parquet is named as such")
    check(message("none.parquet", flat(columns, [], 10)) == "none.parquet holds no rows.", "a Parquet file without rows is refused")
    wide = [(f"c{i}", True) for i in range(501)]
    check(message("wide.parquet", flat(wide, [["x"] * 501], 10)) == "wide.parquet has more than 500 columns.", "a Parquet file with more than 500 columns is refused")
    whole = flat(columns, rows, 10)
    check(message("short.parquet", whole[:-30] + whole[-8:]).startswith("short.parquet could not be read as Parquet. It looks damaged: "), "a damaged file is refused as damaged")


class _Slow(Exception):
    pass


def _alarm(signum, frame):
    raise _Slow()


def damaged(root: Path, files: list[Path]) -> None:
    """Bytes flipped, overwritten or cut, in files of every kind. Each must read or be refused, quickly."""
    rnd = random.Random(20261201)
    tried = refused = 0
    columns = [("n", False), ("text", True)]
    bases = [f.read_bytes() for f in files] + [flat(columns, [[i, None if i % 3 == 0 else f"v{i}"] for i in range(50)], 20, codec=1)]
    fuzz = root / "fuzz.parquet"
    failure = None
    signal.signal(signal.SIGALRM, _alarm)
    for original in bases:
        for round_ in range(240):
            if failure:
                break
            data = bytearray(original)
            kind = round_ % 4
            if kind == 0:
                for _ in range(rnd.randint(1, 8)):
                    data[rnd.randrange(len(data))] ^= rnd.randint(1, 255)
            elif kind == 1:
                at = rnd.randrange(4, len(data) - 8)
                for k in range(16):
                    if at + k < len(data) - 8:
                        data[at + k] = rnd.randrange(256)
            elif kind == 2:
                footer = struct.unpack_from("<i", data, len(data) - 8)[0]
                at = len(data) - 8 - rnd.randrange(1, max(2, footer))
                if at > 4:
                    data[at] = rnd.randrange(256)
            else:
                keep = rnd.randrange(4, len(data) - 8)
                data = data[:keep] + data[-8:]
            fuzz.write_bytes(bytes(data))
            tried += 1
            signal.alarm(20)
            try:
                sources.read_file(fuzz)
            except datasets.DatasetError:
                refused += 1
            except _Slow:
                failure = f"a damaged file took over 20 seconds (round {round_})"
            except Exception as error:  # noqa: BLE001 - any other exception is the failure being looked for
                failure = f"a damaged file threw {type(error).__name__}: {error} (round {round_})\n{traceback.format_exc()}"
                (root / "fuzz-failure.parquet").write_bytes(bytes(data))
            finally:
                signal.alarm(0)
    if failure:
        print("  " + failure)
    check(failure is None and refused > tried // 4, f"{tried} damaged Parquet files are read or refused, never crash or hang ({refused} refused)")


def pure_zstd() -> None:
    """The standard-library decoder on frames of every block kind; with a library there, also against the library."""
    raw = bytes(range(256)) * 3
    # A single-segment frame with a 2-byte content size: one raw block, then one RLE block.
    content = raw + b"z" * 1000
    header = zstd.MAGIC.to_bytes(4, "little") + bytes([0x60]) + (len(content) - 256).to_bytes(2, "little")
    blocks = ((len(raw) << 3) | 0).to_bytes(3, "little") + raw + ((1000 << 3) | (1 << 1) | 1).to_bytes(3, "little") + b"z"
    check(zstd.decode(header + blocks, len(content)) == content, "the standard-library zstd decoder reads raw and RLE blocks")
    check(zstd.xxh64(b"") == 0xEF46DB3751D8E999 and zstd.xxh64(b"a") == 0xD24EC4F1A98C6E5B, "XXH64 gives the reference values")
    # The same frame with a content checksum: the low 32 bits of the XXH64 of its content.
    summed = zstd.MAGIC.to_bytes(4, "little") + bytes([0x64]) + (len(content) - 256).to_bytes(2, "little") + blocks
    good = summed + (zstd.xxh64(content) & 0xFFFFFFFF).to_bytes(4, "little")
    bad = summed + ((zstd.xxh64(content) ^ 1) & 0xFFFFFFFF).to_bytes(4, "little")
    check(zstd.decode(good, len(content)) == content, "a zstd frame with a matching content checksum is read")
    parquet.FORCE_PURE_ZSTD = True
    try:
        parquet._decompress(6, bad, len(content))
        check(False, "a zstd frame whose checksum does not match is refused as damaged")
    except parquet.ParquetError as error:
        check(error.kind == parquet.ParquetError.DAMAGED, "a zstd frame whose checksum does not match is refused as damaged")
    finally:
        parquet.FORCE_PURE_ZSTD = False
    try:
        zstd.decode(header + blocks, len(content) - 1)
        check(False, "a zstd frame that unpacks to more than expected is refused")
    except zstd.ZstdError:
        check(True, "a zstd frame that unpacks to more than expected is refused")
    if zstd.PATH != "pure":
        compressor = sys.modules.get("compression.zstd") or sys.modules.get("zstandard")
        rnd = random.Random(7)
        words = [bytes(rnd.choice(b"abcdefghij klmnop") for _ in range(rnd.randint(1, 9))) for _ in range(300)]
        same = True
        for i in range(60):
            data = b"".join(rnd.choice(words) for _ in range(rnd.choice([1, 100, 5000, 60000])))
            packed = compressor.compress(data) if zstd.PATH == "compression.zstd" else compressor.ZstdCompressor(level=rnd.choice([1, 3, 19])).compress(data)
            same &= zstd.decode(packed, len(data)) == data
        check(same, f"the standard-library zstd decoder agrees with {zstd.PATH} on 60 frames")


def main() -> None:
    files = sorted(INPUTS.glob("*.parquet"), key=lambda p: p.name)
    check(len(files) >= 14, "the pyarrow Parquet inputs are present")
    print(f"zstd path on this system: {zstd.PATH}")
    pyarrow(files, False)
    pyarrow([f for f in files if "zstd" in f.name], True)
    pure_zstd()
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder)
        limits(root)
        refusals(root)
        damaged(root, files)
    print(f"{checks} Parquet checks passed")


if __name__ == "__main__":
    main()
