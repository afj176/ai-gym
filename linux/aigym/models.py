"""Models & connections: find local models, start them on loopback and save the connection.

Mirrors ModelDiscovery.cs, ModelAdapters.cs and ModelServing.cs for llama.cpp GGUF and Transformers models
(including packed GPTQ/AWQ), and the start flow of MainWindow.ModelLibrary.cs: the managed llama.cpp build for the
chosen GPU (llama_runtime.py), the managed Python runtime (python_runtime.py), the llama.cpp device probe and the
Auto context from free VRAM (memory.py).
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import threading
import time
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable

from . import children as owned, connections, gpu, llama_runtime, memory, store, training, web
from . import python_runtime as pyrt

SKIP = {".git", "node_modules", "venv", ".venv", "Lib", "Scripts", "__pycache__", ".locks", ".no_exist", "blobs", ".aigym-downloads", ".db-cowboy-downloads"}
INVENTORY_ONLY_NAME = re.compile(r"(rerank|embed|bge|mmproj|clip|vision)", re.I)
SPLIT_GGUF = re.compile(r"-\d{5}-of-\d{5}$")
PORTS = range(18210, 18230)
MAX_SERVERS = 3


@dataclass
class Model:
    name: str
    path: str
    format: str
    task: str
    note: str = ""
    size: int = 0

    source: str = ""

    @property
    def is_gguf(self) -> bool:
        return self.format == "GGUF"

    @property
    def launchable(self) -> bool:
        return self.task == "Chat"

    @property
    def uses_python(self) -> bool:
        return not self.is_gguf

    @property
    def quantized(self) -> bool:
        return not self.is_gguf and ("GPTQ" in self.format or "AWQ" in self.format)


LIBRARY_UNREADABLE = "Repair model-library.json before changing settings; the unreadable file is preserved."


def _read_library() -> tuple[dict, str | None]:
    """model-library.json, or empty settings and why the file could not be read (as Windows validates it)."""
    try:
        value = store.read_json("model-library.json", None)
        if value is None:
            value = {}
        if not isinstance(value, dict):
            raise ValueError("model-library.json does not hold an object.")
        locations = value.get("Locations", [])
        if not isinstance(locations, list) or len(locations) > 30 or any(
                not isinstance(x, dict) or not isinstance(x.get("Path"), str) or not x["Path"].strip() or not os.path.isabs(x["Path"]) for x in locations):
            raise ValueError("Invalid model location settings.")
        return value, None
    except (OSError, ValueError, UnicodeDecodeError) as error:
        return {}, str(error) or type(error).__name__


def library_settings_error() -> str | None:
    """"Model settings could not be read: …" while model-library.json is unreadable, else None."""
    error = _read_library()[1]
    return None if error is None else "Model settings could not be read: " + error


def library_settings() -> dict:
    value, _error = _read_library()
    value.setdefault("Locations", [])
    for key, default in (("LlamaServer", ""), ("Python", ""), ("IncludeCommon", True), ("QuantizedPython", ""), ("UseManagedLlama", None), ("ManagedCuda", None)):
        value.setdefault(key, default)
    return value


def save_library_settings(value: dict) -> None:
    """Refuses while the saved file is unreadable, so a damaged model-library.json is never replaced by defaults."""
    if _read_library()[1] is not None:
        raise ValueError(LIBRARY_UNREADABLE)
    store.write_json("model-library.json", value)


def common_roots() -> list[tuple[str, Path]]:
    home = Path.home()
    env = os.environ
    hub = env.get("HF_HUB_CACHE") or env.get("HUGGINGFACE_HUB_CACHE") or str(Path(env.get("HF_HOME") or home / ".cache" / "huggingface") / "hub")
    return [("Hugging Face cache", Path(hub)), ("Ollama", Path(env.get("OLLAMA_MODELS") or home / ".ollama" / "models")),
            ("llama.cpp cache", Path(env.get("LLAMA_CACHE") or home / ".cache" / "llama.cpp")),
            ("Unsloth", home / ".unsloth" / "models"), ("Unsloth Studio", home / ".unsloth" / "studio" / "models")]


def adapters() -> dict[str, str]:
    return json.loads((training.runtime_dir() / "ModelAdapters.json").read_text(encoding="utf-8"))


def quantization(config: dict) -> str:
    q = config.get("quantization_config")
    if not isinstance(q, dict):
        return ""
    method = str(q.get("quant_method", "")).lower()
    bits = q.get("bits") or q.get("w_bit")
    group = q.get("group_size", q.get("q_group_size"))
    if method in ("gptq", "gptq_v2") and bits == 4 and group in (-1, 32, 64, 128) and not q.get("dynamic"):
        return "GPTQ · 4-bit"
    if method == "awq" and bits == 4 and str(q.get("version", "gemm")).lower() == "gemm" and group in (-1, 32, 64, 128):
        return "AWQ · 4-bit"
    return f"{method or 'unknown'} quantization"


def text_support(folder: Path, config: dict) -> str | None:
    """ModelAdapters.TextSupport: a supported architecture with a tokenizer and complete weights."""
    kind = config.get("model_type", "")
    family = adapters().get(kind)
    if not family:
        return None
    if family not in (config.get("architectures") or []):
        return f"Inventory only: this configuration is not the supported text-generation architecture for {kind}."
    q = quantization(config)
    if (folder / "adapter_config.json").exists():
        return "Inventory only: adapter-only bundles require a dedicated runtime."
    if q and not (q.startswith("GPTQ") or q.startswith("AWQ")):
        return f"Inventory only: {q}. Use a compatible external server."
    if q and kind in ("t5", "bart"):
        return "Inventory only: quantized encoder-decoder models are not supported by this adapter."
    if not (folder / "tokenizer_config.json").exists() or not any((folder / x).exists() for x in ("tokenizer.json", "tokenizer.model", "spiece.model", "vocab.json")):
        return "Needs local files: tokenizer configuration or tokenizer assets are missing. Add the complete model folder and scan again."
    if not (folder / "model.safetensors").exists():
        index = folder / "model.safetensors.index.json"
        try:
            shards = set(json.loads(index.read_text(encoding="utf-8"))["weight_map"].values())
        except (OSError, ValueError, KeyError, AttributeError):
            return "Needs local files: model.safetensors or a complete safetensors index is missing."
        if len(shards) > 256 or not all((folder / s).exists() for s in shards):
            return "Needs local files: some weight shards are missing."
    return "Python · Transformers" + (f" · {q}" if q else "")


def _name_for(folder: Path) -> str:
    if folder.parent.name == "snapshots" and folder.parent.parent.name.startswith("models--"):
        return folder.parent.parent.name[len("models--"):].replace("--", "/", 1)
    if re.fullmatch(r"[0-9a-f]{40}", folder.name):
        return folder.parent.name
    return folder.name


@dataclass
class Inventory:
    """ModelInventory: what a scan found, its access and link notes, how many entries it read and whether a limit cut it short."""
    models: list[Model]
    notes: list[str]
    files_seen: int
    limited: bool
    at: float
    links_skipped: bool = False
    access_denied: bool = False


MAX_NOTES = 100


def scan_inventory(roots: list[Path], cancelled: threading.Event | None = None, max_entries: int = 60000) -> Inventory:
    """ModelDiscovery.Scan: a read-only walk of each root. Folder links are noted and not followed (a linked GGUF file is
    read through its target, as the Hugging Face cache stores them); unreadable folders and entries become notes."""
    if not 1 <= max_entries <= 100000:
        raise ValueError("Invalid scan budget.")
    models: list[Model] = []
    notes: list[str] = []
    seen: set[str] = set()
    entries = 0
    limited = len(roots) > 64
    links = denied = False

    def note(text: str, error: OSError | None = None) -> None:
        nonlocal denied
        if isinstance(error, PermissionError):
            denied = True
        if len(notes) < MAX_NOTES:
            notes.append(text if error is None else f"{text} · {error.strerror or error}")
    for root in roots[:64]:
        if not root.is_dir():
            continue
        stack = [(root, 0)]
        while stack:
            if cancelled is not None and cancelled.is_set():
                return Inventory(sorted(models, key=lambda m: (m.task != "Chat", m.name.lower())), notes, entries, limited, time.time(), links, denied)
            if entries >= max_entries or len(models) >= 2000:
                limited = True
                break
            folder, depth = stack.pop()
            if depth > 14:
                limited = True
                continue
            try:
                children = list(os.scandir(folder))
            except OSError as error:
                note("Skipped unreadable location: " + str(folder), error)
                continue
            names = {c.name for c in children}
            if "config.json" in names and any(n.endswith(".safetensors") for n in names):
                try:
                    if (folder / "config.json").stat().st_size <= 256 * 1024:
                        config = json.loads((folder / "config.json").read_text(encoding="utf-8"))
                        support = text_support(folder, config) or "Inventory only: no AI Gym adapter for this model type."
                        q = quantization(config)
                        fmt = f"safetensors · {config.get('model_type', 'unknown')}" + (f" · {q}" if q.startswith(("GPTQ", "AWQ")) else "")
                        size = sum(c.stat().st_size for c in children if c.is_file() and c.name.endswith(".safetensors"))
                        models.append(Model(_name_for(folder), str(folder), fmt, "Chat" if support.startswith("Python ·") else "Inventory only", support, size))
                except OSError as error:
                    note("Skipped unreadable entry: " + str(folder / "config.json"), error)
                except ValueError:
                    pass
            for child in children:
                entries += 1
                if entries > max_entries:
                    limited = True
                    break
                try:
                    if child.is_dir():
                        if child.is_symlink():
                            links = True
                            note("Skipped directory link: " + child.path)
                        elif child.name not in SKIP:
                            stack.append((Path(child.path), depth + 1))
                        continue
                    if not child.name.lower().endswith(".gguf"):
                        continue
                    real = os.path.realpath(child.path)
                    if real in seen:
                        continue
                    with open(child.path, "rb") as stream:
                        if stream.read(4) != b"GGUF":
                            continue
                    seen.add(real)
                    stem = child.name[:-5]
                    task = "Inventory only" if INVENTORY_ONLY_NAME.search(stem) or SPLIT_GGUF.search(stem) else "Chat"
                    models.append(Model(stem, child.path, "GGUF", task, "llama.cpp" if task == "Chat" else "Inventory only", os.stat(real).st_size))
                except OSError as error:
                    note("Skipped unreadable entry: " + child.path, error)
    ordered = sorted(models, key=lambda m: (m.task != "Chat", m.name.lower()))
    return Inventory(ordered[:2000], notes, entries, limited or len(models) > 2000, time.time(), links, denied)


def scan(roots: list[Path], cancelled: threading.Event | None = None) -> list[Model]:
    return scan_inventory(roots, cancelled).models


def scan_message(result: Inventory, root_count: int) -> tuple[str, str, bool]:
    """The Library's message after a scan, as Windows words it: (text, tone, shown). The link hint is Linux's own:
    Windows names its blocked mount points, Linux names the folder links the scan does not follow."""
    stamp = time.strftime("%H:%M", time.localtime(result.at))
    tone = "warn" if result.limited or result.notes else "success"
    text = (f"Found {len(result.models)} models · inspected {result.files_seen:,} entries · {stamp}. "
            + ("Scan limit reached; add narrower folders for a complete inventory. " if result.limited else "")
            + (f"{len(result.notes)} access/link notes. " if result.notes else "") + "No weights loaded.")
    shown = result.limited or bool(result.notes) or not result.models
    if not result.models:
        tone = "warn" if result.notes or result.limited else "info"
        text = ("No scan locations enabled. Open Model locations to include common folders or add a model folder." if root_count == 0 else
                f"No models discovered · {result.files_seen:,} entries inspected. Some files could not be read. Open Model locations → Scan details for the paths and errors."
                if result.notes else
                "No models discovered before the scan limit. Add a narrower folder in Model locations and scan again." if result.limited else
                f"No model weights found · {result.files_seen:,} entries inspected. Check Model locations for found folders, or add the folder containing your weights.")
    if result.links_skipped or result.access_denied:
        shown, tone = True, "warn"
        text += (" Some model folders are links, which the scan does not follow. Add the folder a link points to under Model locations, then scan again."
                 if result.links_skipped else
                 " Linux denied access to some folders. Check their permissions, or add a folder you can read.") + " Details: Model locations → Scan details."
    return text, tone, shown


def scan_notes(result: Inventory, locations: list[tuple[str, Path]]) -> str:
    """The Scan details text: entries inspected, the configured folders and every note."""
    return (f"Inspected {result.files_seen:,} entries in {len(locations)} configured folders.\n"
            + "\n".join(f"{name}: {path}" for name, path in locations) + "\n" + "\n".join(result.notes))


def library_locations(downloads: list | None = None) -> list[tuple[str, Path]]:
    """The folders a scan reads, named: the common folders when included, custom folders, then each verified download
    (Ready in library), in Windows' order and without repeats."""
    settings = library_settings()
    named: list[tuple[str, Path]] = []
    if settings.get("IncludeCommon", True):
        named += common_roots()
    named += [(str(x.get("Name") or Path(x["Path"]).name), Path(x["Path"])) for x in settings["Locations"] if isinstance(x, dict) and x.get("Path")]
    named += [("Downloaded · " + j.repository, Path(j.folder)) for j in downloads or [] if j.state == "Ready in library"]
    seen: set[Path] = set()
    return [(n, p) for n, p in named if not (p in seen or seen.add(p))]


def library_roots(downloads: list | None = None) -> list[Path]:
    """Custom folders, the common folders when included, and each verified download (Ready in library)."""
    return [p for _, p in library_locations(downloads)]


def friendly_name(name: str) -> str:
    """ModelLibraryCard.FriendlyName: the repository's last part, without the quantization suffix, sizes set off by ·."""
    short = name[name.rfind("/") + 1:]
    quant = re.match(r"^(.*?)-(?:UD-)?(?:Q\d[A-Za-z0-9_]*|IQ\d[A-Za-z0-9_]*)$", short)
    if quant:
        short = quant.group(1)
    short = short.replace("-Instruct", " Instruct")
    return re.sub(r"-(\d+(?:\.\d+)?[BM])(?=-|$)", r" · \1", short)


def quantization_label(name: str) -> str:
    match = re.search(r"(?:^|-)(?:UD-)?((?:Q|IQ)\d[A-Za-z0-9_]*)$", name)
    return match.group(1) if match else ""


def size_text(size: int) -> str:
    """LocalModel.Size."""
    if size >= 1 << 30:
        return f"{size / (1 << 30):.1f} GiB"
    return f"{size / 1048576:.1f} MiB" if size >= 1 << 20 else f"{size:,} B"


def purpose(model: Model) -> str:
    """ModelLibraryCard.Purpose."""
    if model.task == "Chat":
        return "Write, explain and work with text."
    return "Complete this model's local files before starting." if model.note.startswith("Needs local files:") else "Saved locally · see compatibility details."


def download_identity(model: Model, downloads: list) -> Model:
    """A model inside a verified download is named after its repository (DownloadIdentity)."""
    for job in downloads:
        if job.state == "Ready in library" and (model.path == job.folder or model.path.startswith(job.folder + os.sep)):
            stem = Path(model.path).stem
            return Model(job.name + (f" · {stem}" if job.format == "GGUF" else ""), model.path, model.format, model.task, model.note, model.size, job.repository)
    return model


def dotnet_guid(digest: bytes) -> str:
    """new Guid(byte[16]): the first three groups are little-endian."""
    b = digest[:16]
    return str(uuid.UUID(bytes=bytes([b[3], b[2], b[1], b[0], b[5], b[4], b[7], b[6]]) + b[8:16]))


def managed_id(model_path: str, adapter: str | None = None, task: str = "Chat") -> str:
    text = task + "\n" + os.path.abspath(model_path).upper()
    if adapter:
        text += "\n" + os.path.abspath(adapter).upper()
    return dotnet_guid(hashlib.sha256(text.encode("utf-8")).digest())


def free_port() -> int:
    for port in PORTS:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
            try:
                probe.bind(("127.0.0.1", port))
                return port
            except OSError:
                continue
    raise RuntimeError("Ports 18210–18229 are all in use. Stop a model and try again.")


def llama_server(use_gpu: bool = False, backend: str | None = None) -> str | None:
    """The custom llama-server (saved path, else one on PATH), or the verified managed build for this device."""
    settings = library_settings()
    if llama_runtime.uses_managed(settings):
        return llama_runtime.resolve(settings, use_gpu, backend) or None
    configured = settings.get("LlamaServer") or ""
    if configured and Path(configured).is_file():
        return configured
    return shutil.which("llama-server")


def quantized_python() -> str | None:
    configured = library_settings().get("QuantizedPython") or ""
    if configured and Path(configured).is_file():
        return configured
    return str(pyrt.quantized_python()) if pyrt.quantized_prepared() else None


def python_runtime() -> str | None:
    configured = library_settings().get("Python") or ""
    if configured and Path(configured).is_file():
        return configured
    if os.environ.get("VIRTUAL_ENV"):
        candidate = Path(os.environ["VIRTUAL_ENV"]) / "bin" / "python3"
        if candidate.exists():
            return str(candidate)
    return shutil.which("python3")


INSPECTING, LOADING, CHECKING, READY = 0, 1, 2, 3
PHASES = ("Inspect", "Load", "Check", "Ready")
_GPU_FAILURE = re.compile(r"(?i)cuda error|vulkan error|no kernel image|out of memory|failed to allocate|ErrorOutOfDeviceMemory|hip error")


def llama_arguments(model: Model, alias: str, port: int, use_gpu: bool, context: int, llama_device: str | None = None) -> list[str]:
    """ModelServing.Arguments for GGUF, as shared/CONTRACTS.md lists them."""
    if model.task != "Chat":
        raise ValueError("This app serves language models only.")
    if context < 64:
        raise ValueError("Choose a whole context window of at least 64 tokens, within the model's declared capacity.")
    if not model.launchable or not os.path.isabs(model.path) or not alias or not 1024 <= port <= 65535:
        raise ValueError("Invalid model launch plan.")
    with open(model.path, "rb") as stream:
        if stream.read(4) != b"GGUF":
            raise ValueError("Model is no longer a GGUF file.")
    return ["-m", model.path, "--host", "127.0.0.1", "--port", str(port), "--alias", alias, "-c", str(context), "--parallel", "1", "-b", "256", "-ub", "128",
            "--reasoning", "auto", "--spec-type", "none", "--device", (llama_device or "CUDA0") if use_gpu else "none", "--split-mode", "none",
            "-ngl", "99" if use_gpu else "0"]


@dataclass
class Server:
    model: Model
    connection: connections.Connection
    process: subprocess.Popen
    folder: Path
    adapter: str | None = None
    status: str = "Starting"
    context: int = 0
    runtime: str = ""
    device: str = ""


class Serving:
    def __init__(self) -> None:
        self.servers: list[Server] = []

    def running(self, model: Model, adapter: str | None = None) -> Server | None:
        return next((s for s in self.servers if s.process.poll() is None and s.model.path == model.path and s.adapter == adapter), None)

    def start(self, model: Model, device: str, context: int, progress: Callable[[str], None],
              cancelled: threading.Event, adapter: str | None = None, name: str | None = None, device_name: str | None = None,
              python: str | None = None, runtime: str | None = None, llama_device: str | None = None,
              phase: Callable[[int], None] | None = None, max_context: int | None = None) -> Server:
        """Starts one server. `device` is cpu, gpu (GGUF) or a Python device such as cuda:0; `runtime` is the
        llama-server or Python to use; `llama_device` is the probed llama.cpp device (CUDA0, Vulkan1)."""
        if model.task != "Chat":
            raise ValueError("Only chat models can be started here.")
        if max_context is not None and context > max_context:
            raise ValueError(f"Requested context {context:,} exceeds this model's declared {max_context:,}-token capacity.")
        self.servers = [s for s in self.servers if s.process.poll() is None]
        if len(self.servers) >= MAX_SERVERS:
            raise RuntimeError("Three models are already running. Stop one first.")
        if any(s.model.path == model.path and s.adapter == adapter for s in self.servers):
            raise RuntimeError("This model is already running.")
        alias = "aigym-chat-" + uuid.uuid4().hex[:12]
        port = free_port()
        folder = store.root() / "model-servers" / uuid.uuid4().hex
        folder.mkdir(parents=True, exist_ok=True)
        env = None
        use_gpu = device != "cpu"
        if model.is_gguf:
            runtime = runtime or llama_server(use_gpu)
            if not runtime:
                raise RuntimeError("Set up the managed llama.cpp runtime for this compute device in Models → Setup."
                                   if llama_runtime.uses_managed(library_settings()) else
                                   "Choose an existing llama-server or switch to the managed runtime in Models → Setup.")
            args = [runtime] + llama_arguments(model, alias, port, use_gpu, context, llama_device)
            env = llama_runtime.environment(runtime)
        else:
            runtime = python or (quantized_python() if model.quantized else python_runtime())
            if not runtime:
                raise RuntimeError("Choose an existing Python executable in Setup.")
            if not pyrt.valid_device(device):
                raise ValueError("Invalid Python launch device.")
            args = [runtime, str(training.runtime_dir() / "Serve-Transformers.py"), "--model-dir", model.path, "--model-id", alias,
                    "--device", device, "--port", str(port), "--manifest", str(folder / "manifest.json"), "--context", str(context)]
            if device_name:
                args += ["--device-name", device_name]
            if adapter:
                args += ["--adapter-dir", adapter]
        (folder / "launch.json").write_text(json.dumps({"Runtime": runtime, "Arguments": args[1:], "Gpu": device_name if use_gpu else None},
                                                       indent=2), encoding="utf-8")
        if phase:
            phase(LOADING)
        log_path = folder / "runtime.log"
        with open(log_path, "wb") as log:
            process = owned.popen(args, stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                                       cwd=str(Path(runtime).parent), start_new_session=True, env={**os.environ, **env} if env else None)
        endpoint = f"http://127.0.0.1:{port}/"
        connection = connections.Connection(managed_id(model.path, adapter), name or model.name, endpoint, alias, managed_capability=connections.CHAT)
        server = Server(model, connection, process, folder, adapter, context=context, runtime=runtime, device=llama_device or device)
        deadline = time.monotonic() + 300
        try:
            while True:
                if cancelled.is_set():
                    raise RuntimeError("Start cancelled.")
                status = None
                manifest = folder / "manifest.json"
                if manifest.exists():
                    try:
                        status = json.loads(manifest.read_text(encoding="utf-8")).get("status")
                    except (OSError, ValueError):
                        status = None
                    if status:
                        progress(status)
                if process.poll() is not None:
                    detail = pyrt.runtime_failure(log_path, process.returncode)
                    if "unknown model architecture" in detail.lower():
                        managed = llama_runtime.uses_managed(library_settings())
                        detail = ("This GGUF requires an updated llama.cpp build. You can select a newer executable in Models → Setup. " if managed
                                  else "This llama.cpp build does not support the model's GGUF architecture. ") + detail
                        if use_gpu and not managed:
                            raise pyrt.GpuUnavailable(detail)
                    if model.is_gguf and use_gpu and _GPU_FAILURE.search(detail):
                        raise pyrt.GpuUnavailable(detail)
                    raise RuntimeError(detail if status is None else f"{status} {detail}")
                result = connections.check(connection, connections.MODELS)
                if result["State"] == "Passed" and alias in (result.get("Models") or []):
                    connection.checks = [result]
                    break
                if time.monotonic() > deadline:
                    raise RuntimeError(f"Model startup exceeded five minutes. Try a smaller model or inspect the runtime log: {log_path}")
                time.sleep(0.75)
            if phase:
                phase(CHECKING)
            progress("Checking a short chat request…")
            connections.record_check(connection, connections.check(connection, connections.CHAT))
            connections.upsert(connection)
            connections.keys.session[connection.id] = ""
        except Exception:
            self._terminate(process)
            raise
        server.status = "Running"
        self.servers.append(server)
        if phase and (connection.last_check(connections.CHAT) or {}).get("State") == "Passed":
            phase(READY)
        return server

    @staticmethod
    def _terminate(process: subprocess.Popen) -> None:
        if process.poll() is None:
            try:
                os.killpg(process.pid, signal.SIGTERM)
                process.wait(10)
            except (ProcessLookupError, subprocess.TimeoutExpired):
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass

    def stop(self, server: Server) -> None:
        self._terminate(server.process)
        self.servers = [s for s in self.servers if s is not server]
        items = connections.load()
        for c in items:
            if c.id == server.connection.id and c.endpoint == server.connection.endpoint and c.model == server.connection.model:
                c.checks = []
        try:
            connections.save_all(items)
        except connections.Unreadable:
            pass  # the server is stopped; an unreadable ai-connections.json stays exactly as it is

    def compare_profile(self, model: Model | None = None, server: Server | None = None) -> str | None:
        """The connection "Use in Compare" opens: offered only while this session serves the model (or server) and its
        chat check passed. A saved check outlives its server, so a stopped model is never offered."""
        server = server if server is not None else self.running(model) if model is not None else None
        if server is None or server.process.poll() is not None or server not in self.servers:
            return None
        last = server.connection.last_check(connections.CHAT)
        return server.connection.id if last and last.get("State") == "Passed" else None

    def connection_compare_profile(self, connection: connections.Connection) -> str | None:
        """A saved connection in Library opens Compare when its chat check passed. A managed connection's dated check
        outlives its server (the app may have closed since), so it is offered only while this session serves it."""
        last = connection.last_check(connections.CHAT)
        if not last or last.get("State") != "Passed":
            return None
        if connection.managed_capability is None:
            return connection.id
        serving = any(s.process.poll() is None and s.connection.id == connection.id and s.connection.endpoint == connection.endpoint for s in self.servers)
        return connection.id if serving else None

    def stop_all(self) -> None:
        for server in list(self.servers):
            self.stop(server)


def adapter_context(spec: training.Spec, declared: int | None) -> int:
    wanted = max(4096, spec.SequenceLength + 2048)
    return min(wanted, declared) if declared else wanted


def declared_context(model_dir: str) -> int | None:
    try:
        config = json.loads((Path(model_dir) / "config.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    for key in ("max_position_embeddings", "n_positions"):
        if isinstance(config.get(key), int) and config[key] >= 64:
            return config[key]
    return None


def serve_adapter(serving: Serving, run_id: str, progress: Callable[[str], None], cancelled: threading.Event) -> Server:
    """LocalTraining.StartAdapter: verify identity and hashes, then serve base + adapter on the training device."""
    folder = training.run_folder(run_id)
    spec = training.read_spec(run_id)
    identity = json.loads((folder / "identity.json").read_text(encoding="utf-8"))
    manifest = json.loads((folder / "adapter-manifest.json").read_text(encoding="utf-8"))
    if manifest.get("identity") != identity.get("hash"):
        raise RuntimeError("Adapter and training identities differ.")
    for directory, files in ((Path(spec.Base), identity["identity"]["weights"]), (folder / "adapter", manifest["files"])):
        for name, expected in files.items():
            if Path(name).name != name:
                raise RuntimeError("Invalid recorded artifact filename.")
            progress(f"Verifying {name}")
            if store.sha256_file(directory / name).lower() != str(expected).lower():
                raise RuntimeError(f"Recorded base or adapter file changed: {name}")
    base = next((m for m in scan([Path(spec.Base)]) if m.task == "Chat" and os.path.abspath(m.path) == os.path.abspath(spec.Base)), None)
    if base is None:
        raise RuntimeError("The training base has no managed text-serving adapter. The trained adapter is kept.")
    python = training.python_for(run_id)
    context = adapter_context(spec, declared_context(spec.Base))
    progress(f"Starting adapter on {spec.DeviceName or spec.Device} · {context:,}-token context")
    return serving.start(base, spec.Device, context, progress, cancelled, adapter=str(folder / "adapter"),
                         name=f"{base.name} · trained LoRA {run_id[:8]}", device_name=spec.DeviceName, python=python)


# ---- the Start & connect flow (MainWindow.ModelLibrary.cs) ----

def probe_gpu(runtime: str, adapter: gpu.GraphicsAdapter | None, backend: str | None, sole: bool, run: gpu.Runner = gpu.run_tool) -> gpu.LlamaDevice:
    """ModelServing.ProbeGpu: llama-server --list-devices must show the chosen adapter for this build."""
    try:
        code, out, err = run([runtime, "--list-devices"], 30, llama_runtime.environment(runtime))
    except gpu.ToolError:
        raise pyrt.GpuUnavailable("The GPU device check exceeded 30 seconds.") from None
    if code == 0:
        device = gpu.select_device(gpu.parse_llama_devices(out + "\n" + err), adapter, backend, sole)
        if device is not None:
            return device
    lines = [x for x in (out + "\n" + err).splitlines() if x.strip()][-5:]
    detail = f"GPU device check (exit {code}).\n" + ("\n".join(lines) or "No runtime output was captured.")
    raise pyrt.GpuUnavailable(f"The selected GGUF runtime could not use {adapter.name if adapter else 'a GPU'}. {detail}")


def launch(serving: Serving, model: Model, use_gpu: bool, adapter_gpu: gpu.GraphicsAdapter | None, adapters: list, context: int,
           progress: Callable[[str], None], cancelled: threading.Event, ask: pyrt.Ask, phase: Callable[[int], None] | None = None,
           vulkan: bool | None = None, run: gpu.Runner = gpu.run_tool, transport: web.Transport = web.https,
           process: pyrt.Process = pyrt.run_process) -> Server:
    """Start & connect: the custom or managed runtime for the chosen device, offering to install it, to try Vulkan when
    CUDA fails, and CPU when no GPU route works. `context` 0 is Auto: the largest that fits free VRAM."""
    settings = library_settings()
    vulkan = gpu.vulkan_available() if vulkan is None else vulkan
    if phase:
        phase(INSPECTING)
    profile = memory.read(model.path, model.is_gguf, model.launchable, model.quantized)
    if context and profile.context_declared and context > profile.max_context:
        raise ValueError(f"Requested context {context:,} exceeds this model's declared {profile.max_context:,}-token capacity.")

    def context_for(use: bool, sample: gpu.GpuSample | None) -> int:
        if context:
            return context
        chosen = memory.automatic_context(profile.max_context if profile.context_declared else None)
        if use:
            progress("Checking free VRAM for Auto context…")
            fit = memory.estimate_gpu_context(profile, sample)
            if fit.tokens == 0:
                raise pyrt.GpuUnavailable(fit.detail + " Free up VRAM, select a context manually, or choose CPU.", False)
            chosen = fit.tokens or chosen
            progress(f"Auto selected {chosen:,} tokens from the current VRAM estimate." if fit.tokens
                     else f"Auto selected the {chosen:,}-token fallback. GPU fit is unverified. {fit.detail}")
        return chosen

    if model.uses_python:
        packed = model.quantized
        # As on Windows, the selected (or discovered) Python is checked first, then the managed runtime is offered.
        custom = (quantized_python() if packed else python_runtime()) or ""
        sole = adapter_gpu is not None and sum(1 for a in adapters if pyrt.backend_for(a) == pyrt.backend_for(adapter_gpu)) == 1

        def start_python(use: bool) -> Server:
            plan = pyrt.prepare_compute(use, adapter_gpu, sole, custom, False, packed, progress, ask, cancelled,
                                        read_driver=lambda name: pyrt.nvidia_driver(name, run), transport=transport, process=process)
            chosen = context_for(plan.gpu, plan.budget)
            return serving.start(model, plan.device, chosen, progress, cancelled, python=plan.python,
                                 device_name=plan.device_name if plan.gpu else None, phase=phase)
        try:
            return start_python(use_gpu)
        except pyrt.GpuUnavailable as error:
            if not use_gpu:
                raise
            if not pyrt.offer_cpu(ask, str(error)):
                raise pyrt.Declined() from error
            return start_python(False)

    def start_on_device(use: bool, runtime: str, backend: str | None) -> Server:
        device = probe_gpu(runtime, adapter_gpu, backend, len(adapters) == 1, run) if use else None
        if device is not None:
            progress(f"Using {device.name} · {device.id}")
        sample = None
        if device is not None and not context:
            if device.id.startswith("CUDA"):
                sample = gpu.for_device(gpu.read(False, 3, run), device.name)
            elif adapter_gpu is not None and adapter_gpu.vendor in (gpu.AMD, gpu.AMD_APU):
                sample = gpu.read_amd(adapter_gpu, run=run)
            sample = sample or gpu.reported_budget(device)
        chosen = context_for(use, sample)
        return serving.start(model, "gpu" if use else "cpu", chosen, progress, cancelled, runtime=runtime,
                             llama_device=device.id if device else None, device_name=device.name if device else None, phase=phase)

    def start_managed(backend: str, reason: str | None = None) -> Server:
        use = backend != llama_runtime.CPU
        needs_download = llama_runtime.installed(backend) is None
        if needs_download or reason is not None:
            label = llama_runtime.name(backend)
            target = (adapter_gpu.name if adapter_gpu else "your GPU") if use else "the CPU"
            action = (f"Download and verify llama.cpp {label} ({llama_runtime.download_size(backend) / 1048576:,.0f} MiB), then start {model.name} on {target}."
                      if needs_download else f"Start {model.name} on {target} using the installed {label} runtime.")
            if use:
                action += " You can also start on CPU, which uses system RAM and may take longer."
            choice = ask("Install a runtime and start?" if needs_download else f"Use {label} and start?",
                         action if reason is None else action + "\n\n" + reason, "Install & start" if needs_download else "Start on GPU",
                         "Use CPU" if use else "")
            web.stop_if(cancelled)
            if choice == "secondary":
                return start_managed(llama_runtime.CPU)
            if choice != "primary":
                raise pyrt.Declined()
        if needs_download:
            progress(f"Preparing {llama_runtime.name(backend)}…")
            try:
                llama_runtime.install(backend, progress, cancelled, transport, run)
            except web.Cancelled:
                raise
            except Exception as error:  # noqa: BLE001 - a failed GPU build offers another route
                if use:
                    raise pyrt.GpuUnavailable("Runtime setup failed. " + str(error)) from error
                raise
        web.stop_if(cancelled)
        managed = dict(settings, UseManagedLlama=True)
        return start_on_device(use, llama_runtime.resolve(managed, use, backend), backend)

    def cpu_fallback(detail: str) -> Server:
        if not pyrt.offer_cpu(ask, detail):
            raise pyrt.Declined()
        web.stop_if(cancelled)
        return start_managed(llama_runtime.CPU)

    custom_runtime = None if llama_runtime.uses_managed(settings) else llama_server(use_gpu)
    if not use_gpu:
        return start_on_device(False, custom_runtime, None) if custom_runtime else start_managed(llama_runtime.CPU)
    progress("Detecting graphics hardware…")
    driver = pyrt.nvidia_driver(adapter_gpu.name, run) if adapter_gpu is not None and adapter_gpu.nvidia else None
    backend = gpu.recommend(adapter_gpu, driver, vulkan, settings.get("ManagedCuda"))
    try:
        if custom_runtime:
            return start_on_device(True, custom_runtime, None)
        if backend is not None:
            return start_managed(backend)
        return cpu_fallback("Linux did not report a hardware GPU." if adapter_gpu is None else
                            f"A supported graphics driver was not detected for {adapter_gpu.name}. Updating the driver may enable GPU acceleration.")
    except pyrt.GpuUnavailable as failure:
        details = str(failure)
        alternative = backend if custom_runtime else llama_runtime.VULKAN if backend != llama_runtime.VULKAN and vulkan else None
        if alternative is not None and failure.can_try_other_backend:
            try:
                return start_managed(alternative, details)
            except pyrt.GpuUnavailable as retry:
                details = str(retry)
        return cpu_fallback(details)
