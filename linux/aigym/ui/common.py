"""Widgets shared by every page: cards, headings, Scope poses, background work and palette CSS."""
from __future__ import annotations

import dataclasses
import re
import threading
import traceback
from typing import Any, Callable

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, Gdk, GLib, Gtk  # noqa: E402

from .. import brand  # noqa: E402


def hand_over(fn: Callable[[], Any]) -> None:
    """Runs fn once on the main loop, from any thread and in order. Not at idle priority: GTK's redraws outrank that, so on a
    slow computer an animating spinner would keep the result from ever arriving."""
    GLib.idle_add(lambda: (fn(), False)[1], priority=GLib.PRIORITY_DEFAULT)


def run_async(work: Callable[[], Any], done: Callable[[Any], None] | None = None, failed: Callable[[Exception], None] | None = None) -> threading.Thread:
    """Run work on a thread and hand the result or error back on the main loop."""
    def body() -> None:
        try:
            result = work()
        except Exception as error:  # noqa: BLE001 - shown to the user by the caller
            traceback.print_exc()
            if failed:
                # Bind the error now: Python unbinds the except variable when the block ends.
                hand_over(lambda caught=error: failed(caught))
            return
        if done:
            hand_over(lambda: done(result))
    thread = threading.Thread(target=body, daemon=True)
    thread.start()
    return thread


def on_main(fn: Callable[..., Any], *args: Any) -> None:
    hand_over(lambda: fn(*args))


def friendly_name(name: str) -> str:
    """ModelLibraryCard.FriendlyName: "Qwen3-4B-Instruct-2507-Q4_K_M" reads "Qwen3-4B Instruct-2507", "Phi-3-mini-4B" "Phi-3-mini · 4B"."""
    short = name[name.rfind("/") + 1:]
    quant = re.match(r"^(.*?)-(?:UD-)?(?:Q\d[A-Za-z0-9_]*|IQ\d[A-Za-z0-9_]*)$", short)
    if quant:
        short = quant.group(1)
    short = short.replace("-Instruct", " Instruct")
    return re.sub(r"-(\d+(?:\.\d+)?[BM])(?=-|$)", r" · \1", short)


def heading(text: str, size: int = 18) -> Gtk.Label:
    label = Gtk.Label(label=text, xalign=0, wrap=True)
    label.add_css_class("gym-heading")
    label.add_css_class(f"gym-h{size}")
    return label


def muted(text: str = "", small: bool = False) -> Gtk.Label:
    label = Gtk.Label(label=text, xalign=0, wrap=True)
    label.add_css_class("gym-muted")
    if small:
        label.add_css_class("gym-small")
    label.set_selectable(False)
    return label


def eyebrow(text: str) -> Gtk.Label:
    label = Gtk.Label(label=text.upper(), xalign=0)
    label.add_css_class("gym-eyebrow")
    return label


def mono(text: str = "") -> Gtk.Label:
    label = Gtk.Label(label=text, xalign=0, wrap=True, selectable=True)
    label.add_css_class("monospace")
    label.set_wrap_mode(2)
    return label


def button(text: str, handler: Callable[[], None] | None = None, primary: bool = False, destructive: bool = False) -> Gtk.Button:
    widget = Gtk.Button(label=text)
    if primary:
        widget.add_css_class("suggested-action")
    if destructive:
        widget.add_css_class("destructive-action")
    if handler:
        widget.connect("clicked", lambda *_: handler())
    return widget


def box(*children: Gtk.Widget, vertical: bool = True, spacing: int = 10, css: str | None = None) -> Gtk.Box:
    widget = Gtk.Box(orientation=Gtk.Orientation.VERTICAL if vertical else Gtk.Orientation.HORIZONTAL, spacing=spacing)
    for child in children:
        if child is not None:
            widget.append(child)
    if css:
        widget.add_css_class(css)
    return widget


def row(*children: Gtk.Widget, spacing: int = 8) -> Gtk.Box:
    return box(*children, vertical=False, spacing=spacing)


def card(*children: Gtk.Widget, css: str = "gym-card", spacing: int = 10) -> Gtk.Box:
    return box(*children, spacing=spacing, css=css)


def tint(*children: Gtk.Widget) -> Gtk.Box:
    return card(*children, css="gym-hero")


def spacer() -> Gtk.Box:
    widget = Gtk.Box()
    widget.set_hexpand(True)
    return widget


def pill(text: str, tone: str = "neutral") -> Gtk.Label:
    label = Gtk.Label(label=text)
    label.add_css_class("gym-pill")
    label.add_css_class(f"gym-pill-{tone}")
    return label


def state_tone(state: str) -> str:
    return {"Completed": "success", "Ready": "accent", "Training": "accent", "Running": "accent", "Interrupted": "warn",
            "Paused": "warn", "Failed": "danger", "Error": "danger", "Cancelled": "warn", "AwaitingReview": "accent",
            "SetupRequired": "warn", "Passed": "success"}.get(state, "neutral")


class Pose(Gtk.Picture):
    """Scope at a 3:2 ratio. set_moment() swaps the pose for a named moment from shared/brand/scope.json."""

    def __init__(self, moment: str, width: int) -> None:
        super().__init__()
        self.set_content_fit(Gtk.ContentFit.CONTAIN)
        self.set_can_shrink(True)
        self.size = (width, width * 2 // 3)
        self.set_size_request(*self.size)
        self.set_hexpand(False)
        self.set_vexpand(False)
        self.set_can_target(False)
        self.set_alternative_text("")
        self.moment = ""
        self.set_moment(moment)

    def do_measure(self, orientation, for_size):
        # A picture's natural size is the image's (1536 px); Scope always shows at the size the page asked for.
        value = self.size[0] if orientation == Gtk.Orientation.HORIZONTAL else self.size[1]
        return value, value, -1, -1

    def set_moment(self, moment: str) -> None:
        if moment != self.moment:
            self.moment = moment
            self.set_filename(str(brand.moment_path(moment)))


def empty_state(moment: str, title: str, body: str, *actions: Gtk.Widget) -> tuple[Gtk.Box, Pose, Gtk.Label, Gtk.Label]:
    art = Pose(moment, 198)
    art.set_halign(Gtk.Align.CENTER)
    title_label = heading(title, 20)
    title_label.set_justify(Gtk.Justification.CENTER)
    title_label.set_xalign(0.5)
    body_label = muted(body)
    body_label.set_justify(Gtk.Justification.CENTER)
    body_label.set_xalign(0.5)
    body_label.set_max_width_chars(64)
    panel = box(art, title_label, body_label, spacing=10)
    panel.set_halign(Gtk.Align.CENTER)
    panel.set_margin_top(20)
    panel.set_margin_bottom(20)
    if actions:
        buttons = row(*actions)
        buttons.set_halign(Gtk.Align.CENTER)
        panel.append(buttons)
    return panel, art, title_label, body_label


def page(title: str, subtitle: str, content: Gtk.Widget, actions: Gtk.Widget | None = None) -> Gtk.ScrolledWindow:
    header = row(box(heading(title, 30), muted(subtitle), spacing=2), spacer())
    if actions:
        actions.set_valign(Gtk.Align.CENTER)
        header.append(actions)
    body = box(header, content, spacing=18)
    for side in ("top", "bottom", "start", "end"):
        getattr(body, f"set_margin_{side}")(28 if side in ("start", "end") else 24)
    clamp = Adw.Clamp(maximum_size=1180, tightening_threshold=900, child=body)
    scroller = Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.NEVER, vexpand=True, child=clamp)
    scroller.add_css_class("gym-page")
    return scroller


def tile(caption: str, value: str = "—") -> tuple[Gtk.Box, Gtk.Label]:
    number = Gtk.Label(label=value, xalign=0)
    number.add_css_class("gym-tile-value")
    widget = card(number, muted(caption, small=True), css="gym-tile", spacing=2)
    return widget, number


def flow(*children: Gtk.Widget, min_width: int = 180) -> Gtk.FlowBox:
    flowbox = Gtk.FlowBox(selection_mode=Gtk.SelectionMode.NONE, homogeneous=True, column_spacing=10, row_spacing=10, max_children_per_line=6)
    for child in children:
        child.set_size_request(min_width, -1)
        flowbox.append(child)
    return flowbox


def dropdown(items: list[str]) -> Gtk.DropDown:
    widget = Gtk.DropDown.new_from_strings(items or [""])
    widget.set_hexpand(True)
    return widget


def set_dropdown(widget: Gtk.DropDown, items: list[str]) -> None:
    selected = widget.get_selected()
    widget.set_model(Gtk.StringList.new(items or [""]))
    if 0 <= selected < len(items):
        widget.set_selected(selected)


def clear(container: Gtk.Box | Gtk.ListBox) -> None:
    child = container.get_first_child()
    while child is not None:
        following = child.get_next_sibling()
        container.remove(child)
        child = following


class Notice(Gtk.Revealer):
    """An inline message bar like the Windows InfoBar: informational, success, warning or error."""

    def __init__(self) -> None:
        super().__init__(transition_type=Gtk.RevealerTransitionType.SLIDE_DOWN)
        self.label = Gtk.Label(xalign=0, wrap=True, hexpand=True, selectable=True)
        close = Gtk.Button(icon_name="window-close-symbolic", valign=Gtk.Align.START)
        close.add_css_class("flat")
        close.connect("clicked", lambda *_: self.set_reveal_child(False))
        self.frame = row(self.label, close)
        self.frame.add_css_class("gym-notice")
        self.set_child(self.frame)

    def show(self, text: str, tone: str = "info") -> None:
        for name in ("info", "success", "warn", "error"):
            self.frame.remove_css_class(f"gym-notice-{name}")
        self.frame.add_css_class(f"gym-notice-{tone}")
        self.label.set_text(text)
        self.set_reveal_child(True)


# High contrast follows the system's contrast colours (Fluent.FollowContrast on Windows): no palette colours are
# defined, and AI Gym's own surfaces use the theme's named colours.
CONTRAST = {"canvas": "@window_bg_color", "panel": "@view_bg_color", "chrome": "@headerbar_bg_color", "raised": "@card_bg_color",
            "tint": "@window_bg_color", "ink": "@window_fg_color", "muted": "@window_fg_color", "border": "@window_fg_color",
            "accent": "@accent_color", "onAccent": "@accent_fg_color", "success": "@success_color", "warning": "@warning_color",
            "danger": "@error_color", "heldOut": "@warning_color"}


def css_for(palette: brand.Palette, dark: bool, high_contrast: bool = False) -> str:
    c = CONTRAST if high_contrast else palette.dark if dark else palette.light
    rules = _rules(c)
    if high_contrast:
        # Selection and the hero card keep a visible edge instead of a tint.
        return rules + """
.gym-sidebar row:selected { background: @accent_bg_color; color: @accent_fg_color; }
.gym-hero { border: 2px solid @window_fg_color; }
.gym-pill { border: 1px solid @window_fg_color; }
"""
    return _defines(c) + rules


def _defines(c: dict[str, str]) -> str:
    return f"""
@define-color accent_bg_color {c['accent']};
@define-color accent_fg_color {c['onAccent']};
@define-color accent_color {c['accent']};
@define-color window_bg_color {c['canvas']};
@define-color window_fg_color {c['ink']};
@define-color view_bg_color {c['panel']};
@define-color view_fg_color {c['ink']};
@define-color headerbar_bg_color {c['chrome']};
@define-color headerbar_fg_color {c['ink']};
@define-color sidebar_bg_color {c['chrome']};
@define-color sidebar_fg_color {c['ink']};
@define-color card_bg_color {c['panel']};
@define-color card_fg_color {c['ink']};
@define-color popover_bg_color {c['panel']};
@define-color popover_fg_color {c['ink']};
@define-color dialog_bg_color {c['panel']};
@define-color dialog_fg_color {c['ink']};
@define-color destructive_bg_color {c['danger']};
@define-color success_color {c['success']};
@define-color warning_color {c['warning']};
@define-color error_color {c['danger']};
@define-color borders {c['border']};
"""


def _rules(c: dict[str, str]) -> str:
    return f"""
.gym-page, .gym-shell {{ background: {c['canvas']}; color: {c['ink']}; }}
.gym-sidebar {{ background: {c['chrome']}; }}
.gym-sidebar row {{ border-radius: 8px; margin: 1px 8px; padding: 6px 10px; }}
.gym-sidebar row:selected {{ background: {c['tint']}; color: {c['ink']}; }}
.gym-card {{ background: {c['panel']}; border: 1px solid {c['border']}; border-radius: 12px; padding: 16px 18px; }}
.gym-hero {{ background: {c['tint']}; border-radius: 12px; padding: 20px 22px; }}
.gym-tile {{ background: {c['raised']}; border: 1px solid {c['border']}; border-radius: 10px; padding: 10px 14px; }}
.gym-tile-value {{ font-size: 20px; font-weight: 700; }}
.gym-heading {{ font-weight: 700; }}
.gym-h30 {{ font-size: 30px; }} .gym-h29 {{ font-size: 28px; }} .gym-h22 {{ font-size: 22px; }} .gym-h20 {{ font-size: 20px; }}
.gym-h18 {{ font-size: 18px; }} .gym-h16 {{ font-size: 16px; }} .gym-h14 {{ font-size: 14px; }}
.gym-muted {{ color: {c['muted']}; }}
.gym-small {{ font-size: 12px; }}
.gym-eyebrow {{ color: {c['muted']}; font-size: 11px; font-weight: 700; letter-spacing: 1px; }}
.gym-pill {{ border-radius: 999px; padding: 2px 10px; font-size: 12px; font-weight: 600; background: {c['raised']}; color: {c['muted']}; }}
.gym-pill-accent {{ background: {c['tint']}; color: {c['accent']}; }}
.gym-pill-success {{ color: {c['success']}; }}
.gym-pill-warn {{ color: {c['warning']}; }}
.gym-pill-danger {{ color: {c['danger']}; }}
.gym-pill-heldout {{ color: {c['heldOut']}; }}
.gym-status {{ background: {c['chrome']}; color: {c['muted']}; padding: 4px 14px; font-size: 12px; border-top: 1px solid {c['border']}; }}
.gym-dot {{ color: {c['accent']}; }}
.gym-notice {{ border-radius: 10px; padding: 8px 12px; background: {c['raised']}; border: 1px solid {c['border']}; }}
.gym-notice-success {{ border-color: {c['success']}; }}
.gym-notice-warn {{ border-color: {c['warning']}; }}
.gym-notice-error {{ border-color: {c['danger']}; }}
.gym-swatch {{ border-radius: 8px; padding: 6px 10px; border: 1px solid {c['border']}; }}
.gym-message {{ background: {c['raised']}; border-radius: 10px; padding: 10px 12px; }}
.gym-split-train {{ background: {c['accent']}; border-radius: 6px; min-height: 10px; }}
.gym-split-held {{ background: {c['heldOut']}; border-radius: 6px; min-height: 10px; }}
.gym-strong {{ font-weight: 600; }}
.gym-good {{ color: {c['success']}; }}
.gym-warn {{ color: {c['warning']}; }}
"""


class Theme:
    """Applies appearance.json: Auto/Light/Dark, one of five palettes and reduced motion. High contrast follows the
    system's contrast colours instead of the palette."""

    def __init__(self) -> None:
        self.preferences = brand.Appearance.load()
        self.provider = Gtk.CssProvider()
        self.listeners: list[Callable[[], None]] = []
        display = Gdk.Display.get_default()
        Gtk.StyleContext.add_provider_for_display(display, self.provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 1)
        self.manager = Adw.StyleManager.get_default()
        self.manager.connect("notify::dark", lambda *_: self.refresh())
        self.manager.connect("notify::high-contrast", lambda *_: self.refresh())
        self.apply()

    @property
    def high_contrast(self) -> bool:
        return bool(self.manager.get_high_contrast())

    @property
    def colors(self) -> dict[str, str]:
        if self.high_contrast:
            return contrast_colors(self.manager.get_dark())
        palette = brand.find_palette(self.preferences.palette)
        return palette.dark if self.manager.get_dark() else palette.light

    def apply(self) -> None:
        scheme = {"Default": Adw.ColorScheme.DEFAULT, "Light": Adw.ColorScheme.FORCE_LIGHT, "Dark": Adw.ColorScheme.FORCE_DARK}
        self.manager.set_color_scheme(scheme[self.preferences.theme])
        settings = Gtk.Settings.get_default()
        if settings is not None:
            settings.set_property("gtk-enable-animations", not self.preferences.reduced_motion)
        self.refresh()

    def refresh(self) -> None:
        css = css_for(brand.find_palette(self.preferences.palette), self.manager.get_dark(), self.high_contrast)
        if hasattr(self.provider, "load_from_string"):
            self.provider.load_from_string(css)
        else:
            self.provider.load_from_data(css, -1)
        self.changed()

    def changed(self) -> None:
        for listener in list(self.listeners):
            listener()

    def update(self, **changes: Any) -> None:
        """Saves, then applies. An unreadable appearance.json raises ValueError and nothing changes."""
        if not self.preferences.readable:
            raise ValueError("Repair appearance.json before changing appearance.")
        candidate = dataclasses.replace(self.preferences, **changes)
        candidate.save()
        self.preferences = candidate
        self.apply()


def contrast_colors(dark: bool) -> dict[str, str]:
    """The palette keys filled from the high-contrast theme's named colours, for what AI Gym paints itself (charts)."""
    fallback = {"window_bg_color": "#000000" if dark else "#ffffff", "window_fg_color": "#ffffff" if dark else "#000000",
                "view_bg_color": "#000000" if dark else "#ffffff", "headerbar_bg_color": "#000000" if dark else "#ffffff",
                "card_bg_color": "#000000" if dark else "#ffffff", "accent_color": "#78aeed" if dark else "#0b4fa3",
                "accent_fg_color": "#000000" if dark else "#ffffff", "success_color": "#8ff0a4" if dark else "#1b6a34",
                "warning_color": "#f8e45c" if dark else "#7a5300", "error_color": "#ff7b63" if dark else "#a51d2d"}
    probe = Gtk.Label()
    resolved: dict[str, str] = {}
    for name, value in fallback.items():
        try:
            found, rgba = probe.get_style_context().lookup_color(name)
        except Exception:  # noqa: BLE001 - lookup_color is deprecated; the fallback is the high-contrast default
            found = False
        resolved[name] = (f"#{round(rgba.red * 255):02x}{round(rgba.green * 255):02x}{round(rgba.blue * 255):02x}" if found else value)
    return {key: resolved[ref[1:]] if ref.startswith("@") and ref[1:] in resolved else resolved["window_fg_color"] for key, ref in CONTRAST.items()}
