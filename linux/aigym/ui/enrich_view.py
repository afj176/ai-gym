"""Enrich with AI: a local chat model rewrites the opening user message of training conversations.

The work is done by aigym.enrich; this file is only the screen. The result is saved as a new dataset.
Mirrors windows/src/AiGym/MainWindow.GymEnrich.cs.
"""
from __future__ import annotations

import threading
from types import SimpleNamespace
from typing import Callable

from gi.repository import GLib, Gtk

from .. import capacity, connections, datasets, enrich, store
from .common import box, button, card, clear, dropdown, eyebrow, heading, muted, pill, row, run_async, set_dropdown, tint
from .lab_page import chat_choices

SHOWN = 200


def _clip(text: str) -> str:
    return text[:600] + "…" if len(text) > 600 else text


def _text_block(title: str, text: str) -> Gtk.Box:
    label = Gtk.Label(label=_clip(text), xalign=0, wrap=True, selectable=True)
    label.set_wrap_mode(2)
    label.set_width_chars(16)
    label.set_max_width_chars(40)
    return box(eyebrow(title), label, spacing=2)


def build(window: Gtk.Window, notify: Callable[[str, str], None], saved: Callable[[datasets.Dataset], None],
          closed: Callable[[], None]) -> SimpleNamespace:
    """The Enrich view. saved(dataset) runs after the new dataset is saved, closed() when the view is left."""
    state = {"data": None, "seeds": [], "next": 0, "models": [], "running": False, "building": False, "ask": None, "generation": 0, "ready": False, "saving": False}
    items: list[enrich.Item] = []
    stop = threading.Event()

    title = heading("", 22)
    model = dropdown([""])
    model.set_hexpand(False)
    model.set_size_request(420, -1)
    model_note = muted("", small=True)
    instructions = Gtk.TextView(wrap_mode=Gtk.WrapMode.WORD_CHAR, top_margin=8, bottom_margin=8, left_margin=8, right_margin=8)
    instructions.set_size_request(-1, 96)
    instructions.add_css_class("card")
    per = Gtk.SpinButton.new_with_range(1, enrich.MAX_PER_CONVERSATION, 1)
    per.set_value(2)
    count = Gtk.SpinButton.new_with_range(1, enrich.MAX_CONVERSATIONS, 50)
    count.set_value(500)
    for spin in (per, count):
        spin.set_halign(Gtk.Align.START)
        spin.set_size_request(160, -1)
    grade = Gtk.CheckButton(label="Let the model score each rewrite, and keep only 4 or 5 out of 5", active=True)
    plan = muted("", small=True)

    def captioned(caption: str, widget: Gtk.Widget) -> Gtk.Box:
        return box(muted(caption, small=True), widget, spacing=4)
    held_note = tint(muted("Held-out stays clean. Only training conversations are rewritten, and each new row keeps its conversation's entity, "
                           "so nothing the model writes can reach the side you test on. Check the writer model's licence too: some limit "
                           "training other models on their output.", small=True))
    settings = card(eyebrow("Step 1"), heading("More ways to ask", 18),
                    muted("The model rewrites the first user message of training conversations in new words. Replies stay exactly as they are."),
                    box(captioned("Writer model", model), model_note, spacing=4),
                    captioned("Instructions for the rewrites", instructions),
                    row(captioned("Rewrites for each conversation", per), captioned("Conversations to rewrite", count), spacing=14),
                    grade, plan, held_note, spacing=12)

    trial = button(f"Try {enrich.TRIAL_SIZE} first", primary=True)
    rest = button("Run the rest")
    stop_button = button("Stop")
    progress = Gtk.ProgressBar(valign=Gtk.Align.CENTER)
    progress.set_size_request(220, -1)
    progress.set_visible(False)
    status = muted("", small=True)
    status.set_valign(Gtk.Align.CENTER)
    status.set_hexpand(True)
    actions = row(trial, rest, stop_button, progress, status, spacing=10)

    summary = heading("", 14)
    filter_box = dropdown(["Show all", "Kept", "Filtered"])
    filter_box.set_hexpand(False)
    filter_box.set_size_request(140, -1)
    listing = box(spacing=10)
    list_note = muted("", small=True)
    results = card(eyebrow("Step 2"), heading("Review what the model wrote", 18), row(filter_box, summary, spacing=12), listing, list_note, spacing=12)
    results.set_visible(False)

    name = Gtk.Entry(max_length=120, hexpand=True)
    save = button("Save as a new dataset", primary=True)
    cancel = button("Cancel")
    save_reason = muted("", small=True)
    save_reason.set_valign(Gtk.Align.CENTER)
    save_reason.set_hexpand(True)
    save_card = card(captioned("Name of the new dataset", name), row(save, cancel, save_reason, spacing=10),
                     muted("The original dataset is not changed. New rows are marked as generated, and the dataset opens in Step 2 for the usual review.",
                           small=True), spacing=12)

    view = box(box(eyebrow("Enrich with AI"), title, spacing=2), settings, actions, results, save_card, spacing=16)
    view.set_hexpand(True)

    def instructions_text() -> str:
        buffer = instructions.get_buffer()
        return buffer.get_text(buffer.get_start_iter(), buffer.get_end_iter(), False)

    def options() -> enrich.Options:
        return enrich.Options(instructions_text(), int(per.get_value()), int(count.get_value()), "42", grade.get_active())

    def chosen_model() -> connections.Connection | None:
        index = model.get_selected()
        return state["models"][index] if 0 <= index < len(state["models"]) else None

    def update_actions() -> None:
        data, running = state["data"], state["running"] or state["saving"]
        ready = state["ready"] and data is not None and chosen_model() is not None and not running
        trial.set_sensitive(ready and not items)
        rest.set_sensitive(ready and bool(items) and state["next"] < len(state["seeds"]))
        stop_button.set_sensitive(running)
        kept = sum(1 for x in items if x.keep)
        save.set_sensitive(not running and kept > 0)
        save_reason.set_text("" if running else "Run a trial first." if not items else "No rewrites are marked to keep." if kept == 0
                             else f"{kept:,} new conversation{'' if kept == 1 else 's'} will be added to {len(data.examples) if data else 0:,}.")
        editable = not running and not items
        for widget in (model, instructions, per, count, grade):
            widget.set_sensitive(editable)
        if data is not None and not state["ready"]:
            plan.set_text("Reading the conversations…")
        elif data is not None and not running:
            chosen = options()
            planned = len(enrich.seeds(data, chosen))
            calls = planned * (1 + chosen.per_conversation if chosen.grade else 1)
            plan.set_text(f"{planned:,} training conversation{'' if planned == 1 else 's'} × {chosen.per_conversation} = up to "
                          f"{planned * chosen.per_conversation:,} new, in about {calls:,} model calls. Nothing leaves this computer."
                          + (" Start over to change these settings." if items else ""))

    def show_items() -> None:
        clear(listing)
        results.set_visible(bool(items))
        kept = sum(1 for x in items if x.keep)
        groups: dict[str, int] = {}
        for item in items:
            if item.status != "Kept":
                groups[item.status] = groups.get(item.status, 0) + 1
        summary.set_text(f"Keeping {kept:,} of {len(items):,}" + "".join(f" · {n:,} {status.lower()}" for status, n in groups.items()))
        choice = filter_box.get_selected()
        shown = [x for x in items if choice == 0 or (choice == 1) == x.keep]
        # A long run is reviewed from its first 200; the counts above cover everything.
        for item in shown[:SHOWN]:
            verdict = box(spacing=4)
            label = item.status + (f" · {item.score} of 5" if item.score is not None else "")
            tag = pill(label, "accent" if item.status == "Kept" else "warn")
            tag.set_halign(Gtk.Align.START)
            verdict.append(tag)
            if item.reason:
                reason = muted(item.reason, small=True)
                reason.set_width_chars(16)
                reason.set_max_width_chars(32)
                verdict.append(reason)
            keep = Gtk.CheckButton(label="Keep", active=item.keep)
            keep.set_tooltip_text("Keep this rewrite")

            def toggled(widget: Gtk.CheckButton, item: enrich.Item = item) -> None:
                item.keep = widget.get_active()
                GLib.idle_add(lambda: (show_items(), update_actions(), False)[2])
            keep.connect("toggled", toggled)
            verdict.append(keep)
            # Three equal columns, so every rewrite lines up with the others whatever the length of its text.
            columns = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=16, homogeneous=True, hexpand=True)
            columns.append(_text_block("Original", item.original))
            columns.append(_text_block("Rewrite", item.rewrite))
            columns.append(verdict)
            listing.append(card(columns, css="gym-tile"))
        list_note.set_text(f"Showing the first {SHOWN} of {len(shown):,}." if len(shown) > SHOWN else "")
        list_note.set_visible(len(shown) > SHOWN)

    def run(how_many: int) -> None:
        data, connection = state["data"], chosen_model()
        if data is None or connection is None or state["running"] or not state["ready"]:
            return
        chosen = options()
        if not items:
            state["seeds"] = enrich.seeds(data, chosen)
            state["next"] = 0
        batch = state["seeds"][state["next"]:state["next"] + how_many]
        if not batch:
            return
        # Parity hook (window.py): one lab operation at a time; Esc and closing stop it at the next safe point.
        if not window.begin_operation(stop.set, notify):
            return
        stop.clear()
        ask = state["ask"] or enrich.asker(connection, connections.keys.get(connection.id), stop)
        state["running"] = True
        progress.set_fraction(0)
        progress.set_visible(True)
        status.set_text(f"Rewriting {len(batch):,} conversation{'' if len(batch) == 1 else 's'}…")
        update_actions()
        finished = {"count": 0}
        generation = state["generation"]

        def work() -> None:
            # Each conversation is its own call, so stopping keeps everything written so far.
            for seed in batch:
                if stop.is_set() or state["generation"] != generation:
                    return
                earlier = [x.rewrite for x in items if x.keep]
                written = enrich.rewrite(data, [seed], chosen, ask, None, stop, earlier)
                if state["generation"] != generation:
                    return
                items.extend(written)
                state["next"] += 1
                finished["count"] += 1
                done_now = finished["count"]
                GLib.idle_add(lambda: (progress.set_fraction(done_now / len(batch)),
                                       status.set_text(f"{done_now:,} of {len(batch):,} conversations rewritten"), False)[2], priority=GLib.PRIORITY_DEFAULT)

        def end(error: Exception | None = None) -> None:
            state["running"] = False
            if state["generation"] != generation:
                progress.set_visible(False)
                update_actions()
                return
            progress.set_visible(False)
            done_count = finished["count"]
            if error is not None and not stop.is_set():
                notify(str(error), "error")
            status.set_text(("All chosen conversations are rewritten." if state["next"] >= len(state["seeds"])
                             else f"{len(state['seeds']) - state['next']:,} conversations left. Run the rest, or save what you have.")
                            if done_count == len(batch) else f"Stopped after {done_count:,}. What was written is kept.")
            show_items()
            update_actions()
        window.run_operation(work, lambda _r: end(), end)

    def reset() -> None:
        stop.set()
        state["generation"] += 1
        state.update(data=None, seeds=[], next=0, ready=False)
        items.clear()
        status.set_text("")
        show_items()

    def open_dataset(data: datasets.Dataset, models: list[connections.Connection] | None = None) -> None:
        reset()
        state["data"] = data
        title.set_text(data.name)
        name.set_text(data.name + " + rewrites")
        instructions.get_buffer().set_text(enrich.DEFAULT_INSTRUCTIONS)
        state["models"] = models if models is not None else chat_choices(connections.load())
        state["building"] = True
        set_dropdown(model, [f"{m.display_name} · {m.model}" for m in state["models"]] or ["No chat model connected"])
        model.set_selected(0)
        state["building"] = False
        model_note.set_text("No chat model is connected. Start a model or add a connection under Models & connections, then come back."
                            if not state["models"] else "A chat model you run on this computer. Stronger models write better rewrites.")
        generation = state["generation"]

        def work() -> int:
            enrich.questions(data)
            return len(enrich.seeds(data, enrich.Options(conversations=enrich.MAX_CONVERSATIONS)))

        def done(training: int) -> None:
            if state["generation"] != generation:
                return
            state["ready"] = True
            count.set_range(1, max(1, training))
            count.set_value(min(500, max(1, training)))
            update_actions()
        update_actions()
        run_async(work, done, lambda error: state["generation"] == generation and plan.set_text(capacity.explain(error)))

    def do_save() -> None:
        data, connection = state["data"], chosen_model()
        if data is None or connection is None or state["saving"]:
            return
        kept, chosen, wanted, generation = list(items), options(), name.get_text(), state["generation"]
        state["saving"] = True
        update_actions()
        save_reason.set_text("Saving…")

        def work() -> datasets.Dataset:
            enriched = enrich.build(data, kept, wanted)
            enrich.save(store.root(), data, enriched, chosen, connection.model, kept)
            return enriched

        def done(enriched: datasets.Dataset) -> None:
            state["saving"] = False
            # The view may be enriching another dataset by now.
            if state["generation"] == generation:
                reset()
            saved(enriched)

        def failed(error) -> None:
            state["saving"] = False
            update_actions()
            save_reason.set_text(capacity.explain(error))
        run_async(work, done, failed)

    trial.connect("clicked", lambda *_: run(enrich.TRIAL_SIZE))
    rest.connect("clicked", lambda *_: run(len(state["seeds"])))
    stop_button.connect("clicked", lambda *_: stop.set())
    filter_box.connect("notify::selected", lambda *_: show_items())
    model.connect("notify::selected", lambda *_: not state["building"] and update_actions())
    per.connect("value-changed", lambda *_: update_actions())
    count.connect("value-changed", lambda *_: update_actions())
    grade.connect("toggled", lambda *_: update_actions())
    cancel.connect("clicked", lambda *_: (reset(), closed()))
    save.connect("clicked", lambda *_: do_save())

    def use_ask(ask: enrich.Ask | None) -> None:
        """Use a stand-in for the model, for screenshots."""
        state["ask"] = ask

    return SimpleNamespace(view=view, open=open_dataset, reset=reset, trial=lambda: run(enrich.TRIAL_SIZE), use_ask=use_ask,
                           results_card=results, settings_card=settings, actions_row=actions)
