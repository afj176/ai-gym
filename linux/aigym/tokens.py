"""Token lengths of conversations, counted by shared/runtime/Count-Tokens.py with a local base model's tokenizer.

Mirrors windows/src/AiGym/DatasetTokens.cs; shared/CONTRACTS.md "Token lengths" describes it.
"""
from __future__ import annotations

import json
import math
import os
import shutil
import signal
import subprocess
import tempfile
import threading
import uuid
from dataclasses import dataclass
from pathlib import Path
from typing import Sequence

from . import children, netjson, web
from .datasets import DatasetError, Example

# The training lengths Training lab offers; conversations longer than the chosen one stop a run.
TRAINING_LENGTHS = (512, 1024, 2048, 4096)


@dataclass(frozen=True)
class TokenLengths:
    counts: tuple[int, ...]

    @property
    def median(self) -> int:
        return sorted(self.counts)[len(self.counts) // 2] if self.counts else 0

    @property
    def percentile95(self) -> int:
        if not self.counts:
            return 0
        return sorted(self.counts)[min(len(self.counts) - 1, math.ceil(len(self.counts) * .95) - 1)]

    @property
    def longest(self) -> int:
        return max(self.counts) if self.counts else 0

    def over(self, limit: int) -> int:
        return sum(1 for c in self.counts if c > limit)

    def histogram(self, buckets: int) -> list[int]:
        """Counts in `buckets` equal-width bins from 0 to the longest, for a small bar chart."""
        bins = [0] * buckets
        if not self.counts:
            return bins
        width = max(1, self.longest) / buckets
        for c in self.counts:
            bins[min(buckets - 1, int(c / width))] += 1
        return bins


def count(python: str, script: str | Path, base_model: str, examples: Sequence[Example], cancel: web.Cancel = None) -> TokenLengths:
    """Runs Count-Tokens.py with the training Python and the base model's tokenizer; one count per conversation, in order."""
    if not python or not python.strip() or not Path(python).is_file():
        raise DatasetError("Set up Python in Training lab first; token counting uses the same Python as training.")
    if not base_model or not base_model.strip() or not Path(base_model).is_dir():
        raise DatasetError("Choose a local Transformers base model in Training lab first; tokens are counted with its tokenizer.")
    folder = Path(tempfile.gettempdir()) / ("aigym-tokens-" + uuid.uuid4().hex)
    folder.mkdir(parents=True)
    try:
        source, output = folder / "input.jsonl", folder / "counts.json"
        source.write_text("".join(netjson.dumps({"messages": [m.to_json() for m in x.messages]}) + "\n" for x in examples), encoding="utf-8")
        try:
            process = children.popen([python, "-u", str(script), "--base", base_model, "--input", str(source), "--output", str(output)],
                                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, start_new_session=True)
        except OSError as error:
            raise DatasetError("Python could not be started.") from error
        errors: list[bytes] = []
        reader = threading.Thread(target=lambda: errors.append(process.stderr.read()), daemon=True)
        reader.start()
        while True:
            try:
                process.wait(timeout=0.2)
                break
            except subprocess.TimeoutExpired:
                if web.cancelled(cancel):
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except OSError:
                        pass
                    process.wait()
                    raise web.Cancelled()
        reader.join(5)
        if process.returncode != 0:
            lines = b"".join(errors).decode("utf-8", "replace").strip().split("\n")
            reason = lines[-1].strip() if lines else ""
            raise DatasetError("Tokens could not be counted. " + (reason or "Python stopped without a message."))
        try:
            counts = json.loads(output.read_text(encoding="utf-8"))["counts"]
            counted = tuple(int(n) for n in counts)
        except (OSError, ValueError, KeyError, TypeError) as error:
            raise DatasetError("Token counts could not be read.") from error
        if len(counted) != len(examples):
            raise DatasetError("Token counts do not line up with the conversations.")
        return TokenLengths(counted)
    finally:
        shutil.rmtree(folder, ignore_errors=True)
