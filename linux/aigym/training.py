"""Training lab: drives shared/runtime/Train-LocalAdapter.py exactly as LocalTraining.cs does."""
from __future__ import annotations

import fcntl
import json
import os
import re
import signal
import subprocess
import threading
import time
import uuid
from dataclasses import asdict, dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Callable

from . import children, netjson, store

DEVICE = re.compile(r"\A(?:cpu|(?:cuda|xpu|rocm|mps)(?::(?:0|[1-9][0-9]?))?)\Z")
PRESETS = (("Quick check · 20 steps", 20, 512, 8), ("Standard · 400 steps", 400, 1024, 8))
RESUMABLE = {"Ready", "Interrupted", "Training", "Starting", "Resuming", "Error"}
PAUSE_TEXT = "Stop at the next optimizer boundary"


def runtime_dir() -> Path:
    here = Path(__file__).resolve().parent
    for candidate in (Path(os.environ["AIGYM_RUNTIME_DIR"]) if os.environ.get("AIGYM_RUNTIME_DIR") else None,
                      here / "runtime", here.parent.parent / "shared" / "runtime", Path("/usr/share/aigym/runtime")):
        if candidate and (candidate / "Train-LocalAdapter.py").exists():
            return candidate
    raise FileNotFoundError("The AI Gym Python helpers were not found. Set AIGYM_RUNTIME_DIR.")


def runs_folder() -> Path:
    return store.root() / "agent-labs" / "training"


def run_folder(run_id: str) -> Path:
    return runs_folder() / run_id


@dataclass
class Spec:
    Base: str
    Bundle: str
    Output: str
    Steps: int = 20
    SequenceLength: int = 512
    Rank: int = 8
    LearningRate: float = 0.0002
    Device: str = "cpu"
    Seed: int = 3407
    CheckpointEvery: int = 1
    DeviceName: str | None = None

    def serialize(self) -> str:
        """Compact JSON as JsonSerializer writes LocalTrainingSpec; DeviceName is omitted when null."""
        value = asdict(self)
        if value["DeviceName"] is None:
            del value["DeviceName"]
        return netjson.dumps(value)

    def validate(self) -> None:
        base = Path(self.Base)
        if not base.is_absolute() or not (base / "config.json").is_file():
            raise ValueError("Choose an existing local Transformers base folder, not GGUF.")
        if not (Path(self.Bundle) / "manifest.json").is_file():
            raise ValueError("Choose or export an approved training bundle.")
        if not (1 <= self.Steps <= 100000 and 16 <= self.SequenceLength <= 4096 and 1 <= self.Rank <= 64
                and 0 < self.LearningRate <= 0.01 and 1 <= self.CheckpointEvery <= 100 and DEVICE.match(self.Device)):
            raise ValueError("Invalid bounded training configuration.")


def read_shared(path: Path) -> str:
    with open(path, "r", encoding="utf-8-sig") as stream:
        return stream.read()


def state(folder: Path) -> str:
    path = folder / "status.json"
    if not path.exists():
        return "Not started"
    try:
        return json.loads(read_shared(path)).get("state") or "Unknown"
    except (OSError, ValueError):
        return "Unknown"


@dataclass
class RunItem:
    id: str
    state: str
    base: str
    modified: datetime

    @property
    def shown_state(self) -> str:
        return "Paused" if self.state == "Interrupted" else self.state


def list_runs() -> list[RunItem]:
    items = []
    if runs_folder().is_dir():
        for folder in runs_folder().iterdir():
            try:
                uuid.UUID(folder.name)
            except ValueError:
                continue
            if not folder.is_dir():
                continue
            try:
                base = json.loads(read_shared(folder / "config.json"))["Base"].rstrip("\\/")
                base = re.split(r"[\\/]", base)[-1]
            except (OSError, ValueError, KeyError):
                base = ""
            items.append(RunItem(folder.name, state(folder), base, datetime.fromtimestamp(folder.stat().st_mtime, timezone.utc)))
    return sorted(items, key=lambda r: r.modified, reverse=True)


def read_spec(run_id: str) -> Spec:
    return Spec(**json.loads(read_shared(run_folder(run_id) / "config.json")))


def python_for(run_id: str) -> str | None:
    path = run_folder(run_id) / "python.json"
    return json.loads(read_shared(path)) if path.exists() else None


def resumable(run_id: str) -> bool:
    return python_for(run_id) is not None and state(run_folder(run_id)) in RESUMABLE


class Stopped(Exception):
    """The run stopped at an optimizer boundary; committed checkpoints are kept."""


class Operation:
    """One training process at a time. stop() asks for the next checkpoint, then kills after 30 s."""

    def __init__(self) -> None:
        self.process: subprocess.Popen | None = None
        self.stop_requested: float | None = None
        self.spec: Spec | None = None

    def stop(self) -> None:
        if self.spec and self.stop_requested is None:
            Path(self.spec.Output, "pause.request").write_text(PAUSE_TEXT, encoding="utf-8")
            self.stop_requested = time.monotonic()

    def _kill(self) -> None:
        if self.process and self.process.poll() is None:
            try:
                os.killpg(self.process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def run(self, python: str, spec: Spec, probe: bool, progress: Callable[[dict], None]) -> dict:
        spec.validate()
        if not Path(python).is_file() or not os.access(python, os.X_OK):
            raise ValueError("Choose an existing Python interpreter.")
        script = runtime_dir() / "Train-LocalAdapter.py"
        output = Path(spec.Output)
        output.mkdir(parents=True, exist_ok=True)
        self.spec, self.stop_requested = spec, None
        with open(output / "execution.lease", "a+b") as lease:
            try:
                fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise RuntimeError("Another AI Gym window is driving this run.") from None
            config = output / "config.json"
            serialized = spec.serialize()
            if config.exists() and read_shared(config) != serialized:
                raise RuntimeError("Saved training configuration differs; create a new training experiment.")
            config.write_text(serialized, encoding="utf-8")
            (output / "pause.request").unlink(missing_ok=True)
            store.atomic_json(output / "status.json", {"state": "Starting", "step": 0, "total": spec.Steps, "elapsedSeconds": 0,
                                                     "detail": "Starting selected local Python runtime. No optimizer step reported yet; retained checkpoints remain on disk."})
            args = [python, "-u", str(script), "--config", str(config)] + (["--probe"] if probe else [])
            with open(output / "runtime.log", "wb") as log:
                self.process = children.popen(args, stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                                                cwd=str(Path(python).parent), start_new_session=True)
            last = ""
            try:
                while True:
                    try:
                        text = read_shared(output / "status.json")
                        if text != last:
                            last = text
                            progress(json.loads(text))
                    except (OSError, ValueError):
                        pass
                    if self.process.poll() is not None:
                        break
                    if self.stop_requested and time.monotonic() - self.stop_requested > 30:
                        self._kill()
                        raise Stopped("Training stop deadline reached; last committed checkpoint retained.")
                    time.sleep(0.2)
            finally:
                self._kill()
            final = json.loads(read_shared(output / "status.json"))
            progress(final)
            if final.get("state") == "Interrupted":
                raise Stopped("Stopped at a training boundary; resume the retained run.")
            if self.process.returncode != 0 or final.get("state") != ("Ready" if probe else "Completed"):
                raise RuntimeError(final.get("error") or "Training runtime exited without a completed observation. Inspect the retained log and checkpoints.")
            return final


def new_run_id() -> str:
    return str(uuid.uuid4())


def prepare(python: str, spec_values: dict, progress: Callable[[dict], None], operation: Operation, run_id: str | None = None) -> str:
    """Check setup: a new run folder whose probe must end Ready; python.json then records the interpreter.

    The caller may choose the id first, so a run folder the probe created stays reachable when the probe fails."""
    run_id = run_id or str(uuid.uuid4())
    spec = Spec(Output=str(run_folder(run_id)), **spec_values)
    operation.run(python, spec, True, progress)
    store.atomic_json(run_folder(run_id) / "python.json", python)
    return run_id


def start(run_id: str, progress: Callable[[dict], None], operation: Operation) -> dict:
    python = python_for(run_id)
    if not python:
        raise RuntimeError("Check setup for this run first.")
    return operation.run(python, read_spec(run_id), False, progress)


def tail_lines(path: Path, limit_bytes: int = 2 << 20, limit_lines: int = 2000) -> list[str]:
    with open(path, "rb") as stream:
        stream.seek(0, os.SEEK_END)
        size = stream.tell()
        stream.seek(max(0, size - limit_bytes))
        data = stream.read()
    lines = data.decode("utf-8", "replace").split("\n")
    if size > limit_bytes:
        lines = lines[1:]
    return [x for x in lines if x.strip()][-limit_lines:]


@dataclass
class Checkpoint:
    """LocalTrainingCheckpoint: folder name, when it was saved, its step when its metadata reads, and what was observed."""
    directory: str
    saved: float
    step: int | None
    state: str


@dataclass
class Evidence:
    status: dict
    metrics: list[tuple[int, float, float]]
    validations: list[tuple[int, float]]
    checkpoints: list[Checkpoint]
    latest: dict | None
    servable: bool
    folder: str = ""
    id: str = ""

    def to_json(self) -> dict:
        """The evidence object Windows serializes for Raw evidence (JSON)."""
        return {"Id": self.id, "Folder": self.folder, "Status": self.status,
                "ValidationMetrics": [{"step": s, "loss": v} for s, v in self.validations],
                "Checkpoints": [{"Directory": c.directory, "SavedAt": datetime.fromtimestamp(c.saved, timezone.utc).isoformat().replace("+00:00", "Z"),
                                 "Step": c.step, "State": c.state} for c in self.checkpoints],
                "MetricsWindow": METRICS_WINDOW,
                "Metrics": [{"step": s, "loss": v, "elapsedSeconds": e} for s, v, e in self.metrics],
                "Checkpoint": self.latest}


METRICS_WINDOW = "Latest 2 MiB / up to 2,000 runtime events, deduplicated by optimizer step; full journal retained on disk."


def evidence(run_id: str) -> Evidence:
    folder = run_folder(run_id)
    try:
        status = json.loads(read_shared(folder / "status.json"))
    except (OSError, ValueError):
        status = {"state": "Not started"}
    events = []
    if (folder / "events.jsonl").exists():
        for line in tail_lines(folder / "events.jsonl"):
            try:
                value = json.loads(line)
                if isinstance(value, dict):
                    events.append(value)
            except ValueError:
                continue
    metrics: dict[int, tuple[int, float, float]] = {}
    validations: dict[int, tuple[int, float]] = {}
    for e in events:
        if "loss" in e and e.get("event", "optimizer") == "optimizer":
            metrics[e["step"]] = (e["step"], float(e["loss"]), float(e.get("elapsedSeconds", 0)))
        if e.get("event") == "validation" and "evaluationLoss" in e:
            validations[e["step"]] = (e["step"], float(e["evaluationLoss"]))
    checkpoints = []
    for path in folder.glob("checkpoint-*") if folder.is_dir() else ():
        if not path.is_dir():
            continue
        try:
            saved = path.stat().st_mtime
            step = json.loads(read_shared(path / "checkpoint.json"))["step"]
            if not isinstance(step, int):
                raise ValueError("step is not a whole number")
            checkpoints.append(Checkpoint(path.name, saved, step, "Committed metadata observed"))
        except FileNotFoundError:
            continue
        except (OSError, ValueError, KeyError, TypeError) as error:
            checkpoints.append(Checkpoint(path.name, path.stat().st_mtime, None, "Metadata unavailable · " + type(error).__name__))
    checkpoints.sort(key=lambda c: (c.saved, c.step if c.step is not None else -1, c.directory), reverse=True)
    latest = None
    if (folder / "latest.json").exists():
        try:
            latest = json.loads(read_shared(folder / "latest.json"))
        except (OSError, ValueError):
            latest = None
    return Evidence(status, sorted(metrics.values()), sorted(validations.values()), checkpoints[:3], latest,
                    (folder / "adapter-manifest.json").exists(), str(folder), run_id)


def live_line(status: dict) -> str:
    text = status.get("state", "Unknown")
    if "loss" in status:
        return f"{text} · loss {float(status['loss']):.4f}"
    if status.get("detail"):
        return f"{text} · {status['detail']}"
    return text


def recent_bundles() -> list[dict]:
    try:
        items = store.read_json("training-bundles.json", []) or []
    except (OSError, ValueError):
        items = []
    return [b for b in items if isinstance(b, dict) and (Path(b.get("Path", "")) / "manifest.json").exists()]


def bundle_id(bundle: str) -> str | None:
    """ReadTrainingBundleId: the dataset id a bundle's manifest records, so Compare can pick the same dataset."""
    try:
        value = netjson.loads((Path(bundle) / "manifest.json").read_text(encoding="utf-8-sig")).get("Id")
    except (OSError, ValueError, AttributeError):
        return None
    try:
        return str(uuid.UUID(str(value)))
    except ValueError:
        return None


def remember_bundle(name: str, path: Path) -> None:
    """Adds the bundle to the recent choices. An unreadable training-bundles.json is kept as it is (ValueError)."""
    try:
        items = store.read_json("training-bundles.json", None)
    except (OSError, ValueError, UnicodeDecodeError) as error:
        raise ValueError("training-bundles.json could not be read. Existing file preserved.") from error
    if items is None:
        items = []
    if not isinstance(items, list):
        raise ValueError("training-bundles.json could not be read. Existing file preserved.")
    items = [{"Name": name, "Path": str(path)}] + [b for b in items if isinstance(b, dict) and b.get("Path") != str(path)]
    store.write_json("training-bundles.json", items[:50])


def probe_device(python: str, backend: str, gpu: str | None = None) -> dict:
    """Check-PythonRuntime.py: confirms PyTorch can train on the chosen backend before any model loads."""
    result = store.root() / "runtime-setup" / f"probe-{uuid.uuid4().hex}.json"
    result.parent.mkdir(parents=True, exist_ok=True)
    args = [python, str(runtime_dir() / "Check-PythonRuntime.py"), "--backend", backend, "--training", "--allow-sole-device", "--result", str(result)]
    if gpu:
        args += ["--gpu", gpu]
    try:
        children.run(args, cwd=str(runtime_dir()), capture_output=True, timeout=600, check=False)
        value = json.loads(result.read_text(encoding="utf-8"))
    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
        value = {"Error": f"The compute check did not finish: {error}"}
    finally:
        result.unlink(missing_ok=True)
    return value
