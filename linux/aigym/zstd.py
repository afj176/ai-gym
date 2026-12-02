"""Zstandard decompression for Parquet pages, standard library only.

Python 3.14 has compression.zstd and some systems have the zstandard module; when neither is there, AI Gym decodes
frames itself (RFC 8878: frames, raw, RLE and compressed blocks, Huffman literals, FSE sequences and repeat offsets).
A frame's content checksum, when it has one, is verified; dictionaries are refused. Every size is checked before it is used, and the output never grows
past the size the caller expects, so a damaged frame ends in ZstdError, never a crash, a hang or a large allocation.
"""
from __future__ import annotations

import io
import struct


class ZstdError(ValueError):
    pass


MAGIC = 0xFD2FB528
MAX_BLOCK = 128 * 1024


def _library():
    try:
        from compression import zstd as module  # type: ignore[import-not-found]  # Python 3.14+
        return "compression.zstd", module
    except ImportError:
        pass
    try:
        import zstandard as module  # type: ignore[import-not-found]
        return "zstandard", module
    except ImportError:
        return "pure", None


PATH, _MODULE = _library()


def frame_content_size(data: bytes) -> int | None:
    """The content size the first frame declares, or None when it declares none (or is not a frame)."""
    if len(data) < 5 or int.from_bytes(data[:4], "little") != MAGIC:
        return None
    fhd = data[4]
    fcs_flag, single = fhd >> 6, (fhd >> 5) & 1
    at = 5 + (0 if single else 1) + (0, 1, 2, 4)[fhd & 3]
    size = (1 if single else 0, 2, 4, 8)[fcs_flag]
    if size == 0 or at + size > len(data):
        return None
    value = int.from_bytes(data[at:at + size], "little")
    return value + 256 if size == 2 else value


def decompress(data: bytes, full: int, pure: bool = False) -> bytes:
    """The frames in data, which must unpack to exactly `full` bytes."""
    declared = frame_content_size(data)
    if declared is not None and declared != full:
        raise ZstdError("a page does not unpack to the size its header says")
    if pure or _MODULE is None:
        output = decode(data, full)
    else:
        try:
            if PATH == "compression.zstd":
                with _MODULE.ZstdFile(io.BytesIO(data)) as reader:
                    output = reader.read(full + 1)
            else:
                with _MODULE.ZstdDecompressor().stream_reader(io.BytesIO(data), read_across_frames=True) as reader:
                    output = bytearray()
                    while len(output) <= full:
                        block = reader.read(full + 1 - len(output))
                        if not block:
                            break
                        output += block
                    output = bytes(output)
        except Exception as error:  # the libraries raise their own error types, and EOFError for a cut frame
            raise ZstdError("a zstd page is broken or unpacks to more than its header says") from error
    if len(output) != full:
        raise ZstdError("a page does not unpack to the size its header says")
    return output


# ---------------------------------------------------------------- XXH64, for the optional content checksum

_M64 = (1 << 64) - 1
_P1, _P2, _P3, _P4, _P5 = 11400714785074694791, 14029467366897019727, 1609587929392839161, 9650029242287828579, 2870177450012600261


def _rotl(x: int, r: int) -> int:
    return ((x << r) | (x >> (64 - r))) & _M64


def _round(acc: int, lane: int) -> int:
    acc = (acc + lane * _P2) & _M64
    return (_rotl(acc, 31) * _P1) & _M64


def xxh64(data: bytes, seed: int = 0) -> int:
    """XXH64 of data, which a zstd frame's checksum is the low 32 bits of."""
    n = len(data)
    at = 0
    if n >= 32:
        v1, v2, v3, v4 = (seed + _P1 + _P2) & _M64, (seed + _P2) & _M64, seed, (seed - _P1) & _M64
        stripes = n // 32
        lanes = struct.unpack_from(f"<{stripes * 4}Q", data, 0)
        for i in range(0, stripes * 4, 4):
            v1 = (_rotl((v1 + lanes[i] * _P2) & _M64, 31) * _P1) & _M64
            v2 = (_rotl((v2 + lanes[i + 1] * _P2) & _M64, 31) * _P1) & _M64
            v3 = (_rotl((v3 + lanes[i + 2] * _P2) & _M64, 31) * _P1) & _M64
            v4 = (_rotl((v4 + lanes[i + 3] * _P2) & _M64, 31) * _P1) & _M64
        h = (_rotl(v1, 1) + _rotl(v2, 7) + _rotl(v3, 12) + _rotl(v4, 18)) & _M64
        for v in (v1, v2, v3, v4):
            h = ((h ^ _round(0, v)) * _P1 + _P4) & _M64
        at = stripes * 32
    else:
        h = (seed + _P5) & _M64
    h = (h + n) & _M64
    while at + 8 <= n:
        h ^= _round(0, int.from_bytes(data[at:at + 8], "little"))
        h = (_rotl(h, 27) * _P1 + _P4) & _M64
        at += 8
    if at + 4 <= n:
        h ^= (int.from_bytes(data[at:at + 4], "little") * _P1) & _M64
        h = (_rotl(h, 23) * _P2 + _P3) & _M64
        at += 4
    while at < n:
        h ^= (data[at] * _P5) & _M64
        h = (_rotl(h, 11) * _P1) & _M64
        at += 1
    h ^= h >> 33
    h = (h * _P2) & _M64
    h ^= h >> 29
    h = (h * _P3) & _M64
    h ^= h >> 32
    return h


# ---------------------------------------------------------------- bit streams


class _Backward:
    """A bit stream read from its end towards its start, as FSE and Huffman streams are. Bits past the start read as 0."""
    __slots__ = ("data", "pos")

    def __init__(self, data: bytes):
        if not data or data[-1] == 0:
            raise ZstdError("a bit stream has no end mark")
        self.data = data
        self.pos = (len(data) - 1) * 8 + data[-1].bit_length() - 1

    def read(self, n: int) -> int:
        if n == 0:
            return 0
        start = self.pos - n
        self.pos = start
        return self._bits(start, n)

    def peek(self, n: int) -> int:
        return self._bits(self.pos - n, n)

    def _bits(self, start: int, n: int) -> int:
        end = start + n
        if end <= 0:
            return 0
        lo = start if start > 0 else 0
        first, last = lo >> 3, (end - 1) >> 3
        value = int.from_bytes(self.data[first:last + 1], "little") >> (lo & 7)
        value &= (1 << (end - lo)) - 1
        return value << (lo - start)


class _Forward:
    """Bits read from the start, least significant first, as FSE table descriptions are written."""
    __slots__ = ("data", "pos")

    def __init__(self, data: bytes, at: int):
        self.data = data
        self.pos = at * 8

    def peek(self, n: int) -> int:
        first, last = self.pos >> 3, (self.pos + n - 1) >> 3
        if last >= len(self.data):
            raise ZstdError("a table description is cut short")
        return (int.from_bytes(self.data[first:last + 1], "little") >> (self.pos & 7)) & ((1 << n) - 1)

    def skip(self, n: int) -> None:
        self.pos += n


# ---------------------------------------------------------------- FSE


def _read_ncount(data: bytes, at: int, max_symbol: int, max_log: int) -> tuple[list[int], int, int]:
    """An FSE table description: the normalized counts, the accuracy log and where the description ends."""
    bits = _Forward(data, at)
    log = bits.peek(4) + 5
    bits.skip(4)
    if log > max_log:
        raise ZstdError("an FSE table is too large")
    remaining, threshold, nb = (1 << log) + 1, 1 << log, log + 1
    counts: list[int] = []
    previous_zero = False
    while remaining > 1 and len(counts) <= max_symbol:
        if previous_zero:
            while True:
                repeat = bits.peek(2)
                bits.skip(2)
                counts.extend([0] * repeat)
                if repeat != 3:
                    break
            if len(counts) > max_symbol:
                raise ZstdError("an FSE table has too many symbols")
        biggest = 2 * threshold - 1 - remaining
        low = bits.peek(nb - 1)
        if low < biggest:
            count = low
            bits.skip(nb - 1)
        else:
            count = bits.peek(nb)
            if count >= threshold:
                count -= biggest
            bits.skip(nb)
        count -= 1
        remaining -= -count if count < 0 else count
        counts.append(count)
        previous_zero = count == 0
        while remaining < threshold:
            nb -= 1
            threshold >>= 1
    if remaining != 1 or len(counts) > max_symbol + 1:
        raise ZstdError("an FSE table is broken")
    end = (bits.pos + 7) >> 3
    if end > len(data):
        raise ZstdError("a table description is cut short")
    return counts, log, end


def _fse_table(counts: list[int], log: int) -> list[tuple[int, int, int]]:
    """The decoding table: for each state, its symbol, the bits to read and the base of the next state."""
    size = 1 << log
    symbols = [0] * size
    following = [0] * len(counts)
    high = size - 1
    for s, c in enumerate(counts):
        if c == -1:
            symbols[high] = s
            high -= 1
            following[s] = 1
        else:
            following[s] = c
    step, mask, position = (size >> 1) + (size >> 3) + 3, size - 1, 0
    for s, c in enumerate(counts):
        for _ in range(c if c > 0 else 0):
            symbols[position] = s
            position = (position + step) & mask
            while position > high:
                position = (position + step) & mask
    if position != 0:
        raise ZstdError("an FSE table is broken")
    table = []
    for u in range(size):
        s = symbols[u]
        state = following[s]
        following[s] += 1
        nb = log - (state.bit_length() - 1)
        table.append((s, nb, (state << nb) - size))
    return table


def _rle_table(symbol: int) -> list[tuple[int, int, int]]:
    return [(symbol, 0, 0)]


# ---------------------------------------------------------------- Huffman literals


def _huffman_weights(data: bytes, at: int) -> tuple[list[int], int]:
    if at >= len(data):
        raise ZstdError("a Huffman table is cut short")
    header = data[at]
    at += 1
    if header >= 128:
        n = header - 127
        size = (n + 1) // 2
        if at + size > len(data):
            raise ZstdError("a Huffman table is cut short")
        weights = []
        for i in range(n):
            b = data[at + i // 2]
            weights.append(b >> 4 if i % 2 == 0 else b & 15)
        return weights, at + size
    if at + header > len(data) or header == 0:
        raise ZstdError("a Huffman table is cut short")
    counts, log, start = _read_ncount(data[:at + header], at, 255, 6)
    table = _fse_table(counts, log)
    stream = _Backward(data[start:at + header])
    s1, s2 = stream.read(log), stream.read(log)
    weights: list[int] = []
    while True:
        if len(weights) > 254:
            raise ZstdError("a Huffman table has too many weights")
        sym, nb, base = table[s1]
        weights.append(sym)
        s1 = base + stream.read(nb)
        if stream.pos < 0:
            weights.append(table[s2][0])
            break
        sym, nb, base = table[s2]
        weights.append(sym)
        s2 = base + stream.read(nb)
        if stream.pos < 0:
            weights.append(table[s1][0])
            break
    return weights, at + header


def _huffman_table(weights: list[int]) -> tuple[list[tuple[int, int]], int]:
    if len(weights) > 255:
        raise ZstdError("a Huffman table has too many weights")
    total = 0
    for w in weights:
        if w > 11:
            raise ZstdError("a Huffman weight is too large")
        if w:
            total += 1 << (w - 1)
    if total == 0:
        raise ZstdError("a Huffman table is empty")
    max_bits = total.bit_length()
    rest = (1 << max_bits) - total
    if rest & (rest - 1):
        raise ZstdError("a Huffman table is broken")
    weights = weights + [rest.bit_length()]
    if max_bits > 11:
        raise ZstdError("a Huffman table is too deep")
    table: list[tuple[int, int]] = []
    for w in range(1, max_bits + 1):
        for symbol, weight in enumerate(weights):
            if weight == w:
                table.extend([(symbol, max_bits + 1 - w)] * (1 << (w - 1)))
    return table, max_bits


def _huffman_stream(data: bytes, count: int, table: list[tuple[int, int]], max_bits: int, out: bytearray) -> None:
    """Huffman-coded literals, read backwards. The bits are taken from a window of a few hundred bits that is refilled
    as it empties, so each symbol costs a shift and a lookup."""
    if not data or data[-1] == 0:
        raise ZstdError("a bit stream has no end mark")
    # Eight zero bytes in front: a final peek below the stream's start reads zeros, as the format says.
    padded = bytes(8) + bytes(data)
    pos = (len(padded) - 1) * 8 + padded[-1].bit_length() - 1
    symbols = bytes(t[0] for t in table)
    lengths = bytes(t[1] for t in table)
    mask = (1 << max_bits) - 1
    start, window = pos, 0
    append = out.append
    for _ in range(count):
        if pos - max_bits < start:
            if pos < 64:
                raise ZstdError("a Huffman stream is broken")
            start = max(0, ((pos - max_bits) >> 3) - 32) << 3
            window = int.from_bytes(padded[start >> 3:(pos >> 3) + 1], "little")
        index = (window >> (pos - max_bits - start)) & mask
        append(symbols[index])
        pos -= lengths[index]
    if pos != 64:
        raise ZstdError("a Huffman stream is broken")


# ---------------------------------------------------------------- sequences

_LL_DEFAULT = [4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1, -1, -1, -1, -1]
_ML_DEFAULT = [1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
               1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1, -1, -1]
_OF_DEFAULT = [1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1]
_LL_BASE = list(range(16)) + [16, 18, 20, 22, 24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384, 32768, 65536]
_LL_BITS = [0] * 16 + [1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
_ML_BASE = [i + 3 for i in range(32)] + [35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 131, 259, 515, 1027, 2051, 4099, 8195, 16387, 32771, 65539]
_ML_BITS = [0] * 32 + [1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
_DEFAULTS = {"ll": (_LL_DEFAULT, 6), "ml": (_ML_DEFAULT, 6), "of": (_OF_DEFAULT, 5)}
_LIMITS = {"ll": (35, 9), "ml": (52, 9), "of": (31, 8)}


class _Frame:
    """What carries from one block of a frame to the next: the Huffman table, the FSE tables and the repeat offsets."""

    def __init__(self) -> None:
        self.huffman: tuple[list[tuple[int, int]], int] | None = None
        self.tables: dict[str, list[tuple[int, int, int]] | None] = {"ll": None, "ml": None, "of": None}
        self.logs: dict[str, int] = {"ll": 0, "ml": 0, "of": 0}
        self.reps = [1, 4, 8]


def _literals(block: bytes, frame: _Frame) -> tuple[bytes, int]:
    b0 = block[0]
    kind, form = b0 & 3, (b0 >> 2) & 3
    if kind < 2:
        if form in (0, 2):
            size, at = b0 >> 3, 1
        elif form == 1:
            if len(block) < 2:
                raise ZstdError("literals are cut short")
            size, at = (b0 >> 4) + (block[1] << 4), 2
        else:
            if len(block) < 3:
                raise ZstdError("literals are cut short")
            size, at = (b0 >> 4) + (block[1] << 4) + (block[2] << 12), 3
        if size > MAX_BLOCK:
            raise ZstdError("literals are too long")
        if kind == 0:
            if at + size > len(block):
                raise ZstdError("literals are cut short")
            return bytes(block[at:at + size]), at + size
        if at >= len(block):
            raise ZstdError("literals are cut short")
        return bytes([block[at]]) * size, at + 1
    header = (3, 3, 4, 5)[form]
    if len(block) < header:
        raise ZstdError("literals are cut short")
    h = int.from_bytes(block[:header], "little")
    bits = (10, 10, 14, 18)[form]
    size, packed = (h >> 4) & ((1 << bits) - 1), (h >> (4 + bits)) & ((1 << bits) - 1)
    streams = 1 if form == 0 else 4
    if size > MAX_BLOCK or header + packed > len(block):
        raise ZstdError("literals are cut short")
    section = bytes(block[header:header + packed])
    at = 0
    if kind == 2:
        weights, at = _huffman_weights(section, 0)
        frame.huffman = _huffman_table(weights)
    elif frame.huffman is None:
        raise ZstdError("literals reuse a Huffman table that is not there")
    table, max_bits = frame.huffman
    out = bytearray()
    if streams == 1:
        _huffman_stream(section[at:], size, table, max_bits, out)
    else:
        if at + 6 > len(section):
            raise ZstdError("literals are cut short")
        s1, s2, s3 = (int.from_bytes(section[at + i:at + i + 2], "little") for i in (0, 2, 4))
        at += 6
        s4 = len(section) - at - s1 - s2 - s3
        if s4 < 1:
            raise ZstdError("literals are cut short")
        each = (size + 3) // 4
        if each * 3 > size:
            raise ZstdError("literals are broken")
        for length, count in ((s1, each), (s2, each), (s3, each), (s4, size - 3 * each)):
            _huffman_stream(section[at:at + length], count, table, max_bits, out)
            at += length
    return bytes(out), header + packed


def _sequence_table(block: bytes, at: int, mode: int, name: str, frame: _Frame) -> int:
    max_symbol, max_log = _LIMITS[name]
    if mode == 0:
        counts, log = _DEFAULTS[name]
        frame.tables[name], frame.logs[name] = _fse_table(counts, log), log
    elif mode == 1:
        if at >= len(block):
            raise ZstdError("sequences are cut short")
        if block[at] > max_symbol:
            raise ZstdError("a sequence code is out of range")
        frame.tables[name], frame.logs[name] = _rle_table(block[at]), 0
        at += 1
    elif mode == 2:
        counts, log, at = _read_ncount(block, at, max_symbol, max_log)
        frame.tables[name], frame.logs[name] = _fse_table(counts, log), log
    elif frame.tables[name] is None:
        raise ZstdError("sequences reuse a table that is not there")
    return at


def _block(block: bytes, frame: _Frame, out: bytearray, limit: int) -> None:
    if not block:
        raise ZstdError("a block is empty")
    literals, at = _literals(block, frame)
    if at >= len(block):
        raise ZstdError("sequences are cut short")
    b0 = block[at]
    if b0 == 0:
        count, at = 0, at + 1
    elif b0 < 128:
        count, at = b0, at + 1
    elif b0 < 255:
        if at + 2 > len(block):
            raise ZstdError("sequences are cut short")
        count, at = ((b0 - 128) << 8) + block[at + 1], at + 2
    else:
        if at + 3 > len(block):
            raise ZstdError("sequences are cut short")
        count, at = block[at + 1] + (block[at + 2] << 8) + 0x7F00, at + 3
    if count == 0:
        if at != len(block):
            raise ZstdError("a block has bytes after its sequences")
        if len(out) + len(literals) > limit:
            raise ZstdError("a frame unpacks to more than expected")
        out += literals
        return
    if at >= len(block):
        raise ZstdError("sequences are cut short")
    modes = block[at]
    at += 1
    if modes & 3:
        raise ZstdError("sequences use reserved modes")
    at = _sequence_table(block, at, modes >> 6, "ll", frame)
    at = _sequence_table(block, at, (modes >> 4) & 3, "of", frame)
    at = _sequence_table(block, at, (modes >> 2) & 3, "ml", frame)
    if at >= len(block):
        raise ZstdError("sequences are cut short")
    stream = _Backward(bytes(block[at:]))
    ll_t, of_t, ml_t = frame.tables["ll"], frame.tables["of"], frame.tables["ml"]
    ll_s, of_s, ml_s = stream.read(frame.logs["ll"]), stream.read(frame.logs["of"]), stream.read(frame.logs["ml"])
    reps = frame.reps
    lit = 0
    for i in range(count):
        ll_code, ll_nb, ll_base = ll_t[ll_s]
        of_code, of_nb, of_base = of_t[of_s]
        ml_code, ml_nb, ml_base = ml_t[ml_s]
        if ll_code > 35 or ml_code > 52 or of_code > 31:
            raise ZstdError("a sequence code is out of range")
        offset_value = (1 << of_code) + stream.read(of_code)
        match = _ML_BASE[ml_code] + stream.read(_ML_BITS[ml_code])
        length = _LL_BASE[ll_code] + stream.read(_LL_BITS[ll_code])
        if i + 1 < count:
            ll_s = ll_base + stream.read(ll_nb)
            ml_s = ml_base + stream.read(ml_nb)
            of_s = of_base + stream.read(of_nb)
        if stream.pos < 0:
            raise ZstdError("sequences are cut short")
        if offset_value > 3:
            offset = offset_value - 3
            reps[2], reps[1], reps[0] = reps[1], reps[0], offset
        else:
            index = offset_value - 1 + (1 if length == 0 else 0)
            if index == 0:
                offset = reps[0]
            elif index == 3:
                offset = reps[0] - 1
                reps[2], reps[1], reps[0] = reps[1], reps[0], offset
            else:
                offset = reps[index]
                if index == 2:
                    reps[2] = reps[1]
                reps[1], reps[0] = reps[0], offset
        if lit + length > len(literals):
            raise ZstdError("a sequence uses more literals than the block has")
        if len(out) + length + match > limit:
            raise ZstdError("a frame unpacks to more than expected")
        out += literals[lit:lit + length]
        lit += length
        if offset <= 0 or offset > len(out):
            raise ZstdError("a match reaches before the start of the frame")
        start = len(out) - offset
        if offset >= match:
            out += out[start:start + match]
        else:
            piece = out[start:]
            whole, part = divmod(match, offset)
            out += piece * whole + piece[:part]
    if stream.pos != 0:
        raise ZstdError("sequences are broken")
    if len(out) + len(literals) - lit > limit:
        raise ZstdError("a frame unpacks to more than expected")
    out += literals[lit:]


def decode(data: bytes, limit: int) -> bytes:
    """Every frame in data, one after another, unpacking to at most `limit` bytes."""
    data = bytes(data)
    out = bytearray()
    at = 0
    if not data:
        raise ZstdError("a zstd page is empty")
    while at < len(data):
        if at + 4 > len(data):
            raise ZstdError("a frame is cut short")
        magic = int.from_bytes(data[at:at + 4], "little")
        if magic & 0xFFFFFFF0 == 0x184D2A50:
            if at + 8 > len(data):
                raise ZstdError("a frame is cut short")
            at += 8 + int.from_bytes(data[at + 4:at + 8], "little")
            if at > len(data):
                raise ZstdError("a frame is cut short")
            continue
        if magic != MAGIC:
            raise ZstdError("not a zstd frame")
        at += 4
        if at >= len(data):
            raise ZstdError("a frame is cut short")
        fhd = data[at]
        at += 1
        if fhd & 8:
            raise ZstdError("a frame header uses a reserved bit")
        single = (fhd >> 5) & 1
        checksum = (fhd >> 2) & 1
        if not single:
            at += 1
        dictionary_size = (0, 1, 2, 4)[fhd & 3]
        if dictionary_size and int.from_bytes(data[at:at + dictionary_size], "little") != 0:
            raise ZstdError("a frame needs a dictionary")
        at += dictionary_size
        fcs_size = (1 if single else 0, 2, 4, 8)[fhd >> 6]
        if at + fcs_size > len(data):
            raise ZstdError("a frame is cut short")
        declared = None
        if fcs_size:
            declared = int.from_bytes(data[at:at + fcs_size], "little") + (256 if fcs_size == 2 else 0)
        at += fcs_size
        if declared is not None and len(out) + declared > limit:
            raise ZstdError("a frame unpacks to more than expected")
        frame, begin = _Frame(), len(out)
        frame_out = bytearray()
        while True:
            if at + 3 > len(data):
                raise ZstdError("a block is cut short")
            header = int.from_bytes(data[at:at + 3], "little")
            at += 3
            last, kind, size = header & 1, (header >> 1) & 3, header >> 3
            room = limit - begin
            if kind == 0:
                if at + size > len(data):
                    raise ZstdError("a block is cut short")
                if len(frame_out) + size > room:
                    raise ZstdError("a frame unpacks to more than expected")
                frame_out += data[at:at + size]
                at += size
            elif kind == 1:
                if at >= len(data):
                    raise ZstdError("a block is cut short")
                if size > MAX_BLOCK or len(frame_out) + size > room:
                    raise ZstdError("a frame unpacks to more than expected")
                frame_out += bytes([data[at]]) * size
                at += 1
            elif kind == 2:
                if size > MAX_BLOCK or at + size > len(data):
                    raise ZstdError("a block is cut short")
                _block(data[at:at + size], frame, frame_out, room)
                at += size
            else:
                raise ZstdError("a block has a reserved type")
            if last:
                break
        if declared is not None and len(frame_out) != declared:
            raise ZstdError("a frame does not unpack to the size it declares")
        out += frame_out
        if checksum:
            if at + 4 > len(data):
                raise ZstdError("a frame's checksum is cut short")
            # As ZstdSharp and libzstd do: the low 32 bits of the XXH64 of what the frame unpacked to.
            if int.from_bytes(data[at:at + 4], "little") != xxh64(bytes(frame_out)) & 0xFFFFFFFF:
                raise ZstdError("a frame's checksum does not match its content")
            at += 4
    return bytes(out)
