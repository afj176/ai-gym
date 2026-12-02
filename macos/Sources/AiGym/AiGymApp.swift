import AiGymCore
import AppKit
import SwiftUI

enum Route: String, CaseIterable, Identifiable {
    case home = "Home", datasets = "Datasets", training = "Training lab", compare = "Compare models", lab = "Agent lab", models = "Models & connections", appearance = "Appearance"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .home: return "house"
        case .datasets: return "doc.text"
        case .training: return "list.bullet"
        case .compare: return "rectangle.split.2x1"
        case .lab: return "gearshape.2"
        case .models: return "server.rack"
        case .appearance: return "paintpalette"
        }
    }
}

/// Long-lived work owned by the window: model servers, the one active training run and navigation.
@MainActor
final class AppModel: ObservableObject {
    @Published var route: Route? = .home
    @Published var status = ""
    @Published var openRun: String?
    @Published var compareCandidate: String?
    @Published var revision = 0
    let serving = Serving()
    let training = TrainingOperation()
    /// Hugging Face model search and the durable download queue (HubModels.cs, ModelDownloads.cs). The queue belongs to
    /// one AI Gym at a time; a second instance shows why downloads are unavailable.
    let hub: HubClient
    let downloads: ModelDownloads?
    let downloadsError: String?
    /// Which Models view to show when another screen sends the person there. "Library:<path>" and
    /// "Connections:<id>" also select that model or connection (title bar search).
    @Published var modelsTab: String?
    /// A saved dataset for the Datasets page to select (title bar search).
    @Published var openDataset: String?
    /// Agent lab's open experiment and the step running in it, kept here so a step that runs on while Autopilot shows
    /// the Datasets screens is still the same experiment when Agent lab is opened again.
    @Published var labOpen: LabRun?
    @Published var labNotice: Notice?
    @Published var labTick = 0
    /// What the last approved Autopilot step did, for the Datasets screens to show. `autopilotSequence` changes with each one.
    @Published var autopilot: AutopilotShow?
    @Published var autopilotSequence = 0

    // MARK: Shell (title bar, status bar, Esc, closing)

    /// The one lab operation at a time across pages (GymRun on Windows). Training, Compare and Agent lab take it with
    /// `beginOperation`; a second one is refused with `Shell.busyMessage`.
    let gate = OperationGate()
    @Published private(set) var operationActive = false
    /// A model start or connection check (aiOperation on Windows): Esc and closing cancel it too.
    @Published var aiOperation: Cancellation?
    /// The chat models the Models page last scanned, for the title bar search.
    @Published var scannedModels: [LocalModel] = []
    /// The title bar pill for the models this window is serving.
    @Published private(set) var running: Shell.Running?
    private var downloadsClosed = false
    private var downloadsClosing = false

    init() {
        let client = HubClient()
        hub = client
        do {
            downloads = try ModelDownloads(hub: client, cacheRoots: [Models.commonRoots()[0].path])
            downloadsError = nil
        } catch {
            downloads = nil
            downloadsError = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
        // Autopilot tools report from the step's thread; the Datasets screens show it on the main thread.
        Lab.show = { [weak self] shown in Task { @MainActor in self?.showAutopilot(shown) } }
    }

    func go(_ route: Route) { self.route = route }
    func changed() { revision += 1 }

    /// Autopilot shows each approved Agent lab step on the Datasets screens as it completes, as Windows does.
    func showAutopilot(_ shown: AutopilotShow) {
        autopilot = shown
        autopilotSequence += 1
        if case .imported = shown { changed() }
        route = .datasets
    }

    /// Agent lab's running step is the window's lab operation: setting it takes the operation (refused while another
    /// page runs one, see `beginOperation`), clearing it ends it.
    var labBusy: Cancellation? {
        get { gate.current }
        set {
            objectWillChange.send()
            if let newValue { gate.adopt(newValue) } else { gate.end(gate.current) }
            operationActive = gate.isActive
        }
    }

    /// Starts the window's one lab operation; nil when another one runs (show `Shell.busyMessage`). `onCancel` runs on
    /// Esc or close for work that stops another way, such as a training run pausing at its next checkpoint.
    func beginOperation(onCancel: (() -> Void)? = nil) -> Cancellation? {
        let token = gate.begin(onCancel: onCancel)
        operationActive = gate.isActive
        return token
    }

    /// Takes the operation with a cancellation the caller already made (Enrich's job); false when another one runs.
    func adoptOperation(_ token: Cancellation) -> Bool {
        let taken = gate.adopt(token)
        operationActive = gate.isActive
        return taken
    }

    func endOperation(_ token: Cancellation?) {
        gate.end(token)
        operationActive = gate.isActive
    }

    /// Anything Esc stops and closing waits for.
    var workActive: Bool { gate.isActive || aiOperation != nil || training.isRunning }

    /// Esc (outside a text field) and the first close: cancel the lab operation and any model start or check.
    func stopActiveWork() {
        gate.cancel()
        aiOperation?.cancel()
        if training.isRunning { training.stop() }
    }

    /// The status bar text: the working hint while a lab operation runs, otherwise what a page reported, otherwise ready.
    var statusText: String { operationActive ? Shell.workingStatus : status.isEmpty ? Shell.readyStatus : status }

    func refreshRunning() {
        let next = Shell.running(serving.running.map { ($0.model.name, $0.connection.endpoint) })
        if next != running { running = next }
    }

    /// Opens a title bar search result.
    func open(_ target: SearchTarget) {
        switch target {
        case let .page(name): route = Route(rawValue: name) ?? .home
        case let .modelsView(tab): route = .models; modelsTab = tab
        case let .model(path): route = .models; modelsTab = "Library:" + path
        case let .connection(id): route = .models; modelsTab = "Connections:" + id
        case let .dataset(id): route = .datasets; openDataset = id
        }
    }

    /// The next thing closing does (MainWindow.cs AppWindow.Closing).
    var closeStep: Shell.CloseStep { Shell.closeStep(workActive: workActive, downloadsOpen: downloads != nil && !downloadsClosed) }

    /// Pauses downloads cleanly off the main thread, then calls `done`.
    func pauseDownloads(_ done: @escaping @MainActor () -> Void) {
        guard let downloads, !downloadsClosed else { done(); return }
        guard !downloadsClosing else { return }
        downloadsClosing = true
        Task.detached {
            downloads.close()
            await MainActor.run { self.downloadsClosed = true; self.downloadsClosing = false; done() }
        }
    }

    /// What a close request does now; true when the window may close.
    func closeRequested(theme: ThemeModel, then close: @escaping @MainActor () -> Void) -> Bool {
        switch closeStep {
        case .stopWork:
            stopActiveWork()
            status = Shell.stoppingStatus
            return false
        case .pauseDownloads:
            pauseDownloads(close)
            return false
        case .close:
            theme.savePlacement()
            return true
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?
    var theme: ThemeModel?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// ⌘Q follows the same steps as closing the window: stop work first, then pause downloads, then quit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated { () -> NSApplication.TerminateReply in
            guard let model, let theme else { return .terminateNow }
            switch model.closeStep {
            case .stopWork:
                _ = model.closeRequested(theme: theme) {}
                return .terminateCancel
            case .pauseDownloads:
                model.pauseDownloads { NSApp.reply(toApplicationShouldTerminate: true) }
                return .terminateLater
            case .close:
                theme.savePlacement()
                return .terminateNow
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            model?.serving.stopAll()
            model?.downloads?.close()
            if model?.training.isRunning == true { model?.training.stop() }
        }
    }
}

@main
struct AiGymApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel()
    @StateObject private var theme = ThemeModel()

    var body: some Scene {
        WindowGroup("AI Gym") {
            Themed { MainView() }
                .environmentObject(model)
                .environmentObject(theme)
                .preferredColorScheme(theme.scheme)
                .frame(minWidth: 980, minHeight: 640)
                .background(WindowShell(model: model, theme: theme))
                .onAppear { delegate.model = model; delegate.theme = theme }
        }
        .defaultSize(width: 1320, height: 860)
        .commands { SidebarCommands() }
    }
}

struct MainView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var theme: ThemeModel
    @Environment(\.gym) var gym
    @State private var searchText = ""
    @State private var searching = false
    @State private var searchCommands: [(label: String, target: SearchTarget)] = []

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 8) {
                List(selection: $model.route) {
                    ForEach(Route.allCases.filter { $0 != .appearance }) { route in
                        Label(route.rawValue, systemImage: route.symbol).tag(route)
                    }
                }
                .listStyle(.sidebar)
                Picker("Color mode", selection: Binding(get: { theme.appearance.theme }, set: { value in theme.update { $0.theme = value } })) {
                    Image(systemName: "desktopcomputer").help("Follow the system").tag("Default")
                    Image(systemName: "sun.max").help("Light").tag("Light")
                    Image(systemName: "moon").help("Dark").tag("Dark")
                }
                .pickerStyle(.segmented).labelsHidden().padding(.horizontal, 12)
                Button { model.route = .appearance } label: { Label("Appearance", systemImage: "paintpalette").frame(maxWidth: .infinity, alignment: .leading) }
                    .buttonStyle(.borderless).padding(.horizontal, 14).padding(.bottom, 10)
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 232)
        } detail: {
            VStack(spacing: 0) {
                Group {
                    switch model.route ?? .home {
                    case .home: HomeView()
                    case .datasets: DatasetsView()
                    case .training: TrainingView()
                    case .compare: CompareView()
                    case .lab: LabView()
                    case .models: ModelsView()
                    case .appearance: AppearanceView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                statusStrip
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                HStack(spacing: 8) {
                    if let icon = PoseCache.image(Brand.iconURL) { Image(nsImage: icon).resizable().frame(width: 22, height: 22) }
                    Text("AI Gym").font(.headline)
                }
            }
            // The models AI Gym is serving ride in the title bar, so they stay in view on every page.
            ToolbarItem(placement: .primaryAction) {
                if let running = model.running {
                    Pill(running.text, color: gym.accent)
                        .lineLimit(1).truncationMode(.tail).frame(maxWidth: 280)
                        .help(running.tooltip)
                        .accessibilityLabel(running.accessibility)
                }
            }
        }
        .navigationTitle("")
        .searchable(text: $searchText, isPresented: $searching, placement: .toolbar, prompt: TitleSearch.placeholder)
        .searchSuggestions {
            ForEach(TitleSearch.filter(searchCommands.map(\.label), searchText), id: \.self) { label in
                Text(label).searchCompletion(label)
            }
        }
        .onSubmit(of: .search) { submitSearch() }
        .onChange(of: searching) { _, open in if open { loadSearch() } }
        .background(shortcuts)
        // The running model is live state, so it is re-read on a short timer instead of hooking every page.
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in model.refreshRunning() }
        .onAppear {
            model.refreshRunning()
            if let problem = theme.appearance.readError { model.status = problem }
        }
        .alert("Appearance could not be saved", isPresented: Binding(get: { theme.saveError != nil }, set: { if !$0 { theme.saveError = nil } })) {
            Button("OK", role: .cancel) { theme.saveError = nil }
        } message: { Text(theme.saveError ?? "") }
    }

    /// Slim strip under every page: what the app is doing now, and the build that is running. A lab operation swaps the
    /// idle dot for a spinner.
    var statusStrip: some View {
        HStack(spacing: 8) {
            if model.operationActive {
                ProgressView().controlSize(.mini).frame(width: 12, height: 12)
            } else {
                Circle().fill(gym.accent).frame(width: 6, height: 6)
            }
            Text(model.statusText).lineLimit(1).truncationMode(.tail).accessibilityAddTraits(.updatesFrequently)
            Spacer()
            DownloadTray()
            Text("AI Gym \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? AiGymVersion.current)")
        }
        .font(.system(size: 12)).foregroundStyle(gym.muted)
        .padding(.horizontal, 14).padding(.vertical, 5)
        .background(gym.chrome)
    }

    /// ⌘K focuses the search (Ctrl+K on Windows); Esc stops the running work at its next safe point, except while a
    /// text field is being edited, where Esc keeps its usual meaning.
    var shortcuts: some View {
        ZStack {
            Button("Search pages, models and datasets") { searching = true }
                .keyboardShortcut("k", modifiers: .command)
            if model.workActive {
                Button("Stop the running work") {
                    if NSApp.keyWindow?.firstResponder is NSText { return }
                    model.stopActiveWork()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
    }

    /// Every page and view, then the scanned models and saved connections, then the saved datasets, read when the
    /// search opens so the list is current.
    func loadSearch() {
        let models = model.scannedModels
        searchCommands = TitleSearch.commands(models: models, connections: [], datasets: [])
        runInBackground({ () -> [(label: String, target: SearchTarget)] in
            let datasets = Datasets.load().datasets.map { (id: $0.id, name: $0.name) }
            return TitleSearch.commands(models: models, connections: Connections.load(), datasets: datasets)
        }, done: { commands in searchCommands = commands }, failed: { _ in })
    }

    func submitSearch() {
        let labels = searchCommands.map(\.label)
        guard let label = TitleSearch.submit(labels, text: searchText, chosen: labels.contains(searchText) ? searchText : nil),
              let target = searchCommands.first(where: { $0.label == label })?.target else { return }
        searchText = ""
        searching = false
        model.open(target)
    }
}

/// Reaches the NSWindow behind the SwiftUI scene for what SwiftUI does not offer: restoring the saved placement from
/// appearance.json, tracking moves and resizes, and asking AppModel before the window closes.
struct WindowShell: NSViewRepresentable {
    let model: AppModel
    let theme: ThemeModel

    func makeNSView(context: Context) -> ShellView { ShellView(model: model, theme: theme) }
    func updateNSView(_ view: ShellView, context: Context) {}

    final class ShellView: NSView {
        let model: AppModel
        let theme: ThemeModel
        private var closeGuard: CloseGuard?
        private var observers: [NSObjectProtocol] = []
        private var restored = false

        init(model: AppModel, theme: ThemeModel) {
            self.model = model; self.theme = theme
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, !restored else { return }
            restored = true
            // appearance.json is the one record of placement, as on Windows, so macOS does not also restore the frame.
            window.isRestorable = false
            // After SwiftUI's own first sizing, so the saved frame wins.
            Task { @MainActor [weak self, weak window] in
                guard let self, let window else { return }
                self.restore(window)
                self.track(window)
                let guardian = CloseGuard(window: window) { [weak self, weak window] in
                    guard let self else { return true }
                    return MainActor.assumeIsolated { self.model.closeRequested(theme: self.theme) { window?.performClose(nil) } }
                }
                self.closeGuard = guardian
            }
        }

        /// Primary-screen height: AppKit's origin is the bottom left of the primary display, Windows' the top left.
        var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

        func restore(_ window: NSWindow) {
            guard let saved = theme.window else { return }
            let screens = NSScreen.screens.map { s in
                (x: Int(s.visibleFrame.minX), y: Int(primaryHeight - s.visibleFrame.maxY), width: Int(s.visibleFrame.width), height: Int(s.visibleFrame.height))
            }
            guard saved.restorable(on: screens) else { return }
            let frame = NSRect(x: CGFloat(saved.x), y: primaryHeight - CGFloat(saved.y) - CGFloat(saved.height), width: CGFloat(saved.width), height: CGFloat(saved.height))
            window.setFrame(frame, display: true)
            if saved.maximized && !window.isZoomed { window.zoom(nil) }
        }

        /// TrackPlacement: keeps the latest frame in memory; it is written to appearance.json when the window closes.
        func track(_ window: NSWindow) {
            let names: [Notification.Name] = [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
                                              NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification]
            for name in names {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self, weak window] _ in
                    guard let self, let window else { return }
                    MainActor.assumeIsolated { self.record(window) }
                })
            }
        }

        @MainActor
        func record(_ window: NSWindow) {
            let f = window.frame
            let frame = (x: Int(f.minX), y: Int(primaryHeight - f.maxY), width: Int(f.width), height: Int(f.height))
            let maximized = window.isZoomed || window.styleMask.contains(.fullScreen)
            theme.window = SavedWindowPlacement.tracked(theme.window, frame: frame, maximized: maximized, minimized: window.isMiniaturized)
        }
    }
}

/// Asks before the window closes (the red button or ⌘W) by standing in as the window's delegate and passing every
/// other delegate message on to the one SwiftUI installed.
final class CloseGuard: NSObject, NSWindowDelegate {
    private weak var original: NSWindowDelegate?
    private let shouldClose: () -> Bool

    init(window: NSWindow, shouldClose: @escaping () -> Bool) {
        self.original = window.delegate
        self.shouldClose = shouldClose
        super.init()
        window.delegate = self
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard shouldClose() else { return false }
        return original?.windowShouldClose?(sender) ?? true
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || (original?.responds(to: selector) ?? false)
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        original?.responds(to: selector) == true ? original : super.forwardingTarget(for: selector)
    }
}
