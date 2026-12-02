"""The managed Python runtime for Transformers serving and training. Mirrors ManagedPythonRuntime.cs,
MainWindow.PythonRuntime.cs (the decision flow) and QuantizedRuntime.cs.

Windows ships uv and a standalone CPython in its installer. Linux downloads the same pinned uv and CPython releases
(Linux builds, size and SHA-256 pinned below) on first use, keeps them under runtimes/python-v1/bootstrap, and then
works exactly as Windows does: an isolated environment per PyTorch build under runtimes/python-v1/<recipe>, checked
with shared/runtime/Check-PythonRuntime.py before verified.json marks it ready. PyTorch builds: CPU, NVIDIA CUDA,
AMD ROCm and Intel XPU, from download.pytorch.org.
"""
from __future__ import annotations

import fcntl
import json
import os
import re
import shutil
import subprocess
import tarfile
import time
import uuid
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

from . import children, gpu, llama_runtime, store, training, web

CPU, CUDA, XPU, ROCM, MPS = "cpu", "cuda", "xpu", "rocm", "mps"
PYPI = "https://pypi.org/simple"
PACKAGES = ("transformers==5.5.0", "peft==0.18.1", "accelerate==1.13.0", "safetensors==0.7.0", "sentencepiece==0.2.1",
            "protobuf==6.33.5", "tiktoken==0.12.0")
DEVICE = re.compile(r"\A(?:cpu|(?:cuda|xpu|rocm|mps)(?::(?:0|[1-9][0-9]?))?)\Z")
QUANTIZED_MARKER = "aigym-quantized-runtime.json"
QUANTIZED_LEGACY_MARKER = "dbcowboy-quantized-runtime.json"
# The Linux builds of the releases Windows bundles (windows/scripts/Bundle-PythonBootstrap.ps1).
BOOTSTRAP = {
    "uv": ("uv-0.13.5-x86_64-linux.tar.gz", "https://github.com/astral-sh/uv/releases/download/0.13.5/uv-x86_64-unknown-linux-gnu.tar.gz",
           16682639, "f68d291c75783122dad58ab77def0e13f3233f358731db5d6d7e8715603b928f"),
    "python": ("cpython-3.12.16-x86_64-linux.tar.gz",
               "https://github.com/astral-sh/python-build-standalone/releases/download/20261124/cpython-3.12.16%2B20261124-x86_64-unknown-linux-gnu-install_only_stripped.tar.gz",
               34754163, "7e1adaea26c959d13aa1120be1ae62a1ea1bb52adcb382679fffe9217e22adff"),
}

Ask = Callable[[str, str, str, str], str | None]   # (title, body, primary, secondary) -> "primary", "secondary" or None


class Declined(Exception):
    """The person closed a runtime question without choosing to continue."""


class GpuUnavailable(RuntimeError):
    """ModelGpuUnavailableException: the GPU could not be used; CPU may still work."""

    def __init__(self, message: str, can_try_other_backend: bool = True) -> None:
        super().__init__(message)
        self.can_try_other_backend = can_try_other_backend


@dataclass(frozen=True)
class Recipe:
    id: str
    backend: str
    display: str
    index: str
    torch: str


@dataclass(frozen=True)
class Plan:
    """PythonComputePlan: the interpreter that passed and the device it reported."""
    python: str
    device: str
    device_name: str
    free_bytes: int | None = None
    total_bytes: int | None = None

    @property
    def gpu(self) -> bool:
        return self.device != CPU

    @property
    def budget(self) -> gpu.GpuSample | None:
        if not self.gpu or self.free_bytes is None or self.total_bytes is None:
            return None
        return gpu.GpuSample(time.time(), (gpu.GpuReading(self.device, self.device_name, None, self.total_bytes / 1048576, None, self.free_bytes / 1048576),),
                             (), None, None, True)


def backend_for(adapter: gpu.GraphicsAdapter | None) -> str | None:
    if adapter is None:
        return None
    return {gpu.NVIDIA: CUDA, gpu.INTEL: XPU, gpu.AMD: ROCM, gpu.AMD_APU: ROCM}.get(adapter.vendor)


def label(device: str) -> str:
    return {CUDA: "NVIDIA CUDA", XPU: "Intel XPU", ROCM: "AMD ROCm", MPS: "Apple Metal (MPS)"}.get(device.split(":")[0], "CPU")


def valid_device(device: str | None) -> bool:
    return device is not None and DEVICE.match(device) is not None


def recipe_for(backend: str, driver: tuple | None = None) -> Recipe:
    """ManagedPythonRuntime.For with the Linux wheels: CUDA by driver generation, ROCm 7.2 and XPU from PyTorch."""
    if backend == CPU:
        return Recipe("cpu-2141", CPU, "CPU", "https://download.pytorch.org/whl/cpu", "torch==2.14.1+cpu")
    if backend == CUDA:
        if driver and driver[0] >= 580:
            return Recipe("cu130-2141", CUDA, "NVIDIA CUDA 13", "https://download.pytorch.org/whl/cu130", "torch==2.14.1+cu130")
        return Recipe("cu128-2110", CUDA, "NVIDIA CUDA 12", "https://download.pytorch.org/whl/cu128", "torch==2.11.0+cu128")
    if backend == XPU:
        return Recipe("xpu-2141", XPU, "Intel XPU", "https://download.pytorch.org/whl/xpu", "torch==2.14.1+xpu")
    if backend == ROCM:
        return Recipe("rocm72-2141", ROCM, "AMD ROCm 7.2", "https://download.pytorch.org/whl/rocm7.2", "torch==2.14.1+rocm7.2")
    raise ValueError("Unknown Python compute backend.")


def root() -> Path:
    return store.root() / "runtimes" / "python-v1"


def environment_folder(recipe: Recipe, packed: bool) -> Path:
    return root() / (("packed-" if packed else "") + recipe.id)


def interpreter(folder: Path) -> Path:
    return folder / "bin" / "python"


def installed(recipe: Recipe, packed: bool) -> str | None:
    folder = environment_folder(recipe, packed)
    path = interpreter(folder)
    if not path.exists():
        return None
    try:
        marker = json.loads((folder / (QUANTIZED_MARKER if packed else "verified.json")).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    return str(path) if isinstance(marker, dict) and marker.get("ready") is True else None


def work_folder() -> Path:
    folder = store.root() / "runtime-setup" / "python" / uuid.uuid4().hex
    folder.mkdir(parents=True, exist_ok=True)
    return folder


def _scratch(path: Path) -> None:
    shutil.rmtree(path, ignore_errors=True)


def runtime_failure(log: Path, code: int, context: str = "Runtime exited before readiness") -> str:
    """ModelServing.RuntimeFailure: the error lines (or last lines) of a log, bounded."""
    detail = "No runtime output was captured."
    try:
        with open(log, "rb") as stream:
            stream.seek(0, os.SEEK_END)
            size = stream.tell()
            stream.seek(max(0, size - 16384))
            tail = stream.read().decode("utf-8", "replace")
        if size > 16384:
            tail = tail.split("\n", 1)[1] if "\n" in tail else ""
        lines = ["".join(c for c in x.rstrip("\r") if c == "\t" or c.isprintable()) for x in tail.split("\n")]
        lines = [x for x in lines if x.strip()]
        errors = [x for x in lines if re.search(r"(?i)error|failed|invalid|fatal|exception|\bE\s", x)][:3]
        chosen = errors or lines[-5:]
        if chosen:
            detail = "\n".join(chosen)
        if len(detail) > 1800:
            detail = detail[:1800] + "…"
    except OSError:
        pass
    return f"{context} (exit {code}, 0x{code & 0xFFFFFFFF:08X}).\n{detail}\nLog: {log}"


Process = Callable[[list, Path, float, dict | None, web.Cancel], int]


def run_process(argv: list, log: Path, seconds: float, overrides: dict | None, cancel: web.Cancel) -> int:
    """Runs a setup or check process with its output in a log. Raises TimeoutError past its limit."""
    env = dict(os.environ)
    for name, value in (overrides or {}).items():
        if value is None:
            env.pop(name, None)
        else:
            env[name] = value
    with open(log, "wb") as output:
        process = children.popen(argv, stdout=output, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, env=env,
                                   cwd=str(Path(argv[0]).parent), start_new_session=True)
    deadline = time.monotonic() + seconds
    try:
        while process.poll() is None:
            if web.cancelled(cancel):
                raise web.Cancelled()
            if time.monotonic() > deadline:
                raise TimeoutError("Python setup exceeded its time limit. See " + str(log))
            time.sleep(.2)
        return process.returncode
    finally:
        if process.poll() is None:
            try:
                os.killpg(process.pid, 9)
            except ProcessLookupError:
                pass
            process.wait()


def probe(python: str, backend: str, gpu_name: str | None, sole_device: bool, training_check: bool, packed: bool,
          cancel: web.Cancel = None, process: Process = run_process) -> Plan:
    """ManagedPythonRuntime.Probe: Check-PythonRuntime.py must report a device of the requested backend."""
    path = Path(python)
    if not path.is_absolute() or not path.is_file() or not path.name.startswith("python"):
        raise RuntimeError("The selected Python executable is unavailable.")
    work = work_folder()
    result_path = work / "result.json"
    args = [python, "-u", str(training.runtime_dir() / "Check-PythonRuntime.py"), "--backend", backend, "--result", str(result_path)]
    if gpu_name is not None:
        args += ["--gpu", gpu_name]
    if sole_device:
        args.append("--allow-sole-device")
    if training_check:
        args.append("--training")
    if packed:
        args.append("--packed")
    log = work / "probe.log"
    try:
        code = process(args, log, 90, None, cancel)
    except TimeoutError:
        if backend == CPU:
            raise
        raise RuntimeError(f"{label(backend)} timed out during the PyTorch compute check. Check the graphics driver or try another device. Log: {log}") from None
    try:
        result = json.loads(result_path.read_text(encoding="utf-8")) if result_path.exists() else None
    except (OSError, ValueError):
        result = None
    device = result.get("Device") if isinstance(result, dict) else None
    name = result.get("DeviceName") if isinstance(result, dict) else None
    if code != 0 or not isinstance(device, str) or not isinstance(name, str) or not valid_device(device) or device.split(":")[0] != backend:
        error = result.get("Error") if isinstance(result, dict) else None
        raise RuntimeError(error or runtime_failure(log, code, "Python runtime check"))
    _scratch(work)
    free, total = result.get("FreeBytes"), result.get("TotalBytes")
    return Plan(python, device, name, free if isinstance(free, int) else None, total if isinstance(total, int) else None)


class Lease:
    """installation.lease: one Python runtime installation at a time, across windows and app instances."""

    def __init__(self, progress: Callable[[str], None], cancel: web.Cancel) -> None:
        root().mkdir(parents=True, exist_ok=True)
        self.stream = open(root() / "installation.lease", "a+b")
        while True:
            try:
                fcntl.flock(self.stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return
            except BlockingIOError:
                if web.cancelled(cancel):
                    self.stream.close()
                    raise web.Cancelled() from None
                progress("Waiting for the active Python runtime installation…")
                time.sleep(.7)

    def __enter__(self) -> "Lease":
        return self

    def __exit__(self, *_args) -> None:
        self.stream.close()


def _bootstrap_file(kind: str, progress: Callable[[str], None], cancel: web.Cancel, transport: web.Transport) -> Path:
    file_name, url, size, sha256 = BOOTSTRAP[kind]
    folder = root() / "bootstrap"
    folder.mkdir(parents=True, exist_ok=True)
    target = folder / file_name
    bundled = store.app_dir() / "model-runtime" / "python-bootstrap" / file_name
    for candidate in (target, bundled):
        if candidate.is_file() and candidate.stat().st_size == size and store.sha256_file(candidate).lower() == sha256:
            return candidate
    partial = folder / f"{file_name}.{uuid.uuid4().hex}.partial"
    try:
        llama_runtime.download(url, partial, size, sha256, file_name, progress, cancel, transport)
        os.replace(partial, target)
    finally:
        partial.unlink(missing_ok=True)
    return target


def prepare_bootstrap(progress: Callable[[str], None], cancel: web.Cancel = None, transport: web.Transport = web.https) -> tuple[str, str]:
    """(uv, base Python): verified once, then reused. Windows bundles the same two releases in its installer."""
    folder = root() / "cpython-3.12.16"
    python = folder / "python" / "bin" / "python3"
    uv_folder = root() / "uv-0.13.5"
    uv = uv_folder / "uv"
    for done, kind, target, check in ((uv.is_file(), "uv", uv_folder, "uv"), (python.is_file(), "python", folder, "python/bin/python3")):
        if done:
            continue
        progress("Preparing AI Gym’s Python interpreter…" if kind == "python" else "Preparing AI Gym’s Python installer…")
        archive = _bootstrap_file(kind, progress, cancel, transport)
        stage = target.with_name(target.name + ".partial-" + uuid.uuid4().hex)
        stage.mkdir(parents=True)
        try:
            if kind == "uv":
                with tarfile.open(archive, "r:gz") as tar:
                    found = [m for m in tar.getmembers() if m.isfile() and Path(m.name).name == "uv"]
                    if len(found) != 1:
                        raise ValueError("The pinned uv archive does not have exactly one uv.")
                    with tar.extractfile(found[0]) as source, open(stage / "uv", "xb") as output:
                        shutil.copyfileobj(source, output)
                    os.chmod(stage / "uv", 0o755)
            else:
                llama_runtime.extract(archive, stage, cancel)
                # extract() drops a single top folder; the CPython archive's top folder is python/.
                if not (stage / check).is_file() and (stage / "bin" / "python3").is_file():
                    inner = stage.with_name(stage.name + "-python")
                    os.rename(stage, inner)
                    stage.mkdir()
                    os.rename(inner, stage / "python")
                if not (stage / check).is_file():
                    raise ValueError("The Python bootstrap archive has an unexpected layout.")
            web.stop_if(cancel)
            try:
                os.rename(stage, target)
            except OSError:
                if not target.exists():
                    raise
        finally:
            _scratch(stage)
    return str(uv), str(python)


def install(recipe: Recipe, gpu_name: str | None, sole_device: bool, training_check: bool, packed: bool, progress: Callable[[str], None],
            cancel: web.Cancel = None, transport: web.Transport = web.https, process: Process = run_process) -> Plan:
    """ManagedPythonRuntime.Install: an isolated environment with PyTorch for the recipe and the text packages."""
    root().mkdir(parents=True, exist_ok=True)
    with Lease(progress, cancel):
        already = installed(recipe, packed)
        if already:
            return probe(already, recipe.backend, gpu_name, sole_device, training_check, packed, cancel, process)
        base_runtime = installed(recipe, False)
        if base_runtime is None:
            uv, base_python = prepare_bootstrap(progress, cancel, transport)
            target = environment_folder(recipe, False)
            stage = target.with_name(target.name + ".partial-" + uuid.uuid4().hex)
            work = work_folder()
            overrides = {"UV_CACHE_DIR": str(root() / "wheel-cache"), "UV_NO_PROGRESS": "1", "PYTHONPATH": None, "PYTHONHOME": None,
                         "UV_INDEX": None, "UV_DEFAULT_INDEX": None, "UV_INDEX_URL": None, "UV_EXTRA_INDEX_URL": None,
                         "UV_FIND_LINKS": None, "UV_CONFIG_FILE": None}
            pip = [uv, "--no-config", "pip", "install", "--link-mode", "copy", "--python", str(interpreter(stage)), "--default-index", PYPI]
            try:
                _step(process, [uv, "--no-config", "venv", "--python", base_python, "--no-python-downloads", str(stage)], work,
                      "Creating the isolated Python environment…", "venv", progress, overrides, cancel)
                _step(process, pip + ["--only-binary", ":all:", "--index", recipe.index, recipe.torch], work,
                      f"Downloading and installing PyTorch for {recipe.display}…", "torch", progress, overrides, cancel)
                _step(process, pip + ["--only-binary", ":all:", *PACKAGES], work, "Installing Transformers and LoRA dependencies…", "text", progress, overrides, cancel)
                progress(f"Checking {recipe.display} on this machine…")
                probe(str(interpreter(stage)), recipe.backend, gpu_name, sole_device, training_check, False, cancel, process)
                (stage / "verified.json").write_text(json.dumps({"ready": True, "Id": recipe.id, "Torch": recipe.torch}, separators=(",", ":")), encoding="utf-8")
                web.stop_if(cancel)
                os.rename(stage, target)
                base_runtime = str(interpreter(target))
                _scratch(work)
            finally:
                _scratch(stage)
        if packed:
            base_runtime = prepare_quantized(base_runtime, progress, cancel, environment_folder(recipe, True), process)
        return probe(base_runtime, recipe.backend, gpu_name, sole_device, training_check, packed, cancel, process)


def _step(process: Process, args: list, work: Path, message: str, name: str, progress: Callable[[str], None], overrides: dict, cancel: web.Cancel) -> None:
    progress(message)
    log = work / f"{name}.log"
    code = process(args, log, 25 * 60, overrides, cancel)
    if code != 0:
        raise OSError(runtime_failure(log, code, message.rstrip("…")))


# ---- the packed GPTQ / AWQ runtime (QuantizedRuntime.cs) ----

def quantized_folder() -> Path:
    return store.root() / "runtimes" / "quantized-text"


def quantized_python() -> Path:
    return interpreter(quantized_folder())


def quantized_prepared() -> bool:
    folder = quantized_folder()
    marker = folder / QUANTIZED_MARKER
    if not marker.exists():
        marker = folder / QUANTIZED_LEGACY_MARKER
    try:
        value = json.loads(marker.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return False
    return quantized_python().exists() and isinstance(value, dict) and value.get("ready") is True


def setup_script() -> Path:
    """shared/runtime/Setup-QuantizedRuntime.py, the same script Windows runs (bin/python off Windows)."""
    return training.runtime_dir() / "Setup-QuantizedRuntime.py"


def prepare_quantized(source_python: str, progress: Callable[[str], None], cancel: web.Cancel = None, managed_folder: Path | None = None,
                      process: Process = run_process) -> str:
    """QuantizedRuntime.Prepare: GPT-QModel in an isolated overlay on the selected base Python, polled through its status file."""
    folder = managed_folder or quantized_folder()
    target_python = interpreter(folder)
    logs = store.root() / "runtime-setup" if managed_folder is None else store.root() / "runtime-setup" / uuid.uuid4().hex
    logs.mkdir(parents=True, exist_ok=True)
    status = logs / "quantized-status.json"
    log = logs / "quantized-setup.log"
    if status.exists():
        status.write_text("{}", encoding="utf-8")
    message, ready = ["Preparing quantized runtime…"], [False]

    def poll() -> None:
        try:
            value = json.loads(status.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return
        if isinstance(value.get("status"), str):
            message[0] = value["status"]
        ready[0] = value.get("ready") is True
        progress(message[0])

    def watching(cancel_flag: web.Cancel) -> Callable[[], bool]:
        def check() -> bool:
            poll()
            return web.cancelled(cancel_flag)
        return check
    try:
        code = process([source_python, str(setup_script()), "--target", str(folder), "--manifest", str(status)], log, 15 * 60, None, watching(cancel))
    except TimeoutError:
        raise TimeoutError(f"Quantized runtime setup exceeded 15 minutes. Setup log: {log}") from None
    poll()
    if code != 0 or not ready[0] or not target_python.exists():
        raise RuntimeError(f"{message[0]} Setup log: {log}")
    return str(target_python)


# ---- deciding which Python to use (MainWindow.PythonRuntime.cs) ----

def prepare_compute(use_gpu: bool, adapter: gpu.GraphicsAdapter | None, sole_device: bool, custom_python: str, training_check: bool,
                    packed: bool, progress: Callable[[str], None], ask: Ask, cancel: web.Cancel = None,
                    read_driver: Callable[[str], tuple | None] | None = None, transport: web.Transport = web.https,
                    process: Process = run_process) -> Plan:
    """PreparePythonCompute: the selected Python if it passes, else the installed or a newly installed managed runtime.
    A GPU that cannot be used offers CPU instead. `ask` shows a question and returns "primary", "secondary" or None."""
    backend = backend_for(adapter) if use_gpu else CPU
    state = {"chose_cpu": not use_gpu}

    def use_cpu(reason: str) -> Plan:
        if training_check:
            approved = ask("Check this training run on CPU?", "CPU training uses system RAM and may take longer.\n\n" + reason, "Check on CPU", "") == "primary"
        else:
            approved = offer_cpu(ask, reason)
        if not approved:
            raise Declined()
        web.stop_if(cancel)
        return prepare(CPU)

    def prepare(selected: str) -> Plan:
        cpu = selected == CPU
        name = None if cpu else adapter.name if adapter else None
        driver = None
        if selected == CUDA and name is not None and read_driver is not None:
            driver = read_driver(name)
        recipe = recipe_for(selected, driver)
        custom_error = None
        if custom_python and os.path.isabs(custom_python) and os.path.isfile(custom_python):
            progress(f"Checking the selected Python environment for {name or 'CPU'}…")
            try:
                return probe(custom_python, selected, name, sole_device, training_check, packed, cancel, process)
            except web.Cancelled:
                raise
            except Exception as error:  # noqa: BLE001 - shown to the person
                custom_error = str(error)
        found = installed(recipe, packed)
        if found:
            progress(f"Checking the installed {recipe.display} Python runtime…")
            return probe(found, selected, name, sole_device, training_check, packed, cancel, process)
        task = "check the training run" if training_check else "start the selected model"
        description = (f"Install an isolated Python environment for {recipe.display}" + ("." if name is None else f" on {name}.")
                       + (" AI Gym downloads PyTorch and text-model dependencies." if cpu else " AI Gym downloads PyTorch and its GPU libraries. This can require several GB.")
                       + (" The packed-model dependencies are installed in a separate environment." if packed else "")
                       + f" When setup passes, AI Gym will {task}.")
        if custom_error is not None:
            description += "\n\nSelected Python check: " + custom_error
        choice = ask("Install Python runtime?", description, "Install & check" if training_check else "Install & start", "" if cpu else "Use CPU")
        web.stop_if(cancel)
        if choice == "secondary":
            state["chose_cpu"] = True
            return prepare(CPU)
        if choice != "primary":
            raise Declined()
        return install(recipe, name, sole_device, training_check, packed, progress, cancel, transport, process)

    if backend is None:
        return use_cpu("Linux did not report a GPU with a supported PyTorch backend for this selection.")
    if packed and backend in (XPU, ROCM):
        return use_cpu("This packed GPTQ/AWQ runtime supports CPU and NVIDIA CUDA on Linux. Unquantized Transformers checkpoints can use Intel XPU or AMD ROCm.")
    try:
        return prepare(backend)
    except (web.Cancelled, Declined):
        raise
    except Exception as error:  # noqa: BLE001 - a GPU failure offers CPU
        if state["chose_cpu"]:
            raise
        return use_cpu(str(error))


def offer_cpu(ask: Ask, detail: str) -> bool:
    """OfferModelCpuRetry."""
    return ask("Try this model on CPU?", "CPU inference uses system RAM and may take longer.\n\n" + detail, "Start on CPU", "") == "primary"


def nvidia_driver(name: str, run: gpu.Runner = gpu.run_tool) -> tuple | None:
    reading = gpu.for_device(gpu.read(False, 6, run), name)
    return reading.adapters[0].driver if reading else None


def is_python(path: str) -> bool:
    return bool(path) and os.path.isabs(path) and os.path.isfile(path) and os.access(path, os.X_OK)

