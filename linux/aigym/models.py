"""Models & connections: find local models, start them on loopback and save the connection.

Mirrors ModelDiscovery.cs, ModelAdapters.cs and ModelServing.cs for llama.cpp GGUF and standard
Transformers models. Managed runtime installs and Hugging Face downloads are Windows-only for now.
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

from . import connections, store, training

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

    @property
    def is_gguf(self) -> bool:
        return self.format == "GGUF"


def library_settings() -> dict:
    try:
        value = store.read_json("model-library.json", None)
    except (OSError, ValueError):
        value = None
    if not isinstance(value, dict):
        value = {}
    value.setdefault("Locations", [])
    for key, default in (("LlamaServer", ""), ("Python", ""), ("IncludeCommon", True), ("QuantizedPython", ""), ("UseManagedLlama", None), ("ManagedCuda", None)):
        value.setdefault(key, default)
    return value


def save_library_settings(value: dict) -> None:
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


def scan(roots: list[Path], cancelled: threading.Event | None = None) -> list[Model]:
    models: list[Model] = []
    seen: set[str] = set()
    entries = 0
    for root in roots[:64]:
        if not root.is_dir():
            continue
        stack = [(root, 0)]
        while stack and len(models) < 2000 and entries < 60000:
            if cancelled is not None and cancelled.is_set():
                return models
            folder, depth = stack.pop()
            try:
                children = list(os.scandir(folder))
            except OSError:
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
                except (OSError, ValueError):
                    pass
            for child in children:
                entries += 1
                if child.is_symlink():
                    continue
                if child.is_dir():
                    if child.name not in SKIP and depth < 14:
                        stack.append((Path(child.path), depth + 1))
                elif child.name.lower().endswith(".gguf"):
                    try:
                        real = os.path.realpath(child.path)
                        if real in seen:
                            continue
                        with open(child.path, "rb") as stream:
                            if stream.read(4) != b"GGUF":
                                continue
                        seen.add(real)
                        stem = child.name[:-5]
                        task = "Inventory only" if INVENTORY_ONLY_NAME.search(stem) or SPLIT_GGUF.search(stem) else "Chat"
                        models.append(Model(stem, child.path, "GGUF", task, "llama.cpp" if task == "Chat" else "Inventory only", child.stat().st_size))
                    except OSError:
                        continue
    return sorted(models, key=lambda m: (m.task != "Chat", m.name.lower()))


def library_roots() -> list[Path]:
    settings = library_settings()
    roots = [Path(x["Path"]) for x in settings["Locations"] if isinstance(x, dict) and x.get("Path")]
    if settings.get("IncludeCommon", True):
        roots += [p for _, p in common_roots()]
    return roots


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


def llama_server() -> str | None:
    configured = library_settings().get("LlamaServer") or ""
    if configured and Path(configured).is_file():
        return configured
    return shutil.which("llama-server")


def python_runtime() -> str | None:
    configured = library_settings().get("Python") or ""
    if configured and Path(configured).is_file():
        return configured
    if os.environ.get("VIRTUAL_ENV"):
        candidate = Path(os.environ["VIRTUAL_ENV"]) / "bin" / "python3"
        if candidate.exists():
            return str(candidate)
    return shutil.which("python3")


@dataclass
class Server:
    model: Model
    connection: connections.Connection
    process: subprocess.Popen
    folder: Path
    adapter: str | None = None
    status: str = "Starting"


class Serving:
    def __init__(self) -> None:
        self.servers: list[Server] = []

    def start(self, model: Model, device: str, context: int, progress: Callable[[str], None],
              cancelled: threading.Event, adapter: str | None = None, name: str | None = None, device_name: str | None = None,
              python: str | None = None) -> Server:
        if model.task != "Chat":
            raise ValueError("Only chat models can be started here.")
        self.servers = [s for s in self.servers if s.process.poll() is None]
        if len(self.servers) >= MAX_SERVERS:
            raise RuntimeError("Three models are already running. Stop one first.")
        if any(s.model.path == model.path and s.adapter == adapter for s in self.servers):
            raise RuntimeError("This model is already running.")
        alias = "aigym-chat-" + uuid.uuid4().hex[:12]
        port = free_port()
        folder = store.root() / "model-servers" / uuid.uuid4().hex
        folder.mkdir(parents=True, exist_ok=True)
        if model.is_gguf:
            runtime = llama_server()
            if not runtime:
                raise RuntimeError("llama-server was not found. Install llama.cpp or choose its path under Setup.")
            gpu = device != "cpu"
            args = [runtime, "-m", model.path, "--host", "127.0.0.1", "--port", str(port), "--alias", alias, "-c", str(context),
                    "--parallel", "1", "-b", "256", "-ub", "128", "--reasoning", "auto", "--spec-type", "none",
                    "--split-mode", "none", "-ngl", "99" if gpu else "0"] + ([] if gpu else ["--device", "none"])
        else:
            runtime = python or python_runtime()
            if not runtime:
                raise RuntimeError("Python was not found. Choose a Python with PyTorch and Transformers under Setup.")
            args = [runtime, str(training.runtime_dir() / "Serve-Transformers.py"), "--model-dir", model.path, "--model-id", alias,
                    "--device", device, "--port", str(port), "--manifest", str(folder / "manifest.json"), "--context", str(context)]
            if device_name:
                args += ["--device-name", device_name]
            if adapter:
                args += ["--adapter-dir", adapter]
        (folder / "launch.json").write_text(json.dumps({"Runtime": runtime, "Arguments": args[1:]}, indent=2), encoding="utf-8")
        with open(folder / "runtime.log", "wb") as log:
            process = subprocess.Popen(args, stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                                       cwd=str(Path(runtime).parent), start_new_session=True)
        endpoint = f"http://127.0.0.1:{port}/"
        connection = connections.Connection(managed_id(model.path, adapter), name or model.name, endpoint, alias, managed_capability=connections.CHAT)
        server = Server(model, connection, process, folder, adapter)
        deadline = time.monotonic() + 300
        try:
            while True:
                if cancelled.is_set():
                    raise RuntimeError("Start cancelled.")
                if process.poll() is not None:
                    tail = (folder / "runtime.log").read_text(encoding="utf-8", errors="replace")[-1500:]
                    raise RuntimeError(f"The model server exited (code {process.returncode}).\n{tail}")
                manifest = folder / "manifest.json"
                if manifest.exists():
                    try:
                        progress(json.loads(manifest.read_text(encoding="utf-8")).get("status", "Starting…"))
                    except (OSError, ValueError):
                        pass
                result = connections.check(connection, connections.MODELS)
                if result["State"] == "Passed" and alias in (result.get("Models") or []):
                    connection.checks = [result]
                    break
                if time.monotonic() > deadline:
                    raise RuntimeError("The model did not become ready within five minutes.")
                time.sleep(0.75)
            progress("Checking a short chat request…")
            connections.record_check(connection, connections.check(connection, connections.CHAT))
            connections.upsert(connection)
            connections.keys.session[connection.id] = ""
        except Exception:
            self._terminate(process)
            raise
        server.status = "Running"
        self.servers.append(server)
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
        connections.save_all(items)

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
