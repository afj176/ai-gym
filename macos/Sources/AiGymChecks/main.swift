import AiGymCore
import Foundation

// Contract checks for the macOS client: `swift run AiGymChecks [repo root]`.
// Every dataset case in shared/fixtures was produced by the Windows reference.
if try Measure.run(CommandLine.arguments) { exit(0) }
let repo = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : FileManager.default.currentDirectoryPath + "/..")
let fixtures = repo.appendingPathComponent("shared/fixtures/datasets")
var checks = 0
setvbuf(stdout, nil, _IONBF, 0)

var failures = 0
func check(_ ok: Bool, _ name: String) {
    // Every failure is reported before the run fails, so one run on a Mac shows all of them.
    guard ok else { print("FAIL " + name); fflush(nil); failures += 1; return }
    print("PASS " + name)
    checks += 1
}

func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("aigym-checks-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
setenv("AIGYM_DATA_HOME", scratch.path, 1)
defer { try? FileManager.default.removeItem(at: scratch) }

check(SHA256.hex("abc") == "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD", "hash is upper-case SHA-256")
check(SHA256.hex(String(repeating: "a", count: 1000)) == "41EDECE42D63E8D9BF515A9BA6932E1C20CBC9F5A5D134645ADB5DB1B9737EA3", "hash crosses block boundaries")

let cases = try FileManager.default.contentsOfDirectory(at: fixtures, includingPropertiesForKeys: nil)
    .filter { $0.lastPathComponent != "invalid" && $0.hasDirectoryPath }.sorted { $0.path < $1.path }
check(cases.count >= 4, "shared dataset fixtures are present")
for folder in cases {
    let name = folder.lastPathComponent
    guard let expected = try Store.readJSON(folder.appendingPathComponent("expected.json")) else { check(false, "\(name): expected.json"); continue }
    let data = try Datasets.importJSONL(folder.appendingPathComponent("input.jsonl"))
    check(data.sourceHash == expected["sourceHash"]?.string, "\(name): source hash matches Windows")
    check(data.contentHash == expected["contentHash"]?.string, "\(name): content hash matches Windows")
    check(data.examples.count == expected["examples"]?.int && data.entities == expected["entities"]?.int, "\(name): example and entity counts")
    let held = Datasets.heldOut(data)
    check(held.sorted() == (expected["heldOut"]?.array ?? []).compactMap(\.string).sorted(), "\(name): held-out entities match Windows")
    let train = Datasets.bundleLines(data, held: held, evaluation: false)
    let evaluation = Datasets.bundleLines(data, held: held, evaluation: true)
    check(Data(train.utf8) == (try Data(contentsOf: folder.appendingPathComponent("train.jsonl"))), "\(name): train.jsonl bytes match Windows")
    check(Data(evaluation.utf8) == (try Data(contentsOf: folder.appendingPathComponent("evaluation.jsonl"))), "\(name): evaluation.jsonl bytes match Windows")
    let windowsText = text(folder.appendingPathComponent("dataset.json")).replacingOccurrences(of: "\r\n", with: "\n")
    let saved = try Datasets.fromJSON(try JSONParser.parse(windowsText))
    try Datasets.validate(saved)
    check(saved.examples == data.examples, "\(name): Windows-saved dataset loads and validates")
    check(NetJSON.write(saved.json, indent: true) == windowsText, "\(name): saving writes the same JSON Windows writes")
    let bundle = try Datasets.export(data, to: scratch.appendingPathComponent("bundle-\(name)"))
    let manifest = try Datasets.verifyBundle(bundle)
    check(manifest["Examples"] == expected["manifestExamples"], "\(name): manifest provenance matches Windows")
    check(manifest["Files"]?["TrainSha256"]?.string == expected["trainSha256"]?.string && manifest["Files"]?["EvaluationSha256"]?.string == expected["evaluationSha256"]?.string,
          "\(name): manifest file hashes match Windows")
}
for bad in try FileManager.default.contentsOfDirectory(at: fixtures.appendingPathComponent("invalid"), includingPropertiesForKeys: nil).sorted(by: { $0.path < $1.path }) {
    do { _ = try Datasets.importJSONL(bad); check(false, "invalid \(bad.lastPathComponent) was accepted") }
    catch is DatasetError { check(true, "invalid \(bad.deletingPathExtension().lastPathComponent) rejected") }
}
let basic = try Datasets.importJSONL(cases[0].appendingPathComponent("input.jsonl"))
try Datasets.save(basic)
try Data("{ not json".utf8).write(to: Datasets.folder().appendingPathComponent("broken.json"))
let loaded = Datasets.load()
check(loaded.datasets.map(\.id) == [basic.id] && loaded.skipped.map(\.file) == ["broken.json"], "unreadable files are skipped with a reason")
do { try Datasets.export(basic, to: scratch.appendingPathComponent("bundle-\(cases[0].lastPathComponent)")); check(false, "overwrite") }
catch is DatasetError { check(true, "existing bundle cannot be overwritten") }

try WorkflowChecks.run(repo: repo, check: check)
try SourceChecks.run(repo: repo, check: check)
try LargeDataChecks.run(scratch: scratch, check: check)
try ParquetChecks.run(repo: repo, scratch: scratch, check: check)
try AddDatasetChecks.run(repo: repo, scratch: scratch, check: check)
try TokenChecks.run(repo: repo, scratch: scratch, check: check)
try SourceNetChecks.run(scratch: scratch, check: check)
try EnrichChecks.run(repo: repo, scratch: scratch, check: check)
try AutopilotChecks.run(scratch: scratch, check: check)
try HeldOutChecks.run(scratch: scratch, check: check)
try ModelRuntimeChecks.run(repo: repo, scratch: scratch, check: check)
try UseInCompareChecks.run(check: check)
try ParityBChecks.run(repo: repo, scratch: scratch, check: check) // Datasets, Training lab and Compare parity (section B)
try ModelLibraryChecks.run(scratch: scratch, check: check)
try ShellChecks.run(repo: repo, scratch: scratch, check: check)
if failures > 0 { print("\(failures) macOS core checks FAILED, \(checks) passed"); exit(1) }
print("\(checks) macOS core checks passed")
