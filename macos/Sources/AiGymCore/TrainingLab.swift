import Foundation

/// What one screen hands to another when it sends the person there: "Use in Training lab" fills in the exported bundle,
/// and "Compare on held-out prompts" selects the run's dataset in Compare models (useTrainingBundle and
/// selectCompareDataset on Windows). The receiving screen takes the value when it appears.
public enum LabHandoff {
    nonisolated(unsafe) public static var trainingBundle: String?
    nonisolated(unsafe) public static var compareDataset: String?

    public static func takeTrainingBundle() -> String? { defer { trainingBundle = nil }; return trainingBundle }
    public static func takeCompareDataset() -> String? { defer { compareDataset = nil }; return compareDataset }

    /// The dataset a training bundle was exported from, from its manifest's Id (ReadTrainingBundleId).
    public static func bundleDataset(_ bundle: String) -> String? {
        // A large bundle lists every conversation here; only the Id is needed.
        guard let manifest = try? JSONFile.read(URL(fileURLWithPath: bundle).appendingPathComponent("manifest.json"), list: "Examples", restart: {}, item: { _ in }),
              let id = manifest["Id"]?.string, UUID(uuidString: id) != nil else { return nil }
        return id
    }

    /// The saved dataset with that id, if Compare lists it.
    public static func match(_ id: String?, in datasets: [Dataset]) -> String? {
        guard let id else { return nil }
        return datasets.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }?.id
    }
}

/// Training lab's texts and the summary of a run, as MainWindow.GymTraining.cs shows them. The SwiftUI view only lays these out.
public enum TrainingLab {
    public enum Stage: String, CaseIterable, Sendable { case configure = "Configure", preflight = "Preflight", run = "Run", results = "Results", history = "History" }

    /// A Mac's GPU is Apple's Metal (MPS); PyTorch has no CUDA, ROCm or XPU builds for macOS.
    public static let compute: [(label: String, backend: String)] = [("GPU · Apple Metal (MPS)", ManagedPython.mps), ("CPU", ManagedPython.cpu)]
    /// GPU first when this Mac has one PyTorch can use, as Windows selects "GPU · Automatic"; CPU otherwise.
    public static func defaultCompute(gpuAvailable: Bool) -> Int { gpuAvailable ? 0 : 1 }

    public static let presetHint = "Use Quick check to try the training path with a short run. Use Standard for a longer experiment."
    public static func recipeLine(steps: Int, sequence: Int, rank: Int) -> String {
        "\(ChartFormat.n0(steps)) optimizer steps · \(ChartFormat.n0(sequence)) tokens · rank \(ChartFormat.n0(rank))"
    }

    // Preflight.
    public static let checkingPython = "Checking Python and the selected compute device"
    public static func verifiedPython(_ deviceName: String) -> String { "Verified Python runtime · " + deviceName }
    public static let planEmpty = "Choose inputs to check your run."
    public static let planNote = "The base weights stay intact. Checkpoints and evidence are saved locally."
    public static let editInputs = "Edit the inputs and recheck."
    public static let checkingIntegrity = "Checking packages, model and bundle integrity…"

    public struct Readiness: Equatable, Sendable {
        public let baseReady, bundleReady: Bool
        public var lines: [String] {
            [TrainingLab.checkingPython, baseReady ? "Transformers model selected" : "Choose a local Transformers model with config.json.",
             bundleReady ? "Training bundle selected" : "Choose an exported training bundle."]
        }
        public var ready: Bool { baseReady && bundleReady }
    }

    public static func readiness(base: String, bundle: String) -> Readiness {
        let fm = FileManager.default
        return Readiness(baseReady: base.hasPrefix("/") && fm.fileExists(atPath: (base as NSString).appendingPathComponent("config.json")),
                         bundleReady: !bundle.isEmpty && fm.fileExists(atPath: (bundle as NSString).appendingPathComponent("manifest.json")))
    }

    public static func draftPlan(steps: Int, sequence: Int, rank: Int, device: String) -> String { recipeLine(steps: steps, sequence: sequence, rank: rank) + " · " + device }
    public static func plan(steps: Int, sequence: Int, rank: Int, deviceName: String) -> String {
        "\(ChartFormat.n0(steps)) optimizer steps · \(ChartFormat.n0(sequence)) tokens · rank \(rank) · \(deviceName)"
    }

    /// The line under the readiness checks once Check setup ends.
    public static func preflightOutcome(ready: Bool, sameDraft: Bool) -> String {
        ready && sameDraft ? "Preflight passed. No optimizer steps have run." :
            ready ? "The inputs changed during preflight. Recheck the current draft." : "Preflight did not pass. Review the reported issue."
    }

    /// Why the run's buttons are as they are (actionReason).
    public static func actionReason(busy: Bool, running: Bool, serving: Bool, hasRun: Bool, servable: Bool) -> String {
        busy ? (running ? "A run is active. Stop at checkpoint keeps committed work." : serving ? "Starting the adapter. Cancel serving stops it." : "Another lab operation is active.")
            : !hasRun ? "Prepare or choose a retained run to enable training."
            : !servable ? "Serve adapter becomes available once this run has written its adapter."
            : ""
    }

    public static let stopHelp = "Asks the runtime to stop at the next optimizer boundary. Committed checkpoints are kept."
    public static let cancelServeHelp = "Stops starting the adapter. Its process is ended; the trained adapter stays in the run folder."
    public static let chartEmpty = "No optimizer steps recorded for this run yet. The loss chart appears after the first step."
    public static let noCheckpoints = "No committed checkpoint observed yet."
    public static let resultsEmpty = "Choose a completed run to see its adapter and measurements."
    public static let resultsReading = "Reading run results…"

    public static func emptyState(hasRuns: Bool) -> (title: String, detail: String) {
        hasRuns ? ("Choose a run", "Select a retained run above to see its state, loss and checkpoints, or prepare a new one.")
            : ("No training runs yet", "Fill in the inputs, then choose Check setup. A prepared run can be started, stopped at a checkpoint and resumed later.")
    }

    /// A model folder's name as people read it: no quantisation suffix, "Instruct" spaced and the size set apart (FriendlyName).
    public static func friendlyName(_ name: String) -> String {
        var short = String(name[(name.lastIndex(of: "/").map { name.index(after: $0) } ?? name.startIndex)...])
        if let match = try? NSRegularExpression(pattern: #"^(.*?)-(?:UD-)?(?:Q\d[A-Za-z0-9_]*|IQ\d[A-Za-z0-9_]*)$"#)
            .firstMatch(in: short, range: NSRange(short.startIndex..., in: short)), let range = Range(match.range(at: 1), in: short) {
            short = String(short[range])
        }
        short = short.replacingOccurrences(of: "-Instruct", with: " Instruct")
        let pattern = try! NSRegularExpression(pattern: #"-(\d+(?:\.\d+)?[BM])(?=-|$)"#)
        return pattern.stringByReplacingMatches(in: short, range: NSRange(short.startIndex..., in: short), withTemplate: " · $1")
    }

    /// "1h 2m", "3m 4s" or "5.2s".
    public static func duration(_ seconds: Double) -> String {
        let total = max(0, seconds)
        if total >= 3600 { return "\(Int(total / 3600))h \(Int(total.truncatingRemainder(dividingBy: 3600) / 60))m" }
        if total >= 60 { return "\(Int(total / 60) % 60)m \(Int(total.truncatingRemainder(dividingBy: 60)))s" }
        var text = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), total)
        if text.hasSuffix(".0") { text.removeLast(2) }
        return text + "s"
    }

    static func folderName(_ path: String) -> String {
        path.trimmingCharacters(in: CharacterSet(charactersIn: "\\/")).split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
    }

    /// "12/1/2026 3:04 PM", as Windows' short date and time.
    public static func savedAt(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    /// The loss chart: one row per retained optimizer step; held-out loss only where it was measured.
    public static let lossChart = ChartDefinition(kind: "Line", x: "step", values: ["training loss", "held-out loss"], aggregate: "Raw", axis: "Numeric",
                                                  title: "Loss per optimizer step", palette: "Gym")

    public struct Tile: Equatable, Sendable {
        public let value, detail: String
        public init(value: String, detail: String) { self.value = value; self.detail = detail }
    }

    /// Everything the Run and Results stages show for one run, derived from its evidence and config.json.
    public struct Summary: Sendable {
        public let state: String
        public let shownState: String
        public let title: String
        public let config: String
        public let live: String
        public let stepReadout: String
        public let total: Int?
        public let progress: Double?
        public let loss, heldOut, checkpoint, elapsed: Tile
        public let checkpointSteps: Set<Int>
        public let checkpoints: [(title: String, saved: String, help: String)]
        public let chartTable: ChartTable
        public let chartCaption: String
        public let metricsWindow: String
        public let folder: String
        public let resultSummary: String
        public let raw: String
        public let servable: Bool
        public var hasMetrics: Bool { !chartTable.rows.isEmpty }
    }

    public static func summary(_ id: String, _ evidence: TrainingEvidence, spec: TrainingSpec?) -> Summary {
        let status = evidence.status
        let state = status["state"]?.string ?? "Unknown"
        let live = status["error"]?.string ?? status["detail"]?.string ?? ""
        var title = "Training run " + String(id.prefix(8)), config = ""
        if let spec {
            title = friendlyName(folderName(spec.base))
            config = "Base \(folderName(spec.base)) · bundle \(folderName(spec.bundle)) · \(ChartFormat.n0(spec.steps)) steps · sequence \(spec.sequenceLength) · rank \(spec.rank) · "
                + "learning rate \("\(spec.learningRate)".uppercased()) · \(spec.device) · seed \(spec.seed)"
        }
        let total = spec?.steps
        let validations = Dictionary(evidence.validations.map { ($0.step, $0.loss) }, uniquingKeysWith: { _, last in last })
        let step = status["step"]?.int ?? evidence.metrics.last?.step
        let readout = step.map { s in total.map { "\(ChartFormat.n0(s)) / \(ChartFormat.n0($0)) optimizer steps" } ?? "Step \(ChartFormat.n0(s))" } ?? ""
        let held = validations.max { $0.key < $1.key }
        let heldTile = Tile(value: held.map { String(format: "%.4f", $0.value) } ?? "—", detail: held.map { "at step \(ChartFormat.n0($0.key))" } ?? "")
        let points = Set(evidence.checkpoints.compactMap(\.step))
        let checkpointTile = Tile(value: points.max().map { ChartFormat.n0($0) } ?? "—", detail: points.isEmpty ? "" : "committed")
        let last = evidence.metrics.last
        let lossTile = Tile(value: last.map { String(format: "%.4f", $0.loss) } ?? "—", detail: last.map { "at step \(ChartFormat.n0($0.step))" } ?? "")
        let elapsed = status["elapsedSeconds"]?.double ?? last?.elapsed
        let measurable = step != nil && (total ?? 0) > 0 && ["Training", "Interrupted", "Completed"].contains(state)
        let progress = measurable ? min(Double(step!), Double(total!)) / Double(total!) : nil
        let table = ChartTable(columns: ["step", "training loss", "held-out loss"],
                               rows: evidence.metrics.map { [.number(Double($0.step)), .number($0.loss), validations[$0.step].map { .number($0) } ?? .null] })
        let rows = evidence.checkpoints.map { c in
            (title: c.step.map { "Checkpoint saved · step \(ChartFormat.n0($0))" } ?? "Checkpoint details unavailable", saved: "Saved " + savedAt(c.savedAt), help: "\(c.name) · \(c.state)")
        }
        var result = "Results appear when the adapter finishes training."
        if state == "Completed" {
            result = "\(step.map { ChartFormat.n0($0) } ?? "") optimizer steps completed. "
                + (last.map { "Training loss \(String(format: "%.4f", $0.loss)). " } ?? "")
                + (held.map { "Held-out loss \(String(format: "%.4f", $0.value)) at step \(ChartFormat.n0($0.key))." } ?? "")
            result = result.trimmingCharacters(in: .whitespaces)
        }
        return Summary(state: state, shownState: state == "Interrupted" ? "Paused" : state, title: title, config: config, live: live, stepReadout: readout, total: total,
                       progress: progress, loss: lossTile, heldOut: heldTile, checkpoint: checkpointTile,
                       elapsed: Tile(value: elapsed.map(duration) ?? "—", detail: ""), checkpointSteps: points, checkpoints: rows, chartTable: table,
                       chartCaption: "\(ChartFormat.n0(evidence.metrics.count)) optimizer observations · \(ChartFormat.n0(validations.count)) held-out measurements",
                       metricsWindow: TrainingEvidence.metricsWindow, folder: evidence.folder, resultSummary: result, raw: NetJSON.write(evidence.json, indent: true),
                       servable: evidence.servable)
    }

    /// Start training is offered on Preflight only for the run this draft just checked, while it is Ready.
    public static func canStartPrepared(prepared: String?, selected: String?, state: String, busy: Bool) -> Bool {
        prepared != nil && prepared == selected && state == "Ready" && !busy
    }

    public static let stoppedNotice = "Training stopped at a checkpoint. Committed checkpoints are kept; choose Resume training to continue from the latest one."
    public static let adapterConnected = "Adapter connected. Stop it from Models & connections when you are finished."
    public static func adapterCheckFailed(_ detail: String) -> String {
        "The adapter is serving, but its chat check did not pass. \(detail) Check the connection in Models & connections."
    }
}

/// PreparePythonCompute for Training lab's Check setup: the chosen Python, else AI Gym's managed one for the chosen backend
/// (installed after the person agrees), with an offer to check on CPU when the GPU path fails.
public enum TrainingPython {
    public enum Next: Sendable {
        case ready(PythonComputePlan)
        /// Ask before installing. `alternative` is "Use CPU" for a GPU recipe.
        case install(ManagedPython.Recipe, title: String, detail: String, confirm: String, alternative: String?)
        /// The GPU path failed; ask before checking on CPU.
        case offerCpu(title: String, detail: String, confirm: String)
    }

    public static let noGpu = "macOS did not report a GPU with a supported PyTorch backend for this selection."

    public static func offerCpu(_ reason: String) -> Next {
        .offerCpu(title: "Check this training run on CPU?", detail: "CPU training uses system RAM and may take longer.\n\n" + reason, confirm: "Check on CPU")
    }

    public static func installDetail(display: String, cpu: Bool, customError: String?) -> String {
        var text = "Install an isolated Python environment for \(display)."
            + (cpu ? " AI Gym downloads PyTorch and text-model dependencies." : " AI Gym downloads PyTorch and its GPU libraries. This can require several GB.")
            + " When setup passes, AI Gym will check the training run."
        if let customError { text += "\n\nSelected Python check: " + customError }
        return text
    }

    static func message(_ error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? "\(error)" }

    /// What to do next for this backend. `gpuAvailable` says whether this Mac has a GPU PyTorch can use (Apple silicon).
    public static func resolve(backend: String, custom: String, gpuAvailable: Bool, progress: (String) -> Void, cancel: Cancellation?) throws -> Next {
        let cpu = backend == ManagedPython.cpu
        if !cpu && !gpuAvailable { return offerCpu(noGpu) }
        var customError: String?
        let trimmed = custom.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("/"), FileManager.default.fileExists(atPath: trimmed) {
            progress("Checking the selected Python environment for \(cpu ? "CPU" : ManagedPython.label(backend))…")
            do { return .ready(try probe(trimmed, backend)) } catch { customError = message(error) }
        }
        let recipe: ManagedPython.Recipe
        do { recipe = try ManagedPython.recipe(backend) } catch {
            if !cpu { return offerCpu(message(error)) }
            throw LabError(message(error) + (customError.map { " Selected Python check: " + $0 } ?? ""))
        }
        if let installed = ManagedPython.installed(recipe, packed: false) {
            progress("Checking the installed \(recipe.display) Python runtime…")
            do { return .ready(try probe(installed, backend)) } catch {
                if !cpu { return offerCpu(message(error)) }
                throw error
            }
        }
        return .install(recipe, title: "Install Python runtime?", detail: installDetail(display: recipe.display, cpu: cpu, customError: customError), confirm: "Install & check", alternative: cpu ? nil : "Use CPU")
    }

    static func probe(_ python: String, _ backend: String) throws -> PythonComputePlan {
        try ManagedPython.probe(python, backend: backend, gpu: nil, soleDevice: backend != ManagedPython.cpu, training: true, packed: false, cancel: nil)
    }

    /// Installs the managed Python for the recipe and checks it for training. A failed GPU install is offered on CPU.
    public static func install(_ recipe: ManagedPython.Recipe, progress: @escaping (String) -> Void, cancel: Cancellation?) throws -> Next {
        do {
            return .ready(try ManagedPython.install(recipe, gpu: nil, soleDevice: recipe.backend != ManagedPython.cpu, training: true, packed: false,
                                                    progress: progress, cancel: cancel))
        } catch {
            if recipe.backend != ManagedPython.cpu && cancel?.isCancelled != true { return offerCpu(message(error)) }
            throw error
        }
    }
}

extension TrainingLab {
    /// Whether this Mac has a GPU PyTorch can train on (Apple silicon's Metal).
    public static func gpuAvailable() -> Bool { GraphicsAdapters.detect().contains { ManagedPython.backend($0) == ManagedPython.mps } }
}
