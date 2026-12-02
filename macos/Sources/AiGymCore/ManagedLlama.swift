import Foundation

/// ManagedLlamaRuntime.cs for macOS: installs the same pinned llama.cpp release (windows/scripts/LlamaRuntime.json's
/// Tag) from its official macOS archives. Apple silicon gets the arm64 build, which runs on the GPU through Metal and
/// on the CPU with `--device none`; Intel Macs get the x64 build, which upstream ships CPU-only. Each archive is pinned
/// by size and SHA-256 from the GitHub release, verified before it is opened, and only llama-server with the libraries
/// beside it is unpacked. Installs live in `runtimes/llama.cpp/<tag>-<backend>/` with `verified.json`, as on Windows.
public enum ManagedLlama {
    public static let tag = "b12716"
    public static let metal = "metal"
    public static let cpu = "cpu"

    /// "arm64" or "x64". Checks set it to exercise the other architecture.
    nonisolated(unsafe) public static var architecture: String = {
        #if arch(arm64)
        return "arm64"
        #else
        return "x64"
        #endif
    }()

    /// Checks replace these with pins for archives they build.
    nonisolated(unsafe) public static var pins: [String: ModelRuntimes.Pin] = [
        "arm64": .init("https://github.com/ggml-org/llama.cpp/releases/download/b12716/llama-b12716-bin-macos-arm64.tar.gz", 16_821_800,
                       "c25f6ade0246a9e11c7b888ac7dab79b8b1e6732e44993473342003a648a96f4"),
        "x64": .init("https://github.com/ggml-org/llama.cpp/releases/download/b12716/llama-b12716-bin-macos-x64.tar.gz", 12_550_156,
                     "289fcb7520696b82821dd031bf5bdfe171b26375a1f9dba2bd97cdb803137a74"),
    ]

    public static var backends: [String] { architecture == "arm64" ? [metal, cpu] : [cpu] }
    public static func name(_ backend: String) -> String { backend == metal ? "Apple Metal" : "CPU" }
    public static var root: URL { Store.url("runtimes/llama.cpp") }

    /// The arm64 archive serves Metal and CPU alike, so both share its folder.
    static func folderBackend(_ backend: String) -> String { architecture == "arm64" ? metal : cpu }
    static func directoryName(_ backend: String) -> String { tag + "-" + folderBackend(backend) }
    public static func folder(_ backend: String) -> URL { root.appendingPathComponent(directoryName(backend), isDirectory: true) }

    static func pin(_ backend: String) throws -> ModelRuntimes.Pin {
        guard backends.contains(backend), let pin = pins[architecture] else {
            throw RuntimeError(backend == metal ? "The Metal build of llama.cpp needs a Mac with Apple silicon. Intel Macs use the CPU build." : "Choose a supported llama.cpp build.")
        }
        return pin
    }

    public static func downloadSize(_ backend: String) -> Int64 { (try? pin(backend).size) ?? 0 }

    public static func installed(_ backend: String) -> String? {
        guard backends.contains(backend) else { return nil }
        let folder = folder(backend)
        let local = folder.appendingPathComponent("llama-server").path
        if FileManager.default.fileExists(atPath: folder.appendingPathComponent("verified.json").path), FileManager.default.isExecutableFile(atPath: local) { return local }
        if backend == cpu, let bundled = ModelRuntimes.bundled?.appendingPathComponent("model-runtime/llama.cpp/\(tag)-cpu/llama-server").path,
           FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        return nil
    }

    /// ModelLibrarySettings.UsesManagedLlama: UseManagedLlama, or no custom llama-server path saved.
    public static func usesManaged(_ settings: JSON) -> Bool {
        if let value = settings["UseManagedLlama"]?.bool { return value }
        return Store.isBlank(settings["LlamaServer"]?.string)
    }

    /// ManagedLlamaRuntime.Resolve.
    public static func resolve(_ settings: JSON, gpu: Bool, backend: String? = nil) -> String {
        if !usesManaged(settings) { return settings["LlamaServer"]?.string ?? "" }
        if !gpu { return installed(cpu) ?? "" }
        if let backend { return backend == cpu ? "" : installed(backend) ?? "" }
        if let selected = settings["ManagedCuda"]?.string, selected != cpu, let preferred = installed(selected) { return preferred }
        return installed(metal) ?? ""
    }

    /// The llama.cpp archive layout: llama-server and the libraries beside it. Everything else (other tools, tests) is skipped.
    static func select(_ entries: [TarArchive.Entry]) throws -> (TarArchive.Entry) -> String? {
        guard let server = entries.first(where: { ($0.name as NSString).lastPathComponent == "llama-server" && $0.kind == .file }) else {
            throw RuntimeError("The pinned llama.cpp archive did not have the expected layout.")
        }
        let folder = (server.name as NSString).deletingLastPathComponent
        return { entry in
            guard entry.kind == .file || entry.kind == .symlink, (entry.name as NSString).deletingLastPathComponent == folder else { return nil }
            let base = (entry.name as NSString).lastPathComponent
            let wanted = base == "llama-server" || base.hasSuffix(".dylib") || base.hasSuffix(".metal") || base.hasPrefix("LICENSE")
            return wanted ? base : nil
        }
    }

    /// Downloads, verifies, unpacks and checks the build, then moves it into place. Nothing is used until it passes.
    public static func install(_ backend: String, progress: @escaping (String) -> Void, cancel: Cancellation?) throws {
        if installed(backend) != nil { return }
        let pin = try pin(backend)
        let target = folder(backend)
        let staging = URL(fileURLWithPath: target.path + ".partial-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { ModelRuntimes.removeScratch(staging) }
        let archive = staging.appendingPathComponent(pin.name), tar = staging.appendingPathComponent("archive.tar")
        try ModelRuntimes.download(pin, to: archive, progress: progress, cancel: cancel)
        progress("Extracting verified " + pin.name + "…")
        try TarArchive.gunzip(archive, to: tar, cancel: cancel)
        try? FileManager.default.removeItem(at: archive)
        let choose = try select(try TarArchive.entries(tar))
        let bin = staging.appendingPathComponent("bin", isDirectory: true)
        try TarArchive.extract(tar, into: bin, cancel: cancel, select: choose)
        try? FileManager.default.removeItem(at: tar)
        progress("Checking " + name(backend) + "…")
        try validate(bin, backend: backend, cancel: cancel)
        try Store.writeAtomic(NetJSON.write(.object([("Tag", .string(tag)), ("Backend", .string(folderBackend(backend)))])),
                              to: bin.appendingPathComponent("verified.json"))
        if cancel?.isCancelled == true { throw RuntimeError(ModelRuntimes.cancelled) }
        try ModelRuntimes.commit(bin, target)
    }

    /// `--version` for the CPU build; `--list-devices` must show a Metal device for the Metal build.
    static func validate(_ folder: URL, backend: String, cancel: Cancellation?) throws {
        let server = folder.appendingPathComponent("llama-server").path
        let log = folder.appendingPathComponent("validation.log")
        let result: ProcessResult
        do {
            result = try ModelRuntimes.runner.run(server, [backend == cpu ? "--version" : "--list-devices"], environment: [:], directory: folder, log: log,
                                                  timeout: 30, cancel: cancel)
        } catch is RuntimeTimeout {
            throw RuntimeError("llama.cpp validation timed out. Restart your Mac if the GPU is busy, then retry.")
        }
        let device = GraphicsAdapters.selectDevice(GraphicsAdapters.parseLlamaDevices(result.output), nil, backend: backend)
        if result.code != 0 || (backend != cpu && device == nil) {
            throw RuntimeError(backend == cpu ? "The downloaded llama.cpp executable could not run on this Mac."
                : name(backend) + " could not start the GPU. Update macOS or start on CPU.")
        }
        try? FileManager.default.removeItem(at: log)
    }
}
