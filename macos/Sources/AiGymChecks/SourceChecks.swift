import AiGymCore
import Foundation

/// Bringing your own files: every golden case in shared/fixtures/sources, produced by Windows (DatasetSources.cs),
/// must be read, profiled, detected, converted and checked to the same values here.
enum SourceChecks {
    static func run(repo: URL, check: (Bool, String) -> Void) throws {
        let root = repo.appendingPathComponent("shared/fixtures/sources")
        let cases = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter(\.hasDirectoryPath).sorted { $0.path < $1.path }
        check(cases.count >= 12, "shared source fixtures are present")

        /// Equal, or prints both sides so a failure says what differs.
        func same(_ mine: JSON, _ windows: JSON?, _ name: String) {
            let ok = windows.map { mine == $0 } ?? false
            if !ok { print("  mine:    \(NetJSON.write(mine))\n  windows: \(windows.map { NetJSON.write($0) } ?? "missing")") }
            check(ok, name)
        }

        for folder in cases {
            let name = folder.lastPathComponent
            guard let expected = try Store.readJSON(folder.appendingPathComponent("expected.json")), let file = expected["file"]?.string else {
                check(false, "\(name): expected.json"); continue
            }
            let table = try DatasetSources.read(folder.appendingPathComponent(file))
            same(.object([("format", .string(table.format)), ("encoding", .string(table.encoding)), ("delimiter", .string(table.delimiter)), ("sha256", .string(table.sha256))]),
                 .object([("format", expected["format"] ?? .null), ("encoding", expected["encoding"] ?? .null), ("delimiter", expected["delimiter"] ?? .null), ("sha256", expected["sha256"] ?? .null)]),
                 "\(name): format, encoding, delimiter and file hash match Windows")
            same(.array(table.columns.map { .string($0) }), expected["columns"], "\(name): columns match Windows")
            same(.int(table.rows.count), expected["rows"], "\(name): row count matches Windows")
            same(.array(table.rows.prefix(3).map { .array($0.map { .string(DatasetSources.text($0)) }) }), expected["cells"], "\(name): first cells read as Windows reads them")
            same(.int(table.issueCount), expected["issueCount"], "\(name): issue count matches Windows")
            same(.array(table.issues.map(\.json)), expected["issues"], "\(name): issues and their line numbers match Windows")

            let columns = DatasetSources.profile(table)
            same(.array(columns.map(\.json)), expected["profile"], "\(name): column profile matches Windows")
            let detected = DatasetSources.detect(table, columns)
            same(detected.mapping.json, expected["detected"]?["mapping"], "\(name): detected mapping matches Windows")
            same(.string(detected.why), expected["detected"]?["why"], "\(name): detection reason matches Windows")
            same(.bool(detected.confident), expected["detected"]?["confident"], "\(name): detection confidence matches Windows")

            guard let mappingJSON = expected["mapping"], let optionsJSON = expected["options"] else { check(false, "\(name): mapping and options recorded"); continue }
            let mapping = SourceMapping(json: mappingJSON)
            same(mapping.json, mappingJSON, "\(name): mapping round-trips as Windows writes it")
            let options = CheckOptions(keep: optionsJSON["Keep"]?.int ?? 0, seed: optionsJSON["Seed"]?.string ?? "", maskPersonal: optionsJSON["MaskPersonal"]?.bool ?? false)
            same(options.json, optionsJSON, "\(name): options round-trip as Windows writes them")

            let conversion = try DatasetSources.convert(table, mapping)
            same(.object([("conversations", .int(conversion.conversations)), ("examples", .int(conversion.examples.count)), ("Removed", conversion.removedJSON),
                          ("contentHash", .string(Datasets.contentHash(conversion.examples)))]),
                 expected["conversion"], "\(name): conversion (counts, removal reasons, content hash) matches Windows")

            // A held-out file of the user's own: detected like any file, with the main file's entity column.
            var heldOut: [Example]?
            if let own = expected["heldOutFile"], let ownName = own["file"]?.string {
                let ownTable = try DatasetSources.read(folder.appendingPathComponent(ownName))
                var ownMapping = DatasetSources.detect(ownTable, DatasetSources.profile(ownTable)).mapping
                ownMapping.entityColumn = mapping.entityColumn
                let ownExamples = try DatasetSources.convert(ownTable, ownMapping).examples
                same(.object([("file", .string(ownTable.file)), ("sha256", .string(ownTable.sha256)), ("examples", .int(ownExamples.count)),
                              ("contentHash", .string(Datasets.contentHash(ownExamples)))]), own, "\(name): the held-out file reads and converts as Windows does")
                heldOut = ownExamples
            }
            let report = try DatasetSources.check(conversion.examples, heldOutFile: heldOut, options)
            var reported: [(String, JSON)] = [
                ("Converted", .int(report.converted)), ("Duplicates", .int(report.duplicates)), ("Passed", .int(report.passed)), ("Leaks", .int(report.leaks)),
                ("Emails", .int(report.emails)), ("Phones", .int(report.phones)), ("Entities", .int(report.entities)), ("HeldOutEntities", .int(report.heldOutEntities)),
                ("Training", .int(report.training)), ("HeldOut", .int(report.heldOut)), ("Bytes", .int(Int(report.bytes))), ("LongestCharacters", .int(report.longestCharacters)),
                ("examples", .int(report.examples.count)), ("contentHash", .string(Datasets.contentHash(report.examples))),
                ("blocker", .optional(DatasetSources.blocker(report))),
            ]
            reported += [("OwnHeldOut", report.ownHeldOut.map { .array($0.map { .string($0) }) } ?? .null), ("SameEntity", .int(report.sameEntity)),
                         ("SizeLeftOut", .int(report.sizeLeftOut))]
            same(.object(reported), expected["check"], "\(name): check report and blocker match Windows")
            let lines = report.examples.map { NetJSON.write($0.json) + "\n" }.joined()
            check(Data(lines.utf8) == (try Data(contentsOf: folder.appendingPathComponent("examples.jsonl"))), "\(name): examples.jsonl bytes match Windows")
        }

        // Behaviour beyond the golden values.
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("aigym-sources-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        func write(_ name: String, _ text: String) throws -> URL {
            let url = scratch.appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            return url
        }
        func rejects(_ name: String, _ body: () throws -> Void) {
            do { try body(); check(false, "expected rejection: " + name) } catch is DatasetError { check(true, name) } catch { check(false, "\(name): \(error)") }
        }

        let parquet = try write("chat.parquet", "PAR1 not really")
        do { _ = try DatasetSources.read(parquet); check(false, "a file that only looks like Parquet is refused") }
        catch { check("\(error)" == "chat.parquet is not a Parquet file.", "a file that only looks like Parquet is refused with a clear message") }
        rejects("a file with no rows is refused") { _ = try DatasetSources.read(try write("empty.csv", "a,b\n")) }
        rejects("an empty file is refused") { _ = try DatasetSources.read(try write("nothing.jsonl", "")) }
        rejects("a JSON object holding two lists is refused") { _ = try DatasetSources.read(try write("two.json", #"{"a":[{"x":1}],"b":[{"x":2}]}"#)) }

        let latin = cases.first { $0.lastPathComponent == "latin-semicolon" }!.appendingPathComponent("latin.csv")
        let bare = try DatasetSources.readDelimited(latin, delimiter: ";", header: false)
        check(bare.rows.count == 3 && bare.columns == ["column1", "column2", "column3"] && DatasetSources.text(bare.rows[1][0]) == "café?", "a file without a header row gets numbered columns")

        let raw = try DatasetSources.read(try write("raw.jsonl", "{\"a\":1.0,\"b\":[1, 2],\"c\":null,\"d\":true,\"a\":\"last\"}\n{\"e\":{\"x\" : 1e3}}\n"))
        check(raw.columns == ["a", "b", "c", "d", "e"] && raw.rows[0].map(DatasetSources.text) == ["last", "[1, 2]", "", "true", ""] && DatasetSources.text(raw.rows[1][4]) == #"{"x" : 1e3}"#,
              "cells keep numbers, lists and objects exactly as written, and a repeated name keeps its first place and last value")
        let dupes = try DatasetSources.read(try write("dupes.csv", "q,q, ,q\n1,2,3,4\n"))
        check(dupes.columns == ["q", "q (2)", "column3", "q (2) (3)"], "repeated and blank header names are made unique as Windows makes them")
        let ragged = try DatasetSources.read(try write("ragged.csv", "a,b,c\n1\n1,2,3,4\n"))
        check(ragged.columns == ["a", "b", "c"] && ragged.rows.count == 1 && ragged.issues == [SourceIssue(line: 3, message: "Has 4 fields but the header has 3.")],
              "short rows keep every header column and long rows are reported")

        // Saving produces an ordinary dataset plus a record of its sources.
        let pairsFolder = cases.first { $0.lastPathComponent == "pairs-jsonl" }!
        let faq = try DatasetSources.read(pairsFolder.appendingPathComponent("faq.jsonl"))
        let faqMap = DatasetSources.detect(faq, DatasetSources.profile(faq)).mapping
        let faqRows = try DatasetSources.convert(faq, faqMap)
        let report = try DatasetSources.check(faqRows.examples, CheckOptions())
        let home = scratch.appendingPathComponent("home")
        let saved = try DatasetSources.save(root: home, name: " faq mix ", sources: [(faq, faqMap, faqRows)], options: CheckOptions(), report: report)
        let loaded = Datasets.load(root: home).datasets
        let source = try Store.readJSON(Datasets.folder(home).appendingPathComponent("\(saved.id).source"))
        check(loaded.map(\.id) == [saved.id] && loaded[0].name == "faq mix" && loaded[0].examples == report.examples && saved.sourceHash == SHA256.hex(faq.sha256)
              && source?["Kind"]?.string == "ai-gym-dataset-source" && source?["Files"]?.array?.first?["Mapping"] == faqMap.json
              && source?["Files"]?.array?.first?["Removed"] == faqRows.removedJSON && source?["Check"]?["Saved"]?.int == report.examples.count,
              "saving writes a loadable dataset and a source record with file hashes and mappings")
        rejects("a name that cannot be a file name is refused") { _ = try DatasetSources.save(root: home, name: "bad:name", sources: [(faq, faqMap, faqRows)], options: CheckOptions(), report: report) }
        let one = try DatasetSources.check([Example(entity: "a", messages: [Message(role: "user", content: "Q"), Message(role: "assistant", content: "A")]),
                                        Example(entity: "a", messages: [Message(role: "user", content: "Q2"), Message(role: "assistant", content: "A2")])], CheckOptions())
        check(DatasetSources.blocker(one)?.contains("entity") == true, "a result with one entity explains why it cannot be saved")
    }
}
