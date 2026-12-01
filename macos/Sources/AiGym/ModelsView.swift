import AiGymCore
import SwiftUI

/// Models & connections: local models (scan, start, stop, setup) and saved loopback connections.
struct ModelsView: View {
    enum Tab: String, CaseIterable { case library = "Library", running = "Running", setup = "Setup", connections = "Connections" }
    static let devices: [(String, String)] = [("CPU", "cpu"), ("GPU · NVIDIA CUDA", "cuda"), ("GPU · AMD ROCm", "rocm"), ("GPU · Intel XPU", "xpu")]
    static let contexts = [2048, 4096, 8192, 16384, 32768]

    @EnvironmentObject var model: AppModel
    @Environment(\.gym) var gym
    @State private var tab = Tab.library
    @State private var notice: Notice?
    @State private var models: [LocalModel] = []
    @State private var scanning = false
    @State private var search = ""
    @State private var device = 0
    @State private var context = 0
    @State private var settings: JSON = .object([])
    @State private var llama = ""
    @State private var python = ""
    @State private var includeCommon = true
    @State private var connections: [Connection] = []
    @State private var editing: Connection?
    @State private var name = "Local AI connection"
    @State private var endpoint = "http://127.0.0.1:8080/"
    @State private var modelId = ""
    @State private var key = ""
    @State private var remember = false

    var filtered: [LocalModel] {
        let text = search.lowercased()
        return models.filter { text.isEmpty || $0.name.lowercased().contains(text) || $0.format.lowercased().contains(text) }
    }

    var body: some View {
        Page("Models & connections", "Find local models, start them on this Mac, and save loopback connections.") {
            NoticeBar(notice: $notice)
            Picker("View", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented).labelsHidden().frame(width: 460)
            switch tab {
            case .library: library
            case .running: running
            case .setup: setup
            case .connections: connectionsView
            }
        }
        .task(id: model.revision) { refresh() }
    }

    var library: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack { TextField("Filter by name or format", text: $search); Button("Scan library") { scan() } }
            HStack {
                Picker("Compute", selection: $device) { ForEach(Array(Self.devices.enumerated()), id: \.offset) { Text($0.element.0).tag($0.offset) } }.frame(width: 260)
                Picker("Serving context", selection: $context) { ForEach(Array(Self.contexts.enumerated()), id: \.offset) { Text("\($0.element) tokens").tag($0.offset) } }.frame(width: 260)
                Spacer()
            }
            Muted(scanning ? "Scanning…" : "\(models.count) local models and files · \(models.filter { $0.task == "Chat" }.count) supported for local serving · \(model.serving.running.count) running")
            if filtered.isEmpty && !models.isEmpty && !scanning {
                Card { EmptyState(moment: "models.no-matches", title: "No models match", detail: "Try a different name or capability, or scan other folders under Setup.") { Button("Clear filter") { search = "" } } }
            }
            ForEach(filtered.prefix(300)) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name)
                        Muted("\(item.format)\(item.size > 0 ? String(format: " · %.1f GiB", Double(item.size) / 1_073_741_824) : "") · \(item.note)", small: true)
                    }
                    Spacer()
                    Pill(item.task, color: item.task == "Chat" ? gym.accent : nil)
                    Button("Start & connect") { start(item) }.buttonStyle(.borderedProminent).disabled(item.task != "Chat")
                }
                .padding(10).background(RoundedRectangle(cornerRadius: 10).fill(gym.panel)).overlay(RoundedRectangle(cornerRadius: 10).stroke(gym.border))
            }
        }
    }

    var running: some View {
        VStack(alignment: .leading, spacing: 10) {
            let alive = model.serving.running
            if alive.isEmpty {
                Card { EmptyState(moment: "models.serving-empty", title: "Nothing running here yet", detail: "Choose a model from your collection, then start it. AI Gym checks its capability and saves a connection for Compare models and Agent lab.") }
            }
            ForEach(alive) { server in
                HStack {
                    VStack(alignment: .leading, spacing: 2) { Text(server.connection.displayName); Muted("\(server.connection.endpoint) · \(server.connection.model)", small: true) }
                    Spacer()
                    Pill("Running", color: gym.success)
                    Button("Stop") { model.serving.stop(server); model.changed() }
                }
                .padding(10).background(RoundedRectangle(cornerRadius: 10).fill(gym.panel)).overlay(RoundedRectangle(cornerRadius: 10).stroke(gym.border))
            }
        }
    }

    var setup: some View {
        VStack(spacing: 14) {
            Card {
                Heading("Model locations")
                let locations = (settings["Locations"]?.array ?? []).compactMap { $0["Path"]?.string }
                if locations.isEmpty { Muted("No folders added. Common folders are still scanned when switched on.") }
                ForEach(locations, id: \.self) { path in
                    HStack { Text(path); Spacer(); Button("Remove") { removeLocation(path) } }
                }
                Button("Add folder…") { addLocation() }
                Toggle("Include common model folders (Hugging Face cache, Ollama, llama.cpp cache and Unsloth)", isOn: $includeCommon)
            }
            Card {
                HStack { Heading("Runtimes"); Spacer(); Pose(moment: "runtime.setup", width: 117) }
                Muted("GGUF models run with llama.cpp's llama-server (brew install llama.cpp). Transformers models run with Serve-Transformers.py in your Python environment (torch and transformers).")
                TextField("llama-server path (empty: find it on PATH or in Homebrew)", text: $llama)
                TextField("Python for Transformers models (empty: active environment or python3)", text: $python)
                Button("Save setup") { saveSetup() }.buttonStyle(.borderedProminent)
            }
        }
    }

    var connectionsView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Heading("Saved connections"); Spacer(); Pose(moment: "models.connections", width: 96); Button("New connection") { edit(nil) } }
            ForEach(connections) { c in
                Button { edit(c) } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) { Text(c.displayName); Muted("\(c.endpoint) · \(c.model)", small: true) }
                        Spacer()
                        let last = c.lastCheck(.chat) ?? c.lastCheck(.models)
                        Pill(last?["State"]?.string ?? "Not checked", color: last.map { gym.tone($0["State"]?.string ?? "") })
                    }
                    .padding(10).background(RoundedRectangle(cornerRadius: 10).fill(editing?.id == c.id ? gym.tint : gym.panel)).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Card {
                Heading("Connection")
                TextField("Name", text: $name)
                TextField("Address (loopback only, e.g. http://127.0.0.1:8080/)", text: $endpoint)
                TextField("Exact model ID", text: $modelId)
                SecureField("API key (optional)", text: $key)
                Toggle("Remember the API key in the macOS Keychain", isOn: $remember)
                HStack {
                    Button("Save") { saveConnection() }.buttonStyle(.borderedProminent)
                    Button("Check models") { runCheck(.models) }
                    Button("Check chat") { runCheck(.chat) }
                    Spacer()
                    Button("Remove", role: .destructive) { if let editing { try? Connections.remove(editing.id); edit(nil); refresh() } }.disabled(editing == nil)
                }
                ForEach(Array((editing?.checks ?? []).enumerated()), id: \.offset) { _, check in
                    HStack {
                        Pill(check["State"]?.string ?? "", color: gym.tone(check["State"]?.string ?? ""))
                        Muted("\(check["Capability"]?.int == 0 ? "Models" : "Chat") · \(check["Detail"]?.string ?? "")", small: true)
                    }
                }
            }
        }
    }

    func refresh() {
        settings = Models.librarySettings()
        llama = settings["LlamaServer"]?.string ?? ""
        python = settings["Python"]?.string ?? ""
        includeCommon = settings["IncludeCommon"]?.bool ?? true
        connections = Connections.load()
        if models.isEmpty && !scanning { scan() }
    }

    func scan() {
        scanning = true
        runInBackground({ Models.scan(Models.roots()) }, done: { found in models = found; scanning = false }, failed: { error in scanning = false; notice = Notice(text: describe(error), tone: .error) })
    }

    func start(_ item: LocalModel) {
        let dev = Self.devices[device].1, ctx = Self.contexts[context]
        let serving = model.serving
        model.status = "Starting \(item.name)…"
        runInBackground({ try serving.start(item, device: dev, context: ctx, cancelled: Cancellation()) { text in Task { @MainActor in model.status = "\(item.name) · \(text)" } } }, done: { server in
            model.status = ""
            notice = Notice(text: "\(item.name) is running at \(server.connection.endpoint) and saved as a connection.", tone: .success)
            tab = .running
            model.changed()
        }, failed: { error in
            model.status = ""
            notice = Notice(text: describe(error), tone: .error)
        })
    }

    func addLocation() {
        guard let url = chooseFolder("Add a model folder") else { return }
        var locations = settings["Locations"]?.array ?? []
        if !locations.contains(where: { $0["Path"]?.string == url.path }) {
            locations.append(.object([("Name", .string(url.lastPathComponent)), ("Path", .string(url.path)), ("Custom", true)]))
            settings = settings.setting("Locations", .array(locations))
            try? Models.saveLibrarySettings(settings)
        }
        scan()
    }

    func removeLocation(_ path: String) {
        settings = settings.setting("Locations", .array((settings["Locations"]?.array ?? []).filter { $0["Path"]?.string != path }))
        try? Models.saveLibrarySettings(settings)
    }

    func saveSetup() {
        settings = settings.setting("IncludeCommon", .bool(includeCommon)).setting("LlamaServer", .string(llama)).setting("Python", .string(python))
        do { try Models.saveLibrarySettings(settings); notice = Notice(text: "Setup saved.", tone: .success); scan() }
        catch { notice = Notice(text: describe(error), tone: .error) }
    }

    func edit(_ c: Connection?) {
        editing = c
        name = c?.name ?? "Local AI connection"
        endpoint = c?.endpoint ?? "http://127.0.0.1:8080/"
        modelId = c?.model ?? ""
        key = c.map { Keys.shared.get($0.id) } ?? ""
        remember = false
    }

    func formConnection() throws -> Connection {
        let normalized = try Connections.validate(endpoint)
        var c = Connection(id: editing?.id ?? UUID().uuidString.lowercased(), name: name.trimmingCharacters(in: .whitespaces).isEmpty ? "Local AI connection" : name, endpoint: normalized, model: modelId.trimmingCharacters(in: .whitespaces))
        if let old = editing {
            let sameTarget = old.endpoint == c.endpoint && Keys.shared.get(old.id) == key
            c.checks = old.checks.filter { sameTarget && ($0["Capability"]?.int == 0 || old.model == c.model) }
            c.managedCapability = old.endpoint == c.endpoint && old.model == c.model ? old.managedCapability : nil
            if sameTarget && old.model == c.model { c.requestBudget = old.requestBudget; c.observedContext = old.observedContext }
            c.extra = old.extra
        }
        return c
    }

    func saveConnection() {
        do {
            let c = try formConnection()
            Keys.shared.set(c.id, key, remember: remember)
            try Connections.upsert(c)
            notice = Notice(text: "Connection saved.", tone: .success)
            connections = Connections.load()
            edit(connections.first { $0.id == c.id })
        } catch { notice = Notice(text: describe(error), tone: .error) }
    }

    func runCheck(_ capability: Capability) {
        let c: Connection
        do { c = try formConnection() } catch { notice = Notice(text: describe(error), tone: .error); return }
        let secret = key
        Keys.shared.set(c.id, secret, remember: remember)
        runInBackground({ () -> Connection in
            var checked = c
            Connections.record(&checked, Connections.check(c, capability, key: secret))
            try Connections.upsert(checked)
            return checked
        }, done: { checked in
            connections = Connections.load()
            edit(checked)
            let last = checked.lastCheck(capability)
            notice = Notice(text: "\(capability == .models ? "Models" : "Chat") check: \(last?["State"]?.string ?? "") · \(last?["Detail"]?.string ?? "")", tone: last?["State"]?.string == "Passed" ? .success : .warn)
        }, failed: { error in notice = Notice(text: describe(error), tone: .error) })
    }
}
