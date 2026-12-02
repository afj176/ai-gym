"""The main window: Scope and "AI Gym" in the header with the search and the running model, page navigation on the
left, status at the bottom. Mirrors MainWindow.cs and MainWindow.Chrome.cs: Ctrl+K search, Esc stops the active
operation at its next safe point, one lab operation at a time, Ctrl+Tab between views, the window placement saved in
appearance.json and closing that first stops active work.
"""
from __future__ import annotations

import signal
from typing import Callable

from gi.repository import Adw, Gdk, GLib, Gtk

from .. import VERSION, brand, children
from . import common
from .common import box, row

PAGES = (
    ("Home", "go-home-symbolic"),
    ("Datasets", "folder-documents-symbolic"),
    ("Training lab", "view-list-bullet-symbolic"),
    ("Compare models", "view-dual-symbolic"),
    ("Agent lab", "system-run-symbolic"),
    ("Models & connections", "network-server-symbolic"),
)

READY = "Ready · local AI workspace"
WORKING = "Working · press Esc to stop at the next safe point"
BUSY_LAB = "Finish or cancel the current lab operation first."
STOPPING = "Stopping active work. Close again when it finishes."
SEARCH = "Search pages, models and datasets"
# Models sub-views as the title bar search names them, with the Models page's view names.
MODEL_VIEWS = (("Model library", "library"), ("Running models", "running"), ("Runtime setup", "setup"),
               ("Find models on Hugging Face", "discover"), ("Model downloads", "downloads"))
# Esc in a text or choice field means "leave this field", not "stop the running work".
FIELD_TYPES = (Gtk.Editable, Gtk.TextView, Gtk.DropDown, Gtk.ComboBox)


class MainWindow(Adw.ApplicationWindow):
    def __init__(self, app: Adw.Application, theme: common.Theme) -> None:
        super().__init__(application=app, title="AI Gym", default_width=1320, default_height=860)
        self.theme = theme
        self.set_icon_name("site.ai_gym.AiGym")
        self.pages: dict[str, Gtk.Widget] = {}
        self.refreshers: dict[str, Callable[[], None]] = {}
        self.demo: dict[str, Callable[[], None]] = {}
        # Title bar search: pages register what they can open, e.g. search_sources["models"] = lambda: [(label, open), …].
        self.search_sources: dict[str, Callable[[], list[tuple[str, Callable[[], None]]]]] = {}
        self.search_commands: dict[str, Callable[[], None]] = {}
        # Active operations by kind: "lab" (one at a time across pages, like GymRun) and others (e.g. "models").
        self.operations: dict[str, Callable[[], None]] = {}
        self.operation_listeners: list[Callable[[], None]] = []
        # Work that is not a lab operation but must stop before the window closes: (is busy, cancel, Esc stops it too).
        self.busy_checks: list[tuple[Callable[[], bool], Callable[[], None] | None, bool]] = []
        self._downloads_closed = False
        self._downloads_closing = False
        self._running_key: str | None = None
        # The download tray (Models → Downloads) sits beside the status text on every page, as on Windows.
        self.tray = row()
        self.stack = Gtk.Stack(transition_type=Gtk.StackTransitionType.CROSSFADE, hexpand=True, vexpand=True)

        self.status = Gtk.Label(label=READY, xalign=0, hexpand=True, ellipsize=3)
        self.status.update_property([Gtk.AccessibleProperty.LABEL], ["Status"])

        from . import appearance_page, compare_page, datasets_page, home_page, lab_page, models_page, training_page
        self.services = Services()
        builders = {
            "Home": home_page.build, "Datasets": datasets_page.build, "Training lab": training_page.build,
            "Compare models": compare_page.build, "Agent lab": lab_page.build, "Models & connections": models_page.build,
            "Appearance": appearance_page.build,
        }
        for name, build in builders.items():
            widget, refresh = build(self)
            self.pages[name] = widget
            self.refreshers[name] = refresh
            self.stack.add_named(widget, name)

        self.nav = Gtk.ListBox(selection_mode=Gtk.SelectionMode.SINGLE)
        self.nav.add_css_class("navigation-sidebar")
        self.nav.add_css_class("gym-sidebar")
        for name, icon in PAGES:
            self.nav.append(self._nav_row(name, icon))
        self.nav.connect("row-selected", self._selected)

        modes = row(spacing=4)
        modes.set_halign(Gtk.Align.CENTER)
        self.mode_buttons: dict[str, Gtk.ToggleButton] = {}
        group = None
        for theme_name, icon, tip in (("Default", "computer-symbolic", "Follow the system"), ("Light", "weather-clear-symbolic", "Light"), ("Dark", "weather-clear-night-symbolic", "Dark")):
            toggle = Gtk.ToggleButton(icon_name=icon, tooltip_text=tip)
            if group:
                toggle.set_group(group)
            group = group or toggle
            toggle.set_active(theme.preferences.theme == theme_name)
            toggle.connect("toggled", lambda t, n=theme_name: t.get_active() and n != self.theme.preferences.theme and self.change_appearance(theme=n))
            self.mode_buttons[theme_name] = toggle
            modes.append(toggle)
        appearance = Gtk.Button(child=row(Gtk.Image(icon_name="applications-graphics-symbolic"), Gtk.Label(label="Appearance")))
        appearance.add_css_class("flat")
        appearance.connect("clicked", lambda *_: self.navigate("Appearance"))
        sidebar = box(self.nav, common.spacer(), modes, appearance, spacing=8)
        self.nav.set_vexpand(True)
        sidebar.add_css_class("gym-sidebar")
        sidebar.set_size_request(232, -1)
        for side in ("top", "bottom"):
            getattr(sidebar, f"set_margin_{side}")(8)

        badge = Gtk.Image.new_from_file(str(brand.icon_path()))
        badge.set_pixel_size(24)
        title = Gtk.Label(label="AI Gym")
        title.add_css_class("gym-heading")
        header = Adw.HeaderBar(title_widget=self._build_search())
        header.pack_start(row(badge, title))
        self.running = Gtk.Label(visible=False, ellipsize=3, max_width_chars=34)
        self.running.add_css_class("gym-pill")
        self.running.add_css_class("gym-pill-accent")
        header.pack_end(self.running)

        dot = Gtk.Label(label="●")
        dot.add_css_class("gym-dot")
        self.busy = Gtk.Spinner(visible=False)
        self.busy.update_property([Gtk.AccessibleProperty.LABEL], ["Working"])
        self.idle_dot = dot
        status_bar = row(dot, self.busy, self.status, self.tray, Gtk.Label(label=f"AI Gym {VERSION}"))
        status_bar.add_css_class("gym-status")

        split = Gtk.Paned(start_child=sidebar, end_child=self.stack, shrink_start_child=False, resize_start_child=False, position=232)
        content = box(split, status_bar, spacing=0)
        split.set_vexpand(True)
        view = Adw.ToolbarView(content=content)
        view.add_top_bar(header)
        view.add_css_class("gym-shell")
        self.set_content(view)
        self.nav.select_row(self.nav.get_row_at_index(0))

        self._restore_placement()
        self._keyboard()
        self.connect("close-request", self._closing)
        theme.listeners.append(self._theme_changed)
        if not theme.preferences.readable:
            self.set_status("Appearance could not be read: " + theme.preferences.error)
        # The running model is live state, so it is re-read on a short timer instead of hooking every page that starts or stops one.
        self._update_running()
        GLib.timeout_add_seconds(2, self._update_running)
        # Saved datasets load at start, so the search lists them before Datasets is opened.
        GLib.idle_add(lambda: (self.refreshers["Datasets"](), False)[1])
        # A signal to quit still stops the children, as closing the window does.
        for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
            GLib.unix_signal_add(GLib.PRIORITY_DEFAULT, number, self._signalled)

    # ── navigation ──────────────────────────────────────────────────────────────────────────────────

    def _nav_row(self, name: str, icon: str) -> Gtk.ListBoxRow:
        item = Gtk.ListBoxRow()
        item.name = name
        item.set_child(row(Gtk.Image(icon_name=icon), Gtk.Label(label=name, xalign=0)))
        return item

    def _selected(self, _box: Gtk.ListBox, item: Gtk.ListBoxRow | None) -> None:
        if item is not None:
            self._show(item.name)

    def _show(self, name: str) -> None:
        self.stack.set_visible_child_name(name)
        self.refreshers[name]()

    def navigate(self, name: str) -> None:
        for index, (page_name, _) in enumerate(PAGES):
            if page_name == name:
                self.nav.select_row(self.nav.get_row_at_index(index))
                return
        self.nav.unselect_all()
        self._show(name)

    def set_status(self, text: str) -> None:
        self.status.set_text(text or (WORKING if "lab" in self.operations else READY))

    # ── operations: one lab operation at a time, Esc stops it, closing waits for it ────────────────

    def begin_operation(self, cancel: Callable[[], None], notify: Callable[[str, str], None] | None = None, kind: str = "lab") -> bool:
        """Claims the window for one operation; `cancel` asks it to stop at its next safe point (Esc, or closing).

        A second lab operation is refused with "Finish or cancel the current lab operation first.", shown through
        `notify(text, tone)` (a Notice's show) or the status bar. Call end_operation(kind) when the work is over.
        """
        if kind in self.operations:
            if notify is not None:
                notify(BUSY_LAB, "warn")
            else:
                self.set_status(BUSY_LAB)
            return False
        self.operations[kind] = cancel
        self._operations_changed()
        return True

    def end_operation(self, kind: str = "lab") -> None:
        if self.operations.pop(kind, None) is not None:
            self._operations_changed()

    def run_operation(self, work: Callable[[], object], done: Callable[[object], None] | None = None,
                      failed: Callable[[Exception], None] | None = None, kind: str = "lab"):
        """common.run_async for work begun with begin_operation: the operation ends before done or failed runs."""
        def finished(result) -> None:
            self.end_operation(kind)
            if done:
                done(result)

        def broke(error) -> None:
            self.end_operation(kind)
            if failed:
                failed(error)
        return common.run_async(work, finished, broke)

    @property
    def lab_busy(self) -> bool:
        return "lab" in self.operations

    def register_busy(self, check: Callable[[], bool], cancel: Callable[[], None] | None = None, escape: bool = False) -> None:
        """Work closing must wait for (a model request, a scan). With escape=True, Esc stops it too (aiOperation on Windows)."""
        self.busy_checks.append((check, cancel, escape))

    def _operations_changed(self) -> None:
        # A lab operation swaps the idle dot for a spinner; the text is still set by whoever owns the work.
        active = "lab" in self.operations
        self.busy.set_visible(active)
        self.busy.set_spinning(active)
        self.idle_dot.set_visible(not active)
        if active:
            self.status.set_text(WORKING)
        elif self.status.get_text() in (WORKING, BUSY_LAB) or not self.operations:
            self.status.set_text(READY)
        for listener in self.operation_listeners:
            listener()

    def stop_operations(self) -> bool:
        """Esc: asks every active operation, and model requests, to stop at the next safe point. True when there was one."""
        cancels = list(self.operations.values()) + [cancel for check, cancel, escape in self.busy_checks if escape and cancel and _safely(check)]
        for cancel in cancels:
            try:
                cancel()
            except Exception:  # noqa: BLE001 - stopping is best effort; the owner reports the outcome
                pass
        return bool(cancels)

    # ── keyboard: Ctrl+K, Esc, Ctrl+Tab ────────────────────────────────────────────────────────────

    def _keyboard(self) -> None:
        shortcuts = Gtk.ShortcutController(scope=Gtk.ShortcutScope.GLOBAL)
        shortcuts.add_shortcut(Gtk.Shortcut(trigger=Gtk.ShortcutTrigger.parse_string("<Control>k"),
                                            action=Gtk.CallbackAction.new(lambda *_: (self.focus_search(), True)[1])))
        self.add_controller(shortcuts)
        # Capture phase: Ctrl+Tab would otherwise move focus out of the current widget first.
        keys = Gtk.EventControllerKey(propagation_phase=Gtk.PropagationPhase.CAPTURE)
        keys.connect("key-pressed", self._key_pressed)
        self.add_controller(keys)
        escape = Gtk.EventControllerKey()
        escape.connect("key-pressed", self._escape_pressed)
        self.add_controller(escape)

    def _key_pressed(self, _controller, keyval: int, _code: int, modifiers: Gdk.ModifierType) -> bool:
        if keyval in (Gdk.KEY_Tab, Gdk.KEY_ISO_Left_Tab, Gdk.KEY_KP_Tab) and modifiers & Gdk.ModifierType.CONTROL_MASK:
            return self.cycle_view(bool(modifiers & Gdk.ModifierType.SHIFT_MASK) or keyval == Gdk.KEY_ISO_Left_Tab)
        return False

    def _escape_pressed(self, _controller, keyval: int, _code: int, modifiers: Gdk.ModifierType) -> bool:
        if keyval != Gdk.KEY_Escape or modifiers & (Gdk.ModifierType.CONTROL_MASK | Gdk.ModifierType.SHIFT_MASK | Gdk.ModifierType.ALT_MASK):
            return False
        if self._in_field(self.get_focus()):
            return False
        return self.stop_operations()

    @staticmethod
    def _in_field(widget: Gtk.Widget | None) -> bool:
        while widget is not None:
            if isinstance(widget, FIELD_TYPES):
                return True
            widget = widget.get_parent()
        return False

    def view_switchers(self) -> list[Gtk.StackSwitcher]:
        """The view switchers shown on the current page, outermost first."""
        found: list[Gtk.StackSwitcher] = []

        def walk(widget: Gtk.Widget) -> None:
            if not widget.get_visible() or not widget.get_child_visible():
                return
            if isinstance(widget, Gtk.StackSwitcher) and widget.get_stack() is not None:
                found.append(widget)
            child = widget.get_first_child()
            while child is not None:
                walk(child)
                child = child.get_next_sibling()
        page = self.stack.get_visible_child()
        if page is not None:
            walk(page)
        return found

    def cycle_view(self, reverse: bool = False) -> bool:
        """Ctrl+Tab / Ctrl+Shift+Tab: the next or previous view of the switcher holding focus, else of the innermost
        view whose content holds focus, else of the page's first switcher. Focus moves to the chosen view's button."""
        switchers = self.view_switchers()
        if not switchers:
            return False
        focus = self.get_focus()
        target = next((s for s in switchers if focus is not None and focus.is_ancestor(s)), None)
        if target is None:
            holding = [s for s in switchers if focus is not None and focus.is_ancestor(s.get_stack())]
            target = holding[-1] if holding else switchers[0]
        stack = target.get_stack()
        pages = [p for p in _stack_pages(stack) if p.get_visible()]
        if len(pages) < 2:
            return False
        current = next((i for i, p in enumerate(pages) if p.get_child() is stack.get_visible_child()), 0)
        chosen = pages[(current + (len(pages) - 1 if reverse else 1)) % len(pages)]
        stack.set_visible_child(chosen.get_child())
        child = target.get_first_child()
        while child is not None:
            if isinstance(child, Gtk.ToggleButton) and child.get_active():
                child.grab_focus()
                break
            child = child.get_next_sibling()
        return True

    # ── title bar search (Ctrl+K) ───────────────────────────────────────────────────────────────────

    def _build_search(self) -> Gtk.Widget:
        self.search = Gtk.SearchEntry(placeholder_text=SEARCH, hexpand=True, width_request=260)
        self.search.set_tooltip_text(SEARCH + " (Ctrl+K)")
        self.search.update_property([Gtk.AccessibleProperty.LABEL], [SEARCH])
        self.search.set_key_capture_widget(None)
        self.search_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.SINGLE)
        self.search_list.add_css_class("navigation-sidebar")
        self.search_list.connect("row-activated", lambda _l, item: self._search_open(item.key))
        scroller = Gtk.ScrolledWindow(child=self.search_list, hscrollbar_policy=Gtk.PolicyType.NEVER, propagate_natural_height=True, max_content_height=420)
        scroller.set_size_request(420, -1)
        self.search_popover = Gtk.Popover(child=scroller, autohide=False, has_arrow=False, position=Gtk.PositionType.BOTTOM)
        self.search_popover.set_parent(self.search)
        self.search_popover.set_can_focus(False)
        self.search.connect("search-changed", lambda *_: self._search_filter())
        self.search.connect("activate", lambda *_: self._search_submit())
        self.search.connect("stop-search", lambda *_: self.close_search())
        focus = Gtk.EventControllerFocus()
        focus.connect("enter", lambda *_: self._search_opened())
        focus.connect("leave", lambda *_: GLib.idle_add(self._search_left))
        self.search.add_controller(focus)
        keys = Gtk.EventControllerKey()
        keys.connect("key-pressed", self._search_key)
        self.search.add_controller(keys)
        list_keys = Gtk.EventControllerKey()
        list_keys.connect("key-pressed", lambda _c, keyval, *_: keyval == Gdk.KEY_Escape and (self.close_search(), True)[1])
        self.search_list.add_controller(list_keys)
        clamp = Adw.Clamp(maximum_size=520, child=self.search)
        return clamp

    def focus_search(self) -> None:
        self.search.grab_focus()

    def search_items(self) -> dict[str, Callable[[], None]]:
        """Every page and view, then the scanned models and saved connections, then the saved datasets."""
        commands: dict[str, Callable[[], None]] = {}

        def add(label: str, open_: Callable[[], None]) -> None:
            key, n = label, 2
            while key.lower() in (k.lower() for k in commands):
                key, n = f"{label} ({n})", n + 1
            commands[key] = open_
        for label, page in (("Home", "Home"), ("Datasets", "Datasets"), ("Training lab", "Training lab"), ("Compare models", "Compare models"),
                            ("Agent lab", "Agent lab"), ("Appearance", "Appearance")):
            add(label, lambda p=page: self.navigate(p))
        for label, view in MODEL_VIEWS:
            add("Models · " + label, lambda v=view: self.open_models_view(v))
        add("Connections", self.show_connections)
        for source in ("models", "datasets"):
            try:
                for label, open_ in (self.search_sources.get(source, lambda: [])() or []):
                    add(label, open_)
            except Exception:  # noqa: BLE001 - a page that cannot list its items leaves the rest searchable
                pass
        return commands

    def open_models_view(self, view: str) -> None:
        self.navigate("Models & connections")
        self.select_models_view(view)

    def select_models_view(self, view: str) -> None:
        """Shows a Models sub-view; the Models page replaces this with its own (which also refreshes the view)."""
        outer = _stack_with(self.pages["Models & connections"], "connections")
        inner = _stack_with(self.pages["Models & connections"], view)
        if outer is not None:
            outer.set_visible_child_name("models")
        if inner is not None:
            inner.set_visible_child_name(view)

    def show_connections(self) -> None:
        self.navigate("Models & connections")
        outer = _stack_with(self.pages["Models & connections"], "connections")
        if outer is not None:
            outer.set_visible_child_name("connections")

    def search_matches(self, text: str) -> list[str]:
        text = text.strip().lower()
        return [k for k in self.search_commands if not text or text in k.lower()][:40]

    def _search_opened(self) -> None:
        self.search_commands = self.search_items()
        self._search_filter()

    def _search_filter(self) -> None:
        common.clear(self.search_list)
        matches = self.search_matches(self.search.get_text())
        for key in matches:
            item = Gtk.ListBoxRow()
            item.key = key
            item.set_child(Gtk.Label(label=key, xalign=0, ellipsize=3))
            self.search_list.append(item)
        if matches and (self._search_focused() or self.search_popover.get_visible()):
            self.search_popover.popup()
        elif not matches:
            self.search_popover.popdown()

    def _search_submit(self) -> None:
        selected = self.search_list.get_selected_row()
        matches = self.search_matches(self.search.get_text())
        key = selected.key if selected is not None else matches[0] if matches else None
        if key is not None:
            self._search_open(key)

    def _search_open(self, key: str) -> None:
        action = self.search_commands.get(key)
        self.close_search()
        if action is not None:
            action()

    def _search_key(self, _controller, keyval: int, *_args) -> bool:
        if keyval in (Gdk.KEY_Down, Gdk.KEY_KP_Down):
            first = self.search_list.get_row_at_index(0)
            if first is not None:
                self.search_popover.set_can_focus(True)
                self.search_list.select_row(first)
                first.grab_focus()
                return True
        return False

    def _search_focused(self) -> bool:
        focus = self.get_focus()
        return focus is not None and (focus is self.search or focus.is_ancestor(self.search))

    def _search_left(self) -> bool:
        focus = self.get_focus()
        if focus is None or not (self._search_focused() or focus.is_ancestor(self.search_popover)):
            self.search_popover.popdown()
            self.search_popover.set_can_focus(False)
        return False

    def close_search(self) -> None:
        """Clears and closes the search and hands focus back to the page navigation, as on Windows."""
        self.search.set_text("")
        self.search_popover.popdown()
        self.search_popover.set_can_focus(False)
        common.clear(self.search_list)
        selected = self.nav.get_selected_row()
        if selected is not None:
            selected.grab_focus()

    # ── the running model in the title bar ──────────────────────────────────────────────────────────

    def _update_running(self) -> bool:
        live = [s for s in self.services.serving.servers if s.process.poll() is None]
        key = "|".join(s.connection.id for s in live)
        if key != self._running_key:
            self._running_key = key
            self.running.set_visible(bool(live))
            if live:
                names = [common.friendly_name(s.model.name) for s in live]
                self.running.set_text("Running · " + names[0] if len(live) == 1 else f"{len(live)} models running")
                self.running.set_tooltip_text("\n".join(f"{n} · {s.connection.endpoint}" for n, s in zip(names, live)))
                self.running.update_property([Gtk.AccessibleProperty.LABEL],
                                             ["Running in AI Gym: " + names[0] if len(live) == 1 else f"{len(live)} models running in AI Gym"])
        return True

    # ── appearance and placement ────────────────────────────────────────────────────────────────────

    def change_appearance(self, **changes) -> bool:
        """Applies and saves an appearance choice; an unreadable appearance.json refuses and stays as it is."""
        try:
            self.theme.update(**changes)
            return True
        except (OSError, ValueError) as error:
            from . import runtime_dialogs
            runtime_dialogs.notice(self, "Appearance could not be saved", str(error))
            # Put every appearance control back on the saved choice.
            self.mode_buttons[self.theme.preferences.theme].set_active(True)
            self.theme.changed()
            return False

    def _theme_changed(self) -> None:
        if self.theme.preferences.theme in self.mode_buttons and not self.mode_buttons[self.theme.preferences.theme].get_active():
            self.mode_buttons[self.theme.preferences.theme].set_active(True)
        # Charts paint from the palette (or the system's contrast colours), so they repaint on any change.
        _redraw_drawings(self)

    def _restore_placement(self) -> None:
        """Reopens at the saved size, maximized if it was. GTK 4 leaves the position to the window manager."""
        saved = self.theme.preferences.window
        if saved:
            display = Gdk.Display.get_default()
            monitors = display.get_monitors() if display is not None else None
            largest = None
            for index in range(monitors.get_n_items() if monitors is not None else 0):
                area = monitors.get_item(index).get_geometry()
                largest = area if largest is None or area.width * area.height > largest.width * largest.height else largest
            width, height = saved["Width"], saved["Height"]
            if largest is not None:
                width, height = min(width, largest.width), min(height, largest.height)
            self.set_default_size(width, height)
            if saved.get("Maximized"):
                self.maximize()

    def placement(self) -> dict:
        """The placement to save: the restored size (kept while maximized), and the position last saved by Windows."""
        previous = self.theme.preferences.window or {}
        width, height = self.get_default_size()
        maximized = self.is_maximized()
        if maximized and previous:
            return dict(previous, Maximized=True)
        return {"X": previous.get("X", 0), "Y": previous.get("Y", 0), "Width": width, "Height": height, "Maximized": maximized}

    def save_placement(self) -> None:
        """Saves the placement with the appearance choice; an unreadable appearance file is left untouched."""
        preferences = self.theme.preferences
        if not preferences.readable:
            return
        try:
            value = self.placement()
            if value["Width"] > 400 and value["Height"] > 300:
                preferences.window = value
                preferences.save()
        except (OSError, ValueError):
            pass  # placement is a convenience

    # ── closing ────────────────────────────────────────────────────────────────────────────────────

    def _closing(self, *_args) -> bool:
        busy = [cancel for check, cancel, _escape in self.busy_checks if _safely(check)]
        if self.operations or busy:
            self.stop_operations()
            for cancel in busy:
                if cancel is not None:
                    _safely(cancel)
            self.set_status(STOPPING)
            return True
        if not self._downloads_closed and self.services.closing:
            # Downloads pause cleanly (partial files kept) before the window goes.
            if not self._downloads_closing:
                self._downloads_closing = True
                self.set_status("Pausing downloads…")

                def closed(error=None) -> None:
                    self._downloads_closed = True
                    if error is not None:
                        print("Downloads paused: " + str(error), flush=True)
                    self.close()
                common.run_async(lambda: [closing() for closing in self.services.closing], lambda _r: closed(), closed)
            return True
        self.save_placement()
        self.services.serving.stop_all()
        if self.services.training.process and self.services.training.process.poll() is None:
            self.services.training.stop()
        children.kill_all()
        return False

    def _signalled(self) -> bool:
        """SIGTERM, SIGINT or SIGHUP (e.g. install.sh closing AI Gym): stop work, pause downloads, stop the children, quit."""
        self.stop_operations()
        for closing in self.services.closing:
            _safely(closing)
        self.save_placement()
        _safely(self.services.serving.stop_all)
        children.kill_all()
        app = self.get_application()
        if app is not None:
            app.quit()
        return False


def _safely(fn: Callable[[], object]) -> object:
    try:
        return fn()
    except Exception:  # noqa: BLE001 - a busy check that fails counts as idle
        return None


def _stack_pages(stack: Gtk.Stack) -> list[Gtk.StackPage]:
    model = stack.get_pages()
    return [model.get_item(i) for i in range(model.get_n_items())]


def _stack_with(root: Gtk.Widget, child_name: str) -> Gtk.Stack | None:
    """The stack under root that has a child called child_name."""
    if isinstance(root, Gtk.Stack) and root.get_child_by_name(child_name) is not None:
        return root
    child = root.get_first_child()
    while child is not None:
        found = _stack_with(child, child_name)
        if found is not None:
            return found
        child = child.get_next_sibling()
    return None


def _redraw_drawings(root: Gtk.Widget) -> None:
    if isinstance(root, Gtk.DrawingArea):
        root.queue_draw()
    child = root.get_first_child()
    while child is not None:
        _redraw_drawings(child)
        child = child.get_next_sibling()


class Services:
    """Long-lived work owned by the window: model servers and the one active training run."""

    def __init__(self) -> None:
        from .. import models, training
        self.serving = models.Serving()
        self.training = training.Operation()
        self.training_run: str | None = None
        self.listeners: list[Callable[[], None]] = []
        self.closing: list[Callable[[], None]] = []

    def changed(self) -> None:
        for listener in self.listeners:
            listener()
