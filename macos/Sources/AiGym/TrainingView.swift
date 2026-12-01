import AiGymCore
import Charts
import SwiftUI

/// Training lab: configure a LoRA run, check setup, train with stop-at-checkpoint and resume, then compare.
struct TrainingView: View {
    enum Tab: String, CaseIterable { case configure = "Configure", run = "Run", history = "History" }
    static let compute: [(String, String)] = [("CPU", "cpu"), ("GPU · NVIDIA CUDA", "cuda"), ("GPU · AMD ROCm", "rocm"), ("GPU · Intel XPU", "xpu")]

    @EnvironmentObject var model: AppModel
    @Environment(\.gym) var gym
    @State private var tab = Tab.configure
    @State private var notice: Notice?
    @State private var bundles: [(name: String, path: String)] = []
    @State private var bases: [LocalModel] = []
    @State private var bundlePath = ""
    @State private var basePath = ""
    @State private var python = ""
    @State private var preset = 0
    @State private var steps = 20
    @State private var sequence = 512
    @State private var rank = 8
    @State private var device = 0
    @State private var busy: String?
    @State private var checkProgress = ""
    @State private var run: String?
    @State private var evidence: TrainingEvidence?
    @State private var live = ""
    @State private var runs: [TrainingRunItem] = []

    var body: some View {
        Page("Training lab", "Prepare, run and evaluate local LoRA adapters.", actions: { Button("New run") { run = nil; tab = .configure } }) {
            NoticeBar(notice: $notice)
            Picker("View", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().frame(width: 320)
            switch tab {
            case .configure: configure
            case .run: runView
            case .history: history
            }
        }
        .task(id: model.revision) { refresh() }
        .onChange(of: model.openRun) { _, id in if let id { open(id); model.openRun = nil } }
        .onAppear { if let id = model.openRun { open(id); model.openRun = nil } }
    }

    var configure: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 16) {
                Card {
                    Heading("Run inputs", size: 20)
                    Text("Reviewed dataset bundle")
                    Picker("Bundle", selection: $bundlePath) {
                        if bundles.isEmpty { Text("No exported bundles yet").tag("") }
                        ForEach(Array(bundles.enumerated()), id: \.offset) { Text($0.element.name).tag($0.element.path) }
                    }.labelsHidden()
                    HStack {
                        TextField("Training bundle folder", text: $bundlePath)
                        Button("Choose…") { if let url = chooseFolder("Choose a training bundle") { bundlePath = url.path } }
                        Button("Open Datasets") { model.go(.datasets) }
                    }
                    Text("Local Transformers base model")
                    Picker("Base", selection: $basePath) {
                        if bases.isEmpty { Text("No local Transformers models found").tag("") }
                        ForEach(bases) { Text($0.name).tag($0.path) }
                    }.labelsHidden()
                    HStack {
                        TextField("Base model folder (config.json and safetensors)", text: $basePath)
                        Button("Choose…") { if let url = chooseFolder("Choose the base model folder") { basePath = url.path } }
                    }
                    Text("Python runtime")
                    TextField("Python with torch, transformers and peft", text: $python)
                }
                Card {
                    Heading("Training recipe", size: 20)
                    Picker("Preset", selection: $preset) {
                        ForEach(Array(Training.presets.enumerated()), id: \.offset) { Text($0.element.name).tag($0.offset) }
                        Text("Custom settings").tag(Training.presets.count)
                    }
                    .onChange(of: preset) { _, value in
                        if value < Training.presets.count { steps = Training.presets[value].steps; sequence = Training.presets[value].sequence; rank = Training.presets[value].rank }
                    }
                    Stepper("Optimizer steps: \(steps)", value: Binding(get: { steps }, set: { steps = $0; preset = Training.presets.count }), in: 1...100000)
                    Stepper("Sequence length: \(sequence) tokens", value: Binding(get: { sequence }, set: { sequence = $0; preset = Training.presets.count }), in: 16...4096, step: 16)
                    Stepper("LoRA rank: \(rank)", value: Binding(get: { rank }, set: { rank = $0; preset = Training.presets.count }), in: 1...64)
                    Picker("Compute", selection: $device) { ForEach(Array(Self.compute.enumerated()), id: \.offset) { Text($0.element.0).tag($0.offset) } }
                    Muted("\(steps) optimizer steps · \(sequence) tokens · rank \(rank). Apple GPUs (MPS) are not qualified for training yet; CPU works on every Mac.", small: true)
                }
                .frame(width: 330)
            }
            HStack {
                Button("Check setup") { checkSetup() }.buttonStyle(.borderedProminent).disabled(busy != nil)
                if busy == "check" { Button("Cancel") { model.training.stop() } }
                Muted(checkProgress)
                Spacer()
                if busy == "check" { Pose(moment: "training.checking", width: 117) }
            }
        }
    }

    @ViewBuilder
    var runView: some View {
        if let run, let evidence {
            let state = evidence.status["state"]?.string ?? "Unknown"
            let running = busy == "train"
            VStack(spacing: 14) {
                Card {
                    HStack(spacing: 12) {
                        Pose(moment: Brand.trainingMoment(state), width: 84)
                        VStack(alignment: .leading, spacing: 4) {
                            Heading("Training run \(run.prefix(8))", size: 20)
                            HStack {
                                Pill(state == "Interrupted" ? "Paused" : state, color: gym.tone(state))
                                if let step = evidence.status["step"]?.int, let total = evidence.status["total"]?.int { Muted("Step \(step) of \(total)", small: true) }
                            }
                        }
                        Spacer()
                        if !running && state != "Completed" {
                            Button(state == "Ready" ? "Start training" : "Resume training") { start(run) }
                                .buttonStyle(.borderedProminent).disabled(!Training.resumable(run) || busy != nil)
                        }
                        if running { Button(model.training.stopRequested != nil ? "Saving checkpoint…" : "Stop at checkpoint") { model.training.stop() }.disabled(model.training.stopRequested != nil) }
                        Button("Serve adapter") { serve(run, compare: false) }.disabled(!evidence.servable || busy != nil)
                    }
                    if let step = evidence.status["step"]?.int, let total = evidence.status["total"]?.int, total > 0 {
                        ProgressView(value: Double(step), total: Double(total))
                    }
                    Muted(evidence.status["error"]?.string ?? (live.isEmpty ? Training.liveLine(evidence.status) : live))
                    if !evidence.servable && !running { Muted("Serve adapter becomes available once this run has written its adapter.", small: true) }
                }
                if evidence.servable {
                    Hero {
                        HStack {
                            VStack(alignment: .leading, spacing: 8) {
                                Heading("Adapter results", size: 22)
                                Muted("The trained adapter is saved with its identity and file hashes. Serve it beside its base model, then compare it on held-out prompts.")
                                Button("Compare on held-out prompts") { serve(run, compare: true) }.buttonStyle(.borderedProminent).disabled(busy != nil)
                            }
                            Pose(moment: "training.result", width: 184)
                        }
                    }
                }
                if evidence.metrics.isEmpty {
                    Muted("No optimizer steps recorded for this run yet. The loss chart appears after the first step.")
                } else {
                    ZStack(alignment: .topTrailing) {
                        Card {
                            Heading("Loss per optimizer step", size: 16)
                            Chart {
                                ForEach(Array(evidence.metrics.enumerated()), id: \.offset) { _, point in
                                    LineMark(x: .value("Step", point.step), y: .value("Loss", point.loss), series: .value("Series", "Training loss")).foregroundStyle(gym.accent)
                                }
                                ForEach(Array(evidence.validations.enumerated()), id: \.offset) { _, point in
                                    LineMark(x: .value("Step", point.step), y: .value("Loss", point.loss), series: .value("Series", "Held-out loss"))
                                        .foregroundStyle(gym.heldOut).lineStyle(StrokeStyle(lineWidth: 2, dash: [6, 4]))
                                }
                            }
                            .chartYScale(domain: .automatic(includesZero: false))
                            .frame(height: 250)
                            HStack {
                                Tile(caption: "Latest training loss", value: evidence.metrics.last.map { String(format: "%.4f", $0.loss) } ?? "—")
                                Tile(caption: "Latest held-out loss", value: evidence.validations.last.map { String(format: "%.4f", $0.loss) } ?? "—")
                                Tile(caption: "Latest checkpoint", value: evidence.latest?["step"]?.int.map { "Step \($0)" } ?? "—")
                            }
                        }
                        .padding(.top, 60)
                        Pose(moment: "training.chart", width: 135).padding(.trailing, 16)
                    }
                }
                Card {
                    Heading("Run activity")
                    if evidence.checkpoints.isEmpty { Muted("No committed checkpoints yet.") }
                    ForEach(Array(evidence.checkpoints.enumerated()), id: \.offset) { _, checkpoint in
                        HStack {
                            Pill(checkpoint.step != nil ? "Committed" : "Metadata unavailable", color: checkpoint.step != nil ? gym.success : gym.warning)
                            Text(checkpoint.step.map { "\(checkpoint.name) · step \($0)" } ?? checkpoint.name)
                        }
                    }
                }
            }
        } else {
            Card { EmptyState(moment: "training.empty", title: "No training runs yet", detail: "Fill in the inputs, then choose Check setup. A prepared run can be started, stopped at a checkpoint and resumed later.") }
        }
    }

    var history: some View {
        Card {
            Heading("Run history", size: 20)
            Muted("Every retained run, newest first. Paused runs resume from their latest committed checkpoint.")
            ForEach(runs) { item in
                Button { open(item.id) } label: {
                    HStack {
                        Text("\(item.id.prefix(8)) · \(item.shownState)\(item.base.isEmpty ? "" : " · \(item.base)") · \(item.modified.formatted(date: .abbreviated, time: .shortened))")
                        Spacer()
                        Pill(item.shownState, color: gym.tone(item.state))
                    }
                    .padding(8).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    func refresh() {
        runs = Training.listRuns()
        if python.isEmpty { python = Models.python() ?? "" }
        runInBackground({ (Training.rememberedBundles(), Models.scan(Models.roots()).filter { !$0.isGGUF && $0.task == "Chat" && !$0.format.contains("GPTQ") && !$0.format.contains("AWQ") }) }, done: { result in
            bundles = result.0
            bases = result.1
            if bundlePath.isEmpty { bundlePath = bundles.first?.path ?? "" }
            if basePath.isEmpty { basePath = bases.first?.path ?? "" }
        }, failed: { _ in })
        if run == nil, let latest = runs.first { run = latest.id }
        if let run { evidence = Training.evidence(run) }
    }

    func open(_ id: String) {
        run = id
        evidence = Training.evidence(id)
        live = ""
        tab = .run
    }

    func checkSetup() {
        let backend = Self.compute[device].1
        let (py, base, bundle, s, q, r) = (python, basePath, bundlePath, steps, sequence, rank)
        do { try TrainingSpec(base: base, bundle: bundle, output: "/").validate() } catch { notice = Notice(text: describe(error), tone: .error); return }
        busy = "check"
        let operation = model.training
        runInBackground({ () -> String in
            var deviceName: String?
            var resolved = backend
            if backend != "cpu" {
                let probe = Probe.run(python: py, backend: backend)
                if let error = probe["Error"]?.string { throw LabError("\(error) Choose CPU, or fix the GPU setup and check again.") }
                resolved = probe["Device"]?.string ?? backend
                deviceName = probe["DeviceName"]?.string
            }
            return try operation.prepare(python: py, base: base, bundle: bundle, steps: s, sequence: q, rank: r, device: resolved, deviceName: deviceName) { status in
                Task { @MainActor in checkProgress = Training.liveLine(status) }
            }
        }, done: { id in
            busy = nil
            checkProgress = ""
            notice = Notice(text: "Setup checks passed. Review the run plan, then choose Start training.", tone: .success)
            open(id)
            model.changed()
        }, failed: { error in
            busy = nil
            checkProgress = ""
            notice = Notice(text: describe(error), tone: .error)
        })
    }

    func start(_ id: String) {
        busy = "train"
        let operation = model.training
        runInBackground({ try operation.start(id) { status in
            Task { @MainActor in
                evidence = Training.evidence(id)
                live = Training.liveLine(status)
                model.status = "Training \(id.prefix(8)) · \(live)"
            }
        } }, done: {
            busy = nil
            model.status = ""
            notice = Notice(text: "Training completed. The adapter is ready to serve and compare.", tone: .success)
            open(id)
            model.changed()
        }, failed: { error in
            busy = nil
            model.status = ""
            notice = Notice(text: error is Training.Stopped ? "Training stopped at a checkpoint. Committed checkpoints are kept; choose Resume training to continue from the latest one." : describe(error),
                            tone: error is Training.Stopped ? .info : .error)
            open(id)
            model.changed()
        })
    }

    func serve(_ id: String, compare: Bool) {
        busy = "serve"
        let serving = model.serving
        runInBackground({ try serving.serveAdapter(runId: id, cancelled: Cancellation()) { text in Task { @MainActor in live = text } } }, done: { server in
            busy = nil
            model.changed()
            notice = Notice(text: "The adapter is running as \(server.connection.displayName). It is saved as a connection for Compare models and Agent lab.", tone: .success)
            if compare { model.compareCandidate = server.connection.id; model.go(.compare) }
        }, failed: { error in
            busy = nil
            notice = Notice(text: describe(error), tone: .error)
        })
    }
}

/// Check-PythonRuntime.py: confirms PyTorch can train on the chosen backend before any model loads.
enum Probe {
    static func run(python: String, backend: String) -> JSON {
        let result = Store.url("runtime-setup/probe-\(UUID().uuidString).json")
        try? FileManager.default.createDirectory(at: result.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: result) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = [Training.runtimeDir.appendingPathComponent("Check-PythonRuntime.py").path, "--backend", backend, "--training", "--allow-sole-device", "--result", result.path]
        process.currentDirectoryURL = Training.runtimeDir
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run(); process.waitUntilExit() } catch { return .object([("Error", .string("The compute check could not start: \(error)"))]) }
        return ((try? Store.readJSON(result)) ?? nil) ?? .object([("Error", "The compute check did not finish.")])
    }
}
