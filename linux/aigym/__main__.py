"""Start AI Gym: python3 -m aigym (from the linux folder), or the installed aigym launcher.

    --screenshot <folder>   render every page to PNG and exit (used by linux/check.sh)
"""
from __future__ import annotations

import os
import sys
from pathlib import Path

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
gi.require_version("Graphene", "1.0")
from gi.repository import Adw, GLib, Graphene, Gtk  # noqa: E402

from . import VERSION  # noqa: E402
from .ui import common  # noqa: E402
from .ui.window import PAGES, MainWindow  # noqa: E402

APP_ID = "site.ai_gym.AiGym"


def save_page(window: Gtk.Window, path: Path) -> bool:
    paintable = Gtk.WidgetPaintable.new(window)
    width, height = window.get_width(), window.get_height()
    snapshot = Gtk.Snapshot()
    paintable.snapshot(snapshot, width, height)
    node = snapshot.to_node()
    if node is None:
        return False
    texture = window.get_renderer().render_texture(node, None)
    texture.save_to_png(str(path))
    return True


FIXTURE = Path(__file__).resolve().parents[2] / "shared" / "fixtures" / "sources" / "turns-csv" / "tickets.csv"
HELD_OUT = Path(__file__).resolve().parents[2] / "shared" / "fixtures" / "sources" / "held-out-file"


def scroll_to(window: MainWindow, name: str, target: str | None) -> None:
    """Scrolls a page so that a widget of the Add dataset view sits at the top."""
    scroller = window.pages[name]
    adjustment = scroller.get_vadjustment()
    if target is None:
        adjustment.set_value(0)
        return
    widget = getattr(window.add_dataset, target, None) or getattr(window.enrich_view, target, None) or getattr(window, target)
    if widget is None:
        return
    # The viewport's child moves as the page scrolls, so its coordinates do not depend on where the page is now.
    ok, point = widget.compute_point(scroller.get_child().get_child(), Graphene.Point().init(0, 0))
    if ok:
        adjustment.set_value(max(0, point.y - 12))


def canned_clients():
    """Hugging Face and Kaggle clients with canned answers, so the source screens can be pictured without the network."""
    import io
    import json

    from . import hub, kaggle, web
    api, viewer, ident, ref = "https://huggingface.co/api/datasets", "https://datasets-server.huggingface.co", "acme/support-chats", "acme/support-tweets"
    tags = ["size_categories:10K<n<100K", "format:parquet", "task_categories:text-generation", "language:en"]
    answers = {
        f"{api}?limit=50&full=true&sort=downloads&direction=-1&search=customer%20support": [
            {"id": ident, "gated": False, "downloads": 12840, "lastModified": "2026-09-02T03:04:05.000Z", "cardData": {"license": "apache-2.0"}, "tags": tags},
            {"id": "acme/helpdesk-threads", "gated": False, "downloads": 3120, "lastModified": "2026-05-12T03:04:05.000Z", "cardData": {"license": "cc-by-nc-4.0"},
             "tags": ["size_categories:1K<n<10K", "format:json", "task_categories:question-answering"]},
            {"id": "acme/returns-faq", "gated": False, "downloads": 410, "tags": ["size_categories:n<1K"]}],
        f"{api}/{ident}": {"id": ident, "sha": "a1b2c3d" + "0" * 33, "gated": False, "cardData": {"license": "apache-2.0"}, "tags": tags},
        f"{api}/{ident}/revision/refs%2Fconvert%2Fparquet": {"sha": "e4f5a6b" + "0" * 33},
        f"{viewer}/parquet?dataset=acme%2Fsupport-chats": {"parquet_files": [
            {"config": "default", "split": s, "url": f"https://huggingface.co/datasets/{ident}/resolve/refs%2Fconvert%2Fparquet/default/{s}/0000.parquet"}
            for s in ("train", "test")]},
        f"{viewer}/size?dataset=acme%2Fsupport-chats": {"size": {"splits": [
            {"config": "default", "split": "train", "num_rows": 26872, "num_bytes_parquet_files": 6082000},
            {"config": "default", "split": "test", "num_rows": 1200, "num_bytes_parquet_files": 270000}]}},
        f"{viewer}/first-rows?dataset=acme%2Fsupport-chats&config=default&split=train": {
            "features": [{"name": n, "type": {"dtype": "string", "_type": "Value"}} for n in ("instruction", "category", "intent", "response")],
            "rows": [{"row_idx": i, "row": {"instruction": q, "category": c, "intent": t, "response": a}} for i, (q, c, t, a) in enumerate([
                ("How do I cancel my order?", "ORDER", "cancel_order", "I can help with that. Open Your orders and choose Cancel."),
                ("where is my refund", "REFUND", "track_refund", "Refunds reach your account within five working days."),
                ("I need to change my delivery address", "SHIPPING", "change_address", "Sure. Which order should go to the new address?"),
                ("can i pay with a gift card", "PAYMENT", "payment_methods", "Yes, gift cards can be used at checkout.")])]},
        "https://www.kaggle.com/api/v1/datasets/list?page=1&search=customer%20support": [
            {"ref": ref, "title": "Customer support on social media", "totalBytes": 175000000, "licenseName": "CC BY-NC-SA 4.0", "usabilityRating": 0.82,
             "downloadCount": 41200, "currentVersionNumber": 10},
            {"ref": "acme/ticket-logs", "title": "Help desk tickets", "totalBytes": 2400000, "licenseName": "CC0: Public Domain", "usabilityRating": 1.0,
             "downloadCount": 5300, "currentVersionNumber": 3}],
        f"https://www.kaggle.com/api/v1/datasets/view/{ref}": {"ref": ref, "title": "Customer support on social media", "subtitle": "Replies from brands",
                                                               "totalBytes": 175000000, "licenseName": "CC BY-NC-SA 4.0", "usabilityRating": 0.82,
                                                               "downloadCount": 41200, "currentVersionNumber": 10},
        f"https://www.kaggle.com/api/v1/datasets/list/{ref}": {"datasetFiles": [{"name": "sample.csv", "totalBytes": 17357},
                                                                               {"name": "twcs/twcs.csv", "totalBytes": 516508641},
                                                                               {"name": "readme.pdf", "totalBytes": 90211}]},
    }

    def transport(url: str, _headers: dict, _timeout: float) -> web.Reply:
        body = json.dumps(answers[url]).encode("utf-8") if url in answers else b""
        stream = io.BytesIO(body)
        return web.Reply(200 if url in answers else 404, None, len(body), stream.read, lambda: None)
    return hub.HubClient(transport=transport), kaggle.KaggleClient(transport)


def canned_enrich():
    """A dataset, a chat connection and a stand-in model, so the Enrich screen can be pictured without a model server."""
    import json
    from datetime import datetime, timezone

    from . import connections, datasets
    pairs = [("How do I reset my password?", "Open Settings, choose Security and pick Reset password."),
             ("Where is my refund for order 4471?", "Refunds reach your account within five working days of the return."),
             ("Can I change the delivery address after ordering?", "Yes, until the parcel ships: open Your orders and choose Change address."),
             ("My router keeps dropping the connection every evening", "Restart it, then move it away from the microwave and check for a firmware update."),
             ("Do you ship to Norway?", "Yes, delivery to Norway takes three to five working days."),
             ("The app crashes when I upload a photo", "Update to version 4.2, which fixes crashes on large photos."),
             ("How long is the warranty on the X200 headphones?", "Two years from the date of purchase."),
             ("Can I pay with a gift card?", "Yes, gift cards can be used at checkout."),
             ("I was charged twice for one order", "Sorry about that. The second charge is a hold and drops off within three days."),
             ("Is there a student discount?", "Yes, 15% with a verified student email.")]
    rows = []
    for i in range(30):
        question, answer = pairs[i % len(pairs)]
        if i >= len(pairs):
            question = question.rstrip("?") + (" please?" if i < 20 else " — thanks!")
        rows.append(datasets.Example(f"customer-{i % 12}", (datasets.Message("system", "You are a friendly support agent."),
                                                            datasets.Message("user", question), datasets.Message("assistant", answer))))
    rows = tuple(rows)
    data = datasets.Dataset("6f0c1d2e-3a4b-4c5d-8e9f-0a1b2c3d4e5f", "support-conversations", datetime.now(timezone.utc),
                            "0" * 64, rows, datasets.content_hash(rows))
    model = connections.Connection("demo-writer", "Local writer", "http://127.0.0.1:8080/", "qwen2.5-7b-instruct")
    calls = {"n": 0}

    def ask(messages: list[dict], _limit: int) -> str:
        calls["n"] += 1
        user = messages[-1]["content"]
        if messages[0]["content"].startswith("You write alternative"):
            plain = user.rstrip("?!. ")
            return json.dumps([f"hi, quick one: {plain[0].lower() + plain[1:]}?", f"{plain}? I'm a bit stuck and need help today."])
        rewrite = user.split("Rewrite:\n", 1)[-1]
        if "stuck" in rewrite:
            return ('{"score": 3, "reason": "Adds that the person is stuck and in a hurry, which the original does not say."}' if len(rewrite) % 3 == 0
                    else '{"score": 4, "reason": "The same request with a little more urgency."}')
        return '{"score": 5, "reason": "Same request and facts in different words."}'
    return data, [model], ask


def autopilot_run(client):
    """An Agent lab experiment part way through Autopilot: the search ran and the model filled in the next steps."""
    import json
    import uuid

    from . import autopilot, connections, lab, netjson
    summary, data, _ = autopilot.search(client, "customer support")
    agent = connections.Connection("demo-planner", "Local planner", "http://127.0.0.1:8080/", "qwen2.5-7b-instruct")
    at = "2026-12-01T09:30:00.0000000+00:00"

    def step(tool: str, title: str, arguments: dict, state: str = "Ready", result: dict | None = None) -> dict:
        return {"Id": str(uuid.uuid4()), "Tool": tool, "Title": title, "Arguments": json.dumps(arguments, separators=(",", ":")),
                "State": state, "Result": result, "Error": "", "Started": at if result else None, "Finished": at if result else None}
    steps = [step("hub.search", "Search for customer support chats", {"query": "customer support"}, "Completed",
                  {"Kind": "hub-search", "Summary": summary, "Data": netjson.dumps(data), "Qualification": "", "RequiresReview": False}),
             step("hub.review", "Review acme/support-chats", {"dataset": "acme/support-chats"}),
             step("hub.import", "Add the train split of acme/support-chats", {"dataset": "acme/support-chats", "split": "train", "keep": 10000})]
    run = lab.Run({"Version": 1, "Id": str(uuid.uuid4()), "Created": at, "Prompt": "Find a customer support dataset on Hugging Face and add it.",
                   "Title": "Find a customer support dataset on Hugging Face and add it.", "Scope": "ai-gym-local",
                   "Context": netjson.dumps({"Agent": agent.to_json(), "DatasetId": None, "DatasetHash": None}), "State": "AwaitingReview",
                   "Steps": steps, "Events": []})
    run.event("Progress", "The remaining steps were rewritten from this step's result. Review them before they run.", steps[0]["Id"])
    return run


def canned_models():
    """Hugging Face model answers, a GPU reading, a library and a download queue, so the Models screens can be pictured
    without the network, a GPU or downloaded weights."""
    import io
    import json
    import struct
    import time

    from . import gpu, hubmodels, memory, models, web
    api, ident, revision = "https://huggingface.co/api/models", "unsloth/Qwen3-4B-Instruct-2507-GGUF", "3f2a" + "0" * 36
    files = [("Qwen3-4B-Instruct-2507-Q4_K_M.gguf", 2497281312), ("Qwen3-4B-Instruct-2507-Q8_0.gguf", 4280405792),
             ("Qwen3-4B-Instruct-2507-UD-Q2_K_XL.gguf", 1665930528), ("Qwen3-4B-Instruct-2507-F16.gguf", 8051286816),
             ("mmproj-F16.gguf", 836160512), ("README.md", 4211), (".gitattributes", 2378)]
    tree = [{"type": "file", "path": p, "size": n, "oid": "a" * 40, **({"lfs": {"oid": "b" * 64, "size": n}} if p.endswith(".gguf") else {})} for p, n in files]

    def text(value: str) -> bytes:
        return struct.pack("<Q", len(value)) + value.encode()
    header = (b"GGUF" + struct.pack("<IQQ", 3, 1, 2) + text("general.architecture") + struct.pack("<I", 8) + text("qwen3")
              + text("qwen3.context_length") + struct.pack("<II", 4, 262144))
    search = [{"id": ident, "pipeline_tag": "text-generation", "tags": ["gguf", "qwen3"], "downloads": 412000},
              {"id": "unsloth/Qwen3-8B-GGUF", "pipeline_tag": "text-generation", "tags": ["gguf"], "downloads": 268000},
              {"id": "unsloth/Qwen3-4B-Instruct-2507", "pipeline_tag": "text-generation", "tags": ["safetensors"], "downloads": 98000},
              {"id": "unsloth/Qwen3-Embedding-0.6B", "pipeline_tag": "feature-extraction", "tags": ["safetensors"], "downloads": 51000},
              {"id": "unsloth/Qwen3-1.7B-GGUF", "pipeline_tag": "text-generation", "tags": ["gguf"], "downloads": 43000}]
    answers = {f"{api}?limit=40&full=true&sort=downloads&direction=-1&search=qwen3&author=unsloth": (200, json.dumps(search).encode(), {}),
               f"{api}?limit=40&full=true&sort=downloads&direction=-1&search=qwen3": (200, json.dumps(search).encode(), {}),
               f"{api}/{ident}": (200, json.dumps({"id": ident, "sha": revision, "gated": False, "cardData": {"license": "apache-2.0", "base_model": "Qwen/Qwen3-4B-Instruct-2507"}}).encode(), {}),
               f"{api}/{ident}/tree/{revision}?recursive=true&limit=1000": (200, json.dumps(tree).encode(), {}),
               hubmodels.file_url(ident, revision, files[0][0]): (206, header, {"content-range": f"bytes 0-{len(header) - 1}/{files[0][1]}"})}

    def transport(url: str, _headers: dict, _timeout: float) -> web.Reply:
        status, body, headers = answers.get(url, (404, b"", {}))
        stream = io.BytesIO(body)
        return web.Reply(status, None, len(body), stream.read, lambda: None, headers)
    client = hubmodels.HubClient(transport=transport)

    at = time.time()
    adapters = [gpu.GraphicsAdapter("NVIDIA GeForce RTX 4070 SUPER", gpu.NVIDIA, 12 << 30, "card1", "0000:01:00.0")]
    sample = gpu.GpuSample(at, (gpu.GpuReading("GPU-1", "NVIDIA GeForce RTX 4070 SUPER", 9, 12282, 1430, 10852, (595, 71)),),
                           (gpu.GpuComputeProcess("GPU-1", 2211, "Xorg", 312), gpu.GpuComputeProcess("GPU-1", 3407, "gnome-shell", 96)))
    root = Path.home() / "Models"
    found = [models.Model("Qwen3-4B-Instruct-2507 · Q4_K_M", str(root / "aigym-6f0c" / "Qwen3-4B-Instruct-2507-Q4_K_M.gguf"), "GGUF", "Chat", "llama.cpp", 2497281312, ident),
             models.Model("Llama-3.2-3B-Instruct", str(root / "Llama-3.2-3B-Instruct"), "safetensors · llama", "Chat", "Python · Transformers", 6425499648),
             models.Model("Qwen2.5-7B-Instruct-GPTQ-Int4", str(root / "Qwen2.5-7B-Instruct-GPTQ-Int4"), "safetensors · qwen2 · GPTQ · 4-bit", "Chat",
                          "Python · Transformers · GPTQ · 4-bit", 5579849728),
             models.Model("gemma-3-1b-it-Q8_0", str(root / "gemma-3-1b-it-Q8_0.gguf"), "GGUF", "Chat", "llama.cpp", 1069306624)]
    profiles = {found[0].path: memory.Profile(2497281312, 147456, memory.GIB * .75, 262144, "GGUF file size, FP16 KV cache and bounded prompt batching"),
                found[1].path: memory.Profile(6425499648, 114688, memory.GIB * .75, 131072, "Tensor headers, FP16/BF16 activations and full-context KV cache",
                                              workspace_per_token=3072 * 12 + 128256 * 4),
                found[2].path: memory.unknown("Model metadata could not be read safely. Check files and compatibility; no fit claim is made."),
                found[3].path: memory.Profile(1069306624, 26624, memory.GIB * .75, 32768, "GGUF file size, FP16 KV cache and bounded prompt batching")}

    def job(state: str, received: int, variant: str, size: int, created: str, **extra) -> hubmodels.Download:
        return hubmodels.Download(extra.pop("id"), extra.pop("repo", ident), revision, variant, "GGUF", "apache-2.0", str(root),
                                  (hubmodels.HubFile(variant, size, "b" * 64, True),), state, extra.pop("detail", ""), received, extra.pop("rate", 0),
                                  variant, extra.pop("verified", 0), created, extra.pop("completed", None), extra.pop("last", None))
    now = hubmodels._now()
    jobs = [job("Downloading", 1123776590, "Qwen3-4B-Instruct-2507-Q8_0.gguf", 4280405792, now, id="6f0c1d2e-3a4b-4c5d-8e9f-0a1b2c3d4e5f",
                detail="Downloading pinned files", rate=38.4 * 1048576, last=now),
            job("Paused", 412000000, "Qwen3-8B-Q4_K_M.gguf", 5027785216, "2026-11-30T18:02:11.0000000+00:00", id="7a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d",
                repo="unsloth/Qwen3-8B-GGUF", detail="Partial files retained · resume when ready"),
            job("Ready in library", 2497281312, "Qwen3-4B-Instruct-2507-Q4_K_M.gguf", 2497281312, "2026-11-29T09:12:40.0000000+00:00",
                id="8b2c3d4e-5f6a-4b7c-9d8e-0f1a2b3c4d5e", verified=1, completed="2026-11-29T09:15:02.0000000+00:00",
                detail="All selected files verified. Model has not been started.")]

    class Queue:
        """A download queue that only shows its jobs."""
        def snapshot(self):
            return list(jobs)

        def pause(self, *_args, **_kw):
            pass

        def resume(self, *_args):
            pass

        def enqueue(self, *_args):
            return jobs[0]

        def close(self):
            pass
    return client, adapters, sample, found, profiles, Queue()


def canned_lab() -> str:
    """A dataset and its exported bundle, two connections, a completed training run and saved comparison evidence, written
    into the throwaway profile. Returns the training run's id."""
    import json
    import uuid

    from . import compare, connections, datasets, store, training
    data = datasets.import_jsonl(Path(__file__).resolve().parents[2] / "shared" / "fixtures" / "datasets" / "basic" / "input.jsonl")
    data.name = "support-conversations"
    datasets.save(store.root(), data)
    bundle = datasets.export(data, store.root() / "bundles" / "ai-gym-bundle-5e1a9c02")
    training.remember_bundle(data.name, bundle)
    base = connections.Connection(connections.new_id(), "Base model", "http://127.0.0.1:18297/", "qwen2.5-0.5b-instruct")
    tuned = connections.Connection(connections.new_id(), "Support adapter", "http://127.0.0.1:18298/", "qwen2.5-0.5b-support-lora")
    for connection in (base, tuned):
        connections.upsert(connection)
    rows = []
    for number, example in enumerate(compare.prompts(data)):
        request = [{"Role": m.role, "Content": m.content} for m in example.messages[:-1]]
        expected = example.messages[-1].content
        for index, (connection, output, ms, finish) in enumerate(((base, "I'm not sure. Could you share more details?", 1840 + number * 130, "stop"),
                                                                  (tuned, expected, 690 + number * 45, "length" if number == 1 else "stop"))):
            rows.append({"EntityHash": store.sha256_hex(example.entity), "Model": connection.model, "Expected": expected, "Output": output,
                         "FinishReason": finish, "Milliseconds": ms, "ExactMatch": output == expected, "Prompt": request if index == 0 else None})
    store.atomic_json(compare.folder() / f"{uuid.uuid4()}.json", {
        "Id": str(uuid.uuid4()), "State": "Completed", "Dataset": data.id, "SourceHash": data.source_hash, "Baseline": compare.side(base),
        "Candidate": compare.side(tuned), "Rows": rows, "Qualification": compare.QUALIFICATION})

    run_id = "3f6c2a10-5b7e-4d21-9a0c-6e1f2b3c4d5e"
    folder = training.run_folder(run_id)
    folder.mkdir(parents=True, exist_ok=True)
    (folder / "config.json").write_text(training.Spec(Base="/models/Qwen2.5-0.5B-Instruct", Bundle=str(bundle), Output=str(folder), Steps=24).serialize(),
                                        encoding="utf-8")
    events = []
    for step in range(1, 25):
        events.append({"event": "optimizer", "state": "Training", "step": step, "total": 24, "loss": round(2.4 * 0.88 ** step + 0.35, 4), "elapsedSeconds": step * 2.6})
        if step % 4 == 0:
            events.append({"event": "validation", "state": "Evaluating", "step": step, "evaluationLoss": round(2.5 * 0.9 ** step + 0.45, 4)})
    (folder / "events.jsonl").write_text("\n".join(json.dumps(e) for e in events) + "\n", encoding="utf-8")
    for step in (8, 16, 24):
        checkpoint = folder / f"checkpoint-{step}-a1b2c3d4"
        checkpoint.mkdir(exist_ok=True)
        (checkpoint / "checkpoint.json").write_text(json.dumps({"identity": "demo", "step": step, "files": {}}), encoding="utf-8")
    (folder / "latest.json").write_text(json.dumps({"directory": "checkpoint-24-a1b2c3d4", "step": 24}), encoding="utf-8")
    (folder / "status.json").write_text(json.dumps({"state": "Completed", "step": 24, "total": 24, "elapsedSeconds": 64.2,
                                                    "detail": "Adapter saved with its identity and file hashes."}), encoding="utf-8")
    (folder / "python.json").write_text(json.dumps("/usr/bin/python3"), encoding="utf-8")
    (folder / "adapter-manifest.json").write_text(json.dumps({"identity": "demo", "files": {}}), encoding="utf-8")
    return run_id


def lab_shot(window: MainWindow, name: str, action: str) -> None:
    """Screenshot steps for Datasets, Training lab and Compare (see canned_lab)."""
    import tempfile
    window.pages[name].get_vadjustment().set_value(0)
    if action == "lab-seed":
        window.lab_run = canned_lab()
        window.refreshers["Datasets"]()
        GLib.timeout_add(300, lambda: (window.demo["Datasets"](), False)[1])
    elif action == "lab-export":
        window.demo["Datasets"]()
        window.demo["Datasets export"](tempfile.mkdtemp(prefix="aigym-export-"))
    elif action == "lab-drop":
        window.demo["Datasets drop"](["/tmp/notes.txt", "/tmp/photo.png"])
    elif action == "lab-add":
        window.add_dataset.reset()
        window.demo["Datasets add"]([])
    elif action == "lab-preflight":
        window.demo["Training preflight"]()
    elif action in ("lab-run", "lab-details", "lab-chart-tools"):
        window.refreshers["open-run"](window.lab_run)
        if action == "lab-details":
            window.demo["Training details"]()
        elif action == "lab-chart-tools":
            window.demo["Training chart tools"]()
    elif action == "lab-results":
        window.refreshers["open-run"](window.lab_run)
        window.demo["Training view"]("results")
    elif action == "lab-compare-setup":
        window.demo["Compare setup"]()
    elif action == "lab-compare":
        window.demo["Compare models"]()
    elif action == "lab-compare-waiting":
        window.demo["Compare waiting"]()


def screenshots(window: MainWindow, folder: Path, app: Adw.Application) -> None:
    folder.mkdir(parents=True, exist_ok=True)
    names = [p[0] for p in PAGES] + ["Appearance"]
    # (page, what to do once it shows, file name, widget of the Add view to scroll to)
    queue = [(n, None, n, None) for n in names] + [(n, "demo", n + "-detail", None) for n in ("Datasets", "Training lab", "Compare models", "Agent lab")]
    if FIXTURE.exists():
        queue += [("Datasets", "add", "datasets-add-files", None), ("Datasets", None, "datasets-add-map", "map_card"),
                  ("Datasets", None, "datasets-add-result", "result_card"), ("Datasets", "check", "datasets-add-check", None),
                  ("Datasets", None, "datasets-add-save", "size_card"),
                  # Wide enough for the Check stage's two panes, with tokens counted (stand-in counts, no tokenizer).
                  ("Datasets", "check-tokens", "datasets-add-check-tokens", None)]
    # The Split card with a held-out file of your own: a training file and an exam file, the exam chosen as held out.
    if HELD_OUT.exists():
        queue += [("Datasets", "add-own", "datasets-add-files-own", None), ("Datasets", "check-own", "datasets-add-split-own", "split_card")]
    # The Hugging Face and Kaggle screens, filled from canned answers rather than the network.
    queue += [("Datasets", "hub", "datasets-add-hub", None), ("Datasets", None, "datasets-add-hub-review", "hub_review_card"),
              ("Datasets", "kaggle", "datasets-add-kaggle", None), ("Datasets", None, "datasets-add-kaggle-files", "kaggle_detail")]
    # Enrich with AI, with a stand-in model; then Autopilot's steps as they show on the Datasets screens and in Agent lab.
    queue += [("Datasets", "enrich", "datasets-enrich", None), ("Datasets", None, "datasets-enrich-run", "actions_row"),
              ("Datasets", "enrich-trial", "datasets-enrich-review", "results_card"),
              ("Datasets", "autopilot-search", "datasets-autopilot-search", None),
              ("Datasets", "autopilot-review", "datasets-autopilot-review", "hub_review_card"),
              ("Agent lab", "autopilot-run", "agent-lab-autopilot", "lab_detail")]
    # Models: the GPU reading and fit estimate, Setup, Hugging Face search and review, the download queue and the
    # runtime questions, from canned answers rather than a GPU, the network or a download.
    queue += [("Models & connections", "models-library", "models-library-gpu", None), ("Models & connections", "models-setup", "models-setup", None),
              ("Models & connections", None, "models-setup-quantized", "models_quantized"),
              ("Models & connections", "models-discover", "models-discover", None), ("Models & connections", "models-review", "models-review-download", None),
              ("Models & connections", "models-downloads", "models-downloads", None), ("Models & connections", "models-install", "models-install-runtime", None),
              ("Models & connections", "models-cpu", "models-cpu-fallback", None), ("Models & connections", "models-access", "models-hub-access", None),
              ("Training lab", "training-install", "training-python-install", None),
              ("Models & connections", "models-serving", "models-library-use-in-compare", None), ("Models & connections", "models-running", "models-running-use-in-compare", None),
              # Saved connections beside local weights, the connection editor (saved, then with unsaved edits) and Scan details.
              ("Models & connections", "models-library-connection", "models-library-connection", None),
              ("Models & connections", "models-connections", "models-connections-editor", None),
              ("Models & connections", "models-connections-unsaved", "models-connections-unsaved", None),
              ("Models & connections", "models-scan", "models-locations-scan", "models_locations"),
              # The shell: the title bar search (Ctrl+K) with its list, and a lab operation with the running model in the title bar.
              ("Home", "shell-search", "shell-title-search", None), ("Training lab", "shell-busy", "shell-status-busy", None),
              ("Compare models", "models-compare", "compare-from-models", None)]
    # Datasets, Training lab and Compare with a dataset, an exported bundle, a completed training run and saved comparison
    # evidence written into the throwaway profile (no model, Python or network): value rows, export, preflight, the loss
    # chart with checkpoints, results, the latency chart and the evidence details.
    queue += [("Datasets", "lab-seed", "datasets-value-rows", None), ("Datasets", "lab-export", "datasets-export-result", "datasets_export_card"),
              ("Datasets", "lab-drop", "datasets-drop-warning", None), ("Datasets", "lab-add", "datasets-add-sources", None),
              ("Training lab", "lab-preflight", "training-preflight", None), ("Training lab", "lab-run", "training-run", None),
              ("Training lab", "lab-details", "training-run-details", "training_details"),
              ("Training lab", "lab-chart-tools", "training-chart-tools", "training_chart"), ("Training lab", "lab-results", "training-results", None),
              ("Compare models", "lab-compare-setup", "compare-setup-help", None), ("Compare models", "lab-compare", "compare-evidence", None),
              ("Compare models", None, "compare-evidence-measurements", "compare_measurements"),
              ("Compare models", "lab-compare-waiting", "compare-waiting", None)]
    # AIGYM_SHOTS=contrast (with ADW_DEBUG_HIGH_CONTRAST=1): a few pages in the system's high-contrast colours.
    if os.environ.get("AIGYM_SHOTS") == "contrast":
        queue = [(n, None, n + "-contrast", None) for n in ("Home", "Datasets", "Models & connections", "Appearance")] + [
            ("Training lab", "demo", "training-lab-detail-contrast", None)]

    models_demo = {}

    def act(name: str, action: str | None) -> None:
        if window.search.get_text():
            window.close_search()
        if window.lab_busy:
            window.end_operation()
        if action == "shell-search":
            window.focus_search()
            window.search.set_text("mod")
            # The list is a popover with its own surface, so it is pictured on its own.
            GLib.timeout_add(700, lambda: (save_page(window.search_popover, folder / "shell-title-search-list.png"), False)[1])
            return
        if action == "shell-busy":
            window.begin_operation(lambda: None)
            return
        if action and action.startswith("lab-"):
            lab_shot(window, name, action)
            return
        if action and action != "check-tokens" and window.get_width() > 1320:
            window.set_default_size(1320, 860)
        dialog = getattr(window, "open_dialog", None)
        if dialog is not None:
            dialog.force_close()
            window.open_dialog = None
        if action and action.startswith(("models-", "training-install")):
            window.pages[name].get_vadjustment().set_value(0)
        if action and action.startswith(("models-", "training-install")) and not models_demo:
            models_demo["parts"] = canned_models()
        if action == "models-library":
            _client, adapters, sample, found, profiles, _queue = models_demo["parts"]
            window.demo["Models gpu"](adapters, sample, found, profiles)
        elif action == "models-serving":
            from . import connections, models as model_lib
            _client, adapters, sample, found, profiles, _queue = models_demo["parts"]
            window.demo["Models gpu"](adapters, sample, found, profiles)
            connection = connections.Connection(model_lib.managed_id(found[0].path), found[0].name, "http://127.0.0.1:18210/", "aigym-chat-3f2a6c1d9e07",
                                                managed_capability=connections.CHAT)
            connection.checks = [{"Capability": connections.MODELS, "State": "Passed", "Detail": "1 model listed", "At": connections.now_text(), "Models": [connection.model]},
                                 {"Capability": connections.CHAT, "State": "Passed", "Detail": "Replied OK", "At": connections.now_text(), "Models": None}]
            connections.upsert(connection)
            connections.upsert(connections.Connection("demo-baseline", "Local baseline", "http://127.0.0.1:8080/", "qwen2.5-7b-instruct"))

            class Alive:
                pid = 48211

                def poll(self):
                    return None
            models_demo["server"] = model_lib.Server(found[0], connection, Alive(), Path("/tmp/aigym-demo-server"), status="Running", context=38912,
                                                     runtime="llama-server", device="CUDA0")
            window.demo["Models serving"](models_demo["server"])
        elif action == "models-running":
            window.demo["Models view"]("running")
        elif action == "models-library-connection":
            from . import connections
            baseline = connections.Connection("demo-baseline", "Local baseline", "http://127.0.0.1:8080/", "qwen2.5-7b-instruct", request_budget=8192,
                                              observed_context={"Tokens": 32768, "ExactCounting": True, "At": connections.now_text()})
            baseline.checks = [{"Capability": connections.MODELS, "State": "Passed", "Detail": "Model IDs: qwen2.5-7b-instruct, qwen2.5-coder-7b",
                                "At": connections.now_text(), "Models": ["qwen2.5-7b-instruct", "qwen2.5-coder-7b"]},
                               {"Capability": connections.CHAT, "State": "Passed", "At": connections.now_text(), "Models": None,
                                "Detail": "Completed a bounded synthetic chat request. No user content was included."}]
            connections.upsert(baseline)
            window.services.changed()
            window.demo["Models library connection"]("demo-baseline")
        elif action == "models-connections":
            window.demo["Models connection editor"]("demo-baseline")
        elif action == "models-connections-unsaved":
            window.demo["Models connection editor"]("demo-baseline", True)
        elif action == "models-scan":
            import time
            from . import models as model_lib
            found = models_demo["parts"][3]
            home = Path.home()
            window.demo["Models scan"](model_lib.Inventory(found, [f"Skipped directory link: {home / 'Models' / 'shared-weights'}",
                                                                   f"Skipped unreadable location: {home / '.ollama' / 'models' / 'blobs-old'} · Permission denied"],
                                                           18342, False, time.time(), links_skipped=True, access_denied=True))
        elif action == "models-compare":
            window.refreshers["compare-candidate"](models_demo["server"].connection.id)
            # The stand-in server has no process to stop when the window closes.
            window.services.serving.servers.remove(models_demo["server"])
        elif action == "models-setup":
            window.demo["Models view"]("setup")
        elif action == "models-discover":
            window.demo["Models discover"](models_demo["parts"][0], "qwen3")
        elif action == "models-review":
            window.demo["Models review"]()
        elif action == "models-downloads":
            window.demo["Models downloads"](models_demo["parts"][5])
        elif action == "models-install":
            window.demo["Models view"]("library")
            window.demo["Models ask"]("Install a runtime and start?", "Download and verify llama.cpp NVIDIA CUDA 13.5 (638 MiB), then start Qwen3-4B-Instruct-2507 · Q4_K_M "
                                      "on NVIDIA GeForce RTX 4070 SUPER. You can also start on CPU, which uses system RAM and may take longer.", "Install & start", "Use CPU")
        elif action == "models-cpu":
            window.demo["Models ask"]("Try this model on CPU?", "CPU inference uses system RAM and may take longer.\n\nThis packed GPTQ/AWQ runtime supports CPU and "
                                      "NVIDIA CUDA on Linux. Unquantized Transformers checkpoints can use Intel XPU or AMD ROCm.", "Start on CPU", "")
        elif action == "models-access":
            window.demo["Models access"]()
        elif action == "training-install":
            window.demo["Models ask"]("Install Python runtime?", "Install an isolated Python environment for NVIDIA CUDA 13 on NVIDIA GeForce RTX 4070 SUPER. AI Gym downloads "
                                      "PyTorch and its GPU libraries. This can require several GB. When setup passes, AI Gym will check the training run.",
                                      "Install & check", "Use CPU")
        elif action == "demo" and name in window.demo:
            window.demo[name]()
        elif action == "add":
            window.demo["Datasets add"]([str(FIXTURE)])
        elif action == "check":
            window.demo["Datasets check"]()
        elif action == "check-tokens":
            window.set_default_size(1900, 940)
            window.add_dataset.show_token_counts([420, 2600, 760, 1350], "Qwen3-0.6B")
        elif action == "add-own":
            window.add_dataset.reset()
            window.demo["Datasets add"]([str(HELD_OUT / "train.jsonl"), str(HELD_OUT / "exam.jsonl")])
        elif action == "check-own":
            window.demo["Datasets check"]()
            window.add_dataset.choose_own_split()
        elif action in ("hub", "kaggle"):
            window.demo["Datasets add"]([])
            window.add_dataset.use_clients(*canned_clients())
            window.add_dataset.source(action, "customer support")
        elif action == "enrich":
            data, models, ask = canned_enrich()
            window.demo["Datasets enrich"](data, models)
            window.enrich_view.use_ask(ask)
        elif action == "enrich-trial":
            window.enrich_view.trial()
        elif action in ("autopilot-search", "autopilot-review"):
            from . import autopilot
            client = canned_clients()[0]
            window.add_dataset.use_clients(client)
            if action == "autopilot-search":
                window.autopilot_show(autopilot.search(client, "customer support")[2])
            else:
                window.autopilot_show(autopilot.review(client, "acme/support-chats")[2])
        elif action == "autopilot-run":
            window.demo["Agent lab run"](autopilot_run(canned_clients()[0]))

    def step() -> bool:
        if not queue:
            app.quit()
            return False
        name, action, file, target = queue[0]
        if getattr(step, "pending", None) != queue[0]:
            window.navigate(name)
            if action:
                GLib.timeout_add(500, lambda: (act(name, action), False)[1])
            if target or file.startswith(("datasets-add", "datasets-enrich")):
                GLib.timeout_add(1100, lambda: (scroll_to(window, name, target), False)[1])
            step.pending = queue[0]
            return True
        queue.pop(0)
        path = folder / (file.lower().replace(" & ", "-").replace(" ", "-") + ".png")
        save_page(window, path)
        print(f"saved {path}", flush=True)
        return True
    GLib.timeout_add(1500, step)


def main(argv: list[str] | None = None) -> int:
    argv = list(sys.argv if argv is None else argv)
    shots = None
    if "--screenshot" in argv:
        index = argv.index("--screenshot")
        shots = Path(argv[index + 1])
        del argv[index:index + 2]
    app = Adw.Application(application_id=APP_ID)

    def activate(application: Adw.Application) -> None:
        theme = common.Theme()
        window = MainWindow(application, theme)
        window.present()
        if shots:
            screenshots(window, shots, application)

    app.connect("activate", activate)
    GLib.set_application_name("AI Gym")
    return app.run(argv[:1])


if __name__ == "__main__":
    sys.exit(main())
