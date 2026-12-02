import AiGymCore
import Foundation

/// A held-out file of the user's own in place of the 80/20 split, and the file-qualified default entity. Ports the end of
/// windows/tests/AiGym.DatasetChecks/SourceChecks.cs and the held-out case in EnrichChecks.cs, plus the Split step of Add dataset.
enum HeldOutChecks {
    static func row(_ entity: String, _ question: String, _ answer: String) -> Example {
        Example(entity: entity, messages: [Message(role: "user", content: question), Message(role: "assistant", content: answer)])
    }

    /// Sets every file's entity column and converts it again.
    static func entity(_ session: inout AddDatasetSession, _ column: String?) {
        for item in session.items {
            session.select(item.id)
            if let job = session.setEntity(column) { session.finish(job, job.perform()) }
        }
    }

    static func run(scratch: URL, check: (Bool, String) -> Void) throws {
        let root = scratch.appendingPathComponent("held-out")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        // The check with a held-out file.
        var trainSide = (0..<40).map { row("topic-\($0 % 4)", "Train question \($0)", "Train answer \($0)") }
        trainSide.append(row("exam-1", "Shared entity question", "Shared entity answer"))
        trainSide.append(row("topic-0", "Copied question", "Copied answer"))
        let testSide = [row("exam-1", "Exam question 1", "Exam answer 1"), row("exam-2", "Exam question 2", "Exam answer 2"),
                        row("exam-2", "copied QUESTION", "copied answer"), row("exam-3", "Train question 3", "Train answer 3")]
        let own = try DatasetSources.check(trainSide, heldOutFile: testSide, CheckOptions(keep: 1000))
        check(own.ownHeldOut == ["exam-1", "exam-2"] && own.heldOut == 2 && own.sameEntity == 1 && own.duplicates == 1 && own.leaks == 1 && own.training == 41
              && own.examples.prefix(own.training).allSatisfy { !$0.entity.hasPrefix("exam") } && own.examples.dropFirst(own.training).allSatisfy { $0.entity.hasPrefix("exam") },
              "held-out file: its conversations are the held-out side, shared entities leave training, and duplicates and copies are removed")
        let ownSample = try DatasetSources.check(trainSide, heldOutFile: testSide, CheckOptions(keep: 20))
        check(ownSample.training == 20 && ownSample.ownHeldOut?.count == 2 && ownSample.sizeLeftOut == 21, "held-out file: the size choice applies to training; the held-out file is kept whole")
        let empty = try DatasetSources.check(trainSide, heldOutFile: [row("exam-9", "Train question 1", "Train answer 1")], CheckOptions())
        check(DatasetSources.blocker(empty) == "No held-out conversations are left. Check the held-out file's mapping, or that it does not repeat training.",
              "held-out file: a held-out file with nothing left explains why it cannot be saved")
        let noTraining = try DatasetSources.check([row("exam-1", "Q1", "A1"), row("exam-2", "Q2", "A2")], heldOutFile: [row("exam-1", "Q3", "A3"), row("exam-2", "Q4", "A4")], CheckOptions())
        check(DatasetSources.blocker(noTraining)?.hasPrefix("No training conversations are left: each one shares its entity with the held-out file.") == true,
              "held-out file: no training left explains why it cannot be saved")
        let plain = try DatasetSources.check(trainSide, CheckOptions())
        check(plain.ownHeldOut == nil && plain.sameEntity == 0 && plain.sizeLeftOut == 0 && plain.heldOutEntities == 1, "the 80/20 check is unchanged and has no held-out list")

        // The Add dataset session: choose the split, the file, then save.
        let train = root.appendingPathComponent("train.csv"), exam = root.appendingPathComponent("exam.csv")
        try Data(("question,answer,topic\n" + (0..<30).map { "Train question \($0),Train answer \($0),topic-\($0 % 3)" }.joined(separator: "\n") + "\nShared,Shared answer,exam-1\n").utf8).write(to: train)
        try Data("question,answer,topic\nExam question 1,Exam answer 1,exam-1\nExam question 2,Exam answer 2,exam-2\nTrain question 4,Train answer 4,exam-3\n".utf8).write(to: exam)
        var session = AddDatasetSession()
        session.add(AddDatasetSession.load([train, exam]).items)
        entity(&session, "topic")
        session.name = "own split"
        var job = session.startCheck()
        session.finish(job, job.perform())
        check(!session.ownSplit && session.splitHint == nil && !session.showsHeldOutPicker && session.report?.ownHeldOut == nil
              && AddDatasetSession.splitChoices.map(\.title) == ["By entity, 80/20", "My own held-out file"], "split step: the 80/20 split by entity is the default")
        job = session.chooseOwnSplit(true)
        session.finish(job, job.perform())
        let r = session.report!
        check(session.heldOutItem?.table.file == "exam.csv" && session.heldOutIndex == 1 && session.showsHeldOutPicker && r.ownHeldOut == ["exam-1", "exam-2"] && r.sameEntity == 1 && r.duplicates == 1
              && session.splitHint?.hasPrefix("Every conversation in this file is held out") == true,
              "split step: your own held-out file is the last file until another is chosen")
        check(session.checkRows.map(\.label).contains("exam.csv · held out · conversations") && session.checkRows.contains { $0.label == "Training conversations sharing an entity with the held-out file, removed" && $0.value == "1" }
              && session.splitNote == "Held out: 2 conversations from exam.csv, 2 entities. Training is the other files, 30 conversations.",
              "split step: the check rows and the split note name the held-out file")
        let saved = session.save(root: root)!
        let loaded = Datasets.load(root: root).datasets.first { $0.id == saved.id }
        let record = try Store.readJSON(Datasets.folder(root).appendingPathComponent("\(saved.id).source"))?["Check"]
        let text = (try? String(contentsOf: Datasets.folder(root).appendingPathComponent("\(saved.id).json"), encoding: .utf8)) ?? ""
        check(loaded?.heldOut == ["exam-1", "exam-2"] && loaded.map(Datasets.heldOut) == ["exam-1", "exam-2"] && record?["Split"]?.string == "file" && record?["HeldOutFile"]?.string == "exam.csv"
              && record?["SameEntity"]?.int == 1 && record?.pairs?.map(\.0).suffix(3) == ["Split", "HeldOutFile", "SameEntity"] && text.contains("\"ContentHash\": \"\(saved.contentHash)\",\n  \"HeldOut\": ["),
              "held-out file: the saved dataset carries its held-out list after ContentHash, and the source record names the file")
        check(Datasets.splitNote(loaded!) == "2 of 5 entities are held out: the ones in the held-out file you chose when adding this dataset.", "the review explains a held-out file of your own")
        let bundle = try Datasets.export(loaded!, to: root.appendingPathComponent("own-bundle"))
        let evaluation = (try? String(contentsOf: bundle.appendingPathComponent("evaluation.jsonl"), encoding: .utf8)) ?? ""
        let manifest = try Datasets.verifyBundle(bundle)
        check(evaluation.split(separator: "\n").count == 2 && manifest["SplitPolicy"]?.string == "The entities of a held-out file the user supplied. Semantic duplicates require review.",
              "held-out file: an export holds out exactly the held-out file's conversations")
        for bad in [[], ["nobody"], ["exam-1", "exam-1"], Array(Set(loaded!.examples.map(\.entity)))] as [[String]] {
            var copy = loaded!
            copy.heldOut = bad
            WorkflowChecks.rejects(check, "held-out file: a bad held-out list is refused: \(bad.count) entries") { try Datasets.validate(copy) }
        }

        // The 80/20 split writes no list, and the default entity names its file.
        session = AddDatasetSession()
        session.add(AddDatasetSession.load([train, exam]).items)
        session.name = "entity split"
        entity(&session, nil)
        job = session.startCheck()
        session.finish(job, job.perform())
        let plainSaved = session.save(root: root)!
        let plainText = (try? String(contentsOf: Datasets.folder(root).appendingPathComponent("\(plainSaved.id).json"), encoding: .utf8)) ?? ""
        let plainRecord = try Store.readJSON(Datasets.folder(root).appendingPathComponent("\(plainSaved.id).source"))?["Check"]
        check(!plainText.contains("\"HeldOut\"") && plainSaved.heldOut == nil && plainRecord?["Split"]?.string == "entity" && plainRecord?["HeldOutFile"]?.isNull == true,
              "a dataset with the 80/20 split writes no held-out list, and its record says so")
        check(plainSaved.examples.contains { $0.entity == "exam.csv · row 1" } && plainSaved.examples.contains { $0.entity.hasPrefix("train.csv · row ") },
              "with no entity column each row is its own entity, named after its file")

        // Enrich keeps the list and never seeds from it.
        let rows = (0..<20).map { row("topic-\($0 % 5)", "How do I reset device \($0)?", "Hold the button \($0).") }
        var data = Dataset(id: UUID().uuidString.lowercased(), name: "own", imported: Date(), importedText: nil, sourceHash: SHA256.hex("s"), examples: rows, contentHash: Datasets.contentHash(rows))
        data.heldOut = ["topic-3"]
        let seeds = Enrich.seeds(data, EnrichOptions(conversations: 5000))
        let items = [EnrichItem(source: seeds[0], original: rows[seeds[0]].messages[0].content, rewrite: "Reset gadget please", status: "Kept")]
        let enriched = try Enrich.build(data, items: items, name: "own + rewrites")
        check(seeds.allSatisfy { rows[$0].entity != "topic-3" } && seeds.count == 16 && enriched.heldOut == ["topic-3"] && Datasets.heldOut(enriched) == ["topic-3"],
              "enrich: with a held-out list of your own, seeds avoid it and the enriched dataset keeps it")
    }
}
