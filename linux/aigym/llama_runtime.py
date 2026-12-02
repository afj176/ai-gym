"""Installs the pinned llama.cpp release for Linux. Mirrors ManagedLlamaRuntime.cs.

The same release tag as Windows (llama-runtime.json pins every archive's size and SHA-256), with the Ubuntu x64
builds: CPU, Vulkan, and CUDA 13.5 or 12.8 with their CUDA runtime archive. An archive is downloaded from GitHub only,
checked against its pinned size and hash while it streams, unpacked into a staging folder with no path that leaves
it, checked by running llama-server, then renamed into runtimes/llama.cpp/<tag>-<backend>/ with verified.json.
"""
from __future__ import annotations

import hashlib
import json
import os
import shutil
import stat
import tarfile
import time
import uuid
from functools import lru_cache
from pathlib import Path
from typing import Callable
from urllib.parse import quote

from . import gpu, store, web

CPU, CUDA13, CUDA12, VULKAN = "cpu", "cuda-13.5", "cuda-12.8", "vulkan"
BACKENDS = (CUDA13, CUDA12, VULKAN, CPU)
SERVER = "llama-server"
MAX_ENTRIES = 2000
MAX_UNPACKED = 2 * 1024 * 1024 * 1024


@lru_cache(maxsize=1)
def manifest() -> dict:
    return json.loads((Path(__file__).resolve().parent / "llama-runtime.json").read_text(encoding="utf-8"))


def tag() -> str:
    return manifest()["Tag"]


def root() -> Path:
    return store.root() / "runtimes" / "llama.cpp"


def name(backend: str) -> str:
    return {CUDA13: "NVIDIA CUDA 13.5", CUDA12: "NVIDIA CUDA 12.8", VULKAN: "Vulkan"}.get(backend, "CPU")


def archive_names(backend: str) -> list[str]:
    if backend not in BACKENDS:
        raise ValueError("Choose a supported llama.cpp build.")
    build = "ubuntu-x64" if backend == CPU else f"ubuntu-{backend}-x64"
    names = [f"llama-{tag()}-bin-{build}.tar.gz"]
    if backend in (CUDA13, CUDA12):
        names.append(f"cudart-llama-{tag()}-bin-ubuntu-{backend}-x64.tar.gz")
    return names


def download_size(backend: str) -> int:
    return sum(manifest()["Assets"][n]["Size"] for n in archive_names(backend))


def _server_in(folder: Path) -> Path | None:
    for candidate in (folder / SERVER, folder / "bin" / SERVER, folder / "build" / "bin" / SERVER):
        if candidate.is_file():
            return candidate
    return None


def installed(backend: str) -> str | None:
    if backend not in BACKENDS:
        return None
    folder = root() / f"{tag()}-{backend}"
    server = _server_in(folder)
    if (folder / "verified.json").is_file() and server is not None:
        return str(server)
    bundled = _server_in(store.app_dir() / "model-runtime" / "llama.cpp" / f"{tag()}-{backend}")
    return str(bundled) if backend == CPU and bundled is not None else None


def uses_managed(settings: dict) -> bool:
    """ModelLibrarySettings.UsesManagedLlama: the saved choice, else managed when no custom path is saved."""
    value = settings.get("UseManagedLlama")
    return value if isinstance(value, bool) else not (settings.get("LlamaServer") or "").strip()


def resolve(settings: dict, use_gpu: bool, backend: str | None = None) -> str:
    """ManagedLlamaRuntime.Resolve: the custom path, or the verified managed build for this device."""
    if not uses_managed(settings):
        return settings.get("LlamaServer") or ""
    if not use_gpu:
        return installed(CPU) or ""
    if backend is not None:
        return "" if backend == CPU else installed(backend) or ""
    selected = settings.get("ManagedCuda")
    if isinstance(selected, str) and selected != CPU and installed(selected):
        return installed(selected)
    return installed(CUDA13) or installed(CUDA12) or installed(VULKAN) or ""


def environment(server: str) -> dict:
    """The managed archives keep their shared libraries beside llama-server or in lib/."""
    folder = Path(server).parent
    paths = [str(folder), str(folder.parent / "lib"), str(folder / "lib")]
    if os.environ.get("LD_LIBRARY_PATH"):
        paths.append(os.environ["LD_LIBRARY_PATH"])
    return {"LD_LIBRARY_PATH": os.pathsep.join(paths)}


def _github(host: str) -> bool:
    return host == "github.com" or host.endswith(".githubusercontent.com")


def download(url: str, target: Path, size: int, sha256: str, label: str, progress: Callable[[str], None],
             cancel: web.Cancel, transport: web.Transport, allowed: Callable[[str], bool] = _github,
             refusal: str = "The runtime download redirected outside GitHub.") -> None:
    """Streams one pinned file, refusing more bytes than pinned, then checks its size and SHA-256."""
    try:
        reply, _ = web.send(transport, url, allowed, lambda _host: {}, lambda status, _host: f"The runtime download failed (HTTP {status}). Retry when your connection is available.",
                            refusal, timeout=45)
    except web.HttpStatus:
        raise
    except OSError as error:
        if "Too many" in str(error):
            raise OSError("Too many redirects while downloading the runtime.") from error
        raise
    digest, total, last = hashlib.sha256(), 0, 0.0
    try:
        with open(target, "xb") as output:
            while True:
                web.stop_if(cancel)
                try:
                    chunk = reply.read(1 << 20)
                except TimeoutError as error:
                    raise OSError("The runtime download stalled. Retry when your connection is available.") from error
                if not chunk:
                    break
                total += len(chunk)
                if total > size:
                    raise ValueError("The runtime download is larger than expected.")
                digest.update(chunk)
                output.write(chunk)
                if time.monotonic() - last >= .5:
                    last = time.monotonic()
                    progress(f"Downloading {label} · {total / 1048576:,.0f} of {size / 1048576:,.0f} MiB")
    finally:
        reply.close()
    if total != size or digest.hexdigest().lower() != sha256.lower():
        raise ValueError("The downloaded runtime did not match the pinned size and SHA-256.")


def extract(archive: Path, directory: Path, cancel: web.Cancel = None) -> None:
    """Unpacks a .tar.gz with the limits Windows uses for its ZIP archives: at most 2,000 entries and 2 GiB, no
    absolute or escaping path, and links only when they stay inside the folder. A single top folder is dropped."""
    base = directory.resolve()
    unpack = base / (".unpack-" + uuid.uuid4().hex)
    with tarfile.open(archive, "r:gz") as tar:
        members = tar.getmembers()
        if len(members) > MAX_ENTRIES or sum(m.size for m in members if m.isfile()) > MAX_UNPACKED:
            raise ValueError("The runtime archive exceeds unpacking limits.")
        for member in members:
            target = Path(os.path.normpath(unpack / member.name))
            if (member.name.startswith("/") or "\\" in member.name or ".." in Path(member.name).parts or not str(target).startswith(str(unpack) + os.sep)
                    or not (member.isfile() or member.isdir() or member.issym() or member.islnk())):
                raise ValueError("The runtime archive contains an unsafe path.")
            if member.issym() or member.islnk():
                link = member.linkname
                resolved = Path(os.path.normpath((target.parent if member.issym() else unpack) / link))
                if link.startswith("/") or not str(resolved).startswith(str(unpack) + os.sep):
                    raise ValueError("The runtime archive contains an unsafe path.")
        unpack.mkdir()
        try:
            for member in members:
                web.stop_if(cancel)
                target = unpack / member.name
                if member.isdir():
                    target.mkdir(parents=True, exist_ok=True)
                    continue
                target.parent.mkdir(parents=True, exist_ok=True)
                if member.issym():
                    os.symlink(member.linkname, target)
                elif member.islnk():
                    os.link(unpack / member.linkname, target)
                else:
                    with tar.extractfile(member) as source, open(target, "xb") as output:
                        shutil.copyfileobj(source, output, 1 << 20)
                    os.chmod(target, (member.mode & 0o755) | stat.S_IRUSR | stat.S_IWUSR)
            entries = list(unpack.iterdir())
            source = entries[0] if len(entries) == 1 and entries[0].is_dir() and not entries[0].is_symlink() else unpack
            for entry in source.iterdir():
                destination = base / entry.name
                if destination.exists() or destination.is_symlink():
                    if entry.is_dir() and destination.is_dir() and not destination.is_symlink():
                        _merge(entry, destination)
                        continue
                    raise ValueError("The runtime archives overlap.")
                os.rename(entry, destination)
        finally:
            shutil.rmtree(unpack, ignore_errors=True)


def _merge(source: Path, destination: Path) -> None:
    for entry in source.iterdir():
        target = destination / entry.name
        if target.exists() or target.is_symlink():
            if entry.is_dir() and target.is_dir() and not target.is_symlink():
                _merge(entry, target)
                continue
            raise ValueError("The runtime archives overlap.")
        os.rename(entry, target)


def install(backend: str, progress: Callable[[str], None], cancel: web.Cancel = None, transport: web.Transport = web.https,
            run: gpu.Runner = gpu.run_tool) -> str:
    """ManagedLlamaRuntime.Install: download, verify, unpack, check, then publish the build."""
    found = installed(backend)
    if found:
        return found
    names = archive_names(backend)
    target = root() / f"{tag()}-{backend}"
    staging = target.with_name(target.name + ".partial-" + uuid.uuid4().hex)
    staging.mkdir(parents=True)
    try:
        for archive_name in names:
            asset = manifest()["Assets"][archive_name]
            archive = staging / archive_name
            url = f"https://github.com/ggml-org/llama.cpp/releases/download/{quote(tag())}/{quote(archive_name)}"
            download(url, archive, asset["Size"], asset["Sha256"], archive_name, progress, cancel, transport)
            progress(f"Extracting verified {archive_name}…")
            extract(archive, staging, cancel)
            archive.unlink()
        progress(f"Checking {name(backend)}…")
        validate(staging, backend, run)
        (staging / "verified.json").write_text(json.dumps({"Tag": tag(), "Backend": backend}, separators=(",", ":")), encoding="utf-8")
        web.stop_if(cancel)
        try:
            os.rename(staging, target)
        except OSError:
            if not installed(backend):
                raise
    finally:
        if staging.exists():
            shutil.rmtree(staging, ignore_errors=True)
    return installed(backend) or ""


def validate(staging: Path, backend: str, run: gpu.Runner = gpu.run_tool) -> None:
    server = _server_in(staging)
    if server is None:
        raise OSError("The runtime archive did not have the expected layout.")
    try:
        code, out, err = run([str(server), "--version" if backend == CPU else "--list-devices"], 30, environment(str(server)))
    except gpu.ToolError as error:
        raise OSError("llama.cpp validation timed out. Check your graphics driver and retry.") from error
    if code != 0 or (backend != CPU and gpu.select_device(gpu.parse_llama_devices(out + "\n" + err), None, backend) is None):
        raise OSError("The downloaded llama.cpp executable could not run." if backend == CPU
                      else f"{name(backend)} could not start a GPU. Update your graphics driver or try another build.")
