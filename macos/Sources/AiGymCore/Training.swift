import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Training lab: drives shared/runtime/Train-LocalAdapter.py exactly as LocalTraining.cs does.
public struct TrainingSpec: Equatable, Sendable {
    public var base, bundle, output: String
    public var steps = 20, sequenceLength = 512, rank = 8
    public var learningRate = 0.0002
    public var device = "cpu"
    public var seed = 3407, checkpointEvery = 1
    public var deviceName: String?

    public init(base: String, bundle: String, output: String, steps: Int = 20, sequenceLength: Int = 512, rank: Int = 8, device: String = "cpu", deviceName: String? = nil) {
        self.base = base; self.bundle = bundle; self.output = output; self.steps = steps; self.sequenceLength = sequenceLength
        self.rank = rank; self.device = device; self.deviceName = deviceName
    }

    /// Compact JSON as JsonSerializer writes LocalTrainingSpec; DeviceName is omitted when null.
    public func serialize() -> String {
        var pairs: [(String, JSON)] = [("Base", .string(base)), ("Bundle", .string(bundle)), ("Output", .string(output)), ("Steps", .int(steps)),
                                       ("SequenceLength", .int(sequenceLength)), ("Rank", .int(rank)), ("LearningRate", .double(learningRate)),
                                       ("Device", .string(device)), ("Seed", .int(seed)), ("CheckpointEvery", .int(checkpointEvery))]
        if let deviceName { pairs.append(("DeviceName", .string(deviceName))) }
        return NetJSON.write(.object(pairs))
    }

    public static func from(_ json: JSON) -> TrainingSpec {
        var spec = TrainingSpec(base: json["Base"]?.string ?? "", bundle: json["Bundle"]?.string ?? "", output: json["Output"]?.string ?? "")
        spec.steps = json["Steps"]?.int ?? 20; spec.sequenceLength = json["SequenceLength"]?.int ?? 512; spec.rank = json["Rank"]?.int ?? 8
        spec.learningRate = json["LearningRate"]?.double ?? 0.0002; spec.device = json["Device"]?.string ?? "cpu"
        spec.seed = json["Seed"]?.int ?? 3407; spec.checkpointEvery = json["CheckpointEvery"]?.int ?? 1
        spec.deviceName = json["DeviceName"]?.string
        return spec
    }

    public static let devicePattern = try! NSRegularExpression(pattern: #"\A(?:cpu|(?:cuda|xpu|rocm|mps)(?::(?:0|[1-9][0-9]?))?)\z"#)
    public static func validDevice(_ d: String) -> Bool { devicePattern.firstMatch(in: d, range: NSRange(d.startIndex..., in: d)) != nil }

    public func validate() throws {
        let fm = FileManager.default
        guard base.hasPrefix("/"), fm.fileExists(atPath: (base as NSString).appendingPathComponent("config.json")) else {
            throw LabError("Choose an existing local Transformers base folder, not GGUF.")
        }
        guard fm.fileExists(atPath: (bundle as NSString).appendingPathComponent("manifest.json")) else { throw LabError("Choose or export an approved training bundle.") }
        guard (1...100000).contains(steps), (16...4096).contains(sequenceLength), (1...64).contains(rank), learningRate > 0, learningRate <= 0.01,
              (1...100).contains(checkpointEvery), TrainingSpec.validDevice(device) else { throw LabError("Invalid bounded training configuration.") }
    }
}

public struct TrainingRunItem: Identifiable, Sendable {
    public let id: String
    public let state: String
    public let base: String
    public let modified: Date
    public var shownState: String { state == "Interrupted" ? "Paused" : state }
}

public struct TrainingEvidence: Sendable {
    public let status: JSON
    public let metrics: [(step: Int, loss: Double, elapsed: Double)]
    public let validations: [(step: Int, loss: Double)]
    /// Newest first, at most three, as LocalTraining.Evidence lists them: folder name, save time, step and state.
    public let checkpoints: [(name: String, step: Int?, savedAt: Date, state: String)]
    public let latest: JSON?
    public let servable: Bool
    public var id = ""
    public var folder = ""

    public static let metricsWindow = "Latest 2 MiB / up to 2,000 runtime events, deduplicated by optimizer step; full journal retained on disk."

    /// The evidence object Windows serialises for "Raw evidence (JSON)", with the same property names and order.
    public var json: JSON {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return .object([
            ("Id", .string(id)), ("Folder", .string(folder)), ("Status", status),
            ("ValidationMetrics", .array(validations.map { .object([("step", .int($0.step)), ("loss", .double($0.loss))]) })),
            ("Checkpoints", .array(checkpoints.map { .object([("Directory", .string($0.name)), ("SavedAt", .string(iso.string(from: $0.savedAt))),
                                                              ("Step", $0.step.map { .int($0) } ?? .null), ("State", .string($0.state))]) })),
            ("MetricsWindow", .string(TrainingEvidence.metricsWindow)),
            ("Metrics", .array(metrics.map { .object([("step", .int($0.step)), ("loss", .double($0.loss)), ("elapsedSeconds", .double($0.elapsed))]) })),
            ("Checkpoint", latest ?? .null),
        ])
    }
}

public enum Training {
    public static let presets: [(name: String, steps: Int, sequence: Int, rank: Int)] = [("Quick check · 20 steps", 20, 512, 8), ("Standard · 400 steps", 400, 1024, 8)]
    public static let resumableStates: Set<String> = ["Ready", "Interrupted", "Training", "Starting", "Resuming", "Error"]
    public static let pauseText = "Stop at the next optimizer boundary"

    /// The Python helpers: the app bundle's Resources/runtime, then AIGYM_RUNTIME_DIR, then shared/runtime in a checkout.
    public static var runtimeDir: URL {
        let env = ProcessInfo.processInfo.environment
        var candidates: [URL] = []
        if let dir = env["AIGYM_RUNTIME_DIR"] { candidates.append(URL(fileURLWithPath: dir)) }
        if let resources = Bundle.main.resourceURL { candidates.append(resources.appendingPathComponent("runtime")) }
        var folder = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { folder.deleteLastPathComponent() }
        candidates.append(folder.appendingPathComponent("shared/runtime"))
        candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("../shared/runtime"))
        return candidates.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Train-LocalAdapter.py").path) } ?? candidates.last!
    }

    public static var runsFolder: URL { Store.url("agent-labs/training") }
    public static func folder(_ id: String) -> URL { runsFolder.appendingPathComponent(id, isDirectory: true) }

    static func read(_ url: URL) -> JSON? { try? Store.readJSON(url) }

    public static func state(_ folder: URL) -> String {
        let path = folder.appendingPathComponent("status.json")
        guard FileManager.default.fileExists(atPath: path.path) else { return "Not started" }
        return read(path)?["state"]?.string ?? "Unknown"
    }

    public static func listRuns() -> [TrainingRunItem] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: runsFolder, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey])) ?? []
        return dirs.compactMap { url -> TrainingRunItem? in
            guard UUID(uuidString: url.lastPathComponent) != nil, (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
            let base = (read(url.appendingPathComponent("config.json"))?["Base"]?.string ?? "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "\\/")).split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return TrainingRunItem(id: url.lastPathComponent, state: state(url), base: base, modified: modified)
        }.sorted { $0.modified > $1.modified }
    }

    public static func spec(_ id: String) -> TrainingSpec? { read(folder(id).appendingPathComponent("config.json")).map(TrainingSpec.from) }
    public static func python(_ id: String) -> String? { read(folder(id).appendingPathComponent("python.json"))?.string }
    public static func resumable(_ id: String) -> Bool { python(id) != nil && resumableStates.contains(state(folder(id))) }

    public static func liveLine(_ status: JSON) -> String {
        let state = status["state"]?.string ?? "Unknown"
        if let loss = status["loss"]?.double { return "\(state) · loss \(String(format: "%.4f", loss))" }
        if let detail = status["detail"]?.string { return "\(state) · \(detail)" }
        return state
    }

    public static func evidence(_ id: String) -> TrainingEvidence {
        let dir = folder(id)
        let status = read(dir.appendingPathComponent("status.json")) ?? .object([("state", "Not started")])
        var metrics: [Int: (Int, Double, Double)] = [:], validations: [Int: (Int, Double)] = [:]
        if let data = try? Data(contentsOf: dir.appendingPathComponent("events.jsonl")) {
            let tail = data.count > 2 << 20 ? data.suffix(2 << 20) : data
            var lines = String(decoding: tail, as: UTF8.self).split(separator: "\n").map(String.init)
            if data.count > 2 << 20 { lines = Array(lines.dropFirst()) }
            for line in lines.suffix(2000) {
                guard let e = try? JSONParser.parse(line), let step = e["step"]?.int else { continue }
                let kind = e["event"]?.string
                if let loss = e["loss"]?.double, kind == nil || kind == "optimizer" { metrics[step] = (step, loss, e["elapsedSeconds"]?.double ?? 0) }
                if kind == "validation", let loss = e["evaluationLoss"]?.double { validations[step] = (step, loss) }
            }
        }
        let checkpointDirs = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("checkpoint-") }
            .compactMap { url -> (String, Int?, Date, String)? in
                let metadata = url.appendingPathComponent("checkpoint.json")
                guard FileManager.default.fileExists(atPath: metadata.path) else { return nil }
                let saved = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                do {
                    guard let step = try Store.readJSON(metadata)?["step"]?.int else { return (url.lastPathComponent, nil, saved, "Metadata unavailable · InvalidOperationException") }
                    return (url.lastPathComponent, step, saved, "Committed metadata observed")
                } catch {
                    return (url.lastPathComponent, nil, saved, "Metadata unavailable · JsonException")
                }
            }.sorted { $0.2 > $1.2 }.prefix(3)
        var evidence = TrainingEvidence(status: status, metrics: metrics.values.sorted { $0.0 < $1.0 }.map { (step: $0.0, loss: $0.1, elapsed: $0.2) },
                                        validations: validations.values.sorted { $0.0 < $1.0 }.map { (step: $0.0, loss: $0.1) },
                                        checkpoints: checkpointDirs.map { (name: $0.0, step: $0.1, savedAt: $0.2, state: $0.3) }, latest: read(dir.appendingPathComponent("latest.json")),
                                        servable: FileManager.default.fileExists(atPath: dir.appendingPathComponent("adapter-manifest.json").path))
        evidence.id = id
        evidence.folder = dir.path
        return evidence
    }

    public static func rememberedBundles() -> [(name: String, path: String)] { Datasets.recentBundles() }

    public struct Stopped: Error, LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }
}

/// One training process at a time. stop() asks for the next checkpoint, then the process is killed after 30 s.
public final class TrainingOperation: @unchecked Sendable {
    public private(set) var process: Process?
    public private(set) var stopRequested: Date?
    var spec: TrainingSpec?

    public init() {}

    public var isRunning: Bool { process?.isRunning == true }

    public func stop() {
        guard let spec, stopRequested == nil else { return }
        try? Data(Training.pauseText.utf8).write(to: URL(fileURLWithPath: spec.output).appendingPathComponent("pause.request"))
        stopRequested = Date()
    }

    func kill() {
        guard let process, process.isRunning else { return }
        process.terminate()
        OwnedProcess.forceKill(process)
    }

    @discardableResult
    public func run(python: String, spec: TrainingSpec, probe: Bool, progress: @escaping (JSON) -> Void) throws -> JSON {
        try spec.validate()
        guard FileManager.default.isExecutableFile(atPath: python) else { throw LabError("Choose an existing Python interpreter.") }
        let output = URL(fileURLWithPath: spec.output, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        self.spec = spec
        stopRequested = nil
        let lease = open(output.appendingPathComponent("execution.lease").path, O_CREAT | O_RDWR, 0o600)
        guard lease >= 0, flock(lease, LOCK_EX | LOCK_NB) == 0 else {
            if lease >= 0 { close(lease) }
            throw LabError("Another AI Gym window is driving this run.")
        }
        defer { flock(lease, LOCK_UN); close(lease) }
        let config = output.appendingPathComponent("config.json")
        let serialized = spec.serialize()
        if let existing = try? String(contentsOf: config, encoding: .utf8), existing != serialized {
            throw LabError("Saved training configuration differs; create a new training experiment.")
        }
        try Data(serialized.utf8).write(to: config)
        try? FileManager.default.removeItem(at: output.appendingPathComponent("pause.request"))
        try Store.writeJSON(.object([("state", "Starting"), ("step", 0), ("total", .int(spec.steps)), ("elapsedSeconds", 0),
                                     ("detail", "Starting selected local Python runtime. No optimizer step reported yet; retained checkpoints remain on disk.")]),
                           to: output.appendingPathComponent("status.json"))
        let log = output.appendingPathComponent("runtime.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        // Shell: started under the watchdog so the run stops (at worst it resumes from a checkpoint) if AI Gym quits.
        let process = try OwnedProcess.make(python, ["-u", Training.runtimeDir.appendingPathComponent("Train-LocalAdapter.py").path, "--config", config.path] + (probe ? ["--probe"] : []))
        process.currentDirectoryURL = URL(fileURLWithPath: python).deletingLastPathComponent()
        process.standardOutput = handle
        process.standardError = handle
        process.standardInput = FileHandle.nullDevice
        try process.run()
        self.process = process
        defer { kill() }
        var last = ""
        let statusURL = output.appendingPathComponent("status.json")
        while true {
            if let text = try? String(contentsOf: statusURL, encoding: .utf8), text != last, let value = try? JSONParser.parse(text) {
                last = text
                progress(value)
            }
            if !process.isRunning { break }
            if let stopRequested, Date().timeIntervalSince(stopRequested) > 30 {
                kill()
                throw Training.Stopped(message: "Training stop deadline reached; last committed checkpoint retained.")
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        guard let final = try Store.readJSON(statusURL) else { throw LabError("The run left no status.") }
        progress(final)
        if final["state"]?.string == "Interrupted" { throw Training.Stopped(message: "Stopped at a training boundary; resume the retained run.") }
        if process.terminationStatus != 0 || final["state"]?.string != (probe ? "Ready" : "Completed") {
            throw LabError(final["error"]?.string ?? "Training runtime exited without a completed observation. Inspect the retained log and checkpoints.")
        }
        return final
    }

    /// Check setup: a new run folder whose probe must end Ready; python.json then records the interpreter.
    /// `id` is chosen by the caller when it must find the run folder after a failed check, as Windows does.
    public func prepare(id: String = UUID().uuidString.lowercased(), python: String, base: String, bundle: String, steps: Int, sequence: Int, rank: Int, device: String, deviceName: String?,
                        progress: @escaping (JSON) -> Void) throws -> String {
        let spec = TrainingSpec(base: base, bundle: bundle, output: Training.folder(id).path, steps: steps, sequenceLength: sequence, rank: rank, device: device, deviceName: deviceName)
        try run(python: python, spec: spec, probe: true, progress: progress)
        try Store.writeJSON(.string(python), to: Training.folder(id).appendingPathComponent("python.json"))
        return id
    }

    public func start(_ id: String, progress: @escaping (JSON) -> Void) throws {
        guard let python = Training.python(id), let spec = Training.spec(id) else { throw LabError("Check setup for this run first.") }
        try run(python: python, spec: spec, probe: false, progress: progress)
    }
}
