"""Datasets: import JSONL, review every example and the entity split, approve, export a bundle."""
from __future__ import annotations

from pathlib import Path

from gi.repository import Gio, GLib, Gtk

from .. import datasets, store, training
from .common import (Notice, Pose, box, button, card, clear, dropdown, empty_state, eyebrow, heading, muted, page, pill,
                     row, run_async, spacer, tile)


def build(window):
    notice = Notice()
    state = {"saved": [], "current": None, "held": set(), "index": 0, "filter": 0, "exporting": False}

    listbox = Gtk.ListBox(selection_mode=Gtk.SelectionMode.SINGLE)
    listbox.add_css_class("boxed-list")
    import_button = button("Import JSONL", primary=True)
    fmt = muted("Each line needs an entity and role/content messages ending in an assistant response. "
                "Entity groups stay together in the deterministic 80/20 split.", small=True)
    left = card(heading("Saved datasets", 18), import_button, listbox, fmt)
    left.set_size_request(300, -1)
    left.set_valign(Gtk.Align.START)

    name = heading("", 22)
    imported = muted("", small=True)
    examples_tile, examples_value = tile("Examples")
    entities_tile, entities_value = tile("Entities")
    held_tile, held_value = tile("Held-out entities")
    fingerprint = muted("", small=True)
    fingerprint.set_selectable(True)
    tiles = row(examples_tile, entities_tile, held_tile)
    for t in (examples_tile, entities_tile, held_tile):
        t.set_hexpand(True)
    split_bar = row(spacing=4)
    split_note = muted("", small=True)
    summary = card(eyebrow("Selected dataset"), name, imported, tiles, split_bar, split_note, fingerprint)

    filter_box = dropdown(["All examples", "Training", "Held out"])
    filter_box.set_hexpand(False)
    counter = muted("")
    split_pill = Gtk.Box()
    entity = muted("", small=True)
    messages = box(spacing=8)
    previous = button("Previous")
    following = button("Next")
    examples_card = card(eyebrow("Step 2"), heading("Review the examples", 18),
                         muted("Page through every conversation. Held-out entities never appear in the training split."),
                         row(filter_box, spacer(), counter), row(split_pill, entity), messages, row(previous, following))

    approve = Gtk.CheckButton(label="I reviewed these examples and the split. Export them for training.")
    export_button = button("Export training bundle", primary=True)
    celebrate = Pose("datasets.exported", 144)
    celebrate.set_visible(False)
    celebrate.set_halign(Gtk.Align.END)
    export_note = muted("Writes train.jsonl, evaluation.jsonl and a SHA-256 manifest into a new folder. Existing bundles are never overwritten.", small=True)
    export_card = card(eyebrow("Step 3"), heading("Approve and export", 18), approve, row(export_button, spacer(), celebrate), export_note)

    detail = box(summary, examples_card, export_card, spacing=14)
    detail.set_hexpand(True)
    empty, empty_art, empty_title, empty_body = empty_state("datasets.empty", "Bring some conversations",
                                                           "Import a JSONL file to see its examples, the train / held-out split and its fingerprint here.")
    empty_card = card(empty)
    empty_card.set_hexpand(True)
    right = box(detail, empty_card, spacing=14)
    right.set_hexpand(True)
    content = box(notice, row(left, right, spacing=16), spacing=12)

    def visible_examples():
        data = state["current"]
        if data is None:
            return []
        held = state["held"]
        choice = state["filter"]
        return [x for x in data.examples if choice == 0 or (x.entity in held) == (choice == 2)]

    def show_example() -> None:
        items = visible_examples()
        clear(messages)
        if not items:
            counter.set_text("No examples in this split")
            split_pill.set_visible(False)
            entity.set_text("")
            previous.set_sensitive(False)
            following.set_sensitive(False)
            return
        state["index"] = max(0, min(state["index"], len(items) - 1))
        example = items[state["index"]]
        counter.set_text(f"Example {state['index'] + 1:,} of {len(items):,}")
        clear(split_pill)
        split_pill.append(pill("Held out", "heldout") if example.entity in state["held"] else pill("Training", "accent"))
        split_pill.set_visible(True)
        entity.set_text(f"Entity · {example.entity}")
        for message in example.messages:
            text = Gtk.Label(label=message.content, xalign=0, wrap=True, selectable=True)
            text.set_wrap_mode(2)
            messages.append(box(eyebrow(message.role), text, spacing=4, css="gym-message"))
        previous.set_sensitive(state["index"] > 0)
        following.set_sensitive(state["index"] < len(items) - 1)

    def update_actions() -> None:
        export_button.set_sensitive(state["current"] is not None and approve.get_active() and not state["exporting"])

    def show_dataset(data) -> None:
        state["current"] = data
        celebrate.set_visible(False)
        detail.set_visible(data is not None)
        empty_card.set_visible(data is None)
        if data is None:
            none_saved = not state["saved"]
            empty_title.set_text("Bring some conversations" if none_saved else "Choose a dataset")
            empty_body.set_text("Import a JSONL file to see its examples, the train / held-out split and its fingerprint here." if none_saved
                                else "Select a saved dataset on the left to review its examples and split.")
            empty_art.set_moment("datasets.empty" if none_saved else "datasets.choose")
            update_actions()
            return
        held = datasets.held_out(data)
        state.update(held=held, index=0)
        held_examples = sum(1 for x in data.examples if x.entity in held)
        name.set_text(data.name)
        imported.set_text("Imported " + data.imported.astimezone().strftime("%d %b %Y, %H:%M"))
        examples_value.set_text(f"{len(data.examples):,}")
        entities_value.set_text(f"{data.entities:,}")
        held_value.set_text(f"{len(held):,}")
        clear(split_bar)
        train_part = Gtk.Box(css_classes=["gym-split-train"], hexpand=True)
        held_part = Gtk.Box(css_classes=["gym-split-held"], hexpand=True)
        train_part.set_size_request(max(20, 400 * (len(data.examples) - held_examples) // len(data.examples)), 10)
        held_part.set_size_request(max(20, 400 * held_examples // len(data.examples)), 10)
        split_bar.append(train_part)
        split_bar.append(held_part)
        split_note.set_text(f"{len(data.examples) - held_examples:,} training · {held_examples:,} held out. {len(held):,} of {data.entities:,} entities are held out: "
                            "the first ceil(20%) in SHA-256 order. An entity's examples always stay on one side.")
        fingerprint.set_text(f"Source SHA-256 {data.source_hash}")
        approve.set_active(False)
        show_example()
        update_actions()

    def fill(result) -> None:
        saved, skipped = result
        state["saved"] = sorted(saved, key=lambda d: d.imported, reverse=True)
        current_id = state["current"].id if state["current"] else None
        clear(listbox)
        selected_row = None
        for data in state["saved"]:
            item = Gtk.ListBoxRow()
            item.data = data
            item.set_child(box(heading(data.name, 14), muted(f"{len(data.examples):,} examples · {data.entities:,} entities", small=True), spacing=2))
            listbox.append(item)
            if data.id == current_id:
                selected_row = item
        if skipped:
            notice.show("Some saved datasets could not be read and were left on disk: " + "; ".join(f"{s.file} ({s.reason})" for s in skipped), "warn")
        if selected_row is not None:
            listbox.select_row(selected_row)
        else:
            show_dataset(None)

    def refresh() -> None:
        run_async(lambda: datasets.load(store.root()), fill, lambda e: notice.show(str(e), "error"))

    def selected(_box, item) -> None:
        if item is not None and (state["current"] is None or item.data.id != state["current"].id):
            show_dataset(item.data)

    listbox.connect("row-selected", selected)

    def import_from(path: Path) -> None:
        def work():
            data = datasets.import_jsonl(path)
            datasets.save(store.root(), data)
            return data

        def done(data) -> None:
            state["current"] = data
            notice.show(f"Imported {len(data.examples):,} examples from {path.name}. Review them before approving export.", "success")
            empty_art.set_moment("datasets.imported")
            refresh()

        def failed(error) -> None:
            notice.show(str(error), "error")
            empty_art.set_moment("datasets.issues" if isinstance(error, datasets.DatasetError) else "error")
        run_async(work, done, failed)

    def choose_file() -> None:
        dialog = Gtk.FileDialog(title="Import JSONL conversations")
        filters = Gio.ListStore.new(Gtk.FileFilter)
        jsonl = Gtk.FileFilter(name="JSONL conversations")
        jsonl.add_pattern("*.jsonl")
        filters.append(jsonl)
        dialog.set_filters(filters)

        def picked(d, result) -> None:
            try:
                file = d.open_finish(result)
            except GLib.Error:
                return
            if file and file.get_path():
                import_from(Path(file.get_path()))
        dialog.open(window, None, picked)

    def export() -> None:
        data = state["current"]
        dialog = Gtk.FileDialog(title="Choose where to create the bundle folder")

        def picked(d, result) -> None:
            try:
                folder = d.select_folder_finish(result)
            except GLib.Error:
                return
            safe = "".join(ch if ch.isalnum() or ch in "-_" else "-" for ch in data.name)[:40] or "dataset"
            parent = Path(folder.get_path())
            target = parent / f"ai-gym-bundle-{safe}"
            suffix = 2
            while target.exists():
                target = parent / f"ai-gym-bundle-{safe}-{suffix}"
                suffix += 1
            state["exporting"] = True
            update_actions()

            def work():
                path = datasets.export(data, target)
                training.remember_bundle(data.name, path)
                return path

            def done(path) -> None:
                state["exporting"] = False
                update_actions()
                celebrate.set_visible(True)
                notice.show(f"Exported a verified bundle to {path}. Open Training lab to use it.", "success")

            def failed(error) -> None:
                state["exporting"] = False
                update_actions()
                notice.show(str(error), "error")
            run_async(work, done, failed)
        dialog.select_folder(window, None, picked)

    import_button.connect("clicked", lambda *_: choose_file())
    export_button.connect("clicked", lambda *_: export())
    approve.connect("toggled", lambda *_: update_actions())
    filter_box.connect("notify::selected", lambda w, _p: (state.update(filter=w.get_selected(), index=0), show_example()))
    previous.connect("clicked", lambda *_: (state.update(index=state["index"] - 1), show_example()))
    following.connect("clicked", lambda *_: (state.update(index=state["index"] + 1), show_example()))
    window.refreshers["import-dataset"] = import_from
    window.demo["Datasets"] = lambda: listbox.get_row_at_index(0) and listbox.select_row(listbox.get_row_at_index(0))
    show_dataset(None)
    return page("Datasets", "Import conversations, review the split and export a training bundle.", content), refresh
