import AiGymCore
import Foundation

/// Datasets, Training lab and Compare models as Windows shows them: charts (ChartModel/ChartScene), the run summary,
/// Check setup's Python choice, Compare's setup help and evidence details, drag and drop and the screen hand-offs.
enum ParityBChecks {
    static func run(repo: URL, scratch: URL, check: (Bool, String) -> Void) throws {
        // Number formats.
        check(ChartFormat.n(1.5) == "1.5" && ChartFormat.n(2) == "2" && ChartFormat.n(0.12345) == "0.123" && ChartFormat.n(-0.0001) == "0", "chart numbers use 0.###")
        check(ChartFormat.g4(1.23456) == "1.235" && ChartFormat.g4(0) == "0" && ChartFormat.g4(2.5) == "2.5" && ChartFormat.g4(12346) == "1.235E+04"
              && ChartFormat.g4(0.000125) == "0.000125", "axis labels use G4")
        check(ChartFormat.n0(1234) == "1,234" && ChartFormat.n0(2.5) == "2", "counts use N0")

        // Loss chart: two series, held-out only where measured, checkpoint squares on the training series.
        let folder = Training.folder("7c2f1e5e-1111-4222-8333-444455556666")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"state": "Completed", "step": 4, "elapsedSeconds": 75.5}"#.utf8).write(to: folder.appendingPathComponent("status.json"))
        try Data([#"{"event": "optimizer", "step": 1, "loss": 2.0, "elapsedSeconds": 1}"#, #"{"event": "optimizer", "step": 2, "loss": 1.5, "elapsedSeconds": 2}"#,
                  #"{"event": "validation", "step": 2, "evaluationLoss": 1.7}"#, #"{"event": "optimizer", "step": 3, "loss": 1.25, "elapsedSeconds": 3}"#,
                  #"{"event": "optimizer", "step": 4, "loss": 1.0, "elapsedSeconds": 4}"#, #"{"event": "validation", "step": 4, "evaluationLoss": 1.2}"#].joined(separator: "\n").utf8)
            .write(to: folder.appendingPathComponent("events.jsonl"))
        let checkpoint = folder.appendingPathComponent("checkpoint-2")
        try FileManager.default.createDirectory(at: checkpoint, withIntermediateDirectories: true)
        try Data(#"{"step": 2}"#.utf8).write(to: checkpoint.appendingPathComponent("checkpoint.json"))
        let broken = folder.appendingPathComponent("checkpoint-3")
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: broken.appendingPathComponent("checkpoint.json"))
        var spec = TrainingSpec(base: "/models/Qwen2.5-0.5B-Instruct", bundle: "/bundles/ai-gym-bundle-support", output: folder.path, steps: 4)
        spec.learningRate = 0.0002
        let evidence = Training.evidence(folder.lastPathComponent)
        let summary = TrainingLab.summary(folder.lastPathComponent, evidence, spec: spec)
        check(summary.title == "Qwen2.5-0.5B Instruct" && TrainingLab.friendlyName("unsloth/Qwen3-4B-Q4_K_M") == "Qwen3 · 4B",
              "a run is titled with its model's friendly name")
        check(summary.config == "Base Qwen2.5-0.5B-Instruct · bundle ai-gym-bundle-support · 4 steps · sequence 512 · rank 8 · learning rate 0.0002 · cpu · seed 3407",
              "run details list base, bundle, steps, sequence, rank, learning rate, device and seed")
        check(summary.stepReadout == "4 / 4 optimizer steps" && summary.progress == 1, "the step readout and progress come from the run")
        check(summary.loss == .init(value: "1.0000", detail: "at step 4") && summary.heldOut == .init(value: "1.2000", detail: "at step 4")
              && summary.checkpoint == .init(value: "2", detail: "committed") && summary.elapsed.value == "1m 15s", "tiles show loss, held-out loss, checkpoint and elapsed time")
        check(summary.resultSummary == "4 optimizer steps completed. Training loss 1.0000. Held-out loss 1.2000 at step 4.", "Results summarise the completed run")
        check(summary.checkpoints.count == 2 && summary.checkpoints.contains { $0.title == "Checkpoint saved · step 2" && $0.saved.hasPrefix("Saved ") && $0.help == "checkpoint-2 · Committed metadata observed" }
              && summary.checkpoints.contains { $0.title == "Checkpoint details unavailable" && $0.help.hasPrefix("checkpoint-3 · Metadata unavailable") },
              "checkpoint rows show when they were saved, with folder and state")
        check(summary.folder == folder.path && summary.raw.contains("\"MetricsWindow\"") && summary.raw.contains("\"ValidationMetrics\"") && summary.raw.contains("\"Checkpoints\""),
              "raw evidence carries the evidence folder and Windows' property names")
        check(summary.chartCaption == "4 optimizer observations · 2 held-out measurements", "the loss chart caption counts observations")
        check(TrainingLab.duration(5.25).hasSuffix("s") && TrainingLab.duration(3_700) == "1h 1m" && TrainingLab.duration(12) == "12s", "durations read as Windows writes them")

        var loss = ChartState(TrainingLab.lossChart)
        loss.stepLimit = summary.total
        loss.checkpoints = summary.checkpointSteps
        let data = loss.dataset(summary.chartTable)
        check(data.valid && data.series.map(\.name) == ["training loss", "held-out loss"] && data.series[1].points.compactMap(\.y) == [1.7, 1.2], "the loss chart keeps held-out gaps")
        let scene = loss.scene(data, width: 700, height: 265)
        let marker = scene.marks.first { $0.tip == "Checkpoint · training loss · 2: 1.5" }
        check(marker != nil && marker!.w == 8 && marker!.kind == "Rect", "checkpoints are marked on the loss line")
        check(scene.marks.contains { $0.kind == "Line" && $0.dashed } && scene.marks.contains { $0.kind == "Dot" && $0.tip == "held-out loss · 4: 1.2" }, "held-out loss is dashed with per-point tooltips")
        check(["0", "1", "2", "3", "4"].allSatisfy { label in scene.marks.contains { $0.kind == "Text" && $0.text == label } }, "the step axis runs from 0 to the run's steps")
        check(scene.hit(marker!.x + 4, marker!.y + 4)?.tip == marker!.tip && scene.hit(1, 1) == nil, "hovering a point finds its tooltip")
        let svg = scene.svg()
        check(svg.hasPrefix("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"700\" height=\"265\"") && svg.contains("stroke-dasharray=\"6 5\"")
              && svg.contains("<title>Checkpoint · training loss · 2: 1.5</title>") && svg.hasSuffix("</svg>"), "SVG export writes the same marks with tooltips")
        let exported = loss.exportScene(data, width: 700, height: 265)
        check(exported.width == 1000 && exported.height == 500, "exports are at least 1000 by 500")
        let themed = scene.themed(loss.definition, dark: true, palette: ["panel": "#101010", "accent": "#00FF00", "heldOut": "#FFAA00", "muted": "#999999", "border": "#333333"])
        check(themed.background == "#101010" && themed.marks.contains { $0.color == "#00FF00" } && !themed.marks.contains { $0.color == "#76E4C0" }, "the Gym palette follows the app's colours")
        check(ChartScene(width: 10, height: 10, marks: [ChartMark("Text", 0, 0, 0, 0, "#DCE5EF", text: "a<b")]).svg().contains("a&lt;b"), "SVG text is escaped")

        loss.toggle("held-out loss")
        let hiddenScene = loss.scene(data, width: 700, height: 265)
        check(!hiddenScene.marks.contains { $0.dashed } && hiddenScene.marks.contains { $0.text == "○ held-out loss" }, "a hidden series is left out and shown as off in the legend")
        loss.toggle("training loss")
        check(loss.scene(data, width: 700, height: 265).marks.contains { $0.text == "All series hidden. Enable a series above." }, "hiding every series says so")
        loss.setKind("Area")
        check(loss.hidden.isEmpty && loss.scene(loss.dataset(summary.chartTable), width: 700, height: 265).marks.contains { $0.kind == "Fill" }, "changing the chart type shows every series again")
        loss.setKind("Bar")
        check(loss.scene(loss.dataset(summary.chartTable), width: 700, height: 265).marks.filter { $0.kind == "Rect" && !$0.tip.isEmpty }.count == 6, "a bar chart draws one bar per value")
        var scatter = ChartState(ChartDefinition(kind: "Line", x: "step", values: ["training loss"], aggregate: "Sum"))
        scatter.setKind("Scatter")
        check(scatter.definition.aggregate == "Raw" && scatter.definition.axis == "Numeric", "Scatter switches to raw values on a numeric axis")
        loss.setKind("Donut")
        check(loss.dataset(summary.chartTable).message == "Donut requires one aggregated measure and no series split.", "unsupported mappings explain themselves")
        var donut = ChartState(ChartDefinition(kind: "Donut", x: "example", values: ["baseline"], aggregate: "Sum", palette: "Gym"))
        donut.telemetry = false
        let table = ChartTable(columns: ["example", "baseline"], rows: [[.text("a"), .number(30)], [.text("b"), .number(10)]])
        let donutScene = donut.scene(donut.dataset(table), width: 700, height: 300)
        let slice = donutScene.marks.first { $0.kind == "Fill" }
        check(slice?.tip == "a: 30 (75.0%)" && slice!.pathData.contains("A ") && donutScene.marks.contains { $0.text == "Total 40" }, "donut slices are arcs with share tooltips")
        let ring = slice!.polyline, quarter = (ring.count - 2) / 4
        let inside = ((ring[quarter].0 + ring[3 * quarter + 1].0) / 2, (ring[quarter].1 + ring[3 * quarter + 1].1) / 2)
        check(donutScene.hit(inside.0, inside.1)?.tip == "a: 30 (75.0%)", "donut slices can be hovered")
        check(ChartState.zooms.map(\.label) == ["100%", "150%", "200%", "300%"] && { var s = loss; s.zoom = 2; return s.scale == 2 }(), "zoom offers 100% to 300%")

        // Training lab texts.
        check(TrainingLab.recipeLine(steps: 1000, sequence: 1024, rank: 8) == "1,000 optimizer steps · 1,024 tokens · rank 8", "the recipe line matches Windows")
        check(TrainingLab.Stage.allCases.map(\.rawValue) == ["Configure", "Preflight", "Run", "Results", "History"], "Training lab has Configure, Preflight, Run, Results and History")
        let base = scratch.appendingPathComponent("parity-base"), bundleFolder = scratch.appendingPathComponent("parity-bundle")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: base.appendingPathComponent("config.json"))
        let missing = TrainingLab.readiness(base: base.path, bundle: bundleFolder.path)
        check(missing.baseReady && !missing.bundleReady && missing.lines == ["Checking Python and the selected compute device", "Transformers model selected", "Choose an exported training bundle."],
              "readiness checks list Python and device, model and bundle")
        check(TrainingLab.preflightOutcome(ready: true, sameDraft: true) == "Preflight passed. No optimizer steps have run."
              && TrainingLab.preflightOutcome(ready: true, sameDraft: false) == "The inputs changed during preflight. Recheck the current draft."
              && TrainingLab.preflightOutcome(ready: false, sameDraft: true) == "Preflight did not pass. Review the reported issue.", "preflight reports its outcome")
        check(TrainingLab.canStartPrepared(prepared: "a", selected: "a", state: "Ready", busy: false) && !TrainingLab.canStartPrepared(prepared: nil, selected: "a", state: "Ready", busy: false),
              "Start training on Preflight needs the run this draft checked")
        check(TrainingLab.actionReason(busy: true, running: false, serving: true, hasRun: true, servable: true) == "Starting the adapter. Cancel serving stops it."
              && TrainingLab.actionReason(busy: false, running: false, serving: false, hasRun: true, servable: false) == "Serve adapter becomes available once this run has written its adapter.",
              "the run explains its disabled actions")
        check(TrainingLab.compute.map(\.backend) == ["mps", "cpu"] && TrainingLab.defaultCompute(gpuAvailable: false) == 1 && TrainingLab.defaultCompute(gpuAvailable: true) == 0,
              "Compute offers Apple Metal first and CPU when there is no usable GPU")

        // Check setup prepares Python itself with the chosen backend.
        if case let .offerCpu(title, detail, confirm)? = try? TrainingPython.resolve(backend: "mps", custom: "", gpuAvailable: false, progress: { _ in }, cancel: nil) {
            check(title == "Check this training run on CPU?" && detail.hasPrefix("CPU training uses system RAM and may take longer.\n\n") && confirm == "Check on CPU",
                  "without a usable GPU Check setup offers CPU")
        } else { check(false, "without a usable GPU Check setup offers CPU") }
        check(TrainingPython.installDetail(display: "GPU · Apple Metal (MPS)", cpu: false, customError: "bad") == "Install an isolated Python environment for GPU · Apple Metal (MPS). AI Gym downloads PyTorch and its GPU libraries. This can require several GB. When setup passes, AI Gym will check the training run.\n\nSelected Python check: bad",
              "installing Python for Check setup is explained first")
        var messages: [String] = []
        let custom = (try? TrainingPython.resolve(backend: "mps", custom: "/usr/bin/env", gpuAvailable: true, progress: { messages.append($0) }, cancel: nil))
        check(messages.first == "Checking the selected Python environment for Apple Metal (MPS)…", "a chosen Python is checked with the chosen backend")
        switch custom {
        case .install(let recipe, _, let detail, _, let alternative)?: check(recipe.backend == "mps" && alternative == "Use CPU" && detail.contains("Selected Python check:"), "an unusable Python leads to installing AI Gym's for MPS")
        case .offerCpu?: check(true, "an unusable Python on a Mac without managed PyTorch offers CPU")
        default: check(false, "an unusable chosen Python is not used")
        }

        // Compare models.
        check(CompareLab.setupReason(busy: false, comparing: false, connections: 1, datasets: 1, baseline: "a", candidate: nil, dataset: "d") == "Save at least two model connections to compare."
              && CompareLab.setupReason(busy: false, comparing: false, connections: 2, datasets: 0, baseline: "a", candidate: "b", dataset: nil) == "Import a dataset first; its held-out examples are the prompts."
              && CompareLab.setupReason(busy: false, comparing: false, connections: 2, datasets: 1, baseline: "a", candidate: "a", dataset: "d") == "Choose distinct baseline and candidate connections."
              && CompareLab.setupReason(busy: false, comparing: false, connections: 2, datasets: 1, baseline: "a", candidate: "b", dataset: "d") == "",
              "Compare says why it cannot run yet")
        check(CompareLab.showSetupLinks(busy: false, connections: 1, datasets: 1) && !CompareLab.showSetupLinks(busy: false, connections: 2, datasets: 1), "setup links appear while something is missing")
        let examples = (0..<30).map { Example(entity: "e\($0 % 12)", messages: [Message(role: "user", content: "q\($0)"), Message(role: "assistant", content: "a\($0)")]) }
        let dataset = Dataset(id: "5b1f1e5e-1111-4222-8333-444455556666", name: "parity", imported: Date(), importedText: nil, sourceHash: "AB", examples: examples, contentHash: Datasets.contentHash(examples))
        let held = Datasets.heldOut(dataset)
        let heldCount = examples.filter { held.contains($0.entity) }.count
        check(CompareLab.datasetFact(dataset) == "\(heldCount) held-out examples from \(held.count) entities · \(min(10, heldCount)) will be sent to each model.", "the dataset fact counts held-out prompts")
        check(CompareLab.entity("0123456789ABCDEF0123456789ABCDEF") == ("entity 01234567…ABCDEF", "Entity SHA-256 · 0123456789ABCDEF0123456789ABCDEF"), "entity hashes are short with the full hash as tooltip")
        check(CompareLab.finish("length")! == ("finish · length", true) && CompareLab.finish("stop")! == ("finish · stop", false) && CompareLab.finish(nil) == nil, "a finish reason other than stop warns")
        let row: (Int, String) -> JSON = { ms, prompt in .object([("Milliseconds", .int(ms)), ("ExactMatch", .bool(ms == 100)), ("Prompt", .array([.object([("Role", "user"), ("Content", .string(prompt))])]))]) }
        let comparison = Evidence(url: scratch.appendingPathComponent("cmp.json"), data: .object([("State", "Completed"), ("Rows", .array([row(100, "hi"), row(250, ""), row(1200, String(repeating: "x", count: 90))]))]))
        let latency = CompareLab.latencyTable(comparison)
        check(latency.rows == [[.text("1"), .number(100), .number(250)], [.text("2"), .number(1200), .null]], "latency is charted per held-out example")
        let bars = ChartState(CompareLab.latencyChart).scene(ChartState(CompareLab.latencyChart).dataset(latency), width: 600, height: 280)
        check(bars.marks.filter { $0.kind == "Rect" }.map { $0.tip } == ["baseline · 1: 100 ms", "baseline · 2: 1200 ms", "candidate · 1: 250 ms"]
              && bars.marks.contains { $0.text == "Client latency per held-out example" }, "the latency chart shows baseline beside candidate in ms")
        check(CompareLab.median([row(100, ""), row(1200, "")]) == "650 ms" && CompareLab.matches([row(100, ""), row(250, "")]) == "1 / 2", "medians and exact matches read as Windows writes them")
        check(CompareLab.promptTitle(row(1, "hi"), 0) == "hi" && CompareLab.promptTitle(row(1, " "), 1) == "Example 2" && CompareLab.promptTitle(row(1, String(repeating: "x", count: 90)), 0).count == 76,
              "held-out prompts are listed by their question")
        check(CompareLab.waiting(Evidence(url: scratch.appendingPathComponent("none.json"), data: .object([("State", "Completed"), ("Rows", .array([]))]))) == false, "only a running comparison waits for answers")

        // Datasets: drag and drop and the hand-offs.
        let dropped = [URL(fileURLWithPath: "/tmp/a.JSONL"), URL(fileURLWithPath: "/tmp/b.parquet"), URL(fileURLWithPath: "/tmp/c.pdf")]
        check(DatasetDrop.accepted(dropped).map(\.lastPathComponent) == ["a.JSONL", "b.parquet"] && DatasetDrop.accepted([dropped[2]]).isEmpty
              && DatasetDrop.unsupported == "Drop JSONL, JSON, CSV, TSV or Parquet files. Other file types are not imported.", "dropped files are filtered and others are warned about")
        let bundle = try Datasets.export(dataset, to: scratch.appendingPathComponent("parity-handoff"))
        check(LabHandoff.bundleDataset(bundle.path) == dataset.id && LabHandoff.match(dataset.id.uppercased(), in: [dataset]) == dataset.id && LabHandoff.bundleDataset("/nowhere") == nil,
              "a run's bundle names its dataset for Compare")
        LabHandoff.trainingBundle = bundle.path
        check(LabHandoff.takeTrainingBundle() == bundle.path && LabHandoff.takeTrainingBundle() == nil, "Use in Training lab hands the bundle over once")
    }
}
