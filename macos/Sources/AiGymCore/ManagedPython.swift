import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// What a Python runtime check reported: the interpreter, the device it resolved and its memory when it has one.
public struct PythonComputePlan: Equatable, Sendable {
    public let python, device, deviceName: String
    public let freeBytes, totalBytes: Int64?
    public var gpu: Bool { device != ManagedPython.cpu }
    public var budget: GpuSample? {
        guard gpu, let freeBytes, let totalBytes else { return nil }
        return GpuSample(at: Date(), adapters: [GpuReading(id: device, name: deviceName, load: nil, totalMiB: Double(totalBytes) / 1_048_576, usedMiB: nil,
                                                           freeMiB: Double(freeBytes) / 1_048_576)], matchedServingDevice: true)
    }
}

/// ManagedPythonRuntime.cs for macOS: an isolated Python with PyTorch, Transformers and the LoRA packages, installed
/// into `runtimes/python-v1/` and checked with shared/runtime/Check-PythonRuntime.py before it is used.
/// Windows bundles uv and CPython in its installer; a Mac downloads the same pinned releases (uv 0.13.5,
/// CPython 3.12.16 from python-build-standalone 20261124) for its architecture, verified by size and SHA-256.
/// PyTorch comes from PyPI's default macOS wheels, which include Apple's MPS backend.
public enum ManagedPython {
    public static let cpu = "cpu", cuda = "cuda", xpu = "xpu", rocm = "rocm", mps = "mps"
    public struct Recipe: Equatable, Sendable {
        public let id, backend, display, index, torch: String
    }

    static let packages = ["transformers==5.5.0", "peft==0.18.1", "accelerate==1.13.0", "safetensors==0.7.0",
                           "sentencepiece==0.2.1", "protobuf==6.33.5", "tiktoken==0.12.0"]
    static let pypi = "https://pypi.org/simple"
    static let interpreterVersion = "3.12.16"

    nonisolated(unsafe) public static var uvPins: [String: ModelRuntimes.Pin] = [
        "arm64": .init("https://github.com/astral-sh/uv/releases/download/0.13.5/uv-aarch64-apple-darwin.tar.gz", 14_365_303,
                       "743f85035a1996ecb350659e01cd9faea9709829be09b1b4b03c73eaf3c9cd73"),
    ]
    nonisolated(unsafe) public static var cpythonPins: [String: ModelRuntimes.Pin] = [
        "arm64": .init("https://github.com/astral-sh/python-build-standalone/releases/download/20261124/cpython-3.12.16%2B20261124-aarch64-apple-darwin-install_only_stripped.tar.gz",
                       25_270_084, "9d6d9d0d85feda3f9cb4eb3e048f0fed21ed280feda087927eaa4fbc7124826f"),
    ]

    public static var root: URL { Store.url("runtimes/python-v1") }

    /// The PyTorch backend for a GPU: Apple silicon uses Metal ("mps"); Intel and AMD Mac GPUs have no PyTorch backend.
    public static func backend(_ gpu: GraphicsAdapter?) -> String? {
        switch gpu?.vendor {
        case 0x106b?: return ManagedLlama.architecture == "arm64" ? mps : nil
        case 0x10de?: return cuda
        default: return nil
        }
    }

    public static func label(_ device: String) -> String {
        switch device.split(separator: ":").first.map(String.init) ?? "" {
        case cuda: return "NVIDIA CUDA"
        case xpu: return "Intel XPU"
        case rocm: return "AMD ROCm"
        case mps: return "Apple Metal (MPS)"
        default: return "CPU"
        }
    }

    public static func validDevice(_ device: String?) -> Bool { device.map(TrainingSpec.validDevice) ?? false }

    /// The recipe for this Mac. PyTorch publishes no current macOS builds for Intel, so Intel Macs keep their own Python.
    public static func recipe(_ backend: String) throws -> Recipe {
        guard backend == cpu || backend == mps else { throw RuntimeError("\(label(backend)) PyTorch builds are not available for macOS. Use CPU, or choose an existing Python environment.") }
        guard ManagedLlama.architecture == "arm64" else {
            throw RuntimeError("PyTorch no longer publishes builds for Intel Macs, so AI Gym cannot install its Python runtime here. Choose an existing Python 3.10–3.13 environment with PyTorch, Transformers and PEFT.")
        }
        // One environment serves both: PyPI's macOS wheels include the CPU and Metal (MPS) backends.
        return Recipe(id: "macos-arm64-2141", backend: backend, display: backend == mps ? "GPU · Apple Metal (MPS)" : "CPU · PyTorch for Apple silicon", index: pypi, torch: "torch==2.14.1")
    }

    static func environmentFolder(_ recipe: Recipe, packed: Bool) -> URL { root.appendingPathComponent((packed ? "packed-" : "") + recipe.id, isDirectory: true) }
    public static func python(_ folder: URL) -> URL { folder.appendingPathComponent("bin/python3") }

    public static func installed(_ recipe: Recipe, packed: Bool) -> String? {
        let folder = environmentFolder(recipe, packed: packed)
        let path = python(folder)
        guard FileManager.default.isExecutableFile(atPath: path.path),
              let marker = try? Store.readJSON(folder.appendingPathComponent(packed ? QuantizedRuntime.marker : "verified.json")),
              marker["ready"]?.bool == true else { return nil }
        return path.path
    }

    static func workFolder() throws -> URL {
        let folder = Store.url("runtime-setup/python/" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func isPython(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return name == "python" || name == "python3" || name.range(of: #"^python3\.\d+$"#, options: .regularExpression) != nil
    }

    /// Check-PythonRuntime.py with the requested backend; the device it reports must belong to that backend.
    public static func probe(_ python: String, backend: String, gpu: String?, soleDevice: Bool, training: Bool, packed: Bool, cancel: Cancellation?) throws -> PythonComputePlan {
        guard python.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: python), isPython(python) else {
            throw RuntimeError("The selected Python executable is unavailable.")
        }
        let work = try workFolder()
        let result = work.appendingPathComponent("result.json"), log = work.appendingPathComponent("probe.log")
        var args = ["-u", Training.runtimeDir.appendingPathComponent("Check-PythonRuntime.py").path, "--backend", backend, "--result", result.path]
        if let gpu { args += ["--gpu", gpu] }
        if soleDevice { args.append("--allow-sole-device") }
        if training { args.append("--training") }
        if packed { args.append("--packed") }
        let code: Int32
        do { code = try ModelRuntimes.runner.run(python, args, environment: [:], directory: Training.runtimeDir, log: log, timeout: 90, cancel: cancel).code }
        catch is RuntimeTimeout where backend != cpu {
            throw RuntimeError("\(label(backend)) timed out during the PyTorch compute check. Check the graphics driver or try another device. Log: \(log.path)")
        }
        let answer = try? Store.readJSON(result)
        guard code == 0, let device = answer?["Device"]?.string, let name = answer?["DeviceName"]?.string, validDevice(device),
              device.split(separator: ":").first.map(String.init) == backend else {
            throw RuntimeError(answer?["Error"]?.string ?? ModelRuntimes.failure(log, code, "Python runtime check"))
        }
        ModelRuntimes.removeScratch(work)
        func bytes(_ key: String) -> Int64? { answer?[key]?.int.map(Int64.init) }
        return PythonComputePlan(python: python, device: device, deviceName: name, freeBytes: bytes("FreeBytes"), totalBytes: bytes("TotalBytes"))
    }

    /// One installation at a time across AI Gym windows and instances.
    static func lease(_ progress: (String) -> Void, cancel: Cancellation?) throws -> Int32 {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fd = open(root.appendingPathComponent("installation.lease").path, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else { throw RuntimeError("The Python runtime folder cannot be written.") }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if cancel?.isCancelled == true { close(fd); throw RuntimeError(ModelRuntimes.cancelled) }
            progress("Waiting for the active Python runtime installation…")
            Thread.sleep(forTimeInterval: 0.7)
        }
        return fd
    }

    /// Installs (or reuses) the environment for the recipe, checks it on this machine and returns the plan.
    public static func install(_ recipe: Recipe, gpu: String?, soleDevice: Bool, training: Bool, packed: Bool,
                               progress: @escaping (String) -> Void, cancel: Cancellation?) throws -> PythonComputePlan {
        let lease = try lease(progress, cancel: cancel)
        defer { flock(lease, LOCK_UN); close(lease) }
        if let existing = installed(recipe, packed: packed) {
            return try probe(existing, backend: recipe.backend, gpu: gpu, soleDevice: soleDevice, training: training, packed: packed, cancel: cancel)
        }
        var base = installed(recipe, packed: false)
        if base == nil {
            let uv = try prepareUv(progress, cancel: cancel)
            let interpreter = try prepareInterpreter(progress, cancel: cancel)
            let target = environmentFolder(recipe, packed: false)
            let stage = URL(fileURLWithPath: target.path + ".partial-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
            let work = try workFolder()
            defer { ModelRuntimes.removeScratch(stage) }
            let overrides: [String: String?] = ["UV_CACHE_DIR": root.appendingPathComponent("wheel-cache").path, "UV_NO_PROGRESS": "1", "PYTHONPATH": nil,
                                                "PYTHONHOME": nil, "UV_INDEX": nil, "UV_DEFAULT_INDEX": nil, "UV_INDEX_URL": nil, "UV_EXTRA_INDEX_URL": nil,
                                                "UV_FIND_LINKS": nil, "UV_CONFIG_FILE": nil]
            let pip = ["--no-config", "pip", "install", "--link-mode", "copy", "--python", python(stage).path, "--default-index", pypi]
            let torch = ["--only-binary", ":all:"] + (recipe.index == pypi ? [] : ["--index", recipe.index]) + [recipe.torch]
            try step(uv, ["--no-config", "venv", "--python", interpreter, "--no-python-downloads", stage.path], work,
                     "Creating the isolated Python environment…", "venv", progress, overrides, cancel)
            try step(uv, pip + torch, work, "Downloading and installing PyTorch for \(recipe.display)…", "torch", progress, overrides, cancel)
            try step(uv, pip + ["--only-binary", ":all:"] + packages, work, "Installing Transformers and LoRA dependencies…", "text", progress, overrides, cancel)
            progress("Checking \(recipe.display) on this machine…")
            _ = try probe(python(stage).path, backend: recipe.backend, gpu: gpu, soleDevice: soleDevice, training: training, packed: false, cancel: cancel)
            try Store.writeAtomic(NetJSON.write(.object([("ready", true), ("Id", .string(recipe.id)), ("Torch", .string(recipe.torch))])),
                                  to: stage.appendingPathComponent("verified.json"))
            if cancel?.isCancelled == true { throw RuntimeError(ModelRuntimes.cancelled) }
            try ModelRuntimes.commit(stage, target)
            base = python(target).path
            ModelRuntimes.removeScratch(work)
        }
        if packed {
            base = try QuantizedRuntime.prepare(base!, cancel: cancel, progress: progress, managedFolder: environmentFolder(recipe, packed: true))
        }
        return try probe(base!, backend: recipe.backend, gpu: gpu, soleDevice: soleDevice, training: training, packed: packed, cancel: cancel)
    }

    static func step(_ tool: String, _ args: [String], _ work: URL, _ message: String, _ label: String, _ progress: (String) -> Void,
                     _ overrides: [String: String?], _ cancel: Cancellation?) throws {
        progress(message)
        let log = work.appendingPathComponent(label + ".log")
        let result: ProcessResult
        do { result = try ModelRuntimes.runner.run(tool, args, environment: overrides, directory: work, log: log, timeout: 25 * 60, cancel: cancel) }
        catch is RuntimeTimeout { throw RuntimeError("Python setup exceeded its time limit. See " + log.path) }
        if result.code != 0 {
            throw RuntimeError(ModelRuntimes.failure(log, result.code, String(message.hasSuffix("…") ? message.dropLast() : Substring(message))))
        }
    }

    static func pin(_ pins: [String: ModelRuntimes.Pin]) throws -> ModelRuntimes.Pin {
        guard let pin = pins[ManagedLlama.architecture] else { throw RuntimeError("AI Gym's Python installer supports Macs with Apple silicon.") }
        return pin
    }

    /// uv 0.13.5, downloaded once and kept in the runtime folder.
    static func prepareUv(_ progress: @escaping (String) -> Void, cancel: Cancellation?) throws -> String {
        let folder = root.appendingPathComponent("uv-0.13.5", isDirectory: true)
        let path = folder.appendingPathComponent("uv").path
        if FileManager.default.isExecutableFile(atPath: path) { return path }
        let pin = try pin(uvPins)
        progress("Preparing AI Gym’s Python installer…")
        try unpack(pin, into: folder, progress: progress, cancel: cancel) { entries in
            let matches = entries.filter { ($0.name as NSString).lastPathComponent == "uv" && $0.kind == .file }
            guard matches.count == 1 else { throw RuntimeError("The pinned uv archive does not have exactly one uv.") }
            return { $0 == matches[0] ? "uv" : nil }
        }
        return path
    }

    /// CPython 3.12.16, unpacked whole; its own links stay inside its folder.
    static func prepareInterpreter(_ progress: @escaping (String) -> Void, cancel: Cancellation?) throws -> String {
        let folder = root.appendingPathComponent("cpython-" + interpreterVersion, isDirectory: true)
        let path = folder.appendingPathComponent("python/bin/python3").path
        if FileManager.default.isExecutableFile(atPath: path) { return path }
        let pin = try pin(cpythonPins)
        progress("Preparing AI Gym’s Python interpreter…")
        try unpack(pin, into: folder, progress: progress, cancel: cancel) { entries in
            guard entries.contains(where: { $0.name == "python/bin/python3" }) else { throw RuntimeError("The Python bootstrap archive has an unexpected layout.") }
            return { $0.name.hasPrefix("python/") || $0.name == "python" ? $0.name : nil }
        }
        guard FileManager.default.isExecutableFile(atPath: path) else { throw RuntimeError("The Python bootstrap archive has an unexpected layout.") }
        return path
    }

    static func unpack(_ pin: ModelRuntimes.Pin, into target: URL, progress: @escaping (String) -> Void, cancel: Cancellation?,
                       select: ([TarArchive.Entry]) throws -> (TarArchive.Entry) -> String?) throws {
        let stage = URL(fileURLWithPath: target.path + ".partial-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
        let downloads = URL(fileURLWithPath: stage.path + "-download")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        defer { ModelRuntimes.removeScratch(stage); ModelRuntimes.removeScratch(downloads) }
        let archive = downloads.appendingPathComponent(pin.name), tar = downloads.appendingPathComponent("archive.tar")
        try ModelRuntimes.download(pin, to: archive, progress: progress, cancel: cancel)
        try TarArchive.gunzip(archive, to: tar, cancel: cancel)
        try? FileManager.default.removeItem(at: archive)
        try TarArchive.extract(tar, into: stage, cancel: cancel, select: try select(try TarArchive.entries(tar)))
        if cancel?.isCancelled == true { throw RuntimeError(ModelRuntimes.cancelled) }
        try ModelRuntimes.commit(stage, target)
    }
}

/// QuantizedRuntime.cs: the packed GPTQ/AWQ runtime. Its file names match Windows so a prepared runtime is recognised.
/// Setup-QuantizedRuntime.py builds an isolated venv beside the chosen Python, as on Windows. Macs have no NVIDIA CUDA,
/// so packed models run on the CPU, which Windows also supports.
public enum QuantizedRuntime {
    public static let marker = "aigym-quantized-runtime.json"
    public static let legacyMarker = "dbcowboy-quantized-runtime.json"
    public static var folder: URL { Store.url("runtimes/quantized-text") }
    public static var managedPython: String { folder.appendingPathComponent("bin/python").path }

    /// Windows' message for the packed runtime, followed by what it means on a Mac.
    public static let requirement = "This packed GPTQ/AWQ runtime supports CPU and NVIDIA CUDA on Windows. Unquantized Transformers checkpoints can use Intel XPU or AMD ROCm."
    public static let macRequirement = requirement + " Macs have no NVIDIA CUDA, so packed GPTQ and AWQ models run on the CPU here. A GGUF version of the model runs faster with llama.cpp and Metal."

    public static var isPrepared: Bool {
        var markerFile = folder.appendingPathComponent(marker)
        if !FileManager.default.fileExists(atPath: markerFile.path) { markerFile = folder.appendingPathComponent(legacyMarker) }
        guard let json = try? Store.readJSON(markerFile) else { return false }
        return FileManager.default.isExecutableFile(atPath: managedPython) && json["ready"]?.bool == true
    }

    /// QuantizedRuntime.Prepare: runs Setup-QuantizedRuntime.py with the chosen Python, following its status file,
    /// for at most 15 minutes. Returns the isolated runtime's Python.
    public static func prepare(_ sourcePython: String, cancel: Cancellation?, progress: @escaping (String) -> Void, managedFolder: URL? = nil) throws -> String {
        let target = managedFolder ?? folder
        let targetPython = target.appendingPathComponent("bin/python").path
        let logFolder = managedFolder == nil ? Store.url("runtime-setup") : Store.url("runtime-setup/" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
        try FileManager.default.createDirectory(at: logFolder, withIntermediateDirectories: true)
        let manifest = logFolder.appendingPathComponent("quantized-status.json"), log = logFolder.appendingPathComponent("quantized-setup.log")
        if FileManager.default.fileExists(atPath: manifest.path) { try? Data("{}".utf8).write(to: manifest) }
        progress("Preparing quantized runtime…")
        let result = try ModelRuntimes.runner.run(sourcePython, ["-u", Training.runtimeDir.appendingPathComponent("Setup-QuantizedRuntime.py").path, "--target", target.path, "--manifest", manifest.path],
                                                  environment: [:], directory: nil, log: log, timeout: 15 * 60, cancel: cancel)
        let status = try? Store.readJSON(manifest)
        let message = status?["status"]?.string ?? "Preparing quantized runtime…"
        progress(message)
        guard result.code == 0, status?["ready"]?.bool == true, FileManager.default.isExecutableFile(atPath: targetPython) else {
            throw RuntimeError(message + " Setup log: " + log.path)
        }
        return targetPython
    }
}
