"""Training lab: configure a LoRA run, check setup, train with stop-at-checkpoint and resume, then compare.

Mirrors MainWindow.GymTraining.cs: Configure, Preflight, Run, Results and History. Preflight lists the readiness checks
and the run plan; Run shows the loss chart with checkpoint markers, run activity, run details and the retained evidence;
Results summarises a completed run and serves its adapter for Compare models.
"""
from __future__ import annotations

import json
import os
import threading
import time
from datetime import datetime
from pathlib import Path

from gi.repository import GLib, Gtk, Pango

from .. import brand, charts, connections, gpu, models, training
from .. import python_runtime as pyrt
from . import runtime_dialogs
from .add_dataset import TwoPane
from .chart_view import ChartView
from .common import (Notice, Pose, box, button, card, clear, dropdown, empty_state, heading, mono, muted, on_main, page, pill,
                     row, run_async, set_dropdown, state_tone, tint)
from .values import stat_tile, value_row

CONFIGURE, PREFLIGHT, RUN, RESULTS, HISTORY = "configure", "preflight", "run", "results", "history"
LOSS_CHART = charts.Definition(kind="Line", x="step", values=("training loss", "held-out loss"), aggregate="Raw", axis="Numeric",
                               title="Loss per optimizer step", palette="Gym")


def loss_table(evidence: training.Evidence) -> charts.Table:
    """One row per retained optimizer step; held-out loss only where it was measured."""
    held = dict(evidence.validations)
    return charts.Table(["step", "training loss", "held-out loss"], [[step, loss, held.get(step)] for step, loss, _ in evidence.metrics])


def result_summary(evidence: training.Evidence, state: str, step: int | None) -> str:
    if state != "Completed":
        return "Results appear when the adapter finishes training."
    text = f"{step or 0:,} optimizer steps completed. "
    if evidence.metrics:
        text += f"Training loss {evidence.metrics[-1][1]:.4f}. "
    if evidence.validations:
        at, loss = evidence.validations[-1]
        text += f"Held-out loss {loss:.4f} at step {at:,}."
    return text


def config_line(spec: training.Spec) -> str:
    def name(path: str) -> str:
        return Path(path.rstrip("\\/")).name
    return (f"Base {name(spec.Base)} · bundle {name(spec.Bundle)} · {spec.Steps:,} steps · sequence {spec.SequenceLength} · rank {spec.Rank} · "
            f"learning rate {spec.LearningRate} · {spec.Device} · seed {spec.Seed}")


def build(window):
    services = window.services
    notice = Notice()
    state = {"run": None, "busy": None, "bundles": [], "models": [], "applying_preset": False, "prepared": None, "revision": 0,
             "running": None, "stopping": False, "serving": False, "live_refresh": 0.0, "filling": False}

    def field(title: str, widget: Gtk.Widget) -> Gtk.Box:
        return box(muted(title, small=True), widget, spacing=4)

    # ---- Configure ----
    bundle = dropdown([])
    base_box = dropdown([])
    bundle_path = Gtk.Entry(placeholder_text="Folder exported from Datasets", hexpand=True)
    base_path = Gtk.Entry(placeholder_text="Folder containing config.json", hexpand=True)
    python_path = Gtk.Entry(placeholder_text="AI Gym can set up Python for you", hexpand=True)
    # Add dataset counts tokens with the base model and Python chosen here.
    window.training_choice = lambda: (base_path.get_text().strip(), python_path.get_text().strip())
    preset = dropdown([p[0] for p in training.PRESETS] + ["Custom settings"])
    steps = Gtk.SpinButton.new_with_range(1, 100000, 1)
    sequence = Gtk.SpinButton.new_with_range(16, 4096, 16)
    rank = Gtk.SpinButton.new_with_range(1, 64, 1)
    # As on Windows: GPU · Automatic, CPU, and each GPU by name when there is more than one with a PyTorch backend.
    training_gpus = [a for a in gpu.detect() if pyrt.backend_for(a) is not None]
    compute_names = ["GPU · Automatic", "CPU"] + ([a.name for a in training_gpus] if len(training_gpus) > 1 else [])
    compute = dropdown(compute_names)
    compute.set_selected(0 if training_gpus else 1)

    def training_gpu():
        index = compute.get_selected()
        if index == 1 or not training_gpus:
            return None
        return training_gpus[index - 2] if index >= 2 else training_gpus[0]
    plan_line = muted("", small=True)

    def invalidate(*_args) -> None:
        """A changed draft no longer matches the run preflight prepared."""
        state["revision"] += 1
        state["prepared"] = None
        if state.get("built") and state["busy"] != "check":
            update_actions()

    def pick(entry: Gtk.Entry, title: str, folder: bool) -> None:
        dialog = Gtk.FileDialog(title=title)

        def picked(d, result) -> None:
            try:
                chosen = d.select_folder_finish(result) if folder else d.open_finish(result)
            except GLib.Error:
                return
            if chosen is not None and chosen.get_path():
                entry.set_text(chosen.get_path())
        (dialog.select_folder if folder else dialog.open)(window, None, picked)

    def browse(entry: Gtk.Entry, name: str, folder: bool) -> Gtk.Box:
        chooser = Gtk.Button(icon_name="folder-open-symbolic" if folder else "document-open-symbolic", tooltip_text=name)
        chooser.update_property([Gtk.AccessibleProperty.LABEL], [name])
        chooser.connect("clicked", lambda *_: pick(entry, name, folder))
        return row(entry, chooser)

    advanced = Gtk.Expander(label="Advanced settings", child=box(field("Optimizer steps", steps), field("Sequence length", sequence),
                                                                 field("LoRA rank", rank), spacing=8))

    def recipe_text() -> str:
        return f"{int(steps.get_value()):,} optimizer steps · {int(sequence.get_value()):,} tokens · rank {int(rank.get_value())}"

    def apply_preset(index: int) -> None:
        if index < len(training.PRESETS):
            _, s, q, r = training.PRESETS[index]
            state["applying_preset"] = True
            steps.set_value(s)
            sequence.set_value(q)
            rank.set_value(r)
            state["applying_preset"] = False
        elif not state["applying_preset"]:
            advanced.set_expanded(True)
        plan_line.set_text(recipe_text())

    def edited(*_args) -> None:
        if not state["applying_preset"]:
            state["applying_preset"] = True
            preset.set_selected(len(training.PRESETS))
            state["applying_preset"] = False
        plan_line.set_text(recipe_text())
        invalidate()

    preset.connect("notify::selected", lambda w, _p: apply_preset(w.get_selected()))
    for spin in (steps, sequence, rank):
        spin.connect("value-changed", edited)

    def bundle_picked(widget, _param) -> None:
        index = widget.get_selected()
        if not state["filling"] and 0 <= index < len(state["bundles"]):
            bundle_path.set_text(state["bundles"][index]["Path"])

    def base_picked(widget, _param) -> None:
        index = widget.get_selected()
        if not state["filling"] and 0 <= index < len(state["models"]):
            base_path.set_text(state["models"][index].path)
    bundle.connect("notify::selected", bundle_picked)
    base_box.connect("notify::selected", base_picked)
    apply_preset(0)

    check_button = button("Check setup", primary=True)
    inputs = card(heading("Run inputs", 20), field("Reviewed dataset bundle", bundle),
                  row(button("Open Datasets", lambda: window.navigate("Datasets")), button("Refresh choices", lambda: refresh_inputs())),
                  field("Local Transformers base model", base_box),
                  Gtk.Expander(label="Browse local paths", child=box(
                      field("Existing Python · optional", browse(python_path, "Choose Python", False)),
                      field("Local Transformers base model", browse(base_path, "Choose base model folder", True)),
                      field("Reviewed training bundle", browse(bundle_path, "Choose training bundle folder", True)), spacing=8)))
    recipe = card(heading("Training recipe", 20), field("Preset", preset),
                  muted("Use Quick check to try the training path with a short run. Use Standard for a longer experiment."),
                  field("Compute", compute), advanced, plan_line)
    configure = box(TwoPane(inputs, recipe, 5, 3, 770), row(check_button), spacing=14)

    # ---- Preflight ----
    checks = box(spacing=8)
    check_progress = muted("")
    check_art = Pose("training.checking", 117)
    check_art.set_valign(Gtk.Align.START)
    plan = muted("Choose inputs to check your run.")
    edit_inputs = button("Edit inputs", lambda: go(CONFIGURE))
    recheck = button("Recheck")
    start_prepared = button("Start training", primary=True)
    cancel_check = button("Cancel setup")
    cancel_check.set_visible(False)
    check_copy = box(heading("Readiness checks", 20), checks, spacing=10)
    check_copy.set_hexpand(True)
    readiness = card(row(check_copy, check_art, spacing=12), check_progress, row(edit_inputs, recheck, start_prepared, cancel_check))
    run_plan = card(heading("Run plan", 20), plan, muted("The base weights stay intact. Checkpoints and evidence are saved locally."))
    preflight = TwoPane(readiness, run_plan, 5, 3, 770)

    # ---- Run ----
    state_art = Pose("training.state.other", 84)
    run_name = heading("Training run", 20)
    state_pill = Gtk.Box()
    step_readout = muted("", small=True)
    start_button = button("Start training", primary=True)
    stop_button = button("Stop at checkpoint")
    stop_button.set_tooltip_text("Asks the runtime to stop at the next optimizer boundary. Committed checkpoints are kept.")
    serve_button = button("Serve adapter")
    cancel_serve = button("Cancel serving")
    cancel_serve.set_tooltip_text("Stops starting the adapter. Its process is ended; the trained adapter stays in the run folder.")
    cancel_serve.set_visible(False)
    reason = muted("", small=True)
    progress = Gtk.ProgressBar(hexpand=True, visible=False)
    progress.update_property([Gtk.AccessibleProperty.LABEL], ["Training progress"])
    title_box = box(run_name, row(state_pill, step_readout), spacing=4)
    title_box.set_hexpand(True)
    title_box.set_valign(Gtk.Align.CENTER)
    run_header = card(row(state_art, title_box, row(start_button, serve_button, stop_button, cancel_serve), spacing=12), progress, reason)

    loss_tile, set_loss = stat_tile("Latest training loss")
    held_tile, set_held = stat_tile("Latest held-out loss")
    checkpoint_tile, set_checkpoint = stat_tile("Latest checkpoint")
    elapsed_tile, set_elapsed = stat_tile("Elapsed")
    elapsed_tile.set_hexpand(False)
    chart = ChartView(window, LOSS_CHART, telemetry=True, compact=True, height=230)
    chart_card = card(chart, row(loss_tile, held_tile, checkpoint_tile, spacing=10))
    peek = Pose("training.chart", 135)
    peek.set_halign(Gtk.Align.END)
    peek.set_valign(Gtk.Align.START)
    peek.set_margin_end(16)
    chart_overlay = Gtk.Overlay(child=box(Gtk.Box(height_request=60), chart_card, spacing=0))
    chart_overlay.add_overlay(peek)
    chart_empty = muted("No optimizer steps recorded for this run yet. The loss chart appears after the first step.")
    checkpoints = box(spacing=6)
    activity = card(heading("Run activity", 18), checkpoints)
    details_line = muted("", small=True)
    live = Gtk.Label(xalign=0, wrap=True)
    live.set_wrap_mode(Pango.WrapMode.WORD_CHAR)
    folder_host = box(spacing=0)
    raw = mono("")
    raw.set_wrap(False)
    raw_scroll = Gtk.ScrolledWindow(child=raw, max_content_height=320, propagate_natural_height=True, hscrollbar_policy=Gtk.PolicyType.AUTOMATIC)
    raw_scroll.add_css_class("gym-message")
    raw_expander = Gtk.Expander(label="Raw evidence (JSON)", child=raw_scroll)
    evidence_expander = Gtk.Expander(label="Evidence and elapsed time", child=box(elapsed_tile, folder_host, raw_expander, spacing=8))
    details = card(heading("Run details", 18), details_line, live, evidence_expander)
    evidence_panes = TwoPane(box(chart_overlay, chart_empty, spacing=10), box(activity, details, spacing=14), 5, 3, 770)
    empty, empty_art, empty_title, empty_body = empty_state(
        "training.empty", "No training runs yet", "Fill in the inputs, then choose Check setup. A prepared run can be started, stopped at a checkpoint and resumed later.")
    empty_card = card(empty)
    run_view = box(run_header, evidence_panes, empty_card, spacing=14)

    # ---- Results ----
    result_text = muted("Choose a completed run to see its adapter and measurements.")
    compare_button = button("Compare on held-out prompts", primary=True)
    cancel_result_serve = button("Cancel serving")
    cancel_result_serve.set_visible(False)
    result_art = Pose("training.result", 184)
    result_copy = box(heading("Adapter results", 22), result_text, row(compare_button, cancel_result_serve, button("View run", lambda: go(RUN))), spacing=8)
    result_copy.set_hexpand(True)
    result_folder = box(spacing=0)
    results_view = box(tint(row(result_copy, result_art)), card(result_folder), spacing=14)

    # ---- History ----
    history = Gtk.ListBox(selection_mode=Gtk.SelectionMode.SINGLE)
    history.add_css_class("boxed-list")
    history_view = box(card(heading("Local runs", 20), muted("Every retained run, newest first. Paused runs resume from their latest committed checkpoint."), history))

    stack = Gtk.Stack(transition_type=Gtk.StackTransitionType.CROSSFADE)
    for name, title, view in ((CONFIGURE, "Configure", configure), (PREFLIGHT, "Preflight", preflight), (RUN, "Run", run_view),
                              (RESULTS, "Results", results_view), (HISTORY, "History", history_view)):
        stack.add_titled(view, name, title)
    switcher = Gtk.StackSwitcher(stack=stack, halign=Gtk.Align.START)
    content = box(notice, switcher, stack, spacing=14)

    def go(view: str) -> None:
        stack.set_visible_child_name(view)

    for entry in (python_path, base_path, bundle_path):
        entry.connect("changed", invalidate)
    compute.connect("notify::selected", invalidate)

    def run_state(run_id: str | None) -> str:
        return training.state(training.run_folder(run_id)) if run_id else ""

    def update_actions() -> None:
        run_id, busy = state["run"], window.lab_busy or state["busy"] is not None
        has_run = bool(run_id)
        current = run_state(run_id)
        servable = has_run and (training.run_folder(run_id) / "adapter-manifest.json").exists()
        running = state["running"] is not None
        run_header.set_visible(has_run)
        check_button.set_sensitive(not busy)
        recheck.set_sensitive(not busy)
        cancel_check.set_visible(state["busy"] == "check")
        start_prepared.set_sensitive(state["prepared"] is not None and state["prepared"] == run_id and current == "Ready" and not busy)
        start_button.set_visible(not running and current != "Completed")
        start_button.set_sensitive(has_run and training.resumable(run_id) and not busy)
        start_button.set_label("Start training" if current == "Ready" else "Resume training")
        compare_button.set_sensitive(servable and not busy)
        compare_button.set_label("Starting adapter…" if state["serving"] else "Compare on held-out prompts")
        result_art.set_visible(servable)
        serve_button.set_sensitive(servable and not busy)
        stop_button.set_sensitive(running and state["busy"] == "train" and not state["stopping"])
        stop_button.set_label("Saving checkpoint…" if state["stopping"] else "Stop at checkpoint")
        stop_button.set_visible(running and state["busy"] == "train")
        cancel_serve.set_visible(state["serving"])
        cancel_result_serve.set_visible(state["serving"])
        history.set_sensitive(not busy)
        text = (("A run is active. Stop at checkpoint keeps committed work." if running else
                 "Starting the adapter. Cancel serving stops it." if state["serving"] else "Another lab operation is active.") if busy
                else "Prepare or choose a retained run to enable training." if not has_run
                else "Serve adapter becomes available once this run has written its adapter." if not servable else "")
        reason.set_text(text)
        reason.set_visible(bool(text) and not running)

    def show_evidence(run_id: str, evidence: training.Evidence) -> None:
        status = evidence.status
        current = status.get("state") or "Unknown"
        clear(state_pill)
        state_pill.append(pill("Paused" if current == "Interrupted" else current, state_tone(current)))
        state_art.set_moment(brand.training_state_moment(current))
        if state["running"] != run_id:
            live.set_text(status.get("error") if isinstance(status.get("error"), str) else status.get("detail") if isinstance(status.get("detail"), str) else "")
        total = None
        run_name.set_text("Training run " + run_id[:8])
        line = ""
        try:
            spec = training.read_spec(run_id)
            total = spec.Steps
            run_name.set_text(models.friendly_name(Path(spec.Base.rstrip("\\/")).name))
            line = config_line(spec)
        except (OSError, ValueError, TypeError, KeyError):
            pass
        details_line.set_text(line)
        details_line.set_visible(bool(line))
        metrics, validations = evidence.metrics, evidence.validations
        step = status.get("step") if isinstance(status.get("step"), int) else metrics[-1][0] if metrics else None
        step_readout.set_text("" if step is None else f"Step {step:,}" if total is None else f"{step:,} / {total:,} optimizer steps")
        if validations:
            set_held(f"{validations[-1][1]:.4f}", f"at step {validations[-1][0]:,}")
        else:
            set_held("—", "")
        points = {c.step for c in evidence.checkpoints if c.step is not None}
        set_checkpoint(f"{max(points):,}" if points else "—", "committed" if points else "")
        chart.step_limit = total
        chart.checkpoints = points
        set_loss(f"{metrics[-1][1]:.4f}" if metrics else "—", f"at step {metrics[-1][0]:,}" if metrics else "")
        elapsed = status.get("elapsedSeconds") if isinstance(status.get("elapsedSeconds"), (int, float)) else metrics[-1][2] if metrics else None
        set_elapsed("—" if elapsed is None else charts.duration(float(elapsed)), "")
        if state["running"] != run_id:
            measurable = step is not None and total is not None and total > 0 and current in ("Training", "Interrupted", "Completed")
            progress.set_visible(measurable)
            if measurable:
                progress.set_fraction(min(step, total) / total)
        chart_overlay.set_visible(bool(metrics))
        chart_empty.set_visible(not metrics)
        chart.caption_override = f"{len(metrics):,} optimizer observations · {len(validations):,} held-out measurements"
        chart.set_tooltip_text(training.METRICS_WINDOW)
        chart.bind(loss_table(evidence), False, len(metrics))
        clear(checkpoints)
        for c in evidence.checkpoints:
            title = Gtk.Label(label=f"Checkpoint saved · step {c.step:,}" if c.step is not None else "Checkpoint details unavailable", xalign=0)
            title.add_css_class("gym-strong")
            item = box(title, muted("Saved " + datetime.fromtimestamp(c.saved).strftime("%d %b %Y, %H:%M"), small=True), spacing=2, css="gym-message")
            item.set_tooltip_text(f"{Path(evidence.folder) / c.directory} · {c.state}")
            checkpoints.append(item)
        if not evidence.checkpoints:
            checkpoints.append(muted("No committed checkpoint observed yet."))
        clear(folder_host)
        folder_host.append(value_row("Evidence folder", evidence.folder, folder=True))
        clear(result_folder)
        result_folder.append(value_row("Run artifacts", evidence.folder, folder=True))
        result_text.set_text(result_summary(evidence, current, step))
        raw.set_text(json.dumps(evidence.to_json(), indent=2, ensure_ascii=False))

    def show_run(run_id: str | None) -> None:
        state["run"] = run_id
        evidence_panes.set_visible(bool(run_id))
        empty_card.set_visible(not run_id)
        if run_id is None:
            result_text.set_text("Choose a completed run to see its adapter and measurements.")
            clear(result_folder)
        else:
            try:
                show_evidence(run_id, training.evidence(run_id))
            except (OSError, ValueError) as error:
                notice.show(str(error), "error")
        update_actions()

    def fill_history() -> None:
        runs = training.list_runs()
        clear(history)
        for item in runs:
            entry = Gtk.ListBoxRow()
            entry.run_id = item.id
            text = f"{item.id[:8]} · {item.shown_state}" + (f" · {item.base}" if item.base else "") + f" · {item.modified.astimezone():%d %b %Y %H:%M}"
            entry.set_child(row(Gtk.Label(label=text, xalign=0, hexpand=True), pill(item.shown_state, state_tone(item.state))))
            history.append(entry)
        empty_title.set_text("No training runs yet" if not runs else "Choose a run")
        empty_body.set_text("Fill in the inputs, then choose Check setup. A prepared run can be started, stopped at a checkpoint and resumed later." if not runs
                            else "Select a retained run in History to see its state, loss and checkpoints, or prepare a new one.")
        empty_art.set_moment("training.empty")

    def open_run(run_id: str) -> None:
        if (window.lab_busy or state["busy"]) and run_id != state["run"]:
            return
        show_run(run_id)
        go(RUN)

    history.connect("row-activated", lambda _b, r: open_run(r.run_id))
    window.refreshers["open-run"] = open_run

    def refresh_inputs() -> None:
        """Refresh choices: retained bundles and the library's Transformers chat models, matched to the paths shown."""
        def read():
            return training.recent_bundles(), [m for m in models.scan(models.library_roots())
                                               if not m.is_gguf and m.task == "Chat" and "GPTQ" not in m.format and "AWQ" not in m.format]

        def fill(result) -> None:
            bundles, bases = result
            state["bundles"], state["models"] = bundles, bases
            state["filling"] = True
            set_dropdown(bundle, [b["Name"] for b in bundles] or ["No exported bundles yet"])
            set_dropdown(base_box, [m.name for m in bases] or ["No local Transformers models found"])
            if bundles and not bundle_path.get_text():
                bundle_path.set_text(bundles[0]["Path"])
            if bases and not base_path.get_text():
                base_path.set_text(bases[0].path)
            match_choices()
            state["filling"] = False
        if not python_path.get_text():
            python_path.set_text(models.python_runtime() or "")
        run_async(read, fill, lambda error: notice.show(str(error), "warn"))

    def match_choices() -> None:
        def same(a: str, b: str) -> bool:
            return bool(a) and os.path.normpath(a) == os.path.normpath(b)
        filling = state["filling"]
        state["filling"] = True
        index = next((i for i, b in enumerate(state["bundles"]) if same(b["Path"], bundle_path.get_text().strip())), None)
        bundle.set_selected(index if index is not None else Gtk.INVALID_LIST_POSITION)
        index = next((i for i, m in enumerate(state["models"]) if same(m.path, base_path.get_text().strip())), None)
        base_box.set_selected(index if index is not None else Gtk.INVALID_LIST_POSITION)
        state["filling"] = filling

    def refresh() -> None:
        refresh_inputs()
        fill_history()
        if state["run"] is None:
            runs = training.list_runs()
            if runs:
                show_run(runs[0].id)
            else:
                show_run(None)
        else:
            show_run(state["run"])
        update_actions()

    def spec_values() -> dict:
        return {"Base": base_path.get_text().strip(), "Bundle": bundle_path.get_text().strip(), "Steps": int(steps.get_value()),
                "SequenceLength": int(sequence.get_value()), "Rank": int(rank.get_value())}

    check_cancel = threading.Event()

    def check_label(text: str) -> Gtk.Label:
        label = Gtk.Label(label=text, xalign=0, wrap=True)
        checks.append(label)
        return label

    def live_report(value: dict) -> str:
        text = training.live_line(value)
        if value.get("state") == "Training" and isinstance(value.get("step"), int) and isinstance(value.get("total"), int):
            text += f" · {value['step']}/{value['total']}"
        return text

    def check_setup() -> None:
        if window.lab_busy or state["busy"]:
            notice.show("Finish or cancel the current lab operation first.", "warn")
            return
        go(PREFLIGHT)
        state["prepared"] = None
        python = python_path.get_text().strip()
        base_text, bundle_text = base_path.get_text().strip(), bundle_path.get_text().strip()
        base_ready = bool(base_text) and Path(base_text).is_absolute() and (Path(base_text) / "config.json").is_file()
        bundle_ready = bool(bundle_text) and (Path(bundle_text) / "manifest.json").is_file()
        clear(checks)
        python_check = check_label("Checking Python and the selected compute device")
        check_label("Transformers model selected" if base_ready else "Choose a local Transformers model with config.json.")
        check_label("Training bundle selected" if bundle_ready else "Choose an exported training bundle.")
        plan.set_text(recipe_text() + " · " + compute_names[compute.get_selected()])
        check_progress.set_text("")
        check_art.set_moment("training.checking")
        if not base_ready or not bundle_ready:
            check_progress.set_text("Edit the inputs and recheck.")
            update_actions()
            return
        gpu_wanted = compute.get_selected() != 1
        adapter = training_gpu() if gpu_wanted else None
        sole = adapter is not None and sum(1 for a in training_gpus if pyrt.backend_for(a) == pyrt.backend_for(adapter)) == 1
        values = spec_values()
        try:
            training.Spec(Output="/", **values).validate()
        except ValueError as error:
            notice.show(str(error), "error")
            check_progress.set_text("Preflight did not pass. Review the reported issue.")
            return
        # Parity hook (window.py): one lab operation at a time; Esc and closing stop it at the next safe point.
        if not window.begin_operation(lambda: (check_cancel.set(), services.training.stop()), notice.show):
            return
        state["busy"] = "check"
        checked_revision = state["revision"]
        run_id = training.new_run_id()
        check_cancel.clear()
        check_progress.set_text("Checking packages, model and bundle integrity…")
        update_actions()

        def status(value: dict) -> None:
            on_main(lambda: (check_progress.set_text(live_report(value)), live.set_text(live_report(value))))

        def report(message: str) -> None:
            # Scope fits the runtime while the managed Python environment is prepared or installed.
            installing = "Preparing" in message or "install" in message.lower()
            on_main(lambda: (check_progress.set_text(message), installing and check_art.set_moment("runtime.setup")))

        def verified(plan_value) -> None:
            python_check.set_text("Verified Python runtime · " + plan_value.device_name)
            check_art.set_moment("training.checking")
            plan.set_text(f"{values['Steps']:,} optimizer steps · {values['SequenceLength']:,} tokens · rank {values['Rank']} · {plan_value.device_name}")
            state["running"] = run_id
            update_actions()

        def work():
            plan_value = pyrt.prepare_compute(gpu_wanted, adapter, sole, python, True, False, report, runtime_dialogs.ask_from_worker(window, check_cancel),
                                              check_cancel, read_driver=pyrt.nvidia_driver)
            values.update(Device=plan_value.device, DeviceName=plan_value.device_name if plan_value.gpu else None)
            on_main(verified, plan_value)
            return training.prepare(plan_value.python, values, status, services.training, run_id)

        def finish(ready: bool) -> None:
            state["busy"] = None
            state["running"] = None
            state["prepared"] = run_id if ready and checked_revision == state["revision"] else None
            check_progress.set_text("Preflight passed. No optimizer steps have run." if state["prepared"]
                                    else "The inputs changed during preflight. Recheck the current draft." if ready
                                    else "Preflight did not pass. Review the reported issue.")
            # Keep the run's evidence available when the engine created a folder.
            if training.run_folder(run_id).is_dir():
                state["run"] = run_id
            fill_history()
            show_run(state["run"])

        def done(_run_id: str) -> None:
            finish(True)

        def failed(error) -> None:
            check_art.set_moment("training.checking")
            stopped = isinstance(error, (pyrt.Declined,)) or check_cancel.is_set()
            notice.show("Cancelled. Retained evidence and committed checkpoints remain available." if stopped else str(error),
                        "info" if stopped else "error")
            finish(False)
        window.run_operation(work, done, failed)

    def start() -> None:
        go(RUN)
        run_id = state["run"]
        if not run_id:
            notice.show("Prepare or choose a retained run first.", "warn")
            return
        # Parity hook (window.py): one lab operation at a time; Esc and closing stop it at the next safe point.
        if not window.begin_operation(stop, notice.show):
            return
        state["busy"] = "train"
        state["running"] = run_id
        services.training_run = run_id
        progress.set_visible(True)
        update_actions()

        def status(value: dict) -> None:
            on_main(live_status, value)

        def live_status(value: dict) -> None:
            text = live_report(value)
            live.set_text(text)
            window.set_status("Training lab · " + text)
            progress.set_visible(True)
            total, step = value.get("total"), value.get("step")
            if value.get("state") == "Training" and isinstance(total, int) and total > 0 and isinstance(step, int):
                progress.set_fraction(min(step, total) / total)
            else:
                progress.pulse()
            # Evidence (chart, checkpoints) is re-read at most every 1.5 s.
            if state["run"] == run_id and time.monotonic() - state["live_refresh"] > 1.5:
                state["live_refresh"] = time.monotonic()
                try:
                    show_evidence(run_id, training.evidence(run_id))
                except (OSError, ValueError):
                    pass  # The next status change retries; the final read after the run reports errors.

        def work():
            return training.start(run_id, status, services.training)

        def finish(message: str, tone: str, view: str | None = None) -> None:
            state["busy"] = None
            state["running"] = None
            state["stopping"] = False
            services.training_run = None
            window.set_status("")
            notice.show(message, tone)
            fill_history()
            show_run(run_id)
            if view:
                go(view)

        def failed(error) -> None:
            if isinstance(error, training.Stopped) or run_state(run_id) == "Interrupted":
                finish("Training stopped at a checkpoint. Committed checkpoints are kept; choose Resume training to continue from the latest one.", "info")
            else:
                finish(str(error), "error")
        window.run_operation(work, lambda _r: finish("Training completed. The adapter is ready to serve and compare.", "success", RESULTS), failed)

    def stop() -> None:
        if state["running"] is None or state["busy"] != "train" or state["stopping"]:
            return
        state["stopping"] = True
        services.training.stop()
        update_actions()

    serve_cancel = {"event": threading.Event()}

    def report_readiness(connection: connections.Connection) -> bool:
        chat = connection.last_check(connections.CHAT) or {}
        if chat.get("State") == "Passed":
            notice.show("Adapter connected. Stop it from Models & connections when you are finished.", "success")
            return True
        notice.show(f"The adapter is serving, but its chat check did not pass. {chat.get('Detail') or ''} Check the connection in Models & connections."
                    .replace("  ", " "), "warn")
        return False

    def serve(then_compare: bool) -> None:
        run_id = state["run"]
        if not run_id:
            notice.show("Choose a completed training run.", "warn")
            return
        adapter_path = str(training.run_folder(run_id) / "adapter")
        running_server = next((s for s in services.serving.servers if s.process.poll() is None and s.adapter == adapter_path), None)
        try:
            bundle_dataset = training.bundle_id(training.read_spec(run_id).Bundle)
        except (OSError, ValueError, TypeError, KeyError):
            bundle_dataset = None

        def to_compare(connection: connections.Connection) -> None:
            if not report_readiness(connection):
                return
            window.navigate("Compare models")
            window.refreshers.get("compare-candidate", lambda _c: None)(connection.id)
            if bundle_dataset:
                window.refreshers.get("compare-dataset", lambda _d: None)(bundle_dataset)
        if running_server is not None:
            if then_compare:
                to_compare(running_server.connection)
            else:
                report_readiness(running_server.connection)
            return
        cancel = serve_cancel["event"] = threading.Event()
        # Parity hook (window.py): one lab operation at a time; Esc and closing stop it at the next safe point.
        if not window.begin_operation(cancel.set, notice.show):
            return
        state["busy"] = "serve"
        state["serving"] = True
        progress.set_visible(True)
        update_actions()

        def work():
            return models.serve_adapter(services.serving, run_id, lambda text: on_main(lambda: (live.set_text(text), progress.pulse())), cancel)

        def ended() -> None:
            state["busy"] = None
            state["serving"] = False
            progress.set_visible(False)
            show_run(state["run"])

        def done(server) -> None:
            ended()
            services.changed()
            if then_compare:
                to_compare(server.connection)
            else:
                report_readiness(server.connection)

        def failed(error) -> None:
            ended()
            notice.show("Cancelled. Retained evidence and committed checkpoints remain available." if cancel.is_set() else str(error),
                        "info" if cancel.is_set() else "error")
        window.run_operation(work, done, failed)

    def use_bundle(path: str) -> None:
        """Use in Training lab, from Datasets: the new bundle fills in, then Configure opens."""
        bundle_path.set_text(path)
        refresh_inputs()
        go(CONFIGURE)

    check_button.connect("clicked", lambda *_: check_setup())
    recheck.connect("clicked", lambda *_: check_setup())
    cancel_check.connect("clicked", lambda *_: (check_cancel.set(), services.training.stop()))
    start_button.connect("clicked", lambda *_: start())
    start_prepared.connect("clicked", lambda *_: start())
    stop_button.connect("clicked", lambda *_: stop())
    serve_button.connect("clicked", lambda *_: serve(False))
    compare_button.connect("clicked", lambda *_: serve(True))
    cancel_serve.connect("clicked", lambda *_: serve_cancel["event"].set())
    cancel_result_serve.connect("clicked", lambda *_: serve_cancel["event"].set())
    window.use_training_bundle = use_bundle
    window.operation_listeners.append(update_actions)
    window.demo["Training lab"] = lambda: training.list_runs() and open_run(training.list_runs()[0].id)
    window.demo["Training view"] = go
    window.demo["Training chart"] = chart
    window.training_chart = chart_overlay
    window.training_details = details
    window.demo["Training details"] = lambda: (evidence_expander.set_expanded(True), raw_expander.set_expanded(True))
    window.demo["Training chart tools"] = lambda: chart.tools.set_active(True)

    def demo_preflight() -> None:
        """Preflight as it looks once setup passed, for screenshots (no Python is run)."""
        go(PREFLIGHT)
        clear(checks)
        check_label("Verified Python runtime · CPU")
        check_label("Transformers model selected")
        check_label("Training bundle selected")
        plan.set_text(recipe_text() + " · CPU")
        check_progress.set_text("Preflight passed. No optimizer steps have run.")
    window.demo["Training preflight"] = demo_preflight

    def new_run() -> None:
        invalidate()
        refresh_inputs()
        go(CONFIGURE)
    state["built"] = True
    show_run(None)
    # Parity hook: an unreadable model-library.json is reported, as on Windows, and kept as it is.
    if models.library_settings_error():
        notice.show(models.library_settings_error(), "warn")
    return page("Training lab", "Prepare, run and evaluate local LoRA adapters.", content, button("New run", new_run)), refresh
