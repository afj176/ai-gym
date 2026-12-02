"""Hugging Face datasets: search, review before download, then fetch one split as Parquet at a pinned commit.

Mirrors windows/src/AiGym/HubDatasets.cs. Only metadata and Parquet files are fetched; a dataset's loading script or
other code is never downloaded or run. A Hugging Face read token (hubtoken.py), when there is one, opens gated
datasets; it is sent to huggingface.co and datasets-server.huggingface.co only, never to the storage hosts they
redirect to.
"""
from __future__ import annotations

import json
import os
import re
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable
from urllib.parse import quote, unquote

from . import sources, web
from .datasets import DatasetError

API = "https://huggingface.co/api/datasets"
VIEWER = "https://datasets-server.huggingface.co"
# One split is downloaded up to this size; later Parquet files of a larger split are left on the Hub.
MAX_DOWNLOAD_BYTES = 256 * 1024 * 1024
HUB_HOSTS = ("huggingface.co", "datasets-server.huggingface.co")
TASKS = (("Any task", ""), ("Text generation", "text-generation"), ("Question answering", "question-answering"),
         ("Summarization", "summarization"), ("Translation", "translation"))
LICENSES = (("Any licence", ""), ("Apache-2.0", "apache-2.0"), ("MIT", "mit"), ("CC BY 4.0", "cc-by-4.0"),
            ("CC BY-SA 4.0", "cc-by-sa-4.0"), ("CC0 1.0", "cc0-1.0"))

_REPO = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,95}(/[a-zA-Z0-9][a-zA-Z0-9_.-]{0,95})?\Z")
_PART = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.+-]{0,119}\Z")
_EXACT = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\Z")
_COMMIT = re.compile(r"[a-f0-9]{40}\Z")


@dataclass(frozen=True)
class HubDataset:
    id: str
    license: str
    tags: tuple[str, ...]
    downloads: int
    likes: int
    updated: str
    gated: bool

    @property
    def name(self) -> str:
        return self.id.split("/")[-1]

    def tagged(self, prefix: str) -> list[str]:
        return [t[len(prefix):] for t in self.tags if t.startswith(prefix)]

    @property
    def size(self) -> str:
        """The Hub's size bucket, such as 10K<n<100K. Search results carry no exact row count."""
        found = self.tagged("size_categories:")
        return found[0] if found else ""

    @property
    def tasks(self) -> list[str]:
        return self.tagged("task_categories:")

    @property
    def formats(self) -> list[str]:
        return self.tagged("format:")

    @property
    def non_commercial(self) -> bool:
        return "-nc" in self.license.lower()


@dataclass(frozen=True)
class HubSplit:
    config: str
    split: str
    rows: int
    parquet_bytes: int

    def __str__(self) -> str:
        return f"{'' if self.config == 'default' else self.config + ' · '}{self.split} · {self.rows:,} rows · {web.size_text(self.parquet_bytes)}"


@dataclass(frozen=True)
class HubParquetFile:
    config: str
    split: str
    path: str
    size: int


@dataclass(frozen=True)
class HubReview:
    """Everything known before download. parquet_revision is the commit of the Hub's Parquet copy that files are fetched from."""
    id: str
    revision: str
    parquet_revision: str
    license: str
    gated: bool
    splits: tuple[HubSplit, ...]
    files: tuple[HubParquetFile, ...] = ()


@dataclass(frozen=True)
class HubDownload:
    paths: list[str]
    files: int
    files_available: int
    bytes: int


@dataclass(frozen=True)
class HubPreview:
    columns: list[str]
    types: list[str]
    rows: list[list[Any]] = field(default_factory=list)


def repo(value: str) -> str:
    # Dataset IDs are owner/name; a few old ones have no owner.
    if not isinstance(value, str) or not _REPO.match(value) or ".." in value:
        raise DatasetError("Enter a Hugging Face dataset ID such as owner/name.")
    return value


def _part(value: str) -> str:
    if not _PART.match(value) or ".." in value:
        raise OSError("The Hub returned a subset, split or file name that cannot be stored safely.")
    return value


def page(dataset_id: str) -> str:
    return "https://huggingface.co/datasets/" + repo(dataset_id)


def _allowed(host: str) -> bool:
    return host in HUB_HOSTS or host.endswith(".huggingface.co") or host.endswith(".hf.co")


def _failure(status: int, host: str) -> str:
    if status in (401, 403):
        return ("This dataset needs access. Open its page on Hugging Face to accept its terms, then add a Hugging Face "
                "read token under Models › Find models.")
    if status == 404:
        return "The dataset was not found, or your account cannot open it."
    if status == 429:
        return "Hugging Face rate limit reached. Wait a minute before trying again."
    if host.startswith("datasets-server"):
        return ("Hugging Face has no preview of this dataset, so it cannot be reviewed here. Download its files from "
                "the dataset page and add them as your own files.")
    return f"Hugging Face answered {status}."


def _text(value: Any, key: str) -> str:
    item = value.get(key) if isinstance(value, dict) else None
    return item if isinstance(item, str) else ""


def _number(value: Any, key: str) -> int:
    item = value.get(key) if isinstance(value, dict) else None
    return item if isinstance(item, int) and not isinstance(item, bool) else 0


def _gate(value: dict) -> bool:
    return "gated" in value and value["gated"] not in (False, None)


def _license(value: dict, tags: list[str]) -> str:
    card = value.get("cardData")
    if isinstance(card, dict) and "license" in card:
        license = card["license"]
        if isinstance(license, str):
            return license
        if isinstance(license, list):
            return ", ".join(x for x in license if isinstance(x, str))
    return next((t[len("license:"):] for t in tags if t.startswith("license:")), "")


def _dataset(value: Any) -> HubDataset:
    value = value if isinstance(value, dict) else {}
    tags = [t for t in value.get("tags", []) if isinstance(t, str)] if isinstance(value.get("tags"), list) else []
    return HubDataset(_text(value, "id"), _license(value, tags), tuple(tags), _number(value, "downloads"), _number(value, "likes"),
                      _text(value, "lastModified"), _gate(value))


def _type(kind: Any) -> str:
    if isinstance(kind, list):
        return "list"
    if isinstance(kind, dict):
        if isinstance(kind.get("dtype"), str):
            return kind["dtype"]
        if isinstance(kind.get("_type"), str):
            return kind["_type"].lower()
        return "struct"
    return ""


class HubClient:
    def __init__(self, token: Callable[[], str] | None = None, transport: web.Transport | None = None) -> None:
        self.token = token or (lambda: "")
        self.transport = transport or web.https

    def _headers(self, host: str) -> dict:
        # The token goes to the Hub and its dataset viewer only, never to the storage hosts they redirect to.
        secret = self.token() if host in HUB_HOSTS else ""
        return {"Authorization": "Bearer " + secret} if secret else {}

    def _get(self, url: str) -> str:
        reply, _ = web.send(self.transport, url, _allowed, self._headers, _failure, "The Hub returned an unsupported download host.")
        data = web.body(reply, web.MAX_JSON_BYTES, "Hub metadata exceeds the supported size.")
        try:
            return data.decode("utf-8")
        except UnicodeDecodeError as error:
            raise OSError("Hugging Face returned something that is not JSON.") from error

    def _json(self, url: str) -> Any:
        try:
            return json.loads(self._get(url))
        except ValueError as error:
            raise OSError("Hugging Face returned something that is not JSON.") from error

    def search(self, query: str, task: str = "", license: str = "") -> list[HubDataset]:
        """Searches by words, or opens one dataset when the query is an exact owner/name ID. Sorted by downloads."""
        query = query.strip()
        if _EXACT.match(query):
            return [_dataset(self._json(API + "/" + repo(query)))]
        url = f"{API}?limit=50&full=true&sort=downloads&direction=-1&search={quote(query, safe='')}"
        if task:
            url += "&filter=" + quote("task_categories:" + task, safe="")
        if license:
            url += "&filter=" + quote("license:" + license, safe="")
        found = self._json(url)
        if not isinstance(found, list):
            raise OSError("Hugging Face returned an unexpected search result.")
        return [d for d in map(_dataset, found) if d.id]

    def review(self, dataset_id: str) -> HubReview:
        """Commit, licence, access, and every subset and split with its row count and Parquet size."""
        repo(dataset_id)
        info = self._json(API + "/" + dataset_id)
        info = info if isinstance(info, dict) else {}
        revision, gated, license = _text(info, "sha"), _gate(info), _dataset(info).license
        parquet_revision = _text(self._json(API + "/" + dataset_id + "/revision/" + quote("refs/convert/parquet", safe="")), "sha")
        if not _COMMIT.match(revision) or not _COMMIT.match(parquet_revision):
            raise OSError("Hugging Face did not return a commit to pin this dataset to.")
        listed = self._json(VIEWER + "/parquet?dataset=" + quote(dataset_id, safe=""))
        files = listed.get("parquet_files") if isinstance(listed, dict) else None
        if not isinstance(files, list):
            raise OSError("Hugging Face lists no Parquet files for this dataset.")
        found: list[HubParquetFile] = []
        for item in files:
            # The path is taken from the listed URL but the commit is ours, so every file comes from the pinned commit.
            match = re.search(r"/resolve/refs%2Fconvert%2Fparquet/(.+)$", _text(item, "url"))
            if not match:
                continue
            path = unquote(match.group(1))
            for part in path.split("/"):
                _part(part)
            found.append(HubParquetFile(_text(item, "config"), _text(item, "split"), path, _number(item, "size")))
        have = {(f.config, f.split) for f in found}
        size = self._json(VIEWER + "/size?dataset=" + quote(dataset_id, safe=""))
        body = size.get("size") if isinstance(size, dict) else None
        listed_splits = body.get("splits") if isinstance(body, dict) else None
        splits = [HubSplit(_text(s, "config"), _text(s, "split"), _number(s, "num_rows"), _number(s, "num_bytes_parquet_files"))
                  for s in (listed_splits if isinstance(listed_splits, list) else [])]
        # Keep only splits that have files to download, training splits first (a stable sort, like OrderBy).
        splits = sorted((s for s in splits if (s.config, s.split) in have), key=lambda s: 0 if s.split.lower().startswith("train") else 1)
        if not splits:
            raise OSError("Hugging Face lists no downloadable split for this dataset.")
        return HubReview(dataset_id, revision, parquet_revision, license, gated, tuple(splits), tuple(found))

    def first_rows(self, dataset_id: str, config: str, split: str) -> HubPreview:
        """The first rows of a split with their column types, from the dataset viewer. Nothing is written to disk."""
        text = self._get(f"{VIEWER}/first-rows?dataset={quote(repo(dataset_id), safe='')}&config={quote(config, safe='')}&split={quote(split, safe='')}")
        try:
            plain, cells = json.loads(text), sources.parse_json(text)
        except ValueError as error:
            raise OSError("Hugging Face returned something that is not JSON.") from error
        if not isinstance(plain, dict) or not isinstance(plain.get("features"), list) or "rows" not in plain:
            raise OSError("Hugging Face returned no preview rows.")
        columns = [_text(f, "name") for f in plain["features"]]
        types = [_type(f.get("type")) if isinstance(f, dict) else "" for f in plain["features"]]
        rows = []
        listed = cells.get("rows")
        for item in (listed.items[:100] if isinstance(listed, sources.Node) and listed.kind == "array" else []):
            row = item.get("row") if isinstance(item, sources.Node) else sources.MISSING
            rows.append([row.get(c) if isinstance(row, sources.Node) else sources.MISSING for c in columns])
        return HubPreview(columns, types, rows)

    def folder(self, review: HubReview, root: str | Path) -> Path:
        """Where a split's files are kept: dataset-sources/huggingface/<owner>/<name>/<parquet commit>."""
        return Path(os.path.abspath(Path(root, "dataset-sources", "huggingface", *repo(review.id).split("/"), review.parquet_revision)))

    def download(self, review: HubReview, split: HubSplit, root: str | Path, progress: Callable[[int, int], None] | None = None,
                 cancel: web.Cancel = None) -> HubDownload:
        """Downloads a split's Parquet files, in order, into root until MAX_DOWNLOAD_BYTES would be passed.
        Files already there with the right size are reused. Each file is written beside its target and renamed when complete."""
        every = sorted((f for f in review.files if f.config == split.config and f.split == split.split), key=lambda f: f.path.encode("utf-8"))
        chosen: list[HubParquetFile] = []
        total = 0
        for file in every:
            if chosen and total + file.size > MAX_DOWNLOAD_BYTES:
                break
            chosen.append(file)
            total += file.size
        if not chosen:
            raise OSError("This split has no Parquet files.")
        if total > 4 * MAX_DOWNLOAD_BYTES:
            raise OSError(f"The first file of this split is {web.size_text(total)}, which is too large to open here.")
        folder = self.folder(review, root)
        paths: list[str] = []
        done = 0
        for file in chosen:
            target = Path(os.path.abspath(folder.joinpath(*file.path.split("/"))))
            if not str(target).startswith(str(folder) + os.sep):
                raise OSError("A file would be stored outside the dataset folder.")
            paths.append(str(target))
            if target.is_file() and target.stat().st_size == file.size:
                done += file.size
                if progress:
                    progress(done, total)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            part = target.with_name(f"{target.name}.{uuid.uuid4().hex}.part")
            try:
                url = (f"https://huggingface.co/datasets/{review.id}/resolve/{review.parquet_revision}/"
                       + "/".join(quote(p, safe="") for p in file.path.split("/")))
                reply, _ = web.send(self.transport, url, _allowed, self._headers, _failure, "The Hub returned an unsupported download host.")
                try:
                    # As on Windows: 45 seconds for the headers, then 60 seconds at most without data.
                    reply.stall_after(60)
                    written = 0
                    with open(part, "xb") as output:
                        while True:
                            web.stop_if(cancel)
                            chunk = reply.read(1 << 16)
                            if not chunk:
                                break
                            written += len(chunk)
                            if written > file.size:
                                raise OSError("A file is larger than Hugging Face listed.")
                            output.write(chunk)
                            if progress:
                                progress(done + written, total)
                    if written != file.size:
                        raise OSError("The download ended early. Try again.")
                finally:
                    reply.close()
                os.replace(part, target)
                done += file.size
            finally:
                try:
                    part.unlink()
                except FileNotFoundError:
                    pass
        return HubDownload(paths, len(chosen), len(every), total)


def label(review: HubReview, split: HubSplit) -> str:
    """The table's name: the dataset, the subset when it is not the default, and the split."""
    return review.id + " · " + ("" if split.config == "default" else split.config + " · ") + split.split


def origin(review: HubReview, split: HubSplit) -> str:
    return f"Hugging Face · {review.id} · {split.config}/{split.split} · commit {review.parquet_revision} (Parquet copy of {review.revision})"
