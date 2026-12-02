import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#endif

/// Models & connections: find local models, start them on loopback and save the connection.
/// Mirrors ModelDiscovery.cs, ModelAdapters.cs and ModelServing.cs for llama.cpp GGUF and standard Transformers models.
public struct LocalModel: Identifiable, Hashable, Sendable {
    public let name, path, format, task, note: String
    public let size: Int64
    public var id: String { path }
    public var isGGUF: Bool { format == "GGUF" }
    public init(name: String, path: String, format: String, task: String, note: String, size: Int64) {
        self.name = name; self.path = path; self.format = format; self.task = task; self.note = note; self.size = size
    }
}

public final class ModelServer: Identifiable, @unchecked Sendable {
    public let model: LocalModel
    public let connection: Connection
    public let process: Process
    public let adapter: String?
    /// The context asked for at launch, the runtime executable and its log, for Running → Diagnostics.
    public let requestedContext: Int?
    public let runtime: String
    public let log: String
    public var id: String { connection.id + connection.endpoint }
    public init(model: LocalModel, connection: Connection, process: Process, adapter: String?, requestedContext: Int? = nil, runtime: String = "", log: String = "") {
        self.model = model; self.connection = connection; self.process = process; self.adapter = adapter
        self.requestedContext = requestedContext; self.runtime = runtime; self.log = log
    }
    /// The server is alive and its saved connection's last chat check passed.
    public var chatPassed: Bool { process.isRunning && connection.lastCheck(.chat)?["State"]?.string == "Passed" }
}

/// "Use in Compare" (MainWindow.ModelLibrary.cs, OpenModelInCompare): offered only while this session serves the model
/// and its chat check passed. Choosing it opens Compare models with that connection as the candidate; nothing is sent.
public enum UseInCompare {
    public static let title = "Use in Compare"
    public static let note = "Use in Compare opens Compare models with this model as the candidate. Nothing is sent until you start the comparison."

    /// The connection to compare for a running server, or nil when it should not be offered.
    public static func candidate(_ server: ModelServer?) -> String? {
        guard let server, server.chatPassed else { return nil }
        return server.connection.id
    }

    /// The connection for a library model this session is serving (path and adapter must match), or nil.
    public static func candidate(_ serving: Serving, modelPath: String, adapter: String? = nil) -> String? {
        candidate(serving.running.first { $0.model.path == modelPath && $0.adapter == adapter })
    }

    /// The Compare hand-off: the wanted connection becomes the candidate, and the baseline moves off it.
    /// Returns nil when the connection is no longer saved (Compare keeps its own choice then).
    public static func open(_ wanted: String, baseline: String, connections: [Connection]) -> (baseline: String, candidate: String)? {
        guard connections.contains(where: { $0.id == wanted }) else { return nil }
        let base = baseline == wanted || !connections.contains(where: { $0.id == baseline }) ? connections.first { $0.id != wanted }?.id ?? "" : baseline
        return (base, wanted)
    }
}

public enum Models {
    static let skip: Set<String> = [".git", "node_modules", "venv", ".venv", "Lib", "Scripts", "__pycache__", ".locks", ".no_exist", "blobs", ".aigym-downloads", ".db-cowboy-downloads"]
    static let inventoryName = try! NSRegularExpression(pattern: "(rerank|embed|bge|mmproj|clip|vision)", options: .caseInsensitive)
    static let splitGGUF = try! NSRegularExpression(pattern: #"-\d{5}-of-\d{5}$"#)
    public static let ports = 18210..<18230

    /// model-library.json with defaults filled in. An unreadable file reads as the defaults (see `librarySettingsError`)
    /// and `saveLibrarySettings` refuses to replace it, as Windows keeps it (ModelLibrarySettings, readable = false).
    public static func librarySettings() -> JSON {
        var result: JSON = readLibrarySettings().json ?? .object([])
        for (key, def) in [("Locations", JSON.array([])), ("LlamaServer", ""), ("Python", ""), ("IncludeCommon", true), ("QuantizedPython", ""), ("UseManagedLlama", .null), ("ManagedCuda", .null)] where result[key] == nil {
            result = result.setting(key, def)
        }
        return result
    }

    public static func saveLibrarySettings(_ value: JSON) throws {
        if readLibrarySettings().error != nil { throw LabError(libraryRepairMessage) }
        try Store.write("model-library.json", value)
    }

    public static let libraryRepairMessage = "Repair model-library.json before changing settings; the unreadable file is preserved."
    /// Windows' notice when a model is started while the settings are unreadable.
    public static let libraryStartRepairMessage = "Repair the unreadable model settings before starting a server."

    /// "Model settings could not be read: …" when model-library.json exists but cannot be read; nil otherwise.
    public static func librarySettingsError() -> String? {
        readLibrarySettings().error.map { "Model settings could not be read: " + $0 }
    }

    /// The checks Windows makes: an object whose Locations (when present) is a list of at most 30 absolute paths.
    static func readLibrarySettings() -> ProfileRead {
        Store.profile("model-library.json") { value in
            guard value.pairs != nil else { return "The file does not hold model settings." }
            for key in ["LlamaServer", "Python", "QuantizedPython"] { if let v = value[key], !v.isNull, v.string == nil { return "\(key) must be text." } }
            if let v = value["IncludeCommon"], v.bool == nil { return "IncludeCommon must be true or false." }
            guard let locations = value["Locations"], !locations.isNull else { return nil }
            guard let items = locations.array, items.count <= 30,
                  items.allSatisfy({ ($0["Path"]?.string).map { !Store.isBlank($0) && $0.hasPrefix("/") } ?? false }) else { return "Invalid model location settings." }
            return nil
        }
    }

    public static func commonRoots() -> [URL] {
        let env = ProcessInfo.processInfo.environment, home = NSHomeDirectory()
        let hub = env["HF_HUB_CACHE"] ?? env["HUGGINGFACE_HUB_CACHE"] ?? ((env["HF_HOME"] ?? home + "/.cache/huggingface") + "/hub")
        return [hub, env["OLLAMA_MODELS"] ?? home + "/.ollama/models", env["LLAMA_CACHE"] ?? home + "/Library/Caches/llama.cpp",
                home + "/.cache/llama.cpp", home + "/.unsloth/models", home + "/.unsloth/studio/models"].map { URL(fileURLWithPath: $0) }
    }

    /// The common folders by name, as ModelDiscovery.CommonLocations lists them for this Mac.
    public static func commonLocations() -> [ModelLocation] {
        let names = ["Hugging Face", "Ollama", "llama.cpp", "llama.cpp user cache", "Unsloth", "Unsloth Studio"]
        var seen = Set<String>()
        return zip(names, commonRoots()).compactMap { name, url in seen.insert(url.path).inserted ? ModelLocation(name: name, path: url.path) : nil }
    }

    /// The custom folders saved in model-library.json.
    public static func customLocations(_ settings: JSON = librarySettings()) -> [ModelLocation] {
        (settings["Locations"]?.array ?? []).compactMap { item in
            item["Path"]?.string.map { ModelLocation(name: item["Name"]?.string ?? URL(fileURLWithPath: $0).lastPathComponent, path: $0, custom: true) }
        }
    }

    /// What a scan reads, in Windows' order: common folders (when included), custom folders, then verified downloads
    /// wherever their storage is. Each folder appears once.
    public static func locations(_ settings: JSON = librarySettings()) -> [ModelLocation] {
        var all = (settings["IncludeCommon"]?.bool ?? true ? commonLocations() : []) + customLocations(settings)
        all += ModelDownloads.readyFolders().map { ModelLocation(name: "Downloaded · " + $0.repository, path: $0.folder) }
        var seen = Set<String>()
        return all.filter { seen.insert(($0.path as NSString).standardizingPath).inserted }
    }

    public static func roots() -> [URL] { locations().map { URL(fileURLWithPath: $0.path) } }

    /// Names a model from a verified download after its repository, as Windows' DownloadIdentity does.
    public static func downloadIdentity(_ models: [LocalModel]) -> [LocalModel] {
        let ready = ModelDownloads.readyFolders()
        guard !ready.isEmpty else { return models }
        return models.map { m in
            guard let job = ready.first(where: { m.path == $0.folder || m.path.hasPrefix($0.folder + "/") }) else { return m }
            let name = job.name + (job.format == "GGUF" ? " · " + URL(fileURLWithPath: m.path).deletingPathExtension().lastPathComponent : "")
            return LocalModel(name: name, path: m.path, format: m.format, task: m.task, note: m.note + " · Downloaded from " + job.repository, size: m.size)
        }
    }

    static func adapters() -> [String: String] {
        guard let json = try? Store.readJSON(Training.runtimeDir.appendingPathComponent("ModelAdapters.json")), let pairs = json.pairs else { return [:] }
        return Dictionary(pairs.compactMap { k, v in v.string.map { (k, $0) } }, uniquingKeysWith: { a, _ in a })
    }

    static func quantization(_ config: JSON) -> String {
        guard let q = config["quantization_config"], q.pairs != nil else { return "" }
        let method = (q["quant_method"]?.string ?? "").lowercased()
        let bits = q["bits"]?.int ?? q["w_bit"]?.int
        let group = q["group_size"]?.int ?? q["q_group_size"]?.int
        if ["gptq", "gptq_v2"].contains(method), bits == 4, [-1, 32, 64, 128].contains(group ?? 0), !(q["dynamic"]?.bool ?? false) { return "GPTQ · 4-bit" }
        if method == "awq", bits == 4, (q["version"]?.string ?? "gemm").lowercased() == "gemm", [-1, 32, 64, 128].contains(group ?? 0) { return "AWQ · 4-bit" }
        return "\(method.isEmpty ? "unknown" : method) quantization"
    }

    /// ModelAdapters.TextSupport: a supported architecture with a tokenizer and complete weights.
    static func textSupport(_ folder: URL, _ config: JSON, families: [String: String]) -> String? {
        let fm = FileManager.default
        func has(_ name: String) -> Bool { fm.fileExists(atPath: folder.appendingPathComponent(name).path) }
        let kind = config["model_type"]?.string ?? ""
        guard let family = families[kind] else { return nil }
        guard (config["architectures"]?.array ?? []).contains(where: { $0.string == family }) else { return "Inventory only: this configuration is not the supported text-generation architecture for \(kind)." }
        let q = quantization(config)
        if has("adapter_config.json") { return "Inventory only: adapter-only bundles require a dedicated runtime." }
        if !q.isEmpty && !q.hasPrefix("GPTQ") && !q.hasPrefix("AWQ") { return "Inventory only: \(q). Use a compatible external server." }
        if !q.isEmpty && ["t5", "bart"].contains(kind) { return "Inventory only: quantized encoder-decoder models are not supported by this adapter." }
        if !has("tokenizer_config.json") || !["tokenizer.json", "tokenizer.model", "spiece.model", "vocab.json"].contains(where: has) {
            return "Needs local files: tokenizer configuration or tokenizer assets are missing. Add the complete model folder and scan again."
        }
        if !has("model.safetensors") {
            guard let index = try? Store.readJSON(folder.appendingPathComponent("model.safetensors.index.json")), let map = index["weight_map"]?.pairs else {
                return "Needs local files: model.safetensors or a complete safetensors index is missing."
            }
            let shards = Set(map.compactMap { $0.1.string })
            if shards.count > 256 || !shards.allSatisfy(has) { return "Needs local files: some weight shards are missing." }
        }
        return "Python · Transformers" + (q.isEmpty ? "" : " · \(q)")
    }

    static func displayName(_ folder: URL) -> String {
        let parent = folder.deletingLastPathComponent()
        if parent.lastPathComponent == "snapshots", parent.deletingLastPathComponent().lastPathComponent.hasPrefix("models--") {
            return String(parent.deletingLastPathComponent().lastPathComponent.dropFirst(8)).replacingOccurrences(of: "--", with: "/", options: [], range: nil)
        }
        if folder.lastPathComponent.count == 40, folder.lastPathComponent.allSatisfy(\.isHexDigit) { return parent.lastPathComponent }
        return folder.lastPathComponent
    }

    public static func scan(_ roots: [URL], cancelled: Cancellation? = nil) -> [LocalModel] {
        inventory(roots.map { ModelLocation(name: $0.lastPathComponent, path: $0.path) }, cancelled: cancelled).models
    }

    /// A file system error in the scan's own words, and whether macOS privacy controls refused it (EPERM, the
    /// Files and Folders / Full Disk Access refusal) rather than ordinary permissions.
    static func readFailure(_ error: Error) -> (message: String, blocked: Bool) {
        let ns = error as NSError
        let posix = (ns.userInfo[NSUnderlyingErrorKey] as? NSError).flatMap { $0.domain == NSPOSIXErrorDomain ? Int32($0.code) : nil }
            ?? (ns.domain == NSPOSIXErrorDomain ? Int32(ns.code) : nil)
        if let posix { return (String(cString: strerror(posix)), posix == EPERM) }
        return (ns.localizedDescription, false)
    }

    /// ModelDiscovery.Scan: a read-only inventory with Windows' limits (64 folders, depth 14, 60,000 entries,
    /// 2,000 models) and up to 100 notes about unreadable paths and skipped directory links. Linked files are read
    /// through their target, as Windows does, so Hugging Face cache snapshots are found; linked folders are not entered.
    public static func inventory(_ locations: [ModelLocation], cancelled: Cancellation? = nil, maxEntries: Int = 60000) -> ModelInventory {
        let fm = FileManager.default
        let families = adapters()
        var models: [LocalModel] = [], seen = Set<String>(), visited = Set<String>(), entries = 0, notes: [String] = []
        var limited = locations.count > 64, blocked = false
        func note(_ text: String) { if notes.count < 100 { notes.append(text) } }
        func fileSize(_ url: URL) -> Int64 {
            Int64((try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        scanning: for location in locations.prefix(64) {
            var isFolder: ObjCBool = false
            guard fm.fileExists(atPath: location.path, isDirectory: &isFolder), isFolder.boolValue else { continue }
            var stack: [(URL, Int)] = [(URL(fileURLWithPath: location.path).standardizedFileURL, 0)]
            while let (folder, depth) = stack.popLast() {
                if cancelled?.isCancelled == true { return ModelInventory(models: models, notes: notes, filesSeen: entries, limited: limited, cancelled: true, redirectionBlocked: blocked) }
                guard visited.insert(folder.path).inserted else { continue }
                if entries >= maxEntries { limited = true; break scanning }
                let children: [URL]
                // By name: macOS lists a folder under its resolved path (/private/var for /var), which would not match the
                // folder the person chose.
                do { children = try fm.contentsOfDirectory(atPath: folder.path).map { folder.appendingPathComponent($0) } }
                catch {
                    let failure = readFailure(error)
                    blocked = blocked || failure.blocked
                    note("Skipped unreadable location: " + folder.path + " · " + failure.message)
                    continue
                }
                let names = Set(children.map(\.lastPathComponent))
                if names.contains("config.json"), names.contains(where: { $0.hasSuffix(".safetensors") }),
                   let size = try? fm.attributesOfItem(atPath: folder.appendingPathComponent("config.json").path)[.size] as? Int, size <= 256 * 1024,
                   let config = try? Store.readJSON(folder.appendingPathComponent("config.json")) {
                    let support = textSupport(folder, config, families: families) ?? "Inventory only: no AI Gym adapter for this model type."
                    let q = quantization(config)
                    let format = "safetensors · \(config["model_type"]?.string ?? "unknown")" + (q.hasPrefix("GPTQ") || q.hasPrefix("AWQ") ? " · \(q)" : "")
                    let weights = children.filter { $0.pathExtension == "safetensors" }.reduce(Int64(0)) { $0 + fileSize($1) }
                    if models.count < 2000 {
                        models.append(LocalModel(name: displayName(folder), path: folder.path, format: format, task: support.hasPrefix("Python ·") ? "Chat" : "Inventory only", note: support, size: weights))
                    } else { limited = true }
                }
                for child in children {
                    if cancelled?.isCancelled == true { break }
                    entries += 1
                    if entries > maxEntries { limited = true; break }
                    let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
                    if values?.isSymbolicLink == true {
                        var target: ObjCBool = false
                        if fm.fileExists(atPath: child.path, isDirectory: &target), target.boolValue {
                            note("Skipped directory link: " + child.path)
                            continue
                        }
                    } else if values?.isDirectory == true {
                        guard !skip.contains(child.lastPathComponent) else { continue }
                        if depth < 14 { stack.append((child, depth + 1)) } else { limited = true }
                        continue
                    }
                    guard child.pathExtension.lowercased() == "gguf" else { continue }
                    let real = child.resolvingSymlinksInPath().path
                    guard !seen.contains(real) else { continue }
                    let handle: FileHandle
                    do { handle = try FileHandle(forReadingFrom: child) }
                    catch {
                        let failure = readFailure(error)
                        blocked = blocked || failure.blocked
                        note("Skipped unreadable entry: " + child.path + " · " + failure.message)
                        continue
                    }
                    let magic = try? handle.read(upToCount: 4)
                    try? handle.close()
                    guard magic == Data("GGUF".utf8) else { continue }
                    seen.insert(real)
                    guard models.count < 2000 else { limited = true; continue }
                    let stem = child.deletingPathExtension().lastPathComponent
                    let range = NSRange(stem.startIndex..., in: stem)
                    let chat = inventoryName.firstMatch(in: stem, range: range) == nil && splitGGUF.firstMatch(in: stem, range: range) == nil
                    models.append(LocalModel(name: stem, path: child.path, format: "GGUF", task: chat ? "Chat" : "Inventory only",
                                             note: chat ? "llama.cpp" : "Inventory only", size: fileSize(child)))
                }
            }
        }
        let sorted = models.sorted { a, b in
            if (a.task == "Chat") != (b.task == "Chat") { return a.task == "Chat" }
            return a.name.lowercased() < b.name.lowercased()
        }
        return ModelInventory(models: sorted, notes: notes, filesSeen: min(entries, maxEntries), limited: limited,
                              cancelled: cancelled?.isCancelled == true, redirectionBlocked: blocked)
    }

    /// new Guid(SHA-256(task + "\n" + FULLPATH [+ "\n" + ADAPTER])[..16]): the first three groups are little-endian.
    public static func managedId(model: String, adapter: String? = nil, task: String = "Chat") -> String {
        var text = task + "\n" + (model as NSString).standardizingPath.uppercased()
        if let adapter { text += "\n" + (adapter as NSString).standardizingPath.uppercased() }
        let b = SHA256.digest(Array(text.utf8))
        let ordered = [b[3], b[2], b[1], b[0], b[5], b[4], b[7], b[6]] + Array(b[8..<16])
        let hex = ordered.map { String(format: "%02x", $0) }.joined()
        let c = Array(hex)
        return [String(c[0..<8]), String(c[8..<12]), String(c[12..<16]), String(c[16..<20]), String(c[20..<32])].joined(separator: "-")
    }

    public static func freePort() throws -> Int {
        for port in ports {
            // SOCK_STREAM is a plain Int32 on macOS and an enum in glibc.
            #if canImport(Darwin)
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            #else
            let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
            #endif
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(UInt16(port).bigEndian)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            if bound == 0 { return port }
        }
        throw LabError("Ports 18210–18229 are all in use. Stop a model and try again.")
    }

    public static func which(_ name: String) -> String? {
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "") + ":/opt/homebrew/bin:/usr/local/bin"
        return paths.split(separator: ":").map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The llama-server to start: the managed build when the library uses it (ManagedLlamaRuntime.Resolve), otherwise the
    /// saved path. With no choice saved yet and no managed build, a Homebrew llama-server on PATH is still used.
    public static func llamaServer(gpu: Bool = true, backend: String? = nil) -> String? {
        let settings = librarySettings()
        let resolved = ManagedLlama.resolve(settings, gpu: gpu, backend: backend)
        if !resolved.isEmpty && FileManager.default.isExecutableFile(atPath: resolved) { return resolved }
        if settings["UseManagedLlama"]?.bool == true { return nil }
        let configured = settings["LlamaServer"]?.string ?? ""
        return !configured.isEmpty && FileManager.default.isExecutableFile(atPath: configured) ? configured : which("llama-server")
    }

    public static func python() -> String? {
        let configured = librarySettings()["Python"]?.string ?? ""
        if !configured.isEmpty && FileManager.default.isExecutableFile(atPath: configured) { return configured }
        if let venv = ProcessInfo.processInfo.environment["VIRTUAL_ENV"], FileManager.default.isExecutableFile(atPath: venv + "/bin/python3") { return venv + "/bin/python3" }
        return which("python3")
    }

    public static func declaredContext(_ modelDir: String) -> Int? {
        guard let config = try? Store.readJSON(URL(fileURLWithPath: modelDir).appendingPathComponent("config.json")) else { return nil }
        for key in ["max_position_embeddings", "n_positions"] { if let v = config[key]?.int, v >= 64 { return v } }
        return nil
    }
}

/// Owns the model servers this window started; at most three, stopped when the app quits.
public final class Serving: @unchecked Sendable {
    public private(set) var servers: [ModelServer] = []
    let lock = NSLock()
    public init() {}

    public var running: [ModelServer] { lock.lock(); defer { lock.unlock() }; return servers.filter { $0.process.isRunning } }

    /// Every server this window started and has not stopped, including one that exited on its own (Running shows it
    /// as "Stopped unexpectedly").
    public var started: [ModelServer] { lock.lock(); defer { lock.unlock() }; return servers }

    public func start(_ model: LocalModel, device: String, context: Int, adapter: String? = nil, name: String? = nil, deviceName: String? = nil,
                      python: String? = nil, llamaServer: String? = nil, cancelled: Cancellation, progress: @escaping (String) -> Void,
                      phase: ((ModelStartupPhase) -> Void)? = nil) throws -> ModelServer {
        guard model.task == "Chat" else { throw LabError("Only chat models can be started here.") }
        phase?(.inspecting)
        let alive = running
        guard alive.count < 3 else { throw LabError("Three models are already running. Stop one first.") }
        guard !alive.contains(where: { $0.model.path == model.path && $0.adapter == adapter }) else { throw LabError("This model is already running.") }
        let alias = "aigym-chat-" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12))
        let port = try Models.freePort()
        let folder = Store.url("model-servers/\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let runtime: String, arguments: [String]
        if model.isGGUF {
            let gpu = device != "cpu"
            guard let server = llamaServer ?? Models.llamaServer(gpu: gpu) else {
                throw LabError("llama-server was not found. Set up llama.cpp under Setup, or choose your own llama-server.")
            }
            runtime = server
            arguments = ["-m", model.path, "--host", "127.0.0.1", "--port", String(port), "--alias", alias, "-c", String(context), "--parallel", "1",
                         "-b", "256", "-ub", "128", "--reasoning", "auto", "--spec-type", "none", "--split-mode", "none", "-ngl", gpu ? "99" : "0"] + (gpu ? [] : ["--device", "none"])
        } else {
            guard let py = python ?? Models.python() else { throw LabError("Python was not found. Choose a Python with PyTorch and Transformers under Setup.") }
            runtime = py
            var args = [Training.runtimeDir.appendingPathComponent("Serve-Transformers.py").path, "--model-dir", model.path, "--model-id", alias, "--device", device,
                        "--port", String(port), "--manifest", folder.appendingPathComponent("manifest.json").path, "--context", String(context)]
            if let deviceName { args += ["--device-name", deviceName] }
            if let adapter { args += ["--adapter-dir", adapter] }
            arguments = args
        }
        try Store.writeJSON(.object([("Runtime", .string(runtime)), ("Arguments", .array(arguments.map { .string($0) }))]), to: folder.appendingPathComponent("launch.json"))
        let log = folder.appendingPathComponent("runtime.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let handle = try FileHandle(forWritingTo: log)
        let process = try OwnedProcess.make(runtime, arguments) // Shell: the server stops if AI Gym quits.
        process.currentDirectoryURL = URL(fileURLWithPath: runtime).deletingLastPathComponent()
        process.standardOutput = handle
        process.standardError = handle
        process.standardInput = FileHandle.nullDevice
        if cancelled.isCancelled { throw LabError("Start cancelled.") }
        phase?(.loading)
        try process.run()
        var connection = Connection(id: Models.managedId(model: model.path, adapter: adapter), name: name ?? model.name,
                                    endpoint: "http://127.0.0.1:\(port)/", model: alias, managedCapability: Capability.chat.rawValue)
        let deadline = Date().addingTimeInterval(300)
        do {
            while true {
                if cancelled.isCancelled { throw LabError("Start cancelled.") }
                if !process.isRunning {
                    let tail = String((try? String(contentsOf: log, encoding: .utf8))?.suffix(1500) ?? "")
                    throw LabError("The model server exited (code \(process.terminationStatus)).\n\(tail)")
                }
                if let manifest: JSON = (try? Store.readJSON(folder.appendingPathComponent("manifest.json"))) ?? nil, let status = manifest["status"]?.string { progress(status) }
                let result = Connections.check(connection, .models)
                if result["State"]?.string == "Passed", (result["Models"]?.array ?? []).contains(where: { $0.string == alias }) {
                    connection.checks = [result]; break
                }
                if Date() > deadline { throw LabError("The model did not become ready within five minutes.") }
                Thread.sleep(forTimeInterval: 0.75)
            }
            phase?(.checking)
            progress("Checking a short chat request…")
            Connections.record(&connection, Connections.check(connection, .chat))
            try Connections.upsert(connection)
            Keys.shared.setSession(connection.id, "")
        } catch {
            Serving.terminate(process)
            throw error
        }
        let server = ModelServer(model: model, connection: connection, process: process, adapter: adapter, requestedContext: context, runtime: runtime, log: log.path)
        lock.lock(); servers.append(server); lock.unlock()
        if connection.lastCheck(.chat)?["State"]?.string == "Passed" { phase?(.ready) }
        return server
    }

    static func terminate(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = Date().addingTimeInterval(10)
        while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        if process.isRunning { OwnedProcess.forceKill(process) }
    }

    public func stop(_ server: ModelServer) {
        Serving.terminate(server.process)
        lock.lock(); servers.removeAll { $0 === server }; lock.unlock()
        var items = Connections.load()
        for i in items.indices where items[i].id == server.connection.id && items[i].endpoint == server.connection.endpoint && items[i].model == server.connection.model {
            items[i].checks = []
        }
        try? Connections.saveAll(items)
    }

    /// Keeps a server this session started (Serving.start calls it; checks use it with a stand-in process).
    public func adopt(_ server: ModelServer) { lock.lock(); servers.append(server); lock.unlock() }

    public func stopAll() { for server in running { stop(server) } }

    /// LocalTraining.StartAdapter: verify identity and hashes, then serve base + adapter on the training device.
    public func serveAdapter(runId: String, cancelled: Cancellation, progress: @escaping (String) -> Void) throws -> ModelServer {
        let folder = Training.folder(runId)
        guard let spec = Training.spec(runId), let identity = try Store.readJSON(folder.appendingPathComponent("identity.json")),
              let manifest = try Store.readJSON(folder.appendingPathComponent("adapter-manifest.json")) else { throw LabError("This run has no adapter yet.") }
        guard manifest["identity"]?.string == identity["hash"]?.string else { throw LabError("Adapter and training identities differ.") }
        for (dir, files) in [(URL(fileURLWithPath: spec.base), identity["identity"]?["weights"]), (folder.appendingPathComponent("adapter"), manifest["files"])] {
            for (name, expected) in files?.pairs ?? [] {
                guard (name as NSString).lastPathComponent == name else { throw LabError("Invalid recorded artifact filename.") }
                progress("Verifying \(name)")
                guard try SHA256.hex(file: dir.appendingPathComponent(name)).lowercased() == (expected.string ?? "").lowercased() else {
                    throw LabError("Recorded base or adapter file changed: \(name)")
                }
            }
        }
        guard let base = Models.scan([URL(fileURLWithPath: spec.base)]).first(where: { $0.task == "Chat" && ($0.path as NSString).standardizingPath == (spec.base as NSString).standardizingPath }) else {
            throw LabError("The training base has no managed text-serving adapter. The trained adapter is kept.")
        }
        let wanted = max(4096, spec.sequenceLength + 2048)
        let context = Models.declaredContext(spec.base).map { min(wanted, $0) } ?? wanted
        progress("Starting adapter on \(spec.deviceName ?? spec.device) · \(context)-token context")
        return try start(base, device: spec.device, context: context, adapter: folder.appendingPathComponent("adapter").path,
                         name: "\(base.name) · trained LoRA \(runId.prefix(8))", deviceName: spec.deviceName, python: Training.python(runId),
                         cancelled: cancelled, progress: progress)
    }
}
