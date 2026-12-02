"""Models & connections: Library, Running, Setup, Discover and Downloads, plus saved loopback connections.

Mirrors MainWindow.ModelLibrary.cs and MainWindow.ModelDownloads.cs: the GPU reading above the library, the
context choices and fit estimate for the selected model, Start & connect with the managed runtimes, the serving
runtimes under Setup, Hugging Face search and review under Discover, and the download queue under Downloads.
"""
from __future__ import annotations

import os
import threading
import time
import uuid
from pathlib import Path

from gi.repository import Adw, Gio, GLib, Gtk

from .. import brand, connections, gpu, hubmodels, hubtoken, llama_runtime, memory, models, store
from .. import python_runtime as pyrt
from . import runtime_dialogs
from .common import (Notice, Pose, box, button, card, clear, dropdown, empty_state, friendly_name, heading, muted, on_main, page, pill, row,
                     run_async, set_dropdown, spacer, state_tone)

SORTS = ("Suggested order", "Name", "Size · largest first", "Size · smallest first")
KINDS = ("All resources", "Local weights", "Connections")


def column_heading(text: str, width: int) -> Gtk.Label:
    label = Gtk.Label(label=text, xalign=0, hexpand=width == 0)
    label.add_css_class("gym-muted")
    label.add_css_class("gym-small")
    if width:
        label.set_size_request(width, -1)
    return label


def list_children(container: Gtk.Widget) -> list:
    children, child = [], container.get_first_child()
    while child is not None:
        children.append(child)
        child = child.get_next_sibling()
    return children


def list_rows(listbox: Gtk.ListBox) -> list:
    return [r for r in list_children(listbox) if isinstance(r, Gtk.ListBoxRow)]


def resource_key(item) -> str:
    """ModelResourceEntry.Key: a local file by path, a saved connection by id."""
    return ("connection:" + item.id) if isinstance(item, connections.Connection) else ("file:" + item.path) if item is not None else ""
STATUSES = ("All statuses", "Downloading", "Queued", "Verifying files", "Paused", "Needs attention", "Ready in library", "Cancelled")
VIEWS = (("library", "Library"), ("running", "Running"), ("setup", "Setup"), ("discover", "Discover"), ("downloads", "Downloads"))


def context_label(tokens: int) -> str:
    if tokens == 0:
        return "Auto"
    if tokens % 1048576 == 0:
        return f"{tokens // 1048576}M"
    if tokens % 1024 == 0:
        return f"{tokens // 1024}K"
    return f"{tokens:,}"


class StageRail(Gtk.Box):
    """The Windows stage rail: named steps, the current one highlighted and the finished ones ticked."""

    def __init__(self, *labels: str) -> None:
        super().__init__(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        self.names = list(labels)
        self.pills: list[Gtk.Label] = []
        for name in labels:
            label = pill(name, "neutral")
            self.pills.append(label)
            self.append(label)
        self.current = 0

    def set(self, index: int) -> None:
        self.current = index
        for i, label in enumerate(self.pills):
            for tone in ("neutral", "accent", "success"):
                label.remove_css_class(f"gym-pill-{tone}")
            label.add_css_class("gym-pill-" + ("success" if i < index else "accent" if i == index else "neutral"))
            label.set_text(("✓ " if i < index else "") + self.names[i])

    def label(self, index: int, text: str) -> None:
        self.names[index] = text
        self.set(self.current)


def hub_logo(size: int = 25) -> Gtk.Widget:
    path = Path(__file__).resolve().parents[1] / "huggingface.svg"
    image = Gtk.Picture.new_for_filename(str(path)) if path.exists() else Gtk.Image(icon_name="folder-download-symbolic")
    if isinstance(image, Gtk.Picture):
        image.set_can_shrink(True)
        image.set_content_fit(Gtk.ContentFit.CONTAIN)
    image.set_size_request(size, size)
    image.set_valign(Gtk.Align.START)
    image.update_property([Gtk.AccessibleProperty.LABEL], ["Hugging Face"])
    return image


def hub_identity(title: str, subtitle: str) -> Gtk.Box:
    text = box(Gtk.Label(label=title, xalign=0, ellipsize=3), muted(subtitle, small=True), spacing=3)
    text.set_hexpand(True)
    text.get_first_child().add_css_class("gym-strong")
    return row(hub_logo(), text, spacing=12)


def labeled(text: str, widget: Gtk.Widget) -> Gtk.Box:
    return box(Gtk.Label(label=text, xalign=0), widget, spacing=4)


def path_label(text: str = "") -> Gtk.Label:
    label = Gtk.Label(label=text, xalign=0, wrap=True, selectable=True)
    label.set_wrap_mode(2)
    label.add_css_class("gym-small")
    return label


def build(window):
    services = window.services
    notice = Notice()
    state = {"models": [], "scanning": False, "editing": None, "selected": None, "profiles": {}, "context": 0, "context_path": None,
             "context_cap": None, "gpu_sample": None, "vulkan_sample": None, "amd_sample": None, "adapters": gpu.detect(),
             "vulkan": gpu.vulkan_available(), "operation": None, "stage": 0, "starting": None, "started_at": None, "gpu_read": False,
             "last_scan": None, "hub_model": None, "inspected": None, "pinned": None, "download": None, "hub_rows": {}, "download_rows": {},
             "variants": [], "found": [], "token": None, "connection": None, "check_cancel": None, "readable": True, "form_saved": None,
             "filling_form": False, "budget_values": [0], "inventory": None, "scanned_locations": []}

    def adapters() -> list:
        return state["adapters"]

    # ---- the GPU reading, above every view but Discover and Downloads ----
    summary = muted("Ready to discover your local collection.")
    gpu_name = heading("GPU · waiting for first reading", 16)
    gpu_stats = muted("")
    gpu_memory = Gtk.ProgressBar(visible=False)
    gpu_memory.update_property([Gtk.AccessibleProperty.LABEL], ["Dedicated GPU memory used"])
    gpu_processes = muted("", small=True)
    gpu_details = muted("", small=True)
    popover = Gtk.Popover(child=box(heading("Selected graphics adapter", 18), gpu_processes, gpu_details, spacing=8))
    popover.get_child().set_size_request(360, -1)
    gpu_details_button = Gtk.MenuButton(label="GPU details", popover=popover)
    gpu_panel = card(row(gpu_name, spacer(), gpu_details_button), gpu_stats, gpu_memory, spacing=6)
    scan_progress = Gtk.ProgressBar(visible=False)
    cancel_operation = button("Cancel operation", lambda: cancel_all())
    cancel_operation.set_visible(False)
    context_area = box(summary, gpu_panel, scan_progress, spacing=10)

    # ---- Library ----
    search = Gtk.SearchEntry(placeholder_text="Find a model or connection…", hexpand=True)
    search.update_property([Gtk.AccessibleProperty.LABEL], ["Search local models by name, format or folder"])
    resource_kind = dropdown(list(KINDS))
    resource_kind.set_hexpand(False)
    resource_kind.update_property([Gtk.AccessibleProperty.LABEL], ["Filter resources by kind"])
    sort = dropdown(list(SORTS))
    sort.set_hexpand(False)
    sort.update_property([Gtk.AccessibleProperty.LABEL], ["Sort model collection"])
    collection = muted("", small=True)
    model_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.SINGLE)
    model_list.add_css_class("boxed-list")
    model_list.update_property([Gtk.AccessibleProperty.LABEL], ["Local models and saved connections"])
    no_matches, _nm_art, no_matches_title, no_matches_body = empty_state(
        "models.no-matches", "No models match", "Try a different name or capability, or clear your filters.",
        button("Find models", lambda: show_view("discover"), primary=True), add_folder_button := button("Add local folder", lambda: add_location()))
    clear_filter = button("Clear filters", lambda: (search.set_text(""), resource_kind.set_selected(0)))
    no_matches.append(clear_filter)
    clear_filter.set_halign(Gtk.Align.CENTER)
    columns = row(*(column_heading(text, width) for text, width in (("Resource", 0), ("Kind", 190), ("State / observation", 200))), spacing=12)
    columns.set_margin_start(12)
    columns.set_margin_end(12)
    browse = box(row(search, resource_kind, sort), collection, columns, model_list, no_matches, spacing=10)
    browse.set_hexpand(True)

    model_title = heading("Choose a model", 22)
    model_facts = muted("Your local collection will appear here after scanning.")
    selected_purpose = muted("", small=True)
    connection_edit = button("Edit saved connection", lambda: edit_library_connection())
    device = dropdown([])
    model_maximum = Gtk.Label(xalign=0)
    gpu_maximum = Gtk.Label(xalign=0)
    context_buttons = Gtk.FlowBox(selection_mode=Gtk.SelectionMode.NONE, max_children_per_line=6, min_children_per_line=3, column_spacing=4, row_spacing=4)
    context_basis = muted("", small=True)
    start_button = button("Start & connect", lambda: start_model(), primary=True)
    fit_title = heading("", 16)
    fit_detail = muted("", small=True)
    apply_recommendation = button("Use recommended settings", lambda: use_recommended())
    fit_basis = muted("", small=True)
    fit_panel = box(fit_title, fit_detail, apply_recommendation, Gtk.Expander(label="How this estimate works", child=fit_basis), spacing=6)
    selected_runtime = muted("", small=True)
    selected_status = muted("", small=True)
    launch_detail = muted("Models run only when you choose Start. Existing external servers are never stopped or adopted.", small=True)
    exact_name = path_label()
    model_path = path_label()
    files_expander = Gtk.Expander(label="Model files & compatibility", child=box(labeled("Model name on disk", exact_name), labeled("Stored on this computer", model_path)))
    context_choice = box(model_maximum, gpu_maximum, Gtk.Label(label="Serving context window", xalign=0), context_buttons, context_basis, spacing=4)
    file_options = box(labeled("Compute", device), context_choice, start_button, fit_panel, selected_runtime, selected_status, launch_detail,
                       files_expander, button("Runtime setup", lambda: open_runtime_setup()), spacing=10)
    startup_stages = StageRail(*models.PHASES)
    startup_detail = muted("", small=True)
    startup_progress = Gtk.ProgressBar()
    startup_elapsed = muted("", small=True)
    startup_cancel = button("Cancel startup", lambda: cancel_all())
    startup_chat = button("Use in Compare", lambda: use_in_compare(state.get("startup_profile")), primary=True)
    startup_chat.set_visible(False)
    startup_hud = card(startup_stages, startup_detail, startup_progress, row(startup_elapsed, spacer(), startup_cancel, startup_chat, button("Open running models", lambda: show_view("running"))), spacing=6)
    startup_hud.set_visible(False)
    hint = card(heading("Find the right model for the job.", 20), muted("Choose a local language model for training, comparison and experiments."),
                muted("1   Choose a model\n2   Start it and check its capability\n3   Use its saved connection in Compare models or Agent lab"))
    details_chat = button("Use in Compare", lambda: use_in_compare(library_compare_profile()), primary=True)
    detail = card(model_title, model_facts, details_chat, connection_edit, selected_purpose, file_options, spacing=10)
    inspector = box(hint, detail, startup_hud, spacing=12)
    inspector.set_size_request(370, -1)
    inspector.set_valign(Gtk.Align.START)
    library = row(browse, inspector, spacing=16)

    # ---- Running ----
    running_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.SINGLE)
    running_list.add_css_class("boxed-list")
    running_list.update_property([Gtk.AccessibleProperty.LABEL], ["Models running in AI Gym"])
    serving_empty, _a2, _t2, _b2 = empty_state("models.serving-empty", "Nothing running here yet",
                                               "Choose a model from your collection, then start it. AI Gym checks its capability and saves a connection for Compare models and Agent lab.",
                                               button("Browse your models", lambda: show_view("library"), primary=True), button("Manage connections", lambda: outer.set_visible_child_name("connections")))
    server_summary = Gtk.Label(label="Choose a running server to inspect or stop it.", xalign=0, wrap=True)
    server_states = row(spacing=6)
    server_detail = path_label()
    running_chat = button("Use in Compare", lambda: running_action("compare"), primary=True)
    connection_settings = button("Connection settings", lambda: running_action("settings"))
    stop_selected = button("Stop selected model", lambda: running_action("stop"))
    serving_controls = box(running_list, server_summary, server_states,
                           muted("Use in Compare opens Compare models with this model as the candidate. Nothing is sent until you start the comparison."),
                           row(running_chat, connection_settings, stop_selected, button("Refresh status", lambda: refresh_status())),
                           Gtk.Expander(label="Diagnostics · model ID, process and logs", child=server_detail), spacing=10)
    running = box(heading("Running in AI Gym", 20),
                  muted("Models started here stay private to this computer and stop when you close the app. Models served by other apps are managed under Connections."),
                  serving_empty, serving_controls, spacing=10)

    # ---- Setup ----
    locations = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
    locations.add_css_class("boxed-list")
    include_common = Adw.SwitchRow(title="Include common model folders", subtitle="Hugging Face cache, Ollama, llama.cpp cache and Unsloth folders.")
    include_common.connect("notify::active", lambda *_: save_common())
    common_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
    common_list.add_css_class("boxed-list")
    common_list.append(include_common)
    common_found = muted("", small=True)
    managed_locations = muted("", small=True)
    download_folder = path_label()
    download_space = muted("", small=True)
    locations_card = card(heading("Model locations", 20),
                          heading("Download storage", 18), labeled("Default download folder", download_folder), download_space,
                          row(button("Change download folder", lambda: change_download_folder()), spacer()),
                          muted("Applies to future downloads. Existing models and captured download destinations stay where they are.", small=True),
                          Gtk.Expander(label="Managed model folders", child=managed_locations),
                          heading("Folders included in Library", 18), muted("Existing folders are indexed in place. Adding a folder does not copy its models.", small=True),
                          locations, row(button("Add model folder", lambda: add_location(), primary=True), spacer()),
                          common_list, Gtk.Expander(label="Common folders · availability", child=common_found),
                          location_summary := muted("Not scanned yet", small=True), row(button("Scan library", lambda: scan()), spacer()),
                          scan_details := Gtk.Expander(label="Scan details", child=(scan_notes := path_label("Not scanned yet."))))

    llama_status = muted("")
    backend_names = [llama_runtime.name(b) for b in llama_runtime.BACKENDS]
    llama_backend = dropdown(backend_names)
    llama_download = muted("", small=True)
    llama_progress = muted("", small=True)
    install_llama = button("Set up llama.cpp", lambda: install_managed_llama(), primary=True)
    cancel_llama = button("Cancel runtime download", lambda: cancel_all())
    cancel_llama.set_visible(False)
    custom_path = path_label()
    choose_custom = button("Choose llama-server", lambda: pick_runtime("llama"))
    use_managed = button("Use the managed runtime", lambda: use_managed_llama())
    llama_heading = heading("GGUF serving runtime", 18)
    llama_heading.set_hexpand(True)
    llama_card = card(row(llama_heading, Pose("runtime.setup", 117)), llama_status,
                      muted("Start a GGUF model to get a runtime recommendation for your GPU. Vulkan can run on AMD, Intel and NVIDIA with a compatible driver. "
                            "The CPU build is downloaded the first time you start a model on CPU.", small=True),
                      labeled("Managed build", llama_backend), llama_download, row(install_llama, cancel_llama), llama_progress,
                      row(button("Back to Library", lambda: show_view("library")), spacer()),
                      Gtk.Expander(label="Custom llama.cpp", child=box(custom_path, row(choose_custom, use_managed), spacing=6)))
    python_path = path_label()
    python_card = card(heading("Transformers serving runtime", 18),
                       muted("Start a Python model to check your environment or install the runtime for your selected compute device.", small=True),
                       python_path, row(button("Choose Python runtime", lambda: pick_runtime("python")), spacer()))
    base_python = path_label()
    quantized_path = path_label()
    quantized_status = muted("Set up once, then start GPTQ and AWQ models from your library.")
    setup_stages = StageRail("Inspect", "Prepare", "Validate")
    setup_progress = Gtk.ProgressBar(visible=False)
    prepare_quantized = button("Set up quantized runtime", lambda: setup_quantized(), primary=True)
    choose_quantized = button("Choose existing runtime", lambda: pick_runtime("quantized"))
    quantized_card = card(heading("Quantized models · GPTQ & AWQ", 18), heading("One setup for both formats", 18),
                          muted("Downloads Python packages into an isolated AI Gym runtime using your selected Python as its base. Your existing Python installation and model "
                                "files stay unchanged. Internet is needed for setup; serving uses local model files."),
                          muted("Validated setup: Python 3.10–3.13, Transformers 5.5.0 and CUDA-enabled PyTorch 2.8+. Uses GPT-QModel 7.0.0 with its PyTorch backend. "
                                "Keep the base Python environment installed.", small=True),
                          labeled("Base Python environment", base_python), row(button("Choose base Python", lambda: pick_runtime("python")), spacer()),
                          labeled("Quantized text runtime", quantized_path), row(prepare_quantized, choose_quantized),
                          card(setup_stages, setup_progress, quantized_status, spacing=6),
                          muted("Supported: 4-bit GPTQ/GPTQ-v2 and AWQ GEMM, group sizes 32/64/128 or -1. CPU and GPU are explicit choices. Other packed formats, "
                                "mixed quantization and adapter-only folders need their own adapters.", small=True))
    setup = box(heading("Serving runtimes", 20), llama_card, python_card, quantized_card, locations_card, spacing=14)

    # ---- Discover ----
    hub_search = Gtk.SearchEntry(placeholder_text="Search Hugging Face models…", hexpand=True)
    hub_search.update_property([Gtk.AccessibleProperty.LABEL], ["Search Hugging Face models"])
    publisher = dropdown(["All publishers", "Unsloth"])
    publisher.set_hexpand(False)
    hub_format = dropdown(["All formats", "GGUF", "Safetensors"])
    hub_format.set_hexpand(False)
    result_status = muted("Search Hugging Face to find models. Unsloth is a publisher on Hugging Face.")
    found_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.SINGLE)
    found_list.add_css_class("boxed-list")
    found_list.update_property([Gtk.AccessibleProperty.LABEL], ["Hugging Face search results"])
    search_empty, search_art, search_empty_title, search_empty_body = empty_state(
        "models.search-empty", "Search for a model", "Results from Hugging Face appear here. Nothing is downloaded until you review and confirm a download.")
    search_left = box(row(labeled("Search models", hub_search), labeled("Publisher", publisher), labeled("Format", hub_format), button("Search", lambda: hub_search_now(), primary=True)),
                      result_status, found_list, search_empty, spacing=10)
    search_left.get_first_child().get_last_child().set_valign(Gtk.Align.END)
    search_left.set_hexpand(True)
    c_title = heading("Find your next model", 22)
    c_repo = muted("Select a repository to inspect its downloadable files.")
    c_source = Gtk.LinkButton(label="View model card ↗", uri="https://huggingface.co/models", halign=Gtk.Align.START)
    c_facts = muted("")
    c_variant = dropdown([])
    c_context = muted("", small=True)
    c_fixed = path_label()
    c_path = path_label()
    c_storage = button("Change download storage", lambda: change_download_folder())
    c_note = muted("", small=True)
    c_stages = StageRail("Download", "Verify", "Ready")
    c_state = heading("", 20)
    c_progress = Gtk.ProgressBar()
    c_bytes = muted("", small=True)
    c_primary = button("Review download", lambda: review_download(), primary=True)
    c_pause = button("Pause", lambda: pinned_action())
    c_another = button("Choose another variant", lambda: (state.update(pinned=None), refresh_downloads()))
    c_access = button("Hugging Face access", lambda: runtime_dialogs.hub_access(window, token_changed))
    c_variant_box = labeled("Variant / files", c_variant)
    c_fixed_box = labeled("Selected variant", c_fixed)
    discover_inspector = card(c_title, c_repo, c_source, c_facts, c_variant_box, c_context, c_fixed_box, labeled("Download storage", c_path), c_storage, c_note,
                              c_stages, c_state, c_progress, c_bytes, row(c_primary, c_pause), c_another, c_access, spacing=10)
    discover_inspector.set_size_request(370, -1)
    discover_inspector.set_valign(Gtk.Align.START)
    discover = row(search_left, discover_inspector, spacing=16)

    # ---- Downloads ----
    count = muted("No downloads yet")
    download_query = Gtk.SearchEntry(placeholder_text="Search downloads…", hexpand=True)
    status_filter = dropdown(list(STATUSES))
    status_filter.set_hexpand(False)
    download_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.SINGLE)
    download_list.add_css_class("boxed-list")
    download_list.update_property([Gtk.AccessibleProperty.LABEL], ["Model downloads"])
    downloads_empty, _da, _dt, _db = empty_state("models.downloads-empty", "Your downloads will appear here",
                                                 "Find a model in Discover, choose its files, then review the download.", button("Find models", lambda: show_view("discover"), primary=True))
    downloads_left = box(row(heading("Downloads", 22), spacer(), button("Model locations", lambda: show_view("setup"))), count, row(download_query, status_filter),
                         download_list, downloads_empty, spacing=10)
    downloads_left.set_hexpand(True)
    d_art = Pose("models.downloading", 96)
    d_art.set_halign(Gtk.Align.START)
    d_title = heading("Select a download", 22)
    d_repo = muted("Progress, verified files and destination appear here.")
    d_card = Gtk.LinkButton(label="View model card ↗", uri="https://huggingface.co/models", halign=Gtk.Align.START)
    d_stages = StageRail("Download", "Verify", "Ready")
    d_state = heading("", 22)
    d_progress = Gtk.ProgressBar()
    d_progress.update_property([Gtk.AccessibleProperty.LABEL], ["Selected download progress"])
    d_bytes = muted("")
    d_rate = muted("", small=True)
    d_action = button("Pause", lambda: selected_download_action(), primary=True)
    d_cancel = button("Cancel download", lambda: cancel_download())
    d_detail = muted("", small=True)
    d_files = path_label()
    d_path = path_label()
    d_facts = path_label()
    d_files_box = labeled("Files", d_files)
    d_path_box = labeled("Destination folder", d_path)
    d_details = Gtk.Expander(label="Details", child=d_facts)
    downloads_inspector = card(d_art, d_title, d_repo, d_card, d_stages, d_state, d_progress, d_bytes, d_rate, row(d_action, d_cancel), d_detail, d_files_box,
                               d_path_box, d_details, muted("Models remain stopped until you choose Start & connect in Library.", small=True), spacing=10)
    downloads_inspector.set_size_request(370, -1)
    downloads_inspector.set_valign(Gtk.Align.START)
    downloads_view = row(downloads_left, downloads_inspector, spacing=16)

    model_stack = Gtk.Stack(transition_type=Gtk.StackTransitionType.CROSSFADE)
    for name, title in VIEWS:
        model_stack.add_titled({"library": library, "running": running, "setup": setup, "discover": discover, "downloads": downloads_view}[name], name, title)
    model_switcher = Gtk.StackSwitcher(stack=model_stack, halign=Gtk.Align.START)
    header_actions = row(button("Scan library", lambda: scan()), button("Model locations", lambda: show_view("setup")),
                         button("Find models", lambda: show_view("discover")), cancel_operation)
    model_stack.connect("notify::visible-child-name", lambda *_: context_area.set_visible(model_stack.get_visible_child_name() not in ("discover", "downloads")))

    # ---- Connections ----
    # MainWindow.AiConnections.cs: the saved list, the editor, and the dated checks beside it.
    connection_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.SINGLE)
    connection_list.add_css_class("boxed-list")
    connection_list.update_property([Gtk.AccessibleProperty.LABEL], ["Saved local AI connections"])
    name_row = Adw.EntryRow(title="Name")
    endpoint_row = Adw.EntryRow(title="Local server URL")
    endpoint_row.set_tooltip_text("Your server URL, including its port")
    picker = Adw.ComboRow(title="Models reported by this endpoint", model=Gtk.StringList.new([]))
    model_row = Adw.EntryRow(title="Exact model ID")
    model_row.set_tooltip_text("Discover models or enter the exact server model ID")
    key_row = Adw.PasswordEntryRow(title="API key (optional)")
    remember = Adw.SwitchRow(title="Remember API key for this account", subtitle="Kept in your desktop keyring, never in AI Gym's files.")
    budget = Adw.ComboRow(title="Request budget", model=Gtk.StringList.new([connections.budget_label(0)]))
    form_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
    form_list.add_css_class("boxed-list")
    for widget in (name_row, endpoint_row, picker, model_row, key_row, remember, budget):
        form_list.append(widget)
    edit_heading = heading("New connection", 20)
    dirty_title = Gtk.Label(label="Unsaved changes", xalign=0)
    dirty_title.add_css_class("gym-strong")
    dirty_notice = box(dirty_title, Gtk.Label(label="Save this connection before running capability checks.", xalign=0, wrap=True), spacing=2)
    dirty_notice.add_css_class("gym-notice")
    dirty_notice.add_css_class("gym-notice-warn")
    edit_status = muted("New connection · save settings before checking", small=True)
    save_button = button("Save", lambda: save_connection(), primary=True)
    mutations = row(button("New", lambda: edit(None)), save_button, button("Remove", lambda: remove_connection(), destructive=True),
                    button("Revert edits", lambda: revert_edits()))
    editor = card(edit_heading, muted("A connection points to a local server. Its process is managed separately."), form_list,
                  muted("The budget caps prompt and response tokens for this connection. The server controls its own allocation.", small=True),
                  dirty_notice, edit_status, mutations, spacing=10)
    editor.set_hexpand(True)
    editor.set_valign(Gtk.Align.START)
    context_fact = muted("Reported server context · Unknown", small=True)
    capability_rows = box(spacing=4)
    check_choice = dropdown([connections.CAPABILITY_NAMES[c] for c in (connections.MODELS, connections.CHAT)])
    check_button = button("Check models", lambda: run_check(), primary=True)
    cancel_check = button("Cancel check", lambda: state["check_cancel"] and state["check_cancel"].set())
    cancel_check.set_sensitive(False)
    report = path_label()
    checks_panel = card(heading("Checks & observations", 18), context_fact,
                        muted("Independent dated observations of saved settings. Checks send a synthetic prompt only.", small=True), capability_rows,
                        labeled("Check capability", check_choice), row(check_button, cancel_check),
                        check_details := Gtk.Expander(label="Check details", child=report), heading("Where it is used", 16),
                        muted("Experiments and comparisons retain their selected model connection. Changes apply to future requests.", small=True),
                        Gtk.Expander(label="Setup help", child=muted("Start a compatible local server. Save its loopback URL, check Models, choose an exact model ID and "
                                                                    "save again. Then check the capability you need. Removing a connection never stops its server or "
                                                                    "deletes weights.")), spacing=10)
    checks_panel.set_size_request(340, -1)
    checks_panel.set_valign(Gtk.Align.START)
    inventory_title = heading("Saved connections", 18)
    inventory_title.set_hexpand(True)
    inventory = box(row(inventory_title, Pose("models.connections", 96)), connection_list, row(button("New connection", lambda: edit(None)), spacer()), spacing=10)
    inventory.set_size_request(240, -1)
    inventory.set_valign(Gtk.Align.START)
    connections_view = row(inventory, editor, checks_panel, spacing=16)

    outer = Gtk.Stack(transition_type=Gtk.StackTransitionType.CROSSFADE)
    outer.add_titled(box(model_switcher, context_area, model_stack, spacing=12), "models", "Models")
    outer.add_titled(connections_view, "connections", "Connections")
    outer_switcher = Gtk.StackSwitcher(stack=outer, halign=Gtk.Align.START)
    content = box(notice, outer_switcher, outer, spacing=14)

    def show_view(name: str) -> None:
        outer.set_visible_child_name("models")
        model_stack.set_visible_child_name(name)
        if name == "setup":
            fill_setup()
        if name == "downloads":
            refresh_downloads()

    def cancel_all() -> None:
        if state["operation"] is not None:
            state["operation"].set()

    # ---- GPU ----
    def selected_gpu():
        index = device.get_selected()
        if index == 1 or not adapters():
            return None
        return adapters()[index - 2] if index >= 2 and index - 2 < len(adapters()) else adapters()[0]

    def device_choices() -> None:
        items = ["GPU · Automatic", "CPU"] + ([a.name for a in adapters()] if len(adapters()) > 1 else [])
        set_dropdown(device, items)
        device.set_selected(1 if not adapters() else min(device.get_selected(), len(items) - 1))

    def recommended_build(adapter, sample):
        driver = None
        if adapter is not None and adapter.nvidia:
            matched = gpu.for_device(sample, adapter.name)
            driver = matched.adapters[0].driver if matched else None
        return gpu.recommend(adapter, driver, state["vulkan"], models.library_settings().get("ManagedCuda"))

    def selected_budget():
        adapter = selected_gpu()
        if adapter is None:
            return None
        if adapter.vendor in (gpu.AMD, gpu.AMD_APU) and state["amd_sample"] is not None:
            return gpu.for_device(state["amd_sample"], adapter.name)
        sample = state["vulkan_sample"] if recommended_build(adapter, state["gpu_sample"]) == llama_runtime.VULKAN else state["gpu_sample"]
        return gpu.for_device(sample, adapter.name)

    def show_gpu() -> None:
        update_fit()
        update_runtime()
        adapter = selected_gpu()
        if adapter is None:
            gpu_name.set_text("CPU available")
            gpu_stats.set_text("Linux did not report a hardware GPU." if not adapters() else "CPU selected · the GPU reading is shown when a GPU is selected.")
            gpu_memory.set_visible(False)
            gpu_processes.set_text("No GPU detected." if not adapters() else "CPU selected.")
            gpu_details.set_text("Use CPU to serve GGUF models with system RAM.")
            return
        sample = selected_budget()
        gpu_name.set_text(adapter.name)
        reading = sample.adapters[0] if sample and sample.adapters else None
        if reading is None:
            gpu_stats.set_text((f"{adapter.dedicated_bytes / (1 << 30):.1f} GiB dedicated memory" if adapter.dedicated_bytes >= 1 << 30 else "Shared graphics memory")
                               + " · Live memory budget unavailable")
            gpu_memory.set_visible(False)
            gpu_processes.set_text("Per-process readings are unavailable for this GPU.")
            gpu_details.set_text("AI Gym checks the driver and model fit at launch. Shared graphics memory depends on available system RAM.")
            return

        def amount(value):
            return f"{value / 1024:.1f} GiB" if value is not None else "Unavailable"
        if reading.used_mib is not None:
            gpu_stats.set_text(f"GPU {f'{reading.load:.0f}%' if reading.load is not None else '—'} · VRAM {amount(reading.used_mib)} used / {amount(reading.total_mib)} total · {amount(reading.free_mib)} free")
        else:
            gpu_stats.set_text(f"Vulkan memory budget · {amount(reading.free_mib)} available / {amount(reading.total_mib)} total")
        shown = reading.used_mib is not None and (reading.total_mib or 0) > 0
        gpu_memory.set_visible(shown)
        if shown:
            gpu_memory.set_fraction(min(max(reading.used_mib / reading.total_mib, 0), 1))
        processes = [p for p in sample.processes if p.gpu_id == reading.id]
        gpu_processes.set_text("Vulkan reports a memory budget for the selected device." if reading.used_mib is None else sample.process_error or (
            "No compute processes reported." if not processes else "\n".join(f"{p.name} · PID {p.pid} · {amount(p.memory_mib) if p.memory_mib is not None else 'VRAM unavailable'}"
                                                                             for p in processes)))
        gpu_details.set_text(f"Updated {time.strftime('%H:%M:%S', time.localtime(sample.at))} · Refreshes while Models is open.\n"
                             "Memory available at launch can vary with system load and driver allocations.")

    def refresh_gpu() -> bool:
        if state["gpu_read"] or window.stack.get_visible_child_name() != "Models & connections" or state.get("demo_gpu"):
            return True
        state["gpu_read"] = True
        adapter = selected_gpu()

        def read():
            sample = gpu.read() if adapter is not None and adapter.nvidia else None
            amd = gpu.read_amd(adapter) if adapter is not None and adapter.vendor in (gpu.AMD, gpu.AMD_APU) else None
            vulkan = None
            if adapter is not None and recommended_build(adapter, sample) == llama_runtime.VULKAN and llama_runtime.installed(llama_runtime.VULKAN):
                vulkan = gpu.read_vulkan(llama_runtime.installed(llama_runtime.VULKAN), adapter, len(adapters()) == 1)
            return sample, amd, vulkan

        def done(result) -> None:
            state["gpu_read"] = False
            state["gpu_sample"], state["amd_sample"], state["vulkan_sample"] = result
            show_gpu()
        run_async(read, done, lambda _e: state.update(gpu_read=False))
        return True
    GLib.timeout_add_seconds(5, refresh_gpu)
    device.connect("notify::selected", lambda *_: (show_gpu(), refresh_gpu()))

    # ---- Library ----
    def model_state(m) -> str:
        server = services.serving.running(m)
        if server is not None:
            last = server.connection.last_check(connections.CHAT)
            return "Running · capability verified" if last and last.get("State") == "Passed" else "Running · check needs attention"
        if state["starting"] is m:
            return "Starting · " + models.PHASES[min(state["stage"], 3)] + " · not yet verified"
        return "Stopped · check on start" if m.launchable else "Not available for local serving"

    def card_fit(m) -> str:
        if not m.launchable or services.serving.running(m):
            return ""
        fit = memory.estimate_gpu_context(state["profiles"].get(m.path), selected_budget())
        return (f"Estimated GPU fit · {fit.tokens:,} tokens" if fit.tokens else "No context fits current VRAM budget" if fit.tokens == 0
                else "GPU context estimate unavailable")

    def saved_connections() -> list:
        try:
            return connections.load()
        except Exception:  # noqa: BLE001 - an unreadable file lists no connections; it is never rewritten from here
            return []

    def resource_cells(title: str, task: str, kind: str, facts: str, status: str, fit: str = "") -> Gtk.Box:
        """One Library row: Resource (title and task), Kind (kind and facts), State / observation."""
        def cell(text: str, strong: bool = False, small: bool = False, wrap: bool = False) -> Gtk.Label:
            # A one-character natural width keeps the columns fixed; the column's own width decides what shows.
            label = Gtk.Label(label=text, xalign=0, ellipsize=3, max_width_chars=1)
            if strong:
                label.add_css_class("gym-strong")
            if small:
                label.add_css_class("gym-muted")
                label.add_css_class("gym-small")
            if wrap:
                label.set_wrap(True)
                label.set_lines(2)
            label.set_tooltip_text(text or None)
            return label
        resource = box(cell(title, strong=True), cell(task, small=True), spacing=2)
        resource.set_hexpand(True)
        kind_box = box(cell(kind), cell(facts, small=True), spacing=2)
        kind_box.set_size_request(190, -1)
        state_box = box(cell(status, wrap=True), *([cell(fit, small=True)] if fit else []), spacing=2)
        state_box.set_size_request(200, -1)
        state_box.set_valign(Gtk.Align.CENTER)
        cells = row(resource, kind_box, state_box, spacing=12)
        for side, margin in (("top", 6), ("bottom", 6), ("start", 12), ("end", 12)):
            getattr(cells, f"set_margin_{side}")(margin)
        return cells

    def fill_models() -> None:
        query = search.get_text().strip().lower()
        kind = resource_kind.get_selected()
        shown = [m for m in state["models"] if m.task == "Chat" and (not query or query in f"{m.name} {m.source} {m.path} {m.format} {models.friendly_name(m.name)}".lower())]
        order = sort.get_selected()
        if order == 1:
            shown.sort(key=lambda m: m.name.lower())
        elif order == 2:
            shown.sort(key=lambda m: m.size, reverse=True)
        elif order == 3:
            shown.sort(key=lambda m: m.size)
        else:
            shown.sort(key=lambda m: (not m.launchable, m.name.lower()))
        saved = [c for c in connections.library_entries(saved_connections())
                 if not query or query in f"{c.name} {c.model} {c.endpoint}".lower()]
        entries = ([] if kind == 2 else shown[:300]) + ([] if kind == 1 else saved)
        selected_key = resource_key(state["connection"] or state["selected"])
        clear(model_list)
        live = sum(1 for s in services.serving.servers if s.process.poll() is None)
        summary.set_text("Scanning…" if state["scanning"] else
                         f"{len(state['models']):,} local models and files · {sum(1 for m in state['models'] if m.launchable):,} supported for local serving · {live:,} running")
        files = sum(1 for e in entries if isinstance(e, models.Model))
        collection.set_text(f"{files:,} local files · {len(entries) - files:,} saved connections shown"
                            + (f" · Scanned {time.strftime('%H:%M', time.localtime(state['last_scan']))}" if state["last_scan"] else ""))
        chosen = None
        for entry in entries:
            if isinstance(entry, models.Model):
                quant = models.quantization_label(entry.name)
                cells = resource_cells(models.friendly_name(entry.name), "Chat" if entry.launchable else "Other files", "Local model · " + entry.format,
                                       models.size_text(entry.size) + (f" · {quant}" if quant else ""), model_state(entry), card_fit(entry))
                label = f"{models.friendly_name(entry.name)} · Local model · {entry.format} · {model_state(entry)}"
            else:
                ready = ", ".join(connections.CAPABILITY_NAMES.get(c.get("Capability"), "?") for c in entry.checks
                                  if c.get("State") == "Passed" and c.get("Capability") != connections.MODELS)
                last = entry.checks[-1] if entry.checks else None
                observed = "Observed " + connections.stamp(last.get("At")) if last else "Not checked"
                cells = resource_cells(entry.name, ready, "Saved server connection", entry.endpoint, observed)
                label = f"{entry.name} · Saved server connection · {observed}"
            item = Gtk.ListBoxRow(child=cells)
            item.entry = entry
            item.update_property([Gtk.AccessibleProperty.LABEL], [label])
            model_list.append(item)
            if resource_key(entry) == selected_key:
                chosen = item
        # As on Windows, the chosen resource stays chosen; when it is filtered out or gone, the first one shown is.
        chosen = chosen or model_list.get_row_at_index(0)
        if chosen is not None:
            model_list.select_row(chosen)
        elif state["selected"] is not None or state["connection"] is not None:
            state["selected"] = state["connection"] = None
            selection()
        columns.set_visible(bool(entries))
        model_list.set_visible(bool(entries))
        no_matches.set_visible(not entries and not state["scanning"])
        no_matches_title.set_text("Your collection starts here" if not state["models"] else "No models match")
        no_matches_body.set_text("Scan common folders, or add the folder where your model weights live. Scan warnings appear above." if not state["models"]
                                 else "Try a different name or capability, or clear your filters.")
        clear_filter.set_visible(bool(state["models"]))
        add_folder_button.set_visible(not state["models"])

    def selection_changed(_box, item) -> None:
        if item is None:
            return
        entry = item.entry
        if isinstance(entry, connections.Connection):
            state["selected"], state["connection"] = None, entry
        else:
            state["selected"], state["connection"] = entry, None
        selection()
    model_list.connect("row-selected", selection_changed)

    def library_compare_profile() -> str | None:
        if state["connection"] is not None:
            return services.serving.connection_compare_profile(state["connection"])
        return services.serving.compare_profile(state["selected"]) if state["selected"] is not None else None

    def edit_library_connection() -> None:
        if state["connection"] is not None:
            open_connection(state["connection"].id)

    def open_connection(connection_id: str) -> None:
        """Edit saved connection / Connection settings: the editor with this connection selected."""
        outer.set_visible_child_name("connections")
        fill_connections()
        target = next((r for r in list_rows(connection_list) if r.connection.id == connection_id), None)
        if target is not None:
            connection_list.select_row(target)

    def build_context_choices() -> None:
        clear(context_buttons)
        group = None
        for tokens in memory.context_choices(state["context_cap"]):
            toggle = Gtk.ToggleButton(label=context_label(tokens))
            toggle.set_tooltip_text("Use current free VRAM on GPU. CPU uses the default context." if tokens == 0 else f"{tokens:,} tokens")
            toggle.update_property([Gtk.AccessibleProperty.LABEL], ["Automatic context window" if tokens == 0 else f"{tokens:,} context tokens"])
            if group is not None:
                toggle.set_group(group)
            group = group or toggle
            toggle.set_active(tokens == state["context"])
            toggle.set_sensitive(state["starting"] is None)
            toggle.connect("toggled", lambda t, value=tokens: t.get_active() and set_context(value))
            context_buttons.append(toggle)
        if state["context"] not in memory.context_choices(state["context_cap"]):
            set_context(0)

    def set_context(tokens: int) -> None:
        state["context"] = tokens
        update_fit()

    def selection() -> None:
        m = state["selected"]
        c = state["connection"]
        hint.set_visible(m is None and c is None)
        detail.set_visible(m is not None or c is not None)
        connection_edit.set_visible(c is not None)
        file_options.set_visible(m is not None)
        details_chat.set_visible(library_compare_profile() is not None)
        details_chat.set_sensitive(state["operation"] is None)
        if c is not None:
            model_title.set_text(c.name)
            model_facts.set_text(c.model + "\n" + c.endpoint)
            exact_name.set_text(c.model)
            model_path.set_text(c.endpoint)
            latest: dict[int, dict] = {}
            for check in c.checks:
                latest.pop(check.get("Capability"), None)
                latest[check.get("Capability")] = check
            selected_purpose.set_text("\n".join(f"{connections.CAPABILITY_NAMES.get(k, '?')} · {v.get('State')} · {connections.stamp(v.get('At'))}" for k, v in latest.items()))
            selected_purpose.set_visible(bool(latest))
            return
        if m is None:
            return
        model_title.set_text(models.friendly_name(m.name))
        model_facts.set_text(f"{'Chat' if m.launchable else 'Other files'} · {m.format} · {models.size_text(m.size)}")
        selected_purpose.set_text(models.purpose(m))
        selected_purpose.set_visible(True)
        exact_name.set_text(m.name)
        model_path.set_text(m.path)
        for toggle in list_children(context_buttons):
            toggle.set_sensitive(state["starting"] is None)
        profile = state["profiles"].get(m.path)
        cap = profile.max_context if profile is not None and profile.context_declared else None
        if m.path != state["context_path"] or cap != state["context_cap"]:
            if m.path != state["context_path"]:
                state["context"] = 0
            state["context_path"], state["context_cap"] = m.path, cap
            build_context_choices()
        start_button.set_visible(m.launchable)
        start_button.set_sensitive(m.launchable and state["operation"] is None and services.serving.running(m) is None)
        device.set_sensitive(state["operation"] is None)
        selected_status.set_text(model_state(m))
        launch_detail.set_text(m.note + "\nStart checks capability and saves a connection. Models run locally." if m.launchable else m.note)
        update_fit()
        update_runtime()

    def update_fit() -> None:
        m = state["selected"]
        visible = m is not None and m.launchable
        fit_panel.set_visible(visible)
        context_choice.set_visible(visible)
        if not visible:
            return
        profile = state["profiles"].get(m.path)
        live = services.serving.running(m)
        budget_sample = selected_budget()
        budget = memory.estimate_gpu_context(profile, budget_sample)
        cpu = device.get_selected() == 1
        fallback = memory.automatic_context(state["context_cap"])
        chosen = state["context"] or (budget.tokens if not cpu and budget.tokens else fallback)
        model_maximum.set_text(f"Model maximum · {state['context_cap']:,} tokens" if state["context_cap"] else "Model maximum · Unknown")
        if live is not None:
            observed = (live.connection.observed_context or {}).get("Tokens")
            gpu_maximum.set_text(f"Server loaded · {observed:,} tokens" if observed else "Server loaded · Context unreported")
        else:
            gpu_maximum.set_text(f"GPU fit estimate · {budget.tokens:,} tokens" if budget.tokens else
                                 "GPU fit estimate · No context fits" if budget.tokens == 0 else "GPU fit estimate · Unavailable")
        gpu_maximum.set_tooltip_text(budget.detail if budget.tokens is None else None)
        if live is not None:
            context_basis.set_text(f"Requested at launch · {live.context:,} tokens")
        elif state["context"]:
            context_basis.set_text(f"At launch · {chosen:,} tokens")
        elif cpu:
            context_basis.set_text(f"Auto · {chosen:,} tokens for CPU")
        elif budget.tokens == 0:
            context_basis.set_text("Auto needs more free VRAM.")
        elif budget.tokens is None:
            context_basis.set_text("Auto checks the selected GPU at launch.")
        else:
            context_basis.set_text(f"Auto · {chosen:,} tokens based on free VRAM")
        fit = memory.assess(profile, budget_sample, chosen)
        fit_title.set_text("Running" if live else "CPU selected" if cpu else "Insufficient GPU headroom" if not state["context"] and budget.tokens == 0 else fit.state)
        fit_detail.set_text("Free VRAM already reflects this server's allocation." if live else
                            "CPU serving uses system RAM. AI Gym does not estimate system RAM fit." if cpu else
                            budget.detail if not state["context"] and budget.tokens == 0 else fit.detail)
        fit_basis.set_text(((profile.unknown or profile.basis) if profile else "Model metadata unavailable")
                           + ". Based on model metadata, runtime headroom and the current reading for one GPU. Auto rechecks free VRAM at launch. "
                           "GGUF uses one slot, 256-token batches and 128-token microbatches. Context includes prompt, reasoning and output.")
        apply_recommendation.set_sensitive(state["operation"] is None)
        apply_recommendation.set_visible(not (live or (state["context"] == 0 and cpu == (budget.tokens == 0))))

    def use_recommended() -> None:
        m = state["selected"]
        if m is None or state["operation"] is not None:
            return
        budget = memory.estimate_gpu_context(state["profiles"].get(m.path), selected_budget())
        if budget.tokens == 0 or not adapters():
            device.set_selected(1)
        elif device.get_selected() == 1:
            device.set_selected(0)
        state["context"] = 0
        build_context_choices()
        update_fit()

    def update_runtime() -> None:
        m = state["selected"]
        if m is None or not m.launchable:
            selected_runtime.set_text("")
            return
        use = device.get_selected() != 1
        adapter = selected_gpu()
        settings = models.library_settings()
        backend = (None if adapter is not None and adapter.nvidia and state["gpu_sample"] is None else recommended_build(adapter, state["gpu_sample"])) if use else llama_runtime.CPU
        compute = f"{adapter.name if adapter else 'No GPU detected'} · {llama_runtime.name(backend) if backend else 'checking graphics support'}" if use else "CPU"
        if m.uses_python:
            python_backend = pyrt.backend_for(adapter) if use else pyrt.CPU
            selected_runtime.set_text(("GPT-QModel" if m.quantized else "PyTorch + Transformers")
                                      + (" · choose CPU or a supported GPU" if python_backend is None else f" · {pyrt.label(python_backend)}") + " · checked at launch")
        elif llama_runtime.uses_managed(settings):
            available = bool(llama_runtime.resolve(settings, use, backend)) if backend else False
            selected_runtime.set_text(f"{compute} · " + ("runtime ready" if available else "setup available at launch"))
        else:
            selected_runtime.set_text("Custom llama.cpp · " + ("runtime selected" if models.llama_server(use) else "setup needed"))

    def downloads_snapshot() -> list:
        return service.snapshot() if service is not None else []

    def scan() -> None:
        if state["scanning"] or state.get("demo_gpu"):
            return
        state["scanning"] = True
        state["scan_cancel"] = threading.Event()  # parity hook: closing the window cancels a scan (window.py)
        scan_progress.set_visible(True)
        scan_progress.pulse()
        fill_models()
        jobs = downloads_snapshot()
        locations = models.library_locations(jobs)
        notice.show("Discovering model files… You can cancel at any time.", "info")

        def work():
            inventory = models.scan_inventory([p for _, p in locations], state["scan_cancel"])
            found = [models.download_identity(m, jobs) for m in inventory.models if m.task == "Chat"]
            profiles = {m.path: memory.read(m.path, m.is_gguf, m.launchable, m.quantized) for m in found if m.launchable}
            return inventory, found, profiles

        def done(result) -> None:
            inventory, found, profiles = result
            state.update(models=found, profiles=profiles, scanning=False, last_scan=inventory.at, inventory=inventory, scanned_locations=locations)
            scan_progress.set_visible(False)
            show_scan(inventory, locations)
            fill_models()
            selection()

        def failed(error) -> None:
            state["scanning"] = False
            scan_progress.set_visible(False)
            notice.show("Discovery needs attention: " + str(error), "error")
            fill_models()
        run_async(work, done, failed)

    def show_scan(inventory, locations) -> None:
        """The Library message after a scan, the Scan details and the last-scan line under Model locations."""
        text, tone, shown = models.scan_message(inventory, len(locations))
        if shown:
            notice.show(text, tone)
        else:
            notice.set_reveal_child(False)
        scan_notes.set_text(models.scan_notes(inventory, locations))
        show_location_summary()

    def show_location_summary() -> None:
        ready = sum(1 for j in downloads_snapshot() if j.state == "Ready in library")
        last = state["last_scan"]
        location_summary.set_text(f"Managed downloads · {ready} verified bundles\n"
                                  + (f"Last scan · {time.strftime('%d %b %Y %H:%M', time.localtime(last))}" if last else "Not scanned yet"))

    def open_runtime_setup() -> None:
        show_view("setup")

    def stage(index: int) -> None:
        state["stage"] = index
        startup_stages.set(4 if index == models.READY else index)
        startup_detail.set_text(models.PHASES[min(index, 3)] + " · " + (models.friendly_name(state["starting"].name) if state["starting"] else ""))
        fill_models()

    def tick_startup() -> bool:
        if state["started_at"] is None:
            return False
        seconds = int(time.monotonic() - state["started_at"])
        startup_elapsed.set_text(f"Elapsed · {seconds // 60:02d}:{seconds % 60:02d}")
        startup_progress.pulse()
        return True

    def start_model() -> None:
        m = state["selected"]
        if m is None or state["operation"] is not None:
            return
        use = device.get_selected() != 1
        adapter = selected_gpu() if use else None
        context = state["context"]
        cancel = threading.Event()
        state.update(operation=cancel, starting=m, stage=0, started_at=time.monotonic())
        cancel_operation.set_visible(True)
        startup_hud.set_visible(True)
        state["startup_profile"] = None
        startup_chat.set_visible(False)
        for i, name in enumerate(models.PHASES):
            startup_stages.label(i, name)
        startup_stages.set(0)
        title = models.friendly_name(m.name)
        startup_detail.set_text("Inspecting · " + title)
        startup_elapsed.set_text("Elapsed · 00:00")
        startup_progress.set_visible(True)
        startup_cancel.set_sensitive(True)
        GLib.timeout_add(1000, tick_startup)
        selection()
        fill_models()
        window.set_status(f"Starting {title}… Checking the server before saving its connection.")

        def progress(text: str) -> None:
            on_main(lambda: (startup_detail.set_text(text), window.set_status(f"{title} · {text}")))

        def phase(index: int) -> None:
            on_main(stage, index)

        def finish() -> None:
            state.update(operation=None, starting=None, started_at=None)
            cancel_operation.set_visible(False)
            startup_progress.set_visible(False)
            startup_cancel.set_sensitive(False)
            window.set_status("")
            selection()
            fill_models()

        def done(server) -> None:
            finish()
            services.changed()
            last = server.connection.last_check(connections.CHAT) or {}
            state["server"] = server
            selected_status.set_text("Connection: " + server.connection.name)
            if last.get("State") == "Passed":
                state["startup_profile"] = server.connection.id
                startup_chat.set_visible(True)
                startup_detail.set_text(f"Model ready · {title}. Use in Compare to try it against another model.")
                notice.show(f"Chat ready · {server.connection.endpoint}. Connection added; use it in Compare models or Agent lab.", "success")
            else:
                message = f"Server started, but chat needs attention: {last.get('Detail', '')}"
                startup_detail.set_text(message)
                notice.show(message, "warn")
            fill_running()

        def failed(error) -> None:
            stopped = isinstance(error, (pyrt.Declined,)) or cancel.is_set()
            index = min(3, state["stage"])
            startup_stages.set(state["stage"])
            startup_stages.label(index, models.PHASES[index] + (" stopped" if stopped else " failed"))
            message = "Model launch cancelled." if stopped else "Could not start model: " + str(error)
            startup_detail.set_text(message)
            notice.show(message, "warn" if stopped else "error")
            finish()
        run_async(lambda: models.launch(services.serving, m, use, adapter, adapters(), context, progress, cancel,
                                        runtime_dialogs.ask_from_worker(window, cancel), phase, state["vulkan"]), done, failed)

    # ---- Running ----
    def fill_running() -> None:
        # The startup panel's "Use in Compare" belongs to the model it started; once that server stops, so does the panel.
        started = state.get("startup_profile")
        if started and not any(s.process.poll() is None and s.connection.id == started for s in services.serving.servers):
            state["startup_profile"] = None
            startup_chat.set_visible(False)
            startup_hud.set_visible(False)
        # Every server this session started, as Windows lists them: one that exited on its own shows "Stopped unexpectedly".
        servers = list(services.serving.servers)
        chosen = state.get("server")
        state["filling_running"] = True
        clear(running_list)
        selected_row = None
        for server in servers:
            name = Gtk.Label(label=server.model.name, xalign=0, wrap=True)
            name.add_css_class("gym-strong")
            alive = server.process.poll() is None
            text_box = box(name, Gtk.Label(label="Chat" if server.model.launchable else server.model.task, xalign=0),
                           muted(server.connection.endpoint, small=True), spacing=4)
            text_box.set_hexpand(True)
            for side in ("top", "bottom", "start", "end"):
                getattr(text_box, f"set_margin_{side}")(8)
            badge = pill("Running" if alive else "Stopped", "success" if alive else "warn")
            badge.set_valign(Gtk.Align.CENTER)
            badge.set_margin_end(12)
            item = Gtk.ListBoxRow(child=row(text_box, badge))
            item.server = server
            item.update_property([Gtk.AccessibleProperty.LABEL], [f"{server.model.name} · {server.connection.endpoint}"])
            running_list.append(item)
            if server is chosen:
                selected_row = item
        if selected_row is not None:
            running_list.select_row(selected_row)
        else:
            state["server"] = None
        state["filling_running"] = False
        serving_empty.set_visible(not servers)
        serving_controls.set_visible(bool(servers))
        show_server()

    def show_server() -> None:
        """The selected server's summary, capability states, actions and diagnostics (running.SelectionChanged on Windows).
        With nothing selected the last text stays, so "Server stopped…" remains readable after Stop."""
        server = state.get("server")
        alive = server is not None and server.process.poll() is None
        running_chat.set_visible(alive and services.serving.compare_profile(server=server) is not None)
        connection_settings.set_sensitive(server is not None)
        stop_selected.set_sensitive(server is not None and state["operation"] is None)
        if server is None:
            return
        c = server.connection
        checks = [x for x in c.checks if x.get("Capability") in connections.CAPABILITY_NAMES]
        server_summary.set_text(f"{'Chat' if server.model.launchable else server.model.task} · {c.name}\n{c.endpoint} · "
                                f"{'Running locally' if alive else 'Stopped unexpectedly'}\n"
                                + " · ".join(f"{connections.CAPABILITY_NAMES[x['Capability']]}: {x.get('State')}" for x in checks))
        clear(server_states)
        for x in checks:
            server_states.append(pill(f"{connections.CAPABILITY_NAMES[x['Capability']]} · {x.get('State')}", state_tone(x.get("State", ""))))
        reported = (c.observed_context or {}).get("Tokens")
        server_detail.set_text(f"{server.model.name}\n{c.endpoint}\nExact model ID: {c.model}\nRequested context: {server.context or 4096:,} tokens\n"
                               f"Reported context: {f'{reported:,} tokens' if reported else 'Unknown'}\nPID: {server.process.pid}\nRuntime: {server.runtime}\n"
                               f"Runtime log: {server.folder / 'runtime.log'}"
                               + "".join(f"\n{connections.CAPABILITY_NAMES[x['Capability']]}: {x.get('State')} · {x.get('Detail') or ''}" for x in checks))

    def running_selected(_box, item) -> None:
        if state.get("filling_running") or item is None:
            return
        state["server"] = item.server
        show_server()
    running_list.connect("row-selected", running_selected)

    def running_action(action: str) -> None:
        server = state.get("server")
        if server is None or state["operation"] is not None:
            return
        if action == "compare":
            use_in_compare(services.serving.compare_profile(server=server))
        elif action == "settings":
            open_connection(server.connection.id)
        elif action == "stop":
            stop_server(server)

    def refresh_status() -> None:
        fill_models()
        selection()
        fill_running()

    def use_in_compare(profile_id: str | None) -> None:
        """OpenModelInCompare: Compare models opens with this connection as the candidate; nothing is sent yet."""
        if profile_id is None or state["operation"] is not None:
            return
        window.navigate("Compare models")
        window.refreshers.get("compare-candidate", lambda _c: None)(profile_id)

    def stop_server(server) -> None:
        try:
            services.serving.stop(server)
        except Exception as error:  # noqa: BLE001 - shown like Windows' Stop server notice
            runtime_dialogs.notice(window, "Stop server", str(error))
            return
        state["server"] = None
        services.changed()
        refresh()
        server_detail.set_text("Server stopped. The connection remains saved; its capability checks were cleared.")
        notice.show("Model stopped. Its saved connection is kept for next time.", "info")

    # ---- Setup ----
    def llama_summary(settings: dict) -> str:
        if llama_runtime.uses_managed(settings):
            return (f"Managed llama.cpp {llama_runtime.tag()} · " + ("GPU runtime installed" if llama_runtime.resolve(settings, True) else "GPU setup on first launch")
                    + " · " + ("CPU ready" if llama_runtime.resolve(settings, False) else "CPU setup available"))
        path = settings.get("LlamaServer") or ""
        return "Custom llama.cpp · " + ("Path selected" if path and os.path.isfile(path) else "Choose executable")

    def default_backend(settings: dict) -> str:
        saved = settings.get("ManagedCuda")
        if saved in llama_runtime.BACKENDS:
            return saved
        first = adapters()[0] if adapters() else None
        return llama_runtime.CUDA13 if first is not None and first.nvidia else llama_runtime.VULKAN if state["vulkan"] and adapters() else llama_runtime.CPU

    def update_llama_setup() -> None:
        settings = models.library_settings()
        backend = llama_runtime.BACKENDS[llama_backend.get_selected()]
        label = llama_runtime.name(backend)
        installed = llama_runtime.installed(backend) is not None
        llama_status.set_text(llama_summary(settings))
        custom_path.set_text(settings.get("LlamaServer") or "No custom path saved.")
        use_managed.set_visible(not llama_runtime.uses_managed(settings))
        install_llama.set_label(f"Use {label}" if installed else f"Download and use {label}")
        llama_download.set_text(f"{label} is available locally." if installed else
                                f"{llama_runtime.download_size(backend) / 1048576:,.0f} MiB from llama.cpp’s official release. AI Gym verifies the download before using it.")

    llama_backend.connect("notify::selected", lambda *_: update_llama_setup())

    def fill_setup() -> None:
        settings = models.library_settings()
        clear(locations)
        for location in settings["Locations"]:
            remove = button("Stop scanning this folder")
            remove.connect("clicked", lambda *_x, p=location.get("Path"): remove_location(p))
            path = location.get("Path", "")
            status = "Included · folder found" if os.path.isdir(path) else "Included · folder unavailable"
            text = box(Gtk.Label(label=f"{location.get('Name', '')} · Custom folder", xalign=0), muted(path, small=True), muted(status, small=True), spacing=2)
            text.set_hexpand(True)
            locations.append(Gtk.ListBoxRow(child=row(text, remove), activatable=False))
        if not settings["Locations"]:
            locations.append(Gtk.ListBoxRow(child=muted("No folders added. Common folders are still scanned when switched on."), activatable=False))
        state["filling"] = True
        include_common.set_active(bool(settings.get("IncludeCommon", True)))
        state["filling"] = False
        common_found.set_text("\n".join(f"{name} · {'Found' if path.is_dir() else 'Not found'}\n{path}" for name, path in models.common_roots()))
        ready = [j for j in downloads_snapshot() if j.state == "Ready in library"]
        managed_locations.set_text("\n\n".join(f"{j.repository} · Managed download\n{j.folder}\n{'Included · folder found' if os.path.isdir(j.folder) else 'Unavailable'}"
                                               for j in ready) or "Verified downloads are included automatically. No managed models yet.")
        show_location_summary()
        folder = hubmodels.download_settings()["Folder"]
        download_folder.set_text(folder)
        download_space.set_text(hubmodels.storage_space(folder))
        if not state.get("backend_chosen"):
            llama_backend.set_selected(llama_runtime.BACKENDS.index(default_backend(settings)))
            state["backend_chosen"] = True
        update_llama_setup()
        python_path.set_text(models.python_runtime() or "No Python selected. Start a Python model to install the managed runtime.")
        base_python.set_text(models.python_runtime() or "Choose a base Python with PyTorch and Transformers.")
        quantized = models.quantized_python()
        quantized_path.set_text(quantized or "Not set up yet")
        if state["operation"] is None:
            quantized_status.set_text("Runtime selected · compatibility is checked when you start a quantized model." if quantized
                                      else "Set up once, then start GPTQ and AWQ models from your library.")

    def save_settings(settings: dict) -> bool:
        """Saves model-library.json, or says why not (an unreadable file is preserved, never replaced)."""
        try:
            models.save_library_settings(settings)
            return True
        except (ValueError, OSError) as error:
            runtime_dialogs.notice(window, "Model settings", str(error))
            return False

    def save_common() -> None:
        if state.get("filling"):
            return
        settings = models.library_settings()
        settings["IncludeCommon"] = include_common.get_active()
        save_settings(settings)

    def add_location() -> None:
        dialog = Gtk.FileDialog(title="Add a model folder")

        def picked(d, result) -> None:
            try:
                folder = d.select_folder_finish(result)
            except GLib.Error:
                return
            settings = models.library_settings()
            path = folder.get_path()
            if len(settings["Locations"]) >= 30:
                notice.show("Keep at most 30 custom folders.", "error")
                return
            if all(x.get("Path") != path for x in settings["Locations"]):
                settings["Locations"].append({"Name": folder.get_basename(), "Path": path, "Custom": True})
                if not save_settings(settings):
                    return
            fill_setup()
            scan()
        dialog.select_folder(window, None, picked)

    def remove_location(path: str) -> None:
        settings = models.library_settings()
        settings["Locations"] = [x for x in settings["Locations"] if x.get("Path") != path]
        if not save_settings(settings):
            return
        fill_setup()
        scan()
        notice.show("Folder excluded. Files, running models and saved connections are unchanged.", "info")

    def pick_runtime(kind: str) -> None:
        if state["operation"] is not None:
            return
        dialog = Gtk.FileDialog(title={"llama": "Choose llama-server", "python": "Choose a Python with PyTorch and Transformers",
                                       "quantized": "Choose the quantized text runtime's Python"}[kind])

        def picked(d, result) -> None:
            try:
                path = d.open_finish(result).get_path()
            except GLib.Error:
                return
            settings = models.library_settings()
            if kind == "llama":
                if Path(path).name != "llama-server":
                    notice.show("Choose llama-server from your llama.cpp build.", "error")
                    return
                settings.update(LlamaServer=path, UseManagedLlama=False)
            elif not pyrt.is_python(path):
                notice.show("Choose an executable Python interpreter.", "error")
                return
            else:
                settings["QuantizedPython" if kind == "quantized" else "Python"] = path
            if not save_settings(settings):
                return
            fill_setup()
            selection()
        dialog.open(window, None, picked)

    def use_managed_llama() -> None:
        settings = models.library_settings()
        settings["UseManagedLlama"] = True
        if not save_settings(settings):
            return
        fill_setup()
        selection()

    def operation_started(cancel: threading.Event) -> None:
        state["operation"] = cancel
        cancel_operation.set_visible(True)
        for widget in (install_llama, llama_backend, choose_custom, prepare_quantized, choose_quantized):
            widget.set_sensitive(False)
        selection()

    def operation_finished() -> None:
        state["operation"] = None
        cancel_operation.set_visible(False)
        cancel_llama.set_visible(False)
        setup_progress.set_visible(False)
        for widget in (install_llama, llama_backend, choose_custom, prepare_quantized, choose_quantized):
            widget.set_sensitive(True)
        fill_setup()
        selection()

    def install_managed_llama() -> None:
        if state["operation"] is not None:
            return
        backend = llama_runtime.BACKENDS[llama_backend.get_selected()]
        cancel = threading.Event()
        operation_started(cancel)
        cancel_llama.set_visible(True)

        def done(_path) -> None:
            settings = models.library_settings()
            settings["UseManagedLlama"] = True
            if backend != llama_runtime.CPU:
                settings["ManagedCuda"] = backend
            save_settings(settings)
            if backend == llama_runtime.CPU:
                device.set_selected(1)
            elif device.get_selected() == 1 and adapters():
                device.set_selected(0)
            llama_progress.set_text(f"{llama_runtime.name(backend)} is ready. Return to Library to start your model.")
            notice.show(llama_progress.get_text(), "success")
            operation_finished()

        def failed(error) -> None:
            llama_progress.set_text("Runtime setup cancelled. You can retry from here." if cancel.is_set() else "Runtime setup failed. " + str(error))
            operation_finished()
        run_async(lambda: llama_runtime.install(backend, lambda text: on_main(llama_progress.set_text, text), cancel), done, failed)

    def setup_quantized() -> None:
        if state["operation"] is not None:
            return
        if any(s.model.quantized for s in services.serving.servers if s.process.poll() is None):
            runtime_dialogs.notice(window, "Quantized runtime", "Stop running quantized models before updating their runtime.")
            return
        base = models.python_runtime()
        if not base:
            pick_runtime("python")
            return
        cancel = threading.Event()
        operation_started(cancel)
        setup_stages.set(1)
        setup_progress.set_visible(True)

        def progress(text: str) -> None:
            on_main(lambda: (quantized_status.set_text(text), setup_progress.pulse()))

        def done(path: str) -> None:
            settings = models.library_settings()
            settings["QuantizedPython"] = path
            save_settings(settings)
            setup_stages.set(3)
            operation_finished()
            notice.show("Quantized runtime ready. Choose a GPTQ or AWQ model in Library, then Start & connect.", "success")

        def failed(error) -> None:
            operation_finished()
            quantized_status.set_text("Runtime setup cancelled. Your base Python and model files were not changed; retry setup when ready."
                                      if cancel.is_set() else str(error))
            notice.show(quantized_status.get_text(), "error")
        run_async(lambda: pyrt.prepare_quantized(base, progress, cancel), done, failed)

    def change_download_folder() -> None:
        dialog = Gtk.FileDialog(title="Change download folder")

        def picked(d, result) -> None:
            try:
                folder = d.select_folder_finish(result).get_path()
                hubmodels.save_download_folder(folder)
            except GLib.Error:
                return
            except (OSError, ValueError) as error:
                runtime_dialogs.notice(window, "Download storage", str(error))
                return
            fill_setup()
            refresh_downloads()
        dialog.select_folder(window, None, picked)

    # ---- Hugging Face: the client and the queue ----
    def token() -> str:
        if state["token"] is None:
            try:
                state["token"] = hubtoken.load()
            except Exception:  # noqa: BLE001 - no keyring means no token
                state["token"] = ""
        return state["token"]

    def token_changed() -> None:
        state["token"] = None
        notice.show("Hugging Face access updated.", "success")

    hub = hubmodels.HubClient(token)
    service = None
    unavailable = None
    try:
        caches = [str(p) for name, p in models.common_roots() if name.startswith("Hugging Face")]
        service = hubmodels.Downloads(store.root(), hub, caches)
        services.closing.append(service.close)
    except (OSError, ValueError) as error:
        unavailable = str(error)

    def hub_search_now() -> None:
        query = hub_search.get_text()
        state["search_cancel"] = cancel = threading.Event()
        result_status.set_text("Searching Hugging Face…")
        search_empty.set_visible(False)
        client = state.get("hub_client") or hub

        def done(results) -> None:
            if cancel is not state.get("search_cancel"):
                return
            results = [r for r in results if r.capability == "Chat"]
            state.update(found=results, hub_model=None, inspected=None, pinned=None)
            clear(found_list)
            state["hub_rows"] = {}
            result_status.set_text("No models found. Try a different search or filter." if not results else
                                   f"{len(results)} {'model' if len(results) == 1 else 'models'} from Hugging Face · most downloaded first · refine search for more")
            for entry in results:
                local = muted("Not downloaded here", small=True)
                state["hub_rows"][entry.id] = local
                cells = row(hub_identity(entry.name, entry.id), Gtk.Label(label=entry.capability, width_chars=10, xalign=0),
                            Gtk.Label(label=entry.format, width_chars=11, xalign=0), local, spacing=14)
                cells.set_margin_top(8)
                cells.set_margin_bottom(8)
                item = Gtk.ListBoxRow(child=cells)
                item.entry = entry
                item.update_property([Gtk.AccessibleProperty.LABEL], [f"{entry.id} · {entry.capability} · {entry.format}"])
                found_list.append(item)
            found_list.set_visible(bool(results))
            search_empty_title.set_text("No models found")
            search_empty_body.set_text("Try a different search, publisher or format.")
            search_empty.set_visible(not results)
            if results:
                found_list.select_row(found_list.get_row_at_index(0))
            refresh_downloads()

        def failed(error) -> None:
            if cancel is not state.get("search_cancel"):
                return
            text = str(error) if isinstance(error, OSError) and str(error) and not isinstance(error, (TimeoutError, ConnectionError)) else \
                "Search unavailable. Check your connection and try again."
            result_status.set_text(text)
            search_art.set_moment("error")
            search_empty_title.set_text("Search unavailable")
            search_empty_body.set_text(text)
            search_empty.set_visible(found_list.get_row_at_index(0) is None)
        run_async(lambda: client.search(query, ["", "Unsloth"][publisher.get_selected()], ["", "GGUF", "Safetensors"][hub_format.get_selected()]), done, failed)

    hub_search.connect("activate", lambda *_: hub_search_now())
    publisher.connect("notify::selected", lambda *_: hub_search.get_text().strip() and hub_search_now())
    hub_format.connect("notify::selected", lambda *_: hub_search.get_text().strip() and hub_search_now())

    def inspect(entry) -> None:
        state.update(hub_model=entry, inspected=None, pinned=None, variants=[])
        state["inspect_cancel"] = cancel = threading.Event()
        set_dropdown(c_variant, [])
        c_title.set_text(entry.name)
        c_repo.set_text(entry.id)
        c_source.set_uri(hubmodels.page(entry.id))
        c_facts.set_text(f"Publisher: {entry.publisher} · Hosted on Hugging Face")
        c_note.set_text("Reading pinned files and integrity metadata…")
        c_context.set_text("")
        client = state.get("hub_client") or hub

        def done(repo) -> None:
            if cancel is not state.get("inspect_cancel"):
                return
            state["inspected"] = repo
            state["variants"] = list(repo.variants)
            set_dropdown(c_variant, [str(v) for v in repo.variants])
            c_variant.set_selected(0)
            jobs = [j for j in downloads_snapshot() if j.repository == repo.id and j.state != "Cancelled"]
            state["pinned"] = jobs[-1].id if jobs else None
            c_facts.set_text(f"Publisher: {entry.publisher} · Hosted on Hugging Face\nTask: {entry.task}\nLicense: {repo.license}\nRevision: {repo.revision[:12]}"
                             + (f"\nBase model: {repo.base_model}" if repo.base_model else "") + (" · Access terms may apply" if repo.gated else ""))
            c_note.set_text("" if repo.variants else "No complete GGUF or supported Safetensors bundle was found. Review the model card for other formats.")
            variant_changed()
            refresh_downloads()

        def failed(error) -> None:
            if cancel is not state.get("inspect_cancel"):
                return
            c_note.set_text(str(error) if isinstance(error, OSError) and str(error) else "Could not read this repository. Check access and retry.")
        run_async(lambda: client.inspect(entry.id), done, failed)

    found_list.connect("row-selected", lambda _b, item: item is not None and item.entry is not state["hub_model"] and inspect(item.entry))

    def selected_variant():
        index = c_variant.get_selected()
        return state["variants"][index] if 0 <= index < len(state["variants"]) else None

    def variant_changed() -> None:
        repo, variant = state["inspected"], selected_variant()
        c_context.set_text("")
        if repo is None or variant is None:
            return
        state["context_cancel"] = marker = object()
        c_context.set_text("Reading the selected file’s context metadata…")
        client = state.get("hub_client") or hub

        def done(result) -> None:
            if marker is state.get("context_cancel"):
                tokens, provenance = result
                c_context.set_text(f"Model context limit · {tokens:,} tokens · {provenance}" if tokens else "Model context limit · Unknown")
        run_async(lambda: client.inspect_context(repo, variant), done, lambda _e: c_context.set_text("Model context limit · Unknown"))
        refresh_downloads()

    c_variant.connect("notify::selected", lambda *_: variant_changed())

    def review_download() -> None:
        if service is None:
            runtime_dialogs.notice(window, "Download", unavailable or "Downloads are unavailable.")
            return
        if state["pinned"]:
            open_download(state["pinned"])
            return
        repo, variant = state["inspected"], selected_variant()
        if repo is None or variant is None:
            return
        existing = next((j for j in downloads_snapshot() if j.repository == repo.id and j.revision == repo.revision and j.variant == variant.name and j.state != "Cancelled"), None)
        if existing is not None:
            state["pinned"] = existing.id
            open_download(existing.id)
            return
        destination = hubmodels.download_settings()["Folder"]
        reviewed = str(uuid.uuid4())
        resolved = os.path.join(hubmodels.canonical(destination), "aigym-" + reviewed.replace("-", ""))
        files = muted("\n".join(f"{f.path} · {hubmodels.size_text(f.size)}" for f in variant.files), small=True)
        title = heading(repo.id, 18)
        preview = box(title, Gtk.Label(label=variant.name, xalign=0, wrap=True),
                      Gtk.Label(label=f"{hubmodels.size_text(variant.bytes)} · {len(variant.files)} {'file' if len(variant.files) == 1 else 'files'}", xalign=0),
                      muted(f"License: {repo.license}"), muted(variant.note), path_label(f"Destination: {resolved}"), muted(hubmodels.storage_space(destination), small=True),
                      muted(f"Pinned revision: {repo.revision}", small=True), Gtk.Expander(label="Review files", child=files),
                      muted("Files are downloaded and verified before appearing in Library. The model stays stopped."), spacing=6)
        dialog = Adw.AlertDialog(heading="Review download")
        dialog.set_extra_child(Gtk.ScrolledWindow(child=preview, propagate_natural_height=True, max_content_height=420, hscrollbar_policy=Gtk.PolicyType.NEVER))
        dialog.add_response("back", "Back")
        dialog.add_response("download", "Download model")
        dialog.set_response_appearance("download", Adw.ResponseAppearance.SUGGESTED)
        dialog.set_default_response("download")
        dialog.set_close_response("back")

        def responded(_d, response: str) -> None:
            if response != "download":
                return
            try:
                job = service.enqueue(repo, variant, destination, reviewed)
                state["pinned"] = job.id
            except (OSError, ValueError, RuntimeError) as error:
                runtime_dialogs.notice(window, "Download", str(error))
            refresh_downloads()
        dialog.connect("response", responded)
        dialog.present(window)
        window.open_dialog = dialog

    def act(job) -> None:
        try:
            if job.state == "Ready in library":
                view_in_library(job)
            elif job.state in ("Paused", "Needs attention"):
                service.resume(job.id)
            elif job.state in ("Downloading", "Queued", "Verifying files"):
                service.pause(job.id)
            elif job.state == "Cancelled":
                show_view("discover")
        except (OSError, ValueError, RuntimeError) as error:
            runtime_dialogs.notice(window, "Download", str(error))
        refresh_downloads()

    def action_label(job) -> str:
        return {"Paused": "Resume", "Needs attention": "Retry", "Ready in library": "View in library", "Cancelled": "Find models", "Pausing": "Pausing…"}.get(job.state, "Pause")

    def find_job(job_id):
        return next((j for j in downloads_snapshot() if j.id == job_id), None)

    def pinned_action() -> None:
        job = find_job(state["pinned"])
        if job is not None:
            act(job)

    def selected_download_action() -> None:
        job = find_job(state["download"])
        if job is not None:
            act(job)

    def cancel_download() -> None:
        job = find_job(state["download"])
        if job is not None:
            service.pause(job.id, cancel=True)
            refresh_downloads()

    def view_in_library(job) -> None:
        show_view("library")
        search.set_text("")
        match = next((m for m in state["models"] if m.path == job.folder or m.path.startswith(job.folder + os.sep)), None)
        if match is None:
            scan()
        else:
            state["selected"] = match
            fill_models()
            selection()

    def open_download(job_id: str) -> None:
        show_view("downloads")
        download_query.set_text("")
        status_filter.set_selected(0)
        state["download"] = job_id
        refresh_downloads()

    def download_selected(_box, item) -> None:
        if item is not None and item.job_id != state["download"]:
            state["download"] = item.job_id
            refresh_downloads()
    download_list.connect("row-selected", download_selected)
    download_query.connect("search-changed", lambda *_: refresh_downloads())
    status_filter.connect("notify::selected", lambda *_: refresh_downloads())

    tray_text = Gtk.Label(xalign=0, ellipsize=3)
    tray_progress = Gtk.ProgressBar(valign=Gtk.Align.CENTER)
    tray_progress.set_size_request(110, -1)
    tray_pause = button("Pause", lambda: tray_action())
    tray = row(tray_text, tray_progress, tray_pause, button("View downloads", lambda: (window.navigate("Models & connections"), show_view("downloads"))))
    tray.set_visible(False)
    window.tray.append(tray)

    def tray_action() -> None:
        job = next((j for j in downloads_snapshot() if j.active), None)
        if job is not None:
            act(job)

    def refresh_downloads() -> bool:
        jobs = downloads_snapshot()
        if unavailable is not None:
            count.set_text("Downloads unavailable · Another AI Gym instance may own the queue, or saved download settings need repair. "
                           "Existing files and settings have been preserved. " + unavailable)
        else:
            groups: dict[str, int] = {}
            for j in jobs:
                groups[j.state] = groups.get(j.state, 0) + 1
            count.set_text("No downloads yet" if not jobs else " · ".join(f"{n} {s.lower()}" for s, n in groups.items()))
        rows = state["download_rows"]
        text = download_query.get_text().strip().lower()
        wanted = STATUSES[status_filter.get_selected()]
        for j in jobs:
            if j.id not in rows:
                state_label = Gtk.Label(xalign=0)
                state_label.add_css_class("gym-strong")
                progress = Gtk.ProgressBar()
                detail_label = muted("", small=True)
                action = button("")
                action.connect("clicked", lambda *_x, job_id=j.id: find_job(job_id) and act(find_job(job_id)))
                identity = hub_identity(j.name, f"{j.repository} · {j.variant}")
                status_box = box(state_label, progress, detail_label, spacing=4)
                status_box.set_size_request(260, -1)
                cells = row(identity, status_box, action, spacing=14)
                cells.set_margin_top(10)
                cells.set_margin_bottom(10)
                item = Gtk.ListBoxRow(child=cells)
                item.job_id = j.id
                download_list.append(item)
                rows[j.id] = (item, state_label, detail_label, progress, action)
            item, state_label, detail_label, progress, action = rows[j.id]
            state_label.set_text(j.state + (f" · {j.percent:.0f}%" if j.state == "Downloading" else ""))
            for tone in ("gym-good", "gym-warn"):
                state_label.remove_css_class(tone)
            if j.state in ("Ready in library", "Needs attention"):
                state_label.add_css_class("gym-good" if j.state == "Ready in library" else "gym-warn")
            detail_label.set_text(j.progress_text + (f" · {j.rate_text}" if j.rate_text else "") if j.active or j.state == "Paused" else
                                  f"Files verified · {hubmodels.size_text(j.total)}" if j.state == "Ready in library" else j.detail)
            progress.set_fraction((j.verified_files / len(j.files) if j.state == "Verifying files" else j.percent / 100))
            progress.set_visible(j.active or j.state == "Paused")
            action.set_label(action_label(j))
            action.set_sensitive(j.state != "Pausing")
            item.set_visible((wanted == "All statuses" or j.state == wanted) and text in f"{j.repository} {j.variant}".lower())
            item.update_property([Gtk.AccessibleProperty.LABEL], [f"{j.repository} · {j.variant} · {state_label.get_text()}"])
        downloads_empty.set_visible(not jobs)
        download_list.set_visible(bool(jobs))
        if state["download"] is None and jobs:
            state["download"] = jobs[0].id
        selected = find_job(state["download"])
        if selected is not None and download_list.get_selected_row() is not rows[selected.id][0]:
            download_list.select_row(rows[selected.id][0])
        show_download(selected)
        for entry_id, label in state["hub_rows"].items():
            job = next((j for j in reversed(jobs) if j.repository == entry_id and j.state != "Cancelled"), None)
            label.set_text("Not downloaded here" if job is None else job.state + (f" · {job.percent:.0f}%" if job.state == "Downloading" else ""))
        show_pinned(jobs)
        active = next((j for j in jobs if j.active), None) or next((j for j in jobs if not j.terminal), None)
        recent = any(not j.terminal or (j.completed and time.time() - (hubmodels._when(j.completed) or 0) < 120) for j in jobs)
        tray.set_visible(recent)
        tray_text.set_text(f"Downloads · {sum(1 for j in jobs if j.state == 'Ready in library')} ready in library" if active is None else
                           f"Downloads · {sum(1 for j in jobs if not j.terminal)} unfinished · {active.name} · {active.state} · {active.progress_text}")
        tray_progress.set_visible(bool(active and active.active))
        tray_progress.set_fraction(active.percent / 100 if active else 0)
        tray_pause.set_visible(bool(active and active.active))
        tray_pause.set_sensitive(bool(active and active.state != "Pausing"))
        for j in jobs:
            if j.state == "Ready in library" and j.id not in state.setdefault("registered", set()):
                state["registered"].add(j.id)
                if state["models"] and not state["scanning"]:
                    scan()
        return True

    def show_download(j) -> None:
        for widget in (d_card, d_stages, d_state, d_progress, d_bytes, d_rate, d_action, d_cancel, d_detail, d_files_box, d_path_box, d_details):
            widget.set_visible(j is not None)
        d_art.set_visible(j is not None and j.state in ("Downloading", "Queued", "Verifying files"))
        if j is None:
            d_title.set_text("Select a download")
            d_repo.set_text("Progress, verified files and destination appear here.")
            return
        d_title.set_text(j.name)
        d_repo.set_text(f"{j.repository} · {j.variant}")
        d_card.set_uri(hubmodels.page(j.repository))
        d_state.set_text(f"{j.percent:.0f}%" if j.state == "Downloading" else j.state)
        d_bytes.set_text(f"{len(j.files)} {'file' if len(j.files) == 1 else 'files'} verified · {hubmodels.size_text(j.total)}" if j.state == "Ready in library" else j.progress_text)
        d_rate.set_text(j.rate_text)
        d_rate.set_visible(bool(j.rate_text))
        d_progress.set_visible(not j.terminal)
        d_progress.set_fraction(j.verified_files / len(j.files) if j.state == "Verifying files" else j.percent / 100)
        d_stages.set(3 if j.state == "Ready in library" else 1 if j.state == "Verifying files" else 0)
        d_action.set_label(action_label(j))
        d_action.set_sensitive(j.state != "Pausing")
        d_cancel.set_visible(not j.terminal)
        d_cancel.set_sensitive(j.state != "Pausing")
        d_detail.set_text(j.detail + (f"\nRetained partial files: {j.staging}" if j.state in ("Paused", "Cancelled") else ""))
        d_path.set_text(j.folder)
        lines, preceding = [], 0
        for i, f in enumerate(j.files):
            got = min(max(j.received - preceding, 0), f.size)
            preceding += f.size
            lines.append(f"{f.path}\n{'Verified · ' if i < j.verified_files else ''}{hubmodels.size_text(got)} / {hubmodels.size_text(f.size)}")
        d_files.set_text("\n\n".join(lines))
        created = hubmodels._when(j.created)
        completed = hubmodels._when(j.completed)
        d_facts.set_text(f"Source: Hugging Face\nPublisher: {j.repository.split('/')[0]}\nLicense: {j.license}\nPinned commit: {j.revision}\n"
                         f"Created: {time.strftime('%d %b %Y %H:%M', time.localtime(created)) if created else '—'}"
                         + (f"\nVerified: {time.strftime('%d %b %Y %H:%M', time.localtime(completed))}" if completed else "")
                         + "\nIntegrity: SHA-256 for LFS; Git blob SHA-1 for repository files.")

    def show_pinned(jobs) -> None:
        pinned = next((j for j in jobs if j.id == state["pinned"]), None)
        variant = selected_variant()
        c_variant_box.set_visible(pinned is None)
        c_fixed_box.set_visible(pinned is not None)
        c_fixed.set_text(pinned.variant if pinned else "")
        c_primary.set_sensitive(pinned is not None or variant is not None)
        c_primary.set_label("Review download" if pinned is None else "Open download")
        c_path.set_text(pinned.folder if pinned else hubmodels.download_settings()["Folder"])
        c_storage.set_visible(pinned is None)
        c_source.set_visible(state["hub_model"] is not None)
        if pinned is not None:
            c_note.set_text(f"Selected download: {pinned.variant}\nDestination and files are fixed for this job.")
        elif variant is not None:
            c_note.set_text(f"{variant.note}\n{hubmodels.size_text(variant.bytes)} · {len(variant.files)} {'file · ' if len(variant.files) == 1 else 'files · '}"
                            + hubmodels.storage_space(hubmodels.download_settings()["Folder"]))
        for widget in (c_stages, c_state, c_bytes, c_progress, c_pause, c_another):
            widget.set_visible(pinned is not None)
        if pinned is not None:
            c_state.set_text(pinned.state)
            c_bytes.set_text(pinned.progress_text + ("\n" + pinned.rate_text if pinned.rate_text else ""))
            c_progress.set_fraction(pinned.verified_files / len(pinned.files) if pinned.state == "Verifying files" else pinned.percent / 100)
            c_progress.set_visible(not pinned.terminal)
            c_stages.set(3 if pinned.state == "Ready in library" else 1 if pinned.state == "Verifying files" else 0)
            c_pause.set_label(action_label(pinned))
            c_pause.set_sensitive(pinned.state != "Pausing")
        discover_inspector.set_visible(True)
        c_access.set_visible(True)

    GLib.timeout_add(750, refresh_downloads)

    # ---- Connections (MainWindow.AiConnections.cs) ----
    def fill_connections() -> None:
        """Rebuilds the saved list and keeps the connection being edited selected; unsaved edits in the form stay."""
        state["readable"] = connections.load_error() is None
        saved = saved_connections()
        editing = state["editing"]
        state["filling_list"] = True
        clear(connection_list)
        chosen = None
        for c in saved:
            name = Gtk.Label(label=c.name, xalign=0, ellipsize=3)
            name.add_css_class("gym-strong")
            endpoint = muted(c.endpoint, small=True)
            endpoint.set_ellipsize(3)
            endpoint.set_wrap(False)
            model = muted(c.model, small=True)
            model.set_ellipsize(3)
            model.set_wrap(False)
            cells = box(name, endpoint, model, spacing=4)
            for side in ("top", "bottom", "start", "end"):
                getattr(cells, f"set_margin_{side}")(8)
            item = Gtk.ListBoxRow(child=cells)
            item.connection = c
            item.update_property([Gtk.AccessibleProperty.LABEL], [f"{c.name} · {c.endpoint} · {c.model}"])
            connection_list.append(item)
            if editing is not None and c.id == editing.id:
                chosen = item
        if chosen is not None:
            connection_list.select_row(chosen)
            state["editing"] = chosen.connection
        elif editing is not None:
            state["editing"] = None
        state["filling_list"] = False
        show_checks()
        edited_form()

    def connection_selected(_box, item) -> None:
        if state.get("filling_list") or item is None:
            return
        edit(item.connection)
    connection_list.connect("row-selected", connection_selected)

    def form_values() -> tuple:
        values = state["budget_values"]
        index = budget.get_selected()
        chosen = values[index] if 0 < index < len(values) else None
        return name_row.get_text().strip(), endpoint_row.get_text().strip(), model_row.get_text().strip(), key_row.get_text(), remember.get_active(), chosen

    def edit(c) -> None:
        """Fills the form from a saved connection, or a new one; selecting a row in the saved list does this."""
        state["editing"] = c
        state["filling_form"] = True
        if c is None:
            connection_list.unselect_all()
        name_row.set_text(c.name if c else "Local AI connection")
        endpoint_row.set_text(c.endpoint if c else "")
        model_row.set_text(c.model if c else "")
        key_row.set_text(connections.keys.get(c.id) if c else "")
        remember.set_sensitive(connections.keys.can_remember)
        remember.set_active(bool(c) and connections.keys.remembered(c.id))
        reported = connections.reported_models(c)
        picker.set_model(Gtk.StringList.new(reported))
        picker.set_selected(reported.index(c.model) if c and c.model in reported else Gtk.INVALID_LIST_POSITION)
        picker.set_sensitive(bool(reported))
        values = connections.budget_choices(c)
        state["budget_values"] = values
        budget.set_model(Gtk.StringList.new([connections.budget_label(v) for v in values]))
        existing = c.request_budget if c and c.request_budget is not None else 0
        budget.set_selected(values.index(existing) if existing in values else 0)
        budget.set_sensitive(len(values) > 1)
        state["filling_form"] = False
        state["form_saved"] = form_values() if c is not None else None
        show_checks()
        edited_form()

    def dirty() -> bool:
        return state["editing"] is None or form_values() != state["form_saved"]

    def edited_form(*_args) -> None:
        if state["filling_form"]:
            return
        changed = dirty()
        dirty_notice.set_visible(changed)
        edit_status.set_text("Unsaved changes · previous observations describe saved settings. Save before checking." if changed else
                             "Saved settings · checks below are dated observations, not live liveness.")
        check_button.set_sensitive(not changed and state["check_cancel"] is None)

    for entry in (name_row, endpoint_row, model_row, key_row):
        entry.connect("changed", edited_form)
    remember.connect("notify::active", edited_form)
    budget.connect("notify::selected", edited_form)

    def picked_model(*_args) -> None:
        item = picker.get_selected_item()
        if not state["filling_form"] and item is not None:
            model_row.set_text(item.get_string())
    picker.connect("notify::selected", picked_model)

    def show_checks() -> None:
        c = state["editing"]
        edit_heading.set_text(c.name if c else "New connection")
        context_fact.set_text(connections.reported_context(c))
        clear(capability_rows)
        for capability in (connections.MODELS, connections.CHAT):
            last = c.last_check(capability) if c else None
            name = Gtk.Label(label=connections.CAPABILITY_NAMES[capability], xalign=0, hexpand=True)
            observed = card(row(name, pill(last.get("State") if last else "Not checked", state_tone(last.get("State", "")) if last else "neutral"),
                                muted(connections.stamp(last.get("At")) if last else "—", small=True)), spacing=0)
            observed.set_tooltip_text(f"{connections.stamp(last.get('At'))} · {last.get('Detail') or ''}" if last else "No observation")
            capability_rows.append(observed)
        report.set_text(connections.check_report(c, state["readable"]))

    def choose_check(*_args) -> None:
        check_button.set_label("Check " + connections.CAPABILITY_NAMES[(connections.MODELS, connections.CHAT)[check_choice.get_selected()]].lower())
    check_choice.connect("notify::selected", choose_check)

    def editing_enabled(enabled: bool) -> None:
        connection_list.set_sensitive(enabled)
        form_list.set_sensitive(enabled)
        mutations.set_sensitive(enabled)
        check_button.set_sensitive(enabled)
        check_choice.set_sensitive(enabled)
        cancel_check.set_sensitive(not enabled)

    def save_connection() -> None:
        if state["check_cancel"] is not None:
            runtime_dialogs.notice(window, "AI connection", "Finish or cancel the active AI request first.")
            return
        if not state["readable"]:
            runtime_dialogs.notice(window, "AI connection", "Repair ai-connections.json before saving; existing file preserved.")
            return
        old = state["editing"]
        name, endpoint, model, key, remembered, chosen = form_values()
        try:
            c = connections.edited(old, name, endpoint, model, key, connections.keys.get(old.id) if old else "", chosen)
            connections.upsert(c)
        except (ValueError, OSError) as error:
            runtime_dialogs.notice(window, "AI connection", str(error))
            return
        connections.keys.set(c.id, key, remembered)
        state["editing"] = c
        fill_connections()
        edit(c)
        services.changed()

    def revert_edits() -> None:
        edit(state["editing"])

    def run_check() -> None:
        capability = (connections.MODELS, connections.CHAT)[check_choice.get_selected()]
        c = state["editing"]
        if state["check_cancel"] is not None or state["operation"] is not None:
            runtime_dialogs.notice(window, "AI request active", "Finish or cancel the active request first.")
            return
        if c is None:
            runtime_dialogs.notice(window, "Save connection", "Save the connection before checking it.")
            return
        if dirty():
            runtime_dialogs.notice(window, "Save changes", "Save or reselect this connection first. Checks use saved settings.")
            return
        if capability == connections.CHAT and not c.model.strip():
            report.set_text("Check could not complete: " + connections.MODEL_REQUIRED)
            return
        cancel = threading.Event()
        state["check_cancel"] = cancel
        editing_enabled(False)
        name = connections.CAPABILITY_NAMES[capability]
        report.set_text(f"Checking {name} at {c.endpoint}...")
        check_details.set_expanded(True)
        key = connections.keys.get(c.id)

        def work():
            result = connections.check(c, capability, key)
            context = connections.observe_context(c, key) if capability == connections.CHAT and result["State"] == "Passed" else c.observed_context
            return result, context

        def finish() -> None:
            state["check_cancel"] = None
            editing_enabled(True)
            edited_form()

        def done(outcome) -> None:
            finish()
            if cancel.is_set():
                report.set_text("Check cancelled. Previous results retained. The server may still be finishing the request.")
                return
            result, context = outcome
            fresh = next((x for x in saved_connections() if x.id == c.id), c)
            fresh.checks = [x for x in fresh.checks if x.get("Capability") != capability] + [result]
            fresh.observed_context = context
            try:
                connections.upsert(fresh)
            except (ValueError, OSError) as error:
                report.set_text("Check could not complete: " + str(error))
                return
            state["editing"] = fresh
            fill_connections()
            edit(fresh)
            services.changed()

        def failed(error) -> None:
            finish()
            report.set_text("Check cancelled. Previous results retained. The server may still be finishing the request." if cancel.is_set()
                            else "Check could not complete: " + str(error))
        run_async(work, done, failed)

    def remove_connection() -> None:
        c = state["editing"]
        if c is None:
            return
        if state["check_cancel"] is not None:
            runtime_dialogs.notice(window, "AI request active", "Finish or cancel the active request first.")
            return
        try:
            connections.remove(c.id)
        except (ValueError, OSError) as error:
            runtime_dialogs.notice(window, "AI connection", str(error))
            return
        edit(None)
        fill_connections()
        services.changed()

    search.connect("search-changed", lambda *_: fill_models())
    sort.connect("notify::selected", lambda *_: fill_models())
    resource_kind.connect("notify::selected", lambda *_: fill_models())
    services.listeners.append(lambda: (fill_running(), fill_connections(), fill_models()))

    def refresh() -> None:
        # Parity hook: an unreadable model-library.json is reported and kept; saving settings refuses until it is repaired.
        if models.library_settings_error():
            notice.show(models.library_settings_error() + ". " + models.LIBRARY_UNREADABLE, "warn")
        fill_running()
        fill_setup()
        fill_connections()
        refresh_downloads()
        if not state["models"] and not state["scanning"]:
            scan()
        else:
            fill_models()
        show_gpu()
        refresh_gpu()

    # ---- pictures for the screenshot mode: a GPU reading, a library, Hugging Face answers and a download queue ----
    def demo_gpu(found_adapters, sample, found_models, profiles) -> None:
        state.update(backend_chosen=False, adapters=found_adapters, gpu_sample=sample, demo_gpu=True, models=found_models, profiles=profiles, scanning=False, last_scan=time.time(),
                     selected=found_models[0] if found_models else None, connection=None)
        notice.set_reveal_child(False)
        device_choices()
        device.set_selected(0)
        fill_models()
        selection()
        show_gpu()

    def demo_discover(client, query: str) -> None:
        state["hub_client"] = client
        show_view("discover")
        hub_search.set_text(query)
        hub_search_now()

    def demo_downloads(queue) -> None:
        nonlocal service
        service = queue
        state["download"] = None
        show_view("downloads")
        refresh_downloads()

    def demo_serving(server) -> None:
        services.serving.servers.append(server)
        state["server"] = server
        state["selected"] = next((m for m in state["models"] if m.path == server.model.path), state["selected"])
        fill_running()
        fill_models()
        selection()

    # Parity hooks (window.py). The title bar search lists scanned chat models and saved connections; choosing one
    # selects it in Library. Esc stops the active model request; closing the window waits for it and for a scan.
    def open_resource(entry) -> None:
        window.navigate("Models & connections")
        show_view("library")
        search.set_text("")
        resource_kind.set_selected(0)
        is_connection = isinstance(entry, connections.Connection)
        state["connection"], state["selected"] = (entry, None) if is_connection else (None, entry)
        fill_models()
        selection()
    window.search_sources["models"] = lambda: (
        [("Model · " + friendly_name(m.name) + " · " + m.format, lambda m=m: open_resource(m)) for m in state["models"] if m.task == "Chat"]
        + [("Connection · " + c.name, lambda c=c: open_resource(c)) for c in connections.library_entries(saved_connections())])
    window.select_models_view = show_view
    window.register_busy(lambda: state["operation"] is not None or state.get("check_cancel") is not None,
                         lambda: (cancel_all(), state.get("check_cancel") is not None and state["check_cancel"].set()), escape=True)
    window.register_busy(lambda: state["scanning"], lambda: state.get("scan_cancel") is not None and state["scan_cancel"].set())
    window.demo["Models gpu"] = demo_gpu
    window.demo["Models serving"] = demo_serving
    window.demo["Models discover"] = demo_discover
    window.demo["Models downloads"] = demo_downloads
    window.demo["Models view"] = show_view
    def demo_review() -> None:
        wanted = next((i for i, v in enumerate(state["variants"]) if "Q4_K_M" in v.name), None)
        if wanted is not None:
            c_variant.set_selected(wanted)
        review_download()
    window.demo["Models review"] = demo_review
    window.demo["Models access"] = lambda: setattr(window, "open_dialog", runtime_dialogs.hub_access(window))
    window.demo["Models ask"] = lambda title, body, primary, secondary: setattr(window, "open_dialog", runtime_dialogs.ask(window, title, body, primary, secondary, lambda _a: None))
    window.models_quantized = quantized_card
    window.models_locations = locations_card

    def demo_library_connection(connection_id: str) -> None:
        """Library with a saved connection chosen: its dated checks, Edit saved connection and Use in Compare."""
        show_view("library")
        state["selected"], state["connection"] = None, next((c for c in saved_connections() if c.id == connection_id), None)
        fill_models()
        selection()

    def demo_connection_editor(connection_id: str, unsaved: bool = False) -> None:
        """The editor with a saved connection chosen and its Check details open; `unsaved` shows the warning that disables checks."""
        open_connection(connection_id)
        check_choice.set_selected(1)
        check_details.set_expanded(True)
        if unsaved:
            model_row.set_text(model_row.get_text() + "-q8")

    def demo_scan(inventory) -> None:
        """Model locations after a scan that found notes: the summary, the last scan and the Scan details."""
        jobs = downloads_snapshot()
        locations = models.library_locations(jobs)
        state.update(last_scan=inventory.at, inventory=inventory)
        show_view("setup")
        show_scan(inventory, locations)
        scan_details.set_expanded(True)

    window.demo["Models library connection"] = demo_library_connection
    window.demo["Models connection editor"] = demo_connection_editor
    window.demo["Models scan"] = demo_scan

    device_choices()
    choose_check()
    edit(None)
    selection()
    return page("Models & connections", "Find local model files, start one, and keep its saved connection. A saved connection is a configuration, not a running model.",
                content, header_actions), refresh
