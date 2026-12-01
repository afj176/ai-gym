"""Home: the next step in the practice loop, with counts of what is saved."""
from __future__ import annotations

from gi.repository import Gtk

from .. import brand, compare, datasets, store, training
from .common import Pose, box, button, card, heading, muted, page, row, run_async, spacer, tint


def build(window):
    headline = heading("Train your first adapter", 29)
    detail = muted("Start with JSONL conversations you want your local model to learn from.")
    action = button("Open Datasets", primary=True)
    art = Pose("home.welcome", 206)
    target = {"route": "Datasets", "run": None}

    def go() -> None:
        window.navigate(target["route"])
        if target["route"] == "Training lab" and target["run"]:
            window.refreshers.get("open-run", lambda _r: None)(target["run"])
    action.connect("clicked", lambda *_: go())
    copy = box(headline, detail, row(action), spacing=10)
    copy.set_hexpand(True)
    copy.set_valign(Gtk.Align.CENTER)
    hero = tint(row(copy, art, spacing=16))

    lines = {name: muted(text) for name, text in (
        ("data", "Review examples and export a training bundle."),
        ("training", "Choose a local base model and a reviewed bundle."),
        ("comparison", "Read both answers against the same held-out prompt."))}

    def destination(name: str, key: str, route: str, link: str) -> Gtk.Box:
        text = box(heading(name, 16), lines[key], spacing=2)
        text.set_hexpand(True)
        open_button = button(link, lambda: window.navigate(route))
        open_button.set_valign(Gtk.Align.CENTER)
        return row(text, open_button)

    workflow = card(heading("Your workflow", 20),
                    destination("Datasets", "data", "Datasets", "Review data"),
                    destination("Training lab", "training", "Training lab", "Open training"),
                    destination("Compare models", "comparison", "Compare models", "Open comparison"))
    resources = row(button("Models & connections", lambda: window.navigate("Models & connections")), spacer(),
                    button("Agent lab", lambda: window.navigate("Agent lab")))

    def read():
        saved = datasets.load(store.root())[0]
        runs = training.list_runs()
        return saved, runs, compare.list_evidence()

    def show(result) -> None:
        saved, runs, evidence = result
        lines["data"].set_text(f"{len(saved):,} saved · {sum(len(d.examples) for d in saved):,} conversations" if saved else "Review examples and export a training bundle.")
        lines["training"].set_text(f"{len(runs):,} retained · {sum(1 for r in runs if r.state == 'Completed'):,} completed" if runs else "Choose a local base model and a reviewed bundle.")
        lines["comparison"].set_text(f"{len(evidence):,} saved comparisons" if evidence else "Read both answers against the same held-out prompt.")
        if runs:
            latest = runs[0]
            paused = latest.state == "Interrupted"
            headline.set_text("Pick up where you left off" if paused else "Open your latest run")
            detail.set_text(f"{latest.base} · {'Paused at checkpoint' if paused else latest.state}")
            action.set_label("Open run")
            target.update(route="Training lab", run=latest.id)
            known = {"Interrupted", "Completed", "Training", "Starting", "Resuming", "Ready"}
            state = {"Starting": "Training", "Resuming": "Training"}.get(latest.state, latest.state)
            art.set_moment(f"home.latest.{state if state in known else 'other'}")
        elif saved:
            headline.set_text("Set up your first run")
            detail.set_text("Use a reviewed bundle to train a local LoRA adapter.")
            action.set_label("Open Training lab")
            target.update(route="Training lab", run=None)
            art.set_moment("home.set-up-run")
        else:
            headline.set_text("Train your first adapter")
            detail.set_text("Start with JSONL conversations you want your local model to learn from.")
            action.set_label("Open Datasets")
            target.update(route="Datasets", run=None)
            art.set_moment("home.welcome")

    def refresh() -> None:
        run_async(read, show)

    content = box(hero, workflow, resources, spacing=16)
    return page("Home", "Your datasets, local models and adapter experiments.", content), refresh
