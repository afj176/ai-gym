"""Training lab: configure a LoRA run, check setup, train with stop-at-checkpoint and resume, then compare."""
from __future__ import annotations

import threading
from pathlib import Path

from gi.repository import Adw, GLib, Gtk

from .. import brand, models, training
from .common import (Notice, Pose, box, button, card, clear, dropdown, empty_state, heading, muted, on_main, page, pill,
                     row, run_async, set_dropdown, spacer, state_tone, tile, tint)

COMPUTE = (("CPU", "cpu"), ("GPU · NVIDIA CUDA", "cuda"), ("GPU · AMD ROCm", "rocm"), ("GPU · Intel XPU", "xpu"))


def _hex(color: str) -> tuple[float, float, float]:
    value = color.lstrip("#")
    return tuple(int(value[i:i + 2], 16) / 255 for i in (0, 2, 4))  # type: ignore[return-value]


class LossChart(Gtk.DrawingArea):
    def __init__(self, theme) -> None:
        super().__init__(content_height=250, hexpand=True)
        self.theme = theme
        self.training: list[tuple[int, float]] = []
        self.held: list[tuple[int, float]] = []
        self.set_draw_func(self._draw)

    def update(self, training_points, held_points) -> None:
        self.training, self.held = list(training_points), list(held_points)
        self.queue_draw()

    def _draw(self, _area, cr, width: int, height: int) -> None:
        colors = self.theme.colors
        points = self.training + self.held
        if not points:
            return
        left, right, top, bottom = 44, 12, 12, 26
        steps = [p[0] for p in points]
        losses = [p[1] for p in points]
        x0, x1 = min(steps), max(max(steps), min(steps) + 1)
        y0, y1 = min(losses), max(losses)
        if y1 - y0 < 1e-9:
            y0, y1 = y0 - 0.5, y1 + 0.5
        sx = lambda s: left + (s - x0) / (x1 - x0) * (width - left - right)  # noqa: E731
        sy = lambda v: top + (y1 - v) / (y1 - y0) * (height - top - bottom)  # noqa: E731
        cr.set_source_rgb(*_hex(colors["border"]))
        cr.set_line_width(1)
        for i in range(5):
            y = top + i * (height - top - bottom) / 4
            cr.move_to(left, y)
            cr.line_to(width - right, y)
        cr.stroke()
        cr.set_source_rgb(*_hex(colors["muted"]))
        cr.set_font_size(11)
        for i in range(5):
            value = y1 - i * (y1 - y0) / 4
            cr.move_to(2, top + i * (height - top - bottom) / 4 + 4)
            cr.show_text(f"{value:.2f}")
        cr.move_to(left, height - 6)
        cr.show_text(f"step {x0}")
        cr.move_to(width - right - 60, height - 6)
        cr.show_text(f"step {x1}")
        for series, color, dash in ((self.training, colors["accent"], []), (self.held, colors["heldOut"], [6, 4])):
            if not series:
                continue
            cr.set_source_rgb(*_hex(color))
            cr.set_line_width(2.2)
            cr.set_dash(dash)
            for i, (s, v) in enumerate(series):
                (cr.move_to if i == 0 else cr.line_to)(sx(s), sy(v))
            cr.stroke()
            if len(series) == 1:
                cr.arc(sx(series[0][0]), sy(series[0][1]), 3, 0, 6.3)
                cr.fill()
        cr.set_dash([])


def build(window):
    services = window.services
    notice = Notice()
    state = {"run": None, "busy": None, "bundles": [], "models": [], "applying_preset": False}

    # ---- Configure ----
    bundle = dropdown([])
    bundle_path = Gtk.Entry(placeholder_text="Training bundle folder", hexpand=True)
    base_box = dropdown([])
    base_path = Gtk.Entry(placeholder_text="Local Transformers base model folder (config.json and safetensors)", hexpand=True)
    python_path = Gtk.Entry(placeholder_text="Python with torch, transformers and peft", hexpand=True)
    preset = dropdown([p[0] for p in training.PRESETS] + ["Custom settings"])
    steps = Gtk.SpinButton.new_with_range(1, 100000, 1)
    sequence = Gtk.SpinButton.new_with_range(16, 4096, 16)
    rank = Gtk.SpinButton.new_with_range(1, 64, 1)
    compute = dropdown([c[0] for c in COMPUTE])
    plan_line = muted("", small=True)

    def choose_folder(entry: Gtk.Entry, title: str) -> None:
        dialog = Gtk.FileDialog(title=title)

        def picked(d, result) -> None:
            try:
                folder = d.select_folder_finish(result)
            except GLib.Error:
                return
            entry.set_text(folder.get_path())
        dialog.select_folder(window, None, picked)

    def apply_preset(index: int) -> None:
        if index < len(training.PRESETS):
            _, s, q, r = training.PRESETS[index]
            state["applying_preset"] = True
            steps.set_value(s)
            sequence.set_value(q)
            rank.set_value(r)
            state["applying_preset"] = False
        plan_line.set_text(f"{int(steps.get_value()):,} optimizer steps · {int(sequence.get_value()):,} tokens · rank {int(rank.get_value())}")

    def edited(*_args) -> None:
        if not state["applying_preset"]:
            preset.set_selected(len(training.PRESETS))
        apply_preset(len(training.PRESETS) + 1)

    preset.connect("notify::selected", lambda w, _p: apply_preset(w.get_selected()))
    for spin in (steps, sequence, rank):
        spin.connect("value-changed", edited)
    bundle.connect("notify::selected", lambda w, _p: state["bundles"] and w.get_selected() < len(state["bundles"]) and bundle_path.set_text(state["bundles"][w.get_selected()]["Path"]))
    base_box.connect("notify::selected", lambda w, _p: state["models"] and w.get_selected() < len(state["models"]) and base_path.set_text(state["models"][w.get_selected()].path))
    apply_preset(0)

    check_button = button("Check setup", primary=True)
    cancel_check = button("Cancel")
    cancel_check.set_visible(False)
    check_progress = muted("")
    check_art = Pose("training.checking", 117)
    check_art.set_visible(False)

    def labeled(label: str, *widgets: Gtk.Widget) -> Gtk.Box:
        return box(Gtk.Label(label=label, xalign=0), row(*widgets), spacing=4)

    inputs = card(heading("Run inputs", 20),
                  labeled("Reviewed dataset bundle", bundle), row(bundle_path, button("Choose…", lambda: choose_folder(bundle_path, "Choose a training bundle")), button("Open Datasets", lambda: window.navigate("Datasets"))),
                  labeled("Local Transformers base model", base_box), row(base_path, button("Choose…", lambda: choose_folder(base_path, "Choose the base model folder"))),
                  labeled("Python runtime", python_path))
    recipe = card(heading("Training recipe", 20), labeled("Preset", preset), labeled("Optimizer steps", steps), labeled("Sequence length (tokens)", sequence),
                  labeled("LoRA rank", rank), labeled("Compute", compute), plan_line)
    recipe.set_size_request(320, -1)
    recipe.set_valign(Gtk.Align.START)
    inputs.set_hexpand(True)
    configure = box(row(inputs, recipe, spacing=16), row(check_button, cancel_check, check_progress, spacer(), check_art), spacing=14)

    # ---- Run ----
    state_art = Pose("training.state.other", 84)
    run_name = heading("Training run", 20)
    state_pill = Gtk.Box()
    step_readout = muted("", small=True)
    start_button = button("Start training", primary=True)
    stop_button = button("Stop at checkpoint")
    serve_button = button("Serve adapter")
    compare_button = button("Compare on held-out prompts", primary=True)
    reason = muted("", small=True)
    progress = Gtk.ProgressBar(hexpand=True)
    live = muted("")
    actions = row(start_button, stop_button, serve_button)
    title_box = box(run_name, row(state_pill, step_readout), spacing=4)
    title_box.set_hexpand(True)
    run_header = card(row(state_art, title_box, actions, spacing=12), progress, live, reason)

    loss_tile, loss_value = tile("Latest training loss")
    held_tile, held_value = tile("Latest held-out loss")
    checkpoint_tile, checkpoint_value = tile("Latest checkpoint")
    for t in (loss_tile, held_tile, checkpoint_tile):
        t.set_hexpand(True)
    chart = LossChart(window.theme)
    chart_card = card(heading("Loss per optimizer step", 16), chart, row(loss_tile, held_tile, checkpoint_tile))
    peek = Pose("training.chart", 135)
    peek.set_halign(Gtk.Align.END)
    peek.set_valign(Gtk.Align.START)
    peek.set_margin_end(16)
    chart_overlay = Gtk.Overlay(child=box(Gtk.Box(height_request=60), chart_card, spacing=0))
    chart_overlay.add_overlay(peek)
    chart_empty = muted("No optimizer steps recorded for this run yet. The loss chart appears after the first step.")
    checkpoints = box(spacing=6)
    details = card(heading("Run activity", 18), checkpoints)
    result_art = Pose("training.result", 184)
    result_copy = box(heading("Adapter results", 22), muted("The trained adapter is saved with its identity and file hashes. Serve it beside its base model, then compare it on held-out prompts."),
                      row(compare_button), spacing=8)
    result_copy.set_hexpand(True)
    result_banner = tint(row(result_copy, result_art))
    evidence_box = box(run_header, result_banner, chart_overlay, chart_empty, details, spacing=14)
    empty, _art, _t, _b = empty_state("training.empty", "No training runs yet", "Fill in the inputs, then choose Check setup. A prepared run can be started, stopped at a checkpoint and resumed later.")
    empty_card = card(empty)
    run_view = box(evidence_box, empty_card, spacing=14)

    # ---- History ----
    history = Gtk.ListBox(selection_mode=Gtk.SelectionMode.SINGLE)
    history.add_css_class("boxed-list")
    history_view = box(card(heading("Run history", 20), muted("Every retained run, newest first. Paused runs resume from their latest committed checkpoint."), history))

    stack = Gtk.Stack(transition_type=Gtk.StackTransitionType.CROSSFADE)
    stack.add_titled(configure, "configure", "Configure")
    stack.add_titled(run_view, "run", "Run")
    stack.add_titled(history_view, "history", "History")
    switcher = Gtk.StackSwitcher(stack=stack, halign=Gtk.Align.START)
    switcher.set_halign(Gtk.Align.START)
    content = box(notice, switcher, stack, spacing=14)

    def update_actions() -> None:
        run_id = state["run"]
        busy = state["busy"]
        running = busy in ("train",)
        run_state = training.state(training.run_folder(run_id)) if run_id else ""
        servable = bool(run_id) and (training.run_folder(run_id) / "adapter-manifest.json").exists()
        evidence_box.set_visible(bool(run_id))
        empty_card.set_visible(not run_id)
        start_button.set_visible(not running and run_state != "Completed")
        start_button.set_sensitive(bool(run_id) and training.resumable(run_id) and busy is None)
        start_button.set_label("Start training" if run_state == "Ready" else "Resume training")
        stop_button.set_visible(running)
        stop_button.set_sensitive(running and services.training.stop_requested is None)
        stop_button.set_label("Saving checkpoint…" if services.training.stop_requested else "Stop at checkpoint")
        serve_button.set_sensitive(servable and busy is None)
        compare_button.set_sensitive(servable and busy is None)
        result_banner.set_visible(servable)
        check_button.set_sensitive(busy is None)
        cancel_check.set_visible(busy == "check")
        reason.set_text("A run is active. Stop at checkpoint keeps committed work." if running
                        else "Starting the adapter." if busy == "serve"
                        else "Another lab operation is active." if busy
                        else "" if servable else "Serve adapter becomes available once this run has written its adapter.")

    def show_status(status: dict) -> None:
        run_state = status.get("state", "Unknown")
        clear(state_pill)
        state_pill.append(pill("Paused" if run_state == "Interrupted" else run_state, state_tone(run_state)))
        state_art.set_moment(brand.training_state_moment(run_state))
        step, total = status.get("step"), status.get("total")
        step_readout.set_text(f"Step {step:,} of {total:,}" if isinstance(step, int) and isinstance(total, int) else "")
        progress.set_fraction(min(1, step / total) if isinstance(step, int) and isinstance(total, int) and total else 0)
        live.set_text(status.get("error") or training.live_line(status))

    def show_run(run_id: str | None) -> None:
        state["run"] = run_id
        if run_id:
            evidence = training.evidence(run_id)
            run_name.set_text("Training run " + run_id[:8])
            show_status(evidence.status)
            chart.update([(s, l) for s, l, _ in evidence.metrics], evidence.validations)
            chart_overlay.set_visible(bool(evidence.metrics))
            chart_empty.set_visible(not evidence.metrics)
            loss_value.set_text(f"{evidence.metrics[-1][1]:.4f}" if evidence.metrics else "—")
            held_value.set_text(f"{evidence.validations[-1][1]:.4f}" if evidence.validations else "—")
            checkpoint_value.set_text(f"Step {evidence.latest['step']:,}" if evidence.latest else "—")
            clear(checkpoints)
            for name, step, _ in evidence.checkpoints:
                checkpoints.append(row(pill("Committed" if step is not None else "Metadata unavailable", "success" if step is not None else "warn"),
                                       Gtk.Label(label=f"{name} · step {step}" if step is not None else name, xalign=0)))
            if not evidence.checkpoints:
                checkpoints.append(muted("No committed checkpoints yet."))
        update_actions()

    def fill_history() -> None:
        clear(history)
        for item in training.list_runs():
            entry = Gtk.ListBoxRow()
            entry.run_id = item.id
            text = f"{item.id[:8]} · {item.shown_state}" + (f" · {item.base}" if item.base else "") + f" · {item.modified.astimezone():%d %b %Y %H:%M}"
            entry.set_child(row(Gtk.Label(label=text, xalign=0, hexpand=True), pill(item.shown_state, state_tone(item.state))))
            history.append(entry)

    def open_run(run_id: str) -> None:
        show_run(run_id)
        stack.set_visible_child_name("run")

    history.connect("row-activated", lambda _b, r: open_run(r.run_id))
    window.refreshers["open-run"] = open_run

    def refresh() -> None:
        def read():
            return training.recent_bundles(), [m for m in models.scan(models.library_roots()) if not m.is_gguf and m.task == "Chat" and "GPTQ" not in m.format and "AWQ" not in m.format]

        def fill(result) -> None:
            bundles, bases = result
            state["bundles"], state["models"] = bundles, bases
            set_dropdown(bundle, [b["Name"] for b in bundles] or ["No exported bundles yet"])
            set_dropdown(base_box, [m.name for m in bases] or ["No local Transformers models found"])
            if bundles and not bundle_path.get_text():
                bundle_path.set_text(bundles[0]["Path"])
            if bases and not base_path.get_text():
                base_path.set_text(bases[0].path)
        if not python_path.get_text():
            python_path.set_text(models.python_runtime() or "")
        run_async(read, fill)
        fill_history()
        if state["run"] is None:
            runs = training.list_runs()
            if runs:
                show_run(runs[0].id)
        else:
            show_run(state["run"])
        update_actions()

    def spec_values() -> dict:
        return {"Base": base_path.get_text().strip(), "Bundle": bundle_path.get_text().strip(), "Steps": int(steps.get_value()),
                "SequenceLength": int(sequence.get_value()), "Rank": int(rank.get_value())}

    check_cancel = threading.Event()

    def check_setup() -> None:
        python = python_path.get_text().strip()
        backend = COMPUTE[compute.get_selected()][1]
        values = spec_values()
        try:
            training.Spec(Output="/", **values).validate()
        except ValueError as error:
            notice.show(str(error), "error")
            return
        state["busy"] = "check"
        check_cancel.clear()
        check_art.set_visible(True)
        update_actions()

        def status(value: dict) -> None:
            on_main(check_progress.set_text, training.live_line(value))

        def work():
            if backend != "cpu":
                on_main(check_progress.set_text, "Checking PyTorch on the selected GPU…")
                probe = training.probe_device(python, backend)
                if probe.get("Error"):
                    raise RuntimeError(f"{probe['Error']} Choose CPU, or fix the GPU setup and check again.")
                values.update(Device=probe["Device"], DeviceName=probe.get("DeviceName"))
            return training.prepare(python, values, status, services.training)

        def done(run_id: str) -> None:
            state["busy"] = None
            check_art.set_visible(False)
            check_progress.set_text("")
            notice.show("Setup checks passed. Review the run plan, then choose Start training.", "success")
            open_run(run_id)
            fill_history()

        def failed(error) -> None:
            state["busy"] = None
            check_art.set_visible(False)
            check_progress.set_text("")
            notice.show(str(error), "error")
            update_actions()
        run_async(work, done, failed)

    def start() -> None:
        run_id = state["run"]
        state["busy"] = "train"
        services.training_run = run_id
        update_actions()

        def status(value: dict) -> None:
            on_main(lambda: (show_status(value), refresh_chart()))

        def refresh_chart() -> None:
            evidence = training.evidence(run_id)
            chart.update([(s, l) for s, l, _ in evidence.metrics], evidence.validations)
            chart_overlay.set_visible(bool(evidence.metrics))
            chart_empty.set_visible(not evidence.metrics)
            if evidence.metrics:
                loss_value.set_text(f"{evidence.metrics[-1][1]:.4f}")
            window.set_status(f"Training {run_id[:8]} · {training.live_line(value_holder.get('v', {}))}")

        value_holder: dict = {}

        def work():
            return training.start(run_id, lambda v: (value_holder.update(v=v), status(v)), services.training)

        def finish(message: str, tone: str) -> None:
            state["busy"] = None
            services.training_run = None
            window.set_status("")
            notice.show(message, tone)
            show_run(run_id)
            fill_history()

        def failed(error) -> None:
            if isinstance(error, training.Stopped):
                finish("Training stopped at a checkpoint. Committed checkpoints are kept; choose Resume training to continue from the latest one.", "info")
            else:
                finish(str(error), "error")
        run_async(work, lambda _r: finish("Training completed. The adapter is ready to serve and compare.", "success"), failed)

    def stop() -> None:
        services.training.stop()
        update_actions()

    def serve(then_compare: bool) -> None:
        run_id = state["run"]
        state["busy"] = "serve"
        update_actions()
        cancel = threading.Event()

        def work():
            return models.serve_adapter(services.serving, run_id, lambda text: on_main(live.set_text, text), cancel)

        def done(server) -> None:
            state["busy"] = None
            update_actions()
            services.changed()
            notice.show(f"The adapter is running as {server.connection.display_name}. It is saved as a connection for Compare models and Agent lab.", "success")
            if then_compare:
                window.navigate("Compare models")
                window.refreshers.get("compare-candidate", lambda _c: None)(server.connection.id)

        def failed(error) -> None:
            state["busy"] = None
            update_actions()
            notice.show(str(error), "error")
        run_async(work, done, failed)

    check_button.connect("clicked", lambda *_: check_setup())
    cancel_check.connect("clicked", lambda *_: services.training.stop())
    start_button.connect("clicked", lambda *_: start())
    stop_button.connect("clicked", lambda *_: stop())
    serve_button.connect("clicked", lambda *_: serve(False))
    compare_button.connect("clicked", lambda *_: serve(True))
    window.demo["Training lab"] = lambda: training.list_runs() and open_run(training.list_runs()[0].id)
    show_run(None)
    return page("Training lab", "Prepare, run and evaluate local LoRA adapters.", content, button("New run", lambda: (state.update(run=None), stack.set_visible_child_name("configure"), update_actions()))), refresh
