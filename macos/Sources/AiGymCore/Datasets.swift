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

/// A dataset's conversations with what is worked out from them once. Copies of a Dataset share it.
final class ExampleStore: @unchecked Sendable {
    let examples: [Example]
    private let lock = NSLock()
    private var entitySet: Set<String>?
    private var cached: (own: [String]?, value: DatasetSplit)?
    init(_ examples: [Example]) { self.examples = examples }

    private func entities() -> Set<String> {
        if let entitySet { return entitySet }
        var found = Set<String>()
        for x in examples { found.insert(x.entity) }
        entitySet = found
        return found
    }
    var entityCount: Int { lock.lock(); defer { lock.unlock() }; return entities().count }

    func split(_ own: [String]?) -> DatasetSplit {
        lock.lock()
        defer { lock.unlock() }
        if let cached, cached.own == own { return cached.value }
        let held: Set<String>
        if let own { held = Set(own) } else {
            let ordered = entities().map { (Digest(text: $0), $0) }.sorted { $0.0 < $1.0 }
            held = Set(ordered.prefix(max(1, (ordered.count + 4) / 5)).map { $0.1 })
        }
        var training: [Int32] = [], heldOut: [Int32] = []
        for i in examples.indices { if held.contains(examples[i].entity) { heldOut.append(Int32(i)) } else { training.append(Int32(i)) } }
        let value = DatasetSplit(held: held, training: training, heldOut: heldOut)
        cached = (own, value)
        return value
    }
}

/// Which conversations are on each side, as positions in the dataset.
public struct DatasetSplit: Sendable {
    public let held: Set<String>
    public let training: [Int32]
    public let heldOut: [Int32]
}

public struct Dataset: Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var imported: Date
    public var importedText: String?
    public var sourceHash: String
    public var examples: [Example] {
        get { store.examples }
        set { store = ExampleStore(newValue) }
    }
    public var contentHash: String
    /// Optional: the entities of a held-out file of the user's own. When present it is the held-out side in place of the 80/20 split.
    public var heldOut: [String]?
    var store: ExampleStore

    public init(id: String, name: String, imported: Date, importedText: String?, sourceHash: String, examples: [Example], contentHash: String, heldOut: [String]? = nil) {
        self.init(id: id, name: name, imported: imported, importedText: importedText, sourceHash: sourceHash, store: ExampleStore(examples), contentHash: contentHash, heldOut: heldOut)
    }

    init(id: String, name: String, imported: Date, importedText: String?, sourceHash: String, store: ExampleStore, contentHash: String, heldOut: [String]?) {
        self.id = id; self.name = name; self.imported = imported; self.importedText = importedText; self.sourceHash = sourceHash; self.store = store; self.contentHash = contentHash
        self.heldOut = heldOut
    }

    public static func == (a: Dataset, b: Dataset) -> Bool {
        a.id == b.id && a.name == b.name && a.imported == b.imported && a.importedText == b.importedText && a.sourceHash == b.sourceHash
            && a.contentHash == b.contentHash && a.heldOut == b.heldOut && (a.store === b.store || a.examples == b.examples)
    }

    public var entities: Int { store.entityCount }

    /// Members in the Windows order; `HeldOut` only when present, so older datasets keep their hashes.
    public var json: JSON { headJSON.setting("Examples", .array(examples.map(\.json))) }

    /// The same without the conversations, for writing them one at a time.
    var headJSON: JSON {
        var pairs: [(String, JSON)] = [("Id", .verbatim(id)), ("Name", .string(name)), ("Imported", importedText.map { .verbatim($0) } ?? Store.timestamp(imported)),
                                       ("SourceHash", .string(sourceHash)), ("Examples", .array([])), ("ContentHash", .string(contentHash))]
        if let heldOut { pairs.append(("HeldOut", .array(heldOut.map { .string($0) }))) }
        return .object(pairs)
    }
}

public struct SkippedDataset: Sendable {
    public let file: String
    public let reason: String
}

public enum Datasets {
    public static let maxSourceBytes = 1 << 30
    public static let maxSavedBytes = 2 << 30
    public static let maxExamples = 1_000_000
    public static let roles: Set<String> = ["system", "user", "assistant"]
    public static let splitPolicy = "Exact entity SHA-256 order; first ceil(20%) held out. Semantic duplicates require review."
    public static let ownSplitPolicy = "The entities of a held-out file the user supplied. Semantic duplicates require review."

    public static func contentHash(_ examples: [Example]) -> String {
        // The hash of the compact JSON, written straight into the hash so a large dataset is never held as one text.
        var hasher = SHA256.Hasher(), out: [UInt8] = [0x5B]
        for (i, example) in examples.enumerated() {
            if i > 0 { out.append(0x2C) }
            NetJSON.write(example.json, nil, into: &out)
            if out.count >= 1 << 16 { hasher.update(out); out.removeAll(keepingCapacity: true) }
        }
        out.append(0x5D)
        hasher.update(out)
        return SHA256.hex(digest: hasher.finish())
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
        let file = url.lastPathComponent
        let length = try DatasetSources.fileLength(url)
        if length > Int64(maxSourceBytes) { throw DatasetError("Dataset exceeds 1 GiB.") }
        try Capacity.require(file, length * Capacity.loadFactor)
        var examples: [Example] = [], hasher = SHA256.Hasher(), number = 0
        // Split on LF bytes: Swift treats CR LF as one Character, but Windows splits on LF alone. A line feed is never
        // part of a longer UTF-8 sequence, so decoding line by line gives the same text.
        try ByteLines.each(url.path, skipMark: true) { bytes, last in
            let line = String(decoding: bytes, as: UTF8.self)
            hasher.update(line.utf8)
            if !last { hasher.update([0x0A]) }
            number += 1
            if number & 8191 == 0 { try Capacity.guardMemory("Reading " + file) }
            if Store.isBlank(line) { return true }
            if examples.count >= maxExamples { throw DatasetError("Use at most 1,000,000 examples.") }
            let row: (entity: String?, messages: [Message?]?, origin: String?)?
            do { row = try parseRow(line) } catch {
                throw DatasetError("Row \(examples.count + 1) of \(file) is not valid JSON. Choose a JSONL file with one conversation per line. (\(error))")
            }
            guard let row else { throw DatasetError("Empty example.") }
            guard valid(row.entity, row.messages, row.origin) else {
                throw DatasetError("Invalid example at row \(examples.count + 1). Each needs an entity and bounded user/assistant messages, ending with assistant, with at least one assistant reply to learn from.")
            }
            examples.append(Example(entity: row.entity!, messages: row.messages!.compactMap { $0 }, origin: row.origin))
            return true
        }
        let store = ExampleStore(examples)
        if examples.count < 2 || store.entityCount < 2 {
            throw DatasetError("Use at least two examples from distinct entities.")
        }
        return Dataset(id: UUID().uuidString.lowercased(), name: url.deletingPathExtension().lastPathComponent, imported: Date(), importedText: nil,
                       sourceHash: SHA256.hex(digest: hasher.finish()), store: store, contentHash: contentHash(examples), heldOut: nil)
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
        let parts: [(String, JSONFile.Part)] = (dataset.headJSON.pairs ?? []).map { pair in
            pair.0 == "Examples" ? (pair.0, .list(count: dataset.examples.count, item: { dataset.examples[$0].json })) : (pair.0, .value(pair.1))
        }
        try JSONFile.write(parts, to: url, limit: Int64(maxSavedBytes), over: "The saved dataset would exceed its 2 GiB size bound. Keep fewer conversations.")
        if let stamp = try? stamp(url) { remember(url, stamp, dataset) }
        return url
    }

    /// Pages list datasets often. A file that has not changed since it was verified is not read again while something still holds it.
    private struct Verified {
        let stamp: Stamp
        let head: Dataset
        weak var store: ExampleStore?
    }
    private struct Stamp: Equatable { let size: Int64; let written: Date?; let node: UInt64? }
    private static let verifiedLock = NSLock(), loadLock = NSLock()
    nonisolated(unsafe) private static var verified: [String: Verified] = [:]

    private static func stamp(_ url: URL) throws -> Stamp {
        let facts = try FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
        return Stamp(size: (facts[.size] as? NSNumber)?.int64Value ?? 0, written: facts[.modificationDate] as? Date, node: (facts[.systemFileNumber] as? NSNumber)?.uint64Value)
    }
    private static func remember(_ url: URL, _ stamp: Stamp, _ dataset: Dataset) {
        var head = dataset
        head.examples = []
        verifiedLock.lock()
        verified[url.path] = Verified(stamp: stamp, head: head, store: dataset.store)
        verifiedLock.unlock()
    }
    private static func known(_ url: URL, _ stamp: Stamp) -> Dataset? {
        verifiedLock.lock()
        defer { verifiedLock.unlock() }
        guard let found = verified[url.path], found.stamp == stamp, let store = found.store else { return nil }
        var dataset = found.head
        dataset.store = store
        return dataset
    }

    public static func fromJSON(_ value: JSON) throws -> Dataset {
        guard value["Imported"]?.string != nil else { throw DatasetError("The file holds no dataset.") }
        return try dataset(value, (value["Examples"]?.array ?? []).map(example))
    }

    static func example(_ row: JSON) throws -> Example {
        guard let entity = row["entity"]?.string, let messages = row["messages"]?.array else { throw DatasetError("A saved example is incomplete.") }
        return Example(entity: entity, messages: try messages.map {
            guard let role = $0["role"]?.string, let content = $0["content"]?.string else { throw DatasetError("A saved message is incomplete.") }
            return Message(role: role, content: content, weight: $0["weight"]?.int)
        }, origin: row["origin"]?.string)
    }

    static func dataset(_ value: JSON, _ examples: [Example]) throws -> Dataset {
        guard let imported = value["Imported"]?.string else { throw DatasetError("The file holds no dataset.") }
        var heldOut: [String]?
        if let raw = value["HeldOut"], !raw.isNull {
            guard let list = raw.array else { throw DatasetError("The saved held-out list is not a list.") }
            heldOut = try list.map { guard let entity = $0.string else { throw DatasetError("The saved held-out list does not match its conversations. Re-import the reviewed source.") }; return entity }
        }
        return Dataset(id: (value["Id"]?.string ?? "").lowercased(), name: value["Name"]?.string ?? "", imported: Store.parseTime(imported) ?? Date(),
                       importedText: imported, sourceHash: value["SourceHash"]?.string ?? "", examples: examples, contentHash: value["ContentHash"]?.string ?? "", heldOut: heldOut)
    }

    /// Reads a saved dataset one conversation at a time.
    static func read(_ file: URL) throws -> Dataset {
        var examples: [Example] = []
        let value = try JSONFile.read(file, list: "Examples", restart: { examples = [] }) { row in
            if examples.count >= maxExamples { throw DatasetError("Saved dataset content changed or is invalid. Re-import the reviewed source.") }
            if examples.count & 8191 == 8191 { try Capacity.guardMemory("Reading this dataset") }
            examples.append(try example(row))
        }
        guard value.pairs != nil else { throw DatasetError("The file holds no dataset.") }
        return try dataset(value, examples)
    }

    /// Every saved dataset; an unreadable file is left on disk and reported, never hiding the others.
    public static func load(root: URL = Store.root) -> (datasets: [Dataset], skipped: [SkippedDataset]) {
        // Two pages opening at once read each file once: the second finds what the first holds.
        loadLock.lock()
        defer { loadLock.unlock() }
        let dir = folder(root)
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return ([], []) }
        var datasets: [Dataset] = [], skipped: [SkippedDataset] = []
        for file in files.filter({ $0.pathExtension == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            do {
                let stamp = try stamp(file)
                if stamp.size > Int64(maxSavedBytes) { throw DatasetError("Saved dataset exceeds its 2 GiB size bound.") }
                if let held = known(file, stamp) { datasets.append(held); continue }
                try Capacity.require("This dataset", stamp.size * Capacity.loadFactor)
                let data = try read(file)
                try validate(data)
                remember(file, stamp, data)
                datasets.append(data)
            } catch {
                skipped.append(SkippedDataset(file: file.lastPathComponent, reason: "\(error)"))
            }
        }
        return (datasets, skipped)
    }

    /// Both sides of the split, worked out once and kept with the dataset.
    public static func split(_ dataset: Dataset) -> DatasetSplit { dataset.store.split(dataset.heldOut) }

    /// The held-out entities: the dataset's own list when it has one, otherwise the first ceil(20%) by entity hash.
    public static func heldOut(_ dataset: Dataset) -> Set<String> { split(dataset).held }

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

    /// The bytes of `bundleLines`, written as they are made. Returns their hash.
    static func writeBundle(_ dataset: Dataset, held: Set<String>, evaluation: Bool, to url: URL) throws -> String {
        let writer = try ByteWriter(url, hash: true)
        for example in dataset.examples where held.contains(example.entity) == evaluation {
            NetJSON.write(.object([("messages", example.messagesJSON)]), nil, into: &writer.out)
            writer.out.append(0x0A)
            try writer.flush()
        }
        try writer.finish()
        return SHA256.hex(digest: writer.hasher!.finish())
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
        let train = try writeBundle(dataset, held: held, evaluation: false, to: stage.appendingPathComponent("train.jsonl"))
        let evaluation = try writeBundle(dataset, held: held, evaluation: true, to: stage.appendingPathComponent("evaluation.jsonl"))
        try JSONFile.write([
            ("Version", .value(1)), ("Kind", .value("ai-gym-training-handoff")), ("Id", .value(.verbatim(dataset.id))), ("Name", .value(.string(dataset.name))),
            ("SourceHash", .value(.string(dataset.sourceHash))), ("CreatedUtc", .value(Store.timestamp())),
            ("SplitPolicy", .value(.string(dataset.heldOut == nil ? splitPolicy : ownSplitPolicy))),
            ("Examples", .list(count: dataset.examples.count, item: { i in
                let entity = dataset.examples[i].entity
                return .object([("EntityHash", .string(SHA256.hex(entity))), ("Split", held.contains(entity) ? "evaluation" : "train")])
            })),
            ("Files", .value(.object([("TrainSha256", .string(train)), ("EvaluationSha256", .string(evaluation))]))),
        ], to: stage.appendingPathComponent("manifest.json"))
        try fm.moveItem(at: stage, to: destination)
        return destination
    }

    public static func verifyBundle(_ folder: URL) throws -> JSON {
        guard let manifest = try Store.readJSON(folder.appendingPathComponent("manifest.json")),
              manifest["Kind"]?.string == "ai-gym-training-handoff", manifest["Version"]?.int == 1 else {
            throw DatasetError("This folder is not an AI Gym training bundle.")
        }
        for (name, key) in [("train.jsonl", "TrainSha256"), ("evaluation.jsonl", "EvaluationSha256")] {
            var hasher = SHA256.Hasher()
            try ByteLines.each(folder.appendingPathComponent(name).path, skipMark: true) { bytes, last in
                hasher.update(String(decoding: bytes, as: UTF8.self).utf8)
                if !last { hasher.update([0x0A]) }
                return true
            }
            if SHA256.hex(digest: hasher.finish()) != (manifest["Files"]?[key]?.string ?? "").uppercased() {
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
