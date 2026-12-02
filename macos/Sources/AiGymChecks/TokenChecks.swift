import AiGymCore
import Foundation

/// "Length in tokens" in the check step (the token card of windows/src/AiGym/MainWindow.GymAddDataset.cs and DatasetTokens.cs):
/// counting runs Count-Tokens.py with Training lab's Python and base model, the chart and numbers follow the training length,
/// longer conversations can be left out, and the source record says so. A shell script stands in for Python.
enum TokenChecks {
    static func run(repo: URL, scratch base: URL, check: (Bool, String) -> Void) throws {
        let scratch = base.appendingPathComponent("tokens")
        let fm = FileManager.default
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)

        let lengths = TokenLengths([5, 1, 9, 3])
        check(lengths.median == 5 && lengths.percentile95 == 9 && lengths.longest == 9 && lengths.over(4) == 2 && lengths.histogram(3) == [1, 2, 1]
              && TokenLengths([]).median == 0 && TokenLengths([]).histogram(2) == [0, 0], "tokens: median, 95th percentile, longest and histogram as Windows computes them")
        check(DatasetTokens.trainingLengths == [512, 1024, 2048, 4096] && AddDatasetSession.tokenLengthTitles == ["512 tokens", "1,024 tokens", "2,048 tokens", "4,096 tokens"]
              && DatasetTokens.script.lastPathComponent == "Count-Tokens.py" && fm.fileExists(atPath: repo.appendingPathComponent("shared/runtime/Count-Tokens.py").path), "tokens: the training lengths Training lab offers, and Count-Tokens.py is found")

        // A stand-in for Python: the n-th conversation is n × 10 tokens long. Arguments are those Count-Tokens.py takes.
        let python = scratch.appendingPathComponent("python3")
        try Data("""
        #!/bin/sh
        while [ $# -gt 0 ]; do case "$1" in --input) in="$2"; shift;; --output) out="$2"; shift;; --base) base="$2"; shift;; esac; shift; done
        if [ -f "$base/fail" ]; then echo "first line" >&2; echo "the tokenizer could not be loaded" >&2; exit 1; fi
        awk 'BEGIN { printf "{\\"counts\\":[" } { printf "%s%d", (NR > 1 ? "," : ""), NR * 10 } END { print "]}" }' "$in" > "$out"

        """.utf8).write(to: python)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        let model = scratch.appendingPathComponent("Qwen2.5-0.5B-Instruct")
        try fm.createDirectory(at: model, withIntermediateDirectories: true)

        func refused(_ body: () throws -> Void) -> String? { do { try body(); return nil } catch { return AddDatasetSession.describe(error) } }
        check(refused { _ = try DatasetTokens.count(python: "", baseModel: model.path, examples: []) } == "Set up Python in Training lab first; token counting uses the same Python as training."
              && refused { _ = try DatasetTokens.count(python: python.path, baseModel: scratch.appendingPathComponent("missing").path, examples: []) }
                == "Choose a local Transformers base model in Training lab first; tokens are counted with its tokenizer.", "tokens: counting needs Training lab's Python and base model")

        let folder = repo.appendingPathComponent("shared/fixtures/sources/sample-seed")
        let file = try Store.readJSON(folder.appendingPathComponent("expected.json"))?["file"]?.string ?? ""
        var session = AddDatasetSession()
        session.add(AddDatasetSession.load([folder.appendingPathComponent(file)]).items)
        func run(_ job: AddDatasetSession.CheckJob?) { if let job { session.finish(job, job.perform()) } }
        run(session.startCheck())
        check(session.tokens == nil && session.tokenStats == AddDatasetSession.tokenIntro && session.tokenBars == nil && session.longLeftOut == nil && session.canCountTokens,
              "tokens: before counting the card explains why lengths matter")

        let job = session.countTokens(python: python.path, baseModel: model.path + "/")!
        check(session.countingTokens && !session.canCountTokens && session.countTokens(python: python.path, baseModel: model.path) == nil
              && session.tokenStats == "Counting tokens for 303 conversations…", "tokens: one count at a time, saying how many conversations it counts")
        run(session.finish(job, job.perform()))
        check(session.tokens?.counts.count == 303 && session.tokenizerName == "Qwen2.5-0.5B-Instruct"
              && session.tokenStats == "Counted with Qwen2.5-0.5B-Instruct's tokenizer. Median 1,520 · 95th percentile 2,880 · longest 3,030 tokens. 99 conversations are over 2,048 tokens and would stop a run of that length.",
              "tokens: the count shows the median, 95th percentile and longest, and how many are over the training length")
        let bars = session.tokenBars ?? []
        check(bars.count == 24 && bars.map(\.count).reduce(0, +) == 303 && !bars[0].over && bars[23].over && bars.firstIndex(where: \.over) == 17
              && session.tokenBarsLabel == "Token lengths of 303 conversations; 99 are over 2048 tokens", "tokens: 24 bars, the ones past the training length marked")
        check(session.longLeftOut == TokenLimit(limit: 2048, leftOut: 99, tokenizer: "Qwen2.5-0.5B-Instruct") && session.report?.converted == 204
              && session.checkRows.contains { $0.label == "Longer than 2,048 tokens, left out" && $0.value == "99" },
              "tokens: longer conversations are left out before the check, and the check says how many")

        run(session.chooseTokenLength(0))
        check(session.longLeftOut?.leftOut == 252 && session.report?.converted == 51 && session.tokenStats.hasSuffix("252 conversations are over 512 tokens and would stop a run of that length."),
              "tokens: another training length checks again")
        run(session.setLeaveLong(false))
        check(session.longLeftOut == nil && session.report?.converted == 303 && !session.checkRows.contains { $0.label.hasPrefix("Longer than") }, "tokens: leaving out can be turned off")
        run(session.setLeaveLong(true))
        run(session.chooseTokenLength(3))
        check(session.tokenStats.hasSuffix("All fit in 4,096 tokens.") && session.longLeftOut?.leftOut == 0, "tokens: when everything fits, the card says so")
        run(session.chooseTokenLength(2))
        session.name = "token sample"
        let saved = session.save(root: scratch)
        let record = try Store.readJSON(scratch.appendingPathComponent("datasets/\(saved?.id ?? "").source"))
        check(saved != nil && record?["Tokens"] == .object([("Limit", .int(2048)), ("LeftOut", .int(99)), ("Tokenizer", .string("Qwen2.5-0.5B-Instruct"))]),
              "tokens: the source record keeps the limit, how many were left out and the tokenizer")

        // A changed mapping makes the counts stale; a failed count says why.
        session.back()
        if let convert = session.setEntity(nil) { session.finish(convert, convert.perform()) }
        if let convert = session.edit({ $0.systemPrompt = "Answer briefly." }) { session.finish(convert, convert.perform()) }
        run(session.startCheck())
        check(session.tokens == nil && session.longLeftOut == nil && session.tokenStats == "The mapping changed since tokens were counted. Count them again.",
              "tokens: changing the mapping asks for a new count")
        try Data().write(to: model.appendingPathComponent("fail"))
        let failing = session.countTokens(python: python.path, baseModel: model.path)!
        check(session.finish(failing, failing.perform()) == nil && !session.countingTokens && session.tokens == nil
              && session.tokenStats == "Tokens could not be counted. the tokenizer could not be loaded", "tokens: a failed count shows Python's last line")
    }
}
