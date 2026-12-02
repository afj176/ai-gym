"""Graphics adapters and read-only GPU telemetry. Mirrors GraphicsAdapters.cs and GpuTelemetry.cs.

Windows lists adapters through DXGI. Linux reads the PCI display devices under /sys/class/drm, names them with
nvidia-smi (NVIDIA), rocm-smi or the amdgpu product name (AMD) and the PCI ID database, and reads dedicated memory
from nvidia-smi or amdgpu's mem_info_vram_total. Live readings come from nvidia-smi for NVIDIA, as on Windows, and
from amdgpu's sysfs counters (or rocm-smi) for AMD. Nothing here loads model weights.

Every external command goes through a runner, `(argv, timeout[, env]) -> (exit code, stdout, stderr)`, so checks pass a
fake one and no real tool is needed.
"""
from __future__ import annotations

import csv
import io
import json
import os
import re
import shutil
import subprocess
import time
from dataclasses import dataclass, replace
from pathlib import Path
from typing import Callable

from . import children

NVIDIA, AMD, AMD_APU, INTEL = 0x10DE, 0x1002, 0x1022, 0x8086
SYSFS = Path("/sys/class/drm")
PCI_IDS = (Path("/usr/share/hwdata/pci.ids"), Path("/usr/share/misc/pci.ids"), Path("/usr/share/pci.ids"))
VULKAN_LOADERS = (Path("/usr/lib/x86_64-linux-gnu/libvulkan.so.1"), Path("/usr/lib64/libvulkan.so.1"), Path("/usr/lib/libvulkan.so.1"),
                  Path("/usr/local/lib/libvulkan.so.1"))
OUTPUT_LIMIT = 131072
STALE_SECONDS = 15

Runner = Callable[[list, float], tuple]


class ToolError(OSError):
    """A GPU tool could not run, failed or printed more than allowed."""


def run_tool(argv: list, timeout: float, env: dict | None = None) -> tuple[int, str, str]:
    """Runs a read-only tool with a deadline and bounded output. `env` adds variables, such as LD_LIBRARY_PATH."""
    try:
        done = children.run(argv, capture_output=True, timeout=timeout, stdin=subprocess.DEVNULL, check=False,
                              env={**os.environ, **env} if env else None, cwd=os.path.dirname(argv[0]) or None)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise ToolError("GPU query could not start.") from error
    if len(done.stdout) + len(done.stderr) > 2 * OUTPUT_LIMIT:
        raise ToolError("GPU query output exceeded its limit.")
    return done.returncode, done.stdout.decode("utf-8", "replace"), done.stderr.decode("utf-8", "replace")


@dataclass(frozen=True)
class GraphicsAdapter:
    name: str
    vendor: int
    dedicated_bytes: int
    card: str = ""          # the /sys/class/drm card folder, such as card1
    bus: str = ""           # the PCI address, such as 0000:01:00.0

    @property
    def nvidia(self) -> bool:
        return self.vendor == NVIDIA


@dataclass(frozen=True)
class LlamaDevice:
    id: str
    name: str
    total_mib: float
    free_mib: float


@dataclass(frozen=True)
class GpuReading:
    id: str
    name: str
    load: float | None
    total_mib: float | None
    used_mib: float | None
    free_mib: float | None
    driver: tuple | None = None


@dataclass(frozen=True)
class GpuComputeProcess:
    gpu_id: str
    pid: int
    name: str
    memory_mib: float | None


@dataclass(frozen=True)
class GpuSample:
    at: float
    adapters: tuple = ()
    processes: tuple = ()
    error: str | None = None
    process_error: str | None = None
    matched_serving_device: bool = False


# ---- adapters ----

def _read(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace").strip()
    except OSError:
        return ""


def _hex(text: str) -> int:
    try:
        return int(text, 16)
    except ValueError:
        return 0


def version(text: str) -> tuple | None:
    """A driver version such as 595.71 or 580.82.07, as a tuple of numbers."""
    parts = text.strip().split(".")
    if not parts or not all(p.isdigit() for p in parts) or len(parts) > 4:
        return None
    return tuple(int(p) for p in parts)


def pci_name(vendor: int, device: int, databases=PCI_IDS) -> str:
    """The PCI ID database's vendor and device names, such as "NVIDIA Corporation" and "AD102 [GeForce RTX 4090]"."""
    for database in databases:
        try:
            lines = database.read_text(encoding="utf-8", errors="replace").splitlines()
        except OSError:
            continue
        vendor_name, vendor_key, device_key = "", f"{vendor:04x}", f"\t{device:04x}"
        for line in lines:
            if not vendor_name:
                if line[:4].lower() == vendor_key and line[4:6] == "  ":
                    vendor_name = line[6:].strip()
                continue
            if line and not line.startswith("\t"):
                break
            if line[:5].lower() == device_key and line[5:7] == "  ":
                return _marketing(vendor, vendor_name, line[7:].strip())
        if vendor_name:
            return f"{_vendor_short(vendor, vendor_name)} GPU ({vendor:04x}:{device:04x})"
    return f"{_vendor_short(vendor, '')} GPU ({vendor:04x}:{device:04x})".strip()


def _vendor_short(vendor: int, name: str) -> str:
    return {NVIDIA: "NVIDIA", AMD: "AMD", AMD_APU: "AMD", INTEL: "Intel"}.get(vendor, name.split(" ")[0] if name else "")


def _marketing(vendor: int, vendor_name: str, device_name: str) -> str:
    """"Navi 31 [Radeon RX 7900 XT/7900 XTX]" becomes "AMD Radeon RX 7900 XT"; a name without brackets is kept."""
    found = re.search(r"\[([^\]]+)\]", device_name)
    label = found.group(1).split("/")[0].strip() if found else device_name
    short = _vendor_short(vendor, vendor_name)
    return label if label.lower().startswith(short.lower()) else f"{short} {label}".strip()


def _nvidia_names(run: Runner, tool: str | None) -> dict:
    if not tool:
        return {}
    try:
        code, out, _ = run([tool, "--query-gpu=pci.bus_id,name,memory.total", "--format=csv,noheader,nounits"], 6)
    except ToolError:
        return {}
    if code != 0:
        return {}
    names = {}
    for fields in _rows(out):
        if len(fields) == 3:
            names[_bus(fields[0])] = (fields[1], number(fields[2]))
    return names


def _bus(text: str) -> str:
    """nvidia-smi writes 00000000:01:00.0; sysfs uses 0000:01:00.0."""
    text = text.strip().lower()
    domain, _, rest = text.partition(":")
    return f"{int(domain, 16) if domain else 0:04x}:{rest}" if rest else text


def _amd_names(run: Runner) -> list:
    tool = shutil.which("rocm-smi")
    if not tool:
        return []
    try:
        code, out, _ = run([tool, "--showproductname", "--json"], 6)
        value = json.loads(out) if code == 0 else {}
    except (ToolError, ValueError):
        return []
    found = []
    for key in sorted(value) if isinstance(value, dict) else []:
        card = value[key]
        if isinstance(card, dict) and isinstance(card.get("Card Series"), str):
            found.append(card["Card Series"].strip())
    return found


def detect(sysfs: Path = SYSFS, run: Runner = run_tool, nvidia_smi: str | None | bool = True, pci_ids=PCI_IDS) -> list[GraphicsAdapter]:
    """The PCI display adapters, largest dedicated memory first, as GraphicsAdapters.Detect orders them."""
    try:
        cards = sorted(p for p in sysfs.iterdir() if re.fullmatch(r"card\d+", p.name))
    except OSError:
        return []
    tool = find_tool() if nvidia_smi is True else (nvidia_smi or None)
    nvidia_names = None
    amd_series = None
    adapters, seen = [], set()
    for card in cards:
        device = card / "device"
        vendor = _hex(_read(device / "vendor"))
        if vendor == 0 or not _read(device / "class").startswith("0x03"):
            continue
        try:
            bus = os.path.basename(os.path.realpath(device))
        except OSError:
            bus = ""
        if bus in seen:
            continue
        seen.add(bus)
        product = _hex(_read(device / "device"))
        name, dedicated = "", 0
        vram = _read(device / "mem_info_vram_total")
        if vram.isdigit():
            dedicated = int(vram)
        if vendor == NVIDIA:
            if nvidia_names is None:
                nvidia_names = _nvidia_names(run, tool)
            if bus.lower() in nvidia_names:
                name, total = nvidia_names[bus.lower()]
                dedicated = int(total * 1048576) if total else dedicated
        elif vendor in (AMD, AMD_APU):
            name = _read(device / "product_name")
            if not name:
                if amd_series is None:
                    amd_series = _amd_names(run)
                amd_count = sum(1 for c in cards if _hex(_read(c / "device" / "vendor")) in (AMD, AMD_APU))
                if len(amd_series) == 1 and amd_count == 1:
                    name = amd_series[0]
        name = name or pci_name(vendor, product, pci_ids)
        adapters.append(GraphicsAdapter(name, vendor, dedicated, card.name, bus))
    return sorted(adapters, key=lambda a: a.dedicated_bytes, reverse=True)


def vulkan_available(loaders=VULKAN_LOADERS) -> bool:
    """A system Vulkan loader is present, as vulkan-1.dll is on Windows."""
    if any(p.exists() for p in loaders):
        return True
    import ctypes.util
    return ctypes.util.find_library("vulkan") is not None


_BLACKWELL = re.compile(r"\b(?:RTX\s+50\d\d|RTX\s+PRO\s+\d+.*Blackwell)\b", re.I)


def recommend(adapter: GraphicsAdapter | None, nvidia_driver: tuple | None, vulkan: bool, preference: str | None = None) -> str | None:
    """GraphicsAdapters.Recommend for the Linux builds. CUDA 12.8 supports Blackwell when the driver is 570 or newer."""
    from . import llama_runtime as lr
    if adapter is None:
        return None
    if vulkan and preference == lr.VULKAN:
        return lr.VULKAN
    if adapter.nvidia:
        major = nvidia_driver[0] if nvidia_driver else 0
        older_cuda = major >= 525 and (major >= 570 or not _BLACKWELL.search(adapter.name))
        if older_cuda and preference == lr.CUDA12:
            return lr.CUDA12
        if major >= 580:
            return lr.CUDA13
        if older_cuda:
            return lr.CUDA12
    return lr.VULKAN if vulkan else None


_DRIVER_TAG = re.compile(r"\s*\((?:[^)]*\b(?:RADV|ANV|NVK|HASVK|Mesa|LLVM|llvmpipe)\b[^)]*)\)\s*$", re.I)


def key(name: str) -> str:
    """Names compare without (R), (TM), spacing, punctuation or a Mesa driver tag such as "(RADV NAVI31)"."""
    name = _DRIVER_TAG.sub("", name)
    name = re.sub(r"\((?:R|TM)\)", "", name, flags=re.I)
    return "".join(c for c in name if c.isalnum()).upper()


def match_name(name: str, names) -> str | None:
    wanted = key(name)
    matches = [candidate for candidate in names if key(candidate) == wanted][:2]
    return matches[0] if len(matches) == 1 else None


_DEVICE_LINE = re.compile(r"^\s*(?P<id>(?:CUDA|Vulkan|ROCm|HIP|SYCL|OpenCL|MUSA)\d+)\s*:\s*(?P<name>.+?)\s*\((?P<total>\d+)\s+MiB,\s*(?P<free>\d+)\s+MiB free\)\s*$", re.M)


def parse_llama_devices(output: str) -> list[LlamaDevice]:
    return [LlamaDevice(m.group("id"), m.group("name").strip(), float(m.group("total")), float(m.group("free"))) for m in _DEVICE_LINE.finditer(output)]


def select_device(devices: list[LlamaDevice], adapter: GraphicsAdapter | None, backend: str | None, sole: bool = False) -> LlamaDevice | None:
    """The llama.cpp device for the chosen adapter. `sole` accepts the one device of the backend when the chosen
    adapter is the only GPU, because Linux drivers may name a device differently from its PCI name."""
    from . import llama_runtime as lr

    def wanted(device: LlamaDevice) -> bool:
        if backend == lr.VULKAN:
            return device.id.startswith("Vulkan")
        if backend in (lr.CUDA13, lr.CUDA12):
            return device.id.startswith("CUDA")
        return True
    candidates = [d for d in devices if wanted(d)]
    if adapter is None:
        return max(candidates, key=lambda d: d.total_mib, default=None)
    match = match_name(adapter.name, [d.name for d in candidates])
    if match is None:
        return candidates[0] if sole and len(candidates) == 1 else None
    return next(d for d in candidates if d.name == match)


def reported_budget(device: LlamaDevice) -> GpuSample | None:
    """Drivers without VK_EXT_memory_budget report heap size as both total and free, which is not a reading."""
    if device.total_mib <= 0 or device.free_mib < 0 or device.free_mib >= device.total_mib:
        return None
    return GpuSample(time.time(), (GpuReading(device.id, device.name, None, device.total_mib, None, device.free_mib),), (), None, None, True)


# ---- telemetry ----

def find_tool() -> str | None:
    found = shutil.which("nvidia-smi")
    if found:
        return found
    for candidate in ("/usr/bin/nvidia-smi", "/usr/local/bin/nvidia-smi", "/opt/nvidia/bin/nvidia-smi"):
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def number(value: str) -> float | None:
    try:
        n = float(value.strip())
    except ValueError:
        return None
    return n if n == n and n not in (float("inf"),) and n >= 0 else None


def _rows(text: str) -> list[list[str]]:
    rows = []
    for line in text.split("\n"):
        line = line.strip()
        if not line:
            continue
        if line.count('"') % 2:
            raise ValueError("Malformed GPU CSV quoting.")
        rows.append([f.strip() for f in next(csv.reader(io.StringIO(line), skipinitialspace=True))])
    return rows


def parse_adapters(text: str) -> list[GpuReading]:
    readings = []
    for row in _rows(text):
        if len(row) not in (7, 8) or not row[1]:
            raise ValueError("Malformed GPU telemetry.")
        load = number(row[3])
        readings.append(GpuReading(row[1], row[2], load if load is not None and load <= 100 else None, number(row[4]), number(row[5]),
                                   number(row[6]), version(row[7]) if len(row) == 8 else None))
    return readings


def parse_processes(text: str) -> list[GpuComputeProcess]:
    found = []
    for row in _rows(text):
        if len(row) != 4 or not row[1].isdigit() or int(row[1]) <= 0:
            raise ValueError("Malformed GPU process telemetry.")
        found.append(GpuComputeProcess(row[0], int(row[1]), os.path.basename(row[2]), number(row[3])))
    return found


def read(include_processes: bool = True, timeout: float = 3, run: Runner = run_tool, tool: str | None | bool = True) -> GpuSample:
    """GpuTelemetry.Read: one nvidia-smi reading of every NVIDIA GPU, with compute processes when asked."""
    tool = find_tool() if tool is True else (tool or None)
    if not tool:
        return GpuSample(time.time(), error="NVIDIA telemetry unavailable. Install or update your NVIDIA driver to provide nvidia-smi.")
    try:
        code, out, _ = run([tool, "--query-gpu=index,uuid,name,utilization.gpu,memory.total,memory.used,memory.free,driver_version",
                            "--format=csv,noheader,nounits"], timeout)
        if code != 0:
            raise ToolError("GPU driver query failed.")
        adapters = tuple(parse_adapters(out))
        at = time.time()
        if not adapters:
            return GpuSample(at, error="No NVIDIA GPUs reported by the driver.")
        if not include_processes:
            return GpuSample(at, adapters)
        try:
            code, out, _ = run([tool, "--query-compute-apps=gpu_uuid,pid,process_name,used_gpu_memory", "--format=csv,noheader,nounits"], timeout)
            if code != 0:
                raise ToolError("GPU driver query failed.")
            return GpuSample(at, adapters, tuple(parse_processes(out)))
        except (ToolError, ValueError):
            return GpuSample(at, adapters, (), None, "Compute process details unavailable from the driver.")
    except (ToolError, ValueError):
        return GpuSample(time.time(), error="GPU reading unavailable. The driver query failed or timed out; retrying automatically.")


def read_amd(adapter: GraphicsAdapter, sysfs: Path = SYSFS, run: Runner = run_tool) -> GpuSample | None:
    """An AMD reading from amdgpu's counters (VRAM total and used, busy percent), or rocm-smi when they are missing."""
    device = sysfs / adapter.card / "device" if adapter.card else None
    total = used = load = None
    if device is not None:
        t, u, b = _read(device / "mem_info_vram_total"), _read(device / "mem_info_vram_used"), _read(device / "gpu_busy_percent")
        if t.isdigit() and u.isdigit():
            total, used = int(t) / 1048576, int(u) / 1048576
            load = float(b) if b.isdigit() and int(b) <= 100 else None
    if total is None:
        tool = shutil.which("rocm-smi")
        if not tool:
            return None
        try:
            code, out, _ = run([tool, "--showmeminfo", "vram", "--showuse", "--json"], 3)
            value = json.loads(out) if code == 0 else {}
        except (ToolError, ValueError):
            return None
        cards = [v for v in value.values() if isinstance(v, dict)] if isinstance(value, dict) else []
        if len(cards) != 1:
            return None
        card = cards[0]
        t, u = number(str(card.get("VRAM Total Memory (B)", ""))), number(str(card.get("VRAM Total Used Memory (B)", "")))
        if t is None or u is None:
            return None
        total, used = t / 1048576, u / 1048576
        busy = number(str(card.get("GPU use (%)", "")))
        load = busy if busy is not None and busy <= 100 else None
    if not total or used > total:
        return None
    reading = GpuReading(adapter.card or adapter.bus or adapter.name, adapter.name, load, total, used, total - used)
    return GpuSample(time.time(), (reading,), (), None, "Per-process readings are unavailable for this GPU.", True)


def read_vulkan(runtime: str, adapter: GraphicsAdapter, sole: bool = False, run: Runner = run_tool) -> GpuSample | None:
    """GpuTelemetry.ReadVulkan: the memory budget llama.cpp's Vulkan build reports for the adapter."""
    from . import llama_runtime as lr
    try:
        code, out, err = run([runtime, "--list-devices"], 3, lr.environment(runtime))
    except ToolError:
        return None
    if code != 0:
        return None
    device = select_device(parse_llama_devices(out + "\n" + err), adapter, lr.VULKAN, sole)
    return reported_budget(device) if device else None


def for_device(sample: GpuSample | None, name: str) -> GpuSample | None:
    """The reading of one named GPU, marked as the serving device."""
    if sample is None or sample.error is not None:
        return None
    match = match_name(name, [a.name for a in sample.adapters])
    if match is None:
        return None
    return replace(sample, adapters=(next(a for a in sample.adapters if a.name == match),), matched_serving_device=True)


def system_memory(meminfo: Path = Path("/proc/meminfo")) -> tuple[int, int] | None:
    """(total, available) bytes of system RAM, which integrated graphics share."""
    values = {}
    for line in _read(meminfo).splitlines():
        name, _, rest = line.partition(":")
        parts = rest.split()
        if len(parts) >= 1 and parts[0].isdigit():
            values[name] = int(parts[0]) * (1024 if len(parts) > 1 and parts[1] == "kB" else 1)
    if "MemTotal" not in values:
        return None
    return values["MemTotal"], values.get("MemAvailable", values.get("MemFree", 0))
