"""Checks for enriching a dataset with a model: run `python3 linux/tests/enrich_checks.py`.

Ports windows/tests/AiGym.DatasetChecks/EnrichChecks.cs with a scripted stand-in for the model, then sends the same
requests through the streaming chat contract to shared/tools/fake_openai_server.py on 127.0.0.1. No network is used.
"""
from __future__ import annotations

import json
import re
import sys
import tempfile
import threading
import uuid
from dataclasses import replace
from datetime import datetime, timezone
from http.server import ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
sys.path.insert(0, str(HERE.parent))
sys.path.insert(0, str(REPO / "shared" / "tools"))

import fake_openai_server  # noqa: E402

from aigym import connections, datasets, enrich, sources, store  # noqa: E402
from aigym.datasets import DatasetError  # noqa: E402

checks = 0


def check(ok: bool, name: str) -> None:
    global checks
    if not ok:
        raise SystemExit("FAIL " + name)
    print("PASS " + name)
    checks += 1


def row(entity: str, question: str, answer: str) -> datasets.Example:
    return datasets.Example(entity, (datasets.Message("system", "Be brief."), datasets.Message("user", question), datasets.Message("assistant", answer)))


def dataset(rows: tuple) -> datasets.Dataset:
    return datasets.Dataset(str(uuid.uuid4()), "devices", datetime.now(timezone.utc), store.sha256_hex("source"), rows, datasets.content_hash(rows))


def scripted(root: Path) -> None:
    rows = tuple(row(f"topic-{i % 10}", f"How do I reset device number {i}?", f"Hold the button on device {i} for ten seconds.") for i in range(40))
    data = dataset(rows)
    held = datasets.held_out(data)
    options = enrich.Options("", per_conversation=3, conversations=6)

    seeds = enrich.seeds(data, options)
    check(len(seeds) == 6 and all(rows[i].entity not in held for i in seeds) and seeds == enrich.seeds(data, options)
          and seeds != enrich.seeds(data, enrich.Options("", 3, 6, seed="7")), "seeds come only from the training side and depend on the seed alone")

    # The stand-in model: three rewrites per message (one changes a fact, one barely differs), then grades by whether the device number survived.
    calls = {"n": 0}
    seen: list[str] = []

    def model(messages: list[dict], _max_tokens: int) -> str:
        calls["n"] += 1
        user = messages[-1]["content"]
        if messages[0]["content"].startswith("You write alternative"):
            seen.append(messages[0]["content"])
            number = re.search(r"number (\d+)", user).group(1)
            return (f"1. my device {number} is stuck, what is the way to restart it\n- \"Resetting gadget 999, how?\"\n"
                    f"How do I reset device number {number}??\n4. an extra line that was not asked for")
        return '{"score": 5, "reason": "Same device and request."}' if "999" not in user else '```json\n{"score":2,"reason":"The device number changed."}\n```'

    items = enrich.rewrite(data, seeds, options, model)
    check(len(items) == 18 and sum(1 for x in items if x.status == "Kept" and x.keep and x.score == 5) == 6
          and sum(1 for x in items if x.status == "Low score" and not x.keep and x.reason == "The device number changed.") == 6
          and sum(1 for x in items if x.status == "Near-copy") == 6,
          "each seed gets three rewrites: one kept, one scored low for changing a fact, one filtered as a near-copy")
    check(calls["n"] == 6 + 12 and all("exactly 3 rewrites" in s and enrich.DEFAULT_INSTRUCTIONS in s for s in seen)
          and all(not x.rewrite.startswith("1.") and not x.rewrite.startswith("-") and '"' not in x.rewrite for x in items),
          "numbering, bullets and quotes are stripped, extra lines are ignored, and near-copies are not sent for grading")
    check(enrich.lines('```json\n["one", "two"]\n```') == ["one", "two"] and abs(enrich.similarity("Reset the device now", "reset THE device, now!") - 1) < 1e-9,
          "a JSON list answer is accepted, and similarity ignores case and punctuation")
    near = next(x for x in items if x.status == "Near-copy")
    check(near.reason == "100% the same words as the original.", "a near-copy says how much of it is the same")

    # A model that rewrites the reply, or writes a heading, instead of the person's message.
    def confused(messages: list[dict], _max_tokens: int) -> str:
        if messages[0]["content"].startswith("You write alternative"):
            return "The reply should still be:\nHold the button on device 1 for ten seconds now.\nhow can I reset device 1"
        return '{"score":5}'
    mixed = enrich.rewrite(data, [1], options, confused)
    check(len(mixed) == 3 and all(x.status == "Not usable" for x in mixed[:2]) and mixed[2].keep, "a heading or a copy of the reply is not kept; a real rewrite is")
    check(all("Background only" in s and "Hold the button" in s for s in seen), "the reply is given to the model as background in the system message")
    ungraded = enrich.rewrite(data, seeds[:1], enrich.Options("", 3, 6, grade=False), model)
    check(sum(1 for x in ungraded if x.keep) == 2, "with grading off, everything that is not a near-copy is kept")
    again = enrich.rewrite(data, seeds[:1], options, model, already_written=[x.rewrite for x in items if x.keep])
    check(sum(1 for x in again if x.keep) == 0, "a rewrite that repeats one from an earlier batch is filtered")
    unreadable = enrich.rewrite(data, seeds[:1], enrich.Options("", 1, 6), lambda m, _t: "ok, how to restart gadget 4" if m[0]["content"].startswith("You write") else "I think it is fine")
    check(len(unreadable) == 1 and unreadable[0].status == "No score" and not unreadable[0].keep, "an unreadable score filters the rewrite")
    stopped = threading.Event()
    stopped.set()
    try:
        enrich.rewrite(data, seeds, options, model, cancelled=stopped)
        check(False, "a stopped run")
    except InterruptedError:
        check(True, "a stopped run writes nothing more")

    enriched = enrich.build(data, items, "devices + rewrites")
    added = enriched.examples[len(rows):]
    check(len(enriched.examples) == 46 and enriched.examples[:40] == rows
          and all(x.origin == "generated" and x.entity not in held and x.messages[0].content == "Be brief." and x.messages[2].content.startswith("Hold the button") for x in added),
          "kept rewrites are added as generated rows that keep their seed's entity, system prompt and reply")
    check(datasets.held_out(enriched) == held and [x for x in enriched.examples if x.entity in held] == [x for x in rows if x.entity in held],
          "the held-out side is exactly what it was before")
    enrich.save(root, data, enriched, options, "test-model", items)
    loaded = datasets.load(root)[0]
    record = json.loads((root / "datasets" / f"{enriched.id}.source").read_text(encoding="utf-8"))
    check(len(loaded) == 1 and sum(1 for x in loaded[0].examples if x.origin == "generated") == 6 and record["Kind"] == "ai-gym-dataset-enrichment"
          and record["Model"] == "test-model" and record["Kept"] == 6 and record["Filtered"]["Low score"] == 6 and record["Recipe"] == "rewrite-opening-user-message"
          and record["From"]["Id"] == data.id and record["Written"] == 18 and record["Instructions"] == enrich.DEFAULT_INSTRUCTIONS,
          "the enriched dataset loads, and its record names the model and what was filtered")
    check(all(enriched.examples[i].origin != "generated" for i in enrich.seeds(enriched, enrich.Options(conversations=5000))),
          "generated rows are never used as seeds for more rewrites")
    # A dataset with a held-out list of the user's own: seeds come from the rest, and the list is carried over.
    own_data = replace(data, held_out=[sorted(held, key=sources.ordinal_key)[0]])
    own_enriched = enrich.build(own_data, items, "own split + rewrites")
    check(all(own_data.examples[i].entity not in own_data.held_out for i in enrich.seeds(own_data, enrich.Options(conversations=5000)))
          and own_enriched.held_out == own_data.held_out and len(own_enriched.held_out) == 1,
          "with a held-out list of your own, seeds avoid it and the enriched dataset keeps it")
    for bad in ("", "a/b", "x" * 121):
        try:
            enrich.build(data, items, bad)
            check(False, "a bad name")
        except DatasetError:
            pass
    check(True, "a name that is empty, too long or has a path character is refused")
    for item in items:
        item.keep = False
    try:
        enrich.build(data, items, "empty")
        check(False, "nothing to keep")
    except DatasetError:
        check(True, "a result with no kept rewrites is refused")


def served() -> None:
    """The same requests through the streaming chat contract, to a fake local server."""
    asked: list[dict] = []

    def answer(messages: list[dict], generic: bool = False) -> str:
        asked.append({"system": messages[0]["content"], "user": messages[-1]["content"]})
        if messages[0]["content"].startswith("You write alternative"):
            return '["hey, how can I get device 3 back to factory settings", "device three needs a reset, what do I press"]'
        return '{"score": 4, "reason": "Same request."}'
    fake_openai_server.answer = answer
    server = ThreadingHTTPServer(("127.0.0.1", 0), fake_openai_server.handler("writer-model"))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        endpoint = f"http://127.0.0.1:{server.server_address[1]}/"
        writer = connections.Connection("writer", "Writer", endpoint, "writer-model")
        rows = tuple(row(f"e{i}", f"How do I reset device {i}?", f"Hold the button on device {i}.") for i in range(10))
        data = dataset(rows)
        seeds = enrich.seeds(data, enrich.Options(conversations=1))
        items = enrich.rewrite(data, seeds, enrich.Options(), enrich.asker(writer, ""))
        check(len(items) == 2 and all(x.keep and x.score == 4 for x in items) and len(asked) == 3 and asked[0]["user"] == rows[seeds[0]].messages[1].content,
              "rewrites and grades go to the chosen local model through streaming chat")
        other = connections.Connection("writer", "Writer", endpoint, "another-model")
        try:
            enrich.rewrite(data, seeds, enrich.Options(), enrich.asker(other, ""))
            check(False, "a different model")
        except connections.ChatError as error:
            check("different model" in str(error), "an answer from a different model than the one chosen is refused")
    finally:
        server.shutdown()


def main() -> None:
    with tempfile.TemporaryDirectory() as scratch:
        root = Path(scratch)
        scripted(root)
        served()
    print(f"{checks} enrich checks passed")


if __name__ == "__main__":
    main()
