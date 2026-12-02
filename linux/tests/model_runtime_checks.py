"""Checks for GPU detection and telemetry, memory estimates, the managed llama.cpp and Python runtimes and the
Start & connect flow: run `python3 linux/tests/model_runtime_checks.py`.

Ports the GPU, memory and runtime parts of windows/tests/AiGym.ModelChecks. Every tool, download and process is a
fake with canned answers: no network, no GPU driver and no model server is used.
"""
from __future__ import annotations

import hashlib
import io
import json
import os
import struct
import sys
import tarfile
import tempfile
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

from aigym import gpu, llama_runtime, memory, models, store, training, web  # noqa: E402
from aigym import python_runtime as pyrt  # noqa: E402

checks = 0


def check(ok: bool, name: str) -> None:
    global checks
    if not ok:
        raise SystemExit("FAIL " + name)
    print("PASS " + name)
    checks += 1


def refuse(action, name: str, kinds=(OSError, ValueError, RuntimeError)) -> BaseException:
    try:
        action()
    except kinds as error:
        check(True, name)
        return error
    raise SystemExit("FAIL expected refusal: " + name)


class Runner:
    """A fake tool runner: answers by the tool's file name and first argument."""

    def __init__(self, answers: dict) -> None:
        self.answers = answers
        self.calls: list[tuple[list, dict | None]] = []

    def __call__(self, argv, timeout, env=None):
        self.calls.append((list(argv), env))
        key = (os.path.basename(argv[0]), argv[1] if len(argv) > 1 else "")
        answer = self.answers.get(key) or self.answers.get(os.path.basename(argv[0]))
        if answer is None:
            raise gpu.ToolError("GPU query could not start.")
        return answer(argv) if callable(answer) else answer


class Fake:
    """A transport with canned answers keyed by URL: (status, body, location[, headers])."""

    def __init__(self, answers: dict) -> None:
        self.answers = answers
        self.requests: list[tuple[str, dict]] = []

    def __call__(self, url, headers, timeout):
        self.requests.append((url, dict(headers)))
        answer = self.answers.get(url, (404, b"", None))
        status, body, location = answer[:3]
        stream = io.BytesIO(body)
        return web.Reply(status, location, len(body), stream.read, lambda: None, answer[3] if len(answer) > 3 else {})


SMI = ("0, GPU-aaaa, NVIDIA GeForce RTX 5090 Laptop GPU, 7, 24463, 1094, 23369, 595.71\n"
       "1, GPU-bbbb, \"NVIDIA RTX A2000, 12GB\", [N/A], 12282, 0, 12282, 595.71\n")
PROCESSES = "GPU-aaaa, 4242, /usr/bin/llama-server, 900\nGPU-aaaa, 4243, python3, [N/A]\n"


def gpu_checks(root: Path) -> None:
    readings = gpu.parse_adapters(SMI)
    check(len(readings) == 2 and readings[0].free_mib == 23369 and readings[0].load == 7 and readings[0].driver == (595, 71)
          and readings[1].name == "NVIDIA RTX A2000, 12GB" and readings[1].load is None, "nvidia-smi readings parse, including quoted names and [N/A]")
    processes = gpu.parse_processes(PROCESSES)
    check(processes[0].name == "llama-server" and processes[0].memory_mib == 900 and processes[1].memory_mib is None, "compute processes parse")
    refuse(lambda: gpu.parse_adapters("0, , name, 1, 2, 3, 4"), "a reading without a GPU id is refused")
    refuse(lambda: gpu.parse_processes("GPU-aaaa, -4, x, 1"), "a process without a valid PID is refused")

    smi = Runner({("nvidia-smi", "--query-gpu=index,uuid,name,utilization.gpu,memory.total,memory.used,memory.free,driver_version"): (0, SMI, ""),
                  ("nvidia-smi", "--query-compute-apps=gpu_uuid,pid,process_name,used_gpu_memory"): (0, PROCESSES, "")})
    sample = gpu.read(True, 3, smi, "/usr/bin/nvidia-smi")
    check(sample.error is None and len(sample.adapters) == 2 and len(sample.processes) == 2, "telemetry reads adapters and processes")
    check(gpu.read(False, 3, smi, "/usr/bin/nvidia-smi").processes == () and len(smi.calls) == 3, "processes are only read when asked")
    check(gpu.read(True, 3, smi, None).error.startswith("NVIDIA telemetry unavailable"), "a missing nvidia-smi says how to get it")
    failing = Runner({"nvidia-smi": (9, "", "driver failure")})
    check(gpu.read(True, 3, failing, "/usr/bin/nvidia-smi").error.startswith("GPU reading unavailable"), "a failed driver query retries rather than failing")
    partial = Runner({("nvidia-smi", "--query-gpu=index,uuid,name,utilization.gpu,memory.total,memory.used,memory.free,driver_version"): (0, SMI, "")})
    check(gpu.read(True, 3, partial, "/usr/bin/nvidia-smi").process_error == "Compute process details unavailable from the driver.",
          "process details can be missing without losing the reading")
    matched = gpu.for_device(sample, "NVIDIA GeForce RTX 5090 Laptop GPU")
    check(matched is not None and len(matched.adapters) == 1 and matched.matched_serving_device, "a reading is narrowed to the serving GPU")

    # A sysfs tree with an NVIDIA, an AMD and an Intel display device, plus a connector entry.
    sysfs = root / "sys" / "class" / "drm"
    devices = root / "sys" / "devices" / "pci0000:00"
    def card(n: int, bus: str, vendor: int, device: int, extra: dict) -> None:
        folder = devices / bus
        folder.mkdir(parents=True)
        for name, value in {"vendor": f"0x{vendor:04x}", "device": f"0x{device:04x}", "class": "0x030000", **extra}.items():
            (folder / name).write_text(value + "\n")
        (sysfs / f"card{n}").mkdir(parents=True)
        os.symlink(folder, sysfs / f"card{n}" / "device")
    card(0, "0000:00:02.0", 0x8086, 0xA7A0, {})
    card(1, "0000:01:00.0", 0x10DE, 0x2B85, {})
    card(2, "0000:03:00.0", 0x1002, 0x744C, {"product_name": "AMD Radeon RX 7900 XTX", "mem_info_vram_total": str(24 << 30),
                                              "mem_info_vram_used": str(6 << 30), "gpu_busy_percent": "12"})
    (sysfs / "card1-DP-1").mkdir()
    ids = root / "pci.ids"
    ids.write_text("10de  NVIDIA Corporation\n\t2b85  GB202 [GeForce RTX 5090]\n8086  Intel Corporation\n\ta7a0  Raptor Lake-P [Iris Xe Graphics]\n")
    names = Runner({("nvidia-smi", "--query-gpu=pci.bus_id,name,memory.total"): (0, "00000000:01:00.0, NVIDIA GeForce RTX 5090, 32607\n", "")})
    found = gpu.detect(sysfs, names, "/usr/bin/nvidia-smi", (ids,))
    check([a.name for a in found] == ["NVIDIA GeForce RTX 5090", "AMD Radeon RX 7900 XTX", "Intel Iris Xe Graphics"]
          and found[0].dedicated_bytes == 32607 * 1048576 and found[1].card == "card2" and found[2].dedicated_bytes == 0,
          "adapters come from sysfs, named by nvidia-smi, amdgpu and the PCI database, largest memory first")
    check({a.name for a in gpu.detect(sysfs, Runner({}), None, (ids,))} == {"NVIDIA GeForce RTX 5090", "AMD Radeon RX 7900 XTX", "Intel Iris Xe Graphics"},
          "without nvidia-smi the PCI database still names the GPU")
    check(gpu.detect(root / "missing", names) == [], "no DRM devices means no adapters")
    amd = gpu.read_amd(found[1], sysfs)
    check(amd is not None and amd.adapters[0].total_mib == 24576 and amd.adapters[0].used_mib == 6144 and amd.adapters[0].load == 12
          and amd.matched_serving_device, "AMD memory and load come from amdgpu's counters")
    meminfo = root / "meminfo"
    meminfo.write_text("MemTotal:       32768000 kB\nMemFree:         1000 kB\nMemAvailable:   16384000 kB\n")
    check(gpu.system_memory(meminfo) == (32768000 * 1024, 16384000 * 1024), "system memory comes from /proc/meminfo")

    nvidia = gpu.GraphicsAdapter("NVIDIA GeForce RTX 5090 Laptop GPU", gpu.NVIDIA, 24 << 30)
    radeon = gpu.GraphicsAdapter("AMD Radeon RX 7900 XTX", gpu.AMD, 24 << 30)
    intel = gpu.GraphicsAdapter("Intel(R) Graphics", gpu.INTEL, 128 << 20)
    ampere = gpu.GraphicsAdapter("NVIDIA GeForce RTX 3080", gpu.NVIDIA, 10 << 30)
    check(gpu.recommend(nvidia, (595, 71), True) == llama_runtime.CUDA13 and gpu.recommend(nvidia, (555, 85), True) == llama_runtime.VULKAN
          and gpu.recommend(nvidia, (575, 64), True) == llama_runtime.CUDA12 and gpu.recommend(ampere, (555, 85), True) == llama_runtime.CUDA12
          and gpu.recommend(ampere, (510, 1), True) == llama_runtime.VULKAN,
          "GPU recommendation follows the driver generation; CUDA 12.8 needs 570+ on Blackwell")
    check(gpu.recommend(radeon, None, True) == llama_runtime.VULKAN and gpu.recommend(intel, None, True) == llama_runtime.VULKAN
          and gpu.recommend(intel, None, False) is None and gpu.recommend(nvidia, (595, 71), True, llama_runtime.VULKAN) == llama_runtime.VULKAN,
          "Vulkan covers AMD, Intel and other vendors and requires a system Vulkan loader")
    devices_out = gpu.parse_llama_devices("Available devices:\n  Vulkan0: Intel Graphics (37025 MiB, 37025 MiB free)\n"
                                          "  Vulkan1: NVIDIA GeForce RTX 5090 Laptop GPU (24137 MiB, 23369 MiB free)\n"
                                          "  Vulkan2: AMD Radeon RX 7900 XTX (RADV NAVI31) (24560 MiB, 20000 MiB free)\n")
    check(gpu.select_device(devices_out, nvidia, llama_runtime.VULKAN).id == "Vulkan1" and gpu.select_device(devices_out, intel, llama_runtime.VULKAN).id == "Vulkan0"
          and gpu.select_device(devices_out, radeon, llama_runtime.VULKAN).id == "Vulkan2" and gpu.select_device(devices_out, nvidia, llama_runtime.CUDA13) is None,
          "the device probe binds the chosen adapter to llama.cpp's device, ignoring Mesa's driver tag")
    other = gpu.GraphicsAdapter("AMD Radeon Graphics", gpu.AMD, 512 << 20)
    single = gpu.parse_llama_devices("  Vulkan0: AMD Radeon 780M (RADV PHOENIX) (16000 MiB, 15000 MiB free)\n")
    check(gpu.select_device(single, other, llama_runtime.VULKAN) is None and gpu.select_device(single, other, llama_runtime.VULKAN, sole=True).id == "Vulkan0",
          "a differently named device is accepted only when it is the one GPU")
    check(gpu.reported_budget(devices_out[0]) is None and gpu.reported_budget(devices_out[1]).adapters[0].free_mib == 23369,
          "Vulkan heap size alone cannot masquerade as current free memory")
    vulkan = Runner({("llama-server", "--list-devices"): (0, "  Vulkan0: NVIDIA GeForce RTX 5090 Laptop GPU (24137 MiB, 20000 MiB free)\n", "")})
    budget = gpu.read_vulkan("/opt/llama/llama-server", nvidia, run=vulkan)
    check(budget.adapters[0].free_mib == 20000 and "LD_LIBRARY_PATH" in vulkan.calls[0][1], "the Vulkan budget is read with the runtime's libraries")


def write_inkling(path: Path) -> None:
    """The fixture Windows uses: the published Inkling metadata layout, no weights."""
    out = io.BytesIO()

    def text(value: str) -> None:
        data = value.encode("utf-8")
        out.write(struct.pack("<Q", len(data)) + data)

    def scalar(name: str, value: int) -> None:
        text("inkling2_loop." + name)
        out.write(struct.pack("<II", 4, value))
    out.write(b"GGUF" + struct.pack("<IQQ", 3, 1, 13))
    text("general.architecture")
    out.write(struct.pack("<I", 8))
    text("inkling2_loop")
    for name, value in (("block_count", 24), ("context_length", 1048576), ("embedding_length", 2304), ("attention.key_length", 128),
                        ("attention.value_length", 128), ("attention.sliding_window", 1024), ("shortconv.l_cache", 4), ("loop.start", 6),
                        ("loop.end", 18), ("loop.count", 3)):
        scalar(name, value)
    text("inkling2_loop.attention.head_count_kv")
    out.write(struct.pack("<IIQ", 9, 4, 24) + struct.pack("<24I", *([8] * 24)))
    text("inkling2_loop.attention.sliding_window_pattern")
    out.write(struct.pack("<IIQ", 9, 7, 24) + bytes(1 if i % 6 != 5 else 0 for i in range(24)))
    path.write_bytes(out.getvalue())


def memory_checks(root: Path) -> None:
    check(memory.context_choices(None) == [0], "unknown model context offers Auto")
    check(memory.context_choices(6000, 3072) == [0, 1024, 2048, 3072, 4096, 6000], "model context presets include the exact limit and fit recommendation")
    check(memory.automatic_context(512) == 512 and memory.automatic_context(None) == 2048, "automatic launch context honors small limits")
    check(memory.config_context({"text_config": {"max_position_embeddings": 16384}}) == 16384 and
          memory.config_context({"text_config": {"model_max_length": 1048576}}) == 1048576, "nested model configs keep their declared context")
    file = root / "loop-cache.gguf"
    write_inkling(file)
    inkling = memory.read(str(file), True)
    check(memory.gguf_context(file.read_bytes()) == 1048576, "the GGUF context is read from the file's first bytes")
    from dataclasses import replace
    inkling = replace(inkling, weight_bytes=17627940768)
    check(inkling.unknown is None and inkling.max_context == 1048576 and inkling.kv_bytes_per_token == 32768
          and inkling.sliding_kv_bytes_per_token == 163840 and inkling.sliding_kv_capacity == 1280,
          "Inkling GGUF counts full and sliding cache visits across the loop")
    saved = os.environ.pop("CUDA_VISIBLE_DEVICES", None)
    try:
        at = time.time()

        def sample(free: float) -> gpu.GpuSample:
            return gpu.GpuSample(at, (gpu.GpuReading("fixture-gpu", "24 GiB GPU", None, 24463, 24463 - free, free),))
        full = sample(24137)
        fit = memory.estimate_gpu_context(inkling, full, at)
        check(fit.tokens is not None and 32768 < fit.tokens < 131072 and memory.assess(inkling, full, fit.tokens, at).state == "Likely fits"
              and memory.assess(inkling, full, fit.tokens + 1024, at).state != "Likely fits",
              "Auto selects the largest rounded context within the same conservative VRAM fit estimate")
        check(memory.assess(inkling, full, inkling.max_context, at).state == "Too large for available VRAM",
              "the declared million-token maximum remains separate from current GPU fit")
        reduced = memory.estimate_gpu_context(inkling, sample(23000), at).tokens
        check(reduced is not None and 0 < reduced < fit.tokens, "Auto adjusts to less free memory")
        check(memory.estimate_gpu_context(inkling, sample(19000), at).tokens == 0 and memory.estimate_gpu_context(inkling, full, at + 16).tokens is None,
              "insufficient VRAM and stale telemetry produce separate outcomes")
        multiple = gpu.GpuSample(at, (full.adapters[0], replace(full.adapters[0], id="other-gpu")))
        check(memory.estimate_gpu_context(inkling, multiple, at).tokens is None
              and memory.estimate_gpu_context(replace(inkling, context_declared=False), full, at).tokens is None,
              "Auto makes no fit claim for ambiguous GPUs or undeclared context limits")
        check(memory.estimate_gpu_context(replace(inkling, max_context=4097), full, at).tokens == 4097, "Auto preserves an exact model limit when it fits")
    finally:
        if saved is not None:
            os.environ["CUDA_VISIBLE_DEVICES"] = saved
    folder = root / "tiny-llama"
    folder.mkdir()
    (folder / "config.json").write_text(json.dumps({"model_type": "llama", "num_hidden_layers": 2, "num_attention_heads": 4, "num_key_value_heads": 2,
                                                    "hidden_size": 64, "vocab_size": 100, "intermediate_size": 128, "max_position_embeddings": 8192}))
    header = json.dumps({"embed": {"dtype": "BF16", "shape": [100, 64], "data_offsets": [0, 12800]},
                         "scale": {"dtype": "I8", "shape": [16], "data_offsets": [12800, 12816]}}).encode()
    (folder / "model.safetensors").write_bytes(struct.pack("<Q", len(header)) + header + bytes(12816))
    tiny = memory.read(str(folder), False)
    check(tiny.unknown is None and tiny.weight_bytes == 12816 and tiny.kv_bytes_per_token == 2 * 2 * 2 * 16 * 2 and tiny.max_context == 8192,
          "safetensors headers give weights and KV size without reading tensors")
    check(memory.read(str(root / "missing"), False).unknown is not None and memory.read(str(file), True, launchable=False).unknown is not None,
          "unreadable metadata makes no fit claim")


def tarball(entries: list[tuple]) -> bytes:
    """A .tar.gz from (name, data | None for a folder | ("link", target))."""
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w:gz") as tar:
        for name, data in entries:
            info = tarfile.TarInfo(name)
            if data is None:
                info.type = tarfile.DIRTYPE
                info.mode = 0o755
                tar.addfile(info)
            elif isinstance(data, tuple):
                info.type = tarfile.SYMTYPE
                info.linkname = data[1]
                tar.addfile(info)
            else:
                info.size = len(data)
                info.mode = 0o755
                tar.addfile(info, io.BytesIO(data))
    return out.getvalue()


def llama_checks(root: Path) -> None:
    check(llama_runtime.download_size(llama_runtime.VULKAN) == 37090227 and llama_runtime.archive_names(llama_runtime.CUDA13) ==
          ["llama-b12716-bin-ubuntu-cuda-13.5-x64.tar.gz", "cudart-llama-b12716-bin-ubuntu-cuda-13.5-x64.tar.gz"],
          "each build downloads only its own pinned archives, with the CUDA runtime for CUDA builds")
    check(all(n in llama_runtime.manifest()["Assets"] for b in llama_runtime.BACKENDS for n in llama_runtime.archive_names(b)), "every Linux build is pinned")
    managed = {"Locations": [], "LlamaServer": "", "Python": "", "IncludeCommon": False}
    custom_path = root / "custom" / "llama-server"
    custom_path.parent.mkdir()
    custom_path.write_text("")
    custom = dict(managed, LlamaServer=str(custom_path))
    check(llama_runtime.uses_managed(managed) and not llama_runtime.uses_managed(custom) and llama_runtime.resolve(custom, True) == str(custom_path)
          and llama_runtime.uses_managed(dict(custom, UseManagedLlama=True)), "a saved path is the custom runtime unless managed is chosen")
    cuda = llama_runtime.root() / f"{llama_runtime.tag()}-{llama_runtime.CUDA13}"
    cuda.mkdir(parents=True)
    (cuda / "llama-server").write_text("")
    check(llama_runtime.resolve(managed, True) == "", "a partial or unverified runtime is unavailable")
    (cuda / "verified.json").write_text("{}")
    check(llama_runtime.resolve(managed, True) == str(cuda / "llama-server") and llama_runtime.resolve(managed, False) == "",
          "a verified managed CUDA build is independent from the CPU build")
    staging = root / "unsafe"
    staging.mkdir()
    for entries, name in (([("../outside.txt", b"x")], "an archive that escapes staging is refused"),
                          ([("/etc/x", b"x")], "an absolute archive path is refused"),
                          ([("bin", None), ("bin/libx.so", ("link", "../../outside"))], "a link that leaves staging is refused")):
        archive = root / "unsafe.tar.gz"
        archive.write_bytes(tarball(entries))
        refuse(lambda a=archive: llama_runtime.extract(a, staging), name)
    archive = root / "ok.tar.gz"
    archive.write_bytes(tarball([("llama-b1", None), ("llama-b1/llama-server", b"#!"), ("llama-b1/libggml.so.0", b"so"),
                                 ("llama-b1/libggml.so", ("link", "libggml.so.0"))]))
    good = root / "good"
    good.mkdir()
    llama_runtime.extract(archive, good)
    check((good / "llama-server").is_file() and os.readlink(good / "libggml.so") == "libggml.so.0" and not (good / "llama-b1").exists(),
          "the single top folder is dropped and links inside the archive are kept")

    # A full install against a canned GitHub release, with a pinned manifest for the fake archives.
    server = tarball([("llama-b9", None), ("llama-b9/llama-server", b"#!/bin/sh\n"), ("llama-b9/libllama.so", b"so")])
    runtime_lib = tarball([("libcudart.so.13", b"cudart")])
    fake_manifest = {"Tag": "b9", "Assets": {
        "llama-b9-bin-ubuntu-cuda-12.8-x64.tar.gz": {"Size": len(server), "Sha256": hashlib.sha256(server).hexdigest()},
        "cudart-llama-b9-bin-ubuntu-cuda-12.8-x64.tar.gz": {"Size": len(runtime_lib), "Sha256": hashlib.sha256(runtime_lib).hexdigest()},
        "llama-b9-bin-ubuntu-x64.tar.gz": {"Size": len(server), "Sha256": hashlib.sha256(server).hexdigest()},
        "llama-b9-bin-ubuntu-vulkan-x64.tar.gz": {"Size": len(server), "Sha256": "0" * 64}}}
    real_manifest = llama_runtime.manifest
    llama_runtime.manifest = lambda: fake_manifest
    try:
        release = "https://github.com/ggml-org/llama.cpp/releases/download/b9/"
        storage = "https://release-assets.githubusercontent.com/"
        transport = Fake({release + "llama-b9-bin-ubuntu-cuda-12.8-x64.tar.gz": (302, b"", storage + "a"), storage + "a": (200, server, None),
                          release + "cudart-llama-b9-bin-ubuntu-cuda-12.8-x64.tar.gz": (200, runtime_lib, None),
                          release + "llama-b9-bin-ubuntu-x64.tar.gz": (302, b"", "https://example.com/llama.tar.gz"),
                          release + "llama-b9-bin-ubuntu-vulkan-x64.tar.gz": (200, server, None)})
        devices = Runner({("llama-server", "--list-devices"): (0, "  CUDA0: NVIDIA GeForce RTX 3080 (10240 MiB, 9000 MiB free)\n", "")})
        messages: list[str] = []
        path = llama_runtime.install(llama_runtime.CUDA12, messages.append, None, transport, devices)
        folder = llama_runtime.root() / "b9-cuda-12.8"
        check(path == str(folder / "llama-server") and (folder / "libcudart.so.13").is_file()
              and json.loads((folder / "verified.json").read_text()) == {"Tag": "b9", "Backend": "cuda-12.8"},
              "the CUDA build and its runtime are downloaded through GitHub's redirect, verified, unpacked and published")
        check(any(m.startswith("Extracting verified") for m in messages) and "LD_LIBRARY_PATH" in devices.calls[0][1]
              and not any(p.name.startswith("b9-cuda-12.8.partial") for p in llama_runtime.root().iterdir()),
              "installation reports progress, checks the GPU with its libraries and leaves no staging folder")
        refuse(lambda: llama_runtime.install(llama_runtime.CPU, messages.append, None, transport, devices), "a download that redirects outside GitHub is refused")
        error = refuse(lambda: llama_runtime.install(llama_runtime.VULKAN, messages.append, None, transport, devices), "an archive that does not match its pin is refused")
        check("pinned size and SHA-256" in str(error) and llama_runtime.installed(llama_runtime.VULKAN) is None, "a refused archive installs nothing")
        no_gpu = Runner({("llama-server", "--list-devices"): (0, "Available devices:\n", "")})
        shutil_rm(llama_runtime.root() / "b9-cuda-12.8")
        error = refuse(lambda: llama_runtime.install(llama_runtime.CUDA12, messages.append, None, transport, no_gpu), "a build that cannot see a GPU is not published")
        check("could not start a GPU" in str(error), "a GPU build that finds no device says to update the driver")
        stop = threading.Event()
        stop.set()
        refuse(lambda: llama_runtime.install(llama_runtime.CUDA12, messages.append, stop, transport, devices), "a cancelled install stops", (web.Cancelled,))
    finally:
        llama_runtime.manifest = real_manifest


def shutil_rm(path: Path) -> None:
    import shutil
    shutil.rmtree(path, ignore_errors=True)


class Processes:
    """A fake process runner for uv, Check-PythonRuntime.py and the quantized setup."""

    def __init__(self, device: str = "cuda:0", name: str = "NVIDIA GeForce RTX 3080", fail_probe: str | None = None) -> None:
        self.device, self.name, self.fail_probe = device, name, fail_probe
        self.calls: list[list] = []

    def __call__(self, argv, log, seconds, overrides, cancel):
        self.calls.append(list(argv))
        log.write_text("")
        if "venv" in argv:
            stage = Path(argv[-1])
            (stage / "bin").mkdir(parents=True)
            (stage / "bin" / "python").write_text("#!")
            os.chmod(stage / "bin" / "python", 0o755)
            return 0
        if "pip" in argv:
            return 0
        if any(str(a).endswith("Check-PythonRuntime.py") for a in argv):
            backend = argv[argv.index("--backend") + 1]
            result = Path(argv[argv.index("--result") + 1])
            if self.fail_probe and self.fail_probe in argv[0]:
                result.write_text(json.dumps({"Error": "PyTorch found no GPU for this backend."}))
                return 1
            device = "cpu" if backend == "cpu" else self.device
            result.write_text(json.dumps({"Device": device, "DeviceName": "CPU" if backend == "cpu" else self.name, "FreeBytes": 9 << 30,
                                          "TotalBytes": 10 << 30, "Error": None}))
            return 0
        if any(str(a).endswith("Setup-QuantizedRuntime.py") for a in argv):
            target = Path(argv[argv.index("--target") + 1])
            (target / "bin").mkdir(parents=True, exist_ok=True)
            (target / "bin" / "python").write_text("#!")
            (target / pyrt.QUANTIZED_MARKER).write_text(json.dumps({"ready": True}))
            Path(argv[argv.index("--manifest") + 1]).write_text(json.dumps({"status": "Quantized runtime ready.", "ready": True}))
            cancel()
            return 0
        return 1


def python_checks(root: Path) -> None:
    nvidia = gpu.GraphicsAdapter("NVIDIA GeForce RTX 3080", gpu.NVIDIA, 10 << 30)
    radeon = gpu.GraphicsAdapter("AMD Radeon RX 7900 XTX", gpu.AMD, 24 << 30)
    intel = gpu.GraphicsAdapter("Intel(R) Arc(TM) A770 Graphics", gpu.INTEL, 16 << 30)
    check(pyrt.backend_for(radeon) == pyrt.ROCM and pyrt.backend_for(intel) == pyrt.XPU and pyrt.backend_for(nvidia) == pyrt.CUDA
          and pyrt.recipe_for(pyrt.CUDA, (595, 71)).id == "cu130-2141" and pyrt.recipe_for(pyrt.CUDA, (555, 85)).id == "cu128-2110"
          and pyrt.recipe_for(pyrt.ROCM).torch == "torch==2.14.1+rocm7.2" and pyrt.recipe_for(pyrt.XPU).index.endswith("/xpu"),
          "Python selects ROCm, XPU and the appropriate CUDA package")
    check(all(pyrt.valid_device(d) and training.DEVICE.match(d) for d in ("cpu", "cuda", "cuda:0", "xpu:0", "rocm:2", "mps", "mps:0"))
          and not any(pyrt.valid_device(d) for d in ("CPU:0", "cuda:999", "xpu:-1", "rocm:0\n", "vulkan:0")),
          "Python launch and training accept explicit bounded CPU, CUDA, XPU, ROCm and MPS devices")
    check(pyrt.label("mps:0") == "Apple Metal (MPS)" and pyrt.label("rocm:1") == "AMD ROCm" and not any(pyrt.backend_for(a) == pyrt.MPS for a in (nvidia, radeon, intel)),
          "a profile's Metal device is named, and Linux never picks it")
    quantized = pyrt.quantized_folder()
    (quantized / "bin").mkdir(parents=True)
    (quantized / "bin" / "python").write_text("")
    no_marker = pyrt.quantized_prepared()
    (quantized / pyrt.QUANTIZED_LEGACY_MARKER).write_text('{"ready":true}')
    legacy = pyrt.quantized_prepared()
    (quantized / pyrt.QUANTIZED_MARKER).write_text("{}")
    unfinished = pyrt.quantized_prepared()
    (quantized / pyrt.QUANTIZED_MARKER).write_text('{"ready":true}')
    check(not no_marker and legacy and not unfinished and pyrt.quantized_prepared(),
          "a quantized runtime prepared under the earlier marker name still counts; the current marker wins")

    custom = root / "venv" / "bin" / "python3"
    custom.parent.mkdir(parents=True)
    custom.write_text("#!")
    os.chmod(custom, 0o755)
    processes = Processes()
    plan = pyrt.probe(str(custom), pyrt.CUDA, nvidia.name, True, True, False, None, processes)
    check(plan.device == "cuda:0" and plan.gpu and plan.budget.adapters[0].free_mib == 9216 and "--training" in processes.calls[0]
          and "--allow-sole-device" in processes.calls[0], "the compute check reports the device and its free memory")
    refuse(lambda: pyrt.probe(str(custom), pyrt.ROCM, radeon.name, True, False, False, None, processes), "a device of another backend is refused")
    refuse(lambda: pyrt.probe(str(root / "nope" / "python"), pyrt.CPU, None, False, False, False, None, processes), "a missing interpreter is refused")

    questions: list[tuple] = []

    def answer(*choices):
        replies = list(choices)

        def ask(title, body, primary, secondary):
            questions.append((title, body, primary, secondary))
            return replies.pop(0) if replies else None
        return ask
    plan = pyrt.prepare_compute(True, nvidia, True, str(custom), True, False, lambda _m: None, answer(), None, process=processes)
    check(plan.python == str(custom) and not questions, "a selected Python that passes is used without questions")

    failing = Processes(fail_probe="venv")
    refuse(lambda: pyrt.prepare_compute(True, nvidia, True, str(custom), True, False, lambda _m: None, answer(None), None, process=failing),
           "closing the install question cancels", (pyrt.Declined,))
    check(len(questions) == 1 and questions[0][0] == "Install Python runtime?" and "Selected Python check: PyTorch found no GPU" in questions[0][1]
          and questions[0][2:] == ("Install & check", "Use CPU"), "a failing Python offers the managed install or CPU, with the reason")
    questions.clear()
    refuse(lambda: pyrt.prepare_compute(True, radeon, True, "", False, True, lambda _m: None, answer(None), None, process=processes),
           "packed models on ROCm need a CPU decision", (pyrt.Declined,))
    check(questions[0][0] == "Try this model on CPU?" and "supports CPU and NVIDIA CUDA" in questions[0][1], "packed GPTQ/AWQ on AMD shows the CUDA requirement")
    questions.clear()
    refuse(lambda: pyrt.prepare_compute(True, None, False, "", False, False, lambda _m: None, answer(None), None, process=processes),
           "no supported GPU needs a CPU decision", (pyrt.Declined,))
    check("did not report a GPU with a supported PyTorch backend" in questions[0][1], "no GPU explains why CPU is offered")

    # A managed install from canned bootstrap archives and fake uv steps.
    uv = tarball([("uv-x86_64-unknown-linux-gnu", None), ("uv-x86_64-unknown-linux-gnu/uv", b"#!"), ("uv-x86_64-unknown-linux-gnu/uvx", b"#!")])
    cpython = tarball([("python", None), ("python/bin", None), ("python/bin/python3", b"#!")])
    real = dict(pyrt.BOOTSTRAP)
    pyrt.BOOTSTRAP.update(uv=("uv.tar.gz", "https://github.com/astral-sh/uv/releases/download/x/uv.tar.gz", len(uv), hashlib.sha256(uv).hexdigest()),
                          python=("cpython.tar.gz", "https://github.com/astral-sh/python-build-standalone/releases/download/x/cpython.tar.gz",
                                  len(cpython), hashlib.sha256(cpython).hexdigest()))
    try:
        transport = Fake({pyrt.BOOTSTRAP["uv"][1]: (200, uv, None), pyrt.BOOTSTRAP["python"][1]: (200, cpython, None)})
        questions.clear()
        messages: list[str] = []
        processes = Processes()
        plan = pyrt.prepare_compute(True, nvidia, True, "", True, False, messages.append, answer("primary"), None,
                                    read_driver=lambda _n: (595, 71), transport=transport, process=processes)
        recipe = pyrt.recipe_for(pyrt.CUDA, (595, 71))
        folder = pyrt.environment_folder(recipe, False)
        check(plan.python == str(folder / "bin" / "python") and pyrt.installed(recipe, False) == plan.python
              and json.loads((folder / "verified.json").read_text()) == {"ready": True, "Id": "cu130-2141", "Torch": "torch==2.14.1+cu130"},
              "the managed CUDA runtime is installed, checked and marked ready")
        torch_step = next(c for c in processes.calls if recipe.torch in c)
        check(questions[0][2:] == ("Install & check", "Use CPU") and "--index" in torch_step and recipe.index in torch_step
              and any("Downloading and installing PyTorch for NVIDIA CUDA 13" in m for m in messages),
              "installation asks first and pulls PyTorch from its own index")
        check((pyrt.root() / "uv-0.13.5" / "uv").is_file() and (pyrt.root() / "cpython-3.12.16" / "python" / "bin" / "python3").is_file(),
              "uv and CPython are verified and unpacked once")
        questions.clear()
        again = pyrt.prepare_compute(True, nvidia, True, "", True, False, messages.append, answer(), None, read_driver=lambda _n: (595, 71),
                                     transport=transport, process=processes)
        check(again.python == plan.python and not questions, "an installed managed runtime is reused without asking")
        packed = pyrt.prepare_compute(True, nvidia, True, "", False, True, messages.append, answer("primary"), None,
                                      read_driver=lambda _n: (595, 71), transport=transport, process=processes)
        check(packed.python == str(pyrt.environment_folder(recipe, True) / "bin" / "python") and pyrt.installed(recipe, True) == packed.python,
              "packed models get their own GPT-QModel environment on top of the managed CUDA runtime")
    finally:
        pyrt.BOOTSTRAP.clear()
        pyrt.BOOTSTRAP.update(real)


class FakeServing:
    def __init__(self) -> None:
        self.started: list[dict] = []

    def start(self, model, device, context, progress, cancelled, **options):
        self.started.append({"device": device, "context": context, **options})
        return self.started[-1]


def launch_checks(root: Path) -> None:
    file = root / "models" / "loop.gguf"
    file.parent.mkdir()
    write_inkling(file)
    model = models.Model("loop", str(file), "GGUF", "Chat", "llama.cpp", file.stat().st_size)
    args = models.llama_arguments(model, "aigym-chat-x", 18210, True, 4096, "Vulkan1")
    check(args[args.index("--device") + 1] == "Vulkan1" and args[args.index("-ngl") + 1] == "99"
          and models.llama_arguments(model, "x", 18210, False, 4096)[args.index("--device") + 1] == "none",
          "GGUF launches use the probed device, or none on CPU")
    refuse(lambda: models.llama_arguments(model, "x", 22, False, 4096), "an invalid launch port is refused")
    refuse(lambda: models.llama_arguments(model, "x", 18210, False, 0), "an invalid context is refused")
    store.write_json("model-library.json", {"Locations": [], "LlamaServer": "", "Python": "", "IncludeCommon": False})
    nvidia = gpu.GraphicsAdapter("NVIDIA GeForce RTX 3080", gpu.NVIDIA, 10 << 30)
    server = tarball([("llama-server", b"#!")])
    only_runtime = tarball([("libcudart.so.13", b"x")])

    def pin(data: bytes) -> dict:
        return {"Size": len(data), "Sha256": hashlib.sha256(data).hexdigest()}
    pinned = {"Tag": "b7", "Assets": {"llama-b7-bin-ubuntu-cuda-13.5-x64.tar.gz": pin(server), "cudart-llama-b7-bin-ubuntu-cuda-13.5-x64.tar.gz": pin(only_runtime),
                                      "llama-b7-bin-ubuntu-vulkan-x64.tar.gz": pin(server), "llama-b7-bin-ubuntu-x64.tar.gz": pin(server)}}
    real_manifest = llama_runtime.manifest
    llama_runtime.manifest = lambda: pinned
    try:
        release = "https://github.com/ggml-org/llama.cpp/releases/download/b7/"
        transport = Fake({release + n: (200, only_runtime if n.startswith("cudart") else server, None) for n in llama_runtime.manifest()["Assets"]})
        smi = SMI.replace("NVIDIA GeForce RTX 5090 Laptop GPU", "NVIDIA GeForce RTX 3080").replace("24463, 1094, 23369", "10240, 240, 10000")
        run = Runner({("nvidia-smi", "--query-gpu=index,uuid,name,utilization.gpu,memory.total,memory.used,memory.free,driver_version"): (0, smi, ""),
                      ("llama-server", "--list-devices"): (0, "  CUDA0: NVIDIA GeForce RTX 3080 (10240 MiB, 10000 MiB free)\n", ""),
                      ("llama-server", "--version"): (0, "version: 1 (b7)\n", "")})
        questions: list[tuple] = []

        def ask(title, body, primary, secondary):
            questions.append((title, body, primary, secondary))
            return "primary"
        serving = FakeServing()
        real_find = gpu.find_tool
        gpu.find_tool = lambda: "/usr/bin/nvidia-smi"
        try:
            models.launch(serving, model, True, nvidia, [nvidia], 0, lambda _m: None, threading.Event(), ask, vulkan=True, run=run, transport=transport)
            started = serving.started[-1]
            check(questions[0][0] == "Install a runtime and start?" and "NVIDIA CUDA 13.5" in questions[0][1] and questions[0][3] == "Use CPU"
                  and started["device"] == "gpu" and started["llama_device"] == "CUDA0" and started["runtime"].endswith("b7-cuda-13.5/llama-server"),
                  "Start offers the recommended CUDA build, installs it and starts on the probed device")
            check(32768 < started["context"] < 1048576 and started["context"] % 1024 == 0, "Auto context comes from the GPU's free memory")
            questions.clear()
            broken = Runner({**run.answers, ("llama-server", "--list-devices"): lambda argv: (1, "", "ggml_cuda_init: failed") if "cuda" in argv[0]
                             else (0, "  Vulkan0: NVIDIA GeForce RTX 3080 (10240 MiB, 9000 MiB free)\n", "")})
            models.launch(serving, model, True, nvidia, [nvidia], 8192, lambda _m: None, threading.Event(), ask, vulkan=True, run=broken, transport=transport)
            started = serving.started[-1]
            check(questions[0][0] == "Install a runtime and start?" and "Vulkan" in questions[0][1] and "could not use NVIDIA GeForce RTX 3080" in questions[0][1]
                  and started["llama_device"] == "Vulkan0" and started["context"] == 8192, "when CUDA cannot start, Vulkan is offered with the reason")
            questions.clear()
            nothing = Runner({**run.answers, ("llama-server", "--list-devices"): (1, "", "no devices")})
            models.launch(serving, model, True, nvidia, [nvidia], 4096, lambda _m: None, threading.Event(), ask, vulkan=True, run=nothing, transport=transport)
            check(any(q[0] == "Try this model on CPU?" for q in questions) and serving.started[-1]["device"] == "cpu"
                  and serving.started[-1]["runtime"].endswith("b7-cpu/llama-server"),
                  "when no GPU route works, CPU is offered and uses the CPU build")
            questions.clear()
            cancelled = threading.Event()

            def decline(*question):
                questions.append(question)
                return None
            refuse(lambda: models.launch(serving, model, True, None, [], 4096, lambda _m: None, cancelled, decline, vulkan=False, run=run, transport=transport),
                   "declining the CPU offer starts nothing", (pyrt.Declined,))
            check("Linux did not report a hardware GPU." in questions[0][1], "no GPU says so before offering CPU")
            refuse(lambda: models.launch(serving, model, False, None, [], 2 << 20, lambda _m: None, cancelled, ask, vulkan=False, run=run, transport=transport),
                   "a context above the declared limit is refused", (ValueError,))
        finally:
            gpu.find_tool = real_find
    finally:
        llama_runtime.manifest = real_manifest


def compare_checks(root: Path) -> None:
    """"Use in Compare" is offered only for a server this session runs whose chat check passed (OpenModelInCompare)."""
    from aigym import connections

    class Process:
        def __init__(self) -> None:
            self.code = None

        def poll(self):
            return self.code
    model = models.Model("tiny", str(root / "tiny.gguf"), "GGUF", "Chat", "llama.cpp", 1)
    connection = connections.Connection(models.managed_id(model.path), "tiny", "http://127.0.0.1:18210/", "aigym-chat-x", managed_capability=connections.CHAT)
    process = Process()
    serving = models.Serving()
    server = models.Server(model, connection, process, root)
    check(serving.compare_profile(model) is None, "a model that is not running is not offered for Compare")
    serving.servers.append(server)
    connection.checks = [{"Capability": connections.CHAT, "State": "Failed", "Detail": "x"}]
    check(serving.compare_profile(model) is None and serving.compare_profile(server=server) is None, "a server whose chat check failed is not offered for Compare")
    connection.checks = [{"Capability": connections.CHAT, "State": "Passed", "Detail": "OK"}]
    check(serving.compare_profile(model) == connection.id and serving.compare_profile(server=server) == connection.id,
          "a running server whose chat check passed opens Compare with its saved connection as the candidate")
    process.code = 0
    check(serving.compare_profile(model) is None and serving.compare_profile(server=server) is None,
          "a saved passed check outlives its server, but a stopped server is never offered")


def library_checks(root: Path) -> None:
    """Model locations' scan details (ModelDiscovery.Scan) and the Library's names (ModelLibraryCard)."""
    lib = root / "library"
    (lib / "a").mkdir(parents=True)
    write_inkling(lib / "a" / "chat-Q4_K_M.gguf")
    (lib / "blobs-target").mkdir()
    write_inkling(lib / "blobs-target" / "linked.gguf")
    (lib / "a" / "snapshot").mkdir()
    os.symlink(lib / "blobs-target" / "linked.gguf", lib / "a" / "snapshot" / "cached-model.gguf")
    elsewhere = root / "elsewhere"
    elsewhere.mkdir()
    write_inkling(elsewhere / "far.gguf")
    os.symlink(elsewhere, lib / "a" / "link-to-folder")
    inventory = models.scan_inventory([lib / "a"])
    names = sorted(m.name for m in inventory.models)
    check(names == ["cached-model", "chat-Q4_K_M"], "a linked GGUF file is read through its target, as the Hugging Face cache stores them")
    check(inventory.links_skipped and any(n == "Skipped directory link: " + str(lib / "a" / "link-to-folder") for n in inventory.notes)
          and not any(m.name == "far" for m in inventory.models), "a folder link is noted in Scan details and not followed")
    check(inventory.files_seen >= 4 and not inventory.limited, "the scan counts the entries it inspected")
    limited = models.scan_inventory([lib], max_entries=2)
    check(limited.limited, "the entry budget marks the scan as limited")
    text, tone, shown = models.scan_message(limited, 1)
    check(not limited.models and text == "No models discovered before the scan limit. Add a narrower folder in Model locations and scan again."
          and tone == "warn" and shown, "a scan cut short before any model says so")
    partial = models.Inventory(inventory.models, [], 60000, True, time.time())
    check("Scan limit reached; add narrower folders for a complete inventory." in models.scan_message(partial, 1)[0], "a limited scan with models says so")
    refuse(lambda: models.scan_inventory([lib], max_entries=0), "an invalid scan budget is refused", (ValueError,))
    empty = models.Inventory([], [], 12, False, time.time())
    check(models.scan_message(empty, 0)[0].startswith("No scan locations enabled.") and
          models.scan_message(empty, 2)[0] == "No model weights found · 12 entries inspected. Check Model locations for found folders, or add the folder containing your weights.",
          "an empty scan explains whether folders were enabled")
    noted = models.Inventory([], ["Skipped unreadable location: /x · Permission denied"], 3, False, time.time(), access_denied=True)
    text, tone, shown = models.scan_message(noted, 1)
    check(text.startswith("No models discovered · 3 entries inspected. Some files could not be read.") and "Linux denied access" in text
          and text.endswith("Details: Model locations → Scan details.") and tone == "warn" and shown, "unreadable folders point to Scan details")
    text, tone, shown = models.scan_message(inventory, 1)
    check(text.startswith(f"Found 2 models · inspected {inventory.files_seen:,} entries") and "1 access/link notes." in text and "scan does not follow" in text and shown,
          "a scan with folder links says how to include them")
    details = models.scan_notes(inventory, [("Custom", lib / "a")])
    check(details.startswith(f"Inspected {inventory.files_seen:,} entries in 1 configured folders.\nCustom: {lib / 'a'}\nSkipped directory link:"),
          "Scan details lists the entries inspected, the folders and every note")
    if hasattr(os, "geteuid") and os.geteuid() != 0:
        locked = lib / "locked"
        locked.mkdir()
        locked.chmod(0)
        try:
            blocked = models.scan_inventory([lib])
            check(blocked.access_denied and any(n.startswith("Skipped unreadable location: " + str(locked)) for n in blocked.notes),
                  "an unreadable folder becomes a note")
        finally:
            locked.chmod(0o755)

    class Job:
        def __init__(self, repository: str, folder: str, state: str = "Ready in library") -> None:
            self.repository, self.folder, self.state = repository, folder, state
    store.write_json("model-library.json", {"Locations": [{"Name": "Mine", "Path": str(lib / "a"), "Custom": True}], "LlamaServer": "", "Python": "",
                                            "IncludeCommon": False})
    located = models.library_locations([Job("org/repo", str(root / "dl")), Job("org/other", str(root / "dl2"), "Paused"), Job("org/dup", str(lib / "a"))])
    check(located == [("Mine", lib / "a"), ("Downloaded · org/repo", root / "dl")] and models.library_roots([]) == [lib / "a"],
          "scan folders are named, verified downloads are included and repeats are dropped")
    check(models.friendly_name("unsloth/Qwen2.5-7B-Chat-Q8_0") == "Qwen2.5 · 7B-Chat" and models.friendly_name("Llama-3.2-3B-Instruct") == "Llama-3.2-3B Instruct"
          and models.quantization_label("gemma-3-1b-it-UD-Q4_K_XL") == "Q4_K_XL", "Library titles and quantization follow ModelLibraryCard")
    check(models.size_text(3 << 30) == "3.0 GiB" and models.size_text(5 << 20) == "5.0 MiB" and models.size_text(12) == "12 B", "sizes read like LocalModel.Size")


def connection_checks(root: Path) -> None:
    """The connection editor's rules (MainWindow.AiConnections.cs) and Library's saved connections."""
    from aigym import connections as cx
    at = "2026-11-29T09:12:40.1234567+00:00"
    old = cx.Connection("c1", "Writer", "http://127.0.0.1:8080/", "m1", request_budget=8192,
                        observed_context={"Tokens": 32768, "ExactCounting": True, "At": at})
    old.checks = [{"Capability": cx.MODELS, "State": "Passed", "Detail": "Model IDs: m1, m2", "At": at, "Models": ["m1", "m2"]},
                  {"Capability": cx.CHAT, "State": "Passed", "Detail": "ok", "At": at, "Models": None}]
    same = cx.edited(old, " Writer 2 ", "http://localhost:8080/v1", "m1", "", "", 4096)
    check(same.id == "c1" and same.name == "Writer 2" and same.endpoint == "http://127.0.0.1:8080/" and len(same.checks) == 2
          and same.request_budget == 4096 and same.observed_context == old.observed_context, "saving the same server keeps checks, context and the chosen budget")
    other_model = cx.edited(old, "Writer", "http://127.0.0.1:8080/", "m2", "", "", 4096)
    check([c["Capability"] for c in other_model.checks] == [cx.MODELS] and other_model.request_budget is None and other_model.observed_context is None,
          "a new model ID keeps the Models check, drops Chat and clears the budget and context")
    check(cx.edited(old, "Writer", "http://127.0.0.1:9090/", "m1", "", "", None).checks == [] and cx.edited(old, "Writer", old.endpoint, "m1", "k", "", None).checks == [],
          "another endpoint or API key drops every check")
    managed = cx.Connection("c2", "Managed", "http://127.0.0.1:18210/", "alias", managed_capability=cx.CHAT)
    check(cx.edited(managed, "Managed", managed.endpoint, "alias", "", "", None).managed_capability == cx.CHAT
          and cx.edited(managed, "Managed", managed.endpoint, "other", "", "", None).managed_capability is None, "a managed connection stays managed only for its own model")
    refuse(lambda: cx.edited(None, "  ", "http://127.0.0.1:8080/", "m", "", "", None), "a connection needs a name", (ValueError,))
    refuse(lambda: cx.edited(None, "x", "http://example.com/", "m", "", "", None), "a non-loopback address is refused", (ValueError,))
    check(cx.budget_choices(old) == [0, 1024, 2048, 4096, 8192, 16384, 32768] and cx.budget_label(0) == "Auto · server limits" and cx.budget_label(8192) == "8,192 tokens",
          "budget choices follow the reported context the server counts exactly")
    inexact = cx.Connection("c3", "x", old.endpoint, "m", request_budget=5000, observed_context={"Tokens": 32768, "ExactCounting": False, "At": at})
    check(cx.budget_choices(inexact) == [0, 5000] and cx.budget_choices(None) == [0], "without exact counting only Auto and a saved budget are offered")
    check(cx.reported_context(old).startswith("Reported server context · 32,768 tokens · ") and cx.reported_context(None) == "Reported server context · Unknown"
          and cx.stamp(at) != "—" and cx.stamp(None) == "—", "the reported server context is dated")
    report = cx.check_report(old)
    check(report.startswith("Ready for: Chat\nEach check is a separate dated observation of the saved settings.\n\nModels: Available\n"
                            "Discover model IDs; this does not test inference\nChecked ") and "Chat: Available\nModel comparisons and Agent lab experiments" in report,
          "Check details say what the connection is ready for")
    check(cx.check_report(None).startswith("No inference capability verified yet. Save, then check the capability you need.") and "Models: Not checked" in cx.check_report(None)
          and cx.check_report(old, False) == cx.UNREADABLE, "Check details without checks, and with an unreadable file")
    failing = cx.Connection("c4", "x", old.endpoint, "m", checks=[{"Capability": cx.CHAT, "State": "Unavailable", "Detail": "d", "At": at}])
    check("Chat: Not available on this endpoint" in cx.check_report(failing), "an unavailable capability is named")
    check(cx.reported_models(old) == ["m1", "m2"] and cx.reported_models(failing) == [], "the model picker lists the last passing Models check")
    check([c.id for c in cx.library_entries([old, managed, cx.Connection("e", "emb", old.endpoint, "e", managed_capability=2)])] == ["c1", "c2"],
          "Library lists unmanaged and managed chat connections")
    check(cx._failure(cx.HttpError(404))[0] == "Unavailable" and "does not expose this capability" in cx._failure(cx.HttpError(404))[1]
          and cx._failure(cx.HttpError(401))[1] == "HTTP 401: check this connection's API key and server access settings."
          and cx._failure(ConnectionRefusedError())[1] == "Could not complete a connection to the local endpoint. Check its address, TLS and server state.",
          "check failures use Windows' wording")
    check(cx._empty_detail("length", {"usage": {"completion_tokens": 1}}) == "The model used its answer budget without returning visible assistant text. "
          "The server reported 1 generated token.", "an empty answer explains why")
    check(cx.check(cx.Connection("c5", "x", old.endpoint, " "), cx.CHAT)["Detail"] == cx.MODEL_REQUIRED, "a chat check needs the exact model ID")

    class Process:
        pid = 1

        def __init__(self) -> None:
            self.code = None

        def poll(self):
            return self.code
    serving = models.Serving()
    check(serving.connection_compare_profile(old) == "c1", "an unmanaged connection whose chat check passed opens Compare")
    managed.checks = [{"Capability": cx.CHAT, "State": "Passed", "Detail": "ok", "At": at}]
    check(serving.connection_compare_profile(managed) is None, "a managed connection is not offered for Compare once its server is gone")
    model = models.Model("tiny", str(root / "tiny.gguf"), "GGUF", "Chat", "llama.cpp", 1)
    serving.servers.append(models.Server(model, managed, Process(), root))
    check(serving.connection_compare_profile(managed) == "c2" and serving.connection_compare_profile(failing) is None,
          "a managed connection this session serves is offered; a failed chat check never is")


def main() -> None:
    with tempfile.TemporaryDirectory() as scratch:
        root = Path(scratch)
        os.environ["AIGYM_DATA_HOME"] = str(root / "profile")
        os.environ["AIGYM_RUNTIME_DIR"] = str(HERE.parents[1] / "shared" / "runtime")
        gpu_checks(root)
        memory_checks(root)
        llama_checks(root)
        python_checks(root)
        launch_checks(root)
        compare_checks(root)
        library_checks(root)
        connection_checks(root)
    print(f"{checks} model runtime checks passed")


if __name__ == "__main__":
    main()
