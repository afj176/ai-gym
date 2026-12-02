"""Charts: definitions, the data model and the drawn scene, ported from ChartModel.cs and ChartScene.cs.

A table is a list of column names and rows; None in a row is a missing value (DBNull on Windows). build() turns a
table and a definition into series; layout() turns those into marks (text, rectangles, dots, lines and fills) that
the chart view draws with Cairo and that export as SVG.
"""
from __future__ import annotations

import math
import re
from dataclasses import dataclass, field, replace
from datetime import datetime, timezone
from html import escape
from typing import Any, Iterable

KINDS = ("Bar", "Stacked bar", "Line", "Area", "Scatter", "Donut", "Big number")
AGGREGATES = ("Sum", "Average", "Count", "Raw")
AXES = ("Auto", "Category", "Numeric", "Time")
SORTS = ("X ascending", "X descending", "Result order")
PALETTES = ("Warm", "Ocean", "Gym")
WARM = ("#E1AC5F", "#65C8C1", "#A99AF2", "#ED8293", "#91C46D", "#65AFE6", "#E9C971", "#C49AB9")
# AI Gym brand series: bright accent first, then warm and cool companions that stay distinct on the raised surface.
GYM = ("#76E4C0", "#F2CC7A", "#A99AF2", "#ED8293", "#65AFE6", "#91C46D", "#C49AB9", "#E1AC5F")
OCEAN = ("#56B4E9", "#E69F00", "#009E73", "#CC79A7", "#F0E442", "#D55E00", "#88CCEE", "#AA4499")
INK, GRID = "#DCE5EF", "#384758"
LIGHT = {"#DCE5EF": "#182236", "#384758": "#DCE2E8", "#E1AC5F": "#B55D32", "#65C8C1": "#087F76", "#A99AF2": "#6950B4",
         "#ED8293": "#B7415C", "#91C46D": "#4D792D", "#65AFE6": "#176EA8", "#E9C971": "#82631B", "#C49AB9": "#87517B",
         "#F0E442": "#807400", "#88CCEE": "#28758F", "#76E4C0": "#006B58", "#F2CC7A": "#8A5A00", "#3F5C58": "#D5E2DD",
         "#E6F0EC": "#102C2B"}


@dataclass(frozen=True)
class Definition:
    """Mappings and presentation only; the rows are bound separately."""
    kind: str = "Bar"
    x: str = ""
    values: tuple[str, ...] = ()
    split: str = ""
    aggregate: str = "Sum"
    axis: str = "Auto"
    sort: str = "X ascending"
    title: str = "Chart"
    unit: str = ""
    palette: str = "Warm"
    legend: bool = True
    result_set: int = 0


@dataclass
class Table:
    columns: list[str]
    rows: list[list[Any]] = field(default_factory=list)


@dataclass(frozen=True)
class Datum:
    label: str
    x: float
    y: float | None


@dataclass(frozen=True)
class Series:
    name: str
    points: list[Datum]


@dataclass(frozen=True)
class Dataset:
    series: list[Series]
    axis: str
    message: str
    rows: int
    skipped: int = 0
    scope: str = ""

    @property
    def valid(self) -> bool:
        return not self.message


def number_text(n: float) -> str:
    """n.ToString("0.###", InvariantCulture)."""
    text = f"{n:.3f}".rstrip("0").rstrip(".")
    return "0" if text in ("-0", "") else text


def text(value: Any) -> str:
    """Convert.ToString(value, InvariantCulture)."""
    if value is None:
        return ""
    if isinstance(value, bool):
        return "True" if value else "False"
    if isinstance(value, float):
        if value.is_integer() and abs(value) < 1e15:
            return str(int(value))
        return repr(value)
    return str(value)


def number(value: Any) -> float | None:
    if value is None or isinstance(value, bool):
        return None
    try:
        result = float(text(value).strip())
    except ValueError:
        return None
    return result if math.isfinite(result) else None


def time_value(value: Any) -> float | None:
    """Milliseconds since 1970 for dates; ordinary numbers and categories are never read as dates."""
    if value is None:
        return None
    if isinstance(value, datetime):
        moment = value
    else:
        raw = text(value)
        if "-" not in raw and "/" not in raw:
            return None
        try:
            moment = datetime.fromisoformat(raw.replace("/", "-").replace("Z", "+00:00"))
        except ValueError:
            return None
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=timezone.utc)
    return moment.timestamp() * 1000


def _distinct(items: Iterable[Any]) -> list[Any]:
    return list(dict.fromkeys(items))


def build(table: Table, definition: Definition) -> Dataset:
    def error(message: str) -> Dataset:
        return Dataset([], "Category", message, len(table.rows))
    values = list(definition.values)
    big = definition.kind == "Big number"
    if definition.kind not in KINDS:
        return error("Choose a supported chart type.")
    if not values:
        return error("Select at least one value column.")
    required = _distinct(values + ([] if big else [definition.x]) + ([definition.split] if definition.split else []))
    missing = [c for c in required if c not in table.columns]
    if missing:
        return error("Missing columns: " + ", ".join(missing) + ". Update the saved mappings.")
    if definition.kind == "Scatter" and definition.aggregate != "Raw":
        return error("Scatter requires Raw aggregation to preserve individual observations.")
    if definition.kind == "Donut" and (len(values) != 1 or definition.split or definition.aggregate == "Raw"):
        return error("Donut requires one aggregated measure and no series split.")
    index = {name: i for i, name in enumerate(table.columns)}
    rows = table.rows

    def cell(r: list[Any], column: str) -> Any:
        return r[index[column]]
    x_values = [] if big else [cell(r, definition.x) for r in rows if cell(r, definition.x) is not None]
    if definition.axis == "Auto":
        axis = ("Numeric" if x_values and all(number(v) is not None for v in x_values)
                else "Time" if x_values and all(time_value(v) is not None for v in x_values) else "Category")
    else:
        axis = definition.axis
    if definition.kind == "Scatter" and axis != "Numeric":
        return error("Scatter requires a numeric X axis.")
    if not big and axis != "Category" and any((time_value(v) if axis == "Time" else number(v)) is None for v in x_values):
        return error("X contains values incompatible with the selected axis.")
    labels = _distinct(text(v) for v in x_values)
    if definition.sort != "Result order":
        labels = sorted(labels) if axis == "Category" else sorted(labels, key=lambda t: time_value(t) if axis == "Time" else float(t))
    if definition.sort == "X descending":
        labels.reverse()
    positions = {label: i for i, label in enumerate(labels)}

    def coordinate(label: str) -> float:
        return time_value(label) if axis == "Time" else float(label) if axis == "Numeric" else positions[label]  # type: ignore[return-value]

    def split_of(r: list[Any]) -> str | None:
        value = cell(r, definition.split)
        return None if value is None else text(value)
    splits = [""] if not definition.split else _distinct(split_of(r) for r in rows)
    if len(splits) * len(values) > 24:
        return error("More than 24 series. Filter the query or choose a lower-cardinality series column.")
    series: list[Series] = []
    skipped = 0
    for split in splits:
        for value in values:
            source = [r for r in rows if not definition.split or split_of(r) == split]
            name = value if not definition.split else value + " · " + (split if split is not None else "∅")
            points: list[Datum] = []

            def aggregate(group: list[list[Any]]) -> float | None:
                nonlocal skipped
                if definition.aggregate == "Count":
                    return float(len(group))
                numbers = []
                for r in group:
                    if cell(r, value) is None:
                        continue
                    n = number(cell(r, value))
                    if n is None:
                        skipped += 1
                    else:
                        numbers.append(n)
                if not numbers:
                    return None
                result = sum(v / len(numbers) for v in numbers) if definition.aggregate == "Average" else sum(numbers)
                return result if math.isfinite(result) else None
            if big:
                if definition.aggregate == "Raw":
                    return error("Big number requires Sum, Average or Count.")
                points.append(Datum(value, 0, aggregate(source)))
            elif definition.aggregate == "Raw":
                for r in source:
                    if cell(r, definition.x) is None:
                        continue
                    label = text(cell(r, definition.x))
                    y = None
                    if cell(r, value) is not None:
                        y = number(cell(r, value))
                        if y is None:
                            skipped += 1
                    points.append(Datum(label, coordinate(label), y))
                if definition.sort != "Result order":
                    points.sort(key=lambda p: p.x, reverse=definition.sort == "X descending")
            else:
                groups: dict[str, list[list[Any]]] = {}
                for r in source:
                    if cell(r, definition.x) is not None:
                        groups.setdefault(text(cell(r, definition.x)), []).append(r)
                for label in labels:
                    points.append(Datum(label, coordinate(label), aggregate(groups[label]) if label in groups else None))
            series.append(Series(name, points))
    if all(p.y is None for s in series for p in s.points):
        return error("No plottable values. NULL values are gaps; choose numeric measures or Count rows.")
    if definition.kind == "Stacked bar":
        totals: dict[float, list[float]] = {}
        for s in series:
            for p in s.points:
                totals.setdefault(p.x, []).append(p.y or 0)
        if any(not math.isfinite(sum(max(0, y) for y in ys)) or not math.isfinite(sum(min(0, y) for y in ys)) for ys in totals.values()):
            return error("Stacked totals exceed the numeric range. Rescale the query values.")
    if definition.kind == "Donut":
        ys = [p.y for p in series[0].points]
        if any(y is not None and y < 0 for y in ys) or sum(y or 0 for y in ys) <= 0:
            return error("Donut requires nonnegative values and a positive total.")
        if not math.isfinite(sum(y or 0 for y in ys)):
            return error("Donut total exceeds the numeric range. Rescale the query values.")
    if sum(len(s.points) for s in series) > 12000:
        return error("More than 12,000 plotted values. Aggregate or filter the query; no points were silently removed.")
    return Dataset(series, axis, "", len(rows), skipped)


# ---- the scene (ChartScene.cs)

@dataclass(frozen=True)
class Mark:
    kind: str  # Text, Rect, Dot, Line or Fill
    x: float
    y: float
    w: float
    h: float
    color: str
    text: str = ""
    path: str = ""
    tip: str = ""
    size: float = 12
    dashed: bool = False


@dataclass
class Scene:
    width: float
    height: float
    marks: list[Mark]
    background: str = "#17212d"

    def light_surface(self) -> "Scene":
        return Scene(self.width, self.height, [replace(m, color=LIGHT.get(m.color.upper(), m.color)) for m in self.marks], "#FFFFFF")

    def recolor(self, colors: dict[str, str], background: str) -> "Scene":
        return Scene(self.width, self.height, [replace(m, color=colors.get(m.color.upper(), m.color)) for m in self.marks], background)

    def svg(self) -> str:
        def e(s: str) -> str:
            return escape(s, quote=True).replace("&#x27;", "&apos;")
        n = number_text
        out = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{n(self.width)}" height="{n(self.height)}" viewBox="0 0 {n(self.width)} {n(self.height)}" role="img">'
               f'<rect width="100%" height="100%" fill="{e(self.background)}"/>']
        for m in self.marks:
            out.append("<g><title>" + e(m.tip) + "</title>")
            if m.kind == "Text":
                out.append(f'<text x="{n(m.x)}" y="{n(m.y + m.size)}" fill="{m.color}" font-family="Segoe UI,sans-serif" font-size="{n(m.size)}">{e(m.text)}</text>')
            elif m.kind == "Rect":
                out.append(f'<rect x="{n(m.x)}" y="{n(m.y)}" width="{n(m.w)}" height="{n(m.h)}" fill="{m.color}"/>')
            elif m.kind == "Dot":
                out.append(f'<ellipse cx="{n(m.x + m.w / 2)}" cy="{n(m.y + m.h / 2)}" rx="{n(m.w / 2)}" ry="{n(m.h / 2)}" fill="{m.color}"/>')
            elif m.kind == "Line":
                out.append(f'<path d="{m.path}" fill="none" stroke="{m.color}" stroke-width="2"' + (' stroke-dasharray="6 5"' if m.dashed else "") + "/>")
            else:
                out.append(f'<path d="{m.path}" fill="{m.color}" fill-opacity="0.7"/>')
            out.append("</g>")
        out.append("</svg>")
        return "".join(out)


def _fraction(value: float, low: float, high: float) -> float:
    if low == high:
        return .5
    span = high - low
    return (value - low) / span if math.isfinite(span) else (value / 2 - low / 2) / (high / 2 - low / 2)


def layout(definition: Definition, data: Dataset, width: float, height: float, hidden: set[str] | None = None, telemetry: bool = False,
           compact_surface: bool = False, step_limit: int | None = None, checkpoints: set[int] | None = None) -> Scene:
    hidden = hidden or set()
    width = max(280 if telemetry or compact_surface else 640, width)
    height = max(100, height)
    compact = not telemetry and height < 240 and definition.kind not in ("Big number", "Donut")
    if not compact:
        height = max(height, 200 + (math.ceil(len(data.series) / 3) * 24 if definition.legend else 0))
    if definition.kind == "Big number":
        height = max(height, 180 + math.ceil(len(data.series) / 3) * 100)
    marks: list[Mark] = []
    scene = Scene(width, height, marks)
    colors = OCEAN if definition.palette == "Ocean" else GYM if definition.palette == "Gym" else WARM

    def color(i: int) -> str:
        return colors[i % len(colors)]

    def label(value: str, x: float, y: float, size: float = 12, tone: str = INK) -> None:
        marks.append(Mark("Text", x, y, 0, 0, tone, value, size=size))
    n = number_text

    def p(x: float, y: float) -> str:
        return n(x) + "," + n(y)
    label(definition.title + (" · " + definition.unit if compact and definition.unit else ""), 24, 8 if telemetry else 2 if compact else 12,
          14 if telemetry else 12 if compact else 20)
    if not compact and not telemetry:
        label(f"{data.rows:,} visible loaded rows · {definition.aggregate}" + (" · " + definition.unit if definition.unit else ""), 24, 40)
    if data.scope and not telemetry:
        label(data.scope, 24, 20 if compact else 60, 10)
    if not data.valid:
        label(data.message, 24, 90)
        return scene
    series = [(s, i) for i, s in enumerate(data.series) if s.name not in hidden]
    if not series:
        label("All series hidden. Enable a series above.", 24, 90)
        return scene
    legend_height = math.ceil(len(data.series) / 3) * 24 if definition.legend and not compact else 0
    if definition.legend and not compact:
        for i, s in enumerate(data.series):
            label(("○ " if s.name in hidden else "● ") + s.name, 24 + i % 3 * (width - 48) / 3, (31 if telemetry else height - legend_height) + i // 3 * 24, 12, color(i))
    left = 62 if telemetry else 55 if compact else 90
    top = 38 + legend_height if telemetry else 44 if compact else 84
    w = width - left - 30
    h = max(24, height - top - (36 if telemetry else 26 if compact else 76) - (0 if telemetry else legend_height))

    def fmt(value: float) -> str:
        return n(value) + ("" if not definition.unit else " " + definition.unit)
    if definition.kind == "Big number":
        for i, (s, index) in enumerate(series):
            x, y = 24 + (i % 3) * (width - 48) / 3, 84 + i // 3 * 100
            label(s.name, x, y, 14, color(index))
            label(fmt(s.points[0].y) if s.points[0].y is not None else "∅", x, y + 24, 32)
        return scene
    if definition.kind == "Donut":
        points = [q for q in series[0][0].points if q.y is not None and q.y > 0]
        total = sum(q.y for q in points)  # type: ignore[misc]
        radius = min(w * .3, h * .48)
        inner, cx, cy, angle = radius * .58, left + w * .32, top + h / 2, -math.pi / 2
        for index, q in enumerate(points):
            end = angle + q.y / total * math.pi * 2  # type: ignore[operator]
            # Two arcs per ring also handle the single-category full circle.
            mid = (angle + end) / 2

            def at(r: float, a: float) -> str:
                return p(cx + r * math.cos(a), cy + r * math.sin(a))
            path = (f"M {at(radius, angle)} A {n(radius)},{n(radius)} 0 0 1 {at(radius, mid)} A {n(radius)},{n(radius)} 0 0 1 {at(radius, end)} "
                    f"L {at(inner, end)} A {n(inner)},{n(inner)} 0 0 0 {at(inner, mid)} A {n(inner)},{n(inner)} 0 0 0 {at(inner, angle)} Z")
            share = f"{q.y / total * 100:.1f}%"  # type: ignore[operator]
            marks.append(Mark("Fill", 0, 0, 0, 0, color(index), path=path, tip=f"{q.label}: {fmt(q.y)} ({share})"))  # type: ignore[arg-type]
            if index < max(1, int(h / 22)):
                label(f"{q.label}: {fmt(q.y)} ({share})", left + w * .65, top + index * 22, 12, color(index))  # type: ignore[arg-type]
            angle = end
        label("Total " + fmt(total), left, top + h + 8)
        return scene
    every = [q for s, _ in series for q in s.points]
    ys = [q.y for q in every if q.y is not None]
    if not ys:
        label("No values in visible series.", 24, 90)
        return scene
    low, high = min(0, min(ys)), max(0, max(ys))
    if definition.kind == "Stacked bar":
        totals: dict[float, list[float]] = {}
        for q in every:
            totals.setdefault(q.x, []).append(q.y or 0)
        low = min(0, min(sum(min(0, y) for y in g) for g in totals.values()))
        high = max(0, max(sum(max(0, y) for y in g) for g in totals.values()))
    if low == high:
        high = low + 1
    min_x, max_x = min(q.x for q in every), max(q.x for q in every)
    if min_x == max_x:
        min_x, max_x = min_x - .5, max_x + .5
    if step_limit is not None and step_limit > 0:
        min_x, max_x = 0, max(max_x, step_limit)
    descending = definition.sort == "X descending" and data.axis != "Category"

    def px_of(x: float) -> float:
        f = _fraction(x, min_x, max_x)
        return left + w * (.04 + .92 * (1 - f if descending else f))

    def py_of(y: float) -> float:
        return top + h * (1 - _fraction(y, low, high))
    intervals = 2 if compact else 4
    for i in range(intervals + 1):
        value = low * (1 - i / intervals) + high * (i / intervals)
        y = py_of(value)
        marks.append(Mark("Line", 0, 0, 0, 0, GRID, path=f"M {p(left, y)} L {p(left + w, y)}"))
        label(format(value, ".4G"), 8, y - 8, 12 if telemetry else 9 if compact else 11)
    # DistinctBy keeps the first point for each X.
    first: dict[float, Datum] = {}
    for q in every:
        first.setdefault(q.x, q)
    ticks = sorted(first.values(), key=lambda q: q.x)
    if step_limit is not None and step_limit > 0:
        for tick in _distinct(float(round(step_limit * i / 4)) for i in range(5)):
            label(f"{int(tick):,}", px_of(tick) - 13, top + h + 12, 11)
    else:
        stride = max(1, math.ceil(len(ticks) / 8))
        for i, q in enumerate(ticks):
            if i % stride:
                continue
            shown = (datetime.fromtimestamp(q.x / 1000, timezone.utc).strftime("%Y-%m-%d") if data.axis == "Time"
                     else q.label[:17] + "…" if len(q.label) > 18 else q.label)
            label(shown, px_of(q.x) - 24, top + h + 12, 11)
    spacing = min(abs(px_of(b.x) - px_of(a.x)) for a, b in zip(ticks, ticks[1:])) if len(ticks) > 1 else w * .5
    bar_width = max(.5, min(90, spacing * .72))
    positive: dict[float, float] = {}
    negative: dict[float, float] = {}
    visible = [index for _, index in series]
    for s, index in series:
        held_out = step_limit is not None and index == 1 and definition.kind == "Line"
        segment: list[tuple[float, float]] = []
        show_points = not telemetry or sum(1 for q in s.points if q.y is not None) <= 120

        def flush() -> None:
            if len(segment) < 2:
                segment.clear()
                return
            path = "M " + " L ".join(p(x, y) for x, y in segment)
            if definition.kind == "Area":
                marks.append(Mark("Fill", 0, 0, 0, 0, color(index), path=path + f" L {p(segment[-1][0], py_of(0))} L {p(segment[0][0], py_of(0))} Z"))
            marks.append(Mark("Line", 0, 0, 0, 0, color(index), path=path, dashed=held_out))
            segment.clear()
        for q in s.points:
            if q.y is None:
                if not held_out:
                    flush()
                continue
            value = q.y
            px, py = px_of(q.x), py_of(value)
            tip = f"{s.name} · {q.label}: {fmt(value)}"
            if definition.kind in ("Bar", "Stacked bar"):
                start, bw = 0.0, bar_width
                if definition.kind == "Stacked bar":
                    stack = positive if value >= 0 else negative
                    start = stack.get(q.x, 0.0)
                    stack[q.x] = start + value
                else:
                    bw /= len(series)
                    px += (visible.index(index) - (len(series) - 1) / 2) * bw
                marks.append(Mark("Rect", px - bw / 2, min(py_of(start), py_of(start + value)), bw, max(.5, abs(py_of(start) - py_of(start + value))),
                                  color(index), tip=tip))
            else:
                segment.append((px, py))
                # Keep every observation in the line path. Dense live series do not need thousands of point marks.
                if index == 0 and checkpoints is not None and int(q.x) in checkpoints:
                    marks.append(Mark("Rect", px - 4, py - 4, 8, 8, color(index), tip="Checkpoint · " + tip))
                elif show_points:
                    marks.append(Mark("Dot", px - 3, py - 3, 6, 6, color(index), tip=tip))
        if definition.kind in ("Line", "Area"):
            flush()
    return scene


# ---- reading a mark's path back for drawing (M, L, A and Z, as layout() writes them)

_TOKEN = re.compile(r"[MLAZ]|-?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?")


def path_commands(path: str) -> list[tuple]:
    """("M", x, y), ("L", x, y), ("A", r, large, sweep, x, y) and ("Z",)."""
    tokens = _TOKEN.findall(path)
    out: list[tuple] = []
    i = 0
    while i < len(tokens):
        command = tokens[i]
        i += 1
        if command in ("M", "L"):
            out.append((command, float(tokens[i]), float(tokens[i + 1])))
            i += 2
        elif command == "A":
            rx, _ry, _rotation, large, sweep, x, y = (float(t) for t in tokens[i:i + 7])
            out.append(("A", rx, int(large), int(sweep), x, y))
            i += 7
        elif command == "Z":
            out.append(("Z",))
    return out


def arc_center(x1: float, y1: float, r: float, large: int, sweep: int, x2: float, y2: float) -> tuple[float, float, float, float, float]:
    """SVG's endpoint arc to (cx, cy, r, start angle, end angle), for a circle with no rotation."""
    dx, dy = (x1 - x2) / 2, (y1 - y2) / 2
    if dx == 0 and dy == 0 or r == 0:
        return x1, y1, 0, 0, 0
    scale = (dx * dx + dy * dy) / (r * r)
    if scale > 1:
        r *= math.sqrt(scale)
    sign = -1 if large == sweep else 1
    numerator = r * r * r * r - r * r * dy * dy - r * r * dx * dx
    coef = sign * math.sqrt(max(0, numerator / (r * r * dy * dy + r * r * dx * dx)))
    cx = coef * dy + (x1 + x2) / 2
    cy = -coef * dx + (y1 + y2) / 2
    return cx, cy, r, math.atan2(y1 - cy, x1 - cx), math.atan2(y2 - cy, x2 - cx)


def duration(seconds: float) -> str:
    """MainWindow.Design.cs Duration: 1h 5m, 3m 20s or 12.5s."""
    total = max(0.0, seconds)
    if total >= 3600:
        return f"{int(total // 3600)}h {int(total % 3600 // 60)}m"
    if total >= 60:
        return f"{int(total % 3600 // 60)}m {int(total % 60)}s"
    return number_text(round(total, 1)) + "s"


def short_hash(value: str) -> str:
    return value[:8] + "…" + value[-6:] if len(value) > 16 else value
