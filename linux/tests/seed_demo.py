"""Fill a throwaway profile with a dataset, connections, a comparison, an experiment and a paused run.

    AIGYM_DATA_HOME=/tmp/demo python3 linux/tests/seed_demo.py

Used for screenshots of populated pages. Model answers come from shared/tools/fake_openai_server.py;
the training run is synthetic evidence (status, events and a checkpoint), not a real training job.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import threading
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
sys.path.insert(0, str(HERE.parent))
if not os.environ.get("AIGYM_DATA_HOME"):
    raise SystemExit("Set AIGYM_DATA_HOME to a throwaway folder first.")

from aigym import compare, connections, datasets, lab, store, training  # noqa: E402


def main() -> None:
    servers = [subprocess.Popen([sys.executable, str(REPO / "shared" / "tools" / "fake_openai_server.py"), "--port", str(port), "--model", model, *extra], stdout=subprocess.PIPE)
               for port, model, extra in ((18297, "qwen2.5-0.5b-instruct", ["--generic", "--delay", "0.09"]), (18298, "qwen2.5-0.5b-support-lora", ["--delay", "0.04"]))]
    for server in servers:
        server.stdout.readline()
    try:
        data = datasets.import_jsonl(REPO / "shared" / "fixtures" / "datasets" / "basic" / "input.jsonl")
        data.name = "support-conversations"
        datasets.save(store.root(), data)
        base = connections.Connection(connections.new_id(), "Base model", "http://127.0.0.1:18297/", "qwen2.5-0.5b-instruct")
        tuned = connections.Connection(connections.new_id(), "Support adapter", "http://127.0.0.1:18298/", "qwen2.5-0.5b-support-lora")
        for c in (base, tuned):
            connections.record_check(c, connections.check(c, connections.MODELS))
            connections.record_check(c, connections.check(c, connections.CHAT))
            connections.upsert(c)
        compare.run(data, base, tuned, lambda *_: None, threading.Event())
        run = lab.propose("Inspect my support dataset and ask one held-out question.", base, data, threading.Event())
        lab.execute(run, run.data["Steps"][0]["Id"], True, threading.Event(), lambda _r: None)
    finally:
        for server in servers:
            server.terminate()

    run_id = "3f6c2a10-5b7e-4d21-9a0c-6e1f2b3c4d5e"
    folder = training.run_folder(run_id)
    (folder / "checkpoint-12-a1b2c3d4").mkdir(parents=True, exist_ok=True)
    (folder / "config.json").write_text(training.Spec(Base="/models/qwen2.5-0.5b-instruct", Bundle="/data/ai-gym-bundle-support", Output=str(folder), Steps=40).serialize(), encoding="utf-8")
    events = []
    for step in range(1, 13):
        events.append({"event": "optimizer", "state": "Training", "step": step, "total": 40, "loss": round(2.4 * 0.9 ** step + 0.35, 4), "elapsedSeconds": step * 2.5})
        if step % 2 == 0:
            events.append({"event": "validation", "state": "Evaluating", "step": step, "evaluationLoss": round(2.5 * 0.92 ** step + 0.45, 4)})
    (folder / "events.jsonl").write_text("\n".join(json.dumps(e) for e in events) + "\n", encoding="utf-8")
    (folder / "checkpoint-12-a1b2c3d4" / "checkpoint.json").write_text(json.dumps({"identity": "demo", "step": 12, "files": {}}), encoding="utf-8")
    (folder / "latest.json").write_text(json.dumps({"directory": "checkpoint-12-a1b2c3d4", "step": 12}), encoding="utf-8")
    (folder / "status.json").write_text(json.dumps({"state": "Interrupted", "step": 12, "total": 40, "detail": "Stopped at checkpoint 12."}), encoding="utf-8")
    (folder / "python.json").write_text(json.dumps("/usr/bin/python3"), encoding="utf-8")
    print("demo profile ready in", store.root())


if __name__ == "__main__":
    main()
