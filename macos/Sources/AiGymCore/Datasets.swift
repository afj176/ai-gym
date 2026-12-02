import Foundation

/// Datasets: JSONL import, the deterministic entity split and training-bundle export.
/// Mirrors windows/src/AiGym/GymDatasets.cs; shared/fixtures/datasets holds the golden cases.
public struct DatasetError: Error, LocalizedError, CustomStringConvertible {
    public let description: String
    public init(_ text: String) { description = text }
    public var errorDescription: String? { description }
}

public struct Message: Equatable, Hashable, Sendable {
    public let role: String
    public let content: String
    /// Optional, assistant messages only: 0 keeps the reply as context without learning from it.
    public let weight: Int?
    public init(role: String, content: String, weight: Int? = nil) { self.role = role; self.content = content; self.weight = weight }

    public var json: JSON {
        var pairs: [(String, JSON)] = [("role", .string(role)), ("content", .string(content))]
        if let weight { pairs.append(("weight", .int(weight))) }
        return .object(pairs)
    }
}

public struct Example: Equatable, Hashable, Sendable {
    public let entity: String
    public let messages: [Message]
    /// Optional: "generated" marks a row a model wrote.
    public let origin: String?
    public init(entity: String, messages: [Message], origin: String? = nil) { self.entity = entity; self.messages = messages; self.origin = origin }

    public var messagesJSON: JSON { .array(messages.map(\.json)) }
    public var json: JSON {
        var pairs: [(String, JSON)] = [("entity", .string(entity)), ("messages", messagesJSON)]
        if let origin { pairs.append(("origin", .string(origin))) }
        return .object(pairs)
    }
}

public struct Dataset: Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var imported: Date
    public var importedText: String?
    public var sourceHash: String
    public var examples: [Example]
    public var contentHash: String
    /// Optional: the entities of a held-out file of the user's own. When present it is the held-out side in place of the 80/20 split.
    public var heldOut: [String]?

    public init(id: String, name: String, imported: Date, importedText: String?, sourceHash: String, examples: [Example], contentHash: String, heldOut: [String]? = nil) {
        self.id = id; self.name = name; self.imported = imported; self.importedText = importedText; self.sourceHash = sourceHash; self.examples = examples; self.contentHash = contentHash
        self.heldOut = heldOut
    }

    public var entities: Int { Set(examples.map(\.entity)).count }

    /// Members in the Windows order; `HeldOut` only when present, so older datasets keep their hashes.
    public var json: JSON {
        var pairs: [(String, JSON)] = [("Id", .verbatim(id)), ("Name", .string(name)), ("Imported", importedText.map { .verbatim($0) } ?? Store.timestamp(imported)),
                                       ("SourceHash", .string(sourceHash)), ("Examples", .array(examples.map(\.json))), ("ContentHash", .string(contentHash))]
        if let heldOut { pairs.append(("HeldOut", .array(heldOut.map { .string($0) }))) }
        return .object(pairs)
    }
}

public struct SkippedDataset: Sendable {
    public let file: String
    public let reason: String
}

public enum Datasets {
    public static let maxSourceBytes = 128 * 1024 * 1024
    public static let maxSavedBytes = 256 * 1024 * 1024
    public static let maxExamples = 50_000
    public static let roles: Set<String> = ["system", "user", "assistant"]
    public static let splitPolicy = "Exact entity SHA-256 order; first ceil(20%) held out. Semantic duplicates require review."
    public static let ownSplitPolicy = "The entities of a held-out file the user supplied. Semantic duplicates require review."

    public static func contentHash(_ examples: [Example]) -> String {
        SHA256.hex(NetJSON.write(.array(examples.map(\.json))))
    }

    static func optionalString(_ value: JSON?) throws -> String? {
        guard let value else { return nil }
        if value.isNull { return nil }
        guard let s = value.string else { throw JSONError(description: "expected a string") }
        return s
    }

    /// A nullable Int32 as System.Text.Json reads it: an integer literal in range; 1.0 or true is a JSON error.
    static func optionalInt32(_ value: JSON?) throws -> Int? {
        guard let value, !value.isNull else { return nil }
        guard case let .int(i) = value, i >= Int(Int32.min), i <= Int(Int32.max) else { throw JSONError(description: "expected an integer") }
        return i
    }

    /// JsonSerializer.Deserialize<GymExample>: exact property names; wrong types are a JSON error. nil means a JSON null row.
    static func parseRow(_ line: String) throws -> (entity: String?, messages: [Message?]?, origin: String?)? {
        let value = try JSONParser.parse(line)
        if value.isNull { return nil }
        guard value.pairs != nil else { throw JSONError(description: "expected an object") }
        let entity = try optionalString(value["entity"])
        var messages: [Message?]?
        if let raw = value["messages"], !raw.isNull {
            guard let items = raw.array else { throw JSONError(description: "messages must be an array") }
            messages = try items.map { item in
                if item.isNull { return nil }
                guard item.pairs != nil else { throw JSONError(description: "each message must be an object") }
                let role = try optionalString(item["role"])
                let content = try optionalString(item["content"])
                return Message(role: role ?? "\u{0}null", content: content ?? "\u{0}null", weight: try optionalInt32(item["weight"]))
            }
        }
        return (entity, messages, try optionalString(value["origin"]))
    }

    static func valid(_ entity: String?, _ messages: [Message?]?, _ origin: String?) -> Bool {
        guard let entity, !Store.isBlank(entity), entity.utf16.count <= 500 else { return false }
        guard let messages, messages.count > 1, messages.count <= 64, messages.allSatisfy({ $0 != nil }) else { return false }
        let m = messages.compactMap { $0 }
        guard m.last?.role == "assistant", m.contains(where: { $0.role == "user" }) else { return false }
        guard m.allSatisfy({ roles.contains($0.role) && $0.content != "\u{0}null" && !Store.isBlank($0.content) && $0.content.utf16.count <= 32000 }) else { return false }
        guard m.allSatisfy({ $0.weight == nil || ($0.role == "assistant" && ($0.weight == 0 || $0.weight == 1)) }) else { return false }
        return m.contains(where: { $0.role == "assistant" && $0.weight != 0 }) && (origin == nil || origin == "generated")
    }

    /// File.ReadAllText: a UTF-8 byte order mark is dropped and invalid bytes become U+FFFD.
    public static func decode(_ data: Data) -> String {
        var bytes = data
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        return String(decoding: bytes, as: UTF8.self)
    }

    public static func importJSONL(_ url: URL) throws -> Dataset {
        let data = try Data(contentsOf: url)
        if data.count > maxSourceBytes { throw DatasetError("Dataset exceeds 128 MiB.") }
        let text = decode(data)
        var examples: [Example] = []
        // Split on LF code units: Swift treats CR LF as one Character, but Windows splits on LF alone.
        for scalars in text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(String.UnicodeScalarView(scalars))
            if Store.isBlank(line) { continue }
            if examples.count >= maxExamples { throw DatasetError("Use at most 50,000 examples.") }
            let row: (entity: String?, messages: [Message?]?, origin: String?)?
            do { row = try parseRow(line) } catch {
                throw DatasetError("Row \(examples.count + 1) of \(url.lastPathComponent) is not valid JSON. Choose a JSONL file with one conversation per line. (\(error))")
            }
            guard let row else { throw DatasetError("Empty example.") }
            guard valid(row.entity, row.messages, row.origin) else {
                throw DatasetError("Invalid example at row \(examples.count + 1). Each needs an entity and bounded user/assistant messages, ending with assistant, with at least one assistant reply to learn from.")
            }
            examples.append(Example(entity: row.entity!, messages: row.messages!.compactMap { $0 }, origin: row.origin))
        }
        if examples.count < 2 || Set(examples.map(\.entity)).count < 2 {
            throw DatasetError("Use at least two examples from distinct entities.")
        }
        return Dataset(id: UUID().uuidString.lowercased(), name: url.deletingPathExtension().lastPathComponent, imported: Date(), importedText: nil,
                       sourceHash: SHA256.hex(text), examples: examples, contentHash: contentHash(examples))
    }

    public static func validate(_ dataset: Dataset) throws {
        guard !dataset.id.isEmpty, dataset.id != "00000000-0000-0000-0000-000000000000",
              (2...maxExamples).contains(dataset.examples.count), dataset.contentHash == contentHash(dataset.examples) else {
            throw DatasetError("Saved dataset content changed or is invalid. Re-import the reviewed source.")
        }
        if let held = dataset.heldOut {
            let entities = Set(dataset.examples.map { OKey($0.entity) })
            if held.isEmpty || held.contains(where: { !entities.contains(OKey($0)) }) || Set(held.map(OKey.init)).count != held.count || held.count >= entities.count {
                throw DatasetError("The saved dataset's held-out list does not match its conversations. Re-import the reviewed source.")
            }
        }
    }

    public static func folder(_ root: URL = Store.root) -> URL { root.appendingPathComponent("datasets", isDirectory: true) }

    @discardableResult
    public static func save(_ dataset: Dataset, root: URL = Store.root) throws -> URL {
        try validate(dataset)
        let url = folder(root).appendingPathComponent("\(dataset.id).json")
        try Store.writeJSON(dataset.json, to: url)
        return url
    }

    public static func fromJSON(_ value: JSON) throws -> Dataset {
        guard let imported = value["Imported"]?.string else { throw DatasetError("The file holds no dataset.") }
        let examples = try (value["Examples"]?.array ?? []).map { row -> Example in
            guard let entity = row["entity"]?.string, let messages = row["messages"]?.array else { throw DatasetError("A saved example is incomplete.") }
            return Example(entity: entity, messages: try messages.map {
                guard let role = $0["role"]?.string, let content = $0["content"]?.string else { throw DatasetError("A saved message is incomplete.") }
                return Message(role: role, content: content, weight: $0["weight"]?.int)
            }, origin: row["origin"]?.string)
        }
        var heldOut: [String]?
        if let raw = value["HeldOut"], !raw.isNull {
            guard let list = raw.array else { throw DatasetError("The saved held-out list is not a list.") }
            heldOut = try list.map { guard let entity = $0.string else { throw DatasetError("The saved held-out list does not match its conversations. Re-import the reviewed source.") }; return entity }
        }
        return Dataset(id: (value["Id"]?.string ?? "").lowercased(), name: value["Name"]?.string ?? "", imported: Store.parseTime(imported) ?? Date(),
                       importedText: imported, sourceHash: value["SourceHash"]?.string ?? "", examples: examples, contentHash: value["ContentHash"]?.string ?? "", heldOut: heldOut)
    }

    /// Every saved dataset; an unreadable file is left on disk and reported, never hiding the others.
    public static func load(root: URL = Store.root) -> (datasets: [Dataset], skipped: [SkippedDataset]) {
        let dir = folder(root)
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return ([], []) }
        var datasets: [Dataset] = [], skipped: [SkippedDataset] = []
        for file in files.filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            do {
                let size = (try file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                if size > maxSavedBytes { throw DatasetError("Saved dataset exceeds its 256 MiB size bound.") }
                guard let value = try Store.readJSON(file), value.pairs != nil else { throw DatasetError("The file holds no dataset.") }
                let data = try fromJSON(value)
                try validate(data)
                datasets.append(data)
            } catch {
                skipped.append(SkippedDataset(file: file.lastPathComponent, reason: "\(error)"))
            }
        }
        return (datasets, skipped)
    }

    /// The held-out entities: the dataset's own list when it has one, otherwise the first ceil(20%) by entity hash.
    public static func heldOut(_ dataset: Dataset) -> Set<String> {
        if let own = dataset.heldOut { return Set(own) }
        let entities = Array(Set(dataset.examples.map(\.entity))).sorted { SHA256.hex($0) < SHA256.hex($1) }
        return Set(entities.prefix(max(1, (entities.count + 4) / 5)))
    }

    /// How the review screen explains the split (MainWindow.Gym.cs).
    public static func splitNote(_ dataset: Dataset) -> String {
        let held = heldOut(dataset).count, entities = AddDatasetSession.n(dataset.entities)
        return dataset.heldOut != nil
            ? "\(AddDatasetSession.n(held)) of \(entities) entities are held out: the ones in the held-out file you chose when adding this dataset."
            : "\(AddDatasetSession.n(held)) of \(entities) entities are held out: the first ceil(20%) in SHA-256 order. An entity's examples always stay on one side."
    }

    public static func bundleLines(_ dataset: Dataset, held: Set<String>, evaluation: Bool) -> String {
        dataset.examples.filter { held.contains($0.entity) == evaluation }
            .map { NetJSON.write(.object([("messages", $0.messagesJSON)])) + "\n" }.joined()
    }

    @discardableResult
    public static func export(_ dataset: Dataset, to destination: URL) throws -> URL {
        try validate(dataset)
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) { throw DatasetError("Export needs a new folder; existing bundles are preserved.") }
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let stage = parent.appendingPathComponent(".aigym-\(UUID().uuidString.lowercased())", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        let held = heldOut(dataset)
        let train = bundleLines(dataset, held: held, evaluation: false), evaluation = bundleLines(dataset, held: held, evaluation: true)
        try Data(train.utf8).write(to: stage.appendingPathComponent("train.jsonl"))
        try Data(evaluation.utf8).write(to: stage.appendingPathComponent("evaluation.jsonl"))
        try Store.writeJSON(.object([
            ("Version", 1), ("Kind", "ai-gym-training-handoff"), ("Id", .verbatim(dataset.id)), ("Name", .string(dataset.name)),
            ("SourceHash", .string(dataset.sourceHash)), ("CreatedUtc", Store.timestamp()), ("SplitPolicy", .string(dataset.heldOut == nil ? splitPolicy : ownSplitPolicy)),
            ("Examples", .array(dataset.examples.map { .object([("EntityHash", .string(SHA256.hex($0.entity))), ("Split", held.contains($0.entity) ? "evaluation" : "train")]) })),
            ("Files", .object([("TrainSha256", .string(SHA256.hex(train))), ("EvaluationSha256", .string(SHA256.hex(evaluation)))])),
        ]), to: stage.appendingPathComponent("manifest.json"))
        try fm.moveItem(at: stage, to: destination)
        return destination
    }

    public static func verifyBundle(_ folder: URL) throws -> JSON {
        guard let manifest = try Store.readJSON(folder.appendingPathComponent("manifest.json")),
              manifest["Kind"]?.string == "ai-gym-training-handoff", manifest["Version"]?.int == 1 else {
            throw DatasetError("This folder is not an AI Gym training bundle.")
        }
        for (name, key) in [("train.jsonl", "TrainSha256"), ("evaluation.jsonl", "EvaluationSha256")] {
            let text = decode(try Data(contentsOf: folder.appendingPathComponent(name)))
            if SHA256.hex(text) != (manifest["Files"]?[key]?.string ?? "").uppercased() {
                throw DatasetError("\(name) no longer matches its manifest. Export the bundle again.")
            }
        }
        return manifest
    }

    /// training-bundles.json: newest first, at most 50, deduplicated by path.
    public static func rememberBundle(name: String, path: URL) {
        // Shell (profile safety): an unreadable list is kept as it is rather than replaced, as Windows leaves it.
        let saved = Store.profile("training-bundles.json") { $0.array == nil ? "The file does not hold a list of bundles." : nil }
        guard saved.error == nil else { return }
        var items = saved.json?.array ?? []
        items.removeAll { $0["Path"]?.string == path.path }
        items.insert(.object([("Name", .string(name)), ("Path", .string(path.path))]), at: 0)
        try? Store.write("training-bundles.json", .array(Array(items.prefix(50))))
    }

    public static func recentBundles() -> [(name: String, path: String)] {
        ((try? Store.read("training-bundles.json"))?.array ?? []).compactMap { item in
            guard let name = item["Name"]?.string, let path = item["Path"]?.string,
                  FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent("manifest.json")) else { return nil }
            return (name, path)
        }
    }
}

/// Files dropped on the Datasets page or on Add dataset's drop zone are added as the file picker adds them; other file
/// types are not imported (MainWindow.Gym.cs).
public enum DatasetDrop {
    public static let title = "Drop files here"
    public static let hint = "JSONL · JSON · CSV · TSV · Parquet. Several files can be combined into one dataset."
    public static let caption = "Import as a dataset"
    public static let unsupported = "Drop JSONL, JSON, CSV, TSV or Parquet files. Other file types are not imported."
    public static let busy = "Finish or cancel the current lab operation first."
    public static let exported = "Training bundle exported. Use this folder as the reviewed bundle in Training lab."
    public static let exportedTo = "Training bundle exported to"

    public static func accepted(_ urls: [URL]) -> [URL] { urls.filter { AddDatasetSession.fileTypes.contains($0.pathExtension.lowercased()) } }
}
