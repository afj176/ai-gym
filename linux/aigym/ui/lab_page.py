"""Agent lab: plan with a local chat model, then review and approve every step before it runs.

Autopilot's hub.* steps show what they did on the Datasets screens as they complete (window.autopilot_show), and a
finished search or review has the planning model fill in the remaining steps from its real result (lab.refine).
"""
from __future__ import annotations

import json
import threading

from gi.repository import Gtk

from .. import capacity, connections, datasets, lab, store
from .common import (Notice, Pose, box, button, card, clear, dropdown, empty_state, eyebrow, heading, mono, muted, on_main,
                     page, pill, row, run_async, set_dropdown, spacer, state_tone, tint)


def chat_choices(items: list[connections.Connection]) -> list[connections.Connection]:
    """AiModelChoices.For(Chat)."""
    chosen = []
    for c in items:
        last = c.last_check(connections.CHAT)
        if c.managed_capability is not None and c.managed_capability != connections.CHAT:
            continue
        if last and last.get("State") == "Unavailable":
            continue
        other_passed = any(x.get("State") == "Passed" and x.get("Capability") not in (connections.MODELS, connections.CHAT) for x in c.checks)
        if (last and last.get("State") == "Passed") or c.managed_capability == connections.CHAT or not other_passed:
            chosen.append(c)
    return chosen


EFFECTS = {
    "ModelRequest": "Sends a request to the bound local model. ",
    "Network": "Reads from Hugging Face over HTTPS; nothing is saved. ",
    "SavesFiles": "Reads rows from Hugging Face and saves a new dataset, not approved for export. ",
    "Read": "Reads local data only. ",
}


def build(window):
    notice = Notice()
    state = {"agents": [], "datasets": [], "runs": [], "run": None, "busy": None, "loads": 0}
    agent_box = dropdown([])
    dataset_box = dropdown([])
    objective = Gtk.TextView(wrap_mode=Gtk.WrapMode.WORD_CHAR, top_margin=8, bottom_margin=8, left_margin=8, right_margin=8)
    objective.set_size_request(-1, 90)
    objective.add_css_class("card")
    propose_button = button("Propose plan", primary=True)
    cancel_button = button("Cancel")
    cancel_button.set_visible(False)
    plan_card = card(heading("Plan an experiment", 20),
                     muted(f"The model can only choose from {len(lab.TOOLS)} fixed tools, including Autopilot's Hugging Face search, review and import. "
                           "Nothing runs until you review that step's exact arguments."),
                     row(box(Gtk.Label(label="Chat connection", xalign=0), agent_box, spacing=4), box(Gtk.Label(label="Dataset", xalign=0), dataset_box, spacing=4)),
                     box(Gtk.Label(label="Objective", xalign=0), objective, spacing=4), row(propose_button, cancel_button))
    runs_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.SINGLE)
    runs_list.add_css_class("boxed-list")
    saved_card = card(heading("Saved experiments", 18), runs_list)

    title = heading("", 20)
    state_box = Gtk.Box()
    steps_box = box(spacing=10)
    review_art = Pose("lab.review-step", 117)
    review_title = heading("", 16)
    review_args = mono("")
    review_effect = muted("", small=True)
    approve = Gtk.CheckButton(label="I reviewed the next step's exact arguments and want to run it.")
    run_step = button("Run reviewed step", primary=True)
    review_copy = box(eyebrow("Next step"), review_title, review_effect, review_args, approve, row(run_step), spacing=8)
    review_copy.set_hexpand(True)
    review = tint(row(review_copy, review_art))
    done_art = Pose("lab.done", 144)
    done = tint(row(box(heading("Every step completed", 20), muted("Results are observations from your local tools and model. Review them before drawing conclusions.")), spacer(), done_art))
    remove_button = button("Remove experiment", destructive=True)
    detail = card(row(title, spacer(), state_box), review, done, steps_box, row(spacer(), remove_button))
    empty, empty_art, _t, _b = empty_state("lab.empty", "No experiment open", "Propose a plan above, or open a saved experiment. Each proposed step shows its tool and exact arguments before anything runs.")
    empty_card = card(empty)
    content = box(notice, plan_card, saved_card, detail, empty_card, spacing=14)

    def next_step(run: lab.Run) -> dict | None:
        return next((s for s in run.data["Steps"] if s["State"] != "Completed"), None)

    def show(run: lab.Run | None) -> None:
        state["run"] = run
        detail.set_visible(run is not None)
        empty_card.set_visible(run is None)
        if run is None:
            return
        data = run.data
        title.set_text(data.get("Title", "Experiment"))
        clear(state_box)
        state_box.append(pill(data["State"], state_tone(data["State"])))
        upcoming = next_step(run)
        review.set_visible(upcoming is not None)
        done.set_visible(upcoming is None)
        if upcoming:
            tool = lab.TOOL_IDS.get(upcoming["Tool"])
            review_title.set_text(f"{upcoming['Title']} · {upcoming['Tool']}")
            effect = tool.effect if tool else "Read"
            review_effect.set_text(EFFECTS.get(effect, EFFECTS["Read"]) + (tool.description if tool else ""))
            try:
                review_args.set_text(json.dumps(json.loads(upcoming["Arguments"]), indent=2, ensure_ascii=False))
            except ValueError:
                review_args.set_text(upcoming["Arguments"])
            approve.set_active(False)
        clear(steps_box)
        for number, step in enumerate(data["Steps"], 1):
            parts = [row(eyebrow(f"Step {number}"), Gtk.Label(label=step["Title"], xalign=0, hexpand=True), pill(step["State"], state_tone(step["State"]))),
                     muted(f"{step['Tool']} · {step['Arguments']}", small=True)]
            if step.get("Result"):
                parts.append(Gtk.Label(label=step["Result"]["Summary"], xalign=0, wrap=True))
                if step["Result"].get("Qualification"):
                    parts.append(muted(step["Result"]["Qualification"], small=True))
                try:
                    pretty = json.dumps(json.loads(step["Result"]["Data"]), indent=2, ensure_ascii=False)
                except ValueError:
                    pretty = step["Result"]["Data"]
                expander = Gtk.Expander(label="Result data", child=mono(pretty[:20000]))
                parts.append(expander)
            if step.get("Error"):
                parts.append(muted(step["Error"]))
            steps_box.append(card(*parts, css="gym-tile", spacing=6))
        update_actions()

    def update_actions() -> None:
        propose_button.set_sensitive(state["busy"] is None and bool(state["agents"]))
        run_step.set_sensitive(state["busy"] is None and approve.get_active() and state["run"] is not None)
        cancel_button.set_visible(state["busy"] is not None)

    def fill_runs() -> None:
        state["runs"] = lab.load_all()
        clear(runs_list)
        for run in state["runs"]:
            item = Gtk.ListBoxRow()
            item.run = run
            item.set_child(row(Gtk.Label(label=run.data.get("Title", ""), xalign=0, hexpand=True), muted(f"{len(run.data['Steps'])} steps", small=True), pill(run.data["State"], state_tone(run.data["State"]))))
            runs_list.append(item)
        if not state["runs"]:
            runs_list.append(Gtk.ListBoxRow(child=muted("No saved experiments yet."), activatable=False))

    runs_list.connect("row-activated", lambda _b, r: hasattr(r, "run") and show(r.run))

    def refresh() -> None:
        state["agents"] = chat_choices(connections.load())
        set_dropdown(agent_box, [c.display_name + f" · {c.model}" for c in state["agents"]] or ["No chat connections"])
        load_datasets()
        fill_runs()
        if state["run"]:
            show(next((r for r in state["runs"] if r.id == state["run"].id), None))
        else:
            show(None)
        update_actions()

    def load_datasets() -> None:
        """A large dataset takes a while to read, so the list is filled when it arrives; a newer refresh makes an older one stale."""
        state["loads"] += 1
        load = state["loads"]

        def done(found: list[datasets.Dataset]) -> None:
            if load != state["loads"]:
                return
            index = dataset_box.get_selected()
            chosen = state["datasets"][index - 1].id if 0 < index <= len(state["datasets"]) else None
            state["datasets"] = found
            set_dropdown(dataset_box, ["No dataset"] + [d.name for d in found])
            dataset_box.set_selected(next((i for i, d in enumerate(found, 1) if d.id == chosen), 0))
        run_async(lambda: sorted(datasets.load(store.root())[0], key=lambda d: d.imported, reverse=True), done,
                  lambda error: notice.show(capacity.explain(error), "error"))

    cancel = threading.Event()

    def propose() -> None:
        buffer = objective.get_buffer()
        prompt = buffer.get_text(buffer.get_start_iter(), buffer.get_end_iter(), False).strip()
        if not prompt:
            notice.show("Describe the experiment first.", "warn")
            return
        agent = state["agents"][agent_box.get_selected()]
        index = dataset_box.get_selected()
        data = state["datasets"][index - 1] if index > 0 else None
        # Parity hook (window.py): one lab operation at a time; Esc and closing stop it at the next safe point.
        if not window.begin_operation(cancel.set, notice.show):
            return
        state["busy"] = "plan"
        cancel.clear()
        update_actions()
        window.set_status("Planning with " + agent.display_name)

        def done_plan(run) -> None:
            state["busy"] = None
            window.set_status("")
            fill_runs()
            show(run)
            notice.show("Plan ready. Review each step's arguments before running it.", "success")

        def failed(error) -> None:
            state["busy"] = None
            window.set_status("")
            empty_art.set_moment("error")
            notice.show(str(error), "error")
            update_actions()
        window.run_operation(lambda: lab.propose(prompt, agent, data, cancel), done_plan, failed)

    def execute() -> None:
        run = state["run"]
        upcoming = next_step(run)
        if upcoming is None:
            return
        # Parity hook (window.py): one lab operation at a time; Esc and closing stop it at the next safe point.
        if not window.begin_operation(cancel.set, notice.show):
            return
        state["busy"] = "step"
        cancel.clear()
        update_actions()

        def changed(r) -> None:
            on_main(show, r)

        def shown(view) -> None:
            # Autopilot: the Datasets screens show what the step just did. Called on the step's thread.
            target = getattr(window, "autopilot_show", None)
            if target is not None:
                on_main(target, view)

        approved = approve.get_active()
        number = run.data["Steps"].index(upcoming) + 1

        def work() -> bool:
            lab.execute(run, upcoming["Id"], approved, cancel, changed, shown)
            return lab.refine(run, upcoming, cancel) if approved and lab.should_refine(run, upcoming) else False

        def finished(refined) -> None:
            state["busy"] = None
            fill_runs()
            show(run)
            step_state = upcoming["State"]
            if step_state == "Completed":
                feeds = upcoming["Tool"] in lab.FEEDS_LATER_STEPS and any(s["State"] != "Completed" for s in run.data["Steps"])
                notice.show(f"Step {number} completed. The model filled in the remaining steps from its result; review the next one below." if refined
                            else f"Step {number} completed, but the model could not fill in the next steps from its result. Check their arguments before approving." if feeds
                            else f"Step {number} completed. Review its result below.", "success")
            elif step_state == "Cancelled":
                notice.show(f"Step {number} was cancelled. Completed steps are kept; approve it again to retry.", "info")
            elif step_state == "Failed":
                notice.show(f"Step {number} failed: {upcoming.get('Error') or 'The step did not complete.'}", "error")
            elif step_state == "SetupRequired":
                notice.show(f"Step {number} needs setup: {upcoming.get('Error')}", "warn")

        def failed(error) -> None:
            state["busy"] = None
            fill_runs()
            if state["run"] is run:
                show(run)
            notice.show(str(error), "error")
            update_actions()
        window.run_operation(work, finished, failed)

    def remove() -> None:
        if state["run"]:
            lab.remove(state["run"])
            state["run"] = None
            refresh()

    approve.connect("toggled", lambda *_: update_actions())
    propose_button.connect("clicked", lambda *_: propose())
    cancel_button.connect("clicked", lambda *_: cancel.set())
    run_step.connect("clicked", lambda *_: execute())
    remove_button.connect("clicked", lambda *_: remove())
    window.demo["Agent lab"] = lambda: state["runs"] and show(state["runs"][0])
    window.demo["Agent lab run"] = show
    window.lab_detail = detail
    show(None)
    return page("Agent lab", "A local model plans; you approve every step.", content), refresh
