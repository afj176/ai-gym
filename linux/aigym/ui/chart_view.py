"""ChartView.cs for GTK: a chart drawn with Cairo, with a type picker, chart settings and visible series, zoom,
per-point tooltips and PNG or SVG export."""
from __future__ import annotations

import math
from dataclasses import replace
from pathlib import Path

import cairo
import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, GLib, Gtk  # noqa: E402

from .. import charts  # noqa: E402
from .common import box, dropdown, muted, row, set_dropdown

ZOOMS = (("100%", 1.0), ("150%", 1.5), ("200%", 2.0), ("300%", 3.0))


def _rgb(color: str) -> tuple[float, float, float]:
    value = color.lstrip("#")
    return tuple(int(value[i:i + 2], 16) / 255 for i in (0, 2, 4))  # type: ignore[return-value]


def themed(scene: charts.Scene, definition: charts.Definition, colors: dict[str, str], dark: bool, high_contrast: bool = False) -> charts.Scene:
    """The brand palette follows the app's colours; a high-contrast theme draws text and axes in the window's ink."""
    if high_contrast:
        structure = {charts.INK, charts.GRID, "#3F5C58", "#E6F0EC"}
        mapping = {c: colors["ink"] for c in structure}
        if definition.palette == "Gym":
            mapping.update({"#76E4C0": colors["accent"], "#F2CC7A": colors["heldOut"]})
        return scene.recolor(mapping, colors["canvas"])
    if definition.palette == "Gym":
        return scene.recolor({charts.INK: colors["muted"], charts.GRID: colors["border"], "#76E4C0": colors["accent"], "#F2CC7A": colors["heldOut"]},
                             colors["panel"])
    return scene if dark else scene.light_surface()


def _path(cr: cairo.Context, path: str) -> None:
    x = y = 0.0
    for command in charts.path_commands(path):
        if command[0] == "M":
            x, y = command[1], command[2]
            cr.move_to(x, y)
        elif command[0] == "L":
            x, y = command[1], command[2]
            cr.line_to(x, y)
        elif command[0] == "A":
            _, r, large, sweep, x2, y2 = command
            cx, cy, radius, start, end = charts.arc_center(x, y, r, large, sweep, x2, y2)
            if radius > 0:
                (cr.arc if sweep else cr.arc_negative)(cx, cy, radius, start, end)
            x, y = x2, y2
        else:
            cr.close_path()


def paint(cr: cairo.Context, scene: charts.Scene) -> None:
    """Draws every mark of a scene in order, as ChartView adds them to its canvas."""
    cr.set_source_rgb(*_rgb(scene.background))
    cr.paint()
    cr.select_font_face("Sans", cairo.FONT_SLANT_NORMAL, cairo.FONT_WEIGHT_NORMAL)
    for m in scene.marks:
        r, g, b = _rgb(m.color)
        if m.kind == "Text":
            cr.set_source_rgb(r, g, b)
            cr.set_font_size(m.size)
            room = max(20, scene.width - m.x - 8)
            shown, x = m.text, m.x
            if shown[:2] in ("● ", "○ "):
                # The legend's bullet is drawn, since Cairo's simple text may have no glyph for it.
                radius = m.size * .32
                cy = m.y + cr.font_extents()[0] - radius + 1
                cr.new_path()
                cr.arc(x + radius, cy, radius, 0, 2 * math.pi)
                if shown[0] == "●":
                    cr.fill()
                else:
                    cr.set_line_width(1.2)
                    cr.stroke()
                shown, x = shown[2:], x + radius * 2 + 5
            if cr.text_extents(shown).x_advance > room:
                while shown and cr.text_extents(shown + "…").x_advance > room:
                    shown = shown[:-1]
                shown += "…"
            ascent = cr.font_extents()[0]
            cr.move_to(x, m.y + ascent + 1)
            cr.show_text(shown)
        elif m.kind == "Rect":
            cr.set_source_rgb(r, g, b)
            cr.rectangle(m.x, m.y, m.w, m.h)
            cr.fill()
        elif m.kind == "Dot":
            cr.set_source_rgb(r, g, b)
            cr.save()
            cr.translate(m.x + m.w / 2, m.y + m.h / 2)
            cr.scale(m.w / 2, m.h / 2)
            cr.arc(0, 0, 1, 0, 2 * math.pi)
            cr.restore()
            cr.fill()
        elif m.kind == "Line":
            cr.set_source_rgb(r, g, b)
            cr.set_line_width(2)
            cr.set_dash([6, 5] if m.dashed else [])
            cr.new_path()
            _path(cr, m.path)
            cr.stroke()
            cr.set_dash([])
        else:
            cr.set_source_rgba(r, g, b, .7)
            cr.new_path()
            _path(cr, m.path)
            cr.fill()


def hit(scene: charts.Scene | None, x: float, y: float) -> str:
    """The tip of the topmost mark under a point: bars, dots, checkpoint squares and donut slices."""
    if scene is None:
        return ""
    probe = None
    for m in reversed(scene.marks):
        if not m.tip:
            continue
        if m.kind in ("Rect", "Dot"):
            slack = 3
            if m.x - slack <= x <= m.x + m.w + slack and m.y - slack <= y <= m.y + m.h + slack:
                return m.tip
        elif m.kind == "Fill":
            if probe is None:
                probe = cairo.Context(cairo.ImageSurface(cairo.FORMAT_A8, 1, 1))
            probe.new_path()
            _path(probe, m.path)
            if probe.in_fill(x, y):
                return m.tip
    return ""


def render_png(scene: charts.Scene, path: str) -> None:
    surface = cairo.ImageSurface(cairo.FORMAT_ARGB32, int(math.ceil(scene.width)), int(math.ceil(scene.height)))
    paint(cairo.Context(surface), scene)
    surface.write_to_png(path)


class ChartView(Gtk.Box):
    def __init__(self, window, definition: charts.Definition, telemetry: bool = False, compact: bool = False, height: int = 220) -> None:
        super().__init__(orientation=Gtk.Orientation.VERTICAL, spacing=6)
        self.window = window
        self.definition = definition
        self.telemetry = telemetry
        self.compact = compact
        self.plot_height = height
        self.caption_override: str | None = None
        self.step_limit: int | None = None
        self.checkpoints: set[int] | None = None
        self.table: charts.Table | None = None
        self.loaded = 0
        self.truncated = False
        self.hidden: set[str] = set()
        self.zoom = 1.0
        self.loading = False
        self.scene: charts.Scene | None = None
        self.dataset = charts.Dataset([], "Category", "No chart data yet.", 0)

        # ---- toolbar: chart type, settings, export and zoom
        self.kind = dropdown(list(charts.KINDS))
        self.kind.set_hexpand(False)
        self.kind.set_tooltip_text("Chart type")
        self.x = dropdown([])
        self.split = dropdown([])
        self.aggregate = dropdown(list(charts.AGGREGATES))
        self.axis = dropdown(list(charts.AXES))
        self.sort = dropdown(list(charts.SORTS))
        self.palette = dropdown(list(charts.PALETTES))
        self.title = Gtk.Entry(max_length=100, width_chars=18)
        self.unit = Gtk.Entry(max_length=24, width_chars=8)
        self.legend = Gtk.CheckButton(label="Legend", active=True)
        self.measures = row(spacing=12)
        self.toggles = row(spacing=10)
        self.x_names: list[str] = []
        self.split_names: list[str] = []

        def labeled(text: str, widget: Gtk.Widget) -> Gtk.Box:
            widget.set_hexpand(False)
            return box(muted(text, small=True), widget, spacing=2)
        settings = box(row(labeled("X", self.x), labeled("Split series", self.split), labeled("Aggregate", self.aggregate),
                           labeled("X axis", self.axis), labeled("Order", self.sort), spacing=10),
                       self.measures,
                       row(labeled("Title", self.title), labeled("Unit", self.unit), labeled("Colors", self.palette), self.legend, spacing=10),
                       Gtk.Label(label="Visible series", xalign=0),
                       Gtk.ScrolledWindow(child=self.toggles, vscrollbar_policy=Gtk.PolicyType.NEVER, propagate_natural_height=True),
                       spacing=6)
        for side in ("top", "bottom", "start", "end"):
            getattr(settings, f"set_margin_{side}")(8)
        self.legend.set_valign(Gtk.Align.END)
        popover = Gtk.Popover(child=Gtk.ScrolledWindow(child=settings, propagate_natural_width=True, propagate_natural_height=True,
                                                       max_content_width=760, max_content_height=360))
        configure = Gtk.MenuButton(label="Chart settings", popover=popover)
        png = Gtk.Button(label="Export PNG")
        svg = Gtk.Button(label="Export SVG")
        png.connect("clicked", lambda *_: self.export(False))
        svg.connect("clicked", lambda *_: self.export(True))
        self.zoom_box = dropdown([z[0] for z in ZOOMS])
        self.zoom_box.set_hexpand(False)
        self.zoom_box.set_tooltip_text("Chart zoom")
        self.zoom_box.connect("notify::selected", lambda w, _p: self._zoom(ZOOMS[w.get_selected()][1]))
        toolbar = row(self.kind, configure, png, svg, self.zoom_box, spacing=8)
        self.toolbar = Gtk.ScrolledWindow(child=toolbar, vscrollbar_policy=Gtk.PolicyType.NEVER, propagate_natural_height=True, hexpand=True)
        self.tools = Gtk.ToggleButton(label="Chart tools", halign=Gtk.Align.END, valign=Gtk.Align.START)
        self.tools.connect("toggled", lambda t: self.toolbar.set_visible(t.get_active()))
        self.toolbar.set_visible(not compact)
        self.tools.set_visible(compact)
        self.append(row(self.toolbar, self.tools, spacing=8))

        # ---- the plot
        self.area = Gtk.DrawingArea(hexpand=True)
        self.area.set_content_height(height)
        self.area.set_draw_func(self._draw)
        self.area.set_has_tooltip(True)
        self.area.connect("query-tooltip", self._tooltip)
        self.scroll = Gtk.ScrolledWindow(child=self.area, min_content_height=height, hexpand=True)
        self.scroll.set_policy(Gtk.PolicyType.AUTOMATIC, Gtk.PolicyType.AUTOMATIC)
        self.append(self.scroll)
        self.caption = Gtk.Label(xalign=0, wrap=True)
        self.caption.add_css_class("gym-small")
        self.append(self.caption)

        self._load_controls()
        for widget in (self.kind, self.x, self.split, self.aggregate, self.axis, self.sort, self.palette):
            widget.connect("notify::selected", lambda w, _p: self._picked(w))
        self.title.connect("changed", lambda *_: self.save())
        self.unit.connect("changed", lambda *_: self.save())
        self.legend.connect("toggled", lambda *_: self.save())
        theme = getattr(window, "theme", None)
        if theme is not None:
            theme.listeners.append(self.area.queue_draw)
        Adw.StyleManager.get_default().connect("notify::high-contrast", lambda *_: self.area.queue_draw())

    # ---- settings

    @staticmethod
    def _choose(widget: Gtk.DropDown, items, value: str) -> None:
        items = list(items)
        widget.set_selected(items.index(value) if value in items else Gtk.INVALID_LIST_POSITION)

    @staticmethod
    def _chosen(widget: Gtk.DropDown, items) -> str | None:
        items = list(items)
        index = widget.get_selected()
        return items[index] if 0 <= index < len(items) else None

    def _load_controls(self) -> None:
        d = self.definition
        self.loading = True
        self._choose(self.kind, charts.KINDS, d.kind)
        self._choose(self.aggregate, charts.AGGREGATES, d.aggregate)
        self._choose(self.axis, charts.AXES, d.axis)
        self._choose(self.sort, charts.SORTS, d.sort)
        self._choose(self.palette, charts.PALETTES, d.palette)
        self.title.set_text(d.title)
        self.unit.set_text(d.unit)
        self.legend.set_active(d.legend)
        self.loading = False

    def _picked(self, widget: Gtk.DropDown) -> None:
        if self.loading:
            return
        if widget is self.kind and self._chosen(self.kind, charts.KINDS) == "Scatter":
            self.loading = True
            self._choose(self.aggregate, charts.AGGREGATES, "Raw")
            self._choose(self.axis, charts.AXES, "Numeric")
            self.loading = False
        self.save()

    def save(self) -> None:
        if self.loading:
            return
        d = self.definition
        split = self._chosen(self.split, self.split_names)
        values = tuple(c.get_label() for c in self._measure_checks() if c.get_active())
        self.definition = replace(d, kind=self._chosen(self.kind, charts.KINDS) or d.kind, x=self._chosen(self.x, self.x_names) or d.x, values=values,
                                  split=split if split and split != "(none)" else "", aggregate=self._chosen(self.aggregate, charts.AGGREGATES) or d.aggregate,
                                  axis=self._chosen(self.axis, charts.AXES) or d.axis, sort=self._chosen(self.sort, charts.SORTS) or d.sort,
                                  title=self.title.get_text(), unit=self.unit.get_text(), palette=self._chosen(self.palette, charts.PALETTES) or d.palette,
                                  legend=self.legend.get_active())
        self.hidden.clear()
        self.refresh()

    def _measure_checks(self) -> list[Gtk.CheckButton]:
        out, child = [], self.measures.get_first_child()
        while child is not None:
            if isinstance(child, Gtk.CheckButton):
                out.append(child)
            child = child.get_next_sibling()
        return out

    def bind(self, table: charts.Table | None, truncated: bool = False, loaded: int = 0) -> None:
        self.table, self.truncated, self.loaded = table, truncated, loaded
        names = list(table.columns) if table else []
        d = self.definition
        self.loading = True
        self.x_names = list(dict.fromkeys(n for n in names + [d.x] if n))
        set_dropdown(self.x, self.x_names)
        self._choose(self.x, self.x_names, d.x)
        self.split_names = list(dict.fromkeys(["(none)"] + names + ([d.split] if d.split else [])))
        set_dropdown(self.split, self.split_names)
        self._choose(self.split, self.split_names, d.split or "(none)")
        child = self.measures.get_first_child()
        while child is not None:
            following = child.get_next_sibling()
            self.measures.remove(child)
            child = following
        self.measures.append(Gtk.Label(label="Values:"))
        for name in dict.fromkeys(names + list(d.values)):
            check = Gtk.CheckButton(label=name, active=name in d.values)
            check.connect("toggled", lambda *_: self.save())
            self.measures.append(check)
        self.loading = False
        self.refresh()

    # ---- drawing

    def refresh(self) -> None:
        if self.table is None:
            self.dataset = charts.Dataset([], "Category", "This chart has no data to show.", 0)
        else:
            built = charts.build(self.table, self.definition)
            self.dataset = replace(built, scope=f"Result {self.definition.result_set + 1} · {built.rows:,} visible / {self.loaded:,} loaded"
                                   + (" · Query display cap reached: totals may be incomplete" if self.truncated else ""))
        child = self.toggles.get_first_child()
        while child is not None:
            following = child.get_next_sibling()
            self.toggles.remove(child)
            child = following
        for series in self.dataset.series:
            toggle = Gtk.CheckButton(label=series.name, active=series.name not in self.hidden)
            toggle.connect("toggled", lambda t, name=series.name: self._toggle(name, t.get_active()))
            self.toggles.append(toggle)
        d, data = self.definition, self.dataset
        self.caption.set_text(self.caption_override or (
            f"{data.rows:,} retained optimizer observations · gaps indicate no held-out measurement" if self.telemetry else
            f"Result {d.result_set + 1} · {data.rows:,} visible / {self.loaded:,} loaded rows · loaded rows only"
            + (" · Query display cap reached: totals may be incomplete" if self.truncated else "")
            + (f" · {data.skipped} nonnumeric values skipped" if data.skipped > 0 else "")
            + " · NULL measures are gaps; NULL X omitted · Count counts rows" + ("" if data.valid else " · " + data.message)))
        self.area.queue_draw()

    def _toggle(self, name: str, shown: bool) -> None:
        (self.hidden.discard if shown else self.hidden.add)(name)
        self.area.queue_draw()

    def series_names(self) -> list[str]:
        return [s.name for s in self.dataset.series]

    def set_series_visible(self, name: str, shown: bool) -> None:
        child = self.toggles.get_first_child()
        while child is not None:
            if child.get_label() == name:
                child.set_active(shown)
            child = child.get_next_sibling()

    def scene_for(self, width: float, height: float) -> charts.Scene:
        scene = charts.layout(self.definition, self.dataset, width, height, self.hidden, self.telemetry, self.compact, self.step_limit, self.checkpoints)
        theme = getattr(self.window, "theme", None)
        manager = Adw.StyleManager.get_default()
        if theme is None:
            return scene
        return themed(scene, self.definition, theme.colors, manager.get_dark(), manager.get_high_contrast())

    def _draw(self, _area, cr, width: int, height: int) -> None:
        self.scene = self.scene_for(width, height)
        paint(cr, self.scene)
        wanted = int(math.ceil(self.scene.height))
        if wanted > height + 1:
            GLib.idle_add(lambda: (self.area.set_content_height(wanted), False)[1])

    def _tooltip(self, _widget, x: int, y: int, _keyboard: bool, tooltip: Gtk.Tooltip) -> bool:
        tip = hit(self.scene, x, y)
        if not tip:
            return False
        tooltip.set_text(tip)
        return True

    def _zoom(self, scale: float) -> None:
        self.zoom = scale
        if scale == 1:
            self.area.set_content_width(0)
            self.area.set_content_height(self.plot_height)
        else:
            self.area.set_content_width(int(max(280 if self.compact else 640, self.scroll.get_width()) * scale))
            self.area.set_content_height(int(max(100, self.plot_height) * scale))
        self.area.queue_draw()

    # ---- export

    def export(self, svg: bool) -> None:
        if not self.dataset.valid or self.scene is None:
            self.caption.set_text("Resolve chart mappings before exporting.")
            return
        dialog = Gtk.FileDialog(title="Export chart", initial_name="chart.svg" if svg else "chart.png")

        def picked(d, result) -> None:
            try:
                chosen = d.save_finish(result)
            except GLib.Error:
                return
            if chosen is not None and chosen.get_path():
                self.export_to(chosen.get_path(), svg)
        dialog.save(self.get_root(), None, picked)

    def export_to(self, path: str, svg: bool) -> None:
        try:
            # Reports keep their annotations even when the pane on screen uses compact axes.
            width = self.scene.width if self.scene else self.area.get_width()
            height = self.scene.height if self.scene else self.area.get_height()
            scene = self.scene_for(max(1000, width), max(500, height))
            if svg:
                Path(path).write_text(scene.svg(), encoding="utf-8")
            else:
                render_png(scene, path)
            self.caption.set_text("Exported " + Path(path).name + " · visible series · loaded rows only")
        except (OSError, cairo.Error) as error:
            self.caption.set_text(f"Export failed: {error}")
