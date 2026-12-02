import AiGymCore
import Foundation

/// "Use in Compare": offered only while this session serves the model and its chat check passed, and it hands that
/// connection to Compare models as the candidate. A sleeping process stands in for the model server.
enum UseInCompareChecks {
    static func run(check: (Bool, String) -> Void) throws {
        let model = LocalModel(name: "tiny", path: "/models/tiny.gguf", format: "GGUF", task: "Chat", note: "llama.cpp", size: 1)
        func connection(_ state: String?) -> Connection {
            var c = Connection(id: "11111111-2222-3333-4444-555555555555", name: "tiny", endpoint: "http://127.0.0.1:18210/", model: "aigym-chat-abc", managedCapability: 1)
            if let state { c.checks = [.object([("Capability", 1), ("State", .string(state)), ("Detail", "")])] }
            return c
        }
        func sleeper() throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: FileManager.default.isExecutableFile(atPath: "/bin/sleep") ? "/bin/sleep" : "/usr/bin/sleep")
            process.arguments = ["30"]
            try process.run()
            return process
        }

        let serving = Serving()
        check(UseInCompare.candidate(serving, modelPath: model.path) == nil && UseInCompare.candidate(nil) == nil, "Use in Compare is not offered for a model that is not running")

        let failed = ModelServer(model: model, connection: connection("Failed"), process: try sleeper(), adapter: nil)
        serving.adopt(failed)
        check(UseInCompare.candidate(serving, modelPath: model.path) == nil && UseInCompare.candidate(failed) == nil, "Use in Compare is not offered when the chat check failed")
        serving.stop(failed)

        let unchecked = ModelServer(model: model, connection: connection(nil), process: try sleeper(), adapter: nil)
        serving.adopt(unchecked)
        check(UseInCompare.candidate(unchecked) == nil, "Use in Compare is not offered before a chat check")
        serving.stop(unchecked)

        let passing = ModelServer(model: model, connection: connection("Passed"), process: try sleeper(), adapter: nil)
        serving.adopt(passing)
        let wanted = UseInCompare.candidate(serving, modelPath: model.path)
        check(wanted == passing.connection.id && UseInCompare.candidate(passing) == wanted, "a running model whose chat check passed offers Use in Compare")
        check(UseInCompare.candidate(serving, modelPath: model.path, adapter: "/runs/x/adapter") == nil, "the offer belongs to the exact model and adapter being served")

        let other = Connection(id: "aaaaaaaa-0000-0000-0000-000000000000", name: "other", endpoint: "http://127.0.0.1:8080/", model: "m")
        let saved = [other, passing.connection]
        let opened = UseInCompare.open(wanted!, baseline: passing.connection.id, connections: saved)
        check(opened?.candidate == passing.connection.id && opened?.baseline == other.id, "Use in Compare opens Compare with that connection as the candidate, moving the baseline off it")
        check(UseInCompare.open(wanted!, baseline: other.id, connections: saved).map { $0.baseline == other.id && $0.candidate == wanted } == true,
              "an existing different baseline is kept")
        check(UseInCompare.open(wanted!, baseline: other.id, connections: [other]) == nil, "a connection that is no longer saved is not handed over")

        serving.stop(passing)
        check(UseInCompare.candidate(serving, modelPath: model.path) == nil && UseInCompare.candidate(passing) == nil, "Use in Compare is gone once the server stops")
        check(UseInCompare.note == "Use in Compare opens Compare models with this model as the candidate. Nothing is sent until you start the comparison.", "the Running note matches Windows")
    }
}
