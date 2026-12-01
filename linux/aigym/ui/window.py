"""The main window: Scope and "AI Gym" in the header, page navigation on the left, status at the bottom."""
from __future__ import annotations

from typing import Callable

from gi.repository import Adw, Gtk

from .. import VERSION, brand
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


class MainWindow(Adw.ApplicationWindow):
    def __init__(self, app: Adw.Application, theme: common.Theme) -> None:
        super().__init__(application=app, title="AI Gym", default_width=1320, default_height=860)
        self.theme = theme
        self.set_icon_name("site.ai_gym.AiGym")
        self.pages: dict[str, Gtk.Widget] = {}
        self.refreshers: dict[str, Callable[[], None]] = {}
        self.demo: dict[str, Callable[[], None]] = {}
        self.stack = Gtk.Stack(transition_type=Gtk.StackTransitionType.CROSSFADE, hexpand=True, vexpand=True)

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
            toggle.connect("toggled", lambda t, n=theme_name: t.get_active() and self.theme.update(theme=n))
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
        header = Adw.HeaderBar(title_widget=Gtk.Label(label=""))
        header.pack_start(row(badge, title))

        self.status = Gtk.Label(label="Ready · local AI workspace", xalign=0, hexpand=True)
        dot = Gtk.Label(label="●")
        dot.add_css_class("gym-dot")
        status_bar = row(dot, self.status, Gtk.Label(label=f"AI Gym {VERSION}"))
        status_bar.add_css_class("gym-status")

        split = Gtk.Paned(start_child=sidebar, end_child=self.stack, shrink_start_child=False, resize_start_child=False, position=232)
        content = box(split, status_bar, spacing=0)
        split.set_vexpand(True)
        view = Adw.ToolbarView(content=content)
        view.add_top_bar(header)
        view.add_css_class("gym-shell")
        self.set_content(view)
        self.nav.select_row(self.nav.get_row_at_index(0))
        self.connect("close-request", self._closing)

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
        self.status.set_text(text or "Ready · local AI workspace")

    def _closing(self, *_args) -> bool:
        self.services.serving.stop_all()
        if self.services.training.process and self.services.training.process.poll() is None:
            self.services.training.stop()
        return False


class Services:
    """Long-lived work owned by the window: model servers and the one active training run."""

    def __init__(self) -> None:
        from .. import models, training
        self.serving = models.Serving()
        self.training = training.Operation()
        self.training_run: str | None = None
        self.listeners: list[Callable[[], None]] = []

    def changed(self) -> None:
        for listener in self.listeners:
            listener()
