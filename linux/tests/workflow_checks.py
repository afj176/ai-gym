"""Workflow checks for the Linux client against a fake local model server.

    python3 linux/tests/workflow_checks.py

Covers loopback validation, capability checks, streaming, Compare evidence with its lease,
Agent lab planning and approved execution, managed connection ids and training configuration.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
sys.path.insert(0, str(HERE.parent))
scratch = tempfile.TemporaryDirectory()
os.environ["AIGYM_DATA_HOME"] = scratch.name

from aigym import compare, connections, datasets, lab, models, netjson, store, training  # noqa: E402

checks = 0


def check(ok: bool, name: str) -> None:
    global checks
    if not ok:
        raise SystemExit("FAIL " + name)
    print("PASS " + name)
    checks += 1


def rejects(fn, name: str) -> None:
    try:
        fn()
    except (ValueError, lab.LabError):
        check(True, name)
        return
    raise SystemExit("FAIL expected rejection: " + name)


def main() -> None:
    v = connections.validate_endpoint
    check(v("http://localhost:8080/v1") == "http://127.0.0.1:8080/", "localhost becomes 127.0.0.1 and /v1 is dropped")
    check(v("http://[::1]:9000/") == "http://[::1]:9000/" and v("http://127.0.0.1:80/") == "http://127.0.0.1/", "IPv6 loopback and default ports")
    for bad in ("http://example.com/", "http://192.168.1.4:8080/", "ftp://127.0.0.1/", "http://127.0.0.1/api", "http://u:p@127.0.0.1/", "http://[::ffff:127.0.0.1]/", "http://127.0.0.1/?x=1"):
        rejects(lambda b=bad: v(b), f"non-loopback or malformed address rejected: {bad}")

    ids = json.loads((REPO / "shared" / "fixtures" / "managed-ids.json").read_text(encoding="utf-8"))
    check(all(models.managed_id(x["Model"], x["Adapter"]) == x["Id"] for x in ids), "managed connection ids match Windows")

    spec = training.Spec(Base="/m", Bundle="/b", Output="/o")
    check(spec.serialize() == '{"Base":"/m","Bundle":"/b","Output":"/o","Steps":20,"SequenceLength":512,"Rank":8,"LearningRate":0.0002,"Device":"cpu","Seed":3407,"CheckpointEvery":1}',
          "training config serializes like LocalTrainingSpec")
    spec.DeviceName = "GPU"
    spec.Device = "cuda:0"
    check(spec.serialize().endswith('"Device":"cuda:0","Seed":3407,"CheckpointEvery":1,"DeviceName":"GPU"}'), "DeviceName is written only for a GPU")
    check(training.DEVICE.match("rocm:1") and training.DEVICE.match("mps") and training.DEVICE.match("mps:0") and not training.DEVICE.match("metal") and not training.DEVICE.match("cuda:01"), "device names follow the Windows rule, including Apple Metal")

    rejects(lambda: lab.parse_plan('{"steps":[]}', "stop"), "an empty plan is rejected")
    rejects(lambda: lab.parse_plan('{"steps":[{"tool":"shell.run","title":"x","arguments":{}}]}', "stop"), "unknown tools are rejected")
    rejects(lambda: lab.parse_plan('{"steps":[{"tool":"model.check","title":"x","arguments":{},"extra":1}]}', "stop"), "extra step keys are rejected")
    rejects(lambda: lab.parse_plan('{"steps":[{"tool":"model.check","title":"x","arguments":{}}]}', "length"), "a cut-off plan is rejected")
    check(len(lab.parse_plan('```json\n{"steps":[{"tool":"model.check","title":"x","arguments":{}}]}\n```', "stop")) == 1, "one json fence is accepted")

    port = 18299
    server = subprocess.Popen([sys.executable, str(REPO / "shared" / "tools" / "fake_openai_server.py"), "--port", str(port), "--model", "fake-chat"], stdout=subprocess.PIPE)
    server.stdout.readline()
    other = subprocess.Popen([sys.executable, str(REPO / "shared" / "tools" / "fake_openai_server.py"), "--port", str(port + 1), "--model", "fake-chat-b"], stdout=subprocess.PIPE)
    other.stdout.readline()
    try:
        a = connections.Connection(connections.new_id(), "Baseline", f"http://127.0.0.1:{port}/", "fake-chat")
        b = connections.Connection(connections.new_id(), "Candidate", f"http://localhost:{port + 1}/", "fake-chat-b")
        b.endpoint = v(b.endpoint)
        result = connections.check(a, connections.MODELS)
        check(result["State"] == "Passed" and result["Models"] == ["fake-chat"], "models check lists the served id")
        connections.record_check(a, connections.check(a, connections.CHAT))
        check(a.last_check(connections.CHAT)["State"] == "Passed", "chat check passes")
        unreachable = connections.check(connections.Connection("x", "x", "http://127.0.0.1:18298/", "m"), connections.MODELS)
        check(unreachable["State"] == "Unreachable", "a closed port is reported as unreachable")
        connections.upsert(a)
        connections.upsert(b)
        raw = json.loads((store.root() / "ai-connections.json").read_text(encoding="utf-8"))
        check([x["Name"] for x in raw] == ["Baseline", "Candidate"] and all(x["Secret"] == "" for x in raw), "connections save in Windows shape without secrets")

        text: list[str] = []
        answer = connections.stream_chat(a, "", [{"role": "user", "content": "Question 3"}], 64, text.append)
        check("".join(text) == "Answer 3" and answer.finish_reason == "stop" and answer.observed_model == "fake-chat", "streamed answer excludes reasoning")

        data = datasets.import_jsonl(REPO / "shared" / "fixtures" / "datasets" / "basic" / "input.jsonl")
        datasets.save(store.root(), data)
        seen: list[str] = []
        evidence = compare.run(data, a, b, lambda message, _: seen.append(message), threading.Event())
        saved = json.loads(evidence.path.read_text(encoding="utf-8"))
        held = datasets.held_out(data)
        expected = [x for x in data.examples if x.entity in held]
        check(saved["State"] == "Completed" and len(saved["Rows"]) == 2 * len(expected), "comparison completes with a row per side")
        check(all(r["ExactMatch"] for r in saved["Rows"]) and saved["Rows"][0]["Prompt"] and saved["Rows"][1]["Prompt"] is None, "exact matches and baseline-only prompts")
        check(compare.display_state(evidence.path, "Running") == "Interrupted", "a released lease reads as Interrupted")
        check(Path(str(evidence.path) + ".lease").exists(), "the lease file stays beside the evidence")

        run = lab.propose("Check my dataset", a, data, threading.Event())
        check(run.data["State"] == "AwaitingReview" and [s["Tool"] for s in run.data["Steps"]] == ["dataset.inspect", "dataset.quality", "model.prompt"], "planning returns reviewed steps")
        steps = run.data["Steps"]
        try:
            lab.execute(run, steps[1]["Id"], True, threading.Event(), lambda r: None)
        except lab.LabError:
            check(True, "steps cannot run out of order")
        lab.execute(run, steps[0]["Id"], False, threading.Event(), lambda r: None)
        check(steps[0]["State"] == "AwaitingReview", "an unapproved step does not run")
        for step in steps:
            lab.execute(run, step["Id"], True, threading.Event(), lambda r: None)
        check(run.data["State"] == "Completed" and json.loads(steps[2]["Result"]["Data"])["Output"] == "Answer 7", "approved steps run in order and complete")
        reloaded = lab.load_all()[0]
        check(reloaded.data["Id"] == run.id and reloaded.data["Steps"][0]["State"] == "Completed", "experiment reloads from disk")
        stale = lab.Run(dict(run.data), "0" * 64)
        try:
            lab.save(stale)
        except lab.LabError:
            check(True, "a stale experiment cannot overwrite newer work")
    finally:
        server.terminate()
        other.terminate()

    folder = training.run_folder("6b1f1e5e-1111-4222-8333-444455556666")
    folder.mkdir(parents=True)
    (folder / "status.json").write_text(json.dumps({"state": "Interrupted", "step": 4}), encoding="utf-8")
    (folder / "events.jsonl").write_text("\n".join(json.dumps(e) for e in [
        {"event": "optimizer", "step": 1, "loss": 2.0, "elapsedSeconds": 1}, {"event": "optimizer", "step": 1, "loss": 1.9, "elapsedSeconds": 1.5},
        {"event": "validation", "step": 2, "evaluationLoss": 1.7}, {"event": "optimizer", "step": 2, "loss": 1.5, "elapsedSeconds": 3}]) + "\n", encoding="utf-8")
    (folder / "python.json").write_text(json.dumps("/usr/bin/python3"), encoding="utf-8")
    e = training.evidence(folder.name)
    check(e.metrics == [(1, 1.9, 1.5), (2, 1.5, 3.0)] and e.validations == [(2, 1.7)], "loss points keep the last value per step")
    check(training.resumable(folder.name) and training.list_runs()[0].shown_state == "Paused", "an interrupted run shows Paused and can resume")
    print(f"{checks} workflow checks passed")


if __name__ == "__main__":
    main()
