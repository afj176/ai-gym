import AiGymCore
import Foundation

/// Peak memory and time of a large CSV from opening to saving, and of loading or importing the result:
///     AiGymChecks --measure <folder> <rows> <characters per row> [messages]
///     AiGymChecks --measure-load <folder>      (a second process, so its peak is its own)
///     AiGymChecks --measure-import <file.jsonl>
/// Capacity.openFactor and Capacity.loadFactor come from here.
enum Measure {
    static func peak() -> Int64 {
        var usage = rusage()
        #if canImport(Darwin)
        getrusage(RUSAGE_SELF, &usage)
        return Int64(usage.ru_maxrss)
        #else
        getrusage(__rusage_who_t(RUSAGE_SELF.rawValue), &usage)
        return Int64(usage.ru_maxrss) << 10
        #endif
    }

    static func run(_ arguments: [String]) throws -> Bool {
        guard arguments.count >= 3, arguments[1].hasPrefix("--measure") else { return false }
        let base = peak()
        var size: Int64 = 0
        func timed<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
            let started = Date()
            let value = try body()
            let used = peak() - base
            print("\(name): \(String(format: "%.1f", Date().timeIntervalSince(started))) s, peak \(used >> 20) MiB" + (size > 0 ? String(format: " (%.2f x)", Double(used) / Double(size)) : ""))
            return value
        }
        func length(_ path: String) -> Int64 { ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0 }

        if arguments[1] == "--measure-load" {
            let root = URL(fileURLWithPath: arguments[2])
            for file in (try? FileManager.default.contentsOfDirectory(atPath: Datasets.folder(root).path)) ?? [] where file.hasSuffix(".json") { size += length(Datasets.folder(root).path + "/" + file) }
            let loaded = timed("load") { Datasets.load(root: root) }
            print(loaded.datasets.map { "\($0.examples.count) conversations" } + loaded.skipped.map(\.reason))
            return true
        }
        if arguments[1] == "--measure-import" {
            size = length(arguments[2])
            let data = try timed("import") { try Datasets.importJSONL(URL(fileURLWithPath: arguments[2])) }
            print(data.examples.count)
            return true
        }
        let root = URL(fileURLWithPath: arguments[2]), rows = Int(arguments[3]) ?? 90_000, width = arguments.count > 4 ? Int(arguments[4]) ?? 1000 : 1000
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let messages = arguments.last == "messages"
        let csv = root.appendingPathComponent("measure-\(rows)-\(width).\(messages ? "jsonl" : "csv")")
        if !FileManager.default.fileExists(atPath: csv.path) {
            guard let out = fopen(csv.path, "wb") else { return true }
            if !messages { fputs("question,answer,topic\n", out) }
            let words = ["the", "order", "parcel", "refund", "account", "please", "thanks", "help", "with", "delivery"]
            for i in 0..<rows {
                var text = "", at = i
                while text.utf8.count < width { text += words[at % 10] + " "; at = (at * 31 + 7 + i) % 1_000_003 }
                if messages {
                    let user = "{\"role\":\"user\",\"content\":\"Question \(i), \(text.prefix(width * 3 / 10))\"}"
                    fputs("{\"entity\":\"topic-\(i % 1000)\",\"messages\":[\(user),{\"role\":\"assistant\",\"content\":\"Answer \(i), \(text.prefix(width * 7 / 10))\"}]}\n", out)
                    continue
                }
                fputs("\"Question \(i), \(text.prefix(width * 3 / 10))\",\"Answer \(i), \(text.prefix(width * 7 / 10))\",topic-\(i % 1000)\n", out)
            }
            fclose(out)
        }
        size = length(csv.path)
        print("\(csv.lastPathComponent): \(size >> 20) MiB, \(Capacity.size(Capacity.free())) free")
        let table = try timed("read") { try DatasetSources.read(csv) }
        let map = timed("profile and detect") { DatasetSources.detect(table, DatasetSources.profile(table)).mapping }
        let conversion = try timed("convert") { try DatasetSources.convert(table, map) }
        let options = CheckOptions(keep: Datasets.maxExamples)
        let report = try timed("check, all") { try DatasetSources.check(conversion.examples, options) }
        let small = try timed("check, 10,000") { try DatasetSources.check(conversion.examples, CheckOptions()) }
        let saved = try timed("save") { try DatasetSources.save(root: root, name: "measured", sources: [(table, map, conversion)], options: options, report: report) }
        _ = try timed("export") { try Datasets.export(saved, to: root.appendingPathComponent("bundle-\(saved.id)")) }
        print("\(table.rows.count) rows\(table.truncated ? ", cut short" : ""), \(conversion.examples.count) conversations, \(saved.examples.count) saved, \(small.examples.count) sampled, \(saved.entities) entities")
        return true
    }
}
