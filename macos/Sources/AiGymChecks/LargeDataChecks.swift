import AiGymCore
import Foundation

/// Large files: cut at the limits, refused when memory or disk is short, read in pieces, and safe when choices change while
/// work runs. Ports the large-file part of windows/tests/AiGym.DatasetChecks/SourceChecks.cs.
enum LargeDataChecks {
    static func run(scratch base: URL, check: (Bool, String) -> Void) throws {
        let root = base.appendingPathComponent("large")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            DatasetSources.textLimit = DatasetSources.maxTextBytes
            DatasetSources.rowLimit = DatasetSources.maxRows
            Capacity.free = { Capacity.readFree() }
        }
        func refused(_ work: () throws -> Void) -> String { do { try work(); return "" } catch { return error is DatasetError ? "\(error)" : "other: \(error)" } }
        func write(_ name: String, _ text: String) throws -> URL {
            let url = root.appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            return url
        }

        check(DatasetSources.maxRows == 1_000_000 && Datasets.maxExamples == 1_000_000 && DatasetSources.maxTextBytes == 1 << 30 && Datasets.maxSourceBytes == 1 << 30
              && Datasets.maxSavedBytes == 2 << 30 && DatasetSources.maxDocumentBytes == 96 << 20, "the dataset limits are the contracted ones")

        // Cut short at the text limit, on a whole row; at the row limit; or read whole.
        let filler = String(repeating: "x", count: 80)
        let big = try write("big.csv", "prompt,response,topic\n" + (0..<20_000).map { "Question \($0) \(filler),\"Answer, \($0)\",topic-\($0 % 7)\n" }.joined())
        DatasetSources.textLimit = 1 << 20
        let cut = try DatasetSources.read(big)
        let bigHash = try SHA256.hex(file: big)
        check(cut.truncated && cut.rows.count > 5000 && cut.rows.count < 20_000 && cut.rows.last![1].text == "Answer, \(cut.rows.count - 1)" && cut.sha256 == bigHash,
              "a CSV over the text limit is read from its start, marked as cut short, and ends on a whole row")
        var wide: [UInt8] = [0xFF, 0xFE]
        for unit in ("q,a\n" + (0..<20_000).map { "é\($0) \(filler),b\($0)\n" }.joined()).utf16 { wide.append(UInt8(unit & 0xFF)); wide.append(UInt8(unit >> 8)) }
        let wideBig = root.appendingPathComponent("wide-big.csv")
        try Data(wide).write(to: wideBig)
        let wideCut = try DatasetSources.read(wideBig)
        check(wideCut.truncated && wideCut.encoding == "UTF-16" && wideCut.rows.last![1].text == "b\(wideCut.rows.count - 1)", "a UTF-16 CSV over the text limit also ends on a whole row")
        let lines = try write("big.jsonl", (0..<20_000).map { "{\"prompt\":\"Q\($0) \(filler)\",\"response\":\"A\($0)\"}\n" }.joined())
        let cutLines = try DatasetSources.read(lines)
        check(cutLines.truncated && cutLines.issueCount == 0 && cutLines.rows.last![1].text == "A\(cutLines.rows.count - 1)", "a JSONL file over the text limit ends on a whole line")
        DatasetSources.textLimit = DatasetSources.maxTextBytes
        DatasetSources.rowLimit = 5
        let few = try DatasetSources.read(big), fewLines = try DatasetSources.read(lines)
        check(few.truncated && few.rows.count == 5 && fewLines.truncated && fewLines.rows.count == 5, "a file over the row limit is cut there and says so")
        let loadedCut = AddDatasetSession.load([big])
        check(loadedCut.cut == ["big.csv is too large to read whole. AI Gym read its first 5 rows; the rest are not included. Split the file to use all of it."], "adding a file that was cut short warns")
        DatasetSources.rowLimit = DatasetSources.maxRows
        let whole = try DatasetSources.read(big)
        check(!whole.truncated && whole.rows.count == 20_000 && AddDatasetSession.load([big]).cut.isEmpty, "a CSV of 20,000 rows is read whole")

        // Too little memory is refused with a reason, before the work and during it.
        Capacity.free = { 512 << 20 }
        check(refused { _ = try DatasetSources.read(big) } == "big.csv needs about \(Capacity.size(((try? Data(contentsOf: big).count).map(Int64.init) ?? 0) * Capacity.openFactor)) of memory, and 0 MB is available. Close other apps, stop a running model, or split the file.",
              "a file that would not fit in memory is refused before it is read")
        final class Counter: @unchecked Sendable { var asked = 0 }
        func low(after: Int) { let counter = Counter(); Capacity.free = { counter.asked += 1; return counter.asked <= after ? 64 << 30 : 0 } }
        func stopped(_ what: String) -> String { what + " was stopped because this computer is almost out of memory. Close other apps, stop a running model, or use a smaller file." }
        low(after: 1)
        check(refused { _ = try DatasetSources.read(big) } == stopped("Reading big.csv"), "reading stops with a reason when memory runs low")
        low(after: 1)
        check(refused { _ = try DatasetSources.read(lines) } == stopped("Reading big.jsonl"), "reading JSONL stops with a reason when memory runs low")
        Capacity.free = { Capacity.readFree() }
        let map = DatasetSources.detect(whole, DatasetSources.profile(whole)).mapping
        let conversion = try DatasetSources.convert(whole, map)
        low(after: 0)
        check(refused { _ = try DatasetSources.convert(whole, map) } == stopped("Turning rows into conversations"), "converting stops with a reason when memory runs low")
        check(refused { _ = try DatasetSources.check(conversion.examples, CheckOptions()) } == stopped("The check"), "the check stops with a reason when memory runs low")
        var session = AddDatasetSession()
        Capacity.free = { Capacity.readFree() }
        session.add(AddDatasetSession.load([big]).items)
        let failing = session.startCheck()
        low(after: 0)
        session.finish(failing, failing.perform())
        check(!session.checking && !session.canSave && session.report == nil && session.saveReason == stopped("The check"), "a check that stops says why beside Save")
        Capacity.free = { Capacity.readFree() }
        check(Capacity.readFree() > 0 && Capacity.size(3 << 29) == "1.5 GB" && Capacity.size(5 << 20) == "5 MB", "free memory is read and sizes are worded")
        check(refused { try Capacity.requireDisk(root.appendingPathComponent("not/yet/there"), .max) }.hasSuffix("is free. Nothing was saved."), "a full disk is refused before saving")
        let stop = Cancellation()
        stop.cancel()
        for (name, work) in [("reading", { _ = try DatasetSources.readDelimited(big, delimiter: ",", header: false, cancel: stop) }),
                             ("converting", { _ = try DatasetSources.convert(whole, map, cancel: stop) }),
                             ("checking", { _ = try DatasetSources.check(conversion.examples, heldOutFile: nil, CheckOptions(), cancel: stop) })] as [(String, () throws -> Void)] {
            check(refused(work).hasPrefix("other: "), "\(name) can be cancelled")
        }

        // Encodings are streamed: marks, characters across buffer edges, an old-Mac line ending and invalid bytes.
        let accents = String(repeating: "é", count: 70_000) + "😀 \"x\"" + String(repeating: "日", count: 70_000)
        let content = "prompt,response\r\n\"" + accents.replacingOccurrences(of: "\"", with: "\"\"") + "\",b\rc,d\n"
        var little: [UInt8] = [0xFF, 0xFE], bigEndian: [UInt8] = [0xFE, 0xFF]
        for unit in content.utf16 { little += [UInt8(unit & 0xFF), UInt8(unit >> 8)]; bigEndian += [UInt8(unit >> 8), UInt8(unit & 0xFF)] }
        for (bytes, label) in [(little, "UTF-16"), (bigEndian, "UTF-16"), ([0xEF, 0xBB, 0xBF] + Array(content.utf8), "UTF-8"), (Array(content.utf8), "UTF-8")] {
            let url = root.appendingPathComponent("wide.csv")
            try Data(bytes).write(to: url)
            let read = try DatasetSources.read(url)
            check(read.encoding == label && read.rows.count == 2 && read.columns == ["prompt", "response"] && read.rows[0][0].text == accents && read.rows[1][0].text == "c",
                  "a streamed \(label) file (\(bytes.count) bytes) keeps every character")
        }
        let latin = root.appendingPathComponent("latin.csv")
        try Data(Array("q,a\n".utf8) + [UInt8](repeating: 0x61, count: 300_000) + [0xE9, 0x2C, 0x62]).write(to: latin)
        let latinRead = try DatasetSources.read(latin)
        check(latinRead.encoding == "Latin-1" && latinRead.rows[0][0].text.hasSuffix("aé") && latinRead.rows[0][1].text == "b", "an invalid byte late in the file makes it Latin-1")
        let cutCharacter = root.appendingPathComponent("cut.csv")
        try Data(Array("q,a\nx,".utf8) + [0xE6, 0x97]).write(to: cutCharacter)
        let cutEncoding = try DatasetSources.read(cutCharacter).encoding
        check(cutEncoding == "Latin-1", "a character cut off at the end is not UTF-8")
        let escapes = try DatasetSources.read(try write("escapes.jsonl", "{\"a\":\"x\\ud83d\\ude00\\n é 😀\",\"b\":[\"é😀\" , {\"c\" : \"\\u00e9\"}]}\n"))
        check(escapes.rows[0][0].text == "x😀\n é 😀" && escapes.rows[0][1].text == "[\"é😀\" , {\"c\" : \"\\u00e9\"}]" && escapes.rows[0][1].items?[1].property("c")?.text == "é",
              "escapes are decoded and lists keep their text as written")

        // One huge entity beside many small ones is sampled in order, without going over emptied entities again and again.
        func row(_ entity: String, _ i: Int) -> Example { Example(entity: entity, messages: [Message(role: "user", content: "Q\(i) of \(entity)"), Message(role: "assistant", content: "A\(i)")]) }
        let lopsided = (0..<6000).map { row("huge", $0) } + (0..<2000).map { row("small-\($0)", $0) }
        let started = Date()
        let sampled = try DatasetSources.check(lopsided, CheckOptions(keep: 6000))
        check(sampled.examples.filter { $0.entity == "huge" }.count == 4000 && sampled.examples.count == 6000 && Date().timeIntervalSince(started) < 60,
              "one huge entity fills what the small ones leave")

        // Saved datasets: written and read piece by piece, with the same bytes; one that does not fit is skipped and stays.
        let report = try DatasetSources.check(conversion.examples, CheckOptions(keep: 1000))
        let home = root.appendingPathComponent("home")
        let saved = try DatasetSources.save(root: home, name: "large", sources: [(whole, map, conversion)], options: CheckOptions(keep: 1000), report: report)
        let file = Datasets.folder(home).appendingPathComponent("\(saved.id).json")
        let savedBytes = try Data(contentsOf: file)
        check(savedBytes == Data(NetJSON.write(saved.json, indent: true).utf8), "a dataset written in pieces has the same bytes")
        let copy = Datasets.folder(home).appendingPathComponent("copy.json")
        try Data([0xEF, 0xBB, 0xBF] + Array(NetJSON.write(saved.json).utf8)).write(to: copy)
        let pair = Datasets.load(root: home)
        check(pair.datasets.count == 2 && pair.skipped.isEmpty && pair.datasets.allSatisfy { $0.examples == report.examples && $0.contentHash == saved.contentHash }, "compact and indented datasets load alike")
        for (name, text) in [("a", "{\"Examples\":[{\"entity\":"), ("b", "[]"), ("c", "{\"Examples\":[1 2]}"), ("d", "{} {}"), ("e", "null"), ("f", "{\"Examples\":[],}")] { _ = try Data(text.utf8).write(to: Datasets.folder(home).appendingPathComponent("bad-\(name).json")) }
        check(Datasets.load(root: home).skipped.count == 6, "malformed datasets are skipped")
        for name in ["a", "b", "c", "d", "e", "f"] { try FileManager.default.removeItem(at: Datasets.folder(home).appendingPathComponent("bad-\(name).json")) }
        try Data(Array(NetJSON.write(saved.json).utf8)).write(to: copy)
        Capacity.free = { 512 << 20 }
        let short = Datasets.load(root: home)
        check(short.skipped.map(\.file) == ["copy.json"] && short.skipped[0].reason.hasPrefix("This dataset needs about ") && FileManager.default.fileExists(atPath: copy.path) && short.datasets.map(\.id) == [saved.id],
              "a saved dataset that does not fit is skipped with a reason and stays on disk, and one already held is not read again")
        let gym = try write("gym.jsonl", report.examples.map { NetJSON.write($0.json) + "\n" }.joined())
        check(refused { _ = try Datasets.importJSONL(gym) }.hasPrefix("gym.jsonl needs about "), "importing a file that would not fit is refused")
        Capacity.free = { Capacity.readFree() }
        let split = Datasets.split(saved)
        check(split.held == Datasets.heldOut(saved) && split.training.count + split.heldOut.count == saved.examples.count
              && split.heldOut.allSatisfy { split.held.contains(saved.examples[Int($0)].entity) } && split.training.allSatisfy { !split.held.contains(saved.examples[Int($0)].entity) }, "both sides of the split are found once")

        // Choices made while work runs: newer ones win, and removed files and closed views are left alone.
        session = AddDatasetSession()
        let one = try write("one.csv", "prompt,response\nq1,a1\nq2,a2\n"), two = try write("two.csv", "prompt;response\nq3;a3\nq4;a4\n")
        let load = session.startLoad([one, two])!
        check(session.loading && session.startLoad([one]) == nil && session.mapReason == "Add a file first.", "reads: one at a time")
        check(session.finish(load, load.perform()) == nil && session.items.count == 2 && session.ready && !session.loading, "reads: files are added")
        session.select(session.items[0].id)
        let older = session.startReread(session.items[0].id, header: false)!
        check(session.rereading && !session.ready && session.mapReason == "Reading…" && !session.header(session.items[0]), "reads: the check waits and the new choice is shown")
        let newer = session.startReread(session.items[0].id, delimiter: 2)!
        check(!session.header(session.items[0]) && session.delimiterIndex(session.items[0]) == 2, "reads: a newer choice keeps the older one's other half")
        check(session.finish(older, older.perform()) == nil && session.items[0].header && session.rereading, "reads: an older reading is ignored")
        check(session.finish(newer, newer.perform()) == nil && !session.rereading && !session.items[0].header && session.items[0].table.columns.count == 1, "reads: the newest reading is kept")
        let gone = session.startReread(session.items[0].id, delimiter: 0, header: true)!
        session.removeSelected()
        check(session.finish(gone, gone.perform()) == nil && session.items.count == 1 && session.current?.table.file == "two.csv" && session.ready, "reads: a removed file's reading is dropped")
        let edit = session.edit { $0.systemPrompt = "Old" }!
        let reread = session.startReread(session.items[0].id, header: true)!
        _ = session.finish(reread, reread.perform())
        let fresh = session.items[0].conversion
        session.finish(edit, edit.perform())
        check(session.items[0].conversion?.examples == fresh?.examples && fresh?.examples.count == 2 && session.items[0].error == nil, "reads: a conversion of the older reading is dropped")
        session.add(AddDatasetSession.load([one]).items)
        session.select(session.items[0].id)
        let first = session.edit { $0.systemPrompt = "One" }!
        session.select(session.items[1].id)
        let second = session.edit { $0.systemPrompt = "Two" }!
        session.finish(first, first.perform())
        session.finish(second, second.perform())
        check(session.ready, "reads: a change to one file does not drop another's conversion")
        let staying = session.startReread(session.items[0].id, header: false)!
        session.select(session.items[1].id)
        _ = session.finish(staying, staying.perform())
        check(session.selectedID == session.items[1].id && !session.items[0].header, "reads: a reading of another file does not move the selection")
        let missing = session.startReread(session.items[0].id, header: true)!
        try FileManager.default.removeItem(at: two)
        check(session.finish(missing, missing.perform()) != nil && session.items.count == 2 && session.ready, "reads: a file that went away is reported and its earlier reading kept")

        let lateCheck = session.startCheck(), lateLoad = session.startLoad([big])!, lateEdit = session.edit { $0.systemPrompt = "Late" }!
        let lateReread = session.startReread(session.items[1].id, header: false)!
        session.close()
        var next = AddDatasetSession()
        let nextLoad = next.startLoad([one])!
        next.finish(lateCheck, lateCheck.perform())
        next.finish(lateEdit, lateEdit.perform())
        check(next.finish(lateLoad, lateLoad.perform()) == nil && next.finish(lateReread, lateReread.perform()) == nil && next.items.isEmpty && next.report == nil && next.loading,
              "reads: work of a closed view does not reach the next one")
        _ = next.finish(nextLoad, nextLoad.perform())
        let runCheck = next.startCheck()
        next.finish(runCheck, runCheck.perform())
        let save = next.startSave(root: root.appendingPathComponent("saved"))!
        check(next.saving && !next.canSave && next.saveReason == "Saving…" && next.startSave() == nil && next.startLoad([big]) == nil, "save: nothing else starts while it runs")
        let result = save.perform()
        check(next.isCurrent(save) && next.finish(save, result)?.examples.count == 2 && !next.saving, "save: the dataset comes back when it is done")
        let again = next.startLoad([lines])!
        _ = next.finish(again, again.perform())
        check(next.stage == .mapping && next.items.count == 2, "reads: files added during the check go back to the mapping step")
    }
}
