import AiGymCore
import Foundation

/// The same workflow scenarios as linux/tests/workflow_checks.py, against shared/tools/fake_openai_server.py.
enum WorkflowChecks {
    static func rejects(_ check: (Bool, String) -> Void, _ name: String, _ body: () throws -> Void) {
        do { try body(); check(false, "expected rejection: " + name) } catch { check(true, name) }
    }

    static func fakeServer(_ repo: URL, port: Int, model: String) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", repo.appendingPathComponent("shared/tools/fake_openai_server.py").path, "--port", String(port), "--model", model]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        _ = pipe.fileHandleForReading.availableData
        return process
    }

    static func run(repo: URL, check: (Bool, String) -> Void) throws {
        let v = Connections.validate
        check(try v("http://localhost:8080/v1") == "http://127.0.0.1:8080/", "localhost becomes 127.0.0.1 and /v1 is dropped")
        check(try v("http://[::1]:9000/") == "http://[::1]:9000/" && (try v("http://127.0.0.1:80/")) == "http://127.0.0.1/", "IPv6 loopback and default ports")
        for bad in ["http://example.com/", "http://192.168.1.4:8080/", "ftp://127.0.0.1/", "http://127.0.0.1/api", "http://u:p@127.0.0.1/", "http://[::ffff:127.0.0.1]/", "http://127.0.0.1/?x=1"] {
            rejects(check, "non-loopback or malformed address rejected: \(bad)") { _ = try v(bad) }
        }

        let ids = try Store.readJSON(repo.appendingPathComponent("shared/fixtures/managed-ids.json"))?.array ?? []
        check(!ids.isEmpty && ids.allSatisfy { Models.managedId(model: $0["Model"]!.string!, adapter: $0["Adapter"]?.string) == $0["Id"]?.string }, "managed connection ids match Windows")

        var spec = TrainingSpec(base: "/m", bundle: "/b", output: "/o")
        check(spec.serialize() == #"{"Base":"/m","Bundle":"/b","Output":"/o","Steps":20,"SequenceLength":512,"Rank":8,"LearningRate":0.0002,"Device":"cpu","Seed":3407,"CheckpointEvery":1}"#,
              "training config serializes like LocalTrainingSpec")
        spec.device = "cuda:0"; spec.deviceName = "GPU"
        check(spec.serialize().hasSuffix(#""Device":"cuda:0","Seed":3407,"CheckpointEvery":1,"DeviceName":"GPU"}"#), "DeviceName is written only for a GPU")
        check(TrainingSpec.validDevice("rocm:1") && TrainingSpec.validDevice("mps") && !TrainingSpec.validDevice("metal") && !TrainingSpec.validDevice("cuda:01"), "device names follow the shared rule")

        rejects(check, "an empty plan is rejected") { _ = try Lab.parsePlan(#"{"steps":[]}"#, finishReason: "stop") }
        rejects(check, "unknown tools are rejected") { _ = try Lab.parsePlan(#"{"steps":[{"tool":"shell.run","title":"x","arguments":{}}]}"#, finishReason: "stop") }
        rejects(check, "extra step keys are rejected") { _ = try Lab.parsePlan(#"{"steps":[{"tool":"model.check","title":"x","arguments":{},"extra":1}]}"#, finishReason: "stop") }
        rejects(check, "a cut-off plan is rejected") { _ = try Lab.parsePlan(#"{"steps":[{"tool":"model.check","title":"x","arguments":{}}]}"#, finishReason: "length") }
        check((try Lab.parsePlan("```json\n{\"steps\":[{\"tool\":\"model.check\",\"title\":\"x\",\"arguments\":{}}]}\n```", finishReason: "stop")).count == 1, "one json fence is accepted")

        let port = 18299
        let a1 = try fakeServer(repo, port: port, model: "fake-chat")
        let b1 = try fakeServer(repo, port: port + 1, model: "fake-chat-b")
        defer { a1.terminate(); b1.terminate() }
        var a = Connection(name: "Baseline", endpoint: "http://127.0.0.1:\(port)/", model: "fake-chat")
        let b = Connection(name: "Candidate", endpoint: try v("http://localhost:\(port + 1)/"), model: "fake-chat-b")
        let models = Connections.check(a, .models)
        check(models["State"]?.string == "Passed" && models["Models"] == .array(["fake-chat"]), "models check lists the served id")
        Connections.record(&a, Connections.check(a, .chat))
        check(a.lastCheck(.chat)?["State"]?.string == "Passed", "chat check passes")
        check(Connections.check(Connection(name: "x", endpoint: "http://127.0.0.1:18298/", model: "m"), .models)["State"]?.string == "Unreachable", "a closed port is reported as unreachable")
        try Connections.upsert(a)
        try Connections.upsert(b)
        let raw = try Store.read("ai-connections.json")?.array ?? []
        check(raw.compactMap { $0["Name"]?.string } == ["Baseline", "Candidate"] && raw.allSatisfy { $0["Secret"]?.string == "" }, "connections save in Windows shape without secrets")

        var text = ""
        let answer = try Connections.streamChat(a, key: "", [Message(role: "user", content: "Question 3")], maxTokens: 64) { text += $0 }
        check(text == "Answer 3" && answer.finishReason == "stop" && answer.observedModel == "fake-chat", "streamed answer excludes reasoning")

        let data = try Datasets.importJSONL(repo.appendingPathComponent("shared/fixtures/datasets/basic/input.jsonl"))
        try Datasets.save(data)
        let evidence = try Compare.run(data, baseline: a, candidate: b, cancelled: Cancellation()) { _, _ in }
        let held = Datasets.heldOut(data)
        let saved = try Store.readJSON(evidence.url)!
        let rows = saved["Rows"]?.array ?? []
        check(saved["State"]?.string == "Completed" && rows.count == 2 * data.examples.filter { held.contains($0.entity) }.count, "comparison completes with a row per side")
        check(rows.allSatisfy { $0["ExactMatch"]?.bool == true } && rows[0]["Prompt"]?.array != nil && rows[1]["Prompt"]?.isNull == true, "exact matches and baseline-only prompts")
        check(Compare.displayState(evidence.url, "Running") == "Interrupted", "a released lease reads as Interrupted")
        check(FileManager.default.fileExists(atPath: evidence.url.path + ".lease"), "the lease file stays beside the evidence")

        let run = try Lab.propose("Check my dataset", agent: a, dataset: data, cancelled: Cancellation())
        check(run.state == "AwaitingReview" && run.steps.compactMap { $0["Tool"]?.string } == ["dataset.inspect", "dataset.quality", "model.prompt"], "planning returns reviewed steps")
        let stepIds = run.steps.compactMap { $0["Id"]?.string }
        rejects(check, "steps cannot run out of order") { try Lab.execute(run, stepId: stepIds[1], approved: true, cancelled: Cancellation()) { _ in } }
        try Lab.execute(run, stepId: stepIds[0], approved: false, cancelled: Cancellation()) { _ in }
        check(run.steps[0]["State"]?.string == "AwaitingReview", "an unapproved step does not run")
        for id in stepIds { try Lab.execute(run, stepId: id, approved: true, cancelled: Cancellation()) { _ in } }
        let output = try JSONParser.parse(run.steps[2]["Result"]?["Data"]?.string ?? "{}")["Output"]?.string
        check(run.state == "Completed" && output == "Answer 7", "approved steps run in order and complete")
        let reloaded = Lab.loadAll().first
        check(reloaded?.id == run.id && reloaded?.steps.first?["State"]?.string == "Completed", "experiment reloads from disk")

        let folder = Training.folder("6b1f1e5e-1111-4222-8333-444455556666")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"state": "Interrupted", "step": 4}"#.utf8).write(to: folder.appendingPathComponent("status.json"))
        try Data([#"{"event": "optimizer", "step": 1, "loss": 2.0, "elapsedSeconds": 1}"#, #"{"event": "optimizer", "step": 1, "loss": 1.9, "elapsedSeconds": 1.5}"#,
                  #"{"event": "validation", "step": 2, "evaluationLoss": 1.7}"#, #"{"event": "optimizer", "step": 2, "loss": 1.5, "elapsedSeconds": 3}"#].joined(separator: "\n").utf8)
            .write(to: folder.appendingPathComponent("events.jsonl"))
        try Data(#""/usr/bin/python3""#.utf8).write(to: folder.appendingPathComponent("python.json"))
        let e = Training.evidence(folder.lastPathComponent)
        check(e.metrics.map(\.step) == [1, 2] && e.metrics.map(\.loss) == [1.9, 1.5] && e.validations.map(\.loss) == [1.7], "loss points keep the last value per step")
        check(Training.resumable(folder.lastPathComponent) && Training.listRuns().first?.shownState == "Paused", "an interrupted run shows Paused and can resume")
        check(Brand.palettes.count == 5 && Brand.poses.count == 30 && FileManager.default.fileExists(atPath: Brand.momentURL("training.state.Interrupted").path), "palettes and Scope poses load from shared/brand")
    }
}
