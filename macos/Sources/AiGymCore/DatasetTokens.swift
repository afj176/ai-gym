import Foundation

// Token lengths of conversations, counted by shared/runtime/Count-Tokens.py with a local base model's tokenizer, the way
// training counts them. Mirrors windows/src/AiGym/DatasetTokens.cs; shared/CONTRACTS.md "Token lengths".

/// Conversations left out as longer than the training length, as the source record keeps it.
public struct TokenLimit: Equatable, Sendable {
    public let limit: Int
    public let leftOut: Int
    public let tokenizer: String
    public init(limit: Int, leftOut: Int, tokenizer: String) { self.limit = limit; self.leftOut = leftOut; self.tokenizer = tokenizer }
}

/// Token lengths, one per conversation, in the order they were counted.
public struct TokenLengths: Equatable, Sendable {
    public let counts: [Int]
    public init(_ counts: [Int]) { self.counts = counts }

    public var median: Int { counts.isEmpty ? 0 : counts.sorted()[counts.count / 2] }
    public var percentile95: Int {
        counts.isEmpty ? 0 : counts.sorted()[min(counts.count - 1, Int((Double(counts.count) * 0.95).rounded(.up)) - 1)]
    }
    public var longest: Int { counts.max() ?? 0 }
    public func over(_ limit: Int) -> Int { counts.filter { $0 > limit }.count }

    /// Counts in `buckets` equal-width bins from 0 to the longest, for a small bar chart.
    public func histogram(_ buckets: Int) -> [Int] {
        var bins = [Int](repeating: 0, count: buckets)
        if counts.isEmpty { return bins }
        let width = Double(max(1, longest)) / Double(buckets)
        for c in counts { bins[min(buckets - 1, Int(Double(c) / width))] += 1 }
        return bins
    }
}

public enum DatasetTokens {
    /// The training lengths Training lab offers; conversations longer than the chosen one stop a run.
    public static let trainingLengths = [512, 1024, 2048, 4096]

    public static var script: URL { Training.runtimeDir.appendingPathComponent("Count-Tokens.py") }

    /// Runs Count-Tokens.py with `python` over `examples` and returns their counts in the same order.
    public static func count(python: String, script: URL = DatasetTokens.script, baseModel: String, examples: [Example], cancel: Cancellation? = nil) throws -> TokenLengths {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if Store.isBlank(python) || !fm.fileExists(atPath: python) {
            throw DatasetError("Set up Python in Training lab first; token counting uses the same Python as training.")
        }
        if Store.isBlank(baseModel) || !fm.fileExists(atPath: baseModel, isDirectory: &isDirectory) || !isDirectory.boolValue {
            throw DatasetError("Choose a local Transformers base model in Training lab first; tokens are counted with its tokenizer.")
        }
        let folder = fm.temporaryDirectory.appendingPathComponent("aigym-tokens-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let input = folder.appendingPathComponent("input.jsonl"), output = folder.appendingPathComponent("counts.json")
        let lines = examples.map { NetJSON.write(.object([("messages", .array($0.messages.map(\.json)))])) + "\n" }.joined()
        try Data(lines.utf8).write(to: input)
        // Shell: started under the watchdog so it stops if AI Gym quits (OwnedProcess).
        guard let process = try? OwnedProcess.make(python, ["-u", script.path, "--base", baseModel, "--input", input.path, "--output", output.path]) else {
            throw DatasetError("Python could not be started.")
        }
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        do { try process.run() } catch { throw DatasetError("Python could not be started.") }
        cancel?.onCancel { if process.isRunning { process.terminate() } }
        let errorText = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        if cancel?.isCancelled == true { throw DatasetError("Token counting stopped.") }
        if process.terminationStatus != 0 {
            let reason = errorText.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            throw DatasetError("Tokens could not be counted. " + (reason.isEmpty ? "Python stopped without a message." : reason))
        }
        guard let document = try? Store.readJSON(output), let list = document["counts"]?.array else {
            throw DatasetError("Token counts do not line up with the conversations.")
        }
        let counts = list.compactMap(\.int)
        if counts.count != list.count || counts.count != examples.count { throw DatasetError("Token counts do not line up with the conversations.") }
        return TokenLengths(counts)
    }

    /// Training lab's base model and Python, as Windows asks Training lab for them. Training lab sets `TrainingLabChoice`
    /// as the user picks; before that, the same defaults Training lab starts with: the configured Python (or the Python
    /// AI Gym set up) and the first local Transformers chat model.
    public static func trainingChoice() -> (python: String, baseModel: String) {
        var python = TrainingLabChoice.python
        if Store.isBlank(python) { python = Models.python() ?? "" }
        if Store.isBlank(python), let recipe = try? ManagedPython.recipe(ManagedPython.cpu) { python = ManagedPython.installed(recipe, packed: false) ?? "" }
        var base = TrainingLabChoice.baseModel
        if Store.isBlank(base) {
            base = Models.scan(Models.roots()).first { !$0.isGGUF && $0.task == "Chat" && !$0.format.contains("GPTQ") && !$0.format.contains("AWQ") }?.path ?? ""
        }
        return (python, base)
    }

    /// The tokenizer's name as the card and the record show it: the base model's folder name.
    public static func tokenizerName(_ baseModel: String) -> String {
        let trimmed = baseModel.trimmingCharacters(in: CharacterSet(charactersIn: "\\/"))
        return trimmed.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? trimmed
    }
}

/// What Training lab has chosen, for the token card in Add dataset. Training lab sets it when its base model or Python changes.
public enum TrainingLabChoice {
    nonisolated(unsafe) public static var baseModel = ""
    nonisolated(unsafe) public static var python = ""
}
