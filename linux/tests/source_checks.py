"""Checks for adding a dataset from your own files: run `python3 linux/tests/source_checks.py`.

Every case in shared/fixtures/sources was produced by the Windows reference (DatasetSources.cs); these checks
require every recorded value, and examples.jsonl, to come out identical here. The rest ports the behaviours of
windows/tests/AiGym.DatasetChecks/SourceChecks.cs that do not need the network; parquet_checks.py checks the Parquet reader.
"""
from __future__ import annotations

import os
import sys
import tempfile
import threading
import time
from dataclasses import replace
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
FIXTURES = HERE.parent.parent / "shared" / "fixtures" / "sources"

from aigym import capacity, datasets, netjson, sources, store, tokens, web  # noqa: E402
from aigym.datasets import Example, Message  # noqa: E402
from aigym.sources import CheckOptions, SourceRule  # noqa: E402

checks = 0


def check(ok: bool, name: str) -> None:
    global checks
    if not ok:
        raise SystemExit("FAIL " + name)
    print("PASS " + name)
    checks += 1


def same(mine, expected, name: str) -> None:
    """Equal as .NET would write them, so key order and number forms count too."""
    a, b = netjson.dumps(mine), netjson.dumps(expected)
    if a != b:
        raise SystemExit(f"FAIL {name}\n  got      {a}\n  expected {b}")
    check(True, name)


def golden() -> None:
    cases = sorted(p for p in FIXTURES.iterdir() if p.is_dir())
    check(len(cases) >= 12, "shared source fixtures are present")
    for case in cases:
        name = case.name
        expected = netjson.loads((case / "expected.json").read_text(encoding="utf-8"))
        table = sources.read_file(case / expected["file"])
        same({"format": table.format, "encoding": table.encoding, "delimiter": table.delimiter, "sha256": table.sha256},
             {k: expected[k] for k in ("format", "encoding", "delimiter", "sha256")}, f"{name}: format, encoding, delimiter and file hash")
        same(table.columns, expected["columns"], f"{name}: columns")
        same(len(table.rows), expected["rows"], f"{name}: row count")
        same([[sources.text(c) for c in row] for row in table.rows[:3]], expected["cells"], f"{name}: first cells as text")
        same(table.issue_count, expected["issueCount"], f"{name}: issue count")
        same([i.to_json() for i in table.issues], expected["issues"], f"{name}: issues and their lines")
        columns = sources.profile(table)
        same([c.to_json() for c in columns], expected["profile"], f"{name}: profile")
        detected, why, confident = sources.detect(table, columns)
        same(detected.to_json(), expected["detected"]["mapping"], f"{name}: detected mapping")
        same([why, confident], [expected["detected"]["why"], expected["detected"]["confident"]], f"{name}: detection reason and confidence")
        mapping = sources.SourceMapping.from_json(expected["mapping"])
        same(mapping.to_json(), expected["mapping"], f"{name}: mapping round-trips")
        options = CheckOptions.from_json(expected["options"])
        same(options.to_json(), expected["options"], f"{name}: options round-trip")
        conversion = sources.convert(table, mapping)
        same({"conversations": conversion.conversations, "examples": len(conversion.examples), "Removed": conversion.removed,
              "contentHash": datasets.content_hash(conversion.examples)}, expected["conversion"], f"{name}: conversion")
        held_file = None
        if expected.get("heldOutFile") is not None:
            # A second file chosen as held out, converted with detection and the main file's entity column.
            exam = sources.read_file(case / expected["heldOutFile"]["file"])
            exam_map = replace(sources.detect(exam, sources.profile(exam))[0], entity_column=mapping.entity_column)
            held_file = sources.convert(exam, exam_map).examples
            same({"file": expected["heldOutFile"]["file"], "sha256": exam.sha256, "examples": len(held_file), "contentHash": datasets.content_hash(held_file)},
                 expected["heldOutFile"], f"{name}: held-out file")
        report = sources.check(conversion.examples, options, held_file)
        same({**report.to_json(), "examples": len(report.examples), "contentHash": datasets.content_hash(report.examples),
              "blocker": sources.blocker(report), "OwnHeldOut": report.own_held_out, "SameEntity": report.same_entity,
              "SizeLeftOut": report.size_left_out}, expected["check"], f"{name}: check report")
        lines = "".join(netjson.dumps(x.to_json()) + "\n" for x in report.examples)
        check(lines.encode("utf-8") == (case / "examples.jsonl").read_bytes(), f"{name}: examples.jsonl bytes match Windows")


def write(root: Path, name: str, text: str, encoding: str = "utf-8") -> Path:
    path = root / name
    path.write_bytes(text.encode(encoding))
    return path


def open_file(path: Path):
    table = sources.read_file(path)
    mapping, why, sure = sources.detect(table, sources.profile(table))
    return table, mapping, why, sure


def reject(action, name: str) -> None:
    try:
        action()
    except (datasets.DatasetError, OSError):
        check(True, name)
        return
    raise SystemExit("FAIL expected a refusal: " + name)


def behaviours(root: Path) -> None:
    # One row per turn, in a CSV with quoted commas, doubled quotes, a line break inside a field and CRLF endings.
    tickets_text = "\r\n".join([
        "ticket_id,sent_at,speaker,text,product,csat",
        "T-1,2025-07-01 09:14:02,customer,\"Hi, my router keeps dropping\",Home Fiber,",
        "T-1,2025-07-01 09:16:40,agent,\"Sorry! Which lights are on?\r\nPlease check \"\"WAN\"\".\",Home Fiber,",
        "T-1,2025-07-01 09:19:05,customer,Power and WAN,Home Fiber,",
        "T-1,2025-07-01 09:19:30,customer,The internet light blinks orange,Home Fiber,",
        "T-1,2025-07-01 09:21:31,agent,The line lost sync,Home Fiber,5",
        "T-2,2025-07-01 09:25:48,agent,I refunded the duplicate,Billing,1",
        "T-2,2025-07-01 09:22:10,customer,I was charged twice,Billing,",
        "T-2,2025-07-01 09:30:00,customer,thanks,Billing,",
        "T-3,2025-07-02 10:00:00,customer,Anyone there?,Billing,",
        "T-4,2025-07-02 11:00:00,customer,How do I reset the mesh?,Mesh,",
        "T-4,2025-07-02 11:01:00,agent,Hold the button for ten seconds,Mesh,4"]) + "\r\n"
    tickets, tmap, _, tsure = open_file(write(root, "tickets.csv", tickets_text))
    check(tickets.format == "CSV" and tickets.delimiter == "Comma" and len(tickets.rows) == 11 and len(tickets.columns) == 6,
          "CSV: quoted fields, embedded line breaks and CRLF are read as 11 rows of 6 columns")
    check(sources.text(tickets.rows[1][3]) == "Sorry! Which lights are on?\r\nPlease check \"WAN\".", "CSV: doubled quotes and line breaks inside a field are kept")
    check(tsure and tmap.shape == sources.TURN_PER_ROW and tmap.conversation_column == "ticket_id" and tmap.speaker_column == "speaker"
          and tmap.text_column == "text" and tmap.order_column == "sent_at", "one row per turn is detected with its ID, order, speaker and text columns")
    check(tmap.roles["customer"] == "user" and tmap.roles["agent"] == "assistant" and tmap.entity_column == "product",
          "speakers map to roles and a repeating column is suggested as the entity")
    turns = sources.convert(tickets, tmap)
    check(turns.conversations == 4 and len(turns.examples) == 3 and turns.removed["No assistant reply"] == 1,
          "tickets become conversations; one with no agent reply is removed with its reason")
    first = turns.examples[0]
    check(first.entity == "Home Fiber" and [m.role for m in first.messages] == ["user", "assistant", "user", "assistant"]
          and first.messages[2].content == "Power and WAN\nThe internet light blinks orange", "back-to-back turns from one speaker are joined")
    check([m.content for m in turns.examples[1].messages] == ["I was charged twice", "I refunded the duplicate"],
          "turns are ordered by time and customer turns after the last reply are dropped")
    marked = sources.convert(tickets, replace(tmap, context_only=SourceRule("csat", "<=", "2"), system_prompt="Be kind."))
    check(len(marked.examples) == 2 and marked.removed["No reply to learn from"] == 1 and marked.examples[0].messages[0] == Message("system", "Be kind."),
          "a context-only rule sets weight 0, a system prompt is added, and a conversation with nothing left to learn is removed")
    check([x.entity for x in sources.convert(tickets, replace(tmap, exclude=SourceRule("product", "=", "billing"))).examples] == ["Home Fiber", "Mesh"],
          "an exclude rule leaves whole conversations out")
    check([x.entity for x in sources.convert(tickets, replace(tmap, entity_column=None)).examples] == ["T-1", "T-2", "T-4"],
          "without an entity column each conversation is its own entity")

    # Prompt and response pairs in JSONL with bad lines.
    faq, fmap, _, _ = open_file(write(root, "faq.jsonl", "{\"question\":\"What is the return window?\",\"answer\":\"30 days.\",\"topic\":\"returns\"}\nnot json\n\n{\"question\":\"Do you ship abroad?\",\"answer\":\"Yes, to 40 countries.\",\"topic\":\"shipping\"}\n[1,2]\n{\"question\":\"  \",\"answer\":\"Blank question\",\"topic\":\"returns\"}\n"))
    check(len(faq.rows) == 3 and faq.issue_count == 2 and [i.line for i in faq.issues] == [2, 5], "JSONL: bad lines are reported with their line numbers and the rest is read")
    check(fmap.shape == sources.PROMPT_RESPONSE and fmap.user_column == "question" and fmap.assistant_column == "answer" and fmap.entity_column == "topic",
          "prompt and response columns are detected")
    pairs = sources.convert(faq, fmap)
    check(len(pairs.examples) == 2 and pairs.removed["A message is blank"] == 1, "a blank prompt is removed with its reason")

    # Column names that only contain a prompt or reply word, as many public datasets use.
    _, nmap, _, nsure = open_file(write(root, "named.jsonl", "{\"conversation_id\":\"a1\",\"client_question\":\"Where is my card?\",\"agent_answer\":\"It ships today.\",\"refined_agent_answer\":\"It ships today!\"}\n{\"conversation_id\":\"a2\",\"client_question\":\"Can I close my account?\",\"agent_answer\":\"Yes, from Settings.\",\"refined_agent_answer\":\"Yes.\"}\n"))
    check(nsure and nmap.shape == sources.PROMPT_RESPONSE and nmap.user_column == "client_question" and nmap.assistant_column == "agent_answer" and nmap.system_column is None,
          "prompt and reply columns are found by words in their names, preferring the plain column over a refined copy")
    briefed, bmap, _, _ = open_file(write(root, "briefed.jsonl", "{\"instruction\":\"You are an agent at Acme.\",\"client_question\":\"Where is my card?\",\"agent_answer\":\"It ships today.\"}\n{\"instruction\":\"You are an agent at Beta.\",\"client_question\":\"Can I close my account?\",\"agent_answer\":\"Yes.\"}\n"))
    brows = sources.convert(briefed, bmap).examples
    check(bmap.user_column == "client_question" and bmap.system_column == "instruction" and [m.role for m in brows[0].messages] == ["system", "user", "assistant"]
          and brows[0].messages[1].content == "Where is my card?", "an instruction column beside a question column becomes the system prompt, not the user message")

    # The common public shapes.
    share, smap, _, _ = open_file(write(root, "share.json", "{\"data\":[{\"id\":\"a\",\"conversations\":[{\"from\":\"system\",\"value\":\"Brief.\"},{\"from\":\"human\",\"value\":\"Hi\"},{\"from\":\"gpt\",\"value\":\"Hello\"}]},{\"id\":\"b\",\"conversations\":[{\"from\":\"human\",\"value\":\"Bye\"},{\"from\":\"gpt\",\"value\":\"Goodbye\"},{\"from\":\"tool\",\"value\":\"x\"}]}]}"))
    check(share.format == "JSON" and smap.shape == sources.SHAREGPT and smap.roles["human"] == "user" and smap.roles["gpt"] == "assistant" and smap.roles["tool"] == "skip",
          "ShareGPT lists inside a wrapping object are detected, with unknown speakers set to skip")
    shared = sources.convert(share, smap)
    check(len(shared.examples) == 2 and shared.examples[0].messages[0].role == "system" and len(shared.examples[1].messages) == 2 and shared.examples[1].entity == "share.json · row 2",
          "ShareGPT turns convert, skipped speakers are left out and rows get their own entity")
    alpaca, amap, _, _ = open_file(write(root, "alpaca.jsonl", "{\"instruction\":\"Translate to French\",\"input\":\"cheese\",\"output\":\"fromage\"}\n{\"instruction\":\"Name a colour\",\"input\":\"\",\"output\":\"Blue\"}\n"))
    instructions = sources.convert(alpaca, amap)
    check(amap.shape == sources.ALPACA and instructions.examples[0].messages[0].content == "Translate to French\n\ncheese" and instructions.examples[1].messages[0].content == "Name a colour",
          "Alpaca rows join the instruction and its input")
    native, vmap, _, _ = open_file(write(root, "native.jsonl", "{\"entity\":\"a\",\"messages\":[{\"role\":\"user\",\"content\":\"Q\"},{\"role\":\"assistant\",\"content\":\"Rude\",\"weight\":0},{\"role\":\"user\",\"content\":\"Q2\"},{\"role\":\"assistant\",\"content\":\"Kind\"}]}\n{\"entity\":\"b\",\"messages\":[{\"role\":\"user\",\"content\":\"Q\"},{\"role\":\"assistant\",\"content\":\"A\"}]}\n"))
    kept = sources.convert(native, vmap)
    check(vmap.shape == sources.AIGYM and kept.examples[0].entity == "a" and kept.examples[0].messages[1].weight == 0 and kept.examples[0].messages[3].weight is None,
          "AI Gym rows keep their entity and weights")
    raw = sources.read_file(write(root, "raw.jsonl", "{\"n\":1.0,\"b\":true,\"l\":[1, 2],\"o\":{\"x\" : null},\"z\":null}\n"))
    check([sources.text(c) for c in raw.rows[0]] == ["1.0", "true", "[1, 2]", "{\"x\" : null}", ""], "numbers, booleans, lists and objects keep the text they were written with")

    # Other encodings and delimiters.
    latin = sources.read_file(write(root, "latin.csv", "prompt;response\ncafé?;oui\n", "latin-1"))
    check(latin.encoding == "Latin-1" and latin.delimiter == "Semicolon" and sources.text(latin.rows[0][0]) == "café?", "a Latin-1 file with semicolons is read without mangling its text")
    wide = sources.read_file(write(root, "wide.tsv", "﻿prompt\tresponse\nA\tB\n", "utf-16-le"))
    check(wide.encoding == "UTF-16" and wide.format == "TSV" and len(wide.rows) == 1, "a UTF-16 TSV is read")
    bare = sources.read_delimited(root / "latin.csv", ";", False)
    check(len(bare.rows) == 2 and bare.columns == ["column1", "column2"], "a file without a header row gets numbered columns")
    dupes = sources.read_file(write(root, "dupes.csv", "a,a,,a\n1,2,3,4\n5,6\n"))
    check(dupes.columns == ["a", "a (2)", "column3", "a (2) (3)"] and dupes.rows[1][2] is sources.MISSING, "repeated column names are numbered and short rows keep missing cells")
    wider = sources.read_file(write(root, "wider.csv", "a,b\n1,2\n1,2,3\n"))
    check(len(wider.rows) == 1 and wider.issue_count == 1 and wider.issues[0].line == 3, "a row with more fields than the header is reported")
    reject(lambda: sources.read_file(write(root, "broken.parquet", "PAR1 not really")), "a Parquet file is refused with a clear message")
    try:
        sources.read_file(root / "broken.parquet")
    except datasets.DatasetError as error:
        check(str(error) == "broken.parquet is not a Parquet file.", "a file named .parquet that is not Parquet is named as such")
    # Parquet with a nested list of structs, the way Hugging Face stores chat datasets (written by pyarrow).
    chat_path = root / "chat.parquet"
    chat_path.write_bytes((HERE.parent.parent / "shared" / "tools" / "FixtureGen" / "parquet" / "chat-snappy.parquet").read_bytes())
    chat, chat_map, _, _ = open_file(chat_path)
    chats = sources.convert(chat, chat_map)
    check(chat.format == "Parquet" and len(chat.rows) == 6 and chat_map.shape == sources.MESSAGES and len(chats.examples) == 6
          and chats.examples[5].messages[1].content == "Answer 5", "Parquet with a nested messages list is read, detected and converted")
    reject(lambda: sources.read_file(write(root, "empty.csv", "a,b\n")), "a file with no rows is refused")
    reject(lambda: sources.read_file(write(root, "nothing.jsonl", "")), "an empty file is refused")
    reject(lambda: sources.read_file(write(root, "notes.txt", "hello")), "an unknown file type is refused")
    reject(lambda: sources.read_file(write(root, "two.json", "{\"a\":[],\"b\":[]}")), "a JSON object holding two lists is refused")
    reject(lambda: sources.read_file(write(root, "bad.json", "[{\"a\":1},]")), "invalid JSON is refused")
    reject(lambda: sources.read_file(root / "missing.csv"), "a missing file is refused")

    # A conversation longer than 64 messages is cut after assistant replies, repeating the system message.
    long_text = "chat,who,text\n" + "".join(f"c1,{'user' if i % 2 == 0 else 'assistant'},turn {i}\n" for i in range(150))
    long_table, lmap, _, _ = open_file(write(root, "long.csv", long_text))
    roles = sources.Roles({"user": "user", "assistant": "assistant"})
    parts = sources.convert(long_table, replace(lmap, conversation_column="chat", speaker_column="who", text_column="text", shape=sources.TURN_PER_ROW, system_prompt="S", roles=roles))
    check(len(parts.examples) == 3 and all(len(x.messages) <= 64 and x.messages[0].role == "system" and x.messages[-1].role == "assistant" for x in parts.examples)
          and sum(len(x.messages) - 1 for x in parts.examples) == 150, "a 150-turn conversation becomes three parts of at most 64 messages, losing nothing")
    check(sources.convert(long_table, replace(lmap, conversation_column="chat", speaker_column="who", text_column="text", shape=sources.TURN_PER_ROW, split_long=False, roles=roles)).removed["More than 64 messages"] == 1,
          "with splitting off, an over-long conversation is removed with its reason")

    # Threads: replies point at the message they answer, as in support exports from social media.
    tweets, wmap, _, wsure = open_file(write(root, "tweets.csv", "\n".join([
        "tweet_id,author_id,inbound,text,in_response_to_tweet_id",
        "1,cust1,True,My phone will not charge,",
        "2,AcmeCare,False,Sorry! Which model is it?,1",
        "3,cust1,True,The X200,2",
        "4,AcmeCare,False,Try a different cable first,3",
        "5,cust1,True,thanks,4",
        "6,cust2,True,Where is my order?,",
        "7,AcmeCare,False,It ships tomorrow,6",
        "8,AcmeCare,False,Here is the tracking link,6",
        "9,cust3,True,Nobody answers,"]) + "\n"))
    check(wsure and wmap.shape == sources.THREADS and wmap.id_column == "tweet_id" and wmap.parent_column == "in_response_to_tweet_id" and wmap.speaker_column == "inbound"
          and wmap.roles["True"] == "user" and wmap.roles["False"] == "assistant", "threads by parent ID are detected, with inbound meaning the customer")
    threads = sources.convert(tweets, wmap)
    check(len(threads.examples) == 3 and threads.removed["No assistant reply"] == 1
          and [m.content for m in threads.examples[0].messages] == ["My phone will not charge", "Sorry! Which model is it?", "The X200", "Try a different cable first"]
          and threads.examples[0].entity == "cust1", "each thread is followed from its first message to its last reply")
    check(threads.examples[1].messages[1].content == "It ships tomorrow" and threads.examples[2].messages[1].content == "Here is the tracking link",
          "a message with two replies gives one conversation per reply")

    large_files(root, write)

    # Check: duplicates, masking, sampling and leaks across the split.
    def row(entity: str, question: str, answer: str) -> Example:
        return Example(entity, (Message("user", question), Message("assistant", answer)))
    many = [row(f"entity-{i % 10}", f"Question {i}", f"Answer {i}") for i in range(300)]
    many.append(row("entity-3", "Question 5", "Answer 5"))
    many.append(row("entity-1", "Mail me at pat@example.com or call +1 (555) 010-9999", "Order 12345 is on its way"))
    every = sources.check(many, CheckOptions(keep=1000))
    check(every.converted == 302 and every.duplicates == 1 and len(every.examples) == 301 and every.emails == 1 and every.phones == 1 and every.entities == 10
          and every.held_out_entities == 2 and every.training + every.held_out == 301, "exact duplicates are removed across entities, and emails and phone numbers are counted")
    masked = sources.check(many, CheckOptions(keep=1000, mask_personal=True))
    check(any("pat@example.com" in x.messages[0].content for x in every.examples)
          and any(x.messages[0].content == "Mail me at [EMAIL] or call [PHONE]" and x.messages[1].content == "Order 12345 is on its way" for x in masked.examples),
          "masking replaces emails and phone numbers and leaves short numbers alone")
    sample = sources.check(many, CheckOptions(keep=50))
    counts: dict[str, int] = {}
    for x in sample.examples:
        counts[x.entity] = counts.get(x.entity, 0) + 1
    check(len(sample.examples) == 50 and all(c == 5 for c in counts.values()), "a sample of 50 takes the same number from each of 10 entities")
    check(sample.examples == list(reversed(sources.check(list(reversed(many)), CheckOptions(keep=50)).examples))
          and sample.examples != sources.check(many, CheckOptions(keep=50, seed="7")).examples, "the sample depends on the seed and content, not on row order")
    check(sample.examples == [x for x in many if x in sample.examples], "sampled conversations keep their original order")
    held = sources.held_out_entities(many)
    held_entity = sorted(held, key=store.sha256_hex)[0]
    train_entity = next(x.entity for x in many if x.entity not in held)
    leaky = many + [row(train_entity, "Is it  LEAKED?", "Yes, it is."), row(held_entity, "is it leaked", "yes it is")]
    guarded = sources.check(leaky, CheckOptions(keep=1000))
    check(guarded.leaks == 1 and any(x.messages[0].content == "Is it  LEAKED?" for x in guarded.examples) and not any(x.messages[0].content == "is it leaked" for x in guarded.examples),
          "a held-out conversation that repeats a training one, ignoring case and punctuation, is removed")

    # Saving produces an ordinary dataset plus a record of its sources.
    report = sources.check(turns.examples + pairs.examples, CheckOptions())
    saved = sources.save(root, "support mix", [(tickets, tmap, turns), (faq, fmap, pairs)], CheckOptions(), report)
    loaded = next(x for x in datasets.load(root)[0] if x.id == saved.id)
    record = netjson.loads((root / "datasets" / f"{saved.id}.source").read_text(encoding="utf-8"))
    check(len(loaded.examples) == 5 and loaded.name == "support mix" and len(record["Files"]) == 2 and record["Files"][0]["Sha256"] == tickets.sha256
          and record["Files"][0]["Mapping"]["Shape"] == "TurnPerRow" and record["Kind"] == "ai-gym-dataset-source" and record["Check"]["Saved"] == 5,
          "saving writes a loadable dataset and a source record with file hashes and mappings")
    check("Tokens" in record and record["Tokens"] is None, "a dataset checked without token counts records Tokens as null")
    counted = sources.save(root, "support mix tokens", [(tickets, tmap, turns), (faq, fmap, pairs)], CheckOptions(), report, None, (2048, 3, "Qwen3-0.6B"))
    counted_record = netjson.loads((root / "datasets" / f"{counted.id}.source").read_text(encoding="utf-8"))
    check(netjson.dumps(counted_record["Tokens"]) == '{"Limit":2048,"LeftOut":3,"Tokenizer":"Qwen3-0.6B"}',
          "conversations left out by token length are recorded with the length, the count and the tokenizer")
    check(loaded.source_hash == store.sha256_hex(tickets.sha256 + "\n" + faq.sha256), "the dataset's source hash joins the files' hashes")
    why = sources.blocker(sources.check([row("a", "Q", "A"), row("a", "Q2", "A2")], CheckOptions()))
    check(why is not None and "entity" in why, "a result with one entity explains why it cannot be saved")
    reject(lambda: sources.save(root, "bad:name", [(faq, fmap, pairs)], CheckOptions(), report), "a name that cannot be a file name is refused")
    check(record["Check"]["Split"] == "entity" and record["Check"]["HeldOutFile"] is None and record["Check"]["SameEntity"] == 0,
          "with the 80/20 split the source record says so")

    # A held-out file of the user's own replaces the 80/20 split.
    train_side = [row(f"topic-{i % 4}", f"Train question {i}", f"Train answer {i}") for i in range(40)]
    train_side.append(row("exam-1", "Shared entity question", "Shared entity answer"))
    train_side.append(row("topic-0", "Copied question", "Copied answer"))
    test_side = [row("exam-1", "Exam question 1", "Exam answer 1"), row("exam-2", "Exam question 2", "Exam answer 2"),
                 row("exam-2", "copied QUESTION", "copied answer"), row("exam-3", "Train question 3", "Train answer 3")]
    own = sources.check(train_side, CheckOptions(keep=1000), test_side)
    check(own.own_held_out == ["exam-1", "exam-2"] and own.held_out == 2 and own.same_entity == 1 and own.duplicates == 1 and own.leaks == 1 and own.training == 41
          and all(not x.entity.startswith("exam") for x in own.examples[:own.training]) and all(x.entity.startswith("exam") for x in own.examples[own.training:]),
          "with a held-out file, its conversations are the held-out side, shared entities leave training, and duplicates and copies are removed")
    own_sample = sources.check(train_side, CheckOptions(keep=20), test_side)
    check(own_sample.training == 20 and len(own_sample.own_held_out) == 2 and own_sample.size_left_out == 21, "the size choice applies to training; the held-out file is kept whole")
    none = sources.blocker(sources.check(train_side, CheckOptions(), [row("exam-9", "Train question 1", "Train answer 1")]))
    check(none is not None and "No held-out" in none, "a held-out file with nothing left explains why it cannot be saved")
    own_saved = sources.save(root, "own split", [(faq, fmap, pairs), (tickets, tmap, turns)], CheckOptions(keep=1000), own, held_out_file=tickets.file)
    own_loaded = next(x for x in datasets.load(root)[0] if x.id == own_saved.id)
    own_record = netjson.loads((root / "datasets" / f"{own_saved.id}.source").read_text(encoding="utf-8"))
    check(own_loaded.held_out == ["exam-1", "exam-2"] and datasets.held_out(own_loaded) == {"exam-1", "exam-2"}
          and own_record["Check"]["Split"] == "file" and own_record["Check"]["HeldOutFile"] == tickets.file and own_record["Check"]["SameEntity"] == 1,
          "the saved dataset carries its held-out list, the split follows it, and the source record names the file")
    check('"HeldOut"' not in (root / "datasets" / f"{saved.id}.json").read_text(encoding="utf-8") and len(datasets.held_out(loaded)) == 1,
          "a dataset with the 80/20 split writes no held-out list")
    exported = datasets.export(own_loaded, root / "own-bundle")
    check(len((exported / "evaluation.jsonl").read_text(encoding="utf-8").splitlines()) == 2
          and "held-out file the user supplied" in (exported / "manifest.json").read_text(encoding="utf-8"),
          "an export holds out exactly the held-out file's conversations")
    for bad in ([], ["nobody"], ["exam-1", "exam-1"], list(dict.fromkeys(x.entity for x in own_loaded.examples))):
        try:
            datasets.validate(replace(own_loaded, held_out=bad))
            raise SystemExit("FAIL a bad held-out list is refused: " + ",".join(bad))
        except datasets.DatasetError:
            pass
    check(True, "an empty, unknown, repeated or all-entities held-out list is refused")


def large_files(root: Path, write) -> None:
    """Limits, memory and cancelling, with the limits lowered so that small files reach them."""
    def refused(work) -> str:
        try:
            work()
            return ""
        except datasets.DatasetError as error:
            return str(error)
    check(sources.MAX_ROWS == 1_000_000 and sources.MAX_TEXT_BYTES == 1 << 30 and sources.MAX_DOCUMENT_BYTES == 96 << 20
          and datasets.MAX_EXAMPLES == 1_000_000 and datasets.MAX_SOURCE_BYTES == 1 << 30 and datasets.MAX_SAVED_BYTES == 2 << 30,
          "the limits are a million rows and conversations, 1 GiB of text, 2 GiB saved and a 96 MiB JSON document")
    limits = sources.MAX_TEXT_BYTES, sources.MAX_ROWS, sources.MAX_DOCUMENT_BYTES
    cut_text = "prompt,response\n" + "".join(f"q{i},a{i}\n" for i in range(5))
    path = write(root, "cut.csv", cut_text)
    sources.MAX_TEXT_BYTES = len(cut_text) - 3  # ends inside the last row
    table = sources.read_file(path)
    check(table.truncated and len(table.rows) == 3 and sources.text(table.rows[-1][0]) == "q2" and table.sha256 == store.sha256_hex(cut_text),
          "a text file over the size limit is read from its start, drops its last record and hashes the whole file")
    sources.MAX_TEXT_BYTES = 10
    check("has no line breaks in its first" in refused(lambda: sources.read_file(path)), "a file without a line break before the limit is refused")
    wide = root / "wide-cut.csv"
    wide.write_bytes(cut_text.encode("utf-16"))
    for size in (61, 62, 63):
        sources.MAX_TEXT_BYTES = size
        table = sources.read_file(wide)
        check(table.truncated and table.encoding == "UTF-16" and [r[0] for r in table.rows] == ["q0"], f"a UTF-16 file cut after {size} bytes drops its last record")
    sources.MAX_TEXT_BYTES = limits[0]
    for count, short in ((4, True), (5, False)):
        sources.MAX_ROWS = count
        table = sources.read_file(path)
        check(len(table.rows) == count and table.truncated is short, f"five rows with a limit of {count} are " + ("cut short" if short else "read whole"))
        lines = sources.read_file(write(root, "cut.jsonl", "".join(f'{{"n":{i}}}\n' for i in range(5))))
        array = sources.read_file(write(root, "cut.json", "[" + ",".join(f'{{"n":{i}}}' for i in range(5)) + "]"))
        check(len(lines.rows) == len(array.rows) == count and lines.truncated is array.truncated is short, f"JSONL and JSON likewise with a limit of {count}")
    sources.MAX_ROWS = limits[1]
    sources.MAX_DOCUMENT_BYTES = 10
    check("single JSON document larger than 96 MiB" in refused(lambda: sources.read_file(root / "cut.json")), "a JSON document over its limit is refused")
    sources.MAX_DOCUMENT_BYTES = limits[2]

    big = root / "big.csv"
    filler = "x" * 400
    rows = 260_000 if os.environ.get("AIGYM_BIG_SOURCE_CHECK") else 20_000
    with open(big, "w", encoding="utf-8", newline="") as stream:
        stream.write("prompt,response,topic\n")
        for i in range(rows):
            stream.write(f"Question {i} {filler},\"Answer, {i}\",topic-{i % 7}\n")
    table = sources.read_file(big)
    check(len(table.rows) == rows and not table.truncated and table.rows[-1][1] == f"Answer, {rows - 1}", f"a CSV of {rows:,} rows is read whole")

    # Too little memory is refused with a reason, before the work and during it.
    try:
        capacity.free = lambda: capacity.RESERVE + (1 << 20)
        check(refused(lambda: sources.read_file(big)) == f"big.csv needs about {capacity.size(big.stat().st_size * capacity.OPEN_FACTOR)} of memory, "
              "and 1 MB is available. Close other apps, stop a running model, or split the file.", "a file that would not fit in memory is refused before it is read")
        check(refused(lambda: datasets.import_jsonl(big)).startswith("big.csv needs about "), "so is an import")
        looks = []

        def running_out() -> int:
            looks.append(1)
            return 0 if len(looks) > 2 else 64 << 30
        capacity.free = running_out
        check(refused(lambda: sources.read_file(big)) == "Reading big.csv was stopped because this computer is almost out of memory. "
              "Close other apps, stop a running model, or use a smaller file.", "reading stops with a reason when memory runs low")
        capacity.free = lambda: 0
        mapping = sources.detect(table, sources.profile(table))[0]
        check(refused(lambda: sources.convert(table, mapping)).startswith("Turning rows into conversations was stopped"), "so does the conversion")
        check(refused(lambda: sources.check([Example(f"e{i}", (Message("user", f"q{i}"), Message("assistant", "a"))) for i in range(9000)], CheckOptions()))
              .startswith("The check was stopped"), "so does the check")
        saved_root = root / "full"
        (saved_root / "datasets").mkdir(parents=True)
        (saved_root / "datasets" / "x.json").write_text("{" + " " * (1 << 20) + "}")
        skipped = datasets.load(saved_root)[1]
        check(len(skipped) == 1 and skipped[0].reason.startswith("This dataset needs about 3 MB of memory, and 0 MB is available.")
              and (saved_root / "datasets" / "x.json").exists(), "a saved dataset that does not fit is skipped with the reason and left on disk")
    finally:
        capacity.free = capacity.read_free
    check(capacity.read_free() > 0 and capacity._cgroup_free(root / "none", root / "none") == capacity.UNLIMITED, "free memory that cannot be read is unlimited")
    group = root / "cgroup" / "a" / "b"
    group.mkdir(parents=True)
    for folder, limit, used in ((group, "max", 1), (group.parent, "1000", 900)):
        (folder / "memory.max").write_text(limit + "\n")
        (folder / "memory.current").write_text(str(used))
    (group.parent / "memory.stat").write_text("anon 1\ninactive_file 300\n")
    (root / "membership").write_text("0::/a/b\n")
    check(capacity._cgroup_free(root / "cgroup", root / "membership") == 400, "a control group's limit counts, also a parent's, less the file cache it can drop")
    try:
        capacity.require_disk(root / "not" / "there", 1 << 62)
        check(False, "a full disk is refused")
    except OSError as error:
        check(str(error).startswith("This needs about ") and str(error).endswith("Nothing was saved."), "a full disk is refused before saving")
    check(capacity.explain(MemoryError()).startswith("This computer ran out of memory"), "running out of memory has words")

    # Every step can be stopped.
    many = [Example(f"e{i}", (Message("user", f"q{i}"), Message("assistant", "a"))) for i in range(2000)]
    stopped = threading.Event()
    stopped.set()
    for label, work in (("reading", lambda: sources.read_file(big, stopped)), ("reading again", lambda: sources.read_delimited(big, ",", False, stopped)),
                        ("converting", lambda: sources.convert(table, mapping, stopped)), ("checking", lambda: sources.check(many, CheckOptions(), None, stopped))):
        try:
            work()
            check(False, label + " can be stopped")
        except web.Cancelled:
            check(True, label + " can be stopped")
    big.unlink()

    # Encodings are streamed: byte order marks, characters and line ends across buffer edges, and old-Mac line ends.
    long = "é" * 70000 + "😀 \"x\""
    for codec, mark, label in (("utf-16-le", b"\xff\xfe", "UTF-16"), ("utf-16-be", b"\xfe\xff", "UTF-16"), ("utf-8", b"\xef\xbb\xbf", "UTF-8"), ("utf-8", b"", "UTF-8")):
        path = root / "wide.csv"
        path.write_bytes(mark + ('prompt,response\r\n"' + long.replace('"', '""') + '",b\rc,d\n').encode(codec))
        read = sources.read_file(path)
        check(read.encoding == label and read.columns == ["prompt", "response"] and [list(r) for r in read.rows] == [[long, "b"], ["c", "d"]],
              f"a streamed {codec} file {'with' if mark else 'without'} a mark keeps every character")
    path = root / "latin.csv"
    path.write_bytes(b"prompt,response\n" + b"a,b\n" * 400_000 + b"caf\xe9,c\n")
    read = sources.read_file(path)
    check(read.encoding == "Latin-1" and read.rows[-1] == ("café", "c") and len(read.rows) == 400_001, "a byte that is not UTF-8 late in a file makes it Latin-1")
    quotes = 'a,b\n"' + '""' * (1 << 20) + '",c\r' + "d,e\r" * 300_000
    read = sources.read_file(write(root, "quotes.csv", quotes))
    check(len(read.rows) == 300_001 and read.rows[0][0] == '"' * (1 << 20) and read.rows[-1] == ("d", "e"), "quotes and line ends that meet a buffer's edge are read together")

    # One huge entity beside many small ones: the deal is the same, and does not go round the emptied ones again and again.
    skewed = [Example("huge", (Message("user", f"h{i}"), Message("assistant", "a"))) for i in range(30_000)]
    skewed += [Example(f"small {i}", (Message("user", f"s{i}"), Message("assistant", "a"))) for i in range(30_000)]
    started = time.monotonic()
    report = sources.check(skewed, CheckOptions(keep=50_000))
    check(report.entities == 30_001 and sum(x.entity == "huge" for x in report.examples) == 20_000 and time.monotonic() - started < 60,
          "sampling with one huge entity takes every small one and fills up from it")
    check(not hasattr(many[0], "__dict__") and not hasattr(many[0].messages[0], "__dict__"), "conversations and messages carry no dictionary")


def token_checks(root: Path) -> None:
    """DatasetTokens: the statistics and the run of Count-Tokens.py, here with a stand-in script for the tokenizer."""
    lengths = tokens.TokenLengths((10, 400, 30, 2048, 2049, 5000, 120, 90, 60, 75))
    check(lengths.median == 120 and lengths.percentile95 == 5000 and lengths.longest == 5000 and lengths.over(2048) == 2
          and sum(lengths.histogram(24)) == 10 and lengths.histogram(24)[0] == 6 and lengths.histogram(24)[23] == 1,
          "token lengths give the median, 95th percentile, longest, how many are over a length and a histogram")
    check(tokens.TokenLengths(()).median == 0 and tokens.TokenLengths(()).histogram(4) == [0, 0, 0, 0], "no conversations give empty token statistics")
    check(tokens.TRAINING_LENGTHS == (512, 1024, 2048, 4096), "the training lengths are Training lab's")
    examples = [Example("a", (Message("user", "Hi"), Message("assistant", "Hello there")))] * 3
    model = root / "base-model"
    model.mkdir()
    stand_in = root / "Count-Tokens.py"
    stand_in.write_text("\n".join([
        "import argparse, json, sys",
        "p = argparse.ArgumentParser()",
        "for a in ('--base', '--input', '--output'): p.add_argument(a)",
        "args = p.parse_args()",
        "lines = [json.loads(l) for l in open(args.input, encoding='utf-8') if l.strip()]",
        "if lines[0]['messages'][0]['content'] == 'fail': print('first\\nValueError: no chat template', file=sys.stderr); sys.exit(1)",
        "json.dump({'counts': [sum(len(m['content']) for m in x['messages']) for x in lines]}, open(args.output, 'w'))"]) + "\n", encoding="utf-8")
    counted = tokens.count(sys.executable, stand_in, str(model), examples)
    check(counted.counts == (13, 13, 13), "Count-Tokens.py runs with the training Python and gives one count per conversation, in order")
    try:
        tokens.count(sys.executable, stand_in, str(model), [Example("a", (Message("user", "fail"), Message("assistant", "x")))])
        check(False, "a failed count")
    except datasets.DatasetError as error:
        check(str(error) == "Tokens could not be counted. ValueError: no chat template", "a failed count shows Python's last error line")
    for python, base, words in (("", str(model), "Set up Python in Training lab first"), (sys.executable, str(root / "missing"), "Choose a local Transformers base model")):
        try:
            tokens.count(python, stand_in, base, examples)
            check(False, words)
        except datasets.DatasetError as error:
            check(str(error).startswith(words), f"counting without {'Python' if not python else 'a base model'} says what to set up in Training lab")


def main() -> None:
    golden()
    with tempfile.TemporaryDirectory() as scratch:
        behaviours(Path(scratch))
    with tempfile.TemporaryDirectory() as scratch:
        token_checks(Path(scratch))
    print(f"{checks} source checks passed")


if __name__ == "__main__":
    main()
