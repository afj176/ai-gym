"""Appearance: follow the system or pick Light/Dark, one of five palettes, and reduced motion."""
from __future__ import annotations

from gi.repository import Adw, Gtk

from .. import brand
from .common import Pose, box, card, heading, muted, page, row


def _swatch(label: str, colors: dict[str, str]) -> Gtk.Box:
    dot = Gtk.Label(label="▌")
    name = Gtk.Label(label=label)
    widget = row(dot, name, spacing=6)
    widget.add_css_class("gym-swatch")
    provider = Gtk.CssProvider()
    css = f"box {{ background: {colors['canvas']}; color: {colors['ink']}; }} label:first-child {{ color: {colors['accent']}; }}"
    if hasattr(provider, "load_from_string"):
        provider.load_from_string(css)
    else:
        provider.load_from_data(css, -1)
    for widget_part in (widget, dot):
        widget_part.get_style_context().add_provider(provider, Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION + 2)
    widget.set_hexpand(True)
    return widget


def build(window):
    theme = window.theme
    modes = row(spacing=6)
    toggles: dict[str, Gtk.ToggleButton] = {}
    group = None
    for name, icon, label in (("Default", "computer-symbolic", "Auto"), ("Light", "weather-clear-symbolic", "Light"), ("Dark", "weather-clear-night-symbolic", "Dark")):
        toggle = Gtk.ToggleButton(child=row(Gtk.Image(icon_name=icon), Gtk.Label(label=label), spacing=6))
        if group:
            toggle.set_group(group)
        group = group or toggle
        toggle.connect("toggled", lambda t, n=name: t.get_active() and n != theme.preferences.theme and window.change_appearance(theme=n))
        toggles[name] = toggle
        modes.append(toggle)
    perch = Pose("appearance.header", 120)
    perch.set_halign(Gtk.Align.END)
    perch.set_valign(Gtk.Align.END)
    mode_card = card(heading("Color mode", 19), modes)
    header = Gtk.Overlay(child=box(Gtk.Box(height_request=60), mode_card, spacing=0))
    perch.set_margin_end(20)
    perch.set_valign(Gtk.Align.START)
    header.add_overlay(perch)

    choices: dict[str, Gtk.ToggleButton] = {}
    grid = Gtk.FlowBox(selection_mode=Gtk.SelectionMode.NONE, homogeneous=True, column_spacing=10, row_spacing=10, max_children_per_line=3, min_children_per_line=1)
    palette_group = None
    for palette in brand.palettes():
        inner = box(heading(palette.name, 17), muted(palette.description), row(_swatch("Light", palette.light), _swatch("Dark", palette.dark)), spacing=6)
        choice = Gtk.ToggleButton(child=inner)
        choice.add_css_class("gym-card")
        if palette_group:
            choice.set_group(palette_group)
        palette_group = palette_group or choice
        choice.connect("toggled", lambda t, n=palette.name: t.get_active() and n != theme.preferences.palette and window.change_appearance(palette=n))
        choices[palette.name] = choice
        grid.append(choice)

    motion = Adw.SwitchRow(title="Reduce app motion", subtitle="Turn off animated transitions in AI Gym.")
    motion.connect("notify::active", lambda r, _p: r.get_active() != theme.preferences.reduced_motion and window.change_appearance(reduced_motion=r.get_active()))
    motion_list = Gtk.ListBox(selection_mode=Gtk.SelectionMode.NONE)
    motion_list.add_css_class("boxed-list")
    motion_list.append(motion)

    def refresh() -> None:
        prefs = theme.preferences
        toggles[prefs.theme].set_active(True)
        choices[brand.find_palette(prefs.palette).name].set_active(True)
        if motion.get_active() != prefs.reduced_motion:
            motion.set_active(prefs.reduced_motion)

    refresh()
    # A choice that could not be saved (appearance.json unreadable) puts every control back on the saved one.
    theme.listeners.append(refresh)
    content = box(header, grid, motion_list, spacing=16)
    return page("Appearance", "Choose a palette and how AI Gym follows your desktop.", content), refresh
