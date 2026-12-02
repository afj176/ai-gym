"""Hugging Face models: search, inspect a repository's downloadable variants, and a durable, resumable download queue.

Mirrors HubModels.cs and ModelDownloads.cs. Only pinned files are fetched, each checked against the Hub's integrity
metadata (SHA-256 for LFS files, the Git blob SHA-1 otherwise) before a bundle appears in the library. The read
token (hubtoken.py) is sent to huggingface.co only, never to the storage hosts it redirects to. The queue is kept in
model-downloads.json in the same format Windows writes, owned through downloads.lock.
"""
from __future__ import annotations

import fcntl
import hashlib
import http.client
import json
import os
import re
import shutil
import socket
import ssl
import threading
import time
import uuid
from dataclasses import dataclass, field, replace
from datetime import datetime, timezone
from pathlib import Path
from typing import Callable
from urllib.parse import quote, urlsplit

from . import memory, netjson, store, web

STAGING = ".aigym-downloads"
LEGACY_STAGING = ".db-cowboy-downloads"
STATES = ("Queued", "Downloading", "Verifying files", "Pausing", "Paused", "Needs attention", "Ready in library", "Cancelled")
_REPO = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,95}/[a-zA-Z0-9][a-zA-Z0-9_.-]{0,95}\Z")
_COMMIT = re.compile(r"^[a-fA-F0-9]{40}\Z")
_SHA256 = re.compile(r"^[a-fA-F0-9]{64}\Z")
_RESERVED = re.compile(r"^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(?:\.|$)", re.I)
_SPLIT = re.compile(r"-(\d{5})-of-(\d{5})\.gguf$", re.I)


def size_text(size: int) -> str:
    """HubFormat.Size."""
    if size >= 1 << 30:
        return f"{size / (1 << 30):.1f} GiB"
    if size >= 1 << 20:
        return f"{size / 1048576:.1f} MiB"
    return f"{size:,} B"


def repo(value: str) -> str:
    if not isinstance(value, str) or not _REPO.match(value) or ".." in value:
        raise ValueError("Enter an exact Hugging Face owner/model ID.")
    return value


def relative(value: str) -> str:
    """HubFormat.Relative: the same rules as Windows, so a bundle downloaded here can move to any client."""
    if (not isinstance(value, str) or not value.strip() or len(value) > 220 or "\\" in value or value.startswith("/")
            or any(not p or p in (".", "..") or p.endswith((".", " ")) or any(ord(c) < 32 or c in '<>:"|?*' for c in p) or _RESERVED.match(p)
                   for p in value.split("/"))):
        raise ValueError("Repository contains a path that cannot be safely stored on every AI Gym client.")
    return value


def under(root: str, rel: str) -> str:
    relative(rel)
    full = os.path.normpath(os.path.join(os.path.abspath(root), rel))
    base = os.path.abspath(root).rstrip(os.sep) + os.sep
    if not full.startswith(base):
        raise ValueError("File escaped model storage.")
    return full


def no_links(path: str) -> None:
    """HubFormat.NoLinks: no folder or file on the way may be a symbolic link."""
    current = os.path.abspath(path)
    while True:
        if os.path.islink(current):
            raise OSError("Choose storage without directory links or reparse points.")
        parent = os.path.dirname(current)
        if parent == current:
            return
        current = parent


def canonical(path: str) -> str:
    """The folder with any links above it resolved, so that no_links accepts storage under a linked home folder."""
    return os.path.realpath(os.path.abspath(path))


@dataclass(frozen=True)
class HubModel:
    id: str
    task: str
    tags: tuple
    downloads: int
    updated: str

    @property
    def name(self) -> str:
        return self.id.split("/")[-1]

    @property
    def publisher(self) -> str:
        return self.id.split("/")[0] if "/" in self.id else ""

    @property
    def format(self) -> str:
        return "GGUF" if "gguf" in self.tags else "Safetensors" if "safetensors" in self.tags else "Inspect files"

    @property
    def capability(self) -> str:
        if self.task == "text-generation":
            return "Chat"
        if self.task in ("sentence-similarity", "feature-extraction"):
            return "Embeddings"
        if self.task == "text-ranking":
            return "Reranking"
        return self.task or "Inspect model card"


@dataclass(frozen=True)
class HubFile:
    path: str
    size: int
    hash: str
    lfs: bool

    def to_json(self) -> dict:
        return {"Path": self.path, "Size": self.size, "Hash": self.hash, "Lfs": self.lfs}


@dataclass(frozen=True)
class HubVariant:
    name: str
    format: str
    files: tuple
    note: str

    @property
    def bytes(self) -> int:
        return sum(f.size for f in self.files)

    def __str__(self) -> str:
        return f"{self.name} · {size_text(self.bytes)}"


@dataclass(frozen=True)
class HubRepository:
    id: str
    revision: str
    license: str
    gated: bool
    variants: tuple
    base_model: str = ""


def _text(value, name: str) -> str:
    item = value.get(name) if isinstance(value, dict) else None
    return item if isinstance(item, str) else ""


def _allowed(host: str) -> bool:
    return host == "huggingface.co" or host.endswith(".huggingface.co") or host.endswith(".hf.co")


def _failure(status: int, _host: str) -> str:
    if status in (401, 403):
        return "Access required. Open the model page to accept its access terms, then add a Hugging Face read token."
    if status == 404:
        return "Repository, revision or file was not found, or your account cannot access it."
    if status == 429:
        return "Hugging Face rate limit reached. Wait before retrying."
    return f"Hugging Face request failed (HTTP {status}). Retry when the connection is available."


def page(model_id: str) -> str:
    return "https://huggingface.co/" + repo(model_id)


def file_url(model_id: str, revision: str, path: str) -> str:
    repo(model_id)
    relative(path)
    if not _COMMIT.match(revision):
        raise ValueError("Download requires a pinned commit.")
    return f"https://huggingface.co/{model_id}/resolve/{revision}/" + "/".join(quote(p, safe="") for p in path.split("/"))


class HubClient:
    """Hub metadata and HTTPS file transport. Endpoint credentials are never used here."""

    def __init__(self, token: Callable[[], str] | None = None, transport: web.Transport = web.https) -> None:
        self.token = token or (lambda: "")
        self.transport = transport

    def send(self, url: str, offset: int = 0, range_end: int | None = None) -> web.Reply:
        def headers(host: str) -> dict:
            values = {}
            secret = self.token() if host == "huggingface.co" else ""
            if secret:
                values["Authorization"] = "Bearer " + secret
            if offset > 0 or range_end is not None:
                values["Range"] = f"bytes={offset}-{'' if range_end is None else range_end}"
            return values
        reply, _ = web.send(self.transport, url, _allowed, headers, _failure, "The Hub returned an unsupported download host.")
        return reply

    def json(self, url: str):
        reply = self.send(url)
        link = reply.headers.get("link", "")
        data = web.body(reply, 16 * 1024 * 1024, "Hub metadata exceeds the supported size.")
        following = None
        for part in link.split(","):
            found = re.search(r'<([^>]+)>;\s*rel="next"', part)
            if found:
                following = found.group(1)
        return json.loads(data.decode("utf-8")), following

    def search(self, query: str, publisher: str = "", fmt: str = "") -> list[HubModel]:
        query = query.strip()
        if re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", query):
            repo(query)
            entry = _model(self.json("https://huggingface.co/api/models/" + query)[0])
            keep = (publisher != "Unsloth" or entry.publisher.lower() == "unsloth") and (fmt not in ("GGUF", "Safetensors") or entry.format == fmt)
            return [entry] if keep else []
        url = "https://huggingface.co/api/models?limit=40&full=true&sort=downloads&direction=-1&search=" + quote(query, safe="")
        if publisher == "Unsloth":
            url += "&author=unsloth"
        if fmt in ("GGUF", "Safetensors"):
            url += "&filter=" + fmt.lower()
        found = self.json(url)[0]
        return [m for m in (_model(x) for x in (found if isinstance(found, list) else [])) if "/" in m.id]

    def inspect(self, model_id: str) -> HubRepository:
        repo(model_id)
        info = self.json("https://huggingface.co/api/models/" + model_id)[0]
        revision = _text(info, "sha")
        if not _COMMIT.match(revision):
            raise ValueError("Hub did not return a pinned commit.")
        card = info.get("cardData") if isinstance(info.get("cardData"), dict) else None
        license_name = _text(card, "license") if card else ""
        gated = info.get("gated") not in (None, False)
        following = f"https://huggingface.co/api/models/{model_id}/tree/{revision}?recursive=true&limit=1000"
        files, pages = [], 0
        while following:
            pages += 1
            if pages > 30:
                raise OSError("Repository has too many files to review safely.")
            parts = urlsplit(following)
            if parts.hostname != "huggingface.co" or not parts.path.startswith(f"/api/models/{model_id}/tree/{revision}"):
                raise OSError("Invalid Hub pagination link.")
            items, following = self.json(following)
            for item in items if isinstance(items, list) else []:
                if _text(item, "type") != "file":
                    continue
                path = relative(_text(item, "path"))
                size = item.get("size")
                large = item.get("lfs") if isinstance(item.get("lfs"), dict) else None
                digest = _text(large, "oid") if large else _text(item, "oid")
                if not isinstance(size, int) or size < 0 or not re.fullmatch(r"[a-fA-F0-9]{64}" if large else r"[a-fA-F0-9]{40}", digest):
                    raise ValueError("File integrity metadata is missing or unsupported.")
                files.append(HubFile(path, size, digest.lower(), large is not None))
        if len({f.path.lower() for f in files}) != len(files):
            raise ValueError("Repository paths collide on Windows.")
        variants = variants_of(files)
        index = next((f for f in files if f.path == "model.safetensors.index.json"), None)
        if index is not None:
            if index.size > 16 * 1024 * 1024:
                raise ValueError("Weight index is too large to validate.")
            mapping = self.json(file_url(model_id, revision, index.path))[0]
            weight_map = mapping.get("weight_map") if isinstance(mapping, dict) else None
            if not isinstance(weight_map, dict):
                raise ValueError("Weight index has no file map.")
            required = list(dict.fromkeys(relative(v if isinstance(v, str) else "") for v in weight_map.values()))
            if not required or any("/" in p or not p.endswith(".safetensors") or not any(f.path == p for f in files) for p in required):
                raise ValueError("Safetensors index references missing or unsupported weight files.")
            variants = [v if v.format != "Safetensors" else replace(v, files=tuple(f for f in v.files if not f.path.lower().endswith(".safetensors") or f.path in required))
                        for v in variants]
        base_model = _text(info, "base_model")
        if not base_model and card is not None:
            basis = card.get("base_model")
            if isinstance(basis, str):
                base_model = basis
            elif isinstance(basis, list):
                base_model = ", ".join([x for x in basis if isinstance(x, str)][:4])
        return HubRepository(model_id, revision, license_name or "Not declared · review model card", gated, tuple(variants), base_model)

    def inspect_context(self, repository: HubRepository, variant: HubVariant) -> tuple[int | None, str]:
        """The declared context of the chosen variant: a pinned GGUF header (first MiB only) or config.json."""
        try:
            gguf = next((f for f in variant.files if f.path.lower().endswith(".gguf")), None) if variant.format == "GGUF" else None
            if gguf is not None:
                maximum = 1024 * 1024
                reply = self.send(file_url(repository.id, repository.revision, gguf.path), 0, maximum - 1)
                found = re.fullmatch(r"bytes 0-(\d+)/(\d+|\*)", reply.headers.get("content-range", "").strip())
                if reply.status != 206 or not found or int(found.group(1)) >= maximum:
                    reply.close()
                    return None, ""
                prefix = web.body(reply, maximum, "The GGUF header is larger than expected.")
                return memory.gguf_context(prefix), "Pinned GGUF header"
            config = next((f for f in variant.files if f.path == "config.json" and f.size <= 1024 * 1024), None)
            if config is not None:
                return memory.config_context(self.json(file_url(repository.id, repository.revision, config.path))[0]), "Pinned config.json"
        except (OSError, ValueError, memory.Unreadable, UnicodeDecodeError, IndexError, KeyError, TypeError, OverflowError):
            pass  # A repository can be reviewed and downloaded even if its context is undisclosed.
        return None, ""


def _model(m) -> HubModel:
    if not isinstance(m, dict) or not isinstance(m.get("id"), str):
        raise ValueError("The Hub returned an unexpected answer.")
    tags = tuple(t if isinstance(t, str) else "" for t in m.get("tags") or [])
    downloads = m.get("downloads") if isinstance(m.get("downloads"), int) else 0
    return HubModel(m["id"], _text(m, "pipeline_tag"), tags, downloads, _text(m, "lastModified"))


def variants_of(source) -> list[HubVariant]:
    """HubClient.Variants: each complete GGUF (all shards of a split one) and one coherent Safetensors bundle."""
    files = list(source)
    variants = []
    groups: dict[str, list[HubFile]] = {}
    for f in files:
        if f.path.lower().endswith(".gguf"):
            groups.setdefault(re.sub(r"-\d{5}-of-\d{5}\.gguf$", ".gguf", f.path, flags=re.I), []).append(f)
    for key, group in groups.items():
        ordered = sorted(group, key=lambda f: f.path)
        split = _SPLIT.search(ordered[0].path)
        if split and (int(split.group(2)) != len(ordered) or any(not f.path.lower().endswith(f"-{i + 1:05d}-of-{len(ordered):05d}.gguf") for i, f in enumerate(ordered))):
            continue
        note = ("Includes every shard. Split GGUF is inventory-only in the current local serving adapter." if split
                else "Projection companion file; not a standalone chat model." if "mmproj" in key.lower() else "llama.cpp · compatibility checked on start")
        variants.append(HubVariant(key, "GGUF", tuple(ordered), note))
    root_weights = [f for f in files if "/" not in f.path and f.path.lower().endswith(".safetensors")]
    if (any(f.path == "config.json" for f in files) and root_weights
            and ((len(root_weights) == 1 and not re.search(r"-\d+-of-\d+\.safetensors$", root_weights[0].path)) or any(f.path == "model.safetensors.index.json" for f in files))):
        bundle = tuple(f for f in files if not f.path.startswith(".git") and (
            ("/" not in f.path and f.path.lower().endswith((".safetensors", ".json", ".model", ".txt", ".tiktoken")))
            or re.fullmatch(r"\d+_[A-Za-z]+/config\.json", f.path) or f.path in ("README.md", "LICENSE", "LICENSE.md")))
        variants.append(HubVariant("Safetensors bundle", "Safetensors", bundle,
                                   "Weights, tokenizer and configuration. Architecture support is checked locally; no repository Python code is run."))
    return sorted(variants, key=lambda v: v.bytes)


def verify(path: str, f: HubFile, cancel: web.Cancel = None) -> bool:
    """SHA-256 for LFS files; the Git blob SHA-1 for repository files."""
    with open(path, "rb") as stream:
        if os.fstat(stream.fileno()).st_size != f.size:
            return False
        digest = hashlib.sha256() if f.lfs else hashlib.sha1()
        if not f.lfs:
            digest.update(f"blob {f.size}\0".encode("utf-8"))
        while True:
            web.stop_if(cancel)
            block = stream.read(131072)
            if not block:
                break
            digest.update(block)
    return digest.hexdigest().lower() == f.hash.lower()


# ---- the download queue ----

def _now() -> str:
    value = datetime.now(timezone.utc)
    return value.strftime("%Y-%m-%dT%H:%M:%S") + f".{value.microsecond * 10:07d}+00:00"


def _when(text: str | None) -> float | None:
    if not text:
        return None
    try:
        return datetime.fromisoformat(re.sub(r"(\.\d{6})\d+", r"\1", text)).timestamp()
    except ValueError:
        return None


@dataclass
class Download:
    """ModelDownload, with the same JSON members."""
    id: str
    repository: str
    revision: str
    variant: str
    format: str
    license: str
    storage_root: str
    files: tuple
    state: str = "Queued"
    detail: str = "Waiting for a transfer slot"
    received: int = 0
    bytes_per_second: float = 0
    current_file: str = ""
    verified_files: int = 0
    created: str = field(default_factory=_now)
    completed: str | None = None
    last_byte_at: str | None = None

    @property
    def total(self) -> int:
        return sum(f.size for f in self.files)

    @property
    def percent(self) -> float:
        return 0 if self.total == 0 else min(max(self.received * 100 / self.total, 0), 100)

    @property
    def name(self) -> str:
        return self.repository.split("/")[-1]

    @property
    def folder(self) -> str:
        legacy = os.path.join(self.storage_root, "db-cowboy-" + self.id.replace("-", ""))
        return legacy if os.path.isdir(legacy) else os.path.join(self.storage_root, "aigym-" + self.id.replace("-", ""))

    @property
    def staging(self) -> str:
        legacy = os.path.join(self.storage_root, LEGACY_STAGING, self.id.replace("-", ""))
        return legacy if os.path.isdir(legacy) else os.path.join(self.storage_root, STAGING, self.id.replace("-", ""))

    @property
    def active(self) -> bool:
        return self.state in ("Downloading", "Verifying files", "Pausing")

    @property
    def terminal(self) -> bool:
        return self.state in ("Ready in library", "Cancelled")

    @property
    def progress_text(self) -> str:
        if self.state == "Verifying files":
            return f"{self.verified_files} / {len(self.files)} files verified"
        return f"{size_text(self.received)} / {size_text(self.total)}"

    @property
    def rate_text(self) -> str:
        last = _when(self.last_byte_at)
        if self.state == "Downloading" and self.bytes_per_second > 0 and last is not None and time.time() - last < 8:
            seconds = int(min(max((self.total - self.received) / self.bytes_per_second, 0), 864000))
            return f"{size_text(int(self.bytes_per_second))}/s · about {seconds // 3600:02d}:{seconds // 60 % 60:02d}:{seconds % 60:02d} remaining"
        return "Waiting for data…" if self.state == "Downloading" and last is not None else ""

    def to_json(self) -> dict:
        return {"Id": netjson.Verbatim(self.id), "Repository": self.repository, "Revision": self.revision, "Variant": self.variant, "Format": self.format,
                "License": self.license, "StorageRoot": self.storage_root, "Files": [f.to_json() for f in self.files], "State": self.state,
                "Detail": self.detail, "Received": self.received, "BytesPerSecond": float(self.bytes_per_second), "CurrentFile": self.current_file,
                "VerifiedFiles": self.verified_files, "Created": netjson.Verbatim(self.created),
                "Completed": netjson.Verbatim(self.completed) if self.completed else None,
                "LastByteAt": netjson.Verbatim(self.last_byte_at) if self.last_byte_at else None,
                "Total": self.total, "Percent": float(self.percent), "Name": self.name, "Folder": self.folder, "Staging": self.staging,
                "Active": self.active, "Terminal": self.terminal, "ProgressText": self.progress_text, "RateText": self.rate_text}

    @staticmethod
    def from_json(raw) -> "Download":
        if not isinstance(raw, dict):
            raise ValueError("Invalid saved download manifest. Existing state is preserved.")
        files = raw.get("Files")
        if not isinstance(files, list) or any(not isinstance(f, dict) for f in files):
            raise ValueError("Invalid saved download manifest. Existing state is preserved.")

        def text(name: str, default: str = "") -> str:
            value = raw.get(name, default)
            if not isinstance(value, str):
                raise ValueError("Invalid saved download manifest. Existing state is preserved.")
            return value
        parsed = []
        for f in files:
            if not isinstance(f.get("Path"), str) or not isinstance(f.get("Hash"), str) or not isinstance(f.get("Size"), int) or not isinstance(f.get("Lfs", False), bool):
                raise ValueError("Invalid saved download manifest. Existing state is preserved.")
            parsed.append(HubFile(f["Path"], f["Size"], f["Hash"], f.get("Lfs", False)))
        number = raw.get("BytesPerSecond", 0)
        return Download(text("Id").lower(), text("Repository"), text("Revision"), text("Variant"), text("Format"), text("License"), text("StorageRoot"),
                        tuple(parsed), text("State", "Queued"), text("Detail", ""), raw.get("Received", 0) if isinstance(raw.get("Received", 0), int) else 0,
                        float(number) if isinstance(number, (int, float)) and not isinstance(number, bool) else 0, text("CurrentFile", ""),
                        raw.get("VerifiedFiles", 0) if isinstance(raw.get("VerifiedFiles", 0), int) else 0, text("Created", _now()),
                        raw.get("Completed") if isinstance(raw.get("Completed"), str) else None,
                        raw.get("LastByteAt") if isinstance(raw.get("LastByteAt"), str) else None)


def validate(j: Download) -> None:
    if j.state not in STATES:
        raise ValueError("Unknown saved download state. Existing state is preserved.")
    repo(j.repository)
    try:
        identity = uuid.UUID(j.id)
    except ValueError:
        identity = None
    if (identity is None or identity.int == 0 or not _COMMIT.match(j.revision) or not os.path.isabs(j.storage_root) or not 0 < len(j.files) <= 10000
            or len(j.variant) > 250):
        raise ValueError("Invalid saved download manifest. Existing state is preserved.")
    if len({f.path.lower() for f in j.files}) != len(j.files):
        raise ValueError("Conflicting file names.")
    for f in j.files:
        relative(f.path)
        if f.size < 0 or not re.fullmatch(r"[a-fA-F0-9]{64}" if f.lfs else r"[a-fA-F0-9]{40}", f.hash):
            raise ValueError("Invalid saved integrity metadata.")


class QueueBusy(OSError):
    """Another AI Gym instance owns the download queue."""


class Downloads:
    """ModelDownloads: one durable queue per profile, one transfer at a time, independent of the page that shows it."""

    def __init__(self, data_root: Path, hub: HubClient, cache_roots=(), free_space: Callable[[str], int] | None = None) -> None:
        self.hub = hub
        self.gate = threading.RLock()
        data_root.mkdir(parents=True, exist_ok=True)
        self.ownership = open(data_root / "downloads.lock", "a+b")
        try:
            fcntl.flock(self.ownership, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            self.ownership.close()
            raise QueueBusy("Another AI Gym instance owns the download queue.") from None
        self.state_path = data_root / "model-downloads.json"
        self.caches = list(dict.fromkeys(str(c) for c in cache_roots))
        self.free_space = free_space or (lambda folder: shutil.disk_usage(folder).free)
        self.current: threading.Event | None = None
        self.current_id: str | None = None
        self.stop_state = "Paused"
        self.worker: threading.Thread | None = None
        self.stopping = False
        self.listeners: list[Callable[[], None]] = []
        try:
            raw = netjson.loads(self.state_path.read_text(encoding="utf-8-sig")) if self.state_path.exists() else []
            if not isinstance(raw, list):
                raise ValueError("Empty download state.")
            if len(raw) > 500:
                raise ValueError("Download history is too large.")
            self.jobs = [Download.from_json(x) for x in raw]
            for j in self.jobs:
                validate(j)
            if len({j.id for j in self.jobs}) != len(self.jobs):
                raise ValueError("Duplicate download IDs.")
            for i, j in enumerate(self.jobs):
                if j.active or j.state == "Queued":
                    self.jobs[i] = replace(j, state="Paused", detail="Interrupted by app closure · resume when ready", bytes_per_second=0)
                elif j.state == "Ready in library" and any(not os.path.isfile(under(j.folder, f.path)) or os.path.getsize(under(j.folder, f.path)) != f.size for f in j.files):
                    self.jobs[i] = replace(j, state="Needs attention", detail="Published files are missing or changed. Check the destination drive; retry verifies retained files without overwriting published models.",
                                           bytes_per_second=0)
            self._persist()
        except BaseException:
            self.ownership.close()
            raise

    # -- state --
    def snapshot(self) -> list[Download]:
        with self.gate:
            return [replace(j) for j in self.jobs]

    def _find(self, job_id: str) -> Download:
        return next(j for j in self.jobs if j.id == job_id)

    def _set(self, job: Download, persist: bool = False) -> None:
        self.jobs[[x.id for x in self.jobs].index(job.id)] = job
        if persist:
            self._persist()

    def _persist(self) -> None:
        temporary = self.state_path.with_name(self.state_path.name + ".tmp")
        with open(temporary, "w", encoding="utf-8", newline="") as stream:
            stream.write(netjson.dumps([j.to_json() for j in self.jobs], indent=True))
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, self.state_path)

    def _changed(self) -> None:
        for listener in list(self.listeners):
            try:
                listener()
            except Exception:  # noqa: BLE001 - a page that went away must not stop downloads
                pass

    # -- actions --
    def enqueue(self, repository: HubRepository, variant: HubVariant, destination: str, reviewed_id: str | None = None) -> Download:
        job = Download(reviewed_id or str(uuid.uuid4()), repository.id, repository.revision, variant.name, variant.format, repository.license,
                       canonical(destination), tuple(variant.files))
        validate(job)
        no_links(job.storage_root)
        with self.gate:
            if self.stopping:
                raise RuntimeError("Downloads are shutting down.")
            duplicate = next((j for j in self.jobs if j.repository == job.repository and j.revision == job.revision and j.variant == job.variant and j.state != "Cancelled"), None)
            if duplicate is not None:
                return duplicate
            if any(j.id == job.id for j in self.jobs):
                raise RuntimeError("This download review has already been used.")
            if len(self.jobs) >= 500:
                raise RuntimeError("Download history limit reached.")
            self.jobs.append(job)
            try:
                self._persist()
            except BaseException:
                self.jobs.remove(job)
                raise
            self._pump()
            return job

    def resume(self, job_id: str) -> None:
        with self.gate:
            if self.stopping:
                raise RuntimeError("Downloads are shutting down.")
            j = self._find(job_id)
            if j.state not in ("Paused", "Needs attention"):
                return
            self._set(replace(j, state="Queued", detail="Waiting for a transfer slot", bytes_per_second=0), True)
            self._pump()

    def pause(self, job_id: str, cancel: bool = False) -> None:
        with self.gate:
            j = self._find(job_id)
            if j.terminal:
                return
            if self.current_id == job_id:
                self.stop_state = "Cancelled" if cancel else "Paused"
                self._set(replace(j, state="Pausing", detail="Stopping safely · partial files retained", bytes_per_second=0), True)
                self.current.set()
            else:
                self._set(replace(j, state="Cancelled" if cancel else "Paused", detail="Partial files retained", bytes_per_second=0), True)
        self._changed()

    def _pump(self) -> None:
        if not self.stopping and (self.worker is None or not self.worker.is_alive()):
            self.worker = threading.Thread(target=self._run, daemon=True)
            self.worker.start()

    def _run(self) -> None:
        while True:
            with self.gate:
                following = next((j for j in self.jobs if j.state == "Queued"), None)
                if self.stopping or following is None:
                    self.worker = None
                    return
                job = following
                cancel = threading.Event()
                self.current, self.current_id, self.stop_state = cancel, job.id, "Paused"
                self._set(replace(job, state="Downloading", detail="Preparing pinned files", bytes_per_second=0, last_byte_at=None, verified_files=0))
            self._changed()
            try:
                self._transfer(job, cancel)
            except BaseException as error:  # noqa: BLE001 - every failure becomes the job's state
                with self.gate:
                    stopped = cancel.is_set()
                    state = self.stop_state if stopped else "Needs attention"
                    # Never keep raw HTTP error text, which can contain signed storage URLs.
                    if stopped:
                        detail = "Partial files retained · " + ("download cancelled" if state == "Cancelled" else "resume when ready")
                    elif isinstance(error, ValueError):
                        detail = str(error)
                    elif isinstance(error, OSError) and not isinstance(error, _NETWORK) and str(error):
                        detail = _safe_io(str(error))
                    else:
                        detail = "Connection interrupted or timed out · partial files retained. Retry when available."
                    self._set(replace(self._find(job.id), state=state, detail=detail, bytes_per_second=0))
                    try:
                        self._persist()
                    except OSError:
                        self._set(replace(self._find(job.id), state="Needs attention",
                                          detail="Cannot save download state. Check free space and access to the app data folder. Partial files retained."))
                        self.stopping = True
            finally:
                with self.gate:
                    self.current, self.current_id = None, None
                self._changed()

    def _transfer(self, job: Download, cancel: threading.Event) -> None:
        no_links(job.storage_root)
        os.makedirs(job.storage_root, exist_ok=True)
        published = os.path.isdir(job.folder)
        work = job.folder if published else job.staging
        no_links(work)
        os.makedirs(work, exist_ok=True)
        received = network = 0
        started = last_save = time.monotonic()

        def progress(name: str, count: int) -> None:
            nonlocal last_save
            with self.gate:
                save = time.monotonic() - last_save >= 3
                self._set(replace(self._find(job.id), received=count, current_file=name, bytes_per_second=network / max(.1, time.monotonic() - started),
                                  last_byte_at=_now(), detail="Downloading pinned files"), save)
                if save:
                    last_save = time.monotonic()
        for f in job.files:
            web.stop_if(cancel)
            path = under(work, f.path)
            no_links(path)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            if os.path.isfile(path) and os.path.getsize(path) == f.size:
                if verify(path, f, cancel):
                    received += f.size
                    progress(f.path, received)
                    continue
                if published:
                    raise ValueError("A published file has changed. Existing library files were preserved; choose a fresh download after inspecting storage.")
                open(path, "wb").close()
            if published:
                raise ValueError("A published file is missing or incomplete. Existing library files were preserved.")
            if not os.path.exists(path) and self._reuse_cache(job, f, path, cancel):
                received += f.size
                progress(f.path, received)
                continue
            offset = os.path.getsize(path) if os.path.exists(path) else 0
            if offset > f.size:
                raise ValueError("Partial file is larger than its manifest. Inspect the staging folder before retrying.")
            if self.free_space(work) < f.size - offset + 16 * 1024 * 1024:
                raise OSError("Not enough disk space. Free space on the destination drive, then retry. Partial files were retained.")
            reply = self.hub.send(file_url(job.repository, job.revision, f.path), offset)
            try:
                if reply.status == 206:
                    found = re.fullmatch(r"bytes (\d+)-(\d+)/(\d+)", reply.headers.get("content-range", "").strip())
                    if not found or int(found.group(1)) != offset or int(found.group(3)) != f.size or int(found.group(2)) != f.size - 1:
                        raise ValueError("Server returned a mismatched byte range. Partial data was preserved.")
                else:
                    offset = 0  # The server ignored Range: start the file again rather than append a second copy.
                with open(path, "r+b" if os.path.exists(path) else "w+b") as output:
                    output.truncate(offset)
                    output.seek(offset)
                    transferred = offset
                    while True:
                        web.stop_if(cancel)
                        chunk = reply.read(131072)
                        if not chunk:
                            break
                        if transferred + len(chunk) > f.size:
                            raise ValueError("File exceeds the pinned size. Download stopped.")
                        output.write(chunk)
                        transferred += len(chunk)
                        network += len(chunk)
                        progress(f.path, received + transferred)
                    output.flush()
                    os.fsync(output.fileno())
            finally:
                reply.close()
            if transferred != f.size:
                raise OSError("Connection interrupted before the file was complete · partial files retained.")
            received += transferred
        with self.gate:
            self._set(replace(self._find(job.id), state="Verifying files", received=job.total, bytes_per_second=0, verified_files=0,
                              detail="Transfer complete · checking file integrity"), True)
        self._changed()
        verified = 0
        for f in job.files:
            path = under(work, f.path)
            no_links(path)
            if not verify(path, f, cancel):
                if not published:
                    open(path, "wb").close()
                raise ValueError(f"Integrity check failed: {f.path}. Retry downloads this file again; other verified files are retained.")
            verified += 1
            with self.gate:
                self._set(replace(self._find(job.id), current_file=f.path, verified_files=verified, detail=f"Verified {verified} of {len(job.files)} files"), True)
            self._changed()
        web.stop_if(cancel)
        if not published:
            no_links(job.folder)
            os.rename(work, job.folder)
        with self.gate:
            web.stop_if(cancel)
            self._set(replace(self._find(job.id), state="Ready in library", detail="All selected files verified. Model has not been started.",
                              completed=_now(), bytes_per_second=0), True)

    def _reuse_cache(self, job: Download, f: HubFile, target: str, cancel: threading.Event) -> bool:
        """A verified copy already in a Hugging Face cache is copied instead of downloaded again."""
        for cache in self.caches:
            folder = os.path.join(cache, "models--" + job.repository.replace("/", "--"))
            for candidate in (under(os.path.join(folder, "snapshots", job.revision), f.path), os.path.join(folder, "blobs", f.hash)):
                if not os.path.isfile(candidate):
                    continue
                try:
                    if not verify(candidate, f, cancel):
                        continue
                    with open(candidate, "rb") as source, open(target, "xb") as output:
                        shutil.copyfileobj(source, output, 131072)
                    return True
                except PermissionError:
                    continue
        return False

    def close(self) -> None:
        with self.gate:
            self.stopping = True
            self.stop_state = "Paused"
            if self.current is not None:
                self.current.set()
            worker = self.worker
        if worker is not None:
            worker.join(30)
        self.ownership.close()


_NETWORK = (socket.gaierror, ssl.SSLError, TimeoutError, ConnectionError, http.client.HTTPException)


def _safe_io(text: str) -> str:
    return "Transfer failed · partial files retained. Check connection, access and storage, then retry." if "http" in text.lower() else text


# ---- settings (model-download-settings.json) ----

def default_folder() -> str:
    return canonical(str(store.root() / "Models"))


def download_settings() -> dict:
    """{"Folder", "ProtectedToken"}: the token itself is in the keyring on Linux (hubtoken.py); ProtectedToken is a
    Windows-encrypted value that is kept as found so the profile still opens on Windows."""
    try:
        value = store.read_json("model-download-settings.json", None)
    except (OSError, ValueError):
        value = None
    if not isinstance(value, dict):
        value = {}
    folder = value.get("Folder")
    if not isinstance(folder, str) or not os.path.isabs(folder):
        value["Folder"] = default_folder()
    value.setdefault("ProtectedToken", "")
    return value


def save_download_folder(folder: str) -> dict:
    path = canonical(folder)
    no_links(path)
    # An unreadable settings file is kept as it is: never replace it with defaults.
    try:
        saved = store.read_json("model-download-settings.json", None)
    except (OSError, ValueError, UnicodeDecodeError) as error:
        raise ValueError("Download settings could not be read. Existing file preserved. Repair model-download-settings.json before changing the folder.") from error
    if saved is not None and not isinstance(saved, dict):
        raise ValueError("Download settings could not be read. Existing file preserved. Repair model-download-settings.json before changing the folder.")
    value = download_settings()
    value["Folder"] = path
    store.write_json("model-download-settings.json", value)
    return value


def storage_space(folder: str) -> str:
    probe = folder
    while probe and not os.path.exists(probe):
        parent = os.path.dirname(probe)
        if parent == probe:
            break
        probe = parent
    try:
        return f"{size_text(shutil.disk_usage(probe).free)} free on {_mount(probe)}"
    except OSError:
        return "Free space unavailable"


def _mount(path: str) -> str:
    path = os.path.realpath(path)
    while not os.path.ismount(path):
        parent = os.path.dirname(path)
        if parent == path:
            break
        path = parent
    return path
