"""Kaggle datasets: search, list the files of a dataset, then download one file at a pinned version.

Mirrors windows/src/AiGym/KaggleDatasets.cs. A Kaggle dataset is a bundle of files with no row preview, so a file
is previewed only after it is downloaded. Public datasets need no account and no token is used. Nothing in a
dataset is ever run.
"""
from __future__ import annotations

import json
import os
import re
import uuid
import zipfile
from dataclasses import dataclass, replace
from pathlib import Path, PurePosixPath
from typing import Any, Callable
from urllib.parse import quote

from . import sources, web
from .datasets import DatasetError

API = "https://www.kaggle.com/api/v1/datasets"
MAX_DOWNLOAD_BYTES = 2048 * 1024 * 1024
MAX_FILE_BYTES = sources.MAX_FILE_BYTES
# Every file type AI Gym reads, Parquet included (DatasetSources.Extensions).
READABLE = sources.EXTENSIONS

_REFERENCE = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,95}/[a-zA-Z0-9][a-zA-Z0-9_.-]{0,95}\Z")
_EXACT = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\Z")
_RESERVED = re.compile(r"(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(?:\.|\Z)", re.IGNORECASE)


@dataclass(frozen=True)
class KaggleDataset:
    ref: str
    title: str
    subtitle: str
    bytes: int
    license: str
    usability: float
    downloads: int
    updated: str
    version: int

    @property
    def non_commercial(self) -> bool:
        return re.search(r"\bNC\b|non-?commercial", self.license, re.IGNORECASE) is not None


@dataclass(frozen=True)
class KaggleFile:
    name: str
    bytes: int

    @property
    def readable(self) -> bool:
        """Whether Add dataset can read this kind of file here."""
        return PurePosixPath(self.name.replace("\\", "/")).suffix.lower() in READABLE


def reference(value: str) -> str:
    if not isinstance(value, str) or not _REFERENCE.match(value) or ".." in value:
        raise DatasetError("Enter a Kaggle dataset as owner/name.")
    return value


def page(ref: str) -> str:
    return "https://www.kaggle.com/datasets/" + reference(ref)


def parts(name: str) -> list[str]:
    """A file name from Kaggle as a safe relative path: no drive, no parent folder, no reserved characters."""
    pieces = name.replace("\\", "/").split("/")
    if not 0 < len(name) <= 240 or any(not p or p in (".", "..") or p.endswith(".") or p.endswith(" ")
                                       or any(ord(c) < 32 or c in '<>:"|?*' for c in p) or _RESERVED.match(p) for p in pieces):
        raise DatasetError("Kaggle lists a file name that cannot be stored safely on this computer.")
    return pieces


def _allowed(host: str) -> bool:
    # Kaggle answers on www.kaggle.com and hands file downloads to Google Cloud Storage.
    return host in ("www.kaggle.com", "storage.googleapis.com")


def _failure(status: int, _host: str) -> str:
    if status in (401, 403, 404):
        return ("Kaggle could not open this dataset. It may not exist, be private, or need its rules accepted on Kaggle's "
                "website first. Download it there and add the file as your own.")
    if status == 429:
        return "Kaggle's rate limit was reached. Wait a minute before trying again."
    return f"Kaggle answered {status}."


def _text(value: Any, key: str) -> str:
    item = value.get(key) if isinstance(value, dict) else None
    return item if isinstance(item, str) else ""


def _number(value: Any, key: str) -> float:
    item = value.get(key) if isinstance(value, dict) else None
    return float(item) if isinstance(item, (int, float)) and not isinstance(item, bool) else 0.0


def _dataset(value: Any) -> KaggleDataset:
    return KaggleDataset(_text(value, "ref"), _text(value, "title"), _text(value, "subtitle"), int(_number(value, "totalBytes")),
                         _text(value, "licenseName"), _number(value, "usabilityRating"), int(_number(value, "downloadCount")),
                         _text(value, "lastUpdated"), int(_number(value, "currentVersionNumber")))


class KaggleClient:
    def __init__(self, transport: web.Transport | None = None) -> None:
        self.transport = transport or web.https

    def _send(self, url: str, timeout: float = 45) -> web.Reply:
        reply, _ = web.send(self.transport, url, _allowed, lambda _host: {}, _failure, "Kaggle returned an unsupported download host.", timeout)
        return reply

    def _json(self, url: str) -> Any:
        data = web.body(self._send(url), web.MAX_JSON_BYTES, "Kaggle's answer exceeds the supported size.")
        try:
            return json.loads(data.decode("utf-8"))
        except ValueError as error:
            raise OSError("Kaggle returned something that is not JSON.") from error

    def search(self, query: str) -> list[KaggleDataset]:
        """Searches by words, or opens one dataset when the query is an exact owner/name. Kaggle returns 20 per page."""
        query = query.strip()
        if _EXACT.match(query):
            return [self.view(query)]
        found = self._json(API + "/list?page=1&search=" + quote(query, safe=""))
        if not isinstance(found, list):
            raise OSError("Kaggle returned an unexpected search result.")
        return [d for d in map(_dataset, found) if _EXACT.match(d.ref)]

    def view(self, ref: str) -> KaggleDataset:
        """Licence, size and the current version, which downloads are pinned to."""
        dataset = _dataset(self._json(API + "/view/" + reference(ref)))
        if dataset.version < 1:
            raise OSError("Kaggle did not return a version to pin this dataset to.")
        return replace(dataset, ref=ref)

    def files(self, ref: str) -> list[KaggleFile]:
        """The files of a dataset with their sizes, up to 20 pages."""
        found: list[KaggleFile] = []
        token = ""
        for _ in range(20):
            document = self._json(API + "/list/" + reference(ref) + ("?pageToken=" + quote(token, safe="") if token else ""))
            listed = document.get("datasetFiles") if isinstance(document, dict) else None
            for item in listed if isinstance(listed, list) else []:
                name = _text(item, "name")
                if name:
                    found.append(KaggleFile(name, int(_number(item, "totalBytes"))))
            token = _text(document, "nextPageToken")
            if not token:
                break
        return found

    def target(self, dataset: KaggleDataset, file: KaggleFile, root: str | Path) -> Path:
        """Where a file is kept: dataset-sources/kaggle/<owner>/<name>/v<version>/<file>."""
        folder = Path(os.path.abspath(Path(root, "dataset-sources", "kaggle", *reference(dataset.ref).split("/"), f"v{dataset.version}")))
        target = Path(os.path.abspath(folder.joinpath(*parts(file.name))))
        if not str(target).startswith(str(folder) + os.sep):
            raise OSError("A file would be stored outside the dataset folder.")
        return target

    def download(self, dataset: KaggleDataset, file: KaggleFile, root: str | Path,
                 progress: Callable[[int, int], None] | None = None, cancel: web.Cancel = None) -> Path:
        """Downloads one file at the dataset's pinned version and returns where it is. A file already there is reused.

        Kaggle sends large files zipped; only the entry with the wanted name is unpacked, to a path chosen here."""
        if not file.readable:
            raise DatasetError(f"{file.name} is not a JSONL, JSON, CSV, TSV or Parquet file.")
        if file.bytes > MAX_FILE_BYTES:
            raise OSError(f"{file.name} is larger than 4 GiB.")
        target = self.target(dataset, file, root)
        if target.is_file() and target.stat().st_size == file.bytes:
            if progress:
                progress(file.bytes, file.bytes)
            return target
        target.parent.mkdir(parents=True, exist_ok=True)
        part = target.with_name(f"{target.name}.{uuid.uuid4().hex}.part")
        unpacked = part.with_name(part.name + ".out")
        try:
            url = f"{API}/download/{dataset.ref}/{quote(file.name, safe='')}?datasetVersionNumber={dataset.version}"
            reply = self._send(url)
            try:
                # As on Windows: 45 seconds for the headers, then 60 seconds at most without data.
                reply.stall_after(60)
                total, written = reply.length or file.bytes, 0
                with open(part, "xb") as output:
                    while True:
                        web.stop_if(cancel)
                        chunk = reply.read(1 << 16)
                        if not chunk:
                            break
                        written += len(chunk)
                        if written > MAX_DOWNLOAD_BYTES:
                            raise OSError(f"{file.name} is more than 2 GiB to download.")
                        output.write(chunk)
                        if progress:
                            progress(written, max(total, written))
                if reply.length is not None and written != reply.length:
                    raise OSError("The download ended early. Try again.")
            finally:
                reply.close()
            with open(part, "rb") as probe:
                zipped = probe.read(4) == b"PK\x03\x04"
            if zipped and not file.name.lower().endswith(".zip"):
                wanted = PurePosixPath(file.name.replace("\\", "/")).name.lower()
                try:
                    archive = zipfile.ZipFile(part)
                except zipfile.BadZipFile as error:
                    raise OSError("Kaggle sent an archive that cannot be opened.") from error
                with archive:
                    entry = next((e for e in archive.infolist() if not e.is_dir()
                                  and PurePosixPath(e.filename.replace("\\", "/")).name.lower() == wanted), None)
                    if entry is None:
                        raise OSError("The archive Kaggle sent does not hold " + PurePosixPath(file.name.replace("\\", "/")).name + ".")
                    if entry.file_size > MAX_FILE_BYTES:
                        raise OSError(f"{file.name} unpacks to more than 4 GiB.")
                    with archive.open(entry) as source, open(unpacked, "xb") as output:
                        size = 0
                        while True:
                            web.stop_if(cancel)
                            chunk = source.read(1 << 16)
                            if not chunk:
                                break
                            # The declared size is not trusted: stop a zip that keeps unpacking.
                            size += len(chunk)
                            if size > MAX_FILE_BYTES:
                                raise OSError(f"{file.name} unpacks to more than 4 GiB.")
                            output.write(chunk)
                os.replace(unpacked, target)
            else:
                os.replace(part, target)
            return target
        finally:
            for leftover in (part, unpacked):
                try:
                    leftover.unlink()
                except FileNotFoundError:
                    pass


def read(path: str | Path, dataset: KaggleDataset, file: KaggleFile, cancel: web.Cancel = None) -> sources.SourceTable:
    """The downloaded file as a table named after the dataset, with where it came from."""
    name = PurePosixPath(file.name.replace("\\", "/")).name
    return sources.named(sources.read_file(path, cancel), f"{dataset.ref} · {name}", f"Kaggle · {dataset.ref} · version {dataset.version} · {file.name}")
