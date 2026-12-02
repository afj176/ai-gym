"""Enrich a dataset with a local model: rewrite the opening user message of training conversations in new words,
keep the replies as they are, filter what comes back, and save the result as a new dataset.

Mirrors windows/src/AiGym/DatasetEnrich.cs. Held-out conversations are never used as seeds, and every new row keeps
its seed's entity, so the split stays clean. The model is a saved connection called through the streaming chat contract.
"""
from __future__ import annotations

import json
import math
import re
import threading
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Callable, Iterable

from . import connections, datasets, netjson, sources, store
from .datasets import DatasetError

MAX_PER_CONVERSATION = 5
MAX_CONVERSATIONS = 5000
TRIAL_SIZE = 20
RECIPE = "rewrite-opening-user-message"
DEFAULT_INSTRUCTIONS = ("Rewrite the message the way a different person might say it. Vary length, tone and wording. Keep every fact "
                        "the same (names, products, amounts, error messages). Do not add details the reply does not cover.")

# ask(messages, max_tokens) -> the model's answer text. messages are {"role","content"} dicts.
Ask = Callable[[list[dict], int], str]


@dataclass(frozen=True)
class Options:
    instructions: str = ""
    per_conversation: int = 2
    conversations: int = 500
    seed: str = "42"
    grade: bool = True


@dataclass
class Item:
    """One rewrite the model wrote, with what the filters decided. keep can be changed by the reviewer."""
    source: int
    original: str
    rewrite: str
    # "Kept", "Near-copy", "Low score", "No score" or "Not usable".
    status: str
    reason: str = ""
    score: int | None = None
    keep: bool = field(default=False)


def _hash(text: str) -> str:
    return store.sha256_hex(text)


def _word_char(ch: str) -> bool:
    # [\p{L}\p{Nd}] on a UTF-16 code unit: a character outside the BMP is two surrogates, neither a letter.
    return sources._letter_or_digit(ch)  # noqa: SLF001


def normal(text: str) -> str:
    """Lower case with every run of characters that are not letters or digits as one space."""
    if text.isascii():
        return " ".join(sources._ASCII_LETTERS.findall(text)).lower()  # noqa: SLF001
    return "".join([sources._lower_char(ch) for ch in " ".join(sources._letters().findall(text))])  # noqa: SLF001


def similarity(a: str, b: str) -> float:
    """Share of words two texts have in common, from 0 to 1, ignoring case and punctuation."""
    x, y = set(normal(a).split()), set(normal(b).split())
    if not x or not y:
        return 1.0 if len(x) == len(y) else 0.0
    shared = len(x & y)
    return shared / (len(x) + len(y) - shared)


def instructions_of(options: Options) -> str:
    return DEFAULT_INSTRUCTIONS if datasets.is_blank(options.instructions) else sources.trim(options.instructions)


def user_turn(example: datasets.Example) -> int:
    return next((i for i, m in enumerate(example.messages) if m.role == "user"), -1)


def _messages_hash(example: datasets.Example) -> str:
    return _hash(netjson.dumps([m.to_json() for m in example.messages]))


def seeds(data: datasets.Dataset, options: Options) -> list[int]:
    """The conversations to rewrite, as indexes into the dataset: training side only, never generated rows,
    ordered by a hash of the seed so the same choice is made every time."""
    def order() -> list[int]:
        held = datasets.held_out(data)
        chosen = [i for i, x in enumerate(data.examples) if x.entity not in held and x.origin != "generated" and user_turn(x) >= 0]
        chosen.sort(key=lambda i: _hash(options.seed + "\n" + _messages_hash(data.examples[i])))
        return chosen[:MAX_CONVERSATIONS]
    # The screen asks at every change of a setting, and only the number asked for changes.
    return data.fact("seeds " + options.seed, order)[:min(max(options.conversations, 1), MAX_CONVERSATIONS)]


def questions(data: datasets.Dataset) -> frozenset[str]:
    """The normalised opening messages of the whole dataset, worked out once however many conversations are rewritten."""
    return data.fact("questions", lambda: frozenset(normal(x.messages[user_turn(x)].content) for x in data.examples if user_turn(x) >= 0))


_FENCE = re.compile(r"^```[a-zA-Z]*\s*|\s*```$")
_BULLET = re.compile(r"^(?:[-*•]\s+|\d{1,2}[.):]\s+)")


def lines(answer: str) -> list[str]:
    """The lines of a model's answer as separate rewrites: a JSON list of strings, or one per line without bullets or numbers."""
    text = _FENCE.sub("", answer.strip()).strip()
    if text.startswith("["):
        try:
            value = json.loads(text)
            if isinstance(value, list):
                return [x.strip() for x in value if isinstance(x, str) and x.strip()]
        except ValueError:
            pass
    found = []
    for line in text.split("\n"):
        line = _BULLET.sub("", line.strip()).strip().strip('"“”').strip()
        if line:
            found.append(line)
    return found


_HEADING = re.compile(r"^(the )?(reply|response|answer|rewrite)s?\b.*:\s*$", re.IGNORECASE)
_SCORE = re.compile(r"\"score\"\s*:\s*\"?([1-5])")
_BARE_SCORE = re.compile(r"^([1-5])\b")
_REASON = re.compile(r"\"reason\"\s*:\s*\"((?:[^\"\\]|\\.)*)\"")


def _unescape(text: str) -> str:
    try:
        return json.loads('"' + text + '"')
    except ValueError:
        return text


def _percent(value: float) -> str:
    # .NET's "0" format rounds half away from zero.
    return str(int(math.floor(value * 100 + 0.5)))


def rewrite(data: datasets.Dataset, chosen: list[int], options: Options, ask: Ask, progress: Callable[[int, int], None] | None = None,
            cancelled: threading.Event | None = None, already_written: Iterable[str] | None = None) -> list[Item]:
    """Asks the model for rewrites of each seed's opening user message, then filters them: unusable text, near-copies
    (of the original, of any message already in the dataset, or of another rewrite), and, when grading is on,
    anything the model itself scores below 4 of 5 for keeping the same meaning and facts."""
    per = min(max(options.per_conversation, 1), MAX_PER_CONVERSATION)
    instructions = instructions_of(options)
    existing = questions(data)
    known = {normal(text) for text in already_written or []}
    items: list[Item] = []
    for done, index in enumerate(chosen):
        if cancelled is not None and cancelled.is_set():
            raise InterruptedError("Stopped.")
        if progress:
            progress(done, len(chosen))
        example = data.examples[index]
        turn = user_turn(example)
        original = example.messages[turn].content
        reply = next((m.content for m in example.messages[turn + 1:] if m.role == "assistant"), "")
        # The reply goes in the system message as background only. Placed next to the message, models tend to rewrite or quote it instead.
        system = (f"You write alternative versions of a person's message for a training dataset. {instructions} "
                  f"Rewrite only the person's message, never the reply, and do not answer it. Reply with exactly {per} rewrite{'' if per == 1 else 's'} "
                  "as a JSON array of strings, and nothing else."
                  + (f"\n\nBackground only, do not rewrite or quote it: this message was answered with:\n{reply}" if reply else ""))
        limit = min(max(per * (netjson.utf16_length(original) // 2 + 96), 128), 2048)
        answer = ask([{"role": "system", "content": system}, {"role": "user", "content": original}], limit)
        for text in lines(answer)[:per]:
            def item(status: str, reason: str = "", score: int | None = None, text: str = text) -> Item:
                return Item(index, original, text, status, reason, score, status == "Kept")
            plain = normal(text)
            if not plain or netjson.utf16_length(text) > 32000:
                items.append(item("Not usable", "The model returned no usable text."))
                continue
            if reply and (similarity(reply, text) >= 0.6 or _HEADING.search(text)):
                items.append(item("Not usable", "The model copied the reply or wrote a heading instead of a rewrite."))
                continue
            same = similarity(original, text)
            if same >= 0.9:
                items.append(item("Near-copy", f"{_percent(same)}% the same words as the original."))
                continue
            if plain in known or plain in existing:
                items.append(item("Near-copy", "The same as a message already in the dataset or another rewrite."))
                continue
            known.add(plain)
            if not options.grade:
                items.append(item("Kept"))
                continue
            verdict = ask([
                # Only the two messages are compared. A reply that answers the original badly would otherwise sink every rewrite of it.
                {"role": "system", "content": "You compare a rewritten message with the original for a training dataset. Score it from 1 to 5. "
                    "5: the same request and every fact (names, numbers, products, problems), in different words. "
                    "4: the same request and facts, with only tone, filler or wording changed. "
                    "3: adds or leaves out a minor detail. 2: changes or invents a fact. 1: asks for something different. "
                    "Different wording, length, tone or typos are expected and never lower the score. Reply with only JSON: "
                    "{\"score\": 1-5, \"reason\": \"one short sentence in your own words\"}."},
                {"role": "user", "content": f"Original:\n{original}\n\nRewrite:\n{text}"},
            ], 160)
            match = _SCORE.search(verdict) or _BARE_SCORE.search(verdict.strip())
            why = _REASON.search(verdict)
            reason = _unescape(why.group(1)) if why else ""
            if not match:
                known.discard(plain)
                items.append(item("No score", "The model's check could not be read."))
                continue
            score = int(match.group(1))
            if score < 4:
                known.discard(plain)
            items.append(item("Kept" if score >= 4 else "Low score", reason, score))
    if progress:
        progress(len(chosen), len(chosen))
    return items


def build(data: datasets.Dataset, items: Iterable[Item], name: str) -> datasets.Dataset:
    """The original conversations followed by one new conversation per kept rewrite, marked as generated."""
    added = []
    for item in items:
        if not item.keep:
            continue
        source = data.examples[item.source]
        turn = user_turn(source)
        messages = tuple(datasets.Message(m.role, sources.trim(item.rewrite), m.weight) if i == turn else m for i, m in enumerate(source.messages))
        added.append(datasets.Example(source.entity, messages, "generated"))
    if not added:
        raise DatasetError("No rewrites are marked to keep.")
    rows = tuple(data.examples) + tuple(added)
    if len(rows) > datasets.MAX_EXAMPLES:
        raise DatasetError(f"The result would hold more than {datasets.MAX_EXAMPLES:,} conversations. Keep fewer rewrites.")
    name = sources.trim(name)
    if not 0 < netjson.utf16_length(name) <= 120 or any(ch in sources._INVALID_NAME for ch in name):  # noqa: SLF001
        raise DatasetError('Give the dataset a name of up to 120 characters without \\ / : * ? " < > |.')
    source_hash = _hash(data.source_hash + "\n" + _hash(netjson.dumps([x.to_json() for x in added])))
    # A held-out list of the user's own is carried over: new rows keep their seed's entity, which is never on it.
    return datasets.Dataset(str(uuid.uuid4()), name, datetime.now(timezone.utc), source_hash, rows, datasets.content_hash(rows),
                            held_out=list(data.held_out) if data.held_out is not None else None)


def save(root: str | Path, original: datasets.Dataset, enriched: datasets.Dataset, options: Options, model: str, items: list[Item]) -> None:
    """Saves the enriched dataset beside a record of which model wrote its new rows, and how."""
    datasets.save(Path(root), enriched)
    filtered: dict[str, int] = {}
    for item in items:
        if item.status != "Kept":
            filtered[item.status] = filtered.get(item.status, 0) + 1
    store.atomic_json(Path(root) / "datasets" / f"{enriched.id}.source", {
        "Version": 1,
        "Kind": "ai-gym-dataset-enrichment",
        "DatasetId": enriched.id,
        "From": {"Id": original.id, "Name": original.name, "ContentHash": original.content_hash},
        "Recipe": RECIPE,
        "Model": model,
        "Instructions": instructions_of(options),
        "PerConversation": options.per_conversation,
        "Seed": options.seed,
        "Grade": options.grade,
        "Written": len(items),
        "Kept": sum(1 for x in items if x.keep),
        "Filtered": filtered,
    })


def asker(connection: connections.Connection, key: str, cancelled: threading.Event | None = None) -> Ask:
    """Sends chat messages to the chosen local model through the streaming chat contract and returns its answer text."""
    def ask(messages: list[dict], max_tokens: int) -> str:
        text: list[str] = []
        limit = connections.fit_output(connection, key, messages, max_tokens)
        answer = connections.stream_chat(connection, key, messages, limit, text.append, cancelled)
        if answer.observed_model is not None and answer.observed_model != connection.model:
            raise connections.ChatError("The answer came from a different model than the one selected.")
        return "".join(text)
    return ask
