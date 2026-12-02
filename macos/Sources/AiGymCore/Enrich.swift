import Foundation

// Enrich a dataset with a local model: rewrite the user's opening message of training conversations in new words, keep the
// replies as they are, filter what comes back, and save the result as a new dataset. Mirrors windows/src/AiGym/DatasetEnrich.cs
// (shared/CONTRACTS.md, "Enriching a dataset with a model"). Held-out conversations are never used as seeds, and every new row
// keeps its seed's entity, so the split stays clean.

/// Sends chat messages to the chosen local model and returns its answer text.
public typealias AskModel = (_ messages: [Message], _ maxTokens: Int, _ cancel: Cancellation?) throws -> String

public struct EnrichOptions: Equatable, Sendable {
    public var instructions: String
    public var perConversation: Int
    public var conversations: Int
    public var seed: String
    public var grade: Bool
    public init(instructions: String = "", perConversation: Int = 2, conversations: Int = 500, seed: String = "42", grade: Bool = true) {
        self.instructions = instructions; self.perConversation = perConversation; self.conversations = conversations; self.seed = seed; self.grade = grade
    }
}

/// One rewrite the model wrote, with what the filters decided. `keep` can be changed by the reviewer.
public struct EnrichItem: Equatable, Sendable {
    /// Index of the conversation in the original dataset that this rewrites.
    public let source: Int
    public let original: String
    public let rewrite: String
    /// "Kept", "Near-copy", "Low score", "No score" or "Not usable".
    public let status: String
    public let reason: String
    public let score: Int?
    public var keep: Bool
    public init(source: Int, original: String, rewrite: String, status: String, reason: String = "", score: Int? = nil, keep: Bool? = nil) {
        self.source = source; self.original = original; self.rewrite = rewrite; self.status = status; self.reason = reason; self.score = score
        self.keep = keep ?? (status == "Kept")
    }
}

public enum Enrich {
    public static let maxPerConversation = 5, maxConversations = 5000, trialSize = 20
    public static let defaultInstructions = "Rewrite the message the way a different person might say it. Vary length, tone and wording. Keep every fact the same (names, products, amounts, error messages). Do not add details the reply does not cover."
    public static let recipe = "rewrite-opening-user-message"

    static func regex(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression {
        // The patterns are constants; a mistake in one is a programming error.
        try! NSRegularExpression(pattern: pattern, options: options)
    }
    static func range(_ text: String) -> NSRange { NSRange(location: 0, length: text.utf16.count) }
    static func replace(_ text: String, _ pattern: NSRegularExpression, with template: String = "") -> String {
        pattern.stringByReplacingMatches(in: text, range: range(text), withTemplate: template)
    }
    static func group(_ text: String, _ pattern: NSRegularExpression, _ index: Int = 1) -> String? {
        guard let match = pattern.firstMatch(in: text, range: range(text)), let r = Range(match.range(at: index), in: text) else { return nil }
        return String(text[r])
    }

    /// Lower-cased, with every run of characters that are not letters or decimal digits turned into one space, trimmed.
    static func normal(_ text: String) -> String {
        var out = String.UnicodeScalarView(), gap = false
        for scalar in text.lowercased().unicodeScalars {
            let category = scalar.properties.generalCategory
            let word: Bool
            switch category {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber: word = true
            default: word = false
            }
            if word {
                if gap && !out.isEmpty { out.append(" ") }
                gap = false
                out.append(scalar)
            } else { gap = true }
        }
        return String(out)
    }

    static func words(_ text: String) -> Set<String> { Set(normal(text).split(separator: " ").map(String.init)) }

    /// Share of words two texts have in common, from 0 to 1, ignoring case and punctuation.
    public static func similarity(_ a: String, _ b: String) -> Double {
        let x = words(a), y = words(b)
        if x.isEmpty || y.isEmpty { return x.count == y.count ? 1 : 0 }
        let shared = x.intersection(y).count
        return Double(shared) / Double(x.count + y.count - shared)
    }

    static func userTurn(_ example: Example) -> Int? { example.messages.firstIndex { $0.role == "user" } }

    /// The conversations to rewrite, as indexes into the dataset: training side only, never generated rows,
    /// ordered by a hash of the seed so the same choice is made every time.
    public static func seeds(_ data: Dataset, _ options: EnrichOptions) -> [Int] {
        let chosen = Datasets.split(data).training.map(Int.init).filter { data.examples[$0].origin != "generated" && userTurn(data.examples[$0]) != nil }
        let keyed = chosen.map { ($0, Digest(text: options.seed + "\n" + SHA256.hex(NetJSON.write(data.examples[$0].messagesJSON)))) }
        // OrderBy is stable; equal keys keep dataset order.
        let ordered = stableSorted(keyed) { $0.1 < $1.1 }.map { $0.0 }
        return Array(ordered.prefix(max(1, min(options.conversations, maxConversations))))
    }

    static let fence = regex("^```[a-zA-Z]*\\s*|\\s*```$")
    static let marker = regex("^(?:[-*•]\\s+|\\d{1,2}[.):]\\s+)")

    /// The lines of a model's answer as separate rewrites: a JSON list of strings, or one per line without bullets or numbers.
    public static func lines(_ answer: String) -> [String] {
        let text = Store.trim(replace(Store.trim(answer), fence))
        if text.hasPrefix("["), let list = (try? JSONParser.parse(text))?.array {
            return list.compactMap { $0.string.map(Store.trim) }.filter { !$0.isEmpty }
        }
        let quotes: Set<Character> = ["\"", "\u{201C}", "\u{201D}"]
        return text.components(separatedBy: "\n").map { line -> String in
            var cut = Store.trim(replace(Store.trim(line), marker))
            while let first = cut.first, quotes.contains(first) { cut.removeFirst() }
            while let last = cut.last, quotes.contains(last) { cut.removeLast() }
            return Store.trim(cut)
        }.filter { !$0.isEmpty }
    }

    static let heading = regex("^(the )?(reply|response|answer|rewrite)s?\\b.*:\\s*$", [.caseInsensitive])
    static let scoreField = regex("\"score\"\\s*:\\s*\"?([1-5])")
    static let scoreAlone = regex("^([1-5])\\b")
    static let reasonField = regex("\"reason\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"")

    static func instructionsText(_ options: EnrichOptions) -> String {
        Store.isBlank(options.instructions) ? defaultInstructions : Store.trim(options.instructions)
    }

    /// Asks the model for rewrites of each seed's opening user message, then filters them: unusable text, a copy of the reply or a
    /// heading, near-copies (of the original, of any message already in the dataset, or of another rewrite), and, when grading is
    /// on, anything the model itself scores below 4 of 5 for keeping the same meaning and facts.
    public static func rewrite(_ data: Dataset, seeds: [Int], options: EnrichOptions, ask: AskModel, progress: ((Int, Int) -> Void)? = nil,
                               cancel: Cancellation? = nil, alreadyWritten: [String] = []) throws -> [EnrichItem] {
        let per = max(1, min(options.perConversation, maxPerConversation))
        let instructions = instructionsText(options)
        var known = Set(data.examples.compactMap { e in userTurn(e).map { normal(e.messages[$0].content) } })
        for text in alreadyWritten { known.insert(normal(text)) }
        var items: [EnrichItem] = []
        for (done, seed) in seeds.enumerated() {
            if cancel?.isCancelled == true { throw CancellationError() }
            progress?(done, seeds.count)
            let example = data.examples[seed]
            guard let turn = userTurn(example) else { continue }
            let original = example.messages[turn].content
            let reply = example.messages[(turn + 1)...].first { $0.role == "assistant" }?.content ?? ""
            // The reply goes in the system message as background only. Placed next to the message, models tend to rewrite or quote it instead.
            let system = "You write alternative versions of a person's message for a training dataset. \(instructions) "
                + "Rewrite only the person's message, never the reply, and do not answer it. Reply with exactly \(per) rewrite\(per == 1 ? "" : "s") as a JSON array of strings, and nothing else."
                + (reply.isEmpty ? "" : "\n\nBackground only, do not rewrite or quote it: this message was answered with:\n\(reply)")
            let answer = try ask([Message(role: "system", content: system), Message(role: "user", content: original)],
                                 max(128, min(2048, per * (original.utf16.count / 2 + 96))), cancel)
            for rewrite in lines(answer).prefix(per) {
                func item(_ status: String, _ reason: String = "", _ score: Int? = nil) -> EnrichItem {
                    EnrichItem(source: seed, original: original, rewrite: rewrite, status: status, reason: reason, score: score)
                }
                let normalized = normal(rewrite)
                if normalized.isEmpty || rewrite.utf16.count > 32000 { items.append(item("Not usable", "The model returned no usable text.")); continue }
                if !reply.isEmpty && (similarity(reply, rewrite) >= 0.6 || heading.firstMatch(in: rewrite, range: range(rewrite)) != nil) {
                    items.append(item("Not usable", "The model copied the reply or wrote a heading instead of a rewrite.")); continue
                }
                let same = similarity(original, rewrite)
                if same >= 0.9 { items.append(item("Near-copy", "\(Int((same * 100).rounded()))% the same words as the original.")); continue }
                if !known.insert(normalized).inserted { items.append(item("Near-copy", "The same as a message already in the dataset or another rewrite.")); continue }
                if !options.grade { items.append(item("Kept")); continue }
                // Only the two messages are compared. A reply that answers the original badly would otherwise sink every rewrite of it.
                let verdict = try ask([
                    Message(role: "system", content: "You compare a rewritten message with the original for a training dataset. Score it from 1 to 5. "
                        + "5: the same request and every fact (names, numbers, products, problems), in different words. "
                        + "4: the same request and facts, with only tone, filler or wording changed. "
                        + "3: adds or leaves out a minor detail. 2: changes or invents a fact. 1: asks for something different. "
                        + "Different wording, length, tone or typos are expected and never lower the score. Reply with only JSON: {\"score\": 1-5, \"reason\": \"one short sentence in your own words\"}."),
                    Message(role: "user", content: "Original:\n\(original)\n\nRewrite:\n\(rewrite)"),
                ], 160, cancel)
                let digit = group(verdict, scoreField) ?? group(Store.trim(verdict), scoreAlone)
                let reason = group(verdict, reasonField).map { raw in (try? JSONParser.parse("\"" + raw + "\""))?.string ?? raw } ?? ""
                guard let digit, let score = Int(digit) else { known.remove(normalized); items.append(item("No score", "The model's check could not be read.")); continue }
                if score < 4 { known.remove(normalized) }
                items.append(item(score >= 4 ? "Kept" : "Low score", reason, score))
            }
        }
        progress?(seeds.count, seeds.count)
        return items
    }

    /// The original conversations followed by one new conversation per kept rewrite, marked as generated.
    public static func build(_ data: Dataset, items: [EnrichItem], name: String) throws -> Dataset {
        let added = items.filter(\.keep).compactMap { item -> Example? in
            let source = data.examples[item.source]
            guard let turn = userTurn(source) else { return nil }
            let messages = source.messages.enumerated().map { i, m in i == turn ? Message(role: m.role, content: Store.trim(item.rewrite), weight: m.weight) : m }
            return Example(entity: source.entity, messages: messages, origin: "generated")
        }
        if added.isEmpty { throw DatasetError("No rewrites are marked to keep.") }
        let rows = data.examples + added
        if rows.count > Datasets.maxExamples { throw DatasetError("The result would hold more than 1,000,000 conversations. Keep fewer rewrites.") }
        let name = Store.trim(name)
        if name.utf16.isEmpty || name.utf16.count > 120 || DatasetSources.invalidName(name) {
            throw DatasetError("Give the dataset a name of up to 120 characters without \\ / : * ? \" < > |.")
        }
        return Dataset(id: UUID().uuidString.lowercased(), name: name, imported: Date(), importedText: nil,
                       sourceHash: SHA256.hex(data.sourceHash + "\n" + SHA256.hex(NetJSON.write(.array(added.map(\.json))))),
                       examples: rows, contentHash: Datasets.contentHash(rows), heldOut: data.heldOut)
    }

    /// Saves the enriched dataset beside a record of which model wrote its new rows, and how.
    public static func save(root: URL = Store.root, original: Dataset, enriched: Dataset, options: EnrichOptions, model: String, items: [EnrichItem]) throws {
        try Datasets.save(enriched, root: root)
        var filtered: [(String, JSON)] = []
        for item in items where item.status != "Kept" {
            if let i = filtered.firstIndex(where: { $0.0 == item.status }) { filtered[i].1 = .int((filtered[i].1.int ?? 0) + 1) } else { filtered.append((item.status, 1)) }
        }
        try Store.writeJSON(.object([
            ("Version", 1), ("Kind", "ai-gym-dataset-enrichment"), ("DatasetId", .verbatim(enriched.id)),
            ("From", .object([("Id", .verbatim(original.id)), ("Name", .string(original.name)), ("ContentHash", .string(original.contentHash))])),
            ("Recipe", .string(recipe)), ("Model", .string(model)), ("Instructions", .string(instructionsText(options))),
            ("PerConversation", .int(options.perConversation)), ("Seed", .string(options.seed)), ("Grade", .bool(options.grade)),
            ("Written", .int(items.count)), ("Kept", .int(items.filter(\.keep).count)), ("Filtered", .object(filtered)),
        ]), to: Datasets.folder(root).appendingPathComponent("\(enriched.id).source"))
    }

    /// Asks a saved chat connection through the streaming chat contract, fitting the output to what the server can count, and
    /// refusing an answer from a different model than the one chosen.
    public static func asker(_ connection: Connection, key: String? = nil) -> AskModel {
        return { messages, maxTokens, cancel in
            let key = key ?? Keys.shared.get(connection.id)
            var text = ""
            let limit = try Connections.fitOutput(connection, key: key, messages, wanted: maxTokens)
            let answer = try Connections.streamChat(connection, key: key, messages, maxTokens: limit, cancelled: cancel) { text += $0 }
            if let observed = answer.observedModel, observed != connection.model { throw DatasetError("The answer came from a different model than the one selected.") }
            return text
        }
    }
}

extension Connections {
    /// AiModelChoices.For(Chat): saved connections that can chat, or have not shown that they cannot.
    public static func chatChoices(_ items: [Connection]) -> [Connection] {
        items.filter { c in
            let last = c.lastCheck(.chat)?["State"]?.string
            if let managed = c.managedCapability, managed != Capability.chat.rawValue { return false }
            if last == "Unavailable" { return false }
            let otherPassed = c.checks.contains { $0["State"]?.string == "Passed" && ![0, 1].contains($0["Capability"]?.int ?? 0) }
            return last == "Passed" || c.managedCapability == Capability.chat.rawValue || !otherPassed
        }
    }
}

// MARK: - The Enrich screen

/// The state behind the Enrich screen (MainWindow.GymEnrich.cs): settings, the trial and the rest, the review, and the save.
/// Model calls are handed out as a job: run `perform()` off the main thread, then hand the result back with `finish`.
public struct EnrichSession {
    public struct Job: @unchecked Sendable {
        public let run: Int
        public let cancellation: Cancellation
        let data: Dataset
        let batch: [Int]
        let options: EnrichOptions
        let earlier: [String]
        let ask: AskModel

        /// Rewrites one conversation at a time, so a stop or a failure keeps everything written before it.
        /// `progress` gets the conversations done so far and the batch size.
        public func perform(progress: @escaping (Int, Int) -> Void = { _, _ in }) -> Batch {
            var items: [EnrichItem] = [], finished = 0
            var earlier = self.earlier
            do {
                for seed in batch {
                    if cancellation.isCancelled { break }
                    let written = try Enrich.rewrite(data, seeds: [seed], options: options, ask: ask, cancel: cancellation, alreadyWritten: earlier)
                    items += written
                    earlier += written.filter(\.keep).map(\.rewrite)
                    finished += 1
                    progress(finished, batch.count)
                }
            } catch {
                return Batch(items: items, finished: finished, error: cancellation.isCancelled ? nil : AddDatasetSession.describe(error))
            }
            return Batch(items: items, finished: finished, error: nil)
        }
    }

    public struct Batch: Sendable {
        public let items: [EnrichItem]
        public let finished: Int
        public let error: String?
    }

    public static let filters = ["Show all", "Kept", "Filtered"]
    public static let shownLimit = 200
    public static let heldOutNote = "Held-out stays clean. Only training conversations are rewritten, and each new row keeps its conversation's entity, so nothing the model writes can reach the side you test on. Check the writer model's licence too: some limit training other models on their output."
    public static let saveNote = "The original dataset is not changed. New rows are marked as generated, and the dataset opens in Step 2 for the usual review."

    public private(set) var dataset: Dataset?
    public private(set) var models: [Connection] = []
    /// The chosen writer model's connection ID.
    public var model = ""
    public var instructions = Enrich.defaultInstructions
    public var perConversation = 2
    public var conversations = 500
    public var grade = true
    public var name = ""
    public var filter = 0
    public private(set) var items: [EnrichItem] = []
    public private(set) var seeds: [Int] = []
    public private(set) var next = 0
    public private(set) var running = false
    public private(set) var done = 0
    public private(set) var batchSize = 0
    public private(set) var status = ""
    public private(set) var saveError: String?
    /// The most conversations that can be chosen: every training conversation.
    public private(set) var training = 1
    var run = 0
    var current: Cancellation?
    /// The conversations that can be rewritten, in order. Worked out once; a smaller choice is its start.
    private var order: [Int] = []
    private var saveRun = 0
    public var saving: Bool { saveRun != 0 }

    public init() {}

    /// `seeds` for every conversation, which is slow on a large dataset.
    public static func order(_ data: Dataset) -> [Int] { Enrich.seeds(data, EnrichOptions(conversations: Enrich.maxConversations)) }

    /// Opens the screen on a dataset with the saved connections that can chat. `order` can be worked out beforehand.
    public mutating func open(_ data: Dataset, connections: [Connection], order ready: [Int]? = nil) {
        stop()
        self = EnrichSession()
        dataset = data
        name = data.name + " + rewrites"
        models = Connections.chatChoices(connections)
        model = models.first?.id ?? ""
        order = ready ?? Self.order(data)
        training = max(1, order.count)
        conversations = min(500, training)
    }

    public var connection: Connection? { models.first { $0.id == model } }
    public var options: EnrichOptions {
        EnrichOptions(instructions: instructions, perConversation: max(1, min(perConversation, Enrich.maxPerConversation)),
                      conversations: max(1, min(conversations, Enrich.maxConversations)), seed: "42", grade: grade)
    }

    public var modelNote: String {
        models.isEmpty ? "No chat model is connected. Start a model or add a connection under Models & connections, then come back."
            : "A chat model you run on this computer. Stronger models write better rewrites."
    }

    /// Settings can change only before the first trial.
    public var settingsLocked: Bool { running || !items.isEmpty }
    public var canTrial: Bool { dataset != nil && connection != nil && !running && items.isEmpty }
    public var canRunRest: Bool { dataset != nil && connection != nil && !running && !items.isEmpty && next < seeds.count }
    public var kept: Int { items.filter(\.keep).count }
    public var canSave: Bool { !running && !saving && kept > 0 }

    public var plan: String {
        guard dataset != nil, !running else { return "" }
        let o = options
        let planned = min(order.count, o.conversations)
        return "\(AddDatasetSession.n(planned)) training conversation\(planned == 1 ? "" : "s") × \(o.perConversation) = up to \(AddDatasetSession.n(planned * o.perConversation)) new, "
            + "in about \(AddDatasetSession.n(planned * (o.grade ? 1 + o.perConversation : 1))) model calls. Nothing leaves this computer."
            + (items.isEmpty ? "" : " Start over to change these settings.")
    }

    public var saveReason: String {
        if let saveError { return saveError }
        if running { return "" }
        if saving { return "Saving…" }
        if items.isEmpty { return "Run a trial first." }
        if kept == 0 { return "No rewrites are marked to keep." }
        return "\(AddDatasetSession.n(kept)) new conversation\(kept == 1 ? "" : "s") will be added to \(AddDatasetSession.n(dataset?.examples.count ?? 0))."
    }

    public var summary: String {
        var text = "Keeping \(AddDatasetSession.n(kept)) of \(AddDatasetSession.n(items.count))"
        var groups: [(String, Int)] = []
        for item in items where item.status != "Kept" {
            if let i = groups.firstIndex(where: { $0.0 == item.status }) { groups[i].1 += 1 } else { groups.append((item.status, 1)) }
        }
        for (status, count) in groups { text += " · \(AddDatasetSession.n(count)) \(status.lowercased())" }
        return text
    }

    /// The items the filter shows, with their index in `items`, at most the first 200; the counts in `summary` cover everything.
    public var shown: [(index: Int, item: EnrichItem)] {
        Array(items.enumerated().filter { filter == 1 ? $0.element.keep : filter == 2 ? !$0.element.keep : true }.prefix(Self.shownLimit).map { ($0.offset, $0.element) })
    }

    public var listNote: String {
        let count = items.filter { filter == 1 ? $0.keep : filter == 2 ? !$0.keep : true }.count
        return count > Self.shownLimit ? "Showing the first \(Self.shownLimit) of \(AddDatasetSession.n(count))." : ""
    }

    public var progress: Double { batchSize == 0 ? 0 : Double(done) / Double(batchSize) }

    /// "Try 20 first" (the first call) or "Run the rest". `ask` defaults to the chosen connection.
    public mutating func start(_ howMany: Int, ask: AskModel? = nil) -> Job? {
        guard let data = dataset, let connection, !running else { return nil }
        if items.isEmpty { seeds = Array(order.prefix(options.conversations)); next = 0 }
        let batch = Array(seeds.dropFirst(next).prefix(howMany))
        if batch.isEmpty { return nil }
        run = RunNumber.next()
        let cancellation = Cancellation()
        current = cancellation
        running = true
        done = 0
        batchSize = batch.count
        saveError = nil
        status = "Rewriting \(AddDatasetSession.n(batch.count)) conversation\(batch.count == 1 ? "" : "s")…"
        return Job(run: run, cancellation: cancellation, data: data, batch: batch, options: options, earlier: items.filter(\.keep).map(\.rewrite),
                   ask: ask ?? Enrich.asker(connection))
    }

    public mutating func trial(ask: AskModel? = nil) -> Job? { start(Enrich.trialSize, ask: ask) }
    public mutating func rest(ask: AskModel? = nil) -> Job? { start(Int.max, ask: ask) }

    public mutating func progressed(_ job: Job, _ finished: Int) {
        guard job.run == run, running else { return }
        done = finished
        status = "\(AddDatasetSession.n(finished)) of \(AddDatasetSession.n(batchSize)) conversations rewritten"
    }

    /// Takes in what a job wrote. Returns the error to show, if the model call failed.
    @discardableResult
    public mutating func finish(_ job: Job, _ batch: Batch) -> String? {
        guard job.run == run else { return nil }
        running = false
        current = nil
        items += batch.items
        next += batch.finished
        done = batch.finished
        status = batch.finished == job.batch.count
            ? (next >= seeds.count ? "All chosen conversations are rewritten." : "\(AddDatasetSession.n(seeds.count - next)) conversations left. Run the rest, or save what you have.")
            : "Stopped after \(AddDatasetSession.n(batch.finished)). What was written is kept."
        return batch.error
    }

    public mutating func stop() { current?.cancel() }

    public mutating func setKeep(_ index: Int, _ keep: Bool) {
        guard items.indices.contains(index) else { return }
        items[index].keep = keep
        saveError = nil
    }

    /// Clears the rewrites so the settings can change; the dataset stays open.
    public mutating func startOver() {
        guard !running else { return }
        items = []; seeds = []; next = 0; status = ""; saveError = nil; done = 0; batchSize = 0
    }

    public struct SaveJob: Sendable {
        public let run: Int
        let root: URL, data: Dataset, items: [EnrichItem], name: String, options: EnrichOptions, model: String
        public func perform() -> Result<Dataset, Error> {
            Result { () throws -> Dataset in
                let enriched = try Enrich.build(data, items: items, name: name)
                try Enrich.save(root: root, original: data, enriched: enriched, options: options, model: model, items: items)
                _ = Datasets.split(enriched)
                return enriched
            }
        }
    }

    /// Hands out the save of the original rows and the kept rewrites as a new dataset.
    public mutating func startSave(root: URL = Store.root) -> SaveJob? {
        guard let data = dataset, let connection, canSave else { return nil }
        saveError = nil
        saveRun = RunNumber.next()
        return SaveJob(run: saveRun, root: root, data: data, items: items, name: name, options: options, model: connection.model)
    }

    /// The saved dataset. A failure is kept as the reason shown beside Save.
    public mutating func finish(_ job: SaveJob, _ result: Result<Dataset, Error>) -> Dataset? {
        let current = job.run == saveRun
        if current { saveRun = 0 }
        switch result {
        case let .success(dataset):
            if current { self = EnrichSession() }
            return dataset
        case let .failure(error):
            if current { saveError = AddDatasetSession.describe(error) }
            return nil
        }
    }

    /// Saves in one step, for work that is already off the main thread.
    public mutating func save(root: URL = Store.root) -> Dataset? {
        guard let job = startSave(root: root) else { return nil }
        return finish(job, job.perform())
    }
}
