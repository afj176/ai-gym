"""Checks for Autopilot in Agent lab: run `python3 linux/tests/autopilot_checks.py`.

Ports the Autopilot parts of windows/tests/AiGym.LabChecks/Program.cs and adds the hub.* tools end to end: Hugging Face
answers are canned (as in source_net_checks.py) and the planning model is shared/tools/fake_openai_server.py on
127.0.0.1 with scripted answers. No network is used.
"""
from __future__ import annotations

import io
import json
import os
import sys
import tempfile
import threading
from http.server import ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
sys.path.insert(0, str(HERE.parent))
sys.path.insert(0, str(REPO / "shared" / "tools"))
scratch = tempfile.TemporaryDirectory()
os.environ["AIGYM_DATA_HOME"] = scratch.name

import fake_openai_server  # noqa: E402
import parquet_checks  # noqa: E402  (its small Parquet writer)

from aigym import autopilot, connections, datasets, hub, lab, store, web  # noqa: E402

checks = 0


def check(ok: bool, name: str) -> None:
    global checks
    if not ok:
        raise SystemExit("FAIL " + name)
    print("PASS " + name)
    checks += 1


def raises(action, kinds, name: str) -> BaseException:
    try:
        action()
    except kinds as error:
        check(True, name)
        return error
    raise SystemExit("FAIL expected an error: " + name)


API, VIEWER = "https://huggingface.co/api/datasets", "https://datasets-server.huggingface.co"
MAIN, PARQUET = "1" * 40, "2" * 40


class Fake:
    """Canned Hugging Face answers keyed by URL; every request is recorded."""

    def __init__(self) -> None:
        self.answers: dict[str, tuple[int, bytes]] = {}
        self.requests: list[str] = []

    def add(self, url: str, value) -> None:
        self.answers[url] = (200, (value if isinstance(value, str) else json.dumps(value)).encode("utf-8"))

    def __call__(self, url: str, _headers: dict, _timeout: float) -> web.Reply:
        self.requests.append(url)
        status, body = self.answers.get(url, (404, b""))
        return web.Reply(status, None, len(body), io.BytesIO(body).read, lambda: None)

    def dataset(self, ident: str, features: list[str], make_row, rows: int, gated=False) -> None:
        quoted = ident.replace("/", "%2F")
        self.add(f"{API}/{ident}", {"id": ident, "sha": MAIN, "gated": gated, "cardData": {"license": "apache-2.0"}, "tags": []})
        self.add(f"{API}/{ident}/revision/refs%2Fconvert%2Fparquet", {"sha": PARQUET})
        # The train split is one real Parquet file at the pinned commit.
        shard = parquet_checks.flat([(n, True) for n in features], [[make_row(i)[n] for n in features] for i in range(rows)], 100, codec=1)
        self.answers[f"https://huggingface.co/datasets/{ident}/resolve/{PARQUET}/default/train/0000.parquet"] = (200, shard)
        self.add(f"{VIEWER}/parquet?dataset={quoted}", {"parquet_files": [
            {"config": "default", "split": s, "size": len(shard) if s == "train" else 100,
             "url": f"https://huggingface.co/datasets/{ident}/resolve/refs%2Fconvert%2Fparquet/default/{s}/0000.parquet"}
            for s in ("train", "test")]})
        self.add(f"{VIEWER}/size?dataset={quoted}", {"size": {"splits": [
            {"config": "default", "split": "train", "num_rows": rows, "num_bytes_parquet_files": 5000},
            {"config": "default", "split": "test", "num_rows": 10, "num_bytes_parquet_files": 100}]}})
        self.add(f"{VIEWER}/first-rows?dataset={quoted}&config=default&split=train",
                 {"features": [{"name": n, "type": {"dtype": "string", "_type": "Value"}} for n in features],
                  "rows": [{"row_idx": i, "row": make_row(i)} for i in range(min(rows, 5))]})


def hub_fake() -> Fake:
    fake = Fake()
    chats = "acme/support-chats"
    fake.add(f"{API}?limit=50&full=true&sort=downloads&direction=-1&search=customer%20support",
             [{"id": "acme/locked", "gated": "manual", "downloads": 9999, "tags": []}]
             + [{"id": chats if i == 0 else f"acme/other-{i}", "gated": False, "downloads": 5000 - i, "cardData": {"license": "cc-by-nc-4.0" if i == 1 else "mit"},
                 "tags": ["size_categories:1K<n<10K", "task_categories:text-generation"]} for i in range(10)])
    fake.dataset(chats, ["question", "answer", "topic"], lambda i: {"question": f"Question {i}", "answer": f"Answer {i}", "topic": f"topic-{i % 4}"}, 250)
    fake.dataset("acme/numbers", ["x", "y"], lambda i: {"x": str(i), "y": str(i * 2)}, 50)
    fake.dataset("acme/locked", ["question", "answer"], lambda i: {"question": "q", "answer": "a"}, 5, gated="manual")
    return fake


def plan_checks() -> None:
    commented = ('```json\n{\n  // Autopilot\n  "steps": [\n    {"tool": "hub.search", "title": "Search // words", "arguments": {"query": "customer support",},},\n'
                 '    /* then review */ {"tool": "hub.review", "title": "Review", "arguments": {"dataset": "best_match"}},\n  ],\n}\n```')
    steps = lab.parse_plan(commented, "stop")
    check([s["Tool"] for s in steps] == ["hub.search", "hub.review"] and steps[0]["Title"] == "Search // words"
          and json.loads(steps[0]["Arguments"]) == {"query": "customer support"}, "comments and trailing commas in a plan are accepted; strings stay as written")
    error = raises(lambda: lab.parse_plan('{"steps": [', "stop"), lab.LabError, "a plan that is not JSON is refused")
    check(str(error).startswith("The model's plan was not valid JSON, so nothing was scheduled. Propose the plan again."), "a broken plan says nothing was scheduled")
    check([t.id for t in lab.TOOLS[:3]] == ["hub.search", "hub.review", "hub.import"] and lab.TOOL_IDS["hub.import"].effect == "SavesFiles"
          and lab.TOOL_IDS["hub.search"].effect == lab.TOOL_IDS["hub.review"].effect == "Network" and "hub.search, then hub.review" in lab.INSTRUCTION,
          "the hub tools are offered to the planning model, which is told how to chain them")
    check(lab.FEEDS_LATER_STEPS == {"hub.search", "hub.review"}, "only search and review results rewrite later steps")

    def step(tool: str, state: str = "Ready", arguments: str = "{}") -> dict:
        return {"Id": tool, "Tool": tool, "Title": tool, "Arguments": arguments, "State": state, "Result": None, "Error": "", "Started": None, "Finished": None}
    growing = lab.Run({"Prompt": "Find and add a dataset", "State": "AwaitingReview",
                       "Steps": [step("search", "Completed"), step("review", arguments='{"dataset":"best_match"}'), step("import")]})
    first = growing.data["Steps"][0]
    lab.replace_remaining(growing, [step("review", arguments='{"dataset":"acme/chats"}'), step("import")])
    check(len(growing.data["Steps"]) == 3 and growing.data["Steps"][0] is first and "acme/chats" in growing.data["Steps"][1]["Arguments"]
          and all(s["State"] == "Ready" for s in growing.data["Steps"][1:]) and growing.data["State"] == "AwaitingReview",
          "remaining steps are replaced from a result; finished steps stay and new ones wait for review")
    check(lab.refine_problem(growing, [step("import"), step("review")]) == "The remaining steps must use exactly these tools in this order: review, import. You returned: import, review."
          and lab.refine_problem(growing, [step("review"), step("import")]) is None, "a rewrite must keep the same tools in the same order")
    growing.data["Steps"][1]["State"] = "Running"
    raises(lambda: lab.replace_remaining(growing, [step("x")]), lab.LabError, "a step that has started is never rewritten")


def tool_checks(fake: Fake) -> None:
    client = hub.HubClient(transport=fake)
    summary, data, shown = autopilot.search(client, "  customer support ")
    check(len(data["results"]) == 8 and "acme/locked" not in [r["dataset"] for r in data["results"]] and data["query"] == "customer support"
          and data["results"][0] == {"dataset": "acme/support-chats", "license": "mit", "nonCommercial": False, "rows": "1K<n<10K", "downloads": 5000, "tasks": ["text-generation"]}
          and data["results"][1]["nonCommercial"] and isinstance(shown, autopilot.Search) and len(shown.results) == 8
          and summary == '8 open datasets for "customer support", most downloaded first: acme/support-chats, acme/other-1, acme/other-2.',
          "hub.search keeps the 8 most downloaded open matches and leaves gated ones out")
    raises(lambda: autopilot.search(client, "x"), ValueError, "a search of fewer than 2 characters is refused")
    fake.requests.clear()
    summary, data, shown = autopilot.review(client, "acme/support-chats")
    check(data["commit"] == MAIN and [s["split"] for s in data["splits"]] == ["train", "test"] and data["splits"][0]["rows"] == 250
          and data["columns"] == [{"name": "question", "type": "string"}, {"name": "answer", "type": "string"}, {"name": "topic", "type": "string"}]
          and len(data["sampleRows"]) == 3 and data["sampleRows"][0] == {"question": "Question 0", "answer": "Answer 0", "topic": "topic-0"}
          and shown.preview is not None and summary == "acme/support-chats: 2 splits, first is train with 250 rows; licence apache-2.0; columns question, answer, topic.",
          "hub.review reads the licence, splits, columns and at most 3 first rows")
    check(not any("/resolve/" in u for u in fake.requests), "hub.review downloads nothing")
    raises(lambda: autopilot.review(client, "acme/locked"), lab.SetupRequired, "a gated dataset needs setup instead of being reviewed")
    raises(lambda: autopilot.review(client, "../evil"), ValueError, "a dataset ID that is not owner/name is refused")

    root = store.root()
    raises(lambda: autopilot.import_split(client, root, "acme/support-chats", "train", 1), ValueError, "keep below 2 is refused")
    error = raises(lambda: autopilot.import_split(client, root, "acme/support-chats", "validation", 100), ValueError, "a split the review did not list is refused")
    check(str(error) == "acme/support-chats has no split called validation. It has: train, test.", "the refusal names the splits there are")
    fake.requests.clear()
    raises(lambda: autopilot.import_split(client, root, "acme/numbers", "train", 100), lab.SetupRequired, "unrecognised columns need setup")
    check(any("/first-rows?" in u for u in fake.requests) and not any("/resolve/" in u for u in fake.requests),
          "the first-rows preview is checked before anything is downloaded")
    check(not (root / "datasets").exists() or not list((root / "datasets").glob("*.json")), "nothing is saved on a guess")


def flow_checks(fake: Fake) -> None:
    script: dict[str, list[str]] = {"refine": []}
    asked: list[list[dict]] = []
    plan = ('{"steps": [\n  {"tool": "hub.search", "title": "Search", "arguments": {"query": "customer support"}},\n'
            '  {"tool": "hub.review", "title": "Review the best match", "arguments": {"dataset": "<best match>"}}, // filled in later\n'
            '  {"tool": "hub.import", "title": "Add it", "arguments": {"dataset": "<best match>", "split": "train", "keep": 10000}},\n]}')

    def answer(messages: list[dict], generic: bool = False) -> str:
        asked.append(messages)
        system = messages[0]["content"]
        if system.startswith("Plan the smallest"):
            return plan
        if system.startswith("You are continuing"):
            return script["refine"].pop(0)
        return "OK"
    fake_openai_server.answer = answer
    server = ThreadingHTTPServer(("127.0.0.1", 0), fake_openai_server.handler("planner"))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    lab.hub_client = lambda: hub.HubClient(transport=fake)
    try:
        agent = connections.Connection(connections.new_id(), "Planner", f"http://127.0.0.1:{server.server_address[1]}/", "planner")
        connections.upsert(agent)
        run = lab.propose("Find a customer support dataset on Hugging Face and add it.", agent, None, threading.Event())
        steps = run.data["Steps"]
        check([s["Tool"] for s in steps] == ["hub.search", "hub.review", "hub.import"] and "hub.search" in asked[0][1]["content"],
              "the planning model plans Autopilot from the hub tools; its comment is ignored")
        shown: list = []
        fake.requests.clear()
        lab.execute(run, steps[0]["Id"], False, threading.Event(), lambda _r: None, shown.append)
        check(steps[0]["State"] == "AwaitingReview" and not fake.requests and not shown, "an unapproved hub step reads nothing from Hugging Face")

        lab.execute(run, steps[0]["Id"], True, threading.Event(), lambda _r: None, shown.append)
        check(steps[0]["State"] == "Completed" and steps[0]["Result"]["Kind"] == "hub-search" and isinstance(shown[-1], autopilot.Search)
              and lab.should_refine(run, steps[0]), "an approved search runs, shows itself on the Datasets screens and asks for the next steps to be filled in")
        # First answer changes the tools; the retry carries the reason and is accepted.
        script["refine"] = ['{"steps":[{"tool":"hub.import","title":"x","arguments":{}}]}',
                            '```json\n{"steps":[{"tool":"hub.review","title":"Review acme/support-chats","arguments":{"dataset":"acme/support-chats"}},'
                            '{"tool":"hub.import","title":"Add acme/support-chats","arguments":{"dataset":"acme/support-chats","split":"train","keep":10000}}]}\n```']
        before = len(asked)
        refined = lab.refine(run, steps[0], threading.Event())
        first, second = (json.loads(m[1]["content"]) for m in asked[before:before + 2])
        check(refined and len(asked) == before + 2 and first["Problem"] is None and "exactly these tools in this order: hub.review, hub.import" in second["Problem"]
              and [s["tool"] for s in first["Finished"]] == ["hub.search"] and "acme/support-chats" in first["Finished"][0]["data"]
              and [s["tool"] for s in first["Remaining"]] == ["hub.review", "hub.import"] and asked[before][0]["content"] == lab.REFINE_INSTRUCTION,
              "the model gets the finished results and remaining steps, and one retry with the reason when it changes the tools")
        steps = run.data["Steps"]
        check(len(steps) == 3 and json.loads(steps[1]["Arguments"]) == {"dataset": "acme/support-chats"} and steps[1]["State"] == "Ready"
              and run.data["State"] == "AwaitingReview" and run.data["Events"][-1]["Kind"] == "Progress" and "rewritten" in run.data["Events"][-1]["Message"]
              and lab.load_all()[0].data["Steps"][1]["Arguments"] == steps[1]["Arguments"],
              "the remaining steps are replaced, saved and still wait for review")

        lab.execute(run, steps[1]["Id"], True, threading.Event(), lambda _r: None, shown.append)
        check(steps[1]["State"] == "Completed" and steps[1]["Result"]["Kind"] == "hub-review" and isinstance(shown[-1], autopilot.Review)
              and shown[-1].preview is not None, "an approved review shows the dataset and its first rows")
        script["refine"] = ["not a plan", '{"steps":[{"tool":"hub.search","title":"x","arguments":{"query":"again"}}]}']
        refined = lab.refine(run, steps[1], threading.Event())
        check(not refined and json.loads(steps[2]["Arguments"])["dataset"] == "acme/support-chats"
              and "could not fill in" in run.data["Events"][-1]["Message"], "two unusable answers leave the remaining steps as they were")

        fake.requests.clear()
        changes: list[str] = []
        lab.execute(run, steps[2]["Id"], True, threading.Event(), lambda r: changes.append(r.data["State"]), shown.append)
        result = steps[2]["Result"]
        data = json.loads(result["Data"]) if result else {}
        first_rows = next(i for i, u in enumerate(fake.requests) if "/first-rows?" in u)
        first_file = next(i for i, u in enumerate(fake.requests) if f"/resolve/{PARQUET}/" in u)
        check(steps[2]["State"] == "Completed" and result["Kind"] == "hub-import" and result["RequiresReview"] and first_rows < first_file
              and not any("/rows?" in u for u in fake.requests),
              "hub.import checks the first-rows preview, then downloads the split's Parquet files at the pinned commit")
        check(run.data["State"] == "AwaitingReview" and result["Qualification"] == "Saved, not approved. The user reviews the examples and approves export in Datasets.",
              "a saved dataset leaves the run waiting for the user; it is never approved automatically")
        check(any(e["Kind"] == "Progress" and e["Message"] == "Downloading" for e in run.data["Events"])
              and any(e["Kind"] == "Progress" and e["Message"] == "Reading and mapping the rows" for e in run.data["Events"]),
              "downloading and reading are recorded as progress")
        saved = [d for d in datasets.load(store.root())[0] if d.id == data.get("datasetId")]
        record = json.loads((store.root() / "datasets" / f"{data.get('datasetId')}.source").read_text(encoding="utf-8"))
        origin = record["Files"][0]["Origin"]
        check(len(saved) == 1 and saved[0].name == "support-chats" and data["saved"] == len(saved[0].examples) == 250 and data["shape"] == "PromptResponse"
              and origin == f"Hugging Face · acme/support-chats · default/train · commit {PARQUET} (Parquet copy of {MAIN}) · added by Autopilot"
              and record["Check"]["Seed"] == "42" and record["Tokens"] is None
              and isinstance(shown[-1], autopilot.Imported) and shown[-1].dataset.id == saved[0].id and record["Files"][0]["Format"] == "Parquet",
              "the dataset is saved as the Add dataset screen saves it, with seed 42, and its record says Autopilot added it")
        check(result["Summary"].startswith("Saved 250 conversations as support-chats (") and result["Summary"].endswith("It is not approved for export: review it in Datasets first."),
              "the import summary says the dataset is not approved")
    finally:
        server.shutdown()


def main() -> None:
    plan_checks()
    fake = hub_fake()
    tool_checks(fake)
    flow_checks(fake)
    print(f"{checks} autopilot checks passed")


if __name__ == "__main__":
    main()
