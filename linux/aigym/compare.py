"""Compare models: the same held-out prompts to two connections, kept as evidence.

Mirrors MainWindow.GymCompare.cs and GymComparisonEvidence.cs.
"""
from __future__ import annotations

import fcntl
import os
import threading
import time
import uuid
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

from . import connections, datasets, netjson, store
from .datasets import is_blank

QUALIFICATION = "Up to ten held-out examples; displayed output, client latency, and exact match are observations, not a general quality score."
MAX_PROMPTS = 10
OUTPUT_TOKENS = 512


def folder() -> Path:
    return store.root() / "comparisons"


def dotnet_trim(text: str) -> str:
    start, end = 0, len(text)
    while start < end and is_blank(text[start]):
        start += 1
    while end > start and is_blank(text[end - 1]):
        end -= 1
    return text[start:end]


def side(connection: connections.Connection) -> dict:
    return {"Id": connection.id, "Model": connection.model, "Endpoint": connection.endpoint}


def display_state(path: Path, state: str | None) -> str:
    """A Running file is live only while its writer holds the lease lock."""
    if state != "Running":
        return state or "Unknown"
    lease = Path(str(path) + ".lease")
    if not lease.exists():
        return "Interrupted"
    try:
        with open(lease, "rb") as handle:
            fcntl.flock(handle, fcntl.LOCK_SH | fcntl.LOCK_NB)
            fcntl.flock(handle, fcntl.LOCK_UN)
    except BlockingIOError:
        return "Running"
    except OSError:
        return "Interrupted"
    return "Interrupted"


@dataclass
class Evidence:
    path: Path
    data: dict

    @property
    def state(self) -> str:
        return display_state(self.path, self.data.get("State"))

    def pairs(self) -> list[tuple[dict, dict | None]]:
        rows = self.data.get("Rows") or []
        return [(rows[i], rows[i + 1] if i + 1 < len(rows) else None) for i in range(0, len(rows), 2)]


def list_evidence() -> list[Evidence]:
    items = []
    if folder().is_dir():
        for path in folder().glob("*.json"):
            try:
                data = netjson.loads(path.read_text(encoding="utf-8-sig"))
                if all(k in data for k in ("State", "Baseline", "Candidate")):
                    items.append(Evidence(path, data))
            except (OSError, ValueError):
                continue
    return sorted(items, key=lambda e: e.path.stat().st_mtime, reverse=True)


def prompts(dataset: datasets.Dataset) -> list[datasets.Example]:
    held = datasets.held_out(dataset)
    return [x for x in dataset.examples if x.entity in held][:MAX_PROMPTS]


def run(dataset: datasets.Dataset, baseline: connections.Connection, candidate: connections.Connection,
        progress: Callable[[str, Evidence], None], cancelled: threading.Event) -> Evidence:
    if baseline.id == candidate.id:
        raise ValueError("Choose two different connections.")
    examples = prompts(dataset)
    if not examples:
        raise ValueError("This dataset has no held-out examples.")
    path = folder() / f"{uuid.uuid4()}.json"
    path.parent.mkdir(parents=True, exist_ok=True)
    lease_fd = os.open(str(path) + ".lease", os.O_CREAT | os.O_EXCL | os.O_RDWR, 0o600)
    fcntl.flock(lease_fd, fcntl.LOCK_EX)
    data = {"Id": path.stem, "State": "Running", "Dataset": dataset.id, "SourceHash": dataset.source_hash,
            "Baseline": side(baseline), "Candidate": side(candidate), "Rows": [], "Qualification": QUALIFICATION}
    evidence = Evidence(path, data)
    try:
        store.atomic_json(path, data)
        for number, example in enumerate(examples, 1):
            request = [{"role": m.role, "content": m.content} for m in example.messages[:-1]]
            expected = example.messages[-1].content
            for index, connection in enumerate((baseline, candidate)):
                if cancelled.is_set():
                    raise InterruptedError
                key = connections.keys.get(connection.id)
                limit = connections.fit_output(connection, key, request, OUTPUT_TOKENS)
                progress(f"Prompt {number} of {len(examples)} · {connection.display_name}", evidence)
                text: list[str] = []
                started = time.perf_counter()
                result = connections.stream_chat(connection, key, request, limit, text.append, cancelled)
                elapsed = int((time.perf_counter() - started) * 1000)
                if result.observed_model is not None and result.observed_model != connection.model:
                    raise connections.ChatError(f"{connection.display_name} answered as {result.observed_model}, not {connection.model}.")
                output = "".join(text)
                data["Rows"].append({
                    "EntityHash": store.sha256_hex(example.entity), "Model": connection.model, "Expected": expected,
                    "Output": output, "FinishReason": result.finish_reason, "Milliseconds": elapsed,
                    "ExactMatch": dotnet_trim(output) == dotnet_trim(expected),
                    "Prompt": [{"Role": m["role"], "Content": m["content"]} for m in request] if index == 0 else None,
                })
                store.atomic_json(path, data)
                progress(f"Saved prompt {number} of {len(examples)}", evidence)
        data["State"] = "Completed"
    except (InterruptedError, connections.ChatError) as error:
        data["State"] = "Cancelled" if cancelled.is_set() else "Failed"
        if data["State"] == "Failed":
            raise RuntimeError(str(error)) from error
    except Exception:
        data["State"] = "Cancelled" if cancelled.is_set() else "Failed"
        raise
    finally:
        store.atomic_json(path, data)
        fcntl.flock(lease_fd, fcntl.LOCK_UN)
        os.close(lease_fd)
    return evidence


def side_name(side_value: dict, saved: list[connections.Connection]) -> str:
    match = next((c for c in saved if c.id == side_value.get("Id") and c.model == side_value.get("Model")), None)
    return match.display_name if match else side_value.get("Model", "")
