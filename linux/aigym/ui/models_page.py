"""Models & connections: local models (scan, start, stop, setup) and saved loopback connections."""
from __future__ import annotations

import threading

from gi.repository import Adw, GLib, Gtk

from .. import connections, models
from .common import (Notice, Pose, box, button, card, clear, dropdown, empty_state, heading, muted, on_main, page, pill, row,
                     run_async, spacer, state_tone)

DEVICES = (("CPU", "cpu"), ("GPU · NVIDIA CUDA", "cuda"), ("GPU · AMD ROCm", "rocm"), ("GPU · Intel XPU", "xpu"))
CONTEXTS = (2048, 4096, 8192, 16384, 32768)


def build(window):
    services = window.services
    notice = Notice()
    state = {"models": [], "scanning": False, "editing": None}

    # ---- Library ----
    search = Gtk.SearchEntry(placeholder_text="Filter by name or format", hexpand=True)
    scan_button = button("Scan library")
    device = dropdown([d[0] for d in DEVICES])
    device.set_hexpand(False)
    context = dropdown([f"{c:,} tokens" for c in CONTEXTS])
    context.set_hexpand(False)
    summary = muted("")
    model_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
    model_list.add_css_class("boxed-list")
    no_matches, _a, _t, _b = empty_state("models.no-matches", "No models match", "Try a different name or capability, or scan other folders under Setup.",
                                         button("Clear filter", lambda: search.set_text("")))
    library = box(row(search, scan_button), row(Gtk.Label(label="Compute"), device, Gtk.Label(label="Serving context"), context, spacer()), summary, model_list, no_matches, spacing=10)

    # ---- Running ----
    running_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
    running_list.add_css_class("boxed-list")
    serving_empty, _a2, _t2, _b2 = empty_state("models.serving-empty", "Nothing running here yet",
                                               "Choose a model from your collection, then start it. AI Gym checks its capability and saves a connection for Compare models and Agent lab.")
    running = box(running_list, serving_empty, spacing=10)

    # ---- Setup ----
    locations = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
    locations.add_css_class("boxed-list")
    include_common = Adw.SwitchRow(title="Include common model folders", subtitle="Hugging Face cache, Ollama, llama.cpp cache and Unsloth folders.")
    common_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
    common_list.add_css_class("boxed-list")
    common_list.append(include_common)
    llama_entry = Adw.EntryRow(title="llama-server path (empty: find it on PATH)")
    python_entry = Adw.EntryRow(title="Python for Transformers models (empty: active environment or python3)")
    runtime_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
    runtime_list.add_css_class("boxed-list")
    runtime_list.append(llama_entry)
    runtime_list.append(python_entry)
    runtime_art = Pose("runtime.setup", 117)
    setup = box(card(heading("Model locations", 18), locations, row(button("Add folder…", lambda: add_location()), spacer()), common_list),
                card(row(heading("Runtimes", 18), spacer(), runtime_art), muted("GGUF models run with llama.cpp's llama-server. Transformers models run with shared/runtime/Serve-Transformers.py in your Python environment (torch and transformers)."),
                     runtime_list, row(button("Save setup", lambda: save_setup(), primary=True))), spacing=14)

    model_stack = Gtk.Stack(transition_type=Gtk.StackTransitionType.CROSSFADE)
    model_stack.add_titled(library, "library", "Library")
    model_stack.add_titled(running, "running", "Running")
    model_stack.add_titled(setup, "setup", "Setup")
    model_switcher = Gtk.StackSwitcher(stack=model_stack, halign=Gtk.Align.START)

    # ---- Connections ----
    connection_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.SINGLE)
    connection_list.add_css_class("boxed-list")
    name_row = Adw.EntryRow(title="Name")
    endpoint_row = Adw.EntryRow(title="Address (loopback only, e.g. http://127.0.0.1:8080/)")
    model_row = Adw.EntryRow(title="Exact model ID")
    key_row = Adw.PasswordEntryRow(title="API key (optional)")
    remember = Adw.SwitchRow(title="Remember the API key", subtitle="Kept in your desktop keyring, never in AI Gym's files.")
    form_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
    form_list.add_css_class("boxed-list")
    for widget in (name_row, endpoint_row, model_row, key_row, remember):
        form_list.append(widget)
    checks_box = box(spacing=6)
    form = card(heading("Connection", 18), form_list, row(button("Save", lambda: save_connection(), primary=True), button("Check models", lambda: run_check(connections.MODELS)),
                                                         button("Check chat", lambda: run_check(connections.CHAT)), spacer(), button("Remove", lambda: remove_connection(), destructive=True)),
                checks_box)
    connections_view = box(row(heading("Saved connections", 18), spacer(), Pose("models.connections", 96), button("New connection", lambda: edit(None))), connection_list, form, spacing=12)

    outer = Gtk.Stack(transition_type=Gtk.StackTransitionType.CROSSFADE)
    outer.add_titled(box(model_switcher, model_stack, spacing=12), "models", "Models")
    outer.add_titled(connections_view, "connections", "Connections")
    outer_switcher = Gtk.StackSwitcher(stack=outer, halign=Gtk.Align.START)
    content = box(notice, outer_switcher, outer, spacing=14)

    # ---- behavior ----
    def fill_models() -> None:
        text = search.get_text().strip().lower()
        shown = [m for m in state["models"] if not text or text in m.name.lower() or text in m.format.lower()]
        clear(model_list)
        chat = sum(1 for m in state["models"] if m.task == "Chat")
        summary.set_text("Scanning…" if state["scanning"] else f"{len(state['models']):,} local models and files · {chat:,} supported for local serving · {len(services.serving.servers):,} running")
        for m in shown[:300]:
            start = button("Start & connect", primary=True)
            start.set_sensitive(m.task == "Chat")
            start.connect("clicked", lambda *_x, model=m: start_model(model))
            size = f" · {m.size / 2**30:.1f} GiB" if m.size else ""
            text_box = box(Gtk.Label(label=m.name, xalign=0), muted(f"{m.format}{size} · {m.note or m.task}", small=True), spacing=2)
            text_box.set_hexpand(True)
            model_list.append(Gtk.ListBoxRow(child=row(text_box, pill(m.task, "accent" if m.task == "Chat" else "neutral"), start), activatable=False))
        model_list.set_visible(bool(shown))
        no_matches.set_visible(not shown and bool(state["models"]) and not state["scanning"])

    def fill_running() -> None:
        clear(running_list)
        alive = [s for s in services.serving.servers if s.process.poll() is None]
        for server in alive:
            stop = button("Stop")
            stop.connect("clicked", lambda *_x, s=server: (services.serving.stop(s), services.changed(), refresh()))
            text_box = box(Gtk.Label(label=server.connection.display_name, xalign=0), muted(f"{server.connection.endpoint} · {server.connection.model}", small=True), spacing=2)
            text_box.set_hexpand(True)
            running_list.append(Gtk.ListBoxRow(child=row(text_box, pill("Running", "success"), stop), activatable=False))
        running_list.set_visible(bool(alive))
        serving_empty.set_visible(not alive)

    def scan() -> None:
        state["scanning"] = True
        fill_models()
        run_async(lambda: models.scan(models.library_roots()), lambda found: (state.update(models=found, scanning=False), fill_models()),
                  lambda e: (state.update(scanning=False), notice.show(str(e), "error"), fill_models()))

    def start_model(model) -> None:
        cancel = threading.Event()
        dev = DEVICES[device.get_selected()][1]
        ctx = CONTEXTS[context.get_selected()]
        window.set_status(f"Starting {model.name}…")

        def done(server) -> None:
            window.set_status("")
            services.changed()
            notice.show(f"{model.name} is running at {server.connection.endpoint} and saved as a connection.", "success")
            model_stack.set_visible_child_name("running")
            refresh()

        def failed(error) -> None:
            window.set_status("")
            notice.show(str(error), "error")
        run_async(lambda: services.serving.start(model, dev, ctx, lambda t: on_main(window.set_status, f"{model.name} · {t}"), cancel), done, failed)

    def fill_setup() -> None:
        settings = models.library_settings()
        clear(locations)
        for location in settings["Locations"]:
            remove = button("Remove")
            remove.connect("clicked", lambda *_x, p=location.get("Path"): remove_location(p))
            locations.append(Gtk.ListBoxRow(child=row(Gtk.Label(label=location.get("Path", ""), xalign=0, hexpand=True), remove), activatable=False))
        if not settings["Locations"]:
            locations.append(Gtk.ListBoxRow(child=muted("No folders added. Common folders are still scanned when switched on."), activatable=False))
        include_common.set_active(bool(settings.get("IncludeCommon", True)))
        llama_entry.set_text(settings.get("LlamaServer") or "")
        python_entry.set_text(settings.get("Python") or "")

    def add_location() -> None:
        dialog = Gtk.FileDialog(title="Add a model folder")

        def picked(d, result) -> None:
            try:
                folder = d.select_folder_finish(result)
            except GLib.Error:
                return
            settings = models.library_settings()
            path = folder.get_path()
            if all(x.get("Path") != path for x in settings["Locations"]):
                settings["Locations"].append({"Name": folder.get_basename(), "Path": path, "Custom": True})
                models.save_library_settings(settings)
            fill_setup()
            scan()
        dialog.select_folder(window, None, picked)

    def remove_location(path: str) -> None:
        settings = models.library_settings()
        settings["Locations"] = [x for x in settings["Locations"] if x.get("Path") != path]
        models.save_library_settings(settings)
        fill_setup()

    def save_setup() -> None:
        settings = models.library_settings()
        settings.update(IncludeCommon=include_common.get_active(), LlamaServer=llama_entry.get_text().strip(), Python=python_entry.get_text().strip())
        models.save_library_settings(settings)
        notice.show("Setup saved.", "success")
        scan()

    def fill_connections() -> None:
        clear(connection_list)
        for c in connections.load():
            item = Gtk.ListBoxRow()
            item.connection = c
            last = c.last_check(connections.CHAT) or c.last_check(connections.MODELS)
            item.set_child(row(box(Gtk.Label(label=c.display_name, xalign=0), muted(f"{c.endpoint} · {c.model}", small=True), spacing=2, css=None),
                               spacer(), pill(last["State"] if last else "Not checked", state_tone(last["State"]) if last else "neutral")))
            connection_list.append(item)

    def edit(c) -> None:
        state["editing"] = c
        name_row.set_text(c.name if c else "Local AI connection")
        endpoint_row.set_text(c.endpoint if c else "http://127.0.0.1:8080/")
        model_row.set_text(c.model if c else "")
        key_row.set_text(connections.keys.get(c.id) if c else "")
        remember.set_sensitive(connections.keys.can_remember)
        clear(checks_box)
        for check in (c.checks if c else []):
            checks_box.append(row(pill(check.get("State", ""), state_tone(check.get("State", ""))), muted(f"{connections.CAPABILITY_NAMES.get(check.get('Capability'), '?')} · {check.get('Detail', '')}", small=True)))

    connection_list.connect("row-activated", lambda _b, r: edit(r.connection))

    def current_form() -> connections.Connection:
        endpoint = connections.validate_endpoint(endpoint_row.get_text())
        old = state["editing"]
        c = connections.Connection(old.id if old else connections.new_id(), name_row.get_text().strip() or "Local AI connection", endpoint, model_row.get_text().strip())
        key = key_row.get_text()
        if old:
            same_target = old.endpoint == c.endpoint and connections.keys.get(old.id) == key
            c.checks = [x for x in old.checks if same_target and (x.get("Capability") == connections.MODELS or old.model == c.model)]
            c.managed_capability = old.managed_capability if old.endpoint == c.endpoint and old.model == c.model else None
            if same_target and old.model == c.model:
                c.request_budget, c.observed_context = old.request_budget, old.observed_context
            c.extra = old.extra
        return c

    def save_connection() -> None:
        try:
            c = current_form()
        except connections.EndpointError as error:
            notice.show(str(error), "error")
            return
        connections.keys.set(c.id, key_row.get_text(), remember.get_active())
        connections.upsert(c)
        state["editing"] = c
        notice.show("Connection saved.", "success")
        fill_connections()
        edit(c)

    def run_check(capability: int) -> None:
        try:
            c = current_form()
        except connections.EndpointError as error:
            notice.show(str(error), "error")
            return
        key = key_row.get_text()
        connections.keys.set(c.id, key, remember.get_active())

        def done(result) -> None:
            connections.upsert(c)
            state["editing"] = c
            fill_connections()
            edit(c)
            notice.show(f"{connections.CAPABILITY_NAMES[capability]} check: {result['State']} · {result['Detail']}", "success" if result["State"] == "Passed" else "warn")
        run_async(lambda: connections.record_check(c, connections.check(c, capability, key)) and c.last_check(capability), done, lambda e: notice.show(str(e), "error"))

    def remove_connection() -> None:
        if state["editing"]:
            connections.remove(state["editing"].id)
            edit(None)
            fill_connections()

    search.connect("search-changed", lambda *_: fill_models())
    scan_button.connect("clicked", lambda *_: scan())
    services.listeners.append(lambda: (fill_running(), fill_connections()))

    def refresh() -> None:
        fill_running()
        fill_setup()
        fill_connections()
        if not state["models"] and not state["scanning"]:
            scan()
        else:
            fill_models()

    edit(None)
    return page("Models & connections", "Find local models, start them on this computer, and save loopback connections.", content), refresh
