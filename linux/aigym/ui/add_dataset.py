"""Add a dataset from your own files, Hugging Face or Kaggle: find the rows, map them to conversations, then check and save.

The work is done by aigym.sources, aigym.hub and aigym.kaggle; this file is only the screens. The result is an
ordinary saved dataset. Mirrors windows/src/AiGym/MainWindow.GymAddDataset.cs: a Hugging Face split is downloaded as
Parquet and read like a file of your own, and the Check step can count tokens with the Training lab base model.
"""
from __future__ import annotations

import threading
from dataclasses import dataclass, replace
from pathlib import Path
from types import SimpleNamespace
from typing import Callable

from gi.repository import Gdk, Gio, GLib, Gtk, Pango

from .. import autopilot, capacity, datasets, hub, hubtoken, kaggle, models, sources, store, tokens, training, web
from .. import python_runtime as pyrt
from .common import (box, button, card, clear, dropdown, eyebrow, flow, heading, mono, muted, pill, row, run_async,
                     spacer, tint)

DELIMITERS = (("Comma", ","), ("Tab", "\t"), ("Semicolon", ";"), ("Pipe", "|"))
OPS = ("=", "!=", "<=", ">=", "empty", "not empty")
ROLE_CHOICES = ("system", "user", "assistant", "skip")
PRESETS = (("1K", 1000), ("5K", 5000), ("10K · default", 10000), ("25K", 25000), ("All", datasets.MAX_EXAMPLES))
FILE_PATTERNS = ("*.jsonl", "*.ndjson", "*.json", "*.csv", "*.tsv", "*.parquet")


# Items are compared by identity: comparing two large tables row by row would be slow, and two files may hold the same rows.
@dataclass(eq=False)
class SourceItem:
    table: sources.SourceTable
    columns: list
    mapping: sources.SourceMapping
    why: str = ""
    sure: bool = False
    header: bool = True
    conversion: sources.SourceConversion | None = None
    error: str | None = None
    converting: threading.Event | None = None  # set to stop the conversion now running


class TwoPane(Gtk.Widget):
    """Two panes side by side, weighted, that stack once narrower than `threshold` (MainWindow.Design.cs TwoPane).

    Each pane keeps its own height and sits at the top, as on Windows. A pane that would get less than its minimum
    width also stacks them, so nothing is squeezed."""

    def __init__(self, first: Gtk.Widget, second: Gtk.Widget, first_weight: float = 1, second_weight: float = 1,
                 threshold: int = 900, spacing: int = 16) -> None:
        super().__init__()
        self.first, self.second = first, second
        self.weights, self.threshold, self.spacing = (first_weight, second_weight), threshold, spacing
        self.set_hexpand(True)
        first.set_parent(self)
        second.set_parent(self)

    def columns(self, width: int) -> tuple[int, int] | None:
        """The panes' widths side by side, or None when they stack."""
        if width < self.threshold:
            return None
        room = width - self.spacing
        left = int(room * self.weights[0] / sum(self.weights))
        right = room - left
        if left < self.first.measure(Gtk.Orientation.HORIZONTAL, -1)[0] or right < self.second.measure(Gtk.Orientation.HORIZONTAL, -1)[0]:
            return None
        return left, right

    def do_get_request_mode(self) -> Gtk.SizeRequestMode:
        return Gtk.SizeRequestMode.HEIGHT_FOR_WIDTH

    def do_measure(self, orientation: Gtk.Orientation, for_size: int) -> tuple[int, int, int, int]:
        one, two = (pane.measure(orientation, -1) for pane in (self.first, self.second))
        if orientation == Gtk.Orientation.HORIZONTAL:
            return max(one[0], two[0]), max(one[1] + two[1] + self.spacing, self.threshold), -1, -1
        widths = self.columns(for_size) if for_size >= 0 else None
        if widths is None:
            one, two = (pane.measure(orientation, for_size) for pane in (self.first, self.second))
            return one[0] + two[0] + self.spacing, one[1] + two[1] + self.spacing, -1, -1
        one, two = self.first.measure(orientation, widths[0]), self.second.measure(orientation, widths[1])
        return max(one[0], two[0]), max(one[1], two[1]), -1, -1

    def do_size_allocate(self, width: int, height: int, baseline: int) -> None:
        widths = self.columns(width)
        if widths is None:
            top = self.first.measure(Gtk.Orientation.VERTICAL, width)[1]
            self._place(self.first, 0, 0, width, top)
            self._place(self.second, 0, top + self.spacing, width, self.second.measure(Gtk.Orientation.VERTICAL, width)[1])
            return
        self._place(self.first, 0, 0, widths[0], self.first.measure(Gtk.Orientation.VERTICAL, widths[0])[1])
        self._place(self.second, widths[0] + self.spacing, 0, widths[1], self.second.measure(Gtk.Orientation.VERTICAL, widths[1])[1])

    @staticmethod
    def _place(pane: Gtk.Widget, x: int, y: int, width: int, height: int) -> None:
        area = Gdk.Rectangle()
        area.x, area.y, area.width, area.height = x, y, width, height
        pane.size_allocate(area, -1)

    def do_dispose(self) -> None:
        for pane in (self.first, self.second):
            if pane.get_parent() is self:
                pane.unparent()


def wrapping(*children: Gtk.Widget, spacing: int = 8) -> Gtk.FlowBox:
    """A row that wraps onto more lines when its pane is narrow, so a two-pane layout never squeezes it."""
    flowbox = Gtk.FlowBox(selection_mode=Gtk.SelectionMode.NONE, homogeneous=False, column_spacing=spacing, row_spacing=spacing,
                          max_children_per_line=12, valign=Gtk.Align.START)
    for child in children:
        flowbox.append(child)
        flowbox.get_last_child().set_focusable(False)
    return flowbox


def file_size(size: int) -> str:
    def one(value: float) -> str:
        text = f"{value:.1f}"
        return text[:-2] if text.endswith(".0") else text
    if size >= 1 << 20:
        return one(size / 1048576) + " MB"
    if size >= 1024:
        return one(size / 1024) + " KB"
    return f"{size:,} bytes"


def shape_title(shape: str) -> str:
    return next(title for key, title, _ in sources.SHAPES if key == shape)


def plural(count: int, word: str, many: str | None = None) -> str:
    return f"{count:,} {word if count == 1 else many or word + 's'}"


def field(title: str, widget: Gtk.Widget, stretch: bool = False) -> Gtk.Box:
    """A control with its caption above it, like a WinUI header. Only text boxes stretch to the card's width."""
    if not stretch:
        widget.set_halign(Gtk.Align.START)
    return box(muted(title, small=True), widget, spacing=4)


def single_line(text: str, chars: int) -> Gtk.Label:
    label = Gtk.Label(label=text, xalign=0)
    label.set_ellipsize(Pango.EllipsizeMode.END)
    label.set_max_width_chars(chars)
    label.set_single_line_mode(True)
    return label


def item_from(table: sources.SourceTable, header: bool = True, cancel: web.Cancel = None) -> SourceItem:
    columns = sources.profile(table)
    mapping, why, sure = sources.detect(table, columns)
    conversion = None
    try:
        conversion = sources.convert(table, mapping, cancel)
    except datasets.DatasetError:
        pass
    return SourceItem(table, columns, mapping, why, sure, header, conversion)


def guess_roles(table: sources.SourceTable, column: str | None) -> sources.Roles:
    """Roles for a newly chosen speaker column, as Windows guesses them."""
    roles = sources.Roles(ignore_case=True)
    index = table.column(column)
    if index < 0:
        return roles
    inbound = column is not None and column.lower() == "inbound"
    seen: set[str] = set()
    for cells in table.rows[:sources.PROFILE_ROWS]:
        name = sources.text(cells[index])
        if datasets.is_blank(name) or sources.fold(name) in seen:
            continue
        seen.add(sources.fold(name))
        low = name.lower()
        roles[name] = ("user" if inbound and low == "true" else "assistant" if inbound and low == "false"
                       else "user" if low in ("user", "human", "customer", "client", "prompter")
                       else "assistant" if low in ("assistant", "agent", "bot", "gpt", "support")
                       else "system" if low == "system" else "skip")
        if len(seen) == 12:
            break
    return roles


_DROP_CSS: list[Gtk.CssProvider] = []


def _drop_style() -> None:
    """The drop zone's dashed accent outline, as on Windows; it brightens while files are dragged over the page."""
    if _DROP_CSS:
        return
    provider = Gtk.CssProvider()
    css = (".gym-drop { border: 2px dashed alpha(@accent_color, 0.55); padding: 24px; }"
           ".gym-drop-over { border-color: @accent_color; }")
    if hasattr(provider, "load_from_string"):
        provider.load_from_string(css)
    else:
        provider.load_from_data(css, -1)
    display = Gdk.Display.get_default()
    if display is not None:
        Gtk.StyleContext.add_provider_for_display(display, provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 2)
    _DROP_CSS.append(provider)


def build(window: Gtk.Window, notify: Callable[[str, str], None], saved: Callable[[datasets.Dataset], None],
          closed: Callable[[], None]) -> SimpleNamespace:
    """The Add dataset view. saved(dataset) runs after a save, closed() when the view is left with Cancel."""
    items: list[SourceItem] = []
    state = {"current": None, "report": None, "position": 0, "keep": sources.DEFAULT_KEEP,
             "own_split": False, "held_item": None, "held_file_name": None,
             "loading": False, "rereading": set(), "building": False, "checking": False, "saving": False, "mode": "files"}
    timers: dict[str, int] = {}

    def later(key: str, fn: Callable[[], None], ms: int = 350) -> None:
        # Typing waits for a pause before the rows are converted again.
        if key in timers:
            GLib.source_remove(timers.pop(key))

        def fire() -> bool:
            timers.pop(key, None)
            fn()
            return False
        timers[key] = GLib.timeout_add(ms, fire)

    # ---- Step 1: files
    files = Gtk.ListBox(selection_mode=Gtk.SelectionMode.SINGLE)
    files.add_css_class("boxed-list")
    add_files = button("Add files")
    remove_file = button("Remove file")
    choose_files = button("Choose files", primary=True)
    privacy = muted("Files are read on this computer. Nothing is uploaded.", small=True)
    drop_title = heading("Drop files here", 18)
    drop_hint = muted("JSONL · JSON · CSV · TSV · Parquet. Several files can be combined into one dataset.")
    for label in (drop_title, drop_hint):
        label.set_xalign(0.5)
        label.set_justify(Gtk.Justification.CENTER)
    choose_files.set_halign(Gtk.Align.CENTER)
    drop_zone = tint(drop_title, drop_hint, choose_files)
    drop_zone.add_css_class("gym-drop")
    drop_zone.set_size_request(-1, 180)
    drop_zone.set_valign(Gtk.Align.FILL)
    _drop_style()

    def drop_highlight(active: bool) -> None:
        (drop_zone.add_css_class if active else drop_zone.remove_css_class)("gym-drop-over")

    def known(title: str, example: str) -> Gtk.Box:
        sample = mono(example)
        sample.add_css_class("gym-small")
        return card(heading(title, 14), sample, css="gym-tile", spacing=4)
    known_shapes = box(heading("Shapes AI Gym recognises", 14),
                       muted("Detected from the columns or keys. Anything else is mapped by hand.", small=True),
                       flow(known("Messages", '{"messages":[{"role":"user",…},{"role":"assistant",…}]}'),
                            known("ShareGPT", '{"conversations":[{"from":"human",…},{"from":"gpt",…}]}'),
                            known("Alpaca", '{"instruction":…,"input":…,"output":…}'),
                            known("Prompt and response columns", "question, answer · prompt, completion"),
                            known("One row per turn", "ticket_id, sent_at, speaker, text"),
                            known("Threads by parent ID", "message_id, parent_id, role, text"), min_width=230), spacing=6)
    file_buttons = row(add_files, remove_file)
    files_card = card(eyebrow("Step 1"), heading("Your files", 18),
                      muted("Add several files to combine them into one dataset; each is mapped on its own."),
                      drop_zone, files, file_buttons, privacy, known_shapes)

    # ---- Preview of the selected file
    preview_title = heading("", 18)
    why = Gtk.Label(xalign=0, wrap=True)
    why_box = tint(why)
    delimiter = dropdown([name for name, _ in DELIMITERS])
    delimiter.set_hexpand(False)
    delimiter.set_size_request(150, -1)
    header = Gtk.CheckButton(label="First row is the header")
    header.set_valign(Gtk.Align.END)
    csv_options = row(field("Delimiter", delimiter), header, spacing=14)
    # The first rows scroll sideways at their natural width rather than squeezing every column.
    preview_grid = Gtk.Viewport(hscroll_policy=Gtk.ScrollablePolicy.NATURAL)
    preview_grid_host = Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.AUTOMATIC, vscrollbar_policy=Gtk.PolicyType.NEVER, child=preview_grid)
    preview_note = muted("", small=True)
    issues = muted("", small=True)
    preview_card = card(preview_title, why_box, csv_options, preview_grid_host, preview_note, issues, spacing=12)

    # ---- Step 2: mapping
    shape_tiles: list[Gtk.ToggleButton] = []
    for _key, title, hint in sources.SHAPES:
        tile = Gtk.ToggleButton(child=box(heading(title, 14), muted(hint, small=True), spacing=2))
        tile.set_tooltip_text(f"{title}, {hint}")
        shape_tiles.append(tile)
    shapes = box(heading("Shape of the data", 14), flow(*shape_tiles, min_width=200), spacing=6)
    columns_host = box(spacing=10)
    roles_host = box(spacing=6)
    entity = dropdown([""])
    entity.set_hexpand(False)
    entity.set_size_request(320, -1)
    entity_note = muted("", small=True)
    system = Gtk.Entry(placeholder_text="Added to conversations that have no system message")
    join = Gtk.CheckButton(label="Join back-to-back turns from the same speaker into one message")
    trim = Gtk.CheckButton(label="Drop turns after the last assistant reply, so every conversation ends on the assistant")
    split = Gtk.CheckButton(label="Split conversations longer than 64 messages after an assistant reply")
    rules_host = box(spacing=10)
    map_card = card(eyebrow("Step 2"), heading("Turn rows into conversations", 18),
                    muted("AI Gym fills this in from the columns it recognises. Change anything that is wrong."),
                    shapes, columns_host, roles_host, box(field("Entity · decides the train / held-out split", entity), entity_note, spacing=4),
                    field("System prompt · optional", system, stretch=True), box(join, trim, split, spacing=4), rules_host, spacing=12)

    # ---- Result of the mapping
    result_title = heading("", 18)
    removed_host = box(spacing=2)
    previous = Gtk.Button(icon_name="go-previous-symbolic", tooltip_text="Previous conversation")
    following = Gtk.Button(icon_name="go-next-symbolic", tooltip_text="Next conversation")
    counter = Gtk.Label(xalign=0)
    example_entity = muted("", small=True)
    example_entity.set_ellipsize(Pango.EllipsizeMode.END)
    example_entity.set_wrap(False)
    example_entity.set_hexpand(True)
    bubbles = box(spacing=8)
    result_card = card(result_title, removed_host, row(previous, counter, following, example_entity), bubbles, spacing=12)

    to_check = button("Check and save", primary=True)
    cancel = button("Cancel")
    map_reason = muted("", small=True)
    map_reason.set_valign(Gtk.Align.CENTER)
    map_stage = box(files_card, preview_card, map_card, result_card, row(to_check, cancel, map_reason, spacing=10), spacing=16)

    # ---- Step 3: check and save
    check_rows = box(spacing=6)
    mask = Gtk.Switch(valign=Gtk.Align.CENTER)
    mask_state = muted("Keep as written", small=True)
    personal = muted("", small=True)
    check_card = card(eyebrow("Step 3"), heading("Check", 18), muted("The same rules as a JSONL import, applied to every file together."),
                      check_rows, row(box(heading("Emails and phone numbers", 14), mask_state, spacing=2), spacer(), mask), personal, spacing=12)
    presets = wrapping(spacing=6)
    preset_buttons: list[tuple[Gtk.ToggleButton, int]] = []
    for label, size in PRESETS:
        toggle = Gtk.ToggleButton(label=label)
        toggle.set_tooltip_text(f"Keep all, up to {datasets.MAX_EXAMPLES:,}" if size == datasets.MAX_EXAMPLES else f"Keep {size:,}")
        preset_buttons.append((toggle, size))
        presets.append(toggle)
    exact = Gtk.SpinButton.new_with_range(2, datasets.MAX_EXAMPLES, 500)
    exact.set_numeric(True)
    exact.set_size_request(180, -1)
    seed = Gtk.Entry(text="42", max_length=40)
    seed.set_size_request(120, -1)
    size_note = muted("", small=True)
    size_warning = Gtk.Label(xalign=0, wrap=True)
    size_warning.add_css_class("warning")
    size_warning.add_css_class("gym-small")
    size_card = card(heading("How many to keep", 18), presets, row(field("Conversations to keep", exact), field("Seed", seed), spacing=14),
                     size_note, size_warning, spacing=12)
    split_bar = row(spacing=4)
    split_note = muted("", small=True)
    # The held-out side: a fifth of the entities, or a file of the user's own.
    def split_tile(title: str, hint: str) -> Gtk.ToggleButton:
        tile = Gtk.ToggleButton(child=box(heading(title, 14), muted(hint, small=True), spacing=2))
        tile.set_tooltip_text(f"{title}, {hint}")
        return tile
    split_entity = split_tile("By entity, 80/20", "AI Gym holds out a fifth of the entities")
    split_own = split_tile("My own held-out file", "One of your files is the whole held-out side")
    held_file = dropdown([""])
    held_file.set_hexpand(False)
    held_file.set_size_request(260, -1)
    held_file_field = field("Held-out file", held_file)
    held_file_field.set_visible(False)
    held_hint = muted("", small=True)
    held_hint.set_visible(False)
    split_card = card(heading("Split", 18), flow(split_entity, split_own, min_width=200), held_file_field, held_hint, split_bar, split_note)
    name = Gtk.Entry(max_length=120)
    save = button("Save and review examples", primary=True)
    back = button("Back to mapping")
    save_reason = muted("", small=True)
    save_reason.set_valign(Gtk.Align.CENTER)
    save_reason.set_visible(False)
    save_reason.connect("notify::label", lambda label, _p: label.set_visible(bool(label.get_label())))
    save_card = card(field("Dataset name", name, stretch=True), wrapping(save, back, spacing=10), save_reason,
                     muted("The dataset opens for the usual review. A record of its files, mapping and seed is kept beside it, "
                           "so the same dataset can be built again.", small=True), spacing=12)
    # ---- Length in tokens: counted with the Training lab base model's tokenizer, the way training counts them.
    count_tokens = button("Count tokens")
    token_length = dropdown([f"{n:,} tokens" for n in tokens.TRAINING_LENGTHS])
    token_length.set_selected(2)
    token_length.set_hexpand(False)
    token_length.set_size_request(150, -1)
    token_spinner = Gtk.Spinner(valign=Gtk.Align.CENTER, visible=False)
    token_bars = Gtk.DrawingArea(content_height=72, hexpand=True, visible=False)
    token_stats = muted("Training stops on a conversation longer than its training length instead of cutting it short. "
                        "Count tokens to see which ones would.", small=True)
    leave_long = Gtk.CheckButton(label="Leave out conversations longer than the training length", active=True, visible=False)
    count_tokens.set_valign(Gtk.Align.END)
    token_card = card(heading("Length in tokens", 18), row(field("Training length", token_length), count_tokens, token_spinner, spacing=12),
                      token_bars, token_stats, leave_long, spacing=10)
    # As on Windows: Check and Length in tokens on the left; size, split and save on the right; stacked when narrow.
    check_stage = box(TwoPane(box(check_card, token_card, spacing=16), box(size_card, split_card, save_card, spacing=16), 6, 5, 760), spacing=16)
    check_stage.set_visible(False)

    # ---- Where the rows come from
    def source_tile(title: str, hint: str) -> Gtk.ToggleButton:
        tile = Gtk.ToggleButton(child=box(heading(title, 14), muted(hint, small=True), spacing=2))
        tile.set_tooltip_text(f"{title}, {hint}")
        return tile
    from_files = source_tile("Your files", "Read on this computer")
    from_hub = source_tile("Hugging Face", "Search public datasets")
    from_kaggle = source_tile("Kaggle", "Public datasets, one file at a time")
    source_row = flow(from_files, from_hub, from_kaggle, min_width=220)

    def results_list(height: int) -> tuple[Gtk.ListBox, Gtk.ScrolledWindow]:
        listing = Gtk.ListBox(selection_mode=Gtk.SelectionMode.SINGLE)
        listing.add_css_class("boxed-list")
        holder = Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.NEVER, vscrollbar_policy=Gtk.PolicyType.AUTOMATIC,
                                    propagate_natural_height=True, max_content_height=height, child=listing)
        holder.set_visible(False)
        holder.cap = height
        return listing, holder

    def fit(holder: Gtk.ScrolledWindow, listing: Gtk.ListBox) -> None:
        # Show every row up to the cap; a scrolled window does not grow with its list on its own.
        natural = listing.measure(Gtk.Orientation.VERTICAL, -1)[1]
        holder.set_min_content_height(min(holder.cap, natural))
        holder.set_visible(natural > 0)

    def list_entry(title_text: str, detail: str, pills: Gtk.Box | None, tag, chars: int = 70, enabled: bool = True) -> Gtk.ListBoxRow:
        title = single_line(title_text, chars)
        title.add_css_class("gym-heading")
        content = box(title, muted(detail, small=True), *( [pills] if pills is not None else []), spacing=3)
        for side in ("top", "bottom", "start", "end"):
            getattr(content, f"set_margin_{side}")(8 if side in ("top", "bottom") else 12)
        entry = Gtk.ListBoxRow(child=content, sensitive=enabled)
        entry.item = tag
        return entry

    def licence_pill(license: str, non_commercial: bool) -> Gtk.Label:
        return pill(license or "No licence stated", "warn" if not license or non_commercial else "neutral")

    # ---- Hugging Face: search, review, then read one split's rows into the same mapping step
    hub_query = Gtk.Entry(placeholder_text="Search datasets, or paste owner/name", hexpand=True)
    hub_search = button("Search", primary=True)
    hub_task = dropdown([name for name, _ in hub.TASKS])
    hub_license = dropdown([name for name, _ in hub.LICENSES])
    for widget, width in ((hub_task, 190), (hub_license, 160)):
        widget.set_hexpand(False)
        widget.set_size_request(width, -1)
    hub_open = Gtk.CheckButton(label="Hide gated")
    hub_status = muted("Results come from the Hub's own tags, sorted by downloads. Columns and rows are checked when you open a dataset.", small=True)
    hub_results, hub_results_host = results_list(340)
    hub_search_card = card(eyebrow("Step 1"), heading("Find a dataset on Hugging Face", 18),
                           muted("Only the dataset's description and its Parquet files are fetched. Nothing in a dataset is ever run."),
                           row(hub_query, hub_search), row(hub_task, hub_license, hub_open, spacing=10), hub_status, hub_results_host, spacing=10)
    hub_title = heading("", 18)
    hub_page = Gtk.LinkButton(label="Open on Hugging Face", halign=Gtk.Align.START)
    hub_facts = box(spacing=4)
    hub_split = dropdown([""])
    hub_split.set_hexpand(False)
    hub_split.set_size_request(380, -1)
    hub_preview = Gtk.Viewport(hscroll_policy=Gtk.ScrollablePolicy.NATURAL)
    hub_preview_host = Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.AUTOMATIC, vscrollbar_policy=Gtk.PolicyType.NEVER, child=hub_preview)
    hub_preview_note = muted("", small=True)
    hub_get = button("Download and map columns", primary=True)
    hub_progress = Gtk.ProgressBar(valign=Gtk.Align.CENTER)
    hub_progress.set_size_request(220, -1)
    hub_progress.set_visible(False)
    hub_stop = button("Stop")
    hub_stop.set_visible(False)
    hub_note = muted("", small=True)
    hub_note.set_valign(Gtk.Align.CENTER)
    hub_review_card = card(hub_title, hub_page, hub_facts, field("Subset and split", hub_split), hub_preview_host, hub_preview_note,
                           row(hub_get, hub_progress, hub_stop, hub_note, spacing=12), spacing=12)
    hub_review_card.set_visible(False)
    hub_stage = box(hub_search_card, hub_review_card, spacing=16)

    # ---- Kaggle: search, pick one file of a dataset, download it, then the same mapping step
    kaggle_query = Gtk.Entry(placeholder_text="Search datasets, or paste owner/name", hexpand=True)
    kaggle_search = button("Search", primary=True)
    kaggle_status = muted("Kaggle search returns names, sizes and licences. Rows are seen after a file is downloaded.", small=True)
    kaggle_results, kaggle_results_host = results_list(340)
    kaggle_search_card = card(eyebrow("Step 1"), heading("Find a dataset on Kaggle", 18),
                              muted("Public datasets need no Kaggle account. Only the file you choose is downloaded, and nothing in it is ever run."),
                              row(kaggle_query, kaggle_search), kaggle_status, kaggle_results_host, spacing=10)
    kaggle_title = heading("", 18)
    kaggle_page = Gtk.LinkButton(label="Open on Kaggle", halign=Gtk.Align.START)
    kaggle_facts = box(spacing=4)
    kaggle_files, kaggle_files_host = results_list(260)
    kaggle_get = button("Download and preview", primary=True)
    kaggle_progress = Gtk.ProgressBar(valign=Gtk.Align.CENTER)
    kaggle_progress.set_size_request(220, -1)
    kaggle_progress.set_visible(False)
    kaggle_stop = button("Stop")
    kaggle_stop.set_visible(False)
    kaggle_note = muted("", small=True)
    kaggle_note.set_valign(Gtk.Align.CENTER)
    kaggle_detail = card(kaggle_title, kaggle_page, kaggle_facts, heading("Choose the file to import", 14), kaggle_files_host,
                         muted("Kaggle has no row preview. The file opens in the same preview as your own files once it is downloaded; "
                               "try a small sample file first if there is one.", small=True),
                         row(kaggle_get, kaggle_progress, kaggle_stop, kaggle_note, spacing=12), spacing=12)
    kaggle_detail.set_visible(False)
    kaggle_stage = box(kaggle_search_card, kaggle_detail, spacing=16)
    # The saved Hugging Face read token opens gated datasets; it goes to the Hub and its viewer only.
    clients = SimpleNamespace(hub=hub.HubClient(hubtoken.load), kaggle=kaggle.KaggleClient())
    net = {"hub": None, "hub_review": None, "kaggle": None, "kaggle_files": [], "work": None, "run": 0}

    title_row = box(eyebrow("Add a dataset"), heading("Where do the conversations come from?", 22), spacing=2)
    view = box(title_row, source_row, hub_stage, kaggle_stage, map_stage, check_stage, spacing=16)
    view.set_hexpand(True)

    # ---- Behaviour

    def to_top() -> None:
        scroller = view.get_ancestor(Gtk.ScrolledWindow)
        if scroller is not None:
            scroller.get_vadjustment().set_value(0)

    def layout() -> None:
        to_top()
        checking, mode = state["checking"], state["mode"]
        source_row.set_visible(not checking)
        hub_stage.set_visible(not checking and mode == "hub")
        kaggle_stage.set_visible(not checking and mode == "kaggle")
        map_stage.set_visible(not checking and mode == "files")
        check_stage.set_visible(checking)
        state["building"] = True
        from_files.set_active(mode == "files")
        from_hub.set_active(mode == "hub")
        from_kaggle.set_active(mode == "kaggle")
        state["building"] = False

    def column_names() -> list[str]:
        current = state["current"]
        return list(current.table.columns) if current else []

    def column_box(title: str, selected: str | None, changed: Callable[[str | None], None], optional: bool) -> Gtk.Box:
        names = column_names()
        choices = (["None"] + names) if optional else names
        widget = dropdown(choices)
        widget.set_hexpand(False)
        widget.set_size_request(320, -1)
        if selected in names:
            widget.set_selected(names.index(selected) + (1 if optional else 0))
        elif optional:
            widget.set_selected(0)
        else:
            widget.set_selected(Gtk.INVALID_LIST_POSITION)

        def picked(*_args) -> None:
            if state["building"]:
                return
            index = widget.get_selected() - (1 if optional else 0)
            changed(names[index] if 0 <= index < len(names) else None)
        widget.connect("notify::selected", picked)
        return field(title, widget)

    def rule_editor(title: str, hint: str, rule: sources.SourceRule | None, changed: Callable[[sources.SourceRule | None], None]) -> Gtk.Box:
        names, owner = column_names(), state["current"]
        column = dropdown(["None"] + names)
        column.set_hexpand(False)
        column.set_size_request(220, -1)
        op = dropdown(list(OPS))
        op.set_hexpand(False)
        op.set_valign(Gtk.Align.END)
        value = Gtk.Entry(placeholder_text="Value", text=rule.value if rule else "")
        value.set_valign(Gtk.Align.END)
        value.set_hexpand(True)
        column.set_selected(names.index(rule.column) + 1 if rule is not None and rule.column in names else 0)
        op.set_selected(OPS.index(rule.op) if rule is not None and rule.op in OPS else 0)

        def sensitivity() -> None:
            chosen = column.get_selected() > 0
            op.set_sensitive(chosen)
            value.set_sensitive(chosen and op.get_selected() < 4)

        def push() -> None:
            # A pause in typing may end after another file was selected.
            if state["building"] or state["current"] is not owner:
                return
            sensitivity()
            chosen = column.get_selected() > 0
            changed(sources.SourceRule(names[column.get_selected() - 1], OPS[op.get_selected()], value.get_text()) if chosen else None)
        column.connect("notify::selected", lambda *_: push())
        op.connect("notify::selected", lambda *_: push())
        value.connect("changed", lambda *_: later("rule-" + title, push))
        sensitivity()
        return box(row(field(title, column), op, value), muted(hint, small=True), spacing=4)

    def show_example() -> None:
        clear(bubbles)
        current = state["current"]
        examples = current.conversion.examples if current and current.conversion else []
        count = len(examples)
        state["position"] = max(0, min(state["position"], count - 1))
        position = state["position"]
        previous.set_sensitive(position > 0)
        following.set_sensitive(position < count - 1)
        counter.set_text("No conversations yet" if count == 0 else f"{position + 1:,} of {count:,}")
        example_entity.set_text("" if count == 0 else "Entity · " + examples[position].entity)
        if count == 0:
            return
        for message in examples[position].messages:
            text = Gtk.Label(label=message.content, xalign=0, wrap=True, selectable=True)
            text.set_wrap_mode(Pango.WrapMode.WORD_CHAR)
            # A reply with weight 0 stays in the conversation as context; training does not learn from it.
            who = f"{message.role} · not learned from" if message.weight == 0 else message.role
            bubbles.append(box(eyebrow(who), text, spacing=4, css="gym-message"))

    def show_result() -> None:
        clear(removed_host)
        current = state["current"]
        if current is None:
            result_title.set_text("")
        elif current.error is not None:
            result_title.set_text("This mapping does not work yet")
            problem = Gtk.Label(label=current.error, xalign=0, wrap=True)
            problem.add_css_class("error")
            removed_host.append(problem)
        elif current.conversion is not None:
            conversion = current.conversion
            result_title.set_text(f"{plural(len(conversion.examples), 'conversation')} from {current.table.file}")
            for reason, count in conversion.removed.items():
                removed_host.append(muted(f"{count:,} removed · {reason}"))
            if not conversion.removed:
                removed_host.append(muted("Nothing was removed."))
        else:
            result_title.set_text("Converting…")
        show_example()
        update_actions()

    def update_actions() -> None:
        remove_file.set_sensitive(state["current"] is not None)
        empty = not items
        drop_zone.set_visible(empty)
        known_shapes.set_visible(empty)
        files.set_visible(not empty)
        file_buttons.set_visible(not empty)
        ready = bool(items) and all(x.conversion is not None and x.conversion.examples for x in items)
        reading = state["loading"] or bool(state["rereading"])
        to_check.set_sensitive(ready and not reading)
        blocked = next((x for x in items if x.conversion is None or not x.conversion.examples), None)
        map_reason.set_text("Reading files…" if reading else "Add a file first." if empty
                            else "Reading…" if any(x.conversion is None and x.error is None for x in items)
                            else f"{blocked.table.file} has no conversations yet. Check its mapping." if blocked else "")

    def stop_converting(item: SourceItem) -> None:
        if item.converting is not None:
            item.converting.set()
            item.converting = None

    def reconvert(item: SourceItem | None = None) -> None:
        item = item or state["current"]
        if item is None:
            return
        # A newer choice for the same file stops the older work. Another file's conversion goes on.
        stop_converting(item)
        stop = item.converting = threading.Event()
        item.conversion = None
        item.error = None
        table, mapping = item.table, item.mapping
        update_actions()

        def settle(conversion, error: str | None) -> None:
            if item.converting is not stop:
                return
            item.converting = None
            item.conversion, item.error = conversion, error
            if item in items:
                refresh_files()
                show_result()
        run_async(lambda: sources.convert(table, mapping, stop), lambda conversion: settle(conversion, None),
                  lambda error: settle(None, capacity.explain(error)))

    def change(edit: Callable[[sources.SourceMapping], sources.SourceMapping], rebuild: bool = False) -> None:
        current = state["current"]
        if state["building"] or current is None:
            return
        current.mapping = edit(current.mapping)
        # The control that raised this change may sit in the panel being rebuilt, so rebuild after its signal ends.
        if rebuild:
            GLib.idle_add(lambda: (show_mapping(), False)[1])
        state["position"] = 0
        reconvert()

    def show_mapping() -> None:
        state["building"] = True
        clear(columns_host)
        clear(roles_host)
        clear(rules_host)
        item = state["current"]
        if item is not None:
            mapping = item.mapping
            for (key, _, _), tile in zip(sources.SHAPES, shape_tiles):
                tile.set_active(key == mapping.shape)
            threads = mapping.shape == sources.THREADS
            turns = mapping.shape == sources.TURN_PER_ROW or threads
            lists = mapping.shape in (sources.AIGYM, sources.MESSAGES, sources.SHAREGPT)
            if lists:
                columns_host.append(column_box("Column with the list of messages", mapping.messages_column,
                                               lambda v: change(lambda m: replace(m, messages_column=v)), False))
            elif turns:
                if threads:
                    columns_host.append(column_box("Message ID", mapping.id_column, lambda v: change(lambda m: replace(m, id_column=v)), False))
                    columns_host.append(column_box("Parent ID · the message this one replies to", mapping.parent_column,
                                                   lambda v: change(lambda m: replace(m, parent_column=v)), False))
                else:
                    columns_host.append(column_box("Conversation ID · rows with the same value belong together", mapping.conversation_column,
                                                   lambda v: change(lambda m: replace(m, conversation_column=v)), False))
                    columns_host.append(column_box("Turn order · oldest first", mapping.order_column,
                                                   lambda v: change(lambda m: replace(m, order_column=v)), True))
                # A different speaker column has different names to give roles to.
                columns_host.append(column_box("Speaker", mapping.speaker_column,
                                               lambda v: change(lambda m: replace(m, speaker_column=v, roles=guess_roles(item.table, v)), rebuild=True), False))
                columns_host.append(column_box("Text", mapping.text_column, lambda v: change(lambda m: replace(m, text_column=v)), False))
            else:
                alpaca = mapping.shape == sources.ALPACA
                columns_host.append(column_box("Instruction · becomes the user message" if alpaca else "Prompt · becomes the user message",
                                               mapping.user_column, lambda v: change(lambda m: replace(m, user_column=v)), False))
                if alpaca:
                    columns_host.append(column_box("Input · added under the instruction", mapping.input_column,
                                                   lambda v: change(lambda m: replace(m, input_column=v)), True))
                columns_host.append(column_box("Reply · becomes the assistant message", mapping.assistant_column,
                                               lambda v: change(lambda m: replace(m, assistant_column=v)), False))
                columns_host.append(column_box("System prompt column", mapping.system_column,
                                               lambda v: change(lambda m: replace(m, system_column=v)), True))
            if threads:
                columns_host.append(muted("A message with several replies gives one conversation per reply, each starting from the first message.", small=True))
            if (lists or turns) and len(mapping.roles) > 0:
                roles_host.append(heading("Who is who", 14))
                for speaker, role in mapping.roles.items():
                    pick = dropdown(list(ROLE_CHOICES))
                    pick.set_hexpand(False)
                    pick.set_size_request(140, -1)
                    pick.set_selected(ROLE_CHOICES.index(role) if role in ROLE_CHOICES else 0)

                    def picked(widget, _param, speaker=speaker) -> None:
                        choice = ROLE_CHOICES[max(0, widget.get_selected())] if widget.get_selected() < len(ROLE_CHOICES) else "skip"

                        def edit(m: sources.SourceMapping) -> sources.SourceMapping:
                            roles = sources.Roles(m.roles.items(), ignore_case=True)
                            roles[speaker] = choice
                            return replace(m, roles=roles)
                        change(edit)
                    pick.connect("notify::selected", picked)
                    who = single_line(speaker, 24)
                    who.set_size_request(180, -1)
                    roles_host.append(row(who, pick, spacing=10))
            own = "None · each conversation is its own entity" if turns else "None · each row is its own entity"
            entity.set_model(Gtk.StringList.new([own] + list(item.table.columns)))
            entity.set_selected(item.table.column(mapping.entity_column) + 1)
            profile = next((c for c in item.columns if c.name == mapping.entity_column), None) if mapping.entity_column else None
            entity_note.set_text(
                f"{profile.distinct:,}{'+' if profile.distinct_capped else ''} values. Everything with the same {profile.name} lands on one side "
                "of the split, so held-out examples test values the model never trained on." if profile is not None
                else "Conversations are split one by one. Choose a column such as product or topic to test on groups the model never trained on.")
            if system.get_text() != mapping.system_prompt:
                system.set_text(mapping.system_prompt)
            join.set_active(mapping.join_turns)
            trim.set_active(mapping.trim_trailing)
            split.set_active(mapping.split_long)
            rules_host.append(rule_editor("Leave out rows where",
                                          "A matching row leaves out its whole conversation." if turns else "Matching rows are not imported.",
                                          mapping.exclude, lambda rule: change(lambda m: replace(m, exclude=rule))))
            if turns:
                rules_host.append(rule_editor("Do not learn from assistant rows where",
                                              "Matching replies stay in the conversation as context. Training does not learn from them.",
                                              mapping.context_only, lambda rule: change(lambda m: replace(m, context_only=rule))))
        state["building"] = False

    def show_preview() -> None:
        current = state["current"]
        for widget in (preview_card, map_card, result_card):
            widget.set_visible(current is not None)
        if current is None:
            show_result()
            return
        state["building"] = True
        table = current.table
        preview_title.set_text(table.file)
        why.set_text(("Looks like " + shape_title(current.mapping.shape).lower() + ". " if current.sure else "") + current.why)
        delimited = table.format in ("CSV", "TSV")
        csv_options.set_visible(delimited)
        labels = [label for label, _ in DELIMITERS]
        if table.delimiter in labels:
            delimiter.set_selected(labels.index(table.delimiter))
        header.set_active(current.header)
        shown_columns, shown_rows = min(len(table.columns), 8), min(len(table.rows), 6)
        grid = Gtk.Grid(column_spacing=18, row_spacing=6)
        grid.set_margin_bottom(6)
        profiled = min(len(table.rows), sources.PROFILE_ROWS)
        for c in range(shown_columns):
            column = current.columns[c]
            note = f"{column.kind} · {column.distinct:,}{'+' if column.distinct_capped else ''} values"
            if column.empty > 0:
                note += f" · {column.empty * 100 / profiled:.0f}% empty"
            title = single_line(column.name, 30)
            title.add_css_class("gym-heading")
            caption = single_line(note, 30)
            caption.add_css_class("gym-muted")
            caption.add_css_class("gym-small")
            grid.attach(box(title, caption, spacing=0), c, 0, 1, 1)
            for r in range(shown_rows):
                value = sources.text(table.rows[r][c]).replace("\r\n", " ").replace("\n", " ").replace("\r", " ")
                grid.attach(single_line(value[:90] + "…" if len(value) > 90 else value, 30), c, r + 1, 1, 1)
        preview_grid.set_child(grid)
        more = f" and {shown_columns} of {len(table.columns)} columns" if len(table.columns) > shown_columns else ""
        preview_note.set_text(f"First {shown_rows:,} of {len(table.rows):,} rows{more} · {table.format}"
                              f"{'' if table.encoding == table.format else ' · ' + table.encoding} · {file_size(table.bytes)}"
                              f"{f' · only the first {len(table.rows):,} rows were read' if table.truncated else ''}")
        if table.issue_count:
            lines = "\n".join(f"Line {i.line:,} · {i.message}" for i in table.issues[:5])
            issues.set_text(f"{plural(table.issue_count, 'line')} could not be read and {'is' if table.issue_count == 1 else 'are'} left out:\n"
                            + lines + ("\n…" if table.issue_count > 5 else ""))
        issues.set_visible(table.issue_count > 0)
        state["building"] = False
        show_mapping()
        show_result()

    def refresh_files() -> None:
        state["building"] = True
        clear(files)
        selected = None
        for item in items:
            title = single_line(item.table.file, 60)
            title.add_css_class("gym-heading")
            pills = row(pill(shape_title(item.mapping.shape), "accent" if item.sure else "neutral"), spacing=6)
            if item.table.issue_count > 0:
                pills.append(pill(f"{plural(item.table.issue_count, 'bad line')}", "warn"))
            if item.conversion is not None:
                count = len(item.conversion.examples)
                pills.append(pill(plural(count, "conversation"), "danger" if count == 0 else "neutral"))
            entry = Gtk.ListBoxRow()
            entry.item = item
            content = box(title, muted(f"{file_size(item.table.bytes)} · {len(item.table.rows):,} rows", small=True), pills, spacing=3)
            for side in ("top", "bottom", "start", "end"):
                getattr(content, f"set_margin_{side}")(8 if side in ("top", "bottom") else 12)
            entry.set_child(content)
            files.append(entry)
            if item is state["current"]:
                selected = entry
        if selected is not None:
            files.select_row(selected)
        state["building"] = False
        update_actions()

    def select(item: SourceItem | None, from_list: bool = False) -> None:
        state["current"] = item
        state["position"] = 0
        # The list is not rebuilt while it is reporting its own selection.
        if from_list:
            update_actions()
        else:
            refresh_files()
        show_preview()
        if item is not None and item.conversion is None and item.error is None and item.converting is None:
            reconvert()

    def open_paths(paths: list[str]) -> None:
        if state["loading"]:
            return
        fresh = [p for p in paths if not any(x.table.path == p for x in items)]
        if state["mode"] != "files":
            state["mode"] = "files"
            layout()
        if state["checking"]:
            stage(False)
        if not fresh:
            return
        state["loading"] = True
        alive, stop = begin("files")
        update_actions()

        def work():
            found = []
            for path in fresh:
                try:
                    found.append((path, item_from(sources.read_file(path, stop), cancel=stop), None))
                except web.Cancelled:
                    raise
                except Exception as error:  # noqa: BLE001 - one file that cannot be read never hides the others
                    found.append((path, None, capacity.explain(error)))
            return found

        def done(found) -> None:
            # The view may have been left while the files were read.
            if not alive():
                return
            state["loading"] = False
            last = None
            for path, item, error in found:
                if item is None:
                    notify(f"{Path(path).name} was not added. {error}", "error")
                else:
                    items.append(item)
                    last = item
                    warn_if_cut(item)
            if not name.get_text() and items:
                name.set_text(Path(items[0].table.file).stem)
            select(last or state["current"] or (items[0] if items else None))

        def failed(error) -> None:
            if not alive():
                return
            state["loading"] = False
            notify(capacity.explain(error), "error")
            update_actions()
        run_async(work, done, failed)

    def warn_if_cut(item: SourceItem) -> None:
        if item.table.truncated:
            notify(f"{item.table.file} is too large to read whole. AI Gym read its first {len(item.table.rows):,} rows; "
                   "the rest are not included. Split the file to use all of it.", "warn")

    def options() -> sources.CheckOptions:
        text = seed.get_text().strip()
        return sources.CheckOptions(state["keep"], text or "42", mask.get_active())

    def check_row(label: str, value: str, strong: bool = False) -> Gtk.Box:
        left = heading(label, 14) if strong else muted(label)
        left.set_hexpand(True)
        right = heading(value, 14) if strong else Gtk.Label(label=value, xalign=1)
        right.set_xalign(1)
        return row(left, right, spacing=16)

    def show_split_choice() -> None:
        own_split = state["own_split"]
        state["building"] = True
        split_entity.set_active(not own_split)
        split_own.set_active(own_split)
        if state["held_item"] is not None and state["held_item"] not in items:
            state["held_item"] = None
        several = len(items) >= 2
        if own_split and several and state["held_item"] is None:
            state["held_item"] = items[-1]
        held_file_field.set_visible(own_split and several)
        held_hint.set_visible(own_split)
        held_hint.set_text("Every conversation in this file is held out, and nothing else is. Training conversations with an entity in it are removed, "
                           "so the test stays unseen." if several else
                           "Add the held-out file beside your training files with Back to mapping, then Add files, and choose it here.")
        held_file.set_model(Gtk.StringList.new([x.table.file for x in items] or [""]))
        held_file.set_selected(items.index(state["held_item"]) if state["held_item"] is not None else Gtk.INVALID_LIST_POSITION)
        state["building"] = False

    # Token counts belong to the conversations they were counted for (by identity, as Windows keys them).
    token_state = {"lengths": None, "counts": {}, "of": [], "bins": [], "tokenizer": "", "left_out": None}

    def token_limit() -> int:
        return tokens.TRAINING_LENGTHS[min(max(0, token_length.get_selected()), len(tokens.TRAINING_LENGTHS) - 1)]

    def counted_for(conversions: list, examples: list, lengths: tokens.TokenLengths, tokenizer: str) -> dict:
        """Built on a worker: the counts by conversation, for as long as these conversions are the ones shown."""
        return {"lengths": lengths, "counts": {id(x): (x, n) for x, n in zip(examples, lengths.counts)}, "of": conversions,
                "bins": lengths.histogram(24), "tokenizer": tokenizer, "left_out": None}

    def forget_tokens() -> None:
        token_state.update(lengths=None, counts={}, of=[], bins=[], left_out=None)
        show_tokens()

    def draw_tokens(_area, cr, width: int, height: int) -> None:
        lengths = token_state["lengths"]
        if lengths is None:
            return
        colors = window.theme.colors if getattr(window, "theme", None) is not None else {"accent": "#3b82f6", "heldOut": "#d97706"}
        bins = token_state["bins"]
        peak = max(1, max(bins))
        bin_width = max(1, lengths.longest) / 24
        gap = 3
        bar = (width - gap * 23) / 24
        limit = token_limit()
        for i, n in enumerate(bins):
            tall = max(0 if n == 0 else 2, height * n / peak)
            if tall <= 0:
                continue
            tone = colors["heldOut"] if i * bin_width >= limit else colors["accent"]
            value = tone.lstrip("#")
            cr.set_source_rgb(*(int(value[k:k + 2], 16) / 255 for k in (0, 2, 4)))
            cr.rectangle(i * (bar + gap), height - tall, bar, tall)
            cr.fill()

    def show_tokens() -> None:
        lengths = token_state["lengths"]
        token_bars.set_visible(lengths is not None)
        leave_long.set_visible(lengths is not None)
        if lengths is None:
            return
        limit = token_limit()
        token_bars.queue_draw()
        token_bars.update_property([Gtk.AccessibleProperty.LABEL],
                                   [f"Token lengths of {len(lengths.counts)} conversations; {lengths.over(limit)} are over {limit} tokens"])
        over = lengths.over(limit)
        token_stats.set_text(f"Counted with {token_state['tokenizer']}'s tokenizer. Median {lengths.median:,} · 95th percentile "
                             f"{lengths.percentile95:,} · longest {lengths.longest:,} tokens. "
                             + (f"All fit in {limit:,} tokens." if over == 0 else
                                f"{over:,} conversation{' is' if over == 1 else 's are'} over {limit:,} tokens and would stop a run of that length."))

    def training_choice() -> tuple[str, str]:
        """The Training lab's base model and Python; a Python AI Gym set up for training works too."""
        chosen = getattr(window, "training_choice", None)
        base, python = chosen() if chosen is not None else ("", "")
        if not python:
            for backend in (pyrt.CUDA, pyrt.CPU, pyrt.XPU, pyrt.ROCM):
                try:
                    installed = pyrt.installed(pyrt.recipe_for(backend), False)
                except (ValueError, OSError):
                    installed = None
                if installed:
                    python = installed
                    break
        return base, python or models.python_runtime() or ""

    def count_clicked() -> None:
        conversions = [item.conversion for item in items if item.conversion]
        total = total_converted()
        if not total:
            return
        base, python = training_choice()
        alive, stop = begin("tokens")
        count_tokens.set_sensitive(False)
        token_spinner.set_visible(True)
        token_spinner.start()
        token_stats.set_text(f"Counting tokens for {total:,} conversations…")

        def finish() -> None:
            count_tokens.set_sensitive(True)
            token_spinner.stop()
            token_spinner.set_visible(False)

        def work() -> dict:
            examples = [x for conversion in conversions for x in conversion.examples]
            counted = tokens.count(python, training.runtime_dir() / "Count-Tokens.py", base, examples, stop)
            return counted_for(conversions, examples, counted, Path(base.rstrip("/")).name)

        def done(counted: dict) -> None:
            finish()
            if not alive():
                return
            token_state.update(counted)
            show_tokens()
            if state["checking"]:
                recheck()

        def failed(error) -> None:
            finish()
            if alive():
                token_stats.set_text(capacity.explain(error))
        run_async(work, done, failed)

    def show_token_counts(counts: list[int], tokenizer: str) -> None:
        """Token counts given for the current conversations, in order (for screenshots, without a tokenizer)."""
        conversions = [item.conversion for item in items if item.conversion]
        examples = [x for conversion in conversions for x in conversion.examples]
        counted = tokens.TokenLengths(tuple(counts[i % len(counts)] for i in range(len(examples))))
        token_state.update(counted_for(conversions, examples, counted, tokenizer))
        show_tokens()
        recheck()

    token_bars.set_draw_func(draw_tokens)

    def recheck() -> None:
        # A newer choice stops the older check.
        alive, stop = begin("check")
        state["report"] = None
        own = state["held_item"] if state["own_split"] and state["held_item"] is not None and len(items) >= 2 else None
        training_side = [item.conversion.examples for item in items if item is not own and item.conversion]
        held_side = own.conversion.examples if own is not None and own.conversion else None
        limit = token_limit()
        counts = token_state["counts"] if token_state["lengths"] is not None and leave_long.get_active() else None
        tokenizer = token_state["tokenizer"]
        state["held_file_name"] = own.table.file if own is not None else None
        chosen = options()
        save.set_sensitive(False)
        save_reason.set_text("Checking…")

        def work() -> tuple[sources.CheckReport, tuple[int, int, str] | None]:
            examples = training_side[0] if len(training_side) == 1 else [x for side in training_side for x in side]
            held_conversations = held_side
            if counts is None:
                return sources.check(examples, chosen, held_conversations, stop), None

            def fits(example) -> bool:
                counted = counts.get(id(example))
                return counted is None or counted[0] is not example or counted[1] <= limit
            before = len(examples) + len(held_conversations or ())
            examples = [x for x in examples if fits(x)]
            if held_conversations is not None:
                held_conversations = [x for x in held_conversations if fits(x)]
            left = before - len(examples) - len(held_conversations or ())
            return sources.check(examples, chosen, held_conversations, stop), (limit, left, tokenizer)

        def failed(error) -> None:
            if alive():
                save_reason.set_text(capacity.explain(error))

        def done(checked) -> None:
            if not alive():
                return
            result, dropped = checked
            token_state["left_out"] = dropped
            state["report"] = result
            keep = state["keep"]
            clear(check_rows)
            for item in items:
                conversion = item.conversion
                check_rows.append(check_row(f"{item.table.file}{' · held out' if item is own else ''} · conversations",
                                            f"{len(conversion.examples) if conversion else 0:,}"))
                for reason, count in (conversion.removed.items() if conversion else []):
                    check_rows.append(check_row(f"    removed · {reason}", f"{count:,}"))
            if dropped is not None:
                check_rows.append(check_row(f"Longer than {dropped[0]:,} tokens, left out", f"{dropped[1]:,}"))
            check_rows.append(check_row("Exact duplicates removed (first copy kept)", f"{result.duplicates:,}"))
            check_rows.append(check_row("Pass every rule", f"{result.passed:,}", strong=True))
            if result.own_held_out is not None:
                check_rows.append(check_row("Training conversations sharing an entity with the held-out file, removed", f"{result.same_entity:,}"))
                if result.size_left_out > 0:
                    check_rows.append(check_row("Training conversations left out by the size you chose", f"{result.size_left_out:,}"))
            elif result.passed > keep:
                check_rows.append(check_row("Left out by the size you chose", f"{result.passed - keep:,}"))
            check_rows.append(check_row("Held-out copies of training conversations removed", f"{result.leaks:,}"))
            check_rows.append(check_row("In the dataset", f"{len(result.examples):,}", strong=True))
            personal.set_text("No email addresses or phone numbers were found." if result.emails + result.phones == 0 else
                              f"Found {plural(result.emails, 'email address', 'email addresses')} and {plural(result.phones, 'phone number')} "
                              "by pattern, on this computer. Names are not detected.")
            size_note.set_text(f"{len(result.examples):,} conversations · about {result.bytes / 1048576:.1f} MiB · spread evenly across entities · "
                               f"longest is {result.longest_characters:,} characters")
            size_warning.set_text("More than the default: review takes longer, and a training run sees each conversation only if its steps are "
                                  "at least the size of the training side." if len(result.examples) > sources.DEFAULT_KEEP else "")
            size_warning.set_visible(len(result.examples) > sources.DEFAULT_KEEP)
            clear(split_bar)
            total = max(1, result.training + result.held_out)
            train_part = Gtk.Box(css_classes=["gym-split-train"], hexpand=True)
            held_part = Gtk.Box(css_classes=["gym-split-held"], hexpand=True)
            train_part.set_size_request(max(20, 260 * result.training // total), 10)
            held_part.set_size_request(max(20, 260 * result.held_out // total), 10)
            split_bar.append(train_part)
            split_bar.append(held_part)
            entities = "entity" if result.held_out_entities == 1 else "entities"
            split_note.set_text(f"Held out: {result.held_out:,} conversations from {own.table.file}, {result.held_out_entities:,} {entities}. "
                                f"Training is the other files, {result.training:,} conversations." if own is not None else
                                f"{result.training:,} training · {result.held_out:,} held out. {result.held_out_entities:,} of {result.entities:,} "
                                "entities are held out. An entity's conversations always stay on one side.")
            reason = sources.blocker(result)
            save.set_sensitive(reason is None and not state["saving"])
            save_reason.set_text(reason or "")
        run_async(work, done, failed)

    def total_converted() -> int:
        return sum(len(x.conversion.examples) for x in items if x.conversion)

    def show_presets() -> None:
        state["building"] = True
        for toggle, size in preset_buttons:
            toggle.set_active(size == state["keep"])
        state["building"] = False

    def set_exact(value: int) -> None:
        state["building"] = True
        exact.set_value(value)
        state["building"] = False

    def stage(check: bool) -> None:
        if check and token_state["lengths"] is not None and any(not any(item.conversion is x for x in token_state["of"])
                                                                  for item in items if item.conversion):
            forget_tokens()
            token_stats.set_text("The mapping changed since tokens were counted. Count them again.")
        state["checking"] = check
        layout()
        if not check:
            stop_work("check")
            return
        set_exact(min(state["keep"], max(2, total_converted())))
        show_presets()
        show_split_choice()
        recheck()

    def reset() -> None:
        forget_tokens()
        token_stats.set_text("Training stops on a conversation longer than its training length instead of cutting it short. "
                             "Count tokens to see which ones would.")
        for item in items:
            stop_converting(item)
        items.clear()
        state.update(loading=False, rereading=set(), current=None, report=None, keep=sources.DEFAULT_KEEP, own_split=False, held_item=None, held_file_name=None)
        name.set_text("")
        seed.set_text("42")
        state["building"] = True
        mask.set_active(False)
        state["building"] = False
        stop_work()
        state["mode"] = "files"
        stage(False)
        select(None)

    def reread() -> None:
        item = state["current"]
        if state["building"] or item is None or item.table.format not in ("CSV", "TSV"):
            return
        mark = DELIMITERS[min(delimiter.get_selected(), len(DELIMITERS) - 1)][1]
        first = header.get_active()
        # Reading a large file again takes a while, so a newer choice stops the older one.
        alive, stop = begin(f"reread {id(item)}")
        state["rereading"].add(item)
        update_actions()

        def work() -> SourceItem:
            # A downloaded file keeps its name and where it came from when it is read again.
            table = sources.read_delimited(item.table.path, mark, first, stop)
            return item_from(replace(table, label=item.table.label, origin=item.table.origin), first, stop)

        def done(replacement: SourceItem) -> None:
            if not alive():
                return
            state["rereading"].discard(item)
            # The file may have been removed, or the view closed, while it was being read.
            if item in items:
                stop_converting(item)
                items[items.index(item)] = replacement
                if state["held_item"] is item:
                    state["held_item"] = replacement
                if state["current"] is item:
                    select(replacement)
                else:
                    refresh_files()
                    if replacement.conversion is None:
                        reconvert(replacement)
            update_actions()

        def failed(error) -> None:
            if not alive():
                return
            state["rereading"].discard(item)
            notify(capacity.explain(error), "error")
            # The controls go back to how the file was read.
            if state["current"] is item:
                show_preview()
            update_actions()
        run_async(work, done, failed)

    # ---- Hugging Face and Kaggle. Network work runs on a thread; a newer request makes an older answer stale.
    runs: dict[str, int] = {}
    work: dict[str, threading.Event] = {}

    def begin(key: str) -> tuple[Callable[[], bool], threading.Event]:
        stop_work(key)
        run = runs[key]
        event = work[key] = threading.Event()
        return (lambda: runs.get(key) == run), event

    def stop_work(*keys: str) -> None:
        for key in keys or tuple(set(runs) | set(work)):
            runs[key] = runs.get(key, 0) + 1
            event = work.pop(key, None)
            if event is not None:
                event.set()

    def on_main_if(alive: Callable[[], bool], fn: Callable[[], None]) -> None:
        GLib.idle_add(lambda: (alive() and fn(), False)[1], priority=GLib.PRIORITY_DEFAULT)

    def set_mode(mode: str) -> None:
        if state["building"]:
            return
        state["mode"] = mode
        layout()
        target = {"hub": hub_query, "kaggle": kaggle_query}.get(mode)
        if target is not None:
            target.grab_focus()

    def grid_of(columns: list[str], captions: list[str], rows: list[list]) -> Gtk.Grid:
        grid = Gtk.Grid(column_spacing=18, row_spacing=6)
        grid.set_margin_bottom(6)
        for c, column in enumerate(columns[:8]):
            title = single_line(column, 30)
            title.add_css_class("gym-heading")
            caption = single_line(captions[c] if c < len(captions) else "", 30)
            caption.add_css_class("gym-muted")
            caption.add_css_class("gym-small")
            grid.attach(box(title, caption, spacing=0), c, 0, 1, 1)
            for r, cells in enumerate(rows):
                value = sources.text(cells[c]).replace("\r\n", " ").replace("\n", " ").replace("\r", " ") if c < len(cells) else ""
                grid.attach(single_line(value[:90] + "…" if len(value) > 90 else value, 30), c, r + 1, 1, 1)
        return grid

    def add_item(item: SourceItem, default_name: str, note: str | None) -> None:
        # Reading the same source again replaces it rather than adding it twice.
        for old in [x for x in items if x.table.origin == item.table.origin]:
            drop(old)
        items.append(item)
        if not name.get_text():
            name.set_text(default_name)
        if note:
            notify(note, "warn" if item.table.truncated else "info")
        state["mode"] = "files"
        layout()
        select(item)

    def safe_page(make: Callable[[str], str], ident: str, fallback: str) -> str:
        try:
            return make(ident)
        except datasets.DatasetError:
            return fallback

    def hub_find() -> None:
        query = hub_query.get_text().strip()
        if not query:
            hub_status.set_text("Type what the conversations are about, such as customer support.")
            return
        alive, _ = begin("hub-search")
        task = hub.TASKS[min(hub_task.get_selected(), len(hub.TASKS) - 1)][1]
        license = hub.LICENSES[min(hub_license.get_selected(), len(hub.LICENSES) - 1)][1]
        client = clients.hub
        hub_search.set_sensitive(False)
        hub_status.set_text("Searching Hugging Face…")

        def done(found) -> None:
            hub_search.set_sensitive(True)
            if alive():
                hub_show_results([x for x in found if not x.gated] if hub_open.get_active() else found)

        def failed(error) -> None:
            hub_search.set_sensitive(True)
            if alive():
                hub_status.set_text(web.problem(error, "Hugging Face"))
        run_async(lambda: client.search(query, task, license), done, failed)

    def hub_show_results(found: list) -> None:
        state["building"] = True
        clear(hub_results)
        for dataset in found:
            pills = row(spacing=6)
            if dataset.size:
                pills.append(pill(dataset.size.replace("<n<", " to ").replace("n<", "under ").replace("n>", "over ") + " rows"))
            pills.append(licence_pill(dataset.license, dataset.non_commercial))
            if dataset.gated:
                pills.append(pill("Gated", "warn"))
            for kind in dataset.formats[:2]:
                pills.append(pill(kind))
            detail = (f"{dataset.downloads:,} downloads last month" + (" · " + ", ".join(dataset.tasks[:2]) if dataset.tasks else "")
                      + (" · updated " + dataset.updated[:10] if len(dataset.updated) >= 10 else ""))
            hub_results.append(list_entry(dataset.id, detail, pills, dataset))
        state["building"] = False
        fit(hub_results_host, hub_results)
        hub_status.set_text("Nothing matched. Try fewer words or another filter." if not found else
                            f"{plural(len(found), 'dataset')}, most downloaded first. Size is the Hub's own bucket; exact rows show when you open one.")

    def hub_open_dataset(dataset) -> None:
        net["hub_review"] = None
        stop_work("hub-rows", "hub-read")
        hub_review_card.set_visible(True)
        hub_title.set_text(dataset.id)
        hub_page.set_uri(safe_page(hub.page, dataset.id, "https://huggingface.co/datasets"))
        clear(hub_facts)
        hub_facts.append(muted("Reading the dataset's details…"))
        state["building"] = True
        hub_split.set_model(Gtk.StringList.new([""]))
        state["building"] = False
        hub_preview.set_child(None)
        hub_preview_host.set_visible(False)
        hub_preview_note.set_text("")
        hub_note.set_text("")
        hub_get.set_sensitive(False)
        alive, _ = begin("hub-open")
        client = clients.hub

        def failed(error) -> None:
            if alive():
                clear(hub_facts)
                problem = Gtk.Label(label=web.problem(error, "Hugging Face"), xalign=0, wrap=True)
                problem.add_css_class("error")
                hub_facts.append(problem)
        run_async(lambda: client.review(dataset.id), lambda review: alive() and hub_show_review(dataset, review), failed)

    def hub_show_review(dataset, review: hub.HubReview, preview: hub.HubPreview | None = None, load: bool = True) -> None:
        net["hub"], net["hub_review"] = dataset, review
        clear(hub_facts)
        non_commercial = "-nc" in review.license.lower()
        hub_facts.append(row(licence_pill(review.license, non_commercial), pill("Gated" if review.gated else "Public", "warn" if review.gated else "neutral"),
                             pill("Commit " + review.revision[:7]), spacing=6))
        if non_commercial:
            hub_facts.append(muted("Non-commercial licence: an adapter trained on this data inherits that limit.", small=True))
        if not review.license:
            hub_facts.append(muted("The dataset states no licence. Read its page before you use it.", small=True))
        if review.gated:
            hub_facts.append(muted("Gated: accept the terms on the dataset's page, then add a Hugging Face read token under Models › Find models.", small=True))
        if any(not s.split.lower().startswith("train") for s in review.splits):
            hub_facts.append(muted("Import a training split. AI Gym makes its own held-out side by entity, or read the test split too "
                                 "and choose it as your own held-out file in the Split step.", small=True))
        state["building"] = True
        hub_split.set_model(Gtk.StringList.new([str(s) for s in review.splits]))
        hub_split.set_selected(0)
        state["building"] = False
        hub_get.set_sensitive(True)
        hub_show_rows(preview, load)

    def hub_chosen_split() -> hub.HubSplit | None:
        review = net["hub_review"]
        index = hub_split.get_selected()
        return review.splits[index] if review is not None and 0 <= index < len(review.splits) else None

    def hub_show_rows(given: hub.HubPreview | None = None, load: bool = True) -> None:
        review, split = net["hub_review"], hub_chosen_split()
        if state["building"] or split is None:
            return
        files = [f for f in review.files if f.config == split.config and f.split == split.split]
        hub_note.set_text(f"This split is {web.size_text(split.parquet_bytes)} in {len(files)} files. The first files, up to 256 MB, are downloaded."
                          if split.parquet_bytes > hub.MAX_DOWNLOAD_BYTES and len(files) > 1 else
                          f"{web.size_text(split.parquet_bytes)} over HTTPS from huggingface.co, at commit {review.parquet_revision[:7]}")
        hub_preview.set_child(None)
        hub_preview_note.set_text("Loading the first rows…")
        alive, _ = begin("hub-rows")
        client = clients.hub

        def done(preview: hub.HubPreview) -> None:
            if not alive():
                return
            shown = preview.rows[:6]
            hub_preview.set_child(grid_of(preview.columns, preview.types, shown))
            hub_preview_host.set_visible(True)
            more = f" and 8 of {len(preview.columns)} columns" if len(preview.columns) > 8 else ""
            hub_preview_note.set_text(f"First {len(shown)} rows{more}, served by the Hub's dataset viewer. Nothing has been downloaded.")

        def failed(error) -> None:
            if alive():
                hub_preview_note.set_text(web.problem(error, "Hugging Face"))
        # Rows already fetched (by an Autopilot review) are shown as they are rather than asked for again.
        if given is not None:
            done(given)
            return
        if not load:
            hub_preview_note.set_text("The dataset viewer had no preview of these rows.")
            return
        run_async(lambda: client.first_rows(review.id, split.config, split.split), done, failed)

    def hub_read() -> None:
        review, split = net["hub_review"], hub_chosen_split()
        if split is None:
            return
        alive, event = begin("hub-read")
        client = clients.hub
        hub_get.set_sensitive(False)
        hub_progress.set_fraction(0)
        hub_progress.set_show_text(True)
        hub_progress.set_text("Starting…")
        hub_progress.set_visible(True)
        hub_stop.set_visible(True)
        hub_note.set_text("")

        def progress(done: int, total: int) -> None:
            def show() -> None:
                hub_progress.set_fraction(done / total if total else 0)
                hub_progress.set_text(f"{web.size_text(done)} of {web.size_text(total)}")
            on_main_if(alive, show)

        def finish() -> None:
            hub_progress.set_visible(False)
            hub_stop.set_visible(False)
            hub_get.set_sensitive(net["hub_review"] is not None)

        def work():
            download = client.download(review, split, root, progress, event)
            on_main_if(alive, lambda: (hub_progress.set_text("Reading the rows…"), hub_note.set_text("Reading the rows…")))
            table = sources.read_parts(download.paths, hub.label(review, split), hub.origin(review, split), event)
            return download, item_from(table, cancel=event)

        def done(result) -> None:
            if not alive():
                return
            finish()
            download, item = result
            hub_note.set_text("")
            took = f"the first {download.files} of {download.files_available} files" if download.files < download.files_available else "its files"
            add_item(item, review.id.split("/")[-1],
                     f"{review.id} is large. AI Gym took {took} and read {len(item.table.rows):,} rows."
                     if download.files < download.files_available or item.table.truncated else None)

        def failed(error) -> None:
            if alive():
                finish()
                hub_note.set_text("Download stopped." if isinstance(error, web.Cancelled) else web.problem(error, "Hugging Face"))
        root = store.root()
        run_async(work, done, failed)

    def kaggle_find() -> None:
        query = kaggle_query.get_text().strip()
        if not query:
            kaggle_status.set_text("Type what the conversations are about, such as customer support.")
            return
        alive, _ = begin("kaggle-search")
        client = clients.kaggle
        kaggle_search.set_sensitive(False)
        kaggle_status.set_text("Searching Kaggle…")

        def done(found) -> None:
            kaggle_search.set_sensitive(True)
            if alive():
                kaggle_show_results(found)

        def failed(error) -> None:
            kaggle_search.set_sensitive(True)
            if alive():
                kaggle_status.set_text(web.problem(error, "Kaggle"))
        run_async(lambda: client.search(query), done, failed)

    def kaggle_show_results(found: list) -> None:
        state["building"] = True
        clear(kaggle_results)
        for dataset in found:
            pills = row(pill(web.size_text(dataset.bytes)), licence_pill(dataset.license, dataset.non_commercial), spacing=6)
            detail = f"{dataset.ref} · {dataset.downloads:,} downloads · usability {dataset.usability * 10:.1f} of 10"
            kaggle_results.append(list_entry(dataset.title or dataset.ref, detail, pills, dataset))
        state["building"] = False
        fit(kaggle_results_host, kaggle_results)
        kaggle_status.set_text("Nothing matched. Try fewer words." if not found else f"{plural(len(found), 'dataset')} from Kaggle's first page of results.")

    def kaggle_open(chosen) -> None:
        net["kaggle"], net["kaggle_files"] = None, []
        stop_work("kaggle-get")
        kaggle_detail.set_visible(True)
        kaggle_title.set_text(chosen.title or chosen.ref)
        kaggle_page.set_uri(safe_page(kaggle.page, chosen.ref, "https://www.kaggle.com/datasets"))
        clear(kaggle_facts)
        kaggle_facts.append(muted("Reading the dataset's files…"))
        state["building"] = True
        clear(kaggle_files)
        state["building"] = False
        kaggle_files_host.set_visible(False)
        kaggle_get.set_sensitive(False)
        kaggle_note.set_text("")
        alive, _ = begin("kaggle-open")
        client = clients.kaggle

        def done(found) -> None:
            if alive():
                kaggle_show_files(*found)

        def failed(error) -> None:
            if alive():
                clear(kaggle_facts)
                problem = Gtk.Label(label=web.problem(error, "Kaggle"), xalign=0, wrap=True)
                problem.add_css_class("error")
                kaggle_facts.append(problem)
        run_async(lambda: (client.view(chosen.ref), client.files(chosen.ref)), done, failed)

    def kaggle_show_files(dataset, listed: list) -> None:
        net["kaggle"], net["kaggle_files"] = dataset, listed
        clear(kaggle_facts)
        kaggle_facts.append(muted(dataset.ref + (" · " + dataset.subtitle if dataset.subtitle else ""), small=True))
        kaggle_facts.append(row(licence_pill(dataset.license, dataset.non_commercial), pill(f"Version {dataset.version}"),
                                pill(f"Usability {dataset.usability * 10:.1f} of 10"), spacing=6))
        if dataset.non_commercial:
            kaggle_facts.append(muted("Non-commercial licence: an adapter trained on this data inherits that limit.", small=True))
        state["building"] = True
        entries = []
        for file in listed:
            entry = list_entry(file.name, web.size_text(file.bytes) + ("" if file.readable else " · this file type cannot be imported here"),
                               None, file, chars=80, enabled=file.readable)
            kaggle_files.append(entry)
            entries.append(entry)
        state["building"] = False
        fit(kaggle_files_host, kaggle_files)
        # Start on the smallest readable file: it is the cheapest way to see the columns.
        readable = sorted((e for e in entries if e.item.readable), key=lambda e: e.item.bytes)
        if readable:
            kaggle_files.select_row(readable[0])
        else:
            kaggle_note.set_text("None of this dataset's files is JSONL, JSON, CSV, TSV or Parquet.")
        kaggle_get.set_sensitive(bool(readable))

    def kaggle_download() -> None:
        dataset, entry = net["kaggle"], kaggle_files.get_selected_row()
        if dataset is None or entry is None or not entry.item.readable:
            return
        file = entry.item
        alive, event = begin("kaggle-get")
        client = clients.kaggle
        root = store.root()
        kaggle_get.set_sensitive(False)
        kaggle_progress.set_fraction(0)
        kaggle_progress.set_show_text(True)
        kaggle_progress.set_text("Starting…")
        kaggle_progress.set_visible(True)
        kaggle_stop.set_visible(True)
        kaggle_note.set_text("")

        def progress(done: int, total: int) -> None:
            def show() -> None:
                kaggle_progress.set_fraction(done / total if total else 0)
                kaggle_progress.set_text(f"{web.size_text(done)} of {web.size_text(total)}")
            on_main_if(alive, show)

        def finish() -> None:
            kaggle_progress.set_visible(False)
            kaggle_stop.set_visible(False)
            kaggle_get.set_sensitive(kaggle_files.get_selected_row() is not None)

        def done(item: SourceItem) -> None:
            if not alive():
                return
            finish()
            add_item(item, dataset.ref.split("/")[-1],
                     f"{file.name} is large. AI Gym read its first {len(item.table.rows):,} rows." if item.table.truncated else None)

        def failed(error) -> None:
            if alive():
                finish()
                kaggle_note.set_text("Download stopped." if isinstance(error, web.Cancelled) else web.problem(error, "Kaggle"))
        run_async(lambda: item_from(kaggle.read(client.download(dataset, file, root, progress, event), dataset, file, event), cancel=event), done, failed)

    def pick_files() -> None:
        dialog = Gtk.FileDialog(title="Add files to this dataset")
        filters = Gio.ListStore.new(Gtk.FileFilter)
        known_files = Gtk.FileFilter(name="JSONL, JSON, CSV, TSV or Parquet files")
        for pattern in FILE_PATTERNS:
            known_files.add_pattern(pattern)
        filters.append(known_files)
        dialog.set_filters(filters)

        def picked(d, result) -> None:
            try:
                chosen = d.open_multiple_finish(result)
            except GLib.Error:
                return
            paths = [chosen.get_item(i).get_path() for i in range(chosen.get_n_items())]
            open_paths([p for p in paths if p])
        dialog.open_multiple(window, None, picked)

    def do_save() -> None:
        result = state["report"]
        if result is None or state["saving"]:
            return
        chosen = options()
        bundle = [(x.table, x.mapping, x.conversion) for x in items]
        title = name.get_text()
        state["saving"] = True
        check_stage.set_sensitive(False)
        save_reason.set_text("Saving…")
        alive, _ = begin("save")

        def settle() -> None:
            state["saving"] = False
            check_stage.set_sensitive(True)

        def done(dataset: datasets.Dataset) -> None:
            settle()
            # The view may have been reset, and even be adding something else, while the dataset was saved.
            if alive():
                reset()
            saved(dataset)

        def failed(error) -> None:
            settle()
            save.set_sensitive(sources.blocker(result) is None)
            save_reason.set_text(capacity.explain(error))
        held_name, long_left_out = state["held_file_name"], token_state["left_out"]
        run_async(lambda: sources.save(store.root(), title, bundle, chosen, result, held_name, long_left_out), done, failed)

    def file_selected(_box, entry) -> None:
        if not state["building"] and entry is not None and entry.item is not state["current"]:
            select(entry.item, from_list=True)

    def drop(item: SourceItem) -> None:
        """Takes a file off the list, with whatever is still being done for it."""
        stop_converting(item)
        stop_work(f"reread {id(item)}")
        state["rereading"].discard(item)
        items.remove(item)

    def remove_current() -> None:
        current = state["current"]
        if current is not None:
            drop(current)
            select(items[0] if items else None)

    def shape_clicked(key: str) -> None:
        current = state["current"]
        if state["building"] or current is None:
            return
        # Changing the shape starts from what detection would suggest for it, keeping the choices that still apply.
        guess = sources.detect(current.table, current.columns)[0]
        change(lambda m: replace(guess if guess.shape == key else m, shape=key, entity_column=m.entity_column, system_prompt=m.system_prompt),
               rebuild=True)

    def entity_changed(*_args) -> None:
        current = state["current"]
        if state["building"] or current is None:
            return
        index = entity.get_selected()
        chosen = current.table.columns[index - 1] if 0 < index <= len(current.table.columns) else None
        change(lambda m: replace(m, entity_column=chosen), rebuild=True)

    def system_changed(*_args) -> None:
        current = state["current"]
        if state["building"] or current is None:
            return
        text = system.get_text()
        later("system", lambda: state["current"] is current and change(lambda m: replace(m, system_prompt=text)))

    def exact_changed(*_args) -> None:
        if state["building"] or not state["checking"]:
            return
        value = max(2, min(int(exact.get_value()), datasets.MAX_EXAMPLES))
        if value == state["keep"]:
            return
        state["keep"] = value
        show_presets()
        recheck()

    def preset_clicked(size: int) -> None:
        if state["building"]:
            return
        state["keep"] = size
        set_exact(min(size, max(2, total_converted())))
        show_presets()
        recheck()

    def mask_changed(*_args) -> None:
        mask_state.set_text("Replace with [EMAIL] and [PHONE]" if mask.get_active() else "Keep as written")
        if not state["building"] and state["checking"]:
            recheck()

    files.connect("row-selected", file_selected)
    add_files.connect("clicked", lambda *_: pick_files())
    choose_files.connect("clicked", lambda *_: pick_files())
    remove_file.connect("clicked", lambda *_: remove_current())
    for (key, _, _), tile in zip(sources.SHAPES, shape_tiles):
        tile.connect("clicked", lambda _w, key=key: shape_clicked(key))
    entity.connect("notify::selected", entity_changed)
    system.connect("changed", system_changed)
    join.connect("toggled", lambda w: change(lambda m: replace(m, join_turns=w.get_active())))
    trim.connect("toggled", lambda w: change(lambda m: replace(m, trim_trailing=w.get_active())))
    split.connect("toggled", lambda w: change(lambda m: replace(m, split_long=w.get_active())))
    delimiter.connect("notify::selected", lambda *_: reread())
    header.connect("toggled", lambda *_: reread())
    previous.connect("clicked", lambda *_: (state.update(position=state["position"] - 1), show_example()))
    following.connect("clicked", lambda *_: (state.update(position=state["position"] + 1), show_example()))
    to_check.connect("clicked", lambda *_: stage(True))
    back.connect("clicked", lambda *_: stage(False))
    cancel.connect("clicked", lambda *_: (reset(), closed()))
    mask.connect("notify::active", mask_changed)
    seed.connect("activate", lambda *_: state["checking"] and recheck())
    seed_focus = Gtk.EventControllerFocus()
    seed_focus.connect("leave", lambda *_: state["checking"] and recheck())
    seed.add_controller(seed_focus)
    exact.connect("value-changed", exact_changed)
    for toggle, size in preset_buttons:
        toggle.connect("clicked", lambda _w, size=size: preset_clicked(size))
    save.connect("clicked", lambda *_: do_save())
    count_tokens.connect("clicked", lambda *_: count_clicked())
    token_length.connect("notify::selected", lambda *_: (show_tokens(), state["checking"] and token_state["lengths"] is not None and recheck()))
    leave_long.connect("toggled", lambda *_: state["checking"] and recheck())

    def split_clicked(own: bool) -> None:
        if state["building"]:
            return
        state["own_split"] = own
        show_split_choice()
        recheck()

    def held_file_changed(*_args) -> None:
        index = held_file.get_selected()
        if state["building"] or not 0 <= index < len(items):
            return
        state["held_item"] = items[index]
        recheck()
    split_entity.connect("clicked", lambda *_: split_clicked(False))
    split_own.connect("clicked", lambda *_: split_clicked(True))
    held_file.connect("notify::selected", held_file_changed)
    from_files.connect("clicked", lambda *_: set_mode("files"))
    from_hub.connect("clicked", lambda *_: set_mode("hub"))
    from_kaggle.connect("clicked", lambda *_: set_mode("kaggle"))
    hub_search.connect("clicked", lambda *_: hub_find())
    hub_query.connect("activate", lambda *_: hub_find())
    hub_results.connect("row-selected", lambda _b, entry: entry is not None and not state["building"] and hub_open_dataset(entry.item))
    hub_split.connect("notify::selected", lambda *_: hub_show_rows())
    hub_get.connect("clicked", lambda *_: hub_read())
    hub_stop.connect("clicked", lambda *_: work.get("hub-read") and work["hub-read"].set())
    kaggle_search.connect("clicked", lambda *_: kaggle_find())
    kaggle_query.connect("activate", lambda *_: kaggle_find())
    kaggle_results.connect("row-selected", lambda _b, entry: entry is not None and not state["building"] and kaggle_open(entry.item))
    kaggle_files.connect("row-selected", lambda _b, entry: kaggle_get.set_sensitive(
        net["kaggle"] is not None and entry is not None and entry.item.readable and not kaggle_progress.get_visible()))
    kaggle_get.connect("clicked", lambda *_: kaggle_download())
    kaggle_stop.connect("clicked", lambda *_: work.get("kaggle-get") and work["kaggle-get"].set())

    def show_autopilot(shown) -> None:
        """Autopilot: show on these screens what an approved Agent lab step just did, as if it had been typed and clicked here."""
        stop_work("hub-search", "hub-open", "hub-rows", "hub-read", "kaggle-search", "kaggle-open", "kaggle-get")
        state["checking"] = False
        state["mode"] = "hub"
        layout()
        if isinstance(shown, autopilot.Search):
            hub_review_card.set_visible(False)
            net["hub_review"] = None
            state["building"] = True
            clear(hub_results)
            state["building"] = False
            fit(hub_results_host, hub_results)
            hub_status.set_text("Autopilot is searching…")
            hub_query.set_text("")
            typed = {"count": 0}
            alive, _ = begin("hub-search")

            def type_one() -> bool:
                if not alive():
                    return False
                typed["count"] += 1
                hub_query.set_text(shown.query[:typed["count"]])
                if typed["count"] < len(shown.query):
                    return True
                hub_show_results(shown.results)
                return False
            if shown.query:
                GLib.timeout_add(35, type_one)
            else:
                hub_show_results(shown.results)
        elif isinstance(shown, autopilot.Review):
            stop_work("hub-search")
            hub_query.set_text(shown.dataset.id)
            state["building"] = True
            index = 0
            while (entry := hub_results.get_row_at_index(index)) is not None:
                if getattr(entry.item, "id", None) == shown.dataset.id:
                    hub_results.select_row(entry)
                index += 1
            state["building"] = False
            hub_review_card.set_visible(True)
            hub_title.set_text(shown.dataset.id)
            hub_page.set_uri(safe_page(hub.page, shown.dataset.id, "https://huggingface.co/datasets"))
            hub_note.set_text("")
            hub_show_review(shown.dataset, shown.review, shown.preview, load=False)

    def use_clients(hub_client=None, kaggle_client=None) -> None:
        """Swap the network clients, for screenshots with canned answers."""
        clients.hub = hub_client or clients.hub
        clients.kaggle = kaggle_client or clients.kaggle

    def show_source(mode: str, query: str = "") -> None:
        """Opens a source screen and, given words, searches them, then opens the first result (used for screenshots)."""
        set_mode(mode)
        entry = {"hub": hub_query, "kaggle": kaggle_query}.get(mode)
        if entry is None or not query:
            return
        entry.set_text(query)
        listing = hub_results if mode == "hub" else kaggle_results
        (hub_find if mode == "hub" else kaggle_find)()

        tries = {"left": 50}

        def first() -> bool:
            if listing.get_row_at_index(0) is None:
                tries["left"] -= 1
                return tries["left"] > 0
            listing.select_row(listing.get_row_at_index(0))
            return False
        GLib.timeout_add(100, first)

    layout()
    select(None)
    return SimpleNamespace(view=view, open=open_paths, reset=reset, drop_highlight=drop_highlight, drop_zone=drop_zone, check=lambda: stage(True), map_card=map_card,
                           result_card=result_card, size_card=size_card, busy=lambda: state["loading"],
                           source=show_source, use_clients=use_clients, hub_review_card=hub_review_card, kaggle_detail=kaggle_detail,
                           items=items, state=state, files=files, map_tiles=shape_tiles, delimiter=delimiter, header=header, remove_current=remove_current, save=save, save_reason=save_reason,
                           to_check=to_check, name=name, split_card=split_card, choose_own_split=lambda: split_clicked(True), token_card=token_card,
                           count_tokens=count_clicked, show_token_counts=show_token_counts,
                           autopilot=show_autopilot, hub_results=hub_results_host)
