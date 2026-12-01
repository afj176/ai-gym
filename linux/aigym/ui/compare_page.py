"""Compare models: two saved connections answer the same held-out prompts; the evidence is kept."""
from __future__ import annotations

import statistics
import threading

from gi.repository import Gtk

from .. import compare, connections, datasets, store
from .common import (Notice, Pose, box, button, card, clear, dropdown, empty_state, eyebrow, heading, muted, on_main, page,
                     pill, row, run_async, set_dropdown, spacer, state_tone, tile)


def build(window):
    notice = Notice()
    state = {"connections": [], "datasets": [], "evidence": [], "running": None, "candidate": None}
    dataset_box = dropdown([])
    baseline_box = dropdown([])
    candidate_box = dropdown([])
    run_button = button("Run comparison", primary=True)
    cancel_button = button("Cancel")
    cancel_button.set_visible(False)
    progress = muted("")
    setup = card(heading("New comparison", 20),
                 muted("Sends up to ten held-out prompts to both connections, one at a time. Expected answers are withheld from the models."),
                 box(Gtk.Label(label="Dataset", xalign=0), dataset_box, spacing=4),
                 row(box(Gtk.Label(label="Baseline", xalign=0), baseline_box, spacing=4), box(Gtk.Label(label="Candidate", xalign=0), candidate_box, spacing=4)),
                 row(run_button, cancel_button, progress))
    evidence_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.SINGLE)
    evidence_list.add_css_class("boxed-list")
    saved_card = card(heading("Saved comparisons", 18), evidence_list)

    title = heading("", 20)
    state_box = Gtk.Box()
    qualification = muted("", small=True)
    a_tile, a_value = tile("Baseline exact matches")
    b_tile, b_value = tile("Candidate exact matches")
    la_tile, la_value = tile("Baseline median latency")
    lb_tile, lb_value = tile("Candidate median latency")
    tiles = row(a_tile, b_tile, la_tile, lb_tile)
    for t in (a_tile, b_tile, la_tile, lb_tile):
        t.set_hexpand(True)
    rows_box = box(spacing=12)
    title.set_hexpand(True)
    result_art = Pose("compare.result", 84)
    detail = card(row(result_art, title, spacer(), state_box), qualification, tiles, rows_box)
    empty, empty_art, _t, _b = empty_state("compare.empty", "No comparison open", "Run a comparison, or open retained evidence from the list above. Nothing is shown until responses are actually observed.")
    empty_card = card(empty)
    content = box(notice, setup, saved_card, detail, empty_card, spacing=14)

    def answer(label: str, data: dict | None) -> Gtk.Box:
        if data is None:
            return box(eyebrow(label), muted("Not observed."), css="gym-message")
        text = Gtk.Label(label=data.get("Output", ""), xalign=0, wrap=True, selectable=True)
        text.set_wrap_mode(2)
        meta = f"{data.get('Milliseconds', 0):,} ms · {data.get('FinishReason')}"
        widget = box(row(eyebrow(label), spacer(), pill("Exact match" if data.get("ExactMatch") else "Differs", "success" if data.get("ExactMatch") else "neutral")),
                     text, muted(meta, small=True), spacing=6, css="gym-message")
        widget.set_hexpand(True)
        return widget

    def show(evidence: compare.Evidence | None) -> None:
        detail.set_visible(evidence is not None)
        empty_card.set_visible(evidence is None)
        if evidence is None:
            return
        data = evidence.data
        saved = state["connections"]
        a_name = compare.side_name(data["Baseline"], saved)
        b_name = compare.side_name(data["Candidate"], saved)
        title.set_text(f"{a_name} vs {b_name}")
        clear(state_box)
        state_box.append(pill(evidence.state, state_tone(evidence.state)))
        qualification.set_text(data.get("Qualification", compare.QUALIFICATION))
        pairs = evidence.pairs()
        base_rows = [p[0] for p in pairs]
        cand_rows = [p[1] for p in pairs if p[1]]
        a_value.set_text(f"{sum(r['ExactMatch'] for r in base_rows)} of {len(base_rows)}")
        b_value.set_text(f"{sum(r['ExactMatch'] for r in cand_rows)} of {len(cand_rows)}")
        la_value.set_text(f"{statistics.median(r['Milliseconds'] for r in base_rows):,.0f} ms" if base_rows else "—")
        lb_value.set_text(f"{statistics.median(r['Milliseconds'] for r in cand_rows):,.0f} ms" if cand_rows else "—")
        clear(rows_box)
        for number, (a, b) in enumerate(pairs, 1):
            prompt = "\n\n".join(f"{m['Role']}: {m['Content']}" for m in (a.get("Prompt") or []))
            prompt_label = Gtk.Label(label=prompt, xalign=0, wrap=True, selectable=True)
            prompt_label.set_wrap_mode(2)
            expected = Gtk.Label(label=a.get("Expected", ""), xalign=0, wrap=True, selectable=True)
            expected.set_wrap_mode(2)
            rows_box.append(card(eyebrow(f"Held-out prompt {number}"), prompt_label, box(eyebrow("Expected (withheld from both models)"), expected, spacing=4, css="gym-message"),
                                 row(answer(a_name, a), answer(b_name, b), spacing=10), css="gym-tile"))

    def fill_evidence() -> None:
        state["evidence"] = compare.list_evidence()
        clear(evidence_list)
        for evidence in state["evidence"]:
            item = Gtk.ListBoxRow()
            item.evidence = evidence
            data = evidence.data
            names = f"{compare.side_name(data['Baseline'], state['connections'])} vs {compare.side_name(data['Candidate'], state['connections'])}"
            item.set_child(row(Gtk.Label(label=names, xalign=0, hexpand=True), muted(f"{len(data.get('Rows', [])) // 2} prompts", small=True), pill(evidence.state, state_tone(evidence.state))))
            evidence_list.append(item)
        if not state["evidence"]:
            evidence_list.append(Gtk.ListBoxRow(child=muted("No saved comparisons yet."), activatable=False))

    evidence_list.connect("row-activated", lambda _b, r: hasattr(r, "evidence") and show(r.evidence))

    def refresh() -> None:
        state["connections"] = connections.load()
        state["datasets"] = sorted(datasets.load(store.root())[0], key=lambda d: d.imported, reverse=True)
        names = [c.display_name + f" · {c.model}" for c in state["connections"]]
        set_dropdown(baseline_box, names or ["No saved connections"])
        set_dropdown(candidate_box, names or ["No saved connections"])
        if len(names) > 1 and candidate_box.get_selected() == baseline_box.get_selected():
            candidate_box.set_selected(1)
        if state["candidate"]:
            index = next((i for i, c in enumerate(state["connections"]) if c.id == state["candidate"]), None)
            if index is not None:
                candidate_box.set_selected(index)
                baseline_box.set_selected(0 if index != 0 else min(1, len(names) - 1))
            state["candidate"] = None
        set_dropdown(dataset_box, [d.name for d in state["datasets"]] or ["No saved datasets"])
        fill_evidence()
        run_button.set_sensitive(state["running"] is None and len(state["connections"]) > 1 and bool(state["datasets"]))
        if not detail.get_visible():
            show(None)

    def run() -> None:
        if len(state["connections"]) < 2 or not state["datasets"]:
            return
        a = state["connections"][baseline_box.get_selected()]
        b = state["connections"][candidate_box.get_selected()]
        data = state["datasets"][dataset_box.get_selected()]
        if a.id == b.id:
            notice.show("Choose two different connections.", "warn")
            return
        cancel = threading.Event()
        state["running"] = cancel
        run_button.set_sensitive(False)
        cancel_button.set_visible(True)
        empty_art.set_moment("compare.running")

        def tick(message: str, evidence) -> None:
            on_main(lambda: (progress.set_text(message), show(evidence), window.set_status("Comparing · " + message)))

        def finish(message: str, tone: str) -> None:
            state["running"] = None
            cancel_button.set_visible(False)
            progress.set_text("")
            window.set_status("")
            notice.show(message, tone)
            empty_art.set_moment("error" if tone == "error" else "compare.empty")
            refresh()
            if state["evidence"]:
                show(state["evidence"][0])
        run_async(lambda: compare.run(data, a, b, tick, cancel),
                  lambda e: finish("Comparison saved." if e.data["State"] == "Completed" else "Comparison cancelled. Completed rows are kept.", "success" if e.data["State"] == "Completed" else "info"),
                  lambda error: finish(f"Comparison stopped: {error}. Completed rows are kept.", "error"))

    run_button.connect("clicked", lambda *_: run())
    cancel_button.connect("clicked", lambda *_: state["running"] and state["running"].set())
    window.refreshers["compare-candidate"] = lambda cid: (state.update(candidate=cid), refresh())
    window.demo["Compare models"] = lambda: state["evidence"] and show(state["evidence"][0])
    show(None)
    return page("Compare models", "Read both answers against the same held-out prompts.", content), refresh
