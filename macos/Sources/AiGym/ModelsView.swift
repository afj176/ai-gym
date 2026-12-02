import AiGymCore
import SwiftUI

/// A decision before a model starts (ModelLaunchChoice on Windows): install a runtime, use the CPU, or stop.
struct LaunchChoice {
    let title, message, primary: String
    var secondary: String?
    let onPrimary: () -> Void
    var onSecondary: (() -> Void)?
}

/// Models & connections: local models and saved connections (scan, fit, start, stop), Hugging Face discovery and
/// downloads, runtime setup and the connection editor. Wording and behaviour come from AiGymCore.ModelLibrary and
/// ConnectionEditor, which mirror Windows; this view only lays them out.
struct ModelsView: View {
    enum Tab: String, CaseIterable { case library = "Library", running = "Running", discover = "Discover", downloads = "Downloads", setup = "Setup", connections = "Connections" }

    @EnvironmentObject var model: AppModel
    @Environment(\.gym) var gym
    @State private var tab = Tab.library
    @State private var notice: Notice?
    @State private var models: [LocalModel] = []
    @State private var profiles: [String: ModelMemoryProfile] = [:]
    @State private var scanning = false
    @State private var scanCancel: Cancellation?
    @State private var lastScan: Date?
    @State private var scanDetails = "Not scanned yet"
    @State private var search = ""
    @State private var kind = 0
    @State private var sort = 0
    @State private var device = 0
    @State private var contextChoice = 0
    @State private var selectedKey: String?
    @State private var adapters: [GraphicsAdapter] = []
    @State private var gpuSample: GpuSample?
    @State private var gpuReading = false
    @State private var choice: LaunchChoice?
    @State private var starting: String?
    @State private var startCancel: Cancellation?
    @State private var startup: StartupProgress?
    @State private var startupConnection: String?
    @State private var selectedDownload: String?
    @State private var readyCount = 0
    @State private var settings: JSON = .object([])
    @State private var showLocations = false
    @State private var clock = Date()
    // Running
    @State private var selectedServer: String?
    @State private var serverDetail: String?
    // Connections
    @State private var connections: [Connection] = []
    @State private var editing: Connection?
    @State private var draft = ConnectionDraft()
    @State private var savedKey = ""
    @State private var savedRemember = false
    @State private var checkCapability = 0
    @State private var checkCancel: Cancellation?
    @State private var report: String?

    /// "GPU · Automatic", "CPU", then each adapter when the Mac has more than one, as Windows lists them.
    var computeChoices: [String] { ["GPU · Automatic", "CPU"] + (adapters.count > 1 ? adapters.map(\.name) : []) }
    var cpuSelected: Bool { device == 1 }
    var selectedAdapter: GraphicsAdapter? { adapters.indices.contains(device >= 2 ? device - 2 : 0) ? adapters[device >= 2 ? device - 2 : 0] : nil }
    var budget: GpuSample? { selectedAdapter.flatMap { GpuTelemetry.forDevice(gpuSample, $0.name) } }

    var entries: [ModelLibrary.Resource] {
        ModelLibrary.entries(models: models, connections: connections, search: search, kind: kind, sort: sort, servers: model.serving.started,
                             startup: starting.map { (path: $0, stage: startup?.stage ?? 0) })
    }
    /// Windows keeps the chosen row while it is listed and otherwise selects the first one.
    var selectedEntry: ModelLibrary.Resource? { let shown = entries; return shown.first { $0.id == selectedKey } ?? shown.first }

    var body: some View {
        Page("Models & connections", "Find local model files, start one, and keep its saved connection. A saved connection is a configuration, not a running model.") {
            NoticeBar(notice: $notice)
            Picker("View", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented).labelsHidden().frame(width: 640)
                .cyclesViews($tab, through: Tab.allCases) // Shell: Ctrl+Tab
            switch tab {
            case .library: library
            case .running: running
            case .discover: DiscoverView(notice: $notice)
            case .downloads: DownloadsView(notice: $notice, selectedId: $selectedDownload) { tab = .discover }
            case .setup: setup
            case .connections: connectionsView
            }
        }
        .task(id: model.revision) { refresh() }
        .task { await gpuLoop() }
        .onAppear { openRequested(model.modelsTab) }
        .onChange(of: model.modelsTab) { _, value in openRequested(value) }
        .onChange(of: selectedEntry?.id) { _, _ in contextChoice = 0 }
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { now in
            clock = now
            // A download that became ready joins the library on the next scan, as Windows registers it.
            let ready = model.downloads?.snapshot().filter { $0.state == "Ready in library" }.count ?? 0
            if ready != readyCount { readyCount = ready; if !scanning { scan() } }
            // The startup panel belongs to the model it started; once that server stops, so does the panel.
            if let started = startupConnection, !model.serving.running.contains(where: { $0.connection.id == started }) { startupConnection = nil; startup = nil }
        }
        .alert(choice?.title ?? "", isPresented: Binding(get: { choice != nil }, set: { if !$0 { choice = nil } }), presenting: choice) { c in
            Button(c.primary) { c.onPrimary() }
            if let secondary = c.secondary { Button(secondary) { c.onSecondary?() } }
            Button("Cancel", role: .cancel) { finishStart(Notice(text: "Model launch cancelled.", tone: .warn)) }
        } message: { c in Text(c.message) }
        .sheet(isPresented: $showLocations) {
            ModelLocationsView(settings: $settings, notice: $notice, scanning: scanning, lastScan: lastScan, scanDetails: scanDetails, scan: { scan(then: $0) }, close: { showLocations = false })
        }
    }

    func openRequested(_ value: String?) {
        guard let value else { return }
        if value.hasPrefix("Downloads:") { selectedDownload = String(value.dropFirst(10)); tab = .downloads }
        else if value.hasPrefix("Connections:") { editConnection(String(value.dropFirst(12))) }
        else if value.hasPrefix("Library:") { tab = .library; search = ""; kind = 0; selectedKey = "file:" + String(value.dropFirst(8)) } // Shell: title bar search
        else if let next = Tab(rawValue: value) { tab = next }
        model.modelsTab = nil
    }

    // MARK: Library

    var library: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button("Scan library") { scan() }.disabled(scanning)
                Button("Model locations") { showLocations = true }
                Button("Find models") { tab = .discover }
                if scanning || starting != nil { Button("Cancel operation") { scanCancel?.cancel(); startCancel?.cancel() } }
                Spacer()
            }
            Muted(ModelLibrary.summary(models, running: model.serving.running.count))
            gpuPanel
            if scanning { ProgressView().progressViewStyle(.linear) }
            HStack {
                Picker("Compute", selection: $device) { ForEach(Array(computeChoices.enumerated()), id: \.offset) { Text($0.element).tag($0.offset) } }
                    .frame(width: 300).disabled(starting != nil)
                Spacer()
            }
            .onChange(of: device) { _, _ in Task { await readGpu() } }
            HStack {
                TextField("Find a model or connection…", text: $search)
                Picker("Kind", selection: $kind) { ForEach(Array(ModelLibrary.kinds.enumerated()), id: \.offset) { Text($0.element).tag($0.offset) } }
                    .labelsHidden().frame(width: 150).help("Filter resources by kind")
                Picker("Sort", selection: $sort) { ForEach(Array(ModelLibrary.sorts.enumerated()), id: \.offset) { Text($0.element).tag($0.offset) } }
                    .frame(width: 230).help("Sort model collection")
            }
            let shown = entries
            Muted(ModelLibrary.collectionStatus(shown, lastScan: lastScan), small: true)
            if shown.isEmpty && !(scanning && models.isEmpty) {
                let empty = ModelLibrary.empty(discovered: models.filter { $0.task == "Chat" }.count)
                Card {
                    EmptyState(moment: "models.no-matches", title: empty.title, detail: empty.detail) {
                        if models.contains(where: { $0.task == "Chat" }) { Button("Clear filters") { search = ""; kind = 0 } }
                        Button("Find models") { tab = .discover }.buttonStyle(.borderedProminent)
                        if !models.contains(where: { $0.task == "Chat" }) { Button("Add local folder") { showLocations = true } }
                    }
                }
            }
            HStack(alignment: .top, spacing: 16) {
                VStack(spacing: 8) {
                    ForEach(shown.prefix(300)) { entry in
                        Button { selectedKey = entry.id } label: { row(entry) }.buttonStyle(.plain)
                    }
                    if let startup { startupPanel(startup) }
                }
                .frame(maxWidth: .infinity)
                if let entry = selectedEntry {
                    Group {
                        if let item = entry.file { inspector(item, entry: entry) } else if let c = entry.connection { connectionInspector(c, entry: entry) }
                    }
                    .frame(width: 340)
                }
            }
        }
    }

    func row(_ entry: ModelLibrary.Resource) -> some View {
        HStack(spacing: 12) {
            Image(systemName: entry.file == nil ? "link" : "books.vertical").frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Muted(entry.task, small: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.kind).font(.system(size: 12)).lineLimit(1)
                Muted(entry.facts, small: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.state).font(.system(size: 12)).lineLimit(2)
                if let file = entry.file, !cardFit(file).isEmpty { Muted(cardFit(file), small: true) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10).background(RoundedRectangle(cornerRadius: 10).fill(selectedEntry?.id == entry.id ? gym.tint : gym.panel))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(gym.border)).contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    func cardFit(_ item: LocalModel) -> String {
        guard item.task == "Chat", !model.serving.running.contains(where: { $0.model.path == item.path }) else { return "" }
        let fit = ModelMemory.estimateGpuContext(profiles[item.path], budget)
        switch fit.tokens {
        case let tokens? where tokens > 0: return "Estimated GPU fit · \(AddDatasetSession.n(tokens)) tokens"
        case 0?: return "No context fits current VRAM budget"
        default: return "GPU context estimate unavailable"
        }
    }

    /// Inspect → Load → Check → Ready, elapsed time, cancel, Use in Compare and Open running models.
    func startupPanel(_ progress: StartupProgress) -> some View {
        Card(spacing: 6) {
            HStack(spacing: 6) {
                ForEach(Array(progress.labels.enumerated()), id: \.offset) { item in
                    let index = item.offset, label = item.element
                    let current = !progress.complete && index == min(3, progress.stage)
                    HStack(spacing: 4) {
                        Image(systemName: progress.isDone(index) ? "checkmark.circle.fill" : current && progress.failedLabel != nil ? "xmark.circle" : current ? "circle.inset.filled" : "circle")
                            .foregroundStyle(progress.isDone(index) ? gym.success : current ? (progress.failedLabel != nil ? gym.danger : gym.accent) : gym.muted)
                        Text(label).font(.system(size: 12, weight: current ? .semibold : .regular))
                    }
                    if index < 3 { Rectangle().fill(gym.border).frame(height: 1).frame(maxWidth: 24) }
                }
            }
            Text(progress.detail).font(.system(size: 12)).lineLimit(2).help(progress.detail)
            if progress.running { ProgressView().progressViewStyle(.linear) }
            HStack {
                TimelineView(.periodic(from: .now, by: 1)) { context in Muted(progress.elapsed(now: context.date), small: true) }
                Spacer()
                Button("Cancel startup") { startCancel?.cancel() }.disabled(!progress.running)
                if let connection = startupConnection { Button(UseInCompare.title) { openInCompare(connection) }.buttonStyle(.borderedProminent) }
                Button("Open running models") { tab = .running }
            }
        }
    }

    var gpuPanel: some View {
        let shown = GpuTelemetry.summary(selectedAdapter, cpuSelected ? nil : budget ?? gpuSample)
        return Card(spacing: 6) {
            HStack {
                Text(gpuSample == nil && !adapters.isEmpty && !cpuSelected ? "GPU · waiting for first reading" : shown.name).font(.headline)
                Spacer()
                if gpuReading { ProgressView().controlSize(.small) }
            }
            Text(shown.stats).font(.system(size: 13))
            if let used = shown.usedPercent { ProgressView(value: used, total: 100) }
            DisclosureGroup("GPU details") {
                VStack(alignment: .leading, spacing: 4) {
                    Text(shown.processes).font(.system(size: 12))
                    Muted(shown.details, small: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    func cap(_ item: LocalModel) -> Int? {
        guard let profile = profiles[item.path], profile.contextDeclared else { return Models.declaredContext(item.path) }
        return profile.maxContext
    }

    /// The context the launch will ask for: the chosen one, or Auto (GPU budget, else the default).
    func context(for item: LocalModel) -> Int {
        if contextChoice > 0 { return contextChoice }
        let fit = ModelMemory.estimateGpuContext(profiles[item.path], budget)
        if !cpuSelected, let tokens = fit.tokens, tokens > 0 { return tokens }
        return ModelMemory.automaticContext(cap(item))
    }

    func inspector(_ item: LocalModel, entry: ModelLibrary.Resource) -> some View {
        let profile = profiles[item.path]
        let live = model.serving.running.first { $0.model.path == item.path }
        let estimate = ModelMemory.estimateGpuContext(profile, budget)
        let tokens = context(for: item)
        let fit = ModelMemory.assess(profile, budget, context: tokens)
        return Card {
            Text(entry.title).font(.title3.bold()).lineLimit(2)
            Muted("\(ModelLibrary.task(item)) · \(item.format) · \(ModelLibrary.size(item.size))", small: true)
            if let candidate = entry.chatConnection, starting == nil {
                Button(UseInCompare.title) { openInCompare(candidate) }.buttonStyle(.borderedProminent)
            }
            Text(ModelLibrary.purpose(item)).font(.system(size: 15))
            if item.task == "Chat" {
                Text(cap(item).map { "Model maximum · \(AddDatasetSession.n($0)) tokens" } ?? "Model maximum · Unknown").font(.system(size: 13))
                Text(gpuLine(live, estimate.tokens)).font(.system(size: 13)).help(live == nil && estimate.tokens == nil ? estimate.detail : "").help(estimate.tokens == nil ? estimate.detail : "")
                Text("Serving context window").font(.system(size: 13, weight: .semibold))
                Picker("Context", selection: $contextChoice) {
                    ForEach(ModelMemory.contextChoices(cap(item)), id: \.self) { Text(ModelMemory.label($0)).tag($0) }
                }
                .labelsHidden().disabled(starting != nil)
                Muted(contextBasis(live, estimate.tokens, tokens), small: true)
                Button("Start & connect") { start(item) }.buttonStyle(.borderedProminent).disabled(starting != nil || live != nil)
                Divider()
                Text(live != nil ? "Running" : cpuSelected ? "CPU selected" : contextChoice == 0 && estimate.tokens == 0 ? "Insufficient GPU headroom" : fit.state).font(.headline)
                Muted(live != nil ? "Free memory already reflects this server's allocation."
                      : cpuSelected ? "CPU serving uses system RAM. AI Gym does not estimate system RAM fit."
                      : contextChoice == 0 && estimate.tokens == 0 ? estimate.detail : fit.detail, small: true)
                if ModelLibrary.offersRecommendation(running: live != nil, context: contextChoice, cpu: cpuSelected, estimate: estimate.tokens) {
                    Button("Use recommended settings") {
                        device = ModelLibrary.recommendedDevice(current: device, estimate: estimate.tokens, hasGpu: !adapters.isEmpty)
                        contextChoice = 0
                    }
                    .disabled(starting != nil)
                }
                DisclosureGroup("How this estimate works") {
                    Muted((profile?.unknown ?? profile?.basis ?? "Model metadata unavailable") + ". Based on model metadata, runtime headroom and the current reading for one GPU. Auto rechecks free memory at launch. GGUF uses one slot, 256-token batches and 128-token microbatches. Context includes prompt, reasoning and output.", small: true)
                }
                Muted(runtimeLine(item), small: true)
                Muted(entry.state, small: true)
                Muted(item.note + "\nStart checks capability and saves a connection. Models run locally.", small: true)
            } else {
                Muted(item.note)
            }
            DisclosureGroup("Model files & compatibility") {
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("Model name on disk", value: item.name)
                    LabeledContent("Stored on this computer") { Text(item.path).textSelection(.enabled) }
                }
                .font(.system(size: 12))
            }
            Button("Runtime setup") { tab = .setup }
        }
    }

    /// The GPU maximum line: what a running server reported, otherwise the fit estimate.
    func gpuLine(_ live: ModelServer?, _ estimate: Int?) -> String {
        if let live {
            guard let tokens = live.connection.observedContext?["Tokens"]?.int else { return "Server loaded · Context unreported" }
            return "Server loaded · \(AddDatasetSession.n(tokens)) tokens"
        }
        guard let estimate else { return "GPU fit estimate · Unavailable" }
        return estimate > 0 ? "GPU fit estimate · \(AddDatasetSession.n(estimate)) tokens" : "GPU fit estimate · No context fits"
    }

    /// The line under the context choices (contextBasis on Windows).
    func contextBasis(_ live: ModelServer?, _ estimate: Int?, _ tokens: Int) -> String {
        if let live { return "Requested at launch · \(AddDatasetSession.n(live.requestedContext ?? 4096)) tokens" }
        if contextChoice > 0 { return "At launch · \(AddDatasetSession.n(tokens)) tokens" }
        if cpuSelected { return "Auto · \(AddDatasetSession.n(tokens)) tokens for CPU" }
        if estimate == 0 { return "Auto needs more free memory." }
        if estimate == nil { return "Auto checks the selected GPU at launch." }
        return "Auto · \(AddDatasetSession.n(tokens)) tokens based on free memory"
    }

    /// A saved connection in the library: its address, dated checks, Use in Compare and Edit saved connection.
    func connectionInspector(_ c: Connection, entry: ModelLibrary.Resource) -> some View {
        Card {
            Text(c.name).font(.title3.bold()).lineLimit(2)
            Text(c.model + "\n" + c.endpoint).font(.system(size: 14)).textSelection(.enabled)
            if let candidate = entry.chatConnection, starting == nil {
                Button(UseInCompare.title) { openInCompare(candidate) }.buttonStyle(.borderedProminent)
            }
            Button("Edit saved connection") { editConnection(c.id) }
            Text(ModelLibrary.connectionChecks(c)).font(.system(size: 15))
        }
    }

    /// UpdateRuntime on Windows: what will run this model.
    func runtimeLine(_ item: LocalModel) -> String {
        let gpu = !cpuSelected
        if !item.isGGUF {
            let backend: String? = gpu ? ManagedPython.backend(selectedAdapter) : ManagedPython.cpu
            return (ModelMemory.isQuantized(item) ? "GPT-QModel" : "PyTorch + Transformers")
                + (backend == nil ? " · CPU on this Mac (no Apple GPU backend in the shared Python runtime)" : " · \(ManagedPython.label(backend!))") + " · checked at launch"
        }
        let settings = Models.librarySettings()
        if ManagedLlama.usesManaged(settings) {
            let backend: String? = gpu ? GraphicsAdapters.recommend(selectedAdapter) : ManagedLlama.cpu
            let compute = gpu ? "\(selectedAdapter?.name ?? "No GPU detected") · \(backend.map(ManagedLlama.name) ?? "no Metal build for this GPU")" : "CPU"
            return "\(compute) · " + (backend.flatMap(ManagedLlama.installed) != nil ? "runtime ready" : "setup available at launch")
        }
        return "Custom llama.cpp · " + (Models.llamaServer(gpu: gpu) != nil ? "runtime selected" : "setup needed")
    }

    // MARK: Starting

    /// OpenModelInCompare: Compare models with this connection as the candidate. Nothing is sent until the comparison starts.
    func openInCompare(_ connection: String) {
        model.compareCandidate = connection
        model.go(.compare)
    }

    /// Ends Start & connect: the notice, and the startup panel finished or marked where it failed or stopped.
    func finishStart(_ message: Notice?) {
        if let message {
            notice = message
            if startup?.running == true {
                if message.tone == .error || message.text == "Model launch cancelled." {
                    startup?.fail(cancelled: message.text == "Model launch cancelled.", message: message.text)
                } else { startup?.finish(message.text) }
            }
        }
        starting = nil; startCancel = nil
        model.aiOperation = nil // Shell: Esc and closing stop a model start
        model.status = ""
    }

    func start(_ item: LocalModel) {
        // Shell: one model start at a time, and never while model-library.json is unreadable (Windows' notice).
        guard model.aiOperation == nil else { return }
        guard Models.librarySettingsError() == nil else { notice = Notice(text: Models.libraryStartRepairMessage, tone: .warn); return }
        let cancel = Cancellation()
        starting = item.path; startCancel = cancel
        model.aiOperation = cancel // Shell
        startup = StartupProgress(model: ModelLibrary.friendlyName(item.name)); startupConnection = nil
        model.status = "Starting \(item.name)…"
        if item.isGGUF { startGGUF(item, gpu: !cpuSelected, cancel: cancel) } else { startPython(item, gpu: !cpuSelected, cancel: cancel) }
    }

    func launch(_ item: LocalModel, device: String, server: String?, python: String?, cancel: Cancellation, onGpuFailure: (() -> Void)? = nil) {
        let serving = model.serving, tokens = context(for: item), title = ModelLibrary.friendlyName(item.name)
        runInBackground({
            try serving.start(item, device: device, context: tokens, python: python, llamaServer: server, cancelled: cancel, progress: { text in
                Task { @MainActor in
                    model.status = "\(item.name) · \(text)"
                    if startup?.running == true { startup?.detail = text }
                }
            }, phase: { phase in
                Task { @MainActor in if startup?.running == true { startup?.enter(phase, model: title) } }
            })
        }, done: { server in
            let check = server.connection.lastCheck(.chat)
            let passed = check?["State"]?.string == "Passed"
            if passed { startup?.enter(.ready, model: title) }
            finishStart(passed
                        ? Notice(text: "Chat ready · \(server.connection.endpoint). Connection added; use it in Compare models or Agent lab.", tone: .success)
                        : Notice(text: "Server started, but chat needs attention: \(check?["Detail"]?.string ?? "")", tone: .warn))
            if passed {
                startupConnection = server.connection.id
                startup?.detail = "Model ready · \(title). Use in Compare to try it against another model."
            }
            selectedServer = server.id
            connections = Connections.load()
            model.changed()
        }, failed: { error in
            if !cancel.isCancelled, let onGpuFailure {
                offerCpu(describe(error), retry: onGpuFailure)
            } else {
                finishStart(Notice(text: cancel.isCancelled ? "Model launch cancelled." : "Could not start model: " + describe(error), tone: cancel.isCancelled ? .warn : .error))
            }
        })
    }

    func offerCpu(_ reason: String, retry: @escaping () -> Void) {
        choice = LaunchChoice(title: "Start on CPU instead?", message: reason + "\n\nCPU uses system RAM and may take longer.", primary: "Start on CPU", onPrimary: {
            device = 1
            retry()
        })
    }

    func startGGUF(_ item: LocalModel, gpu: Bool, cancel: Cancellation) {
        let settings = Models.librarySettings()
        let cpuRetry = { self.startGGUF(item, gpu: false, cancel: cancel) }
        if !ManagedLlama.usesManaged(settings) {
            launch(item, device: gpu ? "gpu" : "cpu", server: Models.llamaServer(gpu: gpu), python: nil, cancel: cancel, onGpuFailure: gpu ? cpuRetry : nil)
            return
        }
        let wanted: String? = gpu ? GraphicsAdapters.recommend(selectedAdapter) : ManagedLlama.cpu
        guard let backend = wanted else {
            // An existing llama-server (Homebrew) may still use the GPU when no managed choice has been made.
            if settings["UseManagedLlama"]?.bool == nil, let server = Models.llamaServer(gpu: true) {
                launch(item, device: "gpu", server: server, python: nil, cancel: cancel, onGpuFailure: cpuRetry); return
            }
            offerCpu(selectedAdapter == nil ? "macOS did not report a graphics adapter." : "\(selectedAdapter!.name) has no Metal build of llama.cpp. Intel Macs run llama.cpp on the CPU.", retry: cpuRetry)
            return
        }
        let gpuRun = backend != ManagedLlama.cpu
        if let installed = ManagedLlama.installed(backend) {
            launch(item, device: gpuRun ? "gpu" : "cpu", server: installed, python: nil, cancel: cancel, onGpuFailure: gpuRun ? cpuRetry : nil)
            return
        }
        if settings["UseManagedLlama"]?.bool == nil, let server = Models.llamaServer(gpu: gpuRun) {
            launch(item, device: gpuRun ? "gpu" : "cpu", server: server, python: nil, cancel: cancel, onGpuFailure: gpuRun ? cpuRetry : nil)
            return
        }
        let label = ManagedLlama.name(backend), target = gpuRun ? selectedAdapter?.name ?? "your GPU" : "the CPU"
        var message = String(format: "Download and verify llama.cpp %@ (%.0f MiB), then start %@ on %@.", label, Double(ManagedLlama.downloadSize(backend)) / 1_048_576, item.name, target)
        if gpuRun { message += " You can also start on CPU, which uses system RAM and may take longer." }
        choice = LaunchChoice(title: "Install a runtime and start?", message: message, primary: "Install & start", secondary: gpuRun ? "Use CPU" : nil, onPrimary: {
            model.status = "\(item.name) · Preparing \(label)…"
            runInBackground({ try ManagedLlama.install(backend, progress: { text in Task { @MainActor in model.status = "\(item.name) · \(text)" } }, cancel: cancel) }, done: {
                var next = Models.librarySettings().setting("UseManagedLlama", true)
                if gpuRun { next = next.setting("ManagedCuda", .string(backend)) }
                try? Models.saveLibrarySettings(next)
                launch(item, device: gpuRun ? "gpu" : "cpu", server: ManagedLlama.installed(backend), python: nil, cancel: cancel, onGpuFailure: gpuRun ? cpuRetry : nil)
            }, failed: { error in
                if gpuRun && !cancel.isCancelled { offerCpu("Runtime setup failed. " + describe(error), retry: cpuRetry) }
                else { finishStart(Notice(text: cancel.isCancelled ? "Model launch cancelled." : "Could not start model: " + describe(error), tone: .error)) }
            })
        }, onSecondary: { device = 1; cpuRetry() })
    }

    /// PreparePythonCompute on Windows: a chosen Python first, then the installed runtime, then an offer to install one.
    enum PythonReady { case plan(PythonComputePlan), install(ManagedPython.Recipe, String?) }

    func startPython(_ item: LocalModel, gpu: Bool, cancel: Cancellation) {
        guard !gpu || ManagedPython.backend(selectedAdapter) != nil else {
            offerCpu("Apple GPUs are not yet a backend of AI Gym's shared Python runtime (shared/runtime accepts cpu, cuda, xpu and rocm), so Transformers models run on the CPU on a Mac.",
                     retry: { startPython(item, gpu: false, cancel: cancel) })
            return
        }
        let packed = ModelMemory.isQuantized(item)
        let settings = Models.librarySettings()
        let custom = packed ? (settings["QuantizedPython"]?.string ?? "") : (Models.python() ?? "")
        model.status = "\(item.name) · Checking the selected Python environment for CPU…"
        runInBackground({ () -> PythonReady in
            var customError: String?
            if custom.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: custom) {
                do { return .plan(try ManagedPython.probe(custom, backend: ManagedPython.cpu, gpu: nil, soleDevice: false, training: false, packed: packed, cancel: cancel)) }
                catch { customError = describe(error) }
            }
            let recipe = try ManagedPython.recipe(ManagedPython.cpu)
            if let installed = ManagedPython.installed(recipe, packed: packed) {
                return .plan(try ManagedPython.probe(installed, backend: ManagedPython.cpu, gpu: nil, soleDevice: false, training: false, packed: packed, cancel: cancel))
            }
            return .install(recipe, customError)
        }, done: { ready in
            switch ready {
            case let .plan(plan):
                launch(item, device: plan.device, server: nil, python: plan.python, cancel: cancel)
            case let .install(recipe, customError):
                var message = "Install an isolated Python environment for \(recipe.display). AI Gym downloads Python, PyTorch and text-model dependencies."
                    + (packed ? " The packed-model dependencies are installed in a separate environment." : "") + " When setup passes, AI Gym will start the selected model."
                if let customError { message += "\n\nSelected Python check: " + customError }
                choice = LaunchChoice(title: "Install Python runtime?", message: message, primary: "Install & start", onPrimary: {
                    runInBackground({ try ManagedPython.install(recipe, gpu: nil, soleDevice: false, training: false, packed: packed,
                                                                progress: { text in Task { @MainActor in model.status = "\(item.name) · \(text)" } }, cancel: cancel) },
                                    done: { plan in launch(item, device: plan.device, server: nil, python: plan.python, cancel: cancel) },
                                    failed: { error in finishStart(Notice(text: cancel.isCancelled ? "Model launch cancelled." : "Could not start model: " + describe(error), tone: .error)) })
                })
            }
        }, failed: { error in
            finishStart(Notice(text: cancel.isCancelled ? "Model launch cancelled." : "Could not start model: " + describe(error), tone: .error))
        })
    }

    // MARK: GPU

    func gpuLoop() async {
        adapters = await Task.detached { GraphicsAdapters.detect() }.value
        if adapters.isEmpty && device == 0 { device = 1 }
        while !Task.isCancelled {
            await readGpu()
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
    }

    func readGpu() async {
        guard !gpuReading, !cpuSelected, let adapter = selectedAdapter else { return }
        gpuReading = true
        let server = ManagedLlama.installed(ManagedLlama.metal)
        gpuSample = await Task.detached { GpuTelemetry.read(adapter, llamaServer: server) }.value
        gpuReading = false
    }

    // MARK: Running

    var running: some View {
        let _ = clock
        let servers = model.serving.started
        let selected = servers.first { $0.id == selectedServer } ?? servers.first
        return VStack(alignment: .leading, spacing: 10) {
            Heading("Running in AI Gym", size: 20)
            Muted(ModelLibrary.runningCaption)
            if servers.isEmpty {
                Card {
                    EmptyState(moment: "models.serving-empty", title: "Nothing running here yet", detail: "Choose a model from your collection, then start it. AI Gym checks its capability and saves a connection for Compare models and Agent lab.") {
                        Button("Browse your models") { tab = .library }.buttonStyle(.borderedProminent)
                        Button("Manage connections") { tab = .connections }
                    }
                }
                if let serverDetail { Muted(serverDetail, small: true) }
            } else {
                ForEach(servers) { server in
                    Button { selectedServer = server.id; serverDetail = nil } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(server.model.name).font(.system(size: 17, weight: .semibold))
                                Text(server.model.task)
                                Muted(server.connection.endpoint, small: true)
                            }
                            Spacer()
                            Pill(server.process.isRunning ? "Running" : "Stopped", color: server.process.isRunning ? gym.success : gym.danger)
                        }
                        .padding(16).background(RoundedRectangle(cornerRadius: 10).fill(selected?.id == server.id ? gym.tint : gym.panel))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(gym.border)).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Text(selected.map(ModelLibrary.serverSummary) ?? "Choose a running server to inspect or stop it.").font(.system(size: 14)).textSelection(.enabled)
                Text(UseInCompare.note).font(.system(size: 13))
                HStack {
                    if let candidate = UseInCompare.candidate(selected) {
                        Button(UseInCompare.title) { openInCompare(candidate) }.buttonStyle(.borderedProminent).disabled(starting != nil)
                    }
                    Button("Connection settings") { if let selected { editConnection(selected.connection.id) } }.disabled(selected == nil || starting != nil)
                    Button("Stop selected model") { if let selected { stopServer(selected) } }.disabled(selected == nil || starting != nil)
                    Button("Refresh status") { clock = Date(); connections = Connections.load() }
                }
                DisclosureGroup("Diagnostics · model ID, process and logs") {
                    Text(serverDetail ?? selected.map(ModelLibrary.serverDiagnostics) ?? "")
                        .font(.system(size: 12, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    func stopServer(_ server: ModelServer) {
        model.serving.stop(server)
        serverDetail = ModelLibrary.stoppedDetail
        notice = Notice(text: ModelLibrary.stoppedNotice, tone: .info)
        connections = Connections.load()
        model.changed()
    }

    // MARK: Setup

    var setup: some View {
        VStack(spacing: 14) {
            HStack {
                Button("Model locations") { showLocations = true }
                Spacer()
            }
            RuntimeSetupView(settings: $settings, notice: $notice)
        }
    }

    // MARK: Connections

    var dirty: Bool { ConnectionEditor.dirty(draft, saved: editing, savedKey: savedKey, savedRemember: savedRemember) }

    var connectionsView: some View {
        let reported = ConnectionEditor.reportedModels(editing)
        let budgets = ConnectionEditor.budgetChoices(editing)
        let busy = checkCancel != nil
        return HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack { Heading("Saved connections", size: 17); Spacer(); Pose(moment: "models.connections", width: 96) }
                ForEach(connections) { c in
                    Button { selectConnection(c) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(c.name).font(.system(size: 13, weight: .semibold))
                            Muted(c.endpoint, small: true)
                            Muted(c.model, small: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8).background(RoundedRectangle(cornerRadius: 10).fill(editing?.id == c.id ? gym.tint : gym.panel)).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(busy)
                }
                Button("New connection") { selectConnection(nil) }.disabled(busy)
            }
            .frame(width: 240)
            VStack(alignment: .leading, spacing: 14) {
                Card {
                    Heading(editing?.name ?? "New connection", size: 21)
                    Text(ConnectionEditor.caption).font(.system(size: 13))
                    Group {
                        TextField("Name", text: $draft.name)
                        TextField("Local server URL", text: $draft.endpoint, prompt: Text(ConnectionEditor.endpointPlaceholder))
                        Picker("Models reported by this endpoint", selection: Binding(get: { draft.model }, set: { draft.model = $0 })) {
                            if !reported.contains(draft.model) { Text(draft.model.isEmpty ? "—" : draft.model).tag(draft.model) }
                            ForEach(reported, id: \.self) { Text($0).tag($0) }
                        }
                        .disabled(reported.isEmpty)
                        TextField("Exact model ID", text: $draft.model, prompt: Text(ConnectionEditor.modelPlaceholder))
                        SecureField("API key (optional)", text: $draft.key)
                        Toggle("Remember API key in the macOS Keychain", isOn: $draft.remember)
                        Picker("Request budget", selection: Binding(get: { draft.budget ?? 0 }, set: { draft.budget = $0 == 0 ? nil : $0 })) {
                            ForEach(budgets, id: \.self) { Text(ConnectionEditor.budgetLabel($0)).tag($0) }
                        }
                        .disabled(budgets.count <= 1)
                        Muted(ConnectionEditor.budgetNote, small: true)
                    }
                    .disabled(busy)
                    if dirty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(ConnectionEditor.unsavedTitle).font(.system(size: 13, weight: .semibold))
                            Text(ConnectionEditor.unsavedMessage).font(.system(size: 12))
                        }
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(gym.raised)).overlay(RoundedRectangle(cornerRadius: 8).stroke(gym.warning))
                    }
                    Muted(ConnectionEditor.editStatus(dirty: dirty), small: true)
                    HStack {
                        Button("New") { selectConnection(nil) }
                        Button("Save") { saveConnection() }.buttonStyle(.borderedProminent)
                        Button("Remove", role: .destructive) { removeConnection() }.disabled(editing == nil)
                        Button("Revert edits") { selectConnection(editing) }
                    }
                    .disabled(busy)
                }
                Card {
                    Heading("Checks & observations", size: 17)
                    Muted(ConnectionEditor.contextFact(editing), small: true)
                    Text(ConnectionEditor.observationsNote).font(.system(size: 12))
                    ForEach(ConnectionEditor.capabilityRows(editing)) { row in
                        HStack {
                            Text(row.name).font(.system(size: 12))
                            Pill(row.state, color: gym.tone(row.state))
                            Spacer()
                            Muted(row.at, small: true)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 8).fill(gym.panel)).overlay(RoundedRectangle(cornerRadius: 8).stroke(gym.border))
                        .help(row.help)
                    }
                    Picker("Check capability", selection: $checkCapability) {
                        Text("Models").tag(0)
                        Text("Chat").tag(1)
                    }.disabled(busy)
                    HStack {
                        Button(checkCapability == 0 ? "Check models" : "Check chat") { runCheck(checkCapability == 0 ? .models : .chat) }
                            .disabled(dirty || busy)
                        Button("Cancel check") { checkCancel?.cancel() }.disabled(!busy)
                    }
                    DisclosureGroup("Check details") {
                        Text(report ?? ConnectionEditor.report(editing)).font(.system(size: 12)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Text("Where it is used").font(.system(size: 15, weight: .semibold))
                    Text(ConnectionEditor.usedBy).font(.system(size: 12))
                    DisclosureGroup("Setup help") { Text(ConnectionEditor.setupHelp).font(.system(size: 13)).frame(maxWidth: .infinity, alignment: .leading) }
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    func selectConnection(_ c: Connection?) {
        editing = c
        savedKey = c.map { Keys.shared.get($0.id) } ?? ""
        savedRemember = c.map { Keys.shared.remembered($0.id) } ?? false
        draft = ConnectionEditor.draft(c, key: savedKey, remembered: savedRemember)
        report = nil
    }

    /// "Edit saved connection" and "Connection settings": open the editor on that connection.
    func editConnection(_ id: String) {
        connections = Connections.load()
        tab = .connections
        selectConnection(connections.first { $0.id == id })
    }

    func saveConnection() {
        do {
            let c = try ConnectionEditor.build(draft, saved: editing, savedKey: savedKey)
            Keys.shared.set(c.id, draft.key, remember: draft.remember)
            try Connections.upsert(c)
            connections = Connections.load()
            selectConnection(connections.first { $0.id == c.id })
            model.changed()
        } catch { notice = Notice(text: describe(error), tone: .error) }
    }

    func removeConnection() {
        guard let editing else { return }
        do {
            try Connections.remove(editing.id)
            connections = Connections.load()
            selectConnection(nil)
            model.changed()
        } catch { notice = Notice(text: describe(error), tone: .error) }
    }

    /// Checks use the saved settings; the editor must have no unsaved changes.
    func runCheck(_ capability: Capability) {
        guard let saved = editing else { notice = Notice(text: "Save the connection before checking it.", tone: .warn); return }
        guard !dirty else { notice = Notice(text: "Save or reselect this connection first. Checks use saved settings.", tone: .warn); return }
        let cancel = Cancellation(), secret = savedKey
        checkCancel = cancel
        report = "Checking \(ModelLibrary.capabilityName(capability.rawValue)) at \(saved.endpoint)..."
        runInBackground({ () -> Connection in
            let checked = try ConnectionEditor.check(saved, capability, key: secret, cancelled: cancel)
            try Connections.replace(checked)
            return checked
        }, done: { checked in
            checkCancel = nil
            connections = Connections.load()
            selectConnection(connections.first { $0.id == checked.id } ?? checked)
            model.changed()
        }, failed: { error in
            checkCancel = nil
            report = cancel.isCancelled ? ConnectionEditor.checkCancelled : "Check could not complete: " + describe(error)
        })
    }

    // MARK: Library data

    func refresh() {
        settings = Models.librarySettings()
        connections = Connections.load()
        if let unreadable = Connections.readError() { notice = Notice(text: unreadable, tone: .error) } // Shell: profile safety
        if let editing, let current = connections.first(where: { $0.id == editing.id }), current != editing, !dirty { selectConnection(current) }
        if models.isEmpty && !scanning && lastScan == nil { scan() }
    }

    /// Scans the library; `then` runs after a scan that finished (Windows awaits the scan before its next message).
    func scan(then: (() -> Void)? = nil) {
        guard !scanning else { return }
        let cancel = Cancellation()
        scanning = true; scanCancel = cancel
        notice = Notice(text: ModelLibrary.scanning, tone: .info)
        runInBackground({ () -> (ModelInventory, [ModelLocation], [LocalModel], [String: ModelMemoryProfile]) in
            let locations = Models.locations()
            let inventory = Models.inventory(locations, cancelled: cancel)
            let found = Models.downloadIdentity(inventory.models)
            var read: [String: ModelMemoryProfile] = [:]
            if !inventory.cancelled { for item in found where item.task == "Chat" { read[item.path] = ModelMemory.read(item) } }
            return (inventory, locations, found, read)
        }, done: { result in
            let (inventory, locations, found, read) = result
            scanning = false; scanCancel = nil
            if inventory.cancelled || cancel.isCancelled { notice = Notice(text: ModelLibrary.scanCancelled, tone: .warn); return }
            models = found; profiles = read; lastScan = inventory.at
            model.scannedModels = found // Shell: title bar search
            scanDetails = ModelLibrary.scanDetails(inventory, locations: locations)
            let message = ModelLibrary.scanResult(inventory, chatModels: found.filter { $0.task == "Chat" }.count, locations: locations.count)
            notice = message.open ? Notice(text: message.text, tone: tone(message.tone)) : nil
            then?()
        }, failed: { error in
            scanning = false; scanCancel = nil
            notice = Notice(text: "Discovery needs attention: " + describe(error), tone: .error)
        })
    }

    func tone(_ value: ModelLibrary.Tone) -> Notice.Tone {
        switch value { case .info: return .info; case .success: return .success; case .warn: return .warn; case .error: return .error }
    }
}
