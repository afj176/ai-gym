import AiGymCore
import Foundation

/// Enriching a dataset with a model, using a scripted stand-in for the model. Ports windows/tests/AiGym.DatasetChecks/EnrichChecks.cs,
/// plus the Enrich screen's state and one call through the streaming chat contract to the fake model server.
enum EnrichChecks {
    static func matches(_ pattern: String, _ text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern), let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)),
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    static func run(repo: URL, scratch: URL, check: (Bool, String) -> Void) throws {
        let root = scratch.appendingPathComponent("enrich")
        func row(_ entity: String, _ question: String, _ answer: String) -> Example {
            Example(entity: entity, messages: [Message(role: "system", content: "Be brief."), Message(role: "user", content: question), Message(role: "assistant", content: answer)])
        }
        let rows = (0..<40).map { row("topic-\($0 % 10)", "How do I reset device number \($0)?", "Hold the button on device \($0) for ten seconds.") }
        let data = Dataset(id: UUID().uuidString.lowercased(), name: "devices", imported: Date(), importedText: nil, sourceHash: SHA256.hex("source"),
                           examples: rows, contentHash: Datasets.contentHash(rows))
        let held = Datasets.heldOut(data)
        let options = EnrichOptions(perConversation: 3, conversations: 6)

        let seeds = Enrich.seeds(data, options)
        var other = options
        other.seed = "7"
        check(seeds.count == 6 && seeds.allSatisfy { !held.contains(rows[$0].entity) } && seeds == Enrich.seeds(data, options) && seeds != Enrich.seeds(data, other),
              "enrich: seeds come only from the training side and depend on the seed alone")

        // The stand-in model: three rewrites per message (one changes a fact, one barely differs), then grades by whether the device number survived.
        var calls = 0
        var seen: [String] = []
        let model: AskModel = { messages, _, _ in
            calls += 1
            let user = messages[messages.count - 1].content
            if messages[0].content.hasPrefix("You write alternative") {
                seen.append(messages[0].content)
                let number = matches("number (\\d+)", user) ?? ""
                return "1. my device \(number) is stuck, what is the way to restart it\n- \"Resetting gadget 999, how?\"\nHow do I reset device number \(number)??\n4. an extra line that was not asked for"
            }
            return user.contains("999") ? "```json\n{\"score\":2,\"reason\":\"The device number changed.\"}\n```" : "{\"score\": 5, \"reason\": \"Same device and request.\"}"
        }
        let items = try Enrich.rewrite(data, seeds: seeds, options: options, ask: model)
        let keptFive = items.filter { $0.status == "Kept" && $0.keep && $0.score == 5 }.count
        let lowScore = items.filter { $0.status == "Low score" && !$0.keep && $0.reason == "The device number changed." }.count
        let nearCopy = items.filter { $0.status == "Near-copy" }.count
        check(items.count == 18 && keptFive == 6 && lowScore == 6 && nearCopy == 6,
              "enrich: each seed gets three rewrites: one kept, one scored low for changing a fact, one filtered as a near-copy")
        check(calls == 6 + 12 && seen.allSatisfy { $0.contains("exactly 3 rewrites") && $0.contains(Enrich.defaultInstructions) }
              && items.allSatisfy { !$0.rewrite.hasPrefix("1.") && !$0.rewrite.hasPrefix("-") && !$0.rewrite.contains("\"") },
              "enrich: numbering, bullets and quotes are stripped, extra lines are ignored, and near-copies are not sent for grading")
        check(Enrich.lines("```json\n[\"one\", \"two\"]\n```") == ["one", "two"] && abs(Enrich.similarity("Reset the device now", "reset THE device, now!") - 1) < 1e-9
              && Enrich.lines("1) first\n• second\n“third”") == ["first", "second", "third"], "enrich: a JSON list answer is accepted, and similarity ignores case and punctuation")
        check(items.first { $0.status == "Near-copy" }?.reason == "100% the same words as the original.", "enrich: a near-copy says how much of it is the same")

        // A model that rewrites the reply, or writes a heading, instead of the person's message.
        let confused: AskModel = { messages, _, _ in
            messages[0].content.hasPrefix("You write alternative") ? "The reply should still be:\nHold the button on device 1 for ten seconds now.\nhow can I reset device 1" : "{\"score\":5}"
        }
        let mixed = try Enrich.rewrite(data, seeds: [1], options: options, ask: confused)
        check(mixed.count == 3 && mixed.prefix(2).allSatisfy { $0.status == "Not usable" } && mixed[2].keep, "enrich: a heading or a copy of the reply is not kept; a real rewrite is")
        check(seen.allSatisfy { $0.contains("Background only") && $0.contains("Hold the button") }, "enrich: the reply is given to the model as background in the system message")
        var ungradedOptions = options
        ungradedOptions.grade = false
        let ungraded = try Enrich.rewrite(data, seeds: Array(seeds.prefix(1)), options: ungradedOptions, ask: model)
        check(ungraded.filter(\.keep).count == 2, "enrich: with grading off, everything that is not a near-copy is kept")
        let again = try Enrich.rewrite(data, seeds: Array(seeds.prefix(1)), options: options, ask: model, alreadyWritten: items.filter(\.keep).map(\.rewrite))
        check(again.filter(\.keep).isEmpty, "enrich: a rewrite that repeats one from an earlier batch is filtered")
        let unreadable = try Enrich.rewrite(data, seeds: [seeds[0]], options: options, ask: { m, _, _ in m[0].content.hasPrefix("You write") ? "[\"my gadget \(seeds[0]) will not reboot\"]" : "Looks fine to me." })
        check(unreadable.count == 1 && unreadable[0].status == "No score" && !unreadable[0].keep, "enrich: a grade that cannot be read filters the rewrite")

        let enriched = try Enrich.build(data, items: items, name: "devices + rewrites")
        let added = enriched.examples.dropFirst(rows.count)
        check(enriched.examples.count == 46 && Array(enriched.examples.prefix(40)) == rows
              && added.allSatisfy { $0.origin == "generated" && !held.contains($0.entity) && $0.messages[0].content == "Be brief." && $0.messages[2].content.hasPrefix("Hold the button") },
              "enrich: kept rewrites are added as generated rows that keep their seed's entity, system prompt and reply")
        check(Datasets.heldOut(enriched) == held && enriched.examples.filter { held.contains($0.entity) } == rows.filter { held.contains($0.entity) },
              "enrich: the held-out side is exactly what it was before")
        try Enrich.save(root: root, original: data, enriched: enriched, options: options, model: "test-model", items: items)
        let record = try Store.readJSON(Datasets.folder(root).appendingPathComponent("\(enriched.id).source"))
        let loaded = Datasets.load(root: root).datasets
        check(loaded.count == 1 && loaded[0].examples.filter { $0.origin == "generated" }.count == 6 && record?["Kind"]?.string == "ai-gym-dataset-enrichment"
              && record?["Model"]?.string == "test-model" && record?["Kept"]?.int == 6 && record?["Filtered"]?["Low score"]?.int == 6 && record?["Filtered"]?["Near-copy"]?.int == 6
              && record?["From"]?["Id"]?.string == data.id && record?["Recipe"]?.string == "rewrite-opening-user-message" && record?["Instructions"]?.string == Enrich.defaultInstructions,
              "enrich: the enriched dataset loads, and its record names the model and what was filtered")
        check(record?.pairs?.map(\.0) == ["Version", "Kind", "DatasetId", "From", "Recipe", "Model", "Instructions", "PerConversation", "Seed", "Grade", "Written", "Kept", "Filtered"],
              "enrich: the record has the contract's fields in order")
        check(Enrich.seeds(enriched, EnrichOptions(conversations: 5000)).allSatisfy { enriched.examples[$0].origin != "generated" }, "enrich: generated rows are never used as seeds for more rewrites")
        let none = items.map { item -> EnrichItem in var copy = item; copy.keep = false; return copy }
        WorkflowChecks.rejects(check, "enrich: a result with no kept rewrites is refused") { _ = try Enrich.build(data, items: none, name: "empty") }
        WorkflowChecks.rejects(check, "enrich: a name with a slash is refused") { _ = try Enrich.build(data, items: items, name: "a/b") }

        // The screen.
        let writer = Connection(name: "Writer", endpoint: "http://127.0.0.1:18311/", model: "fake-chat")
        var screen = EnrichSession()
        screen.open(data, connections: [writer])
        check(screen.name == "devices + rewrites" && screen.model == writer.id && screen.conversations == screen.training && screen.training == Enrich.seeds(data, EnrichOptions(conversations: 5000)).count
              && screen.saveReason == "Run a trial first." && screen.canTrial && !screen.canRunRest && !screen.canSave,
              "enrich screen: opening a dataset chooses the first chat model and every training conversation, up to 500")
        screen.perConversation = 3
        check(screen.plan == "\(screen.training) training conversations × 3 = up to \(screen.training * 3) new, in about \(screen.training * 4) model calls. Nothing leaves this computer.",
              "enrich screen: the plan says how many rewrites and model calls to expect")
        calls = 0
        let trial = screen.trial(ask: model)!
        check(screen.running && !screen.canTrial && screen.trial(ask: model) == nil && screen.status == "Rewriting 20 conversations…", "enrich screen: a trial rewrites 20 and runs one at a time")
        var reported: [Int] = []
        let batch = trial.perform { done, _ in reported.append(done) }
        screen.progressed(trial, reported.last ?? 0)
        check(screen.finish(trial, batch) == nil && screen.items.count == 60 && reported == Array(1...20) && screen.canRunRest && screen.settingsLocked
              && screen.status == "\(screen.training - 20) conversations left. Run the rest, or save what you have." && screen.summary == "Keeping 20 of 60 · 20 low score · 20 near-copy",
              "enrich screen: the trial's rewrites are reviewed with a summary of what the filters decided")
        check(screen.plan.hasSuffix(" Start over to change these settings.") && screen.shown.count == 60, "enrich screen: settings lock once rewrites exist")
        screen.filter = 2
        let firstFiltered = screen.shown[0].index
        screen.setKeep(firstFiltered, true)
        screen.filter = 1
        check(screen.kept == 21 && screen.shown.count == 21 && screen.saveReason == "21 new conversations will be added to 40.", "enrich screen: a filtered rewrite can be kept by hand")
        // Stop partway through the rest: what was written is kept.
        var asked = 0
        let rest = screen.rest(ask: { messages, tokens, cancel in
            asked += 1
            if asked == 2 { trialStop(cancel) }
            return try model(messages, tokens, cancel)
        })!
        let partial = rest.perform()
        screen.finish(rest, partial)
        check(partial.finished == 1 && screen.items.count == 63 && screen.status == "Stopped after 1. What was written is kept." && screen.canRunRest,
              "enrich screen: stopping keeps everything written before it")
        let failing = screen.rest(ask: { _, _, _ in throw DatasetError("The server went away.") })!
        check(screen.finish(failing, failing.perform()) == "The server went away." && screen.items.count == 63, "enrich screen: a failed model call is reported and nothing is lost")
        screen.name = "devices · enriched"
        let saved = screen.save(root: root)
        check(saved?.examples.count == 40 + 22 && saved?.name == "devices · enriched" && screen.dataset == nil && Datasets.load(root: root).datasets.count == 2,
              "enrich screen: saving adds the kept rewrites as a new dataset and closes the screen")

        // One call through the streaming chat contract to the fake model server, and a refusal when another model answers.
        let server = try WorkflowChecks.fakeServer(repo, port: 18311, model: "fake-chat")
        defer { server.terminate() }
        let answer = try Enrich.asker(writer, key: "")([Message(role: "user", content: "Question 4")], 64, nil)
        check(answer == "Answer 4", "enrich: the writer model is asked through the streaming chat contract")
        var wrong = writer
        wrong.model = "another-model"
        WorkflowChecks.rejects(check, "enrich: an answer from a different model than the one chosen is refused") {
            _ = try Enrich.asker(wrong, key: "")([Message(role: "user", content: "Question 4")], 64, nil)
        }
    }

    static func trialStop(_ cancel: Cancellation?) { cancel?.cancel() }
}
