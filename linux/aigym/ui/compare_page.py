"""Compare models: two saved connections answer the same held-out prompts; the evidence is kept.

Mirrors MainWindow.GymCompare.cs: Set up (why it cannot run yet, with links to fix it) and Evidence (the held-out
prompts, both answers side by side, the measurements, the client latency chart and the evidence file).
"""
from __future__ import annotations

import statistics
import threading
from datetime import datetime

from gi.repository import Gtk, Pango

from .. import capacity, charts, compare, connections, datasets, store
from .add_dataset import TwoPane
from .chart_view import ChartView
from .common import (Notice, Pose, box, button, card, clear, dropdown, empty_state, eyebrow, heading, muted, on_main, page,
                     pill, row, run_async, set_dropdown, state_tone)
from .values import stat_tile, value_row

LATENCY_CHART = charts.Definition(kind="Bar", x="example", values=("baseline", "candidate"), aggregate="Sum", axis="Category", sort="Result order",
                                  title="Client latency per held-out example", unit="ms", palette="Gym")
CANCELLED = "Cancelled. Retained evidence and committed checkpoints remain available."


def why_not(busy: bool, comparing: bool, connection_count: int, dataset_count: int, chosen: bool, distinct: bool) -> str:
    """Why Compare held-out responses is disabled, in Windows' words; empty when it can run."""
    if busy:
        return "Comparison in progress." if comparing else "Another lab operation is active."
    if connection_count < 2:
        return "Save at least two model connections to compare."
    if dataset_count == 0:
        return "Import a dataset first; its held-out examples are the prompts."
    if not chosen:
        return "Choose a baseline, a candidate and a dataset."
    if not distinct:
        return "Choose distinct baseline and candidate connections."
    return ""


def dataset_fact(data: datasets.Dataset) -> str:
    held = datasets.held_out(data)
    count = data.fact("held examples", lambda: sum(1 for x in data.examples if x.entity in held))
    return f"{count:,} held-out examples from {len(held):,} entities · {min(compare.MAX_PROMPTS, count):,} will be sent to each model."


def median_text(rows: list[dict]) -> str:
    return f"{statistics.median(r['Milliseconds'] for r in rows):,.0f} ms" if rows else "—"


def latency_table(first: list[dict], second: list[dict]) -> charts.Table:
    return charts.Table(["example", "baseline", "candidate"],
                        [[str(i + 1), float(a["Milliseconds"]), float(second[i]["Milliseconds"]) if i < len(second) else None] for i, a in enumerate(first)])


def prompt_title(row_data: dict, number: int) -> str:
    text = next((m.get("Content") for m in reversed(row_data.get("Prompt") or []) if m.get("Role") == "user"), None)
    if not text or not text.strip():
        return f"Example {number}"
    return text[:75] + "…" if len(text) > 78 else text


def finish_pill(reason: str | None) -> tuple[str, str] | None:
    """"finish · reason", a warning unless the model stopped on its own."""
    return None if not reason else ("finish · " + reason, "neutral" if reason == "stop" else "warn")


def build(window):
    notice = Notice()
    state = {"connections": [], "datasets": [], "evidence": [], "running": None, "candidate": None, "dataset": None,
             "opened": None, "example": 0, "shown": None, "updating": False, "loads": 0}
    baseline_box = dropdown([])
    candidate_box = dropdown([])
    dataset_box = dropdown([])
    fact = muted("", small=True)
    run_button = button("Compare held-out responses", primary=True)
    cancel_button = button("Cancel")
    refresh_button = button("Refresh choices")
    reason = muted("", small=True)
    setup_links = row(button("Open Models & connections", lambda: window.navigate("Models & connections")),
                      button("Open Datasets", lambda: window.navigate("Datasets")))
    progress = Gtk.ProgressBar(visible=False)
    progress.update_property([Gtk.AccessibleProperty.LABEL], ["Comparison progress"])
    progress_text = muted("", small=True)
    progress_text.set_visible(False)

    def field(title: str, widget: Gtk.Widget) -> Gtk.Box:
        part = box(muted(title, small=True), widget, spacing=4)
        part.set_hexpand(True)
        return part
    setup = card(eyebrow("Step 1"), heading("Set up the comparison", 20),
                 muted("Choose two distinct saved connections and a dataset. Up to ten held-out conversations are sent to both endpoints; "
                       "expected responses are withheld from requests."),
                 row(field("Baseline", baseline_box), field("Candidate", candidate_box), spacing=12),
                 field("Held-out dataset", dataset_box), fact, row(run_button, cancel_button, refresh_button), reason, setup_links, progress, progress_text)

    # ---- Evidence
    saved_box = dropdown([])
    saved_field = field("Saved comparison", saved_box)
    state_box = Gtk.Box(valign=Gtk.Align.CENTER)
    title = heading("", 17)
    title.set_valign(Gtk.Align.CENTER)
    title.set_hexpand(True)
    result_art = Pose("compare.result", 84)
    base_match, set_base_match = stat_tile("Baseline exact matches")
    base_latency, set_base_latency = stat_tile("Baseline median latency")
    cand_match, set_cand_match = stat_tile("Candidate exact matches")
    cand_latency, set_cand_latency = stat_tile("Candidate median latency")
    tiles = Gtk.FlowBox(selection_mode=Gtk.SelectionMode.NONE, homogeneous=True, column_spacing=10, row_spacing=10, max_children_per_line=4)
    for t in (base_match, base_latency, cand_match, cand_latency):
        t.set_size_request(170, -1)
        tiles.append(t)
    chart = ChartView(window, LATENCY_CHART, telemetry=True, compact=True, height=240)
    chart_card = card(chart)
    qualification = muted(compare.QUALIFICATION, small=True)
    path_host = box(spacing=0)
    examples_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.SINGLE)
    examples_list.add_css_class("boxed-list")
    examples_list.update_property([Gtk.AccessibleProperty.LABEL], ["Held-out prompts"])
    prompt_scroll = Gtk.ScrolledWindow(child=examples_list, max_content_height=325, propagate_natural_height=True, hscrollbar_policy=Gtk.PolicyType.NEVER)
    prompt_list = card(heading("Held-out prompts", 18), prompt_scroll)
    examples = box(spacing=12)
    measurements = Gtk.Expander(label="Comparison measurements and evidence", child=box(tiles, chart_card, qualification, path_host, spacing=12))
    results = box(row(result_art, state_box, title, spacing=10), TwoPane(prompt_list, examples, 2, 5, 740), measurements, spacing=14)
    results.set_visible(False)
    empty, empty_art, _t, _b = empty_state("compare.empty", "No comparison open",
                                          "Run a comparison, or open retained evidence from the list above. Nothing is shown until responses are actually observed.")
    evidence_card = card(eyebrow("Step 2"), heading("Read the evidence", 20),
                         muted("Responses and observed client latency for each held-out example. Exact matches are not a general quality score."),
                         saved_field, results, empty)

    stack = Gtk.Stack(transition_type=Gtk.StackTransitionType.CROSSFADE)
    stack.add_titled(setup, "setup", "Set up")
    stack.add_titled(evidence_card, "evidence", "Evidence")
    switcher = Gtk.StackSwitcher(stack=stack, halign=Gtk.Align.START)
    content = box(notice, switcher, stack, spacing=14)

    def selected_connection(widget: Gtk.DropDown):
        index = widget.get_selected()
        return state["connections"][index] if 0 <= index < len(state["connections"]) else None

    def selected_dataset():
        index = dataset_box.get_selected()
        return state["datasets"][index] if 0 <= index < len(state["datasets"]) else None

    def update_actions(*_args) -> None:
        busy = window.lab_busy
        comparing = state["running"] is not None
        a, b, data = selected_connection(baseline_box), selected_connection(candidate_box), selected_dataset()
        why = why_not(busy, comparing, len(state["connections"]), len(state["datasets"]), None not in (a, b, data), a is None or b is None or a.id != b.id)
        run_button.set_sensitive(not why)
        cancel_button.set_sensitive(busy and comparing)
        refresh_button.set_sensitive(not busy)
        saved_box.set_sensitive(not busy)
        reason.set_text(why)
        reason.set_visible(bool(why))
        setup_links.set_visible(not busy and (len(state["connections"]) < 2 or not state["datasets"]))

    def show_fact(*_args) -> None:
        data = selected_dataset()
        fact.set_text(dataset_fact(data) if data else "")
        fact.set_visible(data is not None)

    def answer(role: str, model: str, data: dict | None) -> Gtk.Box:
        who = Gtk.Label(label=f"{role} · {model}", xalign=0, wrap=True)
        who.add_css_class("gym-strong")
        panel = box(who, spacing=8, css="gym-message")
        panel.set_hexpand(True)
        panel.set_valign(Gtk.Align.START)
        if data is None:
            panel.append(muted("No response observed yet."))
            return panel
        pills = row(pill(f"{data.get('Milliseconds', 0):,} ms"), pill("Exact match", "accent") if data.get("ExactMatch") else pill("Differs from expected"), spacing=6)
        finish = finish_pill(data.get("FinishReason"))
        if finish:
            pills.append(pill(*finish))
        panel.append(pills)
        output = Gtk.Label(label=data.get("Output") or "(empty response)", xalign=0, wrap=True, selectable=True)
        output.set_wrap_mode(Pango.WrapMode.WORD_CHAR)
        panel.append(Gtk.ScrolledWindow(child=output, max_content_height=260, propagate_natural_height=True, hscrollbar_policy=Gtk.PolicyType.NEVER))
        return panel

    def skeleton() -> Gtk.Box:
        """Before the first response arrives, a placeholder in the shape of an example card shows that answers are on their way."""
        def bar(fraction: float) -> Gtk.Box:
            line = Gtk.Box(css_classes=["gym-tile"])
            line.set_size_request(int(420 * fraction), 12)
            line.set_halign(Gtk.Align.START)
            return line

        def side() -> Gtk.Box:
            part = box(bar(.5), bar(.95), bar(.8), spacing=8, css="gym-message")
            part.set_hexpand(True)
            return part
        spinner = Gtk.Spinner(spinning=True, halign=Gtk.Align.START)
        placeholder = card(row(spinner, muted("Waiting for the first response…", small=True)), bar(.25), bar(.9), bar(.6), row(side(), side(), spacing=10))
        placeholder.waiting = True
        return placeholder

    def inspect(first: list[dict], second: list[dict], a_name: str, b_name: str, index: int, note: str | None) -> None:
        clear(examples)
        if note:
            examples.append(muted(note))
        if not 0 <= index < len(first):
            return
        item = first[index]
        number = Gtk.Label(label=f"Example {index + 1}", xalign=0)
        number.add_css_class("gym-strong")
        entity = muted("entity " + charts.short_hash(item.get("EntityHash", "")), small=True)
        entity.set_tooltip_text("Entity SHA-256 · " + item.get("EntityHash", ""))
        entity.set_valign(Gtk.Align.CENTER)
        parts = [row(number, entity, spacing=10)]
        prompt = item.get("Prompt")
        if prompt is not None:
            conversation = Gtk.Label(label="\n\n".join(f"{m.get('Role')}: {m.get('Content')}" for m in prompt), xalign=0, wrap=True, selectable=True)
            conversation.set_wrap_mode(Pango.WrapMode.WORD_CHAR)
            parts.append(Gtk.ScrolledWindow(child=conversation, max_content_height=190, propagate_natural_height=True, hscrollbar_policy=Gtk.PolicyType.NEVER))
        expected = Gtk.Label(label=item.get("Expected", ""), xalign=0, wrap=True, selectable=True)
        expected.set_wrap_mode(Pango.WrapMode.WORD_CHAR)
        parts.append(Gtk.Expander(label="Show expected reply", child=Gtk.ScrolledWindow(child=expected, max_content_height=160, propagate_natural_height=True,
                                                                                         hscrollbar_policy=Gtk.PolicyType.NEVER)))
        answers = row(answer("Baseline", a_name, item), answer("Candidate", b_name, second[index] if index < len(second) else None), spacing=10)
        answers.set_homogeneous(True)
        parts.append(answers)
        examples.append(card(*parts))

    def show_rows(run_state: str, a_name: str, b_name: str, rows: list[dict], path: str | None) -> None:
        results.set_visible(True)
        empty.set_visible(False)
        clear(state_box)
        state_box.append(pill(run_state, state_tone(run_state)))
        title.set_text(f"{a_name}  vs  {b_name}")
        first, second = rows[0::2], rows[1::2]
        set_base_match(f"{sum(1 for r in first if r.get('ExactMatch'))} / {len(first)}" if first else "—", a_name)
        set_cand_match(f"{sum(1 for r in second if r.get('ExactMatch'))} / {len(second)}" if second else "—", b_name)
        set_base_latency(median_text(first), f"{len(first)} responses")
        set_cand_latency(median_text(second), f"{len(second)} responses")
        chart_card.set_visible(bool(first))
        chart.caption_override = (f"{len(rows):,} observed responses · baseline {a_name} · candidate {b_name} · "
                                  "latency is measured by this client, including streaming")
        chart.bind(latency_table(first, second), False, len(first))
        keep = state["example"] if state["opened"] == path else 0
        state["opened"] = path
        state["updating"] = True
        clear(examples_list)
        for i, item in enumerate(first):
            label = Gtk.Label(label=prompt_title(item, i + 1), xalign=0, wrap=True)
            label.set_wrap_mode(Pango.WrapMode.WORD_CHAR)
            for side in ("top", "bottom", "start", "end"):
                getattr(label, f"set_margin_{side}")(8 if side in ("top", "bottom") else 12)
            examples_list.append(label)
        state["updating"] = False
        prompt_list.set_visible(bool(first))
        note = None
        if run_state == "Interrupted":
            note = ("Comparison ended before a response was saved. Run it again to collect new results." if not rows
                    else "Comparison ended early. Saved responses are shown below. Run it again for a complete comparison.")
        state["shown"] = (first, second, a_name, b_name, note)
        if first:
            state["example"] = max(0, min(keep, len(first) - 1))
            state["updating"] = True
            examples_list.select_row(examples_list.get_row_at_index(state["example"]))
            state["updating"] = False
            inspect(first, second, a_name, b_name, state["example"], note)
        else:
            clear(examples)
            if note:
                examples.append(muted(note))
            if run_state == "Running":
                examples.append(skeleton())
        clear(path_host)
        if path:
            path_host.append(value_row("Evidence file", path))

    def example_chosen(_box, chosen) -> None:
        if state["updating"] or chosen is None or state["shown"] is None:
            return
        state["example"] = chosen.get_index()
        first, second, a_name, b_name, note = state["shown"]
        inspect(first, second, a_name, b_name, state["example"], note)
    examples_list.connect("row-selected", example_chosen)

    def names(evidence: compare.Evidence) -> tuple[str, str]:
        data = evidence.data
        return compare.side_name(data["Baseline"], state["connections"]), compare.side_name(data["Candidate"], state["connections"])

    def open_evidence(evidence: compare.Evidence) -> None:
        a_name, b_name = names(evidence)
        show_rows(evidence.state, a_name, b_name, list(evidence.data.get("Rows") or []), str(evidence.path))

    def fill_saved(keep: str | None) -> None:
        state["evidence"] = compare.list_evidence()
        state["updating"] = True
        items = []
        for evidence in state["evidence"]:
            a_name, b_name = names(evidence)
            items.append(f"{datetime.fromtimestamp(evidence.path.stat().st_mtime):%d %b %Y, %H:%M} · {evidence.state} · {a_name} vs {b_name}")
        set_dropdown(saved_box, items)
        index = next((i for i, e in enumerate(state["evidence"]) if str(e.path) == keep), None)
        saved_box.set_selected(index if index is not None else Gtk.INVALID_LIST_POSITION)
        state["updating"] = False
        saved_field.set_visible(bool(items))

    def saved_chosen(*_args) -> None:
        index = saved_box.get_selected()
        if state["updating"] or not 0 <= index < len(state["evidence"]):
            return
        open_evidence(state["evidence"][index])

    saved_box.connect("notify::selected", saved_chosen)

    def choose(widget: Gtk.DropDown, items: list, ident) -> None:
        index = next((i for i, x in enumerate(items) if x.id == ident), None)
        widget.set_selected(index if index is not None else Gtk.INVALID_LIST_POSITION)

    def refresh() -> None:
        keep_a, keep_b = selected_connection(baseline_box), selected_connection(candidate_box)
        try:
            state["connections"] = connections.load()
        except (OSError, ValueError) as error:
            notice.show(str(error), "error")
            state["connections"] = []
        state["updating"] = True
        set_dropdown(baseline_box, [c.display_name + f" · {c.model}" for c in state["connections"]] or ["No saved connections"])
        set_dropdown(candidate_box, [c.display_name + f" · {c.model}" for c in state["connections"]] or ["No saved connections"])
        choose(baseline_box, state["connections"], keep_a.id if keep_a else None)
        choose(candidate_box, state["connections"], keep_b.id if keep_b else None)
        if state["candidate"]:
            choose(candidate_box, state["connections"], state["candidate"])
            state["candidate"] = None
        state["updating"] = False
        load_datasets()
        index = saved_box.get_selected()
        keep_saved = str(state["evidence"][index].path) if 0 <= index < len(state["evidence"]) else None
        fill_saved(keep_saved)
        if keep_saved and state["running"] is None:
            saved_chosen()
        update_actions()

    def load_datasets() -> None:
        """A large dataset takes a while to read, so the list is filled when it arrives; a newer refresh makes an older one stale."""
        state["loads"] += 1
        load = state["loads"]

        def work() -> list[datasets.Dataset]:
            found = sorted(datasets.load(store.root())[0], key=lambda d: d.imported, reverse=True)
            for data in found:
                dataset_fact(data)
            return found

        def done(found: list[datasets.Dataset]) -> None:
            if load != state["loads"]:
                return
            keep_data = selected_dataset()
            state["datasets"] = found
            state["updating"] = True
            set_dropdown(dataset_box, [d.name for d in found] or ["No saved datasets"])
            choose(dataset_box, found, state["dataset"] or (keep_data.id if keep_data else None))
            state["dataset"] = None
            state["updating"] = False
            show_fact()
            update_actions()
        run_async(work, done, lambda error: notice.show(capacity.explain(error), "error"))

    def run() -> None:
        a, b, data = selected_connection(baseline_box), selected_connection(candidate_box), selected_dataset()
        if a is None or b is None or data is None:
            notice.show("Choose two models and a dataset.", "error")
            return
        if a.id == b.id:
            notice.show("Choose distinct baseline and candidate connections.", "error")
            return
        cancel = threading.Event()
        # Parity hook (window.py): one lab operation at a time; Esc and closing stop it at the next safe point.
        if not window.begin_operation(cancel.set, notice.show):
            return
        state["running"] = cancel
        total = max(1, len(compare.prompts(data)) * 2)
        empty_art.set_moment("compare.running")
        stack.set_visible_child_name("evidence")
        update_actions()

        def show_progress(evidence: compare.Evidence) -> None:
            rows = list(evidence.data.get("Rows") or [])
            progress.set_visible(True)
            progress.set_fraction(min(1, len(rows) / total))
            progress_text.set_text(f"Observed {len(rows)}/{total} responses")
            progress_text.set_visible(True)
            window.set_status("Compare models · " + progress_text.get_text())
            show_rows("Running", a.display_name, b.display_name, rows, str(evidence.path))

        def tick(_message: str, evidence) -> None:
            on_main(show_progress, evidence)

        def finish(evidence: compare.Evidence | None, message: str, tone: str) -> None:
            state["running"] = None
            progress.set_visible(False)
            window.set_status("")
            if tone == "success":
                progress_text.set_visible(False)
            notice.show(message, tone)
            empty_art.set_moment("error" if tone == "error" else "compare.empty")
            refresh()
            latest = evidence or (state["evidence"][0] if state["evidence"] else None)
            if latest is not None:
                # The results on screen are this run's; the saved-evidence picker names the same file.
                fill_saved(str(latest.path))
                open_evidence(next((e for e in state["evidence"] if e.path == latest.path), latest))

        def done(evidence: compare.Evidence) -> None:
            if evidence.data["State"] == "Completed":
                finish(evidence, "Comparison completed. Both sets of responses are saved with the evidence file below.", "success")
            else:
                finish(evidence, CANCELLED, "info")
        window.run_operation(lambda: compare.run(data, a, b, tick, cancel), done,
                             lambda error: finish(None, CANCELLED if cancel.is_set() else str(error), "info" if cancel.is_set() else "error"))

    def select_candidate(connection_id: str) -> None:
        """Use in Compare: that connection becomes the candidate, unless a comparison is using the pickers."""
        if state["running"] is not None:
            notice.show("A comparison is running, so the model was not preselected. Choose it as the candidate when the comparison finishes.", "warn")
            return
        state["candidate"] = connection_id
        refresh()
        stack.set_visible_child_name("setup")
        if not any(c.id == connection_id for c in state["connections"]):
            notice.show("That model's connection is not saved, so it could not be preselected. Start it again from Models & connections.", "warn")

    def select_dataset(dataset_id: str) -> None:
        """Compare on held-out prompts, from Training lab: the run's bundle dataset is chosen too."""
        if window.lab_busy:
            return
        index = next((i for i, d in enumerate(state["datasets"]) if d.id == dataset_id), None)
        if index is None:
            state["dataset"] = dataset_id
            refresh()
        else:
            dataset_box.set_selected(index)

    run_button.connect("clicked", lambda *_: run())
    cancel_button.connect("clicked", lambda *_: state["running"] and state["running"].set())
    refresh_button.connect("clicked", lambda *_: refresh())
    for widget in (baseline_box, candidate_box):
        widget.connect("notify::selected", update_actions)
    dataset_box.connect("notify::selected", lambda *_: (show_fact(), update_actions()))
    window.operation_listeners.append(update_actions)
    window.refreshers["compare-candidate"] = select_candidate
    window.refreshers["compare-dataset"] = select_dataset

    def demo() -> None:
        if state["evidence"]:
            stack.set_visible_child_name("evidence")
            saved_box.set_selected(0)
            measurements.set_expanded(True)
    window.demo["Compare models"] = demo
    window.demo["Compare view"] = stack.set_visible_child_name
    window.demo["Compare waiting"] = lambda: (stack.set_visible_child_name("evidence"), show_rows("Running", "Base model", "Support adapter", [], None))
    window.compare_measurements = measurements

    def demo_setup() -> None:
        stack.set_visible_child_name("setup")
        if len(state["connections"]) > 1 and state["datasets"]:
            baseline_box.set_selected(0)
            candidate_box.set_selected(1)
            dataset_box.set_selected(0)
    window.demo["Compare setup"] = demo_setup
    first_open = {"done": False}

    def page_refresh() -> None:
        refresh()
        # Open the latest retained evidence, if any, instead of an empty panel.
        if not first_open["done"]:
            first_open["done"] = True
            if state["evidence"]:
                saved_box.set_selected(0)
                stack.set_visible_child_name("evidence")
    return page("Compare models", "Read both responses against the same held-out prompt.", content,
                button("New comparison", lambda: stack.set_visible_child_name("setup"))), page_refresh
