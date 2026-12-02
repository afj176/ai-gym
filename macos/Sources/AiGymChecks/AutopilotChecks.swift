import AiGymCore
import Foundation

/// Autopilot in Agent lab against canned Hugging Face answers and a scripted planning model, so no network is used. Ports the
/// Autopilot parts of windows/tests/AiGym.LabChecks/Program.cs, and checks that hub.import goes through the Add dataset session.
enum AutopilotChecks {
    typealias Answers = [String: (status: Int, body: Data, location: String?)]

    static let main = SourceNetChecks.main, parquet = SourceNetChecks.parquet

    /// Review answers for another dataset with the given first rows. Its files are never answered, so downloading would fail.
    static func dataset(_ id: String, gated: String = "false", firstRows: String) -> Answers {
        let escaped = SourceWeb.escape(id)
        let file = "{\"dataset\":\"\(id)\",\"config\":\"default\",\"split\":\"train\",\"url\":\"https://huggingface.co/datasets/\(id)/resolve/refs%2Fconvert%2Fparquet/default/train/0000.parquet\",\"size\":10}"
        return [
            "https://huggingface.co/api/datasets/\(id)": SourceNetChecks.json("{\"id\":\"\(id)\",\"sha\":\"\(main)\",\"gated\":\(gated),\"tags\":[\"license:mit\"]}"),
            "https://huggingface.co/api/datasets/\(id)/revision/refs%2Fconvert%2Fparquet": SourceNetChecks.json("{\"sha\":\"\(parquet)\"}"),
            "https://datasets-server.huggingface.co/parquet?dataset=\(escaped)": SourceNetChecks.json("{\"parquet_files\":[\(file)]}"),
            "https://datasets-server.huggingface.co/size?dataset=\(escaped)": SourceNetChecks.json("{\"size\":{\"splits\":[{\"config\":\"default\",\"split\":\"train\",\"num_rows\":5,\"num_bytes_parquet_files\":10}]}}"),
            "https://datasets-server.huggingface.co/first-rows?dataset=\(escaped)&config=default&split=train": SourceNetChecks.json(firstRows),
        ]
    }

    static func refusal(_ body: () throws -> Void) -> String? { SourceNetChecks.refused(body) }

    static func run(scratch: URL, check: (Bool, String) -> Void) throws {
        var answers = SourceNetChecks.hubAnswers()
        answers.merge(dataset("acme/odd", firstRows: "{\"features\":[{\"name\":\"x\",\"type\":{\"dtype\":\"int64\"}},{\"name\":\"y\",\"type\":{\"dtype\":\"int64\"}}],\"rows\":[{\"row\":{\"x\":1,\"y\":2}},{\"row\":{\"x\":3,\"y\":4}}]}")) { $1 }
        answers.merge(dataset("acme/locked", gated: "\"manual\"", firstRows: "{\"features\":[],\"rows\":[]}")) { $1 }
        let web = SourceNetChecks.FakeWeb(answers, missing: 404)
        let client = HubDatasetClient(token: { "" }, transport: web)
        let id = SourceNetChecks.id
        let root = scratch.appendingPathComponent("autopilot")

        // The tools on their own.
        let search = try Autopilot.search(client, query: "  support chats ")
        let results = search.data["results"]?.array ?? []
        check(results.count == 1 && results[0]["dataset"]?.string == id && results[0]["license"]?.string == "mit" && results[0]["rows"]?.string == "1K<n<10K"
              && search.data["query"]?.string == "support chats" && search.summary == "1 open datasets for \"support chats\", most downloaded first: \(id).",
              "autopilot: search returns the most downloaded open matches and leaves gated ones out")
        if case let .search(query, found) = search.show { check(query == "support chats" && found.map(\.id) == [id], "autopilot: the search is handed to the screen as typed, with its results") }
        else { check(false, "autopilot: the search is handed to the screen") }
        check(refusal { _ = try Autopilot.search(client, query: "x") } == "Search for 2–200 characters.", "autopilot: a search of fewer than 2 characters is refused")

        let review = try Autopilot.review(client, dataset: id)
        let samples = review.data["sampleRows"]?.array ?? []
        check(review.summary == "\(id): 2 splits, first is train with 250 rows; licence cc-by-nc-4.0; columns question, answer, turns."
              && review.data["commit"]?.string == main && review.data["splits"]?.array?.map { $0["split"]?.string ?? "" } == ["train", "test"]
              && review.data["columns"]?.array?.map { $0["type"]?.string ?? "" } == ["string", "string", "list"] && samples.count == 2 && samples[1]["answer"]?.string == "Answer\nwith a second line",
              "autopilot: review gives licence, commit, splits, column types and the first rows")
        check(!web.requests.contains { $0.url.contains("/resolve/") }, "autopilot: search and review download nothing")
        check(refusal { _ = try Autopilot.review(client, dataset: "acme/locked") } == "acme/locked is gated. Accept its terms on Hugging Face and add a read token, or add it yourself from Datasets."
              && refusal { _ = try Autopilot.importSplit(client, root: scratch.appendingPathComponent("autopilot"), dataset: "acme/locked", split: "train", keep: 100) }
                == "acme/locked is gated. Add it yourself from Datasets after accepting its terms.", "autopilot: a gated dataset needs setup and is not opened")

        // Import refuses before reading when the preview's columns are not recognised.
        let before = web.requests.count
        check(refusal { _ = try Autopilot.importSplit(client, root: root, dataset: "acme/odd", split: "train", keep: 100) }
                == "The columns of acme/odd were not recognised (x, y), so nothing was downloaded. Add it from Datasets and map the columns yourself."
              && !web.requests[before...].contains { $0.url.contains("/resolve/") }, "autopilot: unrecognised columns are refused from the preview, before anything is downloaded")
        check(refusal { _ = try Autopilot.importSplit(client, root: root, dataset: id, split: "validation", keep: 100) } == "\(id) has no split called validation. It has: train, test."
              && refusal { _ = try Autopilot.importSplit(client, root: root, dataset: id, split: "train", keep: 1) } == "Keep between 2 and 1,000,000 conversations.",
              "autopilot: an unknown split or a size out of range is refused")

        var progress: [(String, Int?, Int?)] = []
        let imported = try Autopilot.importSplit(client, root: root, dataset: id, split: "TRAIN", keep: 100) { progress.append(($0, $1, $2)) }
        let saved = Datasets.load(root: root).datasets
        let record = try Store.readJSON(Datasets.folder(root).appendingPathComponent("\(saved.first?.id ?? "").source"))
        check(saved.count == 1 && saved[0].name == "support-chats" && saved[0].examples.count == 100 && imported.data["saved"]?.int == 100 && imported.data["rows"]?.int == 250
              && imported.data["shape"]?.string == SourceShapes.promptResponse && imported.data["datasetId"]?.string == saved[0].id,
              "autopilot: import downloads the split, maps it as detected, keeps the size asked for and saves a new dataset")
        check(record?["Files"]?.array?.first?["Format"]?.string == "Parquet" && record?["Files"]?.array?.first?["Origin"]?.string
                == "Hugging Face · \(id) · default/train · commit \(parquet) (Parquet copy of \(main)) · added by Autopilot"
              && record?["Check"]?["Keep"]?.int == 100 && record?["Check"]?["Seed"]?.string == "42",
              "autopilot: the saved record is the one Add dataset writes, with seed 42, and its origin says Autopilot added it")
        let kib = Int(SourceNetChecks.trainBytes >> 10)
        check(progress.first?.0 == "Downloading" && progress.first?.2 == kib && progress.filter { $0.0 == "Downloading" }.allSatisfy { ($0.1 ?? -1) <= kib }
              && progress.last?.0 == "Reading and mapping the rows" && progress.last?.1 == nil, "autopilot: import reports KiB downloaded of KiB to fetch, then reading")
        check(imported.summary.hasPrefix("Saved 100 conversations as support-chats (Prompt + response, entity ") && imported.summary.hasSuffix("It is not approved for export: review it in Datasets first."),
              "autopilot: the import summary says the dataset is not approved for export")

        // The Add dataset screen shows what each step did.
        var session = AddDatasetSession(hub: client)
        session.showAutopilot(search.show)
        check(session.source == .hub && session.hub.query == "support chats" && session.hub.results.map(\.id) == [id] && session.hub.opened == nil
              && session.hub.status == "Autopilot searched for \"support chats\": 1 open dataset, most downloaded first.", "autopilot: the search shows on the Hugging Face panel")
        session.showAutopilot(review.show)
        check(session.hub.opened?.id == id && session.hub.opened?.downloads == 1234 && session.hub.review?.revision == main && session.hub.previewGrid.columns == ["question", "answer", "turns"]
              && session.hub.previewNote == "First 2 rows, served by the Hub's dataset viewer. Nothing has been downloaded." && session.hub.canRead && !session.hub.reading,
              "autopilot: the review shows on the panel with its first rows, and nothing is read until asked")

        // Agent lab: the tools are registered, plans may carry comments, and steps run one at a time after review.
        check(Lab.tools.map(\.id) == ["hub.search", "hub.review", "hub.import", "capability.request", "model.check", "model.prompt", "dataset.inspect", "dataset.quality"]
              && Lab.instruction.contains("use hub.search, then hub.review on one result, then hub.import"), "autopilot: hub.search, hub.review and hub.import are offered to the planning model")
        let commented = """
        ```json
        {"steps": [ // find one
          {"tool": "hub.search", "title": "Search", "arguments": {"query": "support chats"}}, /* look it over */
          {"tool": "hub.review", "title": "Review", "arguments": {"dataset": "best // match"},},
          {"tool": "hub.import", "title": "Import", "arguments": {"dataset": "best_match", "split": "train", "keep": 100}},
        ]}
        ```
        """
        let steps = try Lab.parsePlan(commented, finishReason: "stop")
        check(steps.count == 3 && steps[1]["Arguments"]?.string == "{\"dataset\":\"best // match\"}", "autopilot: comments and trailing commas in a plan are skipped, not inside strings")
        WorkflowChecks.rejects(check, "autopilot: an unterminated comment is still invalid") { _ = try Lab.parsePlan("{\"steps\":[]} /* open", finishReason: "stop") }

        Lab.hubClient = { client }
        var shown: [AutopilotShow] = []
        Lab.show = { shown.append($0) }
        defer { Lab.hubClient = { HubDatasetClient() }; Lab.show = nil }
        let agent = Connection(name: "Planner", endpoint: "http://127.0.0.1:18312/", model: "planner")
        let run = try Lab.create("Find and add a support dataset", agent: agent, dataset: nil, steps: steps)
        func stepId(_ i: Int) -> String { run.steps[i]["Id"]?.string ?? "" }
        let firstId = stepId(0)
        try Lab.execute(run, stepId: firstId, approved: true, cancelled: Cancellation()) { _ in }
        check(run.steps[0]["State"]?.string == "Completed" && run.steps[0]["Result"]?["Kind"]?.string == "hub-search" && run.state == "AwaitingReview" && shown.count == 1,
              "autopilot: an approved search runs, completes and is shown")

        // The planning model rewrites the remaining steps from the result; one retry when it changes the tools.
        var requests: [[Message]] = []
        var replies = [
            "{\"steps\":[{\"tool\":\"model.check\",\"title\":\"Check\",\"arguments\":{}}]}",
            "{\"steps\":[{\"tool\":\"hub.review\",\"title\":\"Review \(id)\",\"arguments\":{\"dataset\":\"\(id)\"}},{\"tool\":\"hub.import\",\"title\":\"Import\",\"arguments\":{\"dataset\":\"\(id)\",\"split\":\"train\",\"keep\":100}}]}",
        ]
        let scripted: Lab.PlanAsk = { messages, _ in requests.append(messages); return (replies.removeFirst(), "stop") }
        let refined = try Lab.refine(run, after: firstId, cancelled: Cancellation(), ask: scripted)
        let user = try JSONParser.parse(requests.first?[1].content ?? "{}")
        let retry = try JSONParser.parse(requests.last?[1].content ?? "{}")
        check(refined == true && requests.count == 2 && run.steps.count == 3 && stepId(0) == firstId && run.steps[1]["Arguments"]?.string == "{\"dataset\":\"\(id)\"}"
              && run.steps.dropFirst().allSatisfy { $0["State"]?.string == "Ready" } && run.state == "AwaitingReview",
              "autopilot: remaining steps are replaced from a result after one retry; finished steps stay and new ones wait for review")
        check(requests[0][0].content == Lab.refineInstruction && user["Finished"]?.array?.first?["tool"]?.string == "hub.search" && user["Remaining"]?.array?.count == 2
              && user["Problem"]?.isNull == true && retry["Problem"]?.string == "The remaining steps must use exactly these tools in this order: hub.review, hub.import. You returned: model.check.",
              "autopilot: the planning model gets the finished results and remaining steps, and the reason when asked again")
        check(run.events.last?["Kind"]?.string == "Progress" && run.events.last?["Message"]?.string == "The remaining steps were rewritten from this step's result. Review them before they run.",
              "autopilot: a Progress event records the rewrite")

        try Lab.execute(run, stepId: stepId(1), approved: true, cancelled: Cancellation()) { _ in }
        let reviewArgs = run.steps[2]["Arguments"]?.string
        replies = ["not a plan", "{\"steps\":[{\"tool\":\"hub.search\",\"title\":\"x\",\"arguments\":{\"query\":\"again\"}}]}"]
        requests = []
        check(try Lab.refine(run, after: stepId(1), cancelled: Cancellation(), ask: scripted) == false && requests.count == 2 && run.steps[2]["Arguments"]?.string == reviewArgs
              && run.events.last?["Message"]?.string == "The model could not fill in the remaining steps from this result, so they are unchanged. Check their arguments before approving.",
              "autopilot: after two unusable answers the remaining steps stay as they were")

        var saves: [Int] = []
        try Lab.execute(run, stepId: stepId(2), approved: true, cancelled: Cancellation()) { saves.append($0.events.count) }
        let result = run.steps[2]["Result"]
        let events = run.events.filter { $0["Kind"]?.string == "Progress" && $0["StepId"]?.string == stepId(2) }
        check(run.steps.allSatisfy { $0["State"]?.string == "Completed" } && run.state == "AwaitingReview" && result?["RequiresReview"]?.bool == true
              && result?["Qualification"]?.string == Autopilot.importQualification && result?["Kind"]?.string == "hub-import",
              "autopilot: an import completes but leaves the experiment waiting for the user's review")
        check(events.contains { $0["Message"]?.string == "Downloading" && $0["Total"]?.int == kib } && events.contains { $0["Message"]?.string == "Reading and mapping the rows" } && saves.count >= 3,
              "autopilot: import progress is recorded as events with KiB downloaded and expected")
        if case let .imported(dataset, _, _)? = shown.last {
            check(Datasets.load().datasets.contains { $0.id == dataset.id } && Datasets.recentBundles().isEmpty && shown.count == 3,
                  "autopilot: the saved dataset is shown, and nothing is exported or approved")
        } else { check(false, "autopilot: the saved dataset is shown") }
        check(try Lab.refine(run, after: stepId(2), cancelled: Cancellation(), ask: scripted) == nil, "autopilot: only search and review results rewrite later steps")

        // A step that has started is never rewritten.
        let later = try Lab.create("Order", agent: agent, dataset: nil, steps: try Lab.parsePlan("{\"steps\":[{\"tool\":\"hub.search\",\"title\":\"a\",\"arguments\":{\"query\":\"support chats\"}},{\"tool\":\"hub.review\",\"title\":\"b\",\"arguments\":{\"dataset\":\"x\"}}]}", finishReason: "stop"))
        var items = later.steps
        items[1] = items[1].setting("State", "Running")
        later.data = later.data.setting("Steps", .array(items))
        WorkflowChecks.rejects(check, "autopilot: a step that has started is never rewritten") { try Lab.replaceRemaining(later, steps) }
        check(Lab.feedsLaterSteps == ["hub.search", "hub.review"], "autopilot: only search and review feed later steps")
        Lab.remove(later)
        Lab.remove(run)
    }
}
