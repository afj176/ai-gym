import AiGymCore
import Foundation

/// The "Add a dataset from your own files" screens: everything they show and do, run without SwiftUI.
/// The Windows screens (MainWindow.GymAddDataset.cs) are the reference for each text and rule.
enum AddDatasetChecks {
    static func run(repo: URL, scratch base: URL, check: (Bool, String) -> Void) throws {
        let scratch = base.appendingPathComponent("add-dataset")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let sources = repo.appendingPathComponent("shared/fixtures/sources")
        func fixture(_ name: String) throws -> (url: URL, expected: JSON) {
            let folder = sources.appendingPathComponent(name)
            let expected = try Store.readJSON(folder.appendingPathComponent("expected.json")) ?? .null
            return (folder.appendingPathComponent(expected["file"]?.string ?? ""), expected)
        }
        func run(_ session: inout AddDatasetSession, _ job: AddDatasetSession.ConvertJob?) { if let job { session.finish(job, job.perform()) } }
        func run(_ session: inout AddDatasetSession, _ job: AddDatasetSession.CheckJob?) { if let job { session.finish(job, job.perform()) } }

        // Formatting as .NET formats it.
        check(AddDatasetSession.n(1_234_567) == "1,234,567" && AddDatasetSession.n(12) == "12", "add: counts use thousands separators")
        check(AddDatasetSession.fileSize(512) == "512 bytes" && AddDatasetSession.fileSize(2048) == "2 KB" && AddDatasetSession.fileSize(1536) == "1.5 KB"
              && AddDatasetSession.fileSize(5 * 1_048_576 + 104_858) == "5.1 MB", "add: file sizes read as Windows shows them")

        // Which files import directly and which open the mapping step.
        let gymFile = repo.appendingPathComponent("shared/fixtures/datasets/basic/input.jsonl")
        let turns = try fixture("turns-csv"), pairs = try fixture("pairs-jsonl"), latin = try fixture("latin-semicolon")
        check(AddDatasetSession.directImport([gymFile], adding: false) != nil, "add: an AI Gym JSONL file imports directly")
        check(AddDatasetSession.directImport([gymFile], adding: true) == nil, "add: while adding, an AI Gym JSONL file joins the mapping step")
        check(AddDatasetSession.directImport([pairs.url], adding: false) == nil, "add: other JSONL opens the mapping step")
        check(AddDatasetSession.directImport([turns.url], adding: false) == nil && AddDatasetSession.directImport([gymFile, pairs.url], adding: false) == nil,
              "add: CSV files and several files open the mapping step")

        // Step 1: files.
        var session = AddDatasetSession()
        check(session.mapReason == "Add a file first." && !session.ready && session.current == nil, "add: an empty session asks for a file")
        let parquet = scratch.appendingPathComponent("table.parquet")
        try Data("PAR1".utf8).write(to: parquet)
        var loaded = AddDatasetSession.load([turns.url, pairs.url, parquet])
        check(loaded.items.count == 2 && loaded.failures.count == 1 && loaded.failures[0] == "table.parquet was not added. table.parquet is not a Parquet file." && AddDatasetSession.fileTypes.contains("parquet"),
              "add: unreadable files are reported, readable ones added")
        session.add(loaded.items)
        check(session.items.map(\.table.file) == ["tickets.csv", "faq.jsonl"] && session.current?.table.file == "faq.jsonl" && session.name == "tickets",
              "add: the last added file is selected and the name comes from the first file")
        loaded = AddDatasetSession.load([turns.url.deletingLastPathComponent().appendingPathComponent("tickets.csv")], skipping: session.paths)
        check(loaded.items.isEmpty && loaded.failures.isEmpty, "add: a file already added is skipped")

        let faq = session.current!
        check(AddDatasetSession.pills(faq).map(\.text) == ["Prompt + response", "2 bad lines", "4 conversations"] && AddDatasetSession.pills(faq)[1].tone == .warn,
              "add: file pills show shape, bad lines and conversations")
        check(AddDatasetSession.fileSummary(faq).hasSuffix(" · 5 rows"), "add: file summary shows size and rows")
        check(AddDatasetSession.issuesText(faq) == "2 lines could not be read and are left out:\nLine 2 · Not valid JSON.\nLine 5 · Not a JSON object.",
              "add: the first bad lines are listed with their line numbers")
        check(AddDatasetSession.whyText(faq).hasPrefix("Looks like prompt + response. "), "add: the why-text names the detected shape")
        check(!AddDatasetSession.isDelimited(faq) && AddDatasetSession.previewRows(faq).count == 5 && AddDatasetSession.previewColumns(faq).map(\.name) == ["question", "answer", "topic"],
              "add: preview shows the rows and columns there are")
        check(AddDatasetSession.previewNote(faq).hasPrefix("First 5 of 5 rows · JSONL"), "add: preview note counts rows and names the format")

        // Preview of a wide, long table: six rows, eight columns, cells on one line and cut at 90 characters.
        var wide = "a,b,c,d,e,f,g,h,i,j\n"
        for r in 0..<9 { wide += "\"line one\nline two \(String(repeating: "x", count: 100))\",\(r),,3,4,5,6,7,8,9\n" }
        let wideURL = scratch.appendingPathComponent("wide.csv")
        try Data(wide.utf8).write(to: wideURL)
        let wideItem = AddDatasetSession.load([wideURL]).items[0]
        let cells = AddDatasetSession.previewRows(wideItem)
        check(cells.count == 6 && cells.allSatisfy { $0.count == 8 } && cells[0][0].hasPrefix("line one line two x") && cells[0][0].hasSuffix("…") && cells[0][0].utf16.count == 91,
              "add: preview is six rows by eight columns, one line per cell, cut at 90 characters")
        check(AddDatasetSession.previewColumns(wideItem)[2].note == "empty · 0 values · 100% empty" && AddDatasetSession.previewColumns(wideItem)[1].note == "number · 9 values",
              "add: column notes give kind, distinct values and blanks")
        check(AddDatasetSession.previewNote(wideItem).hasPrefix("First 6 of 9 rows and 8 of 10 columns · CSV"), "add: preview note says how much is shown")

        // CSV options: read again with another delimiter or without a header.
        session.add(AddDatasetSession.load([latin.url]).items)
        let latinItem = session.current!
        check(AddDatasetSession.isDelimited(latinItem) && AddDatasetSession.delimiters[AddDatasetSession.delimiterIndex(latinItem)].label == "Semicolon",
              "add: the sniffed delimiter is preselected")
        let commas = try AddDatasetSession.reread(latinItem, delimiter: ",", header: true)
        let headless = try AddDatasetSession.reread(latinItem, delimiter: ";", header: false)
        check(commas.id == latinItem.id && commas.table.columns.count == 1 && headless.table.rows.count == latinItem.table.rows.count + 1 && !headless.header,
              "add: re-reading changes the columns and keeps the file in its place")
        session.replace(headless)
        check(session.items.count == 3 && session.current?.header == false, "add: the re-read file replaces the old reading")
        session.removeSelected()
        check(session.items.count == 2 && session.current?.table.file == "tickets.csv", "add: removing a file selects the first one left")

        // Step 2: rebuild the Windows turns-csv mapping with the same controls the screen offers.
        let tickets = session.current!
        check(tickets.mapping.shape == SourceShapes.turnPerRow && session.turns, "add: tickets are detected as one row per turn")
        check(session.columnFields.map(\.title) == ["Conversation ID · rows with the same value belong together", "Turn order · oldest first", "Speaker", "Text"]
              && session.columnFields.map(\.optional) == [false, true, false, false], "add: one row per turn asks for conversation, order, speaker and text")
        check(session.rules.map(\.title) == ["Leave out rows where", "Do not learn from assistant rows where"] && session.rules[0].hint == "A matching row leaves out its whole conversation.",
              "add: turns get both rules")
        check(session.roles.map(\.name) == ["customer", "agent"] && session.entityNone == "None · each conversation is its own entity", "add: speakers and entity choices are offered")
        run(&session, session.edit { $0.systemPrompt = "Be kind." })
        run(&session, session.setEntity("product"))
        run(&session, session.setRule(.contextOnly, column: "csat", op: "<=", value: "2"))
        check(session.rule(.contextOnly) == SourceRule("csat", "<=", "2"), "add: the context-only rule is set")
        check(session.current!.mapping.json == turns.expected["mapping"]!, "add: the controls build the mapping Windows recorded")
        let conversion = session.current!.conversion!
        check(conversion.examples.count == turns.expected["conversion"]?["examples"]?.int && Datasets.contentHash(conversion.examples) == turns.expected["conversion"]?["contentHash"]?.string,
              "add: the conversion matches Windows")
        check(session.result.title == "3 conversations from tickets.csv" && session.result.lines == ["1 removed · No assistant reply", "1 removed · No reply to learn from"],
              "add: the result names the count and removal reasons")
        check(session.entityNote.hasPrefix("3 values. Everything with the same product lands on one side"), "add: the entity note counts values")

        // The conversation viewer.
        check(session.counter == "1 of 3" && !session.canGoBack && session.canGoForward && session.example?.entity != nil, "add: the viewer starts at the first conversation")
        session.next(); session.next(); session.next()
        check(session.counter == "3 of 3" && !session.canGoForward, "add: next stops at the last conversation")
        session.previous()
        check(session.counter == "2 of 3", "add: previous goes back one")
        check(AddDatasetSession.label(Message(role: "assistant", content: "x", weight: 0)) == "assistant · not learned from" && AddDatasetSession.label(Message(role: "user", content: "x")) == "user",
              "add: a weight-0 reply is labelled as not learned from")

        // A stale conversion is ignored; the newest wins.
        let stale = session.edit { $0.systemPrompt = "Old" }!
        let fresh = session.edit { $0.systemPrompt = "Be kind." }!
        check(session.result.title == "Converting…" && session.counter == "No conversations yet", "add: a running conversion is shown as converting")
        session.finish(stale, (nil, "stale"))
        check(session.current?.error == nil && session.current?.conversion == nil, "add: a stale conversion result is ignored")
        session.finish(fresh, fresh.perform())
        check(session.current?.conversion?.examples.count == 3, "add: the newest conversion result is kept")

        // Speaker and shape changes.
        run(&session, session.setSpeaker("product"))
        check(session.current!.mapping.roles.map(\.role).allSatisfy { $0 == "skip" } && !session.current!.mapping.roles.isEmpty, "add: a new speaker column gets its own names")
        run(&session, session.setSpeaker("speaker"))
        check(session.current!.mapping.roles.map { "\($0.name)=\($0.role)" } == ["customer=user", "agent=assistant"],
              "add: usual speaker names are guessed")
        run(&session, session.setRole("agent", "skip"))
        check(session.current!.mapping[role: "agent"] == "skip" && session.result.failed == false && session.mapReason.contains("tickets.csv has no conversations yet"),
              "add: a role change converts again and blocks the check when nothing is left")
        run(&session, session.setRole("agent", "assistant"))
        run(&session, session.chooseShape(SourceShapes.promptResponse))
        let shaped = session.current!.mapping
        check(shaped.shape == SourceShapes.promptResponse && shaped.entityColumn == "product" && shaped.systemPrompt == "Be kind." && !session.turns
              && session.columnFields.map(\.title) == ["Prompt · becomes the user message", "Reply · becomes the assistant message", "System prompt column"]
              && session.rules.count == 1 && session.roles.isEmpty, "add: a new shape keeps the entity and system prompt and shows its own fields")
        run(&session, session.chooseShape(SourceShapes.alpaca))
        check(session.columnFields.count == 4 && session.columnFields[1].title == "Input · added under the instruction", "add: Alpaca adds the input column")
        run(&session, session.chooseShape(SourceShapes.threads))
        check(session.columnFields.first?.title == "Message ID" && session.threadsNote != nil && session.rules.count == 2, "add: threads ask for message and parent IDs")
        run(&session, session.chooseShape(SourceShapes.messages))
        check(session.columnFields.map(\.title) == ["Column with the list of messages"], "add: list shapes ask for one column")
        run(&session, session.chooseShape(SourceShapes.turnPerRow))
        check(session.current!.mapping.conversationColumn == "ticket_id" && session.current!.mapping.entityColumn == "product", "add: back to one row per turn starts from detection")
        run(&session, session.setRule(.contextOnly, column: "csat", op: "<=", value: "2"))
        let before = session.current!.conversion!.removed.map { "\($0.reason)=\($0.count)" }
        run(&session, session.setRule(.exclude, column: "ticket_id", op: "=", value: "T-1"))
        check(session.current!.conversion!.removed.map { "\($0.reason)=\($0.count)" } != before && session.rule(.exclude)?.value == "T-1",
              "add: the leave-out rule removes rows")
        run(&session, session.setRule(.exclude, column: nil, op: "=", value: ""))
        check(session.rule(.exclude) == nil, "add: choosing no column clears a rule")
        check(session.ready && session.mapReason == "", "add: every file has conversations, so the check can start")

        // Step 3: check, size and save.
        run(&session, session.startCheck())
        check(session.stage == .check && session.keep == DatasetSources.defaultKeep && session.exact == session.total && session.total == 7, "add: the check starts at the default size")
        let rows = session.checkRows
        check(rows.map(\.label) == ["tickets.csv · conversations", "    removed · No assistant reply", "    removed · No reply to learn from", "faq.jsonl · conversations",
                                    "    removed · A message is blank", "Exact duplicates removed (first copy kept)", "Pass every rule",
                                    "Held-out copies of training conversations removed", "In the dataset"]
              && rows.filter(\.strong).map(\.label) == ["Pass every rule", "In the dataset"], "add: check rows are the ones Windows shows")
        check(session.personalText == "No email addresses or phone numbers were found." || session.personalText.hasPrefix("Found "), "add: personal data is counted")
        check(session.sizeNote.hasPrefix("\(session.report!.examples.count) conversations · about 0.0 MiB · spread evenly across entities · longest is ")
              && session.sizeWarning == nil && session.splitNote.hasSuffix("entities are held out. An entity's conversations always stay on one side."), "add: size and split notes")
        check(session.canSave && session.saveReason == "", "add: a good result can be saved")
        let small = session.choosePreset(1000)
        check(session.keep == 1000 && session.exact == 7 && session.checking && !session.canSave && session.saveReason == "Checking…", "add: a preset rechecks and caps the number at what there is")
        session.finish(small, small.perform())
        check(session.setExact(1000) == nil, "add: typing the same number changes nothing")
        run(&session, session.setExact(2))
        check(session.keep == 2 && session.report?.examples.count ?? 0 <= 2 && session.checkRows.contains { $0.label == "Left out by the size you chose" && $0.value == "\(session.report!.passed - 2)" },
              "add: a smaller number leaves conversations out")
        run(&session, session.setExact(0))
        check(session.keep == 2 && session.exact == 2, "add: the number is at least two")
        session.maskPersonal = true
        session.seed = "  "
        check(session.options == CheckOptions(keep: 2, seed: "42", maskPersonal: true), "add: a blank seed is 42")
        run(&session, session.choosePreset(Datasets.maxExamples))
        check(AddDatasetSession.presets.map(\.label) == ["1K", "5K", "10K · default", "25K", "All"] && session.keep == Datasets.maxExamples, "add: All keeps up to 1,000,000")
        session.back()
        check(session.stage == .mapping, "add: back returns to the mapping")
        run(&session, session.startCheck())
        session.name = "bad/name"
        check(session.save(root: scratch) == nil && session.saveReason.hasPrefix("Give the dataset a name"), "add: a bad name is explained beside Save")
        session.name = "Support tickets"
        let saved = session.save(root: scratch)
        let listed = Datasets.load(root: scratch).datasets
        check(saved != nil && listed.contains { $0.id == saved!.id && $0.name == "Support tickets" && $0.examples.count == session.report!.examples.count }
              && FileManager.default.fileExists(atPath: Datasets.folder(scratch).appendingPathComponent("\(saved!.id).source").path),
              "add: Save writes the dataset and its source record")

        // Too little left: the blocker is shown and Save is off.
        var tiny = AddDatasetSession()
        let one = scratch.appendingPathComponent("one.csv")
        try Data("prompt,response\nhi,hello\n".utf8).write(to: one)
        tiny.add(AddDatasetSession.load([one]).items)
        run(&tiny, tiny.startCheck())
        check(tiny.blocker == "Fewer than two conversations are left. Check the mapping." && !tiny.canSave && tiny.saveReason == tiny.blocker, "add: the blocker explains why Save is off")
    }
}
