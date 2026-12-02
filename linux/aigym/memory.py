"""Bounded, metadata-only memory estimates for the single-request serving routes. Mirrors ModelMemory.cs.

Reads safetensors headers and GGUF metadata only; tensor payloads are never read.
"""
from __future__ import annotations

import io
import json
import math
import os
import struct
import time
from dataclasses import dataclass, replace
from pathlib import Path

from .gpu import GpuSample

GIB = 1073741824
HEADER_LIMIT = 16 * 1024 * 1024
PRESETS = (1024, 2048, 4096, 8192, 16384, 32768, 65536, 131072, 262144, 524288)
GGUF_FAMILIES = {"inkling2_loop", "qwen35", "llama", "qwen2", "qwen3", "gemma", "gemma2", "gemma3", "phi2", "phi3", "mistral", "gptneox", "gpt2"}


@dataclass(frozen=True)
class Profile:
    weight_bytes: float
    kv_bytes_per_token: float
    workspace_bytes: float
    max_context: int
    basis: str
    unknown: str | None = None
    workspace_per_token: float = 0
    context_declared: bool = True
    sliding_kv_bytes_per_token: float = 0
    sliding_kv_capacity: int = 0
    context_alignment: int = 1


@dataclass(frozen=True)
class Fit:
    state: str
    detail: str
    low_gib: float | None = None
    high_gib: float | None = None

    @property
    def summary(self) -> str:
        return f"{self.state} · {self.low_gib:.1f}–{self.high_gib:.1f} GiB estimated" if self.low_gib is not None else self.state


@dataclass(frozen=True)
class ContextFit:
    tokens: int | None
    detail: str


class Unreadable(Exception):
    pass


def automatic_context(limit: int | None) -> int:
    return min(max(limit if limit is not None else 2048, 64), 2048)


def context_choices(limit: int | None, recommended: int | None = None) -> list[int]:
    if limit is None or limit < 64:
        return [0]
    values = {0, limit, *(p for p in PRESETS if p <= limit)}
    if recommended is not None and 64 <= recommended <= limit:
        values.add(recommended)
    return sorted(values)


def unknown(why: str) -> Profile:
    return Profile(0, 0, 0, 4096, "", why, context_declared=False)


def _number(value: dict, key: str, fallback: float = 0) -> float:
    n = value.get(key)
    if isinstance(n, (int, float)) and not isinstance(n, bool) and math.isfinite(n) and n >= 0:
        return float(n)
    return fallback


def config_context(config) -> int | None:
    if not isinstance(config, dict):
        return None
    if isinstance(config.get("text_config"), dict):
        config = config["text_config"]
    for name in ("max_position_embeddings", "n_positions", "n_ctx", "model_max_length"):
        value = config.get(name)
        if isinstance(value, int) and not isinstance(value, bool) and 64 <= value <= 2**31 - 1:
            return value
    return None


def _json(path: Path, limit: int):
    with open(path, "rb") as stream:
        if os.fstat(stream.fileno()).st_size > limit:
            raise Unreadable()
        return json.loads(stream.read().decode("utf-8-sig"))


def read(path: str, gguf: bool, launchable: bool = True, quantized: bool = False) -> Profile:
    """ModelMemory.Read for a GGUF file or a Transformers folder."""
    try:
        if not launchable:
            return unknown("This file has no managed serving adapter.")
        if gguf:
            with open(path, "rb") as stream:
                return _gguf(stream, os.fstat(stream.fileno()).st_size, False)
        return _safetensors(Path(path), quantized)
    except (OSError, Unreadable, ValueError, KeyError, TypeError, IndexError, OverflowError, struct.error, UnicodeDecodeError):
        return unknown("Model metadata could not be read safely. Check files and compatibility; no fit claim is made.")


def _safetensors(folder: Path, quantized: bool) -> Profile:
    c = _json(folder / "config.json", 1024 * 1024)
    if not isinstance(c, dict):
        raise Unreadable()
    declared = config_context(c)

    def unavailable(why: str) -> Profile:
        return replace(unknown(why), max_context=declared or 4096, context_declared=declared is not None)
    family = c.get("model_type") if isinstance(c.get("model_type"), str) else ""
    if family in ("t5", "bart", "qwen3_moe", "mixtral"):
        return unavailable("Encoder-decoder and expert-model peaks need a runtime-specific estimate.")
    weights, budget = 0.0, HEADER_LIMIT
    index = folder / "model.safetensors.index.json"
    if index.exists():
        doc = _json(index, 4 * 1024 * 1024)
        files = list(dict.fromkeys(str(v) for v in doc["weight_map"].values()))[:257]
    else:
        files = ["model.safetensors"]
    if not files or len(files) > 256:
        raise Unreadable()
    for name in files:
        if name != os.path.basename(name) or not name.lower().endswith(".safetensors"):
            raise Unreadable()
        with open(folder / name, "rb") as stream:
            length = os.fstat(stream.fileno()).st_size
            size = struct.unpack("<Q", stream.read(8))[0]
            if size == 0 or size > budget or size > max(0, length - 8):
                raise Unreadable()
            budget -= size
            header = json.loads(stream.read(size).decode("utf-8"))
        for tensor_name, t in header.items():
            if tensor_name == "__metadata__":
                continue
            shape = t["shape"]
            if len(shape) > 8:
                raise Unreadable()
            elements = 1.0
            for n in shape:
                if not isinstance(n, int) or n < 0 or n > 1_000_000_000:
                    raise Unreadable()
                elements *= n
            dtype = t.get("dtype") if isinstance(t.get("dtype"), str) else ""
            begin, end = t["data_offsets"][0], t["data_offsets"][1]
            if begin < 0 or end < begin or end > length - 8 - size or not math.isfinite(elements):
                raise Unreadable()
            if dtype in ("F16", "BF16", "F32", "F64"):
                weights += elements * 2
            elif dtype in ("I64", "I32", "I16", "I8", "U8", "U16", "U32", "U64", "BOOL"):
                weights += end - begin
            else:
                raise Unreadable()
    if weights <= 0 or weights > 1e15:
        raise Unreadable()
    layers = _number(c, "num_hidden_layers", _number(c, "n_layer"))
    heads = _number(c, "num_attention_heads", _number(c, "n_head"))
    hidden = _number(c, "hidden_size", _number(c, "n_embd"))
    kv_heads = _number(c, "num_key_value_heads", heads)
    head_dim = _number(c, "head_dim", hidden / heads if heads > 0 else 0)
    capacity = declared or 4096
    if (layers <= 0 or layers > 1000 or heads <= 0 or heads > 1024 or kv_heads <= 0 or kv_heads > heads or head_dim <= 0 or head_dim > 8192
            or hidden <= 0 or hidden > 1_000_000 or _number(c, "vocab_size") > 1_000_000 or _number(c, "intermediate_size") > 10_000_000
            or any(x != math.floor(x) for x in (layers, heads, kv_heads, head_dim, hidden))):
        return unavailable("Attention geometry is missing or outside the supported estimate.")
    workspace = GIB * .75
    if quantized:
        workspace += max(hidden * _number(c, "intermediate_size", hidden * 4) * 4, GIB * .25)
    basis = "Tensor headers, FP16/BF16 activations and full-context KV cache" + ("; packed weights plus temporary dequantization" if quantized else "")
    return Profile(weights, 2 * layers * kv_heads * head_dim * 2, workspace, capacity, basis,
                   workspace_per_token=hidden * 12 + _number(c, "vocab_size") * 4, context_declared=declared is not None)


def gguf_context(prefix: bytes) -> int | None:
    """The declared context of a GGUF from the first bytes of its file, as the Hub inspector reads it."""
    info = _gguf(io.BytesIO(prefix), len(prefix), True)
    return info.max_context if info.context_declared else None


_SCALARS = {0: "<B", 1: "<b", 2: "<H", 3: "<h", 4: "<I", 5: "<i", 6: "<f", 7: "<?", 10: "<Q", 11: "<q", 12: "<d"}


def _gguf(stream, length: int, context_only: bool) -> Profile:
    def take(n: int) -> bytes:
        data = stream.read(n)
        if len(data) != n:
            raise Unreadable()
        return data

    def unpack(fmt: str):
        return struct.unpack(fmt, take(struct.calcsize(fmt)))[0]

    def bound() -> None:
        if stream.tell() > HEADER_LIMIT or stream.tell() > length:
            raise Unreadable()
    if take(4) != b"GGUF" or unpack("<I") not in (2, 3):
        raise Unreadable()
    tensors, count = unpack("<Q"), unpack("<Q")
    if tensors == 0 or tensors > 200_000 or count > 100_000:
        raise Unreadable()

    def text(keep: bool) -> str:
        bound()
        size = unpack("<Q")
        if size > min(HEADER_LIMIT, length - stream.tell()):
            raise Unreadable()
        if keep and size <= 1024:
            return take(size).decode("utf-8", "replace")
        stream.seek(size, os.SEEK_CUR)
        bound()
        return ""

    def value(kind: int, keep: bool, keep_array: bool = False):
        bound()
        if kind == 8:
            return text(keep)
        if kind == 9:
            element, size = unpack("<I"), unpack("<Q")
            if element == 9 or size > 1_000_000:
                raise Unreadable()
            entries = [] if keep_array and size <= 1000 and element in (0, 1, 2, 3, 4, 5, 7, 10, 11) else None
            for _ in range(size):
                entry = value(element, False)
                if entries is not None:
                    entries.append(entry)
            return entries
        if kind not in _SCALARS:
            raise Unreadable()
        result = unpack(_SCALARS[kind])
        bound()
        return result
    values: dict = {}
    for _ in range(count):
        name = text(True)
        kind = unpack("<I")
        inkling = name.startswith("inkling2_loop.")
        keep = (name == "general.architecture" or name.endswith(".block_count") or name.endswith(".embedding_length") or ".attention.head_count" in name
                or name.endswith(".attention.key_length") or name.endswith(".attention.value_length") or name.endswith(".context_length") or ".ssm." in name
                or name.endswith(".full_attention_interval") or name.endswith(".nextn_predict_layers") or name.endswith(".attention.recurrent_layers") or inkling)
        keep_array = inkling and (name.endswith(".attention.head_count_kv") or name.endswith(".attention.sliding_window_pattern"))
        found = value(kind, keep, keep_array)
        if keep:
            values[name] = "unsupported array" if found is None else found
        family = values.get("general.architecture")
        if context_only and isinstance(family, str) and family + ".context_length" in values:
            break
    architecture = values.get("general.architecture") if isinstance(values.get("general.architecture"), str) else ""
    declared = values.get(architecture + ".context_length")
    context_declared = isinstance(declared, (int, float)) and not isinstance(declared, bool) and math.isfinite(declared) and declared >= 64
    capacity = int(min(max(declared, 64), 2**31 - 1)) if context_declared else 4096

    def unavailable(why: str) -> Profile:
        return replace(unknown(why), max_context=capacity, context_declared=context_declared)
    if context_only:
        return unavailable("Only context metadata was read.")
    if architecture not in GGUF_FAMILIES:
        return unavailable("This GGUF architecture needs a runtime-specific memory estimate.")

    def n(name: str, fallback: float = 0) -> float:
        v = values.get(architecture + "." + name)
        if v is None or isinstance(v, (str, bool, list)):
            return fallback
        v = float(v)
        return v if math.isfinite(v) and v > 0 else fallback
    if architecture == "inkling2_loop":
        return _inkling(values, length, capacity, context_declared) or unavailable("The Inkling GGUF is missing usable loop or sliding-window metadata.")
    layers, heads = n("block_count"), n("attention.head_count")
    kv_heads, hidden = n("attention.head_count_kv", heads), n("embedding_length")
    key_length = n("attention.key_length", hidden / heads if heads > 0 else 0)
    value_length = n("attention.value_length", key_length)
    if layers <= 0 or layers > 1000 or kv_heads <= 0 or kv_heads > 1024 or key_length <= 0 or key_length > 8192 or value_length <= 0 or value_length > 8192:
        return unavailable("GGUF attention metadata is insufficient for a fit estimate.")
    if architecture == "qwen35":
        if "qwen35.attention.recurrent_layers" in values:
            return unavailable("Custom recurrent-layer maps need a dedicated estimate.")
        mtp = n("nextn_predict_layers")
        trunk = layers - mtp
        interval = n("full_attention_interval")
        state, inner, groups = n("ssm.state_size"), n("ssm.inner_size"), n("ssm.group_count")
        kernel, rank = n("ssm.conv_kernel"), n("ssm.time_step_rank")
        geometry = (layers, mtp, trunk, interval, state, inner, groups, kernel, rank)
        if (any(x != math.floor(x) for x in geometry) or mtp > 8 or trunk <= 0 or interval < 1 or interval > trunk or state <= 0 or state > 4096
                or inner <= 0 or inner > 1_000_000 or groups <= 0 or groups > 1024 or kernel < 1 or kernel > 64 or rank <= 0 or rank > 1024 or inner != state * rank):
            return unavailable("Qwen hybrid metadata is missing or outside the supported estimate.")
        attention = math.floor(trunk / interval)
        recurrent = trunk - attention
        state_bytes = recurrent * (state * inner + (kernel - 1) * (inner + 2 * groups * state)) * 4 * 2
        return Profile(length, (attention + mtp) * kv_heads * (key_length + value_length) * 2, GIB * .75 + state_bytes, capacity,
                       f"Qwen hybrid: {attention:.0f} full-attention + {recurrent:.0f} recurrent layers; {mtp:.0f} optional prediction blocks budgeted conservatively. "
                       "FP16 KV + two FP32 recurrent-state allowances; one slot, no speculative decoding", context_declared=context_declared)
    return Profile(length, layers * kv_heads * (key_length + value_length) * 2, GIB * .75, capacity,
                   "GGUF file size, FP16 KV cache and bounded prompt batching", context_declared=context_declared)


def _inkling(values: dict, weights: int, capacity: int, declared: bool) -> Profile | None:
    def field(name: str):
        return values.get("inkling2_loop." + name)

    def integer(v) -> int:
        return v if isinstance(v, int) and not isinstance(v, bool) and -2**31 <= v <= 2**31 - 1 else -1
    layers = integer(field("block_count"))
    start, end, passes = integer(field("loop.start")), integer(field("loop.end")), integer(field("loop.count"))
    window = integer(field("attention.sliding_window"))
    key, val = integer(field("attention.key_length")), integer(field("attention.value_length"))
    sliding_key, sliding_val = integer(field("attention.key_length_swa")), integer(field("attention.value_length_swa"))
    if sliding_key == -1:
        sliding_key = key
    if sliding_val == -1:
        sliding_val = val
    inner, conv = integer(field("embedding_length")), integer(field("shortconv.l_cache"))
    pattern = field("attention.sliding_window_pattern")
    if (layers < 1 or layers > 1000 or start < 0 or end <= start or end > layers or passes < 1 or passes > 16 or window < 1 or window > 131072
            or any(x < 1 or x > 8192 for x in (key, val, sliding_key, sliding_val)) or inner < 1 or inner > 65536 or conv < 1 or conv > 256
            or not isinstance(pattern, list) or len(pattern) != layers):
        return None
    heads = field("attention.head_count_kv")
    if isinstance(heads, list) and len(heads) != layers:
        return None
    global_bytes = sliding_bytes = 0.0
    global_visits = sliding_visits = 0
    for layer in range(layers):
        sliding = pattern[layer]
        if not isinstance(sliding, bool):
            return None
        kv_heads = integer(heads[layer] if isinstance(heads, list) else heads)
        if kv_heads < 1 or kv_heads > 1024:
            return None
        visits = passes if start <= layer < end else 1
        if sliding:
            sliding_bytes += 2.0 * visits * kv_heads * (sliding_key + sliding_val)
            sliding_visits += visits
        else:
            global_bytes += 2.0 * visits * kv_heads * (key + val)
            global_visits += visits
    micro_batch, alignment = 128, 256
    sliding_capacity = (window + micro_batch + alignment - 1) // alignment * alignment
    convolution = float(global_visits + sliding_visits) * inner * conv * 4 * 2
    return Profile(weights, global_bytes, GIB + convolution, capacity,
                   f"Inkling loop: {global_visits} full-context and {sliding_visits} sliding-window KV caches, FP16",
                   context_declared=declared, sliding_kv_bytes_per_token=sliding_bytes, sliding_kv_capacity=sliding_capacity, context_alignment=alignment)


def vram_range(profile: Profile, context: int) -> tuple[float, float]:
    tokens = min(context, profile.max_context)
    alignment = profile.context_alignment
    allocated = (tokens + alignment - 1) // alignment * alignment
    cache = profile.kv_bytes_per_token * allocated + profile.sliding_kv_bytes_per_token * min(allocated, profile.sliding_kv_capacity)
    workspace = profile.workspace_bytes + profile.workspace_per_token * allocated
    return ((profile.weight_bytes + cache + workspace) / GIB, (profile.weight_bytes * 1.12 + cache * 1.15 + workspace * 1.5) / GIB)


def gpu_budget(sample: GpuSample | None, now: float) -> tuple[float, float, str | None, str]:
    if sample is None or sample.error is not None or now - sample.at > 15:
        return 0, 0, "Waiting for GPU reading", "A fresh driver reading is needed."
    if len(sample.adapters) != 1 or (not sample.matched_serving_device and os.environ.get("CUDA_VISIBLE_DEVICES")):
        return 0, 0, "Estimate unavailable", "The serving GPU could not be matched to a single driver reading."
    gpu = sample.adapters[0]
    free, total = gpu.free_mib, gpu.total_mib
    if free is None or total is None or not math.isfinite(free) or not math.isfinite(total) or total <= 0 or free < 0 or free > total:
        return 0, 0, "GPU memory unavailable", "The driver did not report usable free memory."
    return free / 1024, max(.5, total / 1024 * .05), None, ""


def assess(profile: Profile | None, sample: GpuSample | None, context: int, now: float | None = None) -> Fit:
    if profile is None:
        return Fit("Estimate unavailable", "Scan the library to read model metadata.")
    if profile.unknown is not None:
        return Fit("Estimate unavailable", profile.unknown)
    low, high = vram_range(profile, context)
    tokens = min(context, profile.max_context)
    span = f"Estimated {low:.1f}–{high:.1f} GiB at {tokens:,} context tokens."
    free, reserve, state, detail = gpu_budget(sample, time.time() if now is None else now)
    if state is not None:
        return Fit(state, span + " " + detail, low, high)
    fit = "Likely fits" if high + reserve <= free else "Tight fit" if low + reserve <= free else "Too large for available VRAM"
    return Fit(fit, f"{span} {free:.1f} GiB free with {reserve:.1f} GiB kept spare.", low, high)


def estimate_gpu_context(profile: Profile | None, sample: GpuSample | None, now: float | None = None) -> ContextFit:
    if profile is None:
        return ContextFit(None, "Scan the library to read model metadata.")
    if profile.unknown is not None:
        return ContextFit(None, profile.unknown)
    free, reserve, state, detail = gpu_budget(sample, time.time() if now is None else now)
    if state is not None:
        return ContextFit(None, detail)
    if profile.max_context < 64 or vram_range(profile, 64)[1] + reserve > free:
        return ContextFit(0, f"No context fits the conservative budget with {free:.1f} GiB free.")
    if not profile.context_declared:
        return ContextFit(None, "This file does not declare a model context limit.")
    low, high = 64, profile.max_context
    while low < high:
        middle = low + (high - low + 1) // 2
        if vram_range(profile, middle)[1] + reserve <= free:
            low = middle
        else:
            high = middle - 1
    tokens = low if low == profile.max_context else low // 1024 * 1024 if low >= 1024 else low // 64 * 64
    return ContextFit(tokens, f"{free:.1f} GiB free with {reserve:.1f} GiB kept spare.")
