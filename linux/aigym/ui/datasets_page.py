"""Datasets: import JSONL or add your own files, review every example and the entity split, approve, export a bundle.

Enrich with AI (a local model writes more ways to ask) and Autopilot (Agent lab steps shown as they run) take over the
right side the same way adding a dataset does.
"""
from __future__ import annotations

import uuid
from pathlib import Path

from gi.repository import Gdk, GLib, Gtk

from .. import autopilot, capacity, datasets, sources, store, training
from . import add_dataset, enrich_view
from .common import (Notice, Pose, box, button, card, clear, dropdown, empty_state, eyebrow, heading, muted, page, pill,
                     row, run_async, spacer, tile)
from .values import value_row

DROP_WARNING = "Drop JSONL, JSON, CSV, TSV or Parquet files. Other file types are not imported."


def supported(paths: list[str]) -> list[str]:
    """The dropped files AI Gym can import; anything else is left out, as on Windows."""
    return [p for p in paths if Path(p).suffix.lower() in sources.EXTENSIONS]


def build(window):
    notice = Notice()
    state = {"saved": [], "current": None, "shown": None, "held": set(), "index": 0, "filter": 0, "exporting": False, "adding": False, "visible": None,
             "enriching": False}

    listbox = Gtk.ListBox(selection_mode=Gtk.SelectionMode.SINGLE)
    listbox.add_css_class("boxed-list")
    list_empty = muted("No datasets saved yet.")
    import_button = button("Add dataset", primary=True)
    drop_hint = muted("Or drop JSONL, JSON, CSV, TSV or Parquet files anywhere on this page.", small=True)
    fmt = muted("AI Gym JSONL imports as it is. Other files, and datasets from Hugging Face or Kaggle, open a short mapping step that turns "
                "their rows into conversations. Entity groups stay together in the deterministic 80/20 split.", small=True)
    left = card(eyebrow("Step 1"), heading("Choose a dataset", 18), listbox, list_empty, box(import_button, drop_hint, fmt, spacing=6))
    left.set_size_request(300, -1)
    left.set_valign(Gtk.Align.START)

    name = heading("", 22)
    imported = muted("", small=True)
    examples_tile, examples_value = tile("Examples")
    entities_tile, entities_value = tile("Entities")
    held_tile, held_value = tile("Held-out entities")
    fingerprint = box(spacing=0)
    tiles = row(examples_tile, entities_tile, held_tile)
    for t in (examples_tile, entities_tile, held_tile):
        t.set_hexpand(True)
    split_bar = row(spacing=4)
    split_note = muted("", small=True)
    enrich_button = button("Enrich with AI")
    enrich_hint = muted("A local model writes more ways to ask the same questions. Saved as a new dataset.", small=True)
    enrich_hint.set_valign(Gtk.Align.CENTER)
    enrich_hint.set_hexpand(True)
    summary = card(eyebrow("Selected dataset"), name, imported, tiles, split_bar, split_note, fingerprint, row(enrich_button, enrich_hint, spacing=12))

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

    approve = Gtk.CheckButton(label="I reviewed these examples and approve this dataset for training export")
    export_button = button("Export training bundle", primary=True)
    export_reason = muted("", small=True)
    export_reason.set_valign(Gtk.Align.CENTER)
    export_result = box(spacing=10)
    export_result.set_visible(False)
    celebrate = Pose("datasets.exported", 144)
    celebrate.set_visible(False)
    celebrate.set_halign(Gtk.Align.END)
    export_note = muted("Export writes train.jsonl, evaluation.jsonl and a manifest into a new folder. Existing bundles are never overwritten.")
    export_card = card(eyebrow("Step 3"), heading("Approve and export", 18), export_note, approve,
                       row(export_button, export_reason, spacer(), celebrate, spacing=12), export_result)

    detail = box(summary, examples_card, export_card, spacing=14)
    detail.set_hexpand(True)
    empty, empty_art, empty_title, empty_body = empty_state("datasets.empty", "Bring some conversations",
                                                           "Add your own files, or a dataset from Hugging Face or Kaggle, to see its examples, "
                                                           "the train / held-out split and its fingerprint here.")
    empty_card = card(empty)
    empty_card.set_hexpand(True)
    # Adding from your own files takes over the right side until it is saved or cancelled.
    add = add_dataset.build(window, lambda text, tone: notice.show(text, tone), lambda data: added(data), lambda: add_closed())
    add.view.set_visible(False)
    # Enriching takes over the right side the same way.
    enrich = enrich_view.build(window, lambda text, tone: notice.show(text, tone), lambda data: added(data), lambda: enrich_closed())
    enrich.view.set_visible(False)
    right = box(detail, empty_card, add.view, enrich.view, spacing=14)
    right.set_hexpand(True)
    content = box(notice, row(left, right, spacing=16), spacing=12)

    def visible_examples():
        data = state["current"]
        if data is None:
            return []
        held = state["held"]
        choice = state["filter"]
        if choice == 0:
            return data.examples
        # Paging asks for the same split again and again.
        known = state["visible"]
        if known is None or known[0] is not data or known[1] != choice:
            known = state["visible"] = (data, choice, [x for x in data.examples if (x.entity in held) == (choice == 2)])
        return known[2]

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
        entity.set_text(f"Entity · {example.entity}" + (" · Generated by a model" if example.origin == "generated" else ""))
        for message in example.messages:
            text = Gtk.Label(label=message.content, xalign=0, wrap=True, selectable=True)
            text.set_wrap_mode(2)
            # A reply with weight 0 stays in the conversation as context; training does not learn from it.
            who = f"{message.role} · not learned from" if message.weight == 0 else message.role
            messages.append(box(eyebrow(who), text, spacing=4, css="gym-message"))
        previous.set_sensitive(state["index"] > 0)
        following.set_sensitive(state["index"] < len(items) - 1)

    def update_actions() -> None:
        busy = window.lab_busy or state["exporting"]
        import_button.set_sensitive(not busy)
        export_button.set_sensitive(state["current"] is not None and approve.get_active() and not busy)
        export_reason.set_text("Select a dataset first." if state["current"] is None else "Exporting…" if state["exporting"]
                               else "Tick the review box to enable export." if not approve.get_active() else "")

    def layout() -> None:
        adding, enriching = state["adding"], state["enriching"]
        add.view.set_visible(adding)
        enrich.view.set_visible(enriching and not adding)
        detail.set_visible(not adding and not enriching and state["current"] is not None)
        empty_card.set_visible(not adding and not enriching and state["current"] is None)

    def show_dataset(data) -> None:
        state["current"] = data
        state["visible"] = None
        state["shown"] = data.id if data is not None else None
        celebrate.set_visible(False)
        export_result.set_visible(False)
        layout()
        if data is None:
            none_saved = not state["saved"]
            empty_title.set_text("Bring some conversations" if none_saved else "Choose a dataset")
            empty_body.set_text("Add your own files, or a dataset from Hugging Face or Kaggle, to see its examples, the train / held-out split "
                                "and its fingerprint here." if none_saved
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
                            + ("the ones in the held-out file you chose when adding this dataset." if data.held_out is not None
                               else "the first ceil(20%) in SHA-256 order. An entity's examples always stay on one side."))
        clear(fingerprint)
        fingerprint.append(value_row("Source SHA-256", data.source_hash))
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
        listbox.set_visible(bool(state["saved"]))
        list_empty.set_visible(not state["saved"])
        if skipped:
            notice.show("Some saved datasets could not be read and were left on disk: " + "; ".join(f"{s.file} ({s.reason})" for s in skipped), "warn")
        if state["adding"] or state["enriching"]:
            return
        if selected_row is not None:
            listbox.select_row(selected_row)
        else:
            show_dataset(None)

    def refresh() -> None:
        run_async(lambda: datasets.load(store.root()), fill, lambda e: notice.show(str(e), "error"))

    def selected(_box, item) -> None:
        # With the Add view open, choosing any saved dataset, even the one shown before, leaves it.
        if item is not None and (state["adding"] or state["enriching"] or item.data.id != state["shown"]):
            if state["enriching"]:
                enrich.reset()
            state["adding"] = state["enriching"] = False
            show_dataset(item.data)

    listbox.connect("row-selected", selected)

    def import_from(path: Path, ready: datasets.Dataset | None = None) -> None:
        def work():
            data = ready or datasets.import_jsonl(path)
            datasets.save(store.root(), data)
            return data

        def done(data) -> None:
            state["current"] = data
            notice.show(f"Imported {len(data.examples):,} examples from {path.name}. Review them before approving export.", "success")
            empty_art.set_moment("datasets.imported")
            refresh()

        def failed(error) -> None:
            notice.show(capacity.explain(error), "error")
            empty_art.set_moment("datasets.issues" if isinstance(error, datasets.DatasetError) else "error")
        run_async(work, done, failed)

    def open_add(paths: list[str]) -> None:
        if state["enriching"]:
            enrich.reset()
        state["enriching"] = False
        state["adding"] = True
        listbox.unselect_all()
        layout()
        add.open(paths)

    def add_from(paths: list[str]) -> None:
        # AI Gym JSONL imports directly, as before. Anything else opens the mapping step.
        if state["adding"] or len(paths) != 1 or not paths[0].lower().endswith(".jsonl"):
            open_add(paths)
            return

        def work():
            try:
                return datasets.import_jsonl(Path(paths[0]))
            except (OSError, ValueError):
                return None
        run_async(work, lambda direct: import_from(Path(paths[0]), direct) if direct is not None else open_add(paths),
                  lambda error: notice.show(capacity.explain(error), "error"))

    def added(data) -> None:
        state["adding"] = state["enriching"] = False
        state["current"] = data
        layout()
        notice.show(f"Saved {len(data.examples):,} conversations as {data.name}. Review them before approving export.", "success")
        empty_art.set_moment("datasets.imported")
        refresh()

    def add_closed() -> None:
        state["adding"] = False
        shown = state["current"]
        row_for = next((r for r in iter_rows() if shown is not None and r.data.id == shown.id), None)
        if row_for is not None:
            listbox.select_row(row_for)
        show_dataset(shown if row_for is not None else None)

    def enrich_closed() -> None:
        state["enriching"] = False
        add_closed()

    def open_enrich(data=None, models=None) -> None:
        data = data or state["current"]
        if data is None:
            return
        state["adding"] = False
        state["enriching"] = True
        state["current"] = data
        layout()
        scroller = enrich.view.get_ancestor(Gtk.ScrolledWindow)
        if scroller is not None:
            scroller.get_vadjustment().set_value(0)
        enrich.open(data, models)

    def show_autopilot(shown) -> None:
        """Autopilot shows each approved Agent lab step here: the search and review on the Hugging Face screen, then the saved dataset."""
        window.navigate("Datasets")
        if isinstance(shown, autopilot.Imported):
            if state["enriching"]:
                enrich.reset()
            state["adding"] = state["enriching"] = False
            state["current"] = shown.dataset
            layout()
            notice.show(f"Autopilot saved {len(shown.dataset.examples):,} conversations as {shown.dataset.name}. Only you can approve it for export, "
                        "below. Agent lab is waiting for you.", "success")
            empty_art.set_moment("datasets.imported")
            refresh()
            return
        if state["enriching"]:
            enrich.reset()
        state["enriching"] = False
        state["adding"] = True
        listbox.unselect_all()
        layout()
        notice.show(f"Autopilot is searching Hugging Face for \"{shown.query}\", as approved in Agent lab." if isinstance(shown, autopilot.Search)
                    else "Autopilot is reviewing a dataset, as approved in Agent lab. No rows are read yet.", "info")
        add.autopilot(shown)

    def iter_rows():
        index = 0
        while (item := listbox.get_row_at_index(index)) is not None:
            yield item
            index += 1

    def open_sources() -> None:
        """Opens the three sources: your files, Hugging Face and Kaggle. Files are chosen inside."""
        if window.lab_busy or state["exporting"]:
            notice.show("Finish or cancel the current lab operation first.", "warn")
            return
        open_add([])

    def drop(paths: list[str]) -> bool:
        found = supported(paths)
        if not found:
            notice.show(DROP_WARNING, "warn")
            return False
        if window.lab_busy or state["exporting"]:
            notice.show("Finish or cancel the current lab operation first.", "warn")
            return False
        add_from(found)
        return True

    def dropped(_target, value, _x, _y) -> bool:
        add.drop_highlight(False)
        files = value.get_files() if hasattr(value, "get_files") else []
        return drop([f.get_path() for f in files if f.get_path()])

    def export() -> None:
        # Parity hook (window.py): no export while a lab operation runs, as on Windows.
        if window.lab_busy or state.get("exporting"):
            notice.show("Finish or cancel the current lab operation first.", "warn")
            return
        dialog = Gtk.FileDialog(title="Choose where to create the bundle folder")

        def picked(d, result) -> None:
            try:
                folder = d.select_folder_finish(result)
            except GLib.Error:
                return
            export_to(Path(folder.get_path()))
        dialog.select_folder(window, None, picked)

    def export_to(parent: Path) -> None:
        data = state["current"]
        if data is None or not approve.get_active():
            notice.show("Select and review the complete dataset before export.", "error")
            return
        target = parent / ("ai-gym-bundle-" + uuid.uuid4().hex[:8])
        state["exporting"] = True
        update_actions()

        def work():
            path = datasets.export(data, target)
            # Parity hook: an unreadable training-bundles.json is kept; the export still succeeds.
            try:
                training.remember_bundle(data.name, path)
            except ValueError as error:
                state["bundle_warning"] = "Bundle exported, but it could not be added to recent choices: " + str(error)
            return path

        def done(path) -> None:
            state["exporting"] = False
            update_actions()
            clear(export_result)
            use = button("Use in Training lab", lambda: use_in_training(str(path)), primary=True)
            use.set_halign(Gtk.Align.START)
            export_result.append(value_row("Training bundle exported to", str(path), folder=True))
            export_result.append(use)
            export_result.set_visible(True)
            celebrate.set_visible(True)
            notice.show("Training bundle exported. Use this folder as the reviewed bundle in Training lab.", "success")
            if state.get("bundle_warning"):
                notice.show(state.pop("bundle_warning"), "warn")

        def failed(error) -> None:
            state["exporting"] = False
            update_actions()
            notice.show(capacity.explain(error), "error")
        run_async(work, done, failed)

    def use_in_training(path: str) -> None:
        window.navigate("Training lab")
        use = getattr(window, "use_training_bundle", None)
        if use is not None:
            use(path)

    import_button.connect("clicked", lambda *_: open_sources())
    export_button.connect("clicked", lambda *_: export())
    approve.connect("toggled", lambda *_: update_actions())
    filter_box.connect("notify::selected", lambda w, _p: (state.update(filter=w.get_selected(), index=0), show_example()))
    previous.connect("clicked", lambda *_: (state.update(index=state["index"] - 1), show_example()))
    following.connect("clicked", lambda *_: (state.update(index=state["index"] + 1), show_example()))
    window.refreshers["import-dataset"] = import_from
    window.demo["Datasets add"] = open_add
    window.demo["Datasets check"] = add.check
    window.add_dataset = add
    window.enrich_view = enrich
    window.autopilot_show = show_autopilot
    window.demo["Datasets enrich"] = open_enrich
    enrich_button.connect("clicked", lambda *_: open_enrich())
    # Parity hook (window.py): the title bar search lists saved datasets; choosing one opens it here.
    def open_saved(dataset_id: str) -> None:
        window.navigate("Datasets")
        state["current"] = next((d for d in state["saved"] if d.id == dataset_id), state["current"])
        for item in iter_rows():
            if item.data.id == dataset_id:
                listbox.select_row(item)
    window.search_sources["datasets"] = lambda: [("Dataset · " + d.name, lambda i=d.id: open_saved(i)) for d in state["saved"]]
    window.demo["Datasets"] = lambda: listbox.get_row_at_index(0) and listbox.select_row(listbox.get_row_at_index(0))
    window.demo["Datasets drop"] = drop
    window.demo["Datasets export"] = lambda parent: (approve.set_active(True), export_to(Path(parent)))
    window.datasets_export_card = export_card
    window.operation_listeners.append(update_actions)
    show_dataset(None)
    view = page("Datasets", "Review local conversations and export reproducible, entity-separated training bundles.", content)
    # Dropping files anywhere on the page adds them, same as the picker; with Add dataset open, they join its files.
    target = Gtk.DropTarget.new(Gdk.FileList, Gdk.DragAction.COPY)
    target.connect("drop", dropped)
    target.connect("enter", lambda *_: (add.drop_highlight(True), Gdk.DragAction.COPY)[1])
    target.connect("leave", lambda *_: add.drop_highlight(False))
    view.add_controller(target)
    return view, refresh
