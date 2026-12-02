import AiGymCore
import SwiftUI

/// Training lab (MainWindow.GymTraining.cs): Configure, Preflight, Run, Results and History. Check setup prepares Python
/// itself for the chosen backend, then probes the run; a prepared run can be started, stopped at a checkpoint and resumed.
/// TrainingLab and TrainingPython (AiGymCore) hold the texts and decisions; this view lays them out and runs the work.
struct TrainingView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.gym) var gym
    @State private var stage = TrainingLab.Stage.configure
    @State private var notice: Notice?
    // Configure.
    @State private var bundles: [(name: String, path: String)] = []
    @State private var bases: [LocalModel] = []
    @State private var bundlePath = ""
    @State private var basePath = ""
    @State private var python = ""
    @State private var preset = 0
    @State private var steps = 20
    @State private var sequence = 512
    @State private var rank = 8
    @State private var device = 1
    @State private var deviceChosen = false
    @State private var gpuAvailable = false
    @State private var browse = false
    @State private var advanced = false
    // Preflight.
    @State private var checks: [String] = []
    @State private var plan = TrainingLab.planEmpty
    @State private var checkProgress = ""
    @State private var prepared: String?
    @State private var draftRevision = 0
    @State private var checkCancel: Cancellation?
    @State private var choice: TrainingPython.Next?
    @State private var choiceRun: ((TrainingPython.Next?) -> Void)?
    // Run.
    @State private var busy: String?
    @State private var running: String?
    @State private var serving: Cancellation?
    @State private var selected: String?
    @State private var summary: TrainingLab.Summary?
    @State private var chart = ChartState(TrainingLab.lossChart)
    @State private var live = ""
    @State private var lastRead = Date.distantPast
    @State private var runs: [TrainingRunItem] = []
    @State private var raw = false
    @State private var details = false
    /// "Use in Training lab" opened this screen on Configure with its bundle filled in.
    @State private var handedBundle = false

    var body: some View {
        Page("Training lab", "Prepare, run and evaluate local LoRA adapters.", actions: { Button("New run") { newRun() } }) {
            NoticeBar(notice: $notice)
            Picker("View", selection: $stage) { ForEach(TrainingLab.Stage.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().frame(width: 480)
                // Shell: Ctrl+Tab between stages; Training's check, run and serving are the window's one lab operation
                // (Esc or closing cancels it); unreadable model settings are reported as Windows does.
                .cyclesViews($stage, through: TrainingLab.Stage.allCases)
                .onChange(of: busy) { _, kind in
                    if kind == nil { model.endOperation(model.gate.current) }
                    else if !model.operationActive { _ = model.beginOperation { checkCancel?.cancel(); serving?.cancel(); model.training.stop() } }
                }
                .onAppear { if let unreadable = Models.librarySettingsError() { notice = Notice(text: unreadable, tone: .warn) } }
            switch stage {
            case .configure: configure
            case .preflight: preflight
            case .run: runView
            case .results: results
            case .history: history
            }
        }
        .task(id: model.revision) { refresh() }
        .onChange(of: model.openRun) { _, id in if let id { open(id); model.openRun = nil } }
        .onAppear {
            if let bundle = LabHandoff.takeTrainingBundle() { bundlePath = bundle; handedBundle = true; stage = .configure }
            else if let id = model.openRun { open(id); model.openRun = nil }
            runInBackground({ TrainingLab.gpuAvailable() }, done: { available in
                gpuAvailable = available
                if !deviceChosen { device = TrainingLab.defaultCompute(gpuAvailable: available) }
            }, failed: { _ in })
        }
        // Add dataset counts tokens with Training lab's current base model and Python, as Windows does.
        .onChange(of: basePath, initial: true) { _, value in TrainingLabChoice.baseModel = value; invalidate() }
        .onChange(of: python, initial: true) { _, value in TrainingLabChoice.python = value; invalidate() }
        .onChange(of: bundlePath) { _, _ in invalidate() }
        .onChange(of: steps) { _, _ in invalidate() }
        .onChange(of: sequence) { _, _ in invalidate() }
        .onChange(of: rank) { _, _ in invalidate() }
        .onChange(of: device) { _, _ in invalidate() }
        .alert(choiceTitle, isPresented: Binding(get: { choice != nil }, set: { if !$0 { choice = nil } }), presenting: choice) { next in
            switch next {
            case let .install(_, _, _, confirm, alternative):
                Button(confirm) { answer(next) }
                if let alternative { Button(alternative) { answer(.offerCpu(title: "", detail: "", confirm: "")) } }
                Button("Cancel", role: .cancel) { answer(nil) }
            case let .offerCpu(_, _, confirm):
                Button(confirm) { answer(next) }
                Button("Cancel", role: .cancel) { answer(nil) }
            case .ready:
                Button("OK") { answer(nil) }
            }
        } message: { next in
            switch next {
            case let .install(_, _, detail, _, _): Text(detail)
            case let .offerCpu(_, detail, _): Text(detail)
            case .ready: Text("")
            }
        }
    }

    var choiceTitle: String {
        switch choice {
        case let .install(_, title, _, _, _)?: return title
        case let .offerCpu(title, _, _)?: return title
        default: return ""
        }
    }

    var deviceLabel: String { TrainingLab.compute[max(0, min(device, TrainingLab.compute.count - 1))].label }

    // MARK: Configure

    var configure: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 16) {
                Card {
                    Heading("Run inputs", size: 20)
                    Picker("Reviewed dataset bundle", selection: $bundlePath) {
                        if !bundles.contains(where: { $0.path == bundlePath }) { Text("Choose a retained bundle").tag(bundlePath) }
                        ForEach(Array(bundles.enumerated()), id: \.offset) { Text($0.element.name).tag($0.element.path) }
                    }
                    HStack {
                        Button("Open Datasets") { model.go(.datasets) }
                        Button("Refresh choices") { refreshInputs() }
                    }
                    Picker("Local Transformers base model", selection: $basePath) {
                        if !bases.contains(where: { $0.path == basePath }) { Text("Choose a model from Library").tag(basePath) }
                        ForEach(bases) { Text($0.name).tag($0.path) }
                    }
                    DisclosureGroup("Browse local paths", isExpanded: $browse) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                TextField("Existing Python · optional", text: $python, prompt: Text("AI Gym can set up Python for you"))
                                Button { if let url = chooseFile("Choose Python", extensions: []) { python = url.path } } label: { Image(systemName: "doc") }.help("Choose Python")
                            }
                            HStack {
                                TextField("Local Transformers base model", text: $basePath, prompt: Text("Folder containing config.json"))
                                Button { if let url = chooseFolder("Choose base model folder") { basePath = url.path } } label: { Image(systemName: "folder") }.help("Choose base model folder")
                            }
                            HStack {
                                TextField("Reviewed training bundle", text: $bundlePath, prompt: Text("Folder exported from Datasets"))
                                Button { if let url = chooseFolder("Choose training bundle folder") { bundlePath = url.path } } label: { Image(systemName: "folder") }.help("Choose training bundle folder")
                            }
                        }
                        .padding(.top, 6)
                    }
                }
                Card {
                    Heading("Training recipe", size: 20)
                    Picker("Preset", selection: $preset) {
                        ForEach(Array(Training.presets.enumerated()), id: \.offset) { Text($0.element.name).tag($0.offset) }
                        Text("Custom settings").tag(Training.presets.count)
                    }
                    .onChange(of: preset) { _, value in
                        if value < Training.presets.count { steps = Training.presets[value].steps; sequence = Training.presets[value].sequence; rank = Training.presets[value].rank }
                        else { advanced = true }
                    }
                    Muted(TrainingLab.presetHint, small: true)
                    Picker("Compute", selection: Binding(get: { device }, set: { device = $0; deviceChosen = true })) {
                        ForEach(Array(TrainingLab.compute.enumerated()), id: \.offset) { Text($0.element.label).tag($0.offset) }
                    }
                    DisclosureGroup("Advanced settings", isExpanded: $advanced) {
                        VStack(alignment: .leading) {
                            Stepper("Optimizer steps: \(steps)", value: Binding(get: { steps }, set: { steps = $0; preset = Training.presets.count }), in: 1...100000)
                            Stepper("Sequence length: \(sequence)", value: Binding(get: { sequence }, set: { sequence = $0; preset = Training.presets.count }), in: 16...4096, step: 16)
                            Stepper("LoRA rank: \(rank)", value: Binding(get: { rank }, set: { rank = $0; preset = Training.presets.count }), in: 1...64)
                        }
                    }
                    Muted(TrainingLab.recipeLine(steps: steps, sequence: sequence, rank: rank), small: true)
                }
                .frame(width: 330)
            }
            Button("Check setup") { checkSetup() }.buttonStyle(.borderedProminent).disabled(busy != nil)
        }
    }

    // MARK: Preflight

    var preflight: some View {
        HStack(alignment: .top, spacing: 16) {
            Card {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 8) {
                        Heading("Readiness checks", size: 20)
                        ForEach(Array(checks.enumerated()), id: \.offset) { _, line in Text(line) }
                    }
                    Pose(moment: "training.checking", width: 117)
                }
                Muted(checkProgress)
                HStack {
                    Button("Edit inputs") { stage = .configure }
                    Button("Recheck") { checkSetup() }.disabled(busy != nil)
                    Button("Start training") { if let selected { start(selected) } }.buttonStyle(.borderedProminent)
                        .disabled(!TrainingLab.canStartPrepared(prepared: prepared, selected: selected, state: summary?.state ?? "", busy: busy != nil))
                    if busy == "check" { Button("Cancel setup") { checkCancel?.cancel(); model.training.stop() } }
                }
            }
            Card {
                Heading("Run plan", size: 20)
                Text(plan)
                Muted(TrainingLab.planNote, small: true)
            }
            .frame(width: 330)
        }
    }

    // MARK: Run

    @ViewBuilder
    var runView: some View {
        if let selected, let summary {
            let busyNow = busy != nil
            let reason = TrainingLab.actionReason(busy: busyNow, running: running != nil, serving: serving != nil, hasRun: true, servable: summary.servable)
            VStack(spacing: 14) {
                Card {
                    HStack(spacing: 12) {
                        Pose(moment: Brand.trainingMoment(summary.state), width: 84)
                        VStack(alignment: .leading, spacing: 4) {
                            Heading(summary.title, size: 20)
                            HStack { Pill(summary.shownState, color: gym.tone(summary.state)); Muted(summary.stepReadout, small: true) }
                        }
                        Spacer()
                        if running == nil && summary.state != "Completed" {
                            Button(summary.state == "Ready" ? "Start training" : "Resume training") { start(selected) }
                                .buttonStyle(.borderedProminent).disabled(!Training.resumable(selected) || busyNow)
                        }
                        Button("Serve adapter") { serve(selected, compare: false) }.disabled(!summary.servable || busyNow)
                        if running != nil && busy == "train" {
                            Button(model.training.stopRequested != nil ? "Saving checkpoint…" : "Stop at checkpoint") { model.training.stop() }
                                .disabled(model.training.stopRequested != nil).help(TrainingLab.stopHelp)
                        }
                        if serving != nil { Button("Cancel serving") { serving?.cancel() }.help(TrainingLab.cancelServeHelp) }
                    }
                    if running == selected && (busy == "train" || busy == "check") {
                        if let progress = summary.progress, summary.state == "Training" { ProgressView(value: progress) } else { ProgressView().progressViewStyle(.linear) }
                    } else if let progress = summary.progress { ProgressView(value: progress) }
                    if !reason.isEmpty && running == nil { Muted(reason, small: true) }
                }
                HStack(alignment: .top, spacing: 16) {
                    VStack(spacing: 14) {
                        if summary.hasMetrics {
                            ZStack(alignment: .topTrailing) {
                                Card {
                                    ChartPanel(state: $chart, table: summary.chartTable, height: 265).help(summary.metricsWindow)
                                    HStack {
                                        StatTile("Latest training loss", summary.loss)
                                        StatTile("Latest held-out loss", summary.heldOut)
                                        StatTile("Latest checkpoint", summary.checkpoint)
                                    }
                                }
                                .padding(.top, 60)
                                Pose(moment: "training.chart", width: 135).padding(.trailing, 16)
                            }
                        } else {
                            Muted(TrainingLab.chartEmpty)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    VStack(spacing: 14) {
                        Card {
                            Heading("Run activity", size: 18)
                            if summary.checkpoints.isEmpty { Muted(TrainingLab.noCheckpoints) }
                            ForEach(Array(summary.checkpoints.enumerated()), id: \.offset) { _, checkpoint in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(checkpoint.title).font(.system(size: 13, weight: .semibold))
                                    Muted(checkpoint.saved, small: true)
                                }
                                .padding(9).frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 8).fill(gym.raised))
                                .help(checkpoint.help)
                            }
                        }
                        Card {
                            Heading("Run details", size: 18)
                            if !summary.config.isEmpty { Muted(summary.config, small: true) }
                            Text(running == selected && !live.isEmpty ? live : summary.live).font(.system(size: 13))
                            DisclosureGroup("Evidence and elapsed time", isExpanded: $details) {
                                VStack(alignment: .leading, spacing: 8) {
                                    StatTile("Elapsed", summary.elapsed)
                                    ValueRow(label: "Evidence folder", value: summary.folder, folder: true)
                                    DisclosureGroup("Raw evidence (JSON)", isExpanded: $raw) {
                                        ScrollView { Text(summary.raw).font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                                            .frame(maxHeight: 320).padding(8).background(RoundedRectangle(cornerRadius: 8).fill(gym.raised))
                                    }
                                }
                                .padding(.top, 6)
                            }
                        }
                    }
                    .frame(width: 330)
                }
                .padding(.top, 45)
            }
        } else {
            let empty = TrainingLab.emptyState(hasRuns: !runs.isEmpty)
            Card { EmptyState(moment: "training.empty", title: empty.title, detail: empty.detail) }
        }
    }

    // MARK: Results

    var results: some View {
        let servable = summary?.servable == true
        return VStack(spacing: 14) {
            Hero {
                HStack {
                    VStack(alignment: .leading, spacing: 8) {
                        Heading("Adapter results", size: 22)
                        Text(summary?.resultSummary ?? TrainingLab.resultsEmpty)
                        HStack {
                            Button(serving != nil ? "Starting adapter…" : "Compare on held-out prompts") { if let selected { serve(selected, compare: true) } }
                                .buttonStyle(.borderedProminent).disabled(!servable || busy != nil)
                            if serving != nil { Button("Cancel serving") { serving?.cancel() }.help(TrainingLab.cancelServeHelp) }
                            Button("View run") { stage = .run }
                        }
                    }
                    Spacer()
                    if servable { Pose(moment: "training.result", width: 184) }
                }
            }
            if let summary { Card { ValueRow(label: "Run artifacts", value: summary.folder, folder: true) } }
        }
    }

    // MARK: History

    var history: some View {
        Card {
            Heading("Local runs", size: 20)
            Muted("Every retained run, newest first. Paused runs resume from their latest committed checkpoint.")
            ForEach(runs) { item in
                Button { open(item.id) } label: {
                    HStack {
                        Text("\(item.id.prefix(8)) · \(item.shownState)\(item.base.isEmpty ? "" : " · \(item.base)") · \(item.modified.formatted(date: .abbreviated, time: .shortened))")
                        Spacer()
                        Pill(item.shownState, color: gym.tone(item.state))
                    }
                    .padding(8).contentShape(Rectangle())
                    .background(RoundedRectangle(cornerRadius: 8).fill(selected == item.id ? gym.tint : Color.clear))
                }
                .buttonStyle(.plain).disabled(busy != nil)
            }
            Button("Open run") { stage = .run }.buttonStyle(.borderedProminent).disabled(selected == nil || busy != nil)
        }
    }

    // MARK: Work

    func refresh() {
        runs = Training.listRuns()
        if selected == nil, let latest = runs.first { selected = latest.id; if stage == .configure && !handedBundle { stage = .run } }
        refreshInputs()
        show(selected)
    }

    func refreshInputs() {
        if python.isEmpty { python = Models.python() ?? "" }
        runInBackground({ (Training.rememberedBundles(), Models.scan(Models.roots()).filter { !$0.isGGUF && $0.task == "Chat" && !$0.format.contains("GPTQ") && !$0.format.contains("AWQ") }) }, done: { result in
            bundles = result.0
            bases = result.1
            if bundlePath.isEmpty { bundlePath = bundles.first?.path ?? "" }
            if basePath.isEmpty { basePath = bases.first?.path ?? "" }
        }, failed: { error in notice = Notice(text: describe(error), tone: .warn) })
    }

    /// Reads a run's evidence and summarises it; the chart keeps the person's chart type and hidden series.
    func show(_ id: String?) {
        guard let id else { summary = nil; return }
        let evidence = Training.evidence(id)
        let next = TrainingLab.summary(id, evidence, spec: Training.spec(id))
        summary = next
        chart.stepLimit = next.total
        chart.checkpoints = next.checkpointSteps
        chart.caption = next.chartCaption
        chart.loaded = next.chartTable.rows.count
    }

    func open(_ id: String) {
        if busy != nil && id != selected { return }
        selected = id
        live = ""
        runs = Training.listRuns()
        show(id)
        stage = .run
    }

    func newRun() {
        invalidate()
        refreshInputs()
        stage = .configure
    }

    func invalidate() {
        draftRevision += 1
        prepared = nil
    }

    func status(_ text: String) {
        live = text
        model.status = "Training lab · " + text
        if let running, running == selected, Date().timeIntervalSince(lastRead) > 1.5 {
            lastRead = Date()
            show(running)
        }
    }

    /// Check setup: readiness, then Python for the chosen backend (asking before an install or a CPU fallback), then the probe.
    func checkSetup() {
        guard busy == nil else { return }
        guard !model.operationActive else { notice = Notice(text: Shell.busyMessage, tone: .warn); return } // Shell
        stage = .preflight
        prepared = nil
        let readiness = TrainingLab.readiness(base: basePath, bundle: bundlePath)
        checks = readiness.lines
        plan = TrainingLab.draftPlan(steps: steps, sequence: sequence, rank: rank, device: deviceLabel)
        checkProgress = ""
        guard readiness.ready else { checkProgress = TrainingLab.editInputs; return }
        do { try TrainingSpec(base: basePath, bundle: bundlePath, output: "/", steps: steps, sequenceLength: sequence, rank: rank).validate() } catch {
            checkProgress = TrainingLab.preflightOutcome(ready: false, sameDraft: true)
            notice = Notice(text: describe(error), tone: .error)
            return
        }
        busy = "check"
        let revision = draftRevision
        let id = UUID().uuidString.lowercased()
        let cancel = Cancellation()
        checkCancel = cancel
        checkProgress = TrainingLab.checkingIntegrity
        let (custom, available) = (python, gpuAvailable)
        let report: @Sendable (String) -> Void = { text in Task { @MainActor in checkProgress = text; status(text) } }

        func finish(_ ready: Bool, _ error: Error?) {
            busy = nil
            running = nil
            checkCancel = nil
            model.status = ""
            prepared = ready && revision == draftRevision ? id : nil
            checkProgress = TrainingLab.preflightOutcome(ready: ready, sameDraft: revision == draftRevision)
            if let error { notice = Notice(text: describe(error), tone: .error) } else if ready { notice = nil }
            if FileManager.default.fileExists(atPath: Training.folder(id).path) { selected = id }
            runs = Training.listRuns()
            show(selected)
            model.changed()
        }

        func probe(_ plan: PythonComputePlan) {
            checks[0] = TrainingLab.verifiedPython(plan.deviceName)
            self.plan = TrainingLab.plan(steps: steps, sequence: sequence, rank: rank, deviceName: plan.deviceName)
            running = id
            let operation = model.training
            let (base, bundle, s, q, r) = (basePath, bundlePath, steps, sequence, rank)
            runInBackground({
                try operation.prepare(id: id, python: plan.python, base: base, bundle: bundle, steps: s, sequence: q, rank: r, device: plan.device,
                                      deviceName: plan.gpu ? plan.deviceName : nil) { value in report(Training.liveLine(value)) }
            }, done: { _ in finish(true, nil) }, failed: { error in finish(false, error) })
        }

        func handle(_ next: TrainingPython.Next?) {
            guard let next, !cancel.isCancelled else { finish(false, nil); return }
            switch next {
            case .ready(let plan): probe(plan)
            case .install(let recipe, _, _, _, _):
                ask(next) { answer in
                    switch answer {
                    case .install?: runInBackground({ try TrainingPython.install(recipe, progress: report, cancel: cancel) }, done: { handle($0) }, failed: { finish(false, $0) })
                    case .offerCpu?: resolve(ManagedPython.cpu)
                    default: finish(false, nil)
                    }
                }
            case .offerCpu:
                ask(next) { answer in if answer != nil { resolve(ManagedPython.cpu) } else { finish(false, nil) } }
            }
        }

        func resolve(_ backend: String) {
            runInBackground({ try TrainingPython.resolve(backend: backend, custom: custom, gpuAvailable: available, progress: report, cancel: cancel) },
                            done: { handle($0) }, failed: { finish(false, $0) })
        }

        resolve(TrainingLab.compute[device].backend)
    }

    func ask(_ next: TrainingPython.Next, _ then: @escaping (TrainingPython.Next?) -> Void) {
        choiceRun = then
        choice = next
    }

    func answer(_ next: TrainingPython.Next?) {
        let then = choiceRun
        choiceRun = nil
        choice = nil
        then?(next)
    }

    func start(_ id: String) {
        guard !model.operationActive else { notice = Notice(text: Shell.busyMessage, tone: .warn); return } // Shell
        stage = .run
        busy = "train"
        running = id
        let operation = model.training
        runInBackground({ try operation.start(id) { value in
            Task { @MainActor in status(Training.liveLine(value)) }
        } }, done: {
            busy = nil; running = nil; model.status = ""
            notice = nil
            runs = Training.listRuns()
            show(id)
            stage = .results
            model.changed()
        }, failed: { error in
            busy = nil; running = nil; model.status = ""
            runs = Training.listRuns()
            show(id)
            notice = error is Training.Stopped || Training.state(Training.folder(id)) == "Interrupted"
                ? Notice(text: TrainingLab.stoppedNotice, tone: .info) : Notice(text: describe(error), tone: .error)
            model.changed()
        })
    }

    /// Serves the adapter beside its base model. For Compare, the adapter must pass its chat check; Compare then opens with
    /// it as the candidate and the run's bundle dataset selected.
    func serve(_ id: String, compare: Bool) {
        guard !model.operationActive else { notice = Notice(text: Shell.busyMessage, tone: .warn); return } // Shell
        busy = "serve"
        let cancel = Cancellation()
        serving = cancel
        let bundle = Training.spec(id)?.bundle
        let server = model.serving
        runInBackground({ try server.serveAdapter(runId: id, cancelled: cancel) { text in Task { @MainActor in status(text) } } }, done: { served in
            busy = nil; serving = nil; model.status = ""
            model.changed()
            show(id)
            if served.chatPassed {
                if compare {
                    model.compareCandidate = served.connection.id
                    LabHandoff.compareDataset = bundle.flatMap(LabHandoff.bundleDataset)
                    model.go(.compare)
                } else { notice = Notice(text: TrainingLab.adapterConnected, tone: .success) }
            } else {
                notice = Notice(text: TrainingLab.adapterCheckFailed(served.connection.lastCheck(.chat)?["Detail"]?.string ?? ""), tone: .warn)
            }
        }, failed: { error in
            busy = nil; serving = nil; model.status = ""
            notice = Notice(text: describe(error), tone: cancel.isCancelled ? .info : .error)
        })
    }
}
