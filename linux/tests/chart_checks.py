"""Checks for the Datasets, Training lab and Compare parity work: charts, the training evidence, Compare setup help
and dropped files. No network and no display.

    python3 linux/tests/chart_checks.py
"""
from __future__ import annotations

import json
import os
import sys
import tempfile
import xml.dom.minidom
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
sys.path.insert(0, str(HERE.parent))
scratch = tempfile.TemporaryDirectory()
os.environ["AIGYM_DATA_HOME"] = scratch.name

import cairo  # noqa: E402

from aigym import charts, datasets, store, training  # noqa: E402

checks = 0


def check(ok: bool, name: str) -> None:
    global checks
    if not ok:
        raise SystemExit("FAIL " + name)
    print("PASS " + name)
    checks += 1


def loss_scene(hidden=None, checkpoints=None, limit=40):
    table = charts.Table(["step", "training loss", "held-out loss"], [[s, 2.0 / s, (2.2 / s if s % 2 == 0 else None)] for s in range(1, 13)])
    definition = charts.Definition(kind="Line", x="step", values=("training loss", "held-out loss"), aggregate="Raw", axis="Numeric",
                                   title="Loss per optimizer step", palette="Gym")
    data = charts.build(table, definition)
    return data, charts.layout(definition, data, 600, 230, hidden, True, True, limit, checkpoints)


def chart_model() -> None:
    data, scene = loss_scene(checkpoints={4, 12})
    check(data.valid and data.axis == "Numeric" and [s.name for s in data.series] == ["training loss", "held-out loss"], "loss table builds two numeric series")
    check(sum(1 for p in data.series[1].points if p.y is None) == 6, "held-out gaps stay as missing values")
    marks = scene.marks
    squares = [m for m in marks if m.kind == "Rect" and m.tip.startswith("Checkpoint · ")]
    check(len(squares) == 2 and squares[0].tip == "Checkpoint · training loss · 4: 0.5", "checkpoint steps are drawn as squares with their own tip")
    dots = [m for m in marks if m.kind == "Dot"]
    check(len(dots) == 10 + 6 and all(m.tip for m in dots), "every other observation is a dot with a tooltip")
    lines = [m for m in marks if m.kind == "Line" and m.color in charts.GYM]
    check(len(lines) == 2 and not lines[0].dashed and lines[1].dashed, "held-out loss is one dashed line across its gaps")
    ticks = [m.text for m in marks if m.kind == "Text" and m.size == 11]
    check(ticks == ["0", "10", "20", "30", "40"], "a step limit puts 0 to the run's total steps on the x axis")
    _data, hidden = loss_scene(hidden={"held-out loss"})
    check(not any(m.kind == "Line" and m.dashed for m in hidden.marks), "a hidden series is not drawn")
    _data, legend = loss_scene()
    check(any(m.text == "● training loss" for m in legend.marks), "the legend names each series")
    _data, none = loss_scene(hidden={"held-out loss", "training loss"})
    check(any(m.text == "All series hidden. Enable a series above." for m in none.marks), "hiding every series says how to get them back")

    latency = charts.Table(["example", "baseline", "candidate"], [["1", 820.0, 640.0], ["2", 900.0, None], ["3", 700.0, 710.0]])
    bars = charts.Definition(kind="Bar", x="example", values=("baseline", "candidate"), aggregate="Sum", axis="Category", sort="Result order",
                             title="Client latency per held-out example", unit="ms", palette="Gym")
    data = charts.build(latency, bars)
    scene = charts.layout(bars, data, 600, 240, None, True, True)
    rects = [m for m in scene.marks if m.kind == "Rect"]
    check(len(rects) == 5 and rects[0].tip == "baseline · 1: 820 ms", "latency bars per example, with the unit in the tooltip")
    check([p.label for p in data.series[0].points] == ["1", "2", "3"], "result order keeps the examples in order")

    for kind in charts.KINDS:
        definition = charts.Definition(kind=kind, x="example", values=("baseline",) if kind == "Donut" else ("baseline", "candidate"),
                                       aggregate="Raw" if kind == "Scatter" else "Sum", axis="Numeric" if kind == "Scatter" else "Auto")
        table = latency if kind != "Scatter" else charts.Table(["example", "baseline", "candidate"], [[1, 820.0, 640.0], [2, 900.0, 700.0]])
        built = charts.build(table, definition)
        out = charts.layout(definition, built, 700, 300)
        check(built.valid and len(out.marks) > 3, f"{kind} draws")
    check(charts.build(latency, charts.Definition(kind="Scatter", x="example", values=("baseline",))).message
          == "Scatter requires Raw aggregation to preserve individual observations.", "scatter needs raw values, in Windows' words")
    check(charts.build(latency, charts.Definition(kind="Bar", x="missing", values=("baseline",))).message
          == "Missing columns: missing. Update the saved mappings.", "missing columns are named")
    check(charts.build(latency, charts.Definition(kind="Bar", x="example", values=())).message == "Select at least one value column.", "no value column")

    donut = charts.Definition(kind="Donut", x="example", values=("baseline",))
    scene = charts.layout(donut, charts.build(latency, donut), 700, 300)
    fill = next(m for m in scene.marks if m.kind == "Fill")
    commands = charts.path_commands(fill.path)
    check([c[0] for c in commands] == ["M", "A", "A", "L", "A", "A", "Z"], "donut slices are two arcs per ring")
    _m, x1, y1 = commands[0]
    _a, r, large, sweep, x2, y2 = commands[1]
    cx, cy, radius, *_ = charts.arc_center(x1, y1, r, large, sweep, x2, y2)
    check(abs(radius - r) < 1e-6 and abs(((x1 - cx) ** 2 + (y1 - cy) ** 2) ** .5 - r) < 1e-6, "an SVG arc is turned back into its circle")

    check(charts.number_text(0.5) == "0.5" and charts.number_text(2.0) == "2" and charts.number_text(1.23456) == "1.235", "numbers format as 0.###")
    check(charts.duration(12.5) == "12.5s" and charts.duration(200) == "3m 20s" and charts.duration(3900) == "1h 5m", "elapsed time formats as on Windows")
    check(charts.short_hash("a" * 8 + "b" * 50 + "c" * 6) == "aaaaaaaa…cccccc" and charts.short_hash("abc") == "abc", "short entity hash")


def chart_export() -> None:
    _data, scene = loss_scene(checkpoints={4})
    svg = scene.svg()
    document = xml.dom.minidom.parseString(svg)
    check(document.documentElement.tagName == "svg" and "Checkpoint · training loss · 4: 0.5" in svg, "SVG export is well formed and keeps tooltips as titles")
    check('stroke-dasharray="6 5"' in svg, "SVG export draws the held-out line dashed")
    light = scene.light_surface()
    check(light.background == "#FFFFFF" and any(m.color == "#006B58" for m in light.marks), "light surface maps the brand colours")

    from aigym.ui import chart_view
    folder = Path(scratch.name)
    chart_view.render_png(scene, str(folder / "chart.png"))
    surface = cairo.ImageSurface.create_from_png(str(folder / "chart.png"))
    check(surface.get_width() == 600 and surface.get_height() >= 230, "PNG export renders the scene at its size")
    data = surface.get_data()
    stride = surface.get_stride()
    square = next(m for m in scene.marks if m.tip.startswith("Checkpoint"))
    x, y = int(square.x + 4), int(square.y + 4)
    pixel = bytes(data[y * stride + x * 4: y * stride + x * 4 + 4])
    background = bytes(data[2 * stride + 2 * 4: 2 * stride + 2 * 4 + 4])
    check(pixel != background, "the checkpoint square is painted")
    _data, alone = loss_scene(hidden={"held-out loss"}, checkpoints={4})
    marker = next(m for m in alone.marks if m.tip.startswith("Checkpoint"))
    check(chart_view.hit(alone, marker.x + 4, marker.y + 4) == marker.tip, "hovering a checkpoint shows its tip")
    check(chart_view.hit(scene, 1, 1) == "", "empty space has no tooltip")
    donut = charts.Definition(kind="Donut", x="example", values=("v",))
    table = charts.Table(["example", "v"], [["a", 1.0], ["b", 3.0]])
    pie = charts.layout(donut, charts.build(table, donut), 700, 300)
    fills = [m for m in pie.marks if m.kind == "Fill"]
    probe = cairo.Context(cairo.ImageSurface(cairo.FORMAT_A8, 1, 1))
    chart_view._path(probe, fills[1].path)
    x1, y1, x2, y2 = probe.fill_extents()
    inside = next(((x, y) for x in range(int(x1), int(x2)) for y in range(int(y1), int(y2)) if probe.in_fill(x, y)), None)
    check(inside is not None and chart_view.hit(pie, *inside) == fills[1].tip and fills[1].tip == "b: 3 (75.0%)", "hovering a donut slice shows its share")
    colors = {"muted": "#111111", "border": "#222222", "accent": "#333333", "heldOut": "#444444", "panel": "#555555", "ink": "#666666", "canvas": "#777777"}
    gym = chart_view.themed(scene, charts.Definition(palette="Gym"), colors, True)
    check(gym.background == "#555555" and any(m.color == "#333333" for m in gym.marks) and any(m.color == "#444444" for m in gym.marks),
          "the Gym palette follows the app's accent and held-out colours")
    contrast = chart_view.themed(scene, charts.Definition(palette="Gym"), colors, True, True)
    check(contrast.background == "#777777" and all(m.color != charts.GRID for m in contrast.marks), "high contrast draws axes in the window's ink")


def training_evidence() -> None:
    run_id = "6b1f1e5e-1111-4222-8333-444455556666"
    folder = training.run_folder(run_id)
    (folder / "checkpoint-2-a").mkdir(parents=True)
    (folder / "checkpoint-2-a" / "checkpoint.json").write_text(json.dumps({"step": 2}), encoding="utf-8")
    (folder / "checkpoint-3-b").mkdir()
    (folder / "checkpoint-3-b" / "checkpoint.json").write_text("{not json", encoding="utf-8")
    (folder / "config.json").write_text(training.Spec(Base="/models/Qwen2.5-0.5B-Instruct", Bundle=str(folder / "bundle"), Output=str(folder), Steps=4).serialize(), encoding="utf-8")
    (folder / "status.json").write_text(json.dumps({"state": "Completed", "step": 4, "elapsedSeconds": 75}), encoding="utf-8")
    (folder / "events.jsonl").write_text("\n".join(json.dumps(e) for e in [
        {"event": "optimizer", "step": 1, "loss": 2.0, "elapsedSeconds": 1}, {"event": "validation", "step": 2, "evaluationLoss": 1.7},
        {"event": "optimizer", "step": 2, "loss": 1.5, "elapsedSeconds": 3}]) + "\n", encoding="utf-8")
    e = training.evidence(run_id)
    states = {c.directory: (c.step, c.state) for c in e.checkpoints}
    check(states["checkpoint-2-a"] == (2, "Committed metadata observed") and states["checkpoint-3-b"][0] is None
          and states["checkpoint-3-b"][1].startswith("Metadata unavailable · "), "checkpoint rows carry their step and observed state")
    check(e.folder == str(folder) and all(c.saved > 0 for c in e.checkpoints), "evidence names its folder and when each checkpoint was saved")
    raw = e.to_json()
    check(list(raw) == ["Id", "Folder", "Status", "ValidationMetrics", "Checkpoints", "MetricsWindow", "Metrics", "Checkpoint"]
          and raw["Metrics"][1] == {"step": 2, "loss": 1.5, "elapsedSeconds": 3.0}, "raw evidence has the Windows evidence shape")
    json.dumps(raw)
    from aigym.ui import training_page
    table = training_page.loss_table(e)
    check(table.rows == [[1, 2.0, None], [2, 1.5, 1.7]], "the loss table has held-out loss only where it was measured")
    check(training_page.result_summary(e, "Completed", 4) == "4 optimizer steps completed. Training loss 1.5000. Held-out loss 1.7000 at step 2.",
          "results summary in Windows' words")
    check(training_page.result_summary(e, "Training", 2) == "Results appear when the adapter finishes training.", "results wait for a completed run")
    spec = training.read_spec(run_id)
    check(training_page.config_line(spec) == "Base Qwen2.5-0.5B-Instruct · bundle bundle · 4 steps · sequence 512 · rank 8 · learning rate 0.0002 · cpu · seed 3407",
          "run details line lists base, bundle, steps, sequence, rank, learning rate, device and seed")

    data = datasets.import_jsonl(REPO / "shared" / "fixtures" / "datasets" / "basic" / "input.jsonl")
    bundle = datasets.export(data, Path(scratch.name) / "ai-gym-bundle-test")
    check(training.bundle_id(str(bundle)) == data.id, "a bundle's manifest names its dataset, for Compare")
    check(training.bundle_id(str(Path(scratch.name) / "nothing")) is None, "a missing bundle has no dataset")
    run = training.new_run_id()
    check(len(run) == 36 and run != training.new_run_id(), "preflight chooses the run id before the probe starts")


def compare_and_datasets() -> None:
    from aigym.ui import compare_page, datasets_page
    why = compare_page.why_not
    check(why(False, False, 1, 1, False, True) == "Save at least two model connections to compare.", "setup help: two connections")
    check(why(False, False, 2, 0, False, True) == "Import a dataset first; its held-out examples are the prompts.", "setup help: a dataset")
    check(why(False, False, 2, 1, False, True) == "Choose a baseline, a candidate and a dataset.", "setup help: choose all three")
    check(why(False, False, 2, 1, True, False) == "Choose distinct baseline and candidate connections.", "setup help: distinct connections")
    check(why(True, True, 2, 1, True, True) == "Comparison in progress." and why(True, False, 2, 1, True, True) == "Another lab operation is active.", "setup help while busy")
    check(why(False, False, 2, 1, True, True) == "", "nothing blocks a complete setup")
    data = datasets.import_jsonl(REPO / "shared" / "fixtures" / "datasets" / "basic" / "input.jsonl")
    held = datasets.held_out(data)
    count = sum(1 for x in data.examples if x.entity in held)
    check(compare_page.dataset_fact(data) == f"{count:,} held-out examples from {len(held):,} entities · {min(10, count):,} will be sent to each model.",
          "held-out dataset fact")
    check(compare_page.finish_pill("stop") == ("finish · stop", "neutral") and compare_page.finish_pill("length") == ("finish · length", "warn")
          and compare_page.finish_pill(None) is None, "finish reason pill warns unless the model stopped")
    table = compare_page.latency_table([{"Milliseconds": 10}, {"Milliseconds": 30}], [{"Milliseconds": 12}])
    check(table.rows == [["1", 10.0, 12.0], ["2", 30.0, None]], "latency rows pair baseline and candidate per example")
    check(compare_page.prompt_title({"Prompt": [{"Role": "user", "Content": "x" * 100}]}, 1) == "x" * 75 + "…"
          and compare_page.prompt_title({"Prompt": None}, 3) == "Example 3", "prompt list titles")
    paths = ["/a/chat.jsonl", "/a/B.PARQUET", "/a/notes.txt", "/a/table.tsv", "/a/photo.png"]
    check(datasets_page.supported(paths) == ["/a/chat.jsonl", "/a/B.PARQUET", "/a/table.tsv"], "dropped files keep only JSONL, JSON, CSV, TSV or Parquet")
    check(datasets_page.DROP_WARNING == "Drop JSONL, JSON, CSV, TSV or Parquet files. Other file types are not imported.", "unsupported drop warning")


def main() -> None:
    store.root().mkdir(parents=True, exist_ok=True)
    chart_model()
    chart_export()
    training_evidence()
    compare_and_datasets()
    print(f"{checks} chart and lab checks passed")


if __name__ == "__main__":
    main()
