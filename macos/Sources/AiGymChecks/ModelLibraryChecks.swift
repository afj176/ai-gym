import AiGymCore
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// A loopback HTTP server answering each connection with the next canned reply, for connection-check wording.
final class StubServer: @unchecked Sendable {
    let fd: Int32
    private(set) var port = 0
    private var replies: [(Int, String)]
    private(set) var requests: [String] = []
    private let lock = NSLock()
    private var stopping = false
    private let ended = DispatchSemaphore(value: 0)

    init(_ replies: [(Int, String)]) {
        self.replies = replies
        #if canImport(Darwin)
        fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) } }
        _ = listen(fd, 8)
        _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        port = Int(UInt16(bigEndian: address.sin_port))
        Thread.detachNewThread { [self] in
            defer { ended.signal() }
            while true {
                // Waits in short turns: closing a socket another thread is accepting on does not reliably wake it.
                var waiting = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&waiting, 1, 10)
                if lock.withLock({ stopping }) { return }
                if ready <= 0 { continue }
                let client = accept(fd, nil, nil)
                if client < 0 { return }
                handle(client)
            }
        }
    }

    var endpoint: String { "http://127.0.0.1:\(port)/" }

    func handle(_ client: Int32) {
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = read(client, &buffer, buffer.count)
            if count <= 0 { break }
            data.append(contentsOf: buffer[0..<count])
            guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { continue }
            let head = String(decoding: data[..<end.lowerBound], as: UTF8.self)
            let length = head.split(separator: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
            if data.count - end.upperBound >= length { break }
        }
        lock.lock()
        requests.append(String(decoding: data.prefix(80), as: UTF8.self).components(separatedBy: "\r\n").first ?? "")
        let (status, body) = replies.isEmpty ? (500, "{}") : replies.removeFirst()
        lock.unlock()
        let response = "HTTP/1.1 \(status) X\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
        let bytes = Array(response.utf8)
        _ = bytes.withUnsafeBytes { write(client, $0.baseAddress, bytes.count) }
        close(client)
    }

    /// Closes the socket only once its thread has ended. Otherwise the next server can be given the same descriptor
    /// number while that thread is still about to accept on it, and this server answers the next one's request.
    func stop() {
        lock.withLock { stopping = true }
        if ended.wait(timeout: .now() + 10) == .success { close(fd) }
    }
}

/// Models & connections parity (MainWindow.ModelLibrary.cs, MainWindow.AiConnections.cs, ModelDiscovery.cs,
/// ModelLibraryPresentation.cs): library rows and filters, sort, startup stages, Running diagnostics, scan details
/// and model locations, and the connection editor.
enum ModelLibraryChecks {
    static func sleeper() throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: FileManager.default.isExecutableFile(atPath: "/bin/sleep") ? "/bin/sleep" : "/usr/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        return process
    }

    static func checked(_ capability: Int, _ state: String, at: String = "2026-12-01T10:00:00.0000000+00:00", models: [String]? = nil) -> JSON {
        .object([("Capability", .int(capability)), ("State", .string(state)), ("Detail", .string("detail \(capability)")), ("At", .verbatim(at)),
                 ("Models", models.map { .array($0.map { .string($0) }) } ?? .null)])
    }

    static func run(scratch: URL, check: (Bool, String) -> Void) throws {
        // Presentation (ModelLibraryPresentation.cs).
        check(ModelLibrary.friendlyName("bartowski/Llama-3.2-1B-Q8_0") == "Llama-3.2 · 1B" && ModelLibrary.quantization("Llama-3.2-1B-Q8_0") == "Q8_0",
              "library titles drop the quantization suffix and show the size as Windows does")
        check(ModelLibrary.friendlyName("Qwen2.5-7B-Instruct-UD-Q4_K_M") == "Qwen2.5-7B Instruct" && ModelLibrary.quantization("x-UD-IQ2_XS") == "IQ2_XS",
              "Instruct is spaced and UD- quantizations are recognised")
        check(ModelLibrary.size(1536) == "1,536 B" && ModelLibrary.size(3 << 29) == "1.5 GiB" && ModelLibrary.size(5 << 20) == "5.0 MiB", "sizes read as Windows' LocalModel.Size")

        // Library rows: chat models and saved chat connections, filter, sort (items 27 and 28).
        let big = LocalModel(name: "Big-7B-Q4_K_M", path: "/m/big.gguf", format: "GGUF", task: "Chat", note: "llama.cpp", size: 4 << 30)
        let small = LocalModel(name: "alpha-1B-Q8_0", path: "/m/alpha.gguf", format: "GGUF", task: "Chat", note: "llama.cpp", size: 1 << 30)
        let other = LocalModel(name: "embed-Q8_0", path: "/m/embed.gguf", format: "GGUF", task: "Inventory only", note: "Inventory only", size: 9 << 30)
        var manual = Connection(id: "aaaaaaaa-0000-0000-0000-000000000001", name: "My server", endpoint: "http://127.0.0.1:8080/", model: "qwen")
        manual.checks = [checked(0, "Passed", models: ["qwen", "llama"]), checked(1, "Passed", at: "2026-12-01T11:30:00.0000000+00:00")]
        var managed = Connection(id: "aaaaaaaa-0000-0000-0000-000000000002", name: "Big", endpoint: "http://127.0.0.1:18210/", model: "aigym-chat-1", managedCapability: 1)
        managed.checks = [checked(1, "Passed")]
        let embeddings = Connection(id: "aaaaaaaa-0000-0000-0000-000000000003", name: "Embed", endpoint: "http://127.0.0.1:9000/", model: "e", managedCapability: 2)
        let saved = [manual, managed, embeddings]
        let all = ModelLibrary.entries(models: [big, small, other], connections: saved, search: "", kind: 0, sort: 0, servers: [])
        check(all.map(\.id) == ["file:/m/alpha.gguf", "file:/m/big.gguf", "connection:" + manual.id, "connection:" + managed.id],
              "All resources lists chat models in suggested order, then saved chat connections")
        check(ModelLibrary.entries(models: [big, small], connections: saved, search: "", kind: 1, sort: 0, servers: []).allSatisfy { $0.file != nil }
              && ModelLibrary.entries(models: [big, small], connections: saved, search: "", kind: 2, sort: 0, servers: []).map(\.id) == ["connection:" + manual.id, "connection:" + managed.id],
              "Local weights and Connections filter the library by kind")
        check(ModelLibrary.entries(models: [big, small], connections: saved, search: "8080", kind: 0, sort: 0, servers: []).map(\.id) == ["connection:" + manual.id],
              "search matches a connection's name, model or address")
        check(ModelLibrary.entries(models: [small, big], connections: [], search: "", kind: 0, sort: 2, servers: []).map(\.id) == ["file:/m/big.gguf", "file:/m/alpha.gguf"]
              && ModelLibrary.entries(models: [big, small], connections: [], search: "", kind: 0, sort: 3, servers: []).map(\.id) == ["file:/m/alpha.gguf", "file:/m/big.gguf"]
              && ModelLibrary.entries(models: [big, small], connections: [], search: "", kind: 0, sort: 1, servers: []).map(\.id) == ["file:/m/alpha.gguf", "file:/m/big.gguf"],
              "sort by size (largest or smallest first) and by name")
        check(ModelLibrary.sorts == ["Suggested order", "Name", "Size · largest first", "Size · smallest first"] && ModelLibrary.kinds == ["All resources", "Local weights", "Connections"],
              "sort and kind choices use Windows' words")
        let manualRow = all[2], fileRow = all[1]
        check(manualRow.kind == "Saved server connection" && manualRow.task == "Chat" && manualRow.facts == manual.endpoint && manualRow.state.hasPrefix("Observed ")
              && manualRow.chatConnection == manual.id && all[3].chatConnection == nil,
              "a connection row is dated, and a managed connection is offered for Compare only while this session serves it")
        check(fileRow.title == "Big · 7B" && fileRow.kind == "Local model · GGUF" && fileRow.facts == "4.0 GiB · GGUF · Q4_K_M" && fileRow.state == "Stopped · check on start",
              "a model row shows its title, kind, facts and state")
        check(ModelLibrary.collectionStatus(all, lastScan: nil) == "2 local files · 2 saved connections shown", "the collection line counts files and connections shown")
        check(ModelLibrary.state(big, servers: [], startup: (big.path, 1)) == "Starting · Load · not yet verified", "a starting model shows its stage")
        check(ModelLibrary.connectionState(embeddings) == "Not checked" && ModelLibrary.connectionChecks(manual).split(separator: "\n").map { String($0.prefix(16)) } == ["Models · Passed ", "Chat · Passed · "],
              "a selected connection lists its latest dated check per capability")
        check(ModelLibrary.empty(discovered: 0).title == "Your collection starts here" && ModelLibrary.empty(discovered: 2).title == "No models match", "the empty library invites a first scan")

        let at = ModelLibrary.date(.verbatim("2026-12-01T10:00:00.5000000+02:00"))
        check(at.map { abs($0.timeIntervalSince1970 - 1_796_112_000.5) < 0.001 } == true && ModelLibrary.date(.string("2026-12-01T08:00:00Z")) != nil,
              "saved check times are read with their offset")

        // Running servers: state, summary and diagnostics (items 27 and 30).
        let process = try sleeper()
        var live = managed
        live.observedContext = .object([("Tokens", 8192), ("ExactCounting", true), ("At", .verbatim("2026-12-01T10:00:00.0000000+00:00"))])
        let server = ModelServer(model: big, connection: live, process: process, adapter: nil, requestedContext: 8192, runtime: "/opt/llama-server", log: "/logs/runtime.log")
        let serving = Serving()
        serving.adopt(server)
        check(ModelLibrary.state(big, servers: serving.started) == "Running · capability verified", "a running model whose chat check passed is verified")
        let served = ModelLibrary.entries(models: [big], connections: [managed], search: "", kind: 0, sort: 0, servers: serving.started)
        check(served.map(\.chatConnection) == [managed.id, managed.id], "a served model and its managed connection both offer Use in Compare")
        check(ModelLibrary.serverSummary(server) == "Chat · Big\nhttp://127.0.0.1:18210/ · Running locally\nChat: Passed", "Running shows each server's capability states")
        let diagnostics = ModelLibrary.serverDiagnostics(server)
        check(diagnostics.contains("Exact model ID: aigym-chat-1\nRequested context: 8,192 tokens\nReported context: 8,192 tokens\nPID: \(process.processIdentifier)\nRuntime: /opt/llama-server\nRuntime log: /logs/runtime.log\nChat: Passed · detail 1"),
              "Diagnostics show model ID, requested and reported context, PID, runtime and log")
        process.terminate(); process.waitUntilExit()
        check(ModelLibrary.serverSummary(server).contains("Stopped unexpectedly") && serving.started.count == 1 && serving.running.isEmpty,
              "a server that exited on its own stays listed as stopped unexpectedly")
        serving.stop(server)
        check(serving.started.isEmpty && ModelLibrary.stoppedDetail == "Server stopped. The connection remains saved; its capability checks were cleared.", "Stop removes the server and says its checks were cleared")

        // Startup progress and recommended settings (item 29).
        var progress = StartupProgress(model: "Big", at: Date(timeIntervalSince1970: 0))
        progress.enter(.loading, model: "Big")
        check(progress.detail == "Loading · Big", "a stage change names the phase and the model")
        check(progress.isDone(0) && !progress.isDone(1) && progress.labels == ["Inspect", "Load", "Check", "Ready"], "stages before the current one are complete")
        progress.fail(cancelled: false, message: "Could not start model: boom")
        check(progress.labels == ["Inspect", "Load failed", "Check", "Ready"] && !progress.running, "a failed stage is labelled where it stopped")
        progress.enter(.ready, model: "Big")
        check((0..<4).allSatisfy(progress.isDone), "Ready completes every stage")
        check(StartupProgress.elapsed(75) == "Elapsed · 01:15" && StartupProgress.elapsed(0) == "Elapsed · 00:00", "elapsed time reads mm:ss")
        check(ModelLibrary.offersRecommendation(running: false, context: 4096, cpu: false, estimate: 8192) && !ModelLibrary.offersRecommendation(running: false, context: 0, cpu: false, estimate: 8192)
              && !ModelLibrary.offersRecommendation(running: false, context: 0, cpu: true, estimate: 0) && !ModelLibrary.offersRecommendation(running: true, context: 4096, cpu: false, estimate: 8192),
              "Use recommended settings is offered only when the choice differs from the recommendation")
        check(ModelLibrary.recommendedDevice(current: 1, estimate: 8192, hasGpu: true) == 0 && ModelLibrary.recommendedDevice(current: 0, estimate: 0, hasGpu: true) == 1
              && ModelLibrary.recommendedDevice(current: 2, estimate: nil, hasGpu: true) == 2 && ModelLibrary.recommendedDevice(current: 0, estimate: 8192, hasGpu: false) == 1,
              "the recommendation picks CPU when nothing fits the GPU and the GPU otherwise")

        var phases: [ModelStartupPhase] = []
        do {
            _ = try Serving().start(small, device: "cpu", context: 2048, llamaServer: FileManager.default.isExecutableFile(atPath: "/bin/false") ? "/bin/false" : "/usr/bin/false",
                                    cancelled: Cancellation(), progress: { _ in }, phase: { phases.append($0) })
            check(false, "a runtime that exits at once cannot start")
        } catch {
            check(phases == [.inspecting, .loading] && "\(error)".contains("The model server exited"), "startup reports Inspect then Load before a runtime that exits")
        }

        // Scan details and model locations (item 31).
        let lib = scratch.appendingPathComponent("library-scan")
        let real = lib.appendingPathComponent("weights"), cache = lib.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try (Data("GGUF".utf8) + Data(count: 60)).write(to: real.appendingPathComponent("tiny-Q4_K_M.gguf"))
        try FileManager.default.createSymbolicLink(at: cache.appendingPathComponent("linked-Q4_K_M.gguf"), withDestinationURL: real.appendingPathComponent("tiny-Q4_K_M.gguf"))
        try FileManager.default.createSymbolicLink(at: cache.appendingPathComponent("folder-link"), withDestinationURL: real)
        let location = ModelLocation(name: "Cache", path: cache.path)
        let inventory = Models.inventory([location])
        check(inventory.models.map(\.name) == ["linked-Q4_K_M"] && inventory.models.first?.size == 64, "a linked GGUF file is read through its target, as in a Hugging Face cache")
        check(inventory.notes == ["Skipped directory link: " + cache.appendingPathComponent("folder-link").path] && !inventory.limited && inventory.filesSeen == 2,
              "a linked folder is not entered and is noted for Scan details")
        let limited = Models.inventory([ModelLocation(name: "Library", path: lib.path)], maxEntries: 2)
        check(limited.limited, "the entry limit is reported")
        let found = ModelLibrary.scanResult(inventory, chatModels: 1, locations: 1)
        check(found.tone == .warn && found.open && found.text.hasPrefix("Found 1 models · inspected 2 entries · ") && found.text.hasSuffix(". 1 access/link notes. No weights loaded."),
              "the scan message counts models, entries and notes")
        check(ModelLibrary.scanResult(ModelInventory(models: [], notes: [], filesSeen: 0, limited: false), chatModels: 0, locations: 0).text
              == "No scan locations enabled. Open Library → Model locations to include common folders or add a model folder.", "no locations says how to add one")
        check(ModelLibrary.scanResult(ModelInventory(models: [], notes: [], filesSeen: 0, limited: false, redirectionBlocked: true), chatModels: 0, locations: 1).text.hasPrefix("macOS blocked access"),
              "a privacy refusal explains how to allow access on macOS")
        check(ModelLibrary.scanDetails(inventory, locations: [location]) == "Inspected 2 entries in 1 configured folders.\nCache: \(cache.path)\nSkipped directory link: \(cache.path)/folder-link",
              "Scan details list entries, folders and notes")
        if geteuid() != 0 {
            let locked = lib.appendingPathComponent("locked")
            try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
            chmod(locked.path, 0)
            let refused = Models.inventory([ModelLocation(name: "Library", path: lib.path)])
            chmod(locked.path, 0o755)
            check(refused.notes.contains { $0.hasPrefix("Skipped unreadable location: " + locked.path + " · ") }, "an unreadable folder is noted with its error")
        }
        check(ModelLibrary.customRow(ModelLocation(name: "weights", path: real.path, custom: true)) == ("weights · Custom folder", real.path, "Included · folder found")
              && ModelLibrary.customRow(ModelLocation(name: "gone", path: "/nonexistent/aigym")).state == "Included · folder unavailable", "custom folders show whether they are there")
        check(ModelLibrary.commonAvailability([ModelLocation(name: "Ollama", path: real.path)]) == "Ollama · Found\n" + real.path, "common folders show availability")
        check(ModelLibrary.managedFolders([]) == "Verified downloads are included automatically. No managed models yet."
              && ModelLibrary.managedFolders([("org/repo", real.path)]) == "org/repo · Managed download\n\(real.path)\nIncluded · folder found", "managed model folders list verified downloads")
        check(ModelLibrary.locationSummary(verified: 0, lastScan: nil) == "Managed downloads · 0 verified bundles\nNot scanned yet", "the locations summary says when the library was scanned")
        var settings: JSON = .object([("Locations", .array([]))])
        settings = try ModelLibrary.addingLocation(settings, path: real.path)
        settings = try ModelLibrary.addingLocation(settings, path: real.path + "/")
        check(Models.customLocations(settings).map(\.path) == [real.path], "a folder is added once")
        for i in 1..<30 { settings = try ModelLibrary.addingLocation(settings, path: "/models/\(i)") }
        do { _ = try ModelLibrary.addingLocation(settings, path: "/models/31"); check(false, "a 31st folder was added") }
        catch { check("\(error)" == "Keep at most 30 custom folders.", "at most 30 custom folders are kept") }
        check(Models.locations(.object([("IncludeCommon", false), ("Locations", .array([.object([("Name", "w"), ("Path", .string(real.path))])]))])).map(\.name) == ["w"]
              && Models.commonLocations().first?.name == "Hugging Face", "locations are named for Scan details")

        // Connection editor (item 32).
        check(ConnectionEditor.dirty(ConnectionEditor.draft(nil, key: "", remembered: false), saved: nil, savedKey: "", savedRemember: false), "a new connection is unsaved")
        var draft = ConnectionEditor.draft(manual, key: "k", remembered: true)
        check(!ConnectionEditor.dirty(draft, saved: manual, savedKey: "k", savedRemember: true), "a reselected connection has no unsaved changes")
        draft.budget = 4096
        check(ConnectionEditor.dirty(draft, saved: manual, savedKey: "k", savedRemember: true) && ConnectionEditor.editStatus(dirty: true).hasPrefix("Unsaved changes · "),
              "changing the budget is an unsaved change that blocks checks")
        var exact = manual
        exact.observedContext = .object([("Tokens", 8192), ("ExactCounting", true), ("At", .verbatim("2026-12-01T10:00:00.0000000+00:00"))])
        exact.requestBudget = 3000
        check(ConnectionEditor.budgetChoices(exact) == [0, 1024, 2048, 3000, 4096, 8192] && ConnectionEditor.budgetChoices(manual) == [0]
              && ConnectionEditor.budgetLabel(0) == "Auto · server limits" && ConnectionEditor.budgetLabel(3000) == "3,000 tokens",
              "request budget choices follow the exactly counted server context")
        check(ConnectionEditor.contextFact(exact).hasPrefix("Reported server context · 8,192 tokens · ") && ConnectionEditor.contextFact(manual) == "Reported server context · Unknown",
              "the reported server context is dated")
        check(ConnectionEditor.reportedModels(manual) == ["qwen", "llama"], "models reported by this endpoint come from the latest Models check")
        let rows = ConnectionEditor.capabilityRows(manual)
        check(rows.map(\.name) == ["Models", "Chat"] && rows.map(\.state) == ["Passed", "Passed"] && rows[1].help.hasSuffix(" · detail 1")
              && ConnectionEditor.capabilityRows(nil).map(\.at) == ["—", "—"], "capability rows are dated observations")
        let report = ConnectionEditor.report(manual)
        check(report.hasPrefix("Ready for: Chat\nEach check is a separate dated observation of the saved settings.\n\nModels: Available\nDiscover model IDs; this does not test inference\nChecked ")
              && ConnectionEditor.report(nil).hasPrefix("No inference capability verified yet."), "Check details start with what the connection is ready for")
        var kept = ConnectionEditor.draft(exact, key: "k", remembered: false)
        kept.budget = 4096
        let same = try ConnectionEditor.build(kept, saved: exact, savedKey: "k")
        check(same.requestBudget == 4096 && same.observedContext != nil && same.checks.count == 2 && same.id == exact.id, "saving the same target keeps checks, budget and context")
        kept.model = "llama"
        let switched = try ConnectionEditor.build(kept, saved: exact, savedKey: "k")
        check(switched.requestBudget == nil && switched.observedContext == nil && switched.checks.map { $0["Capability"]?.int } == [0], "a new model ID keeps only the Models check")
        kept.endpoint = "http://127.0.0.1:9999/"
        check(try ConnectionEditor.build(kept, saved: exact, savedKey: "k").checks.isEmpty, "a new address clears every check")
        kept.name = "  "
        do { _ = try ConnectionEditor.build(kept, saved: exact, savedKey: "k"); check(false, "a blank name was saved") }
        catch { check("\(error)" == "Enter a connection name.", "a connection needs a name") }
        let cancel = Cancellation()
        cancel.cancel()
        do { _ = try ConnectionEditor.check(manual, .models, key: "", cancelled: cancel); check(false, "a cancelled check recorded a result") }
        catch { check("\(error)" == ConnectionEditor.checkCancelled, "Cancel check keeps the previous results") }
        try checkWording(check: check)
        try Connections.saveAll([manual, managed])
        var updated = manual
        updated.name = "Renamed"
        try Connections.replace(updated)
        check(Connections.load().map(\.name) == ["Renamed", "Big"], "a checked connection is saved in its place")
        try Connections.saveAll([])
    }

    /// Connection checks report in LocalAiClient.Check's words.
    static func checkWording(check: (Bool, String) -> Void) throws {
        func run(_ capability: Capability, _ replies: [(Int, String)], model: String = "m") -> (JSON, [String]) {
            let server = StubServer(replies)
            defer { server.stop() }
            let result = Connections.check(Connection(name: "stub", endpoint: server.endpoint, model: model), capability)
            return (result, server.requests)
        }
        func detail(_ r: (JSON, [String])) -> String { (r.0["State"]?.string ?? "") + " · " + (r.0["Detail"]?.string ?? "") }
        let listed = run(.models, [(200, #"{"data":[{"id":"a"},{"id":"a"},{"id":"b"}]}"#)])
        check(detail(listed) == "Passed · Model IDs: a, a, b" && listed.0["Models"] == .array(["a", "b"]), "a Models check lists the reported IDs as Windows does")
        check(detail(run(.models, [(200, #"{"data":[]}"#)])) == "Passed · Server returned no model IDs; inference remains untested.", "an empty model list says inference is untested")
        // A server that has stopped never answers for the next one, even when both get the same descriptor number.
        let turns = (0..<50).map { turn in detail(run(.models, [(200, #"{"data":[{"id":"m\#(turn)"}]}"#)])) }
        check(turns == (0..<50).map { "Passed · Model IDs: m\($0)" }, "a stopped test server does not answer for the next one")
        check(detail(run(.models, [(404, "{}")])) == "Unavailable · HTTP 404: this endpoint does not expose this capability in its current configuration. Other capabilities can still work. Check the server route and configuration.",
              "a missing route is unavailable in Windows' words")
        check(detail(run(.chat, [(401, "{}")])) == "Failed · HTTP 401: check this connection's API key and server access settings.", "a refused key says to check the API key")
        check(detail(run(.chat, [(500, "{}")])) == "Failed · HTTP 500: the server could not complete this check. Retry or inspect its local logs.", "a server error says to inspect its logs")
        check(detail(run(.chat, [(200, #"{"choices":[{"message":{"content":"OK"},"finish_reason":"stop"}]}"#)]))
              == "Passed · Completed a bounded synthetic chat request. No user content was included.", "a passing chat check says no user content was sent")
        let empty = run(.chat, [(200, #"{"choices":[{"message":{"content":""},"finish_reason":"length"}]}"#),
                                (200, #"{"choices":[{"message":{"content":null},"finish_reason":"stop"}],"usage":{"completion_tokens":1}}"#)])
        check(detail(empty) == "Empty response · The model stopped before returning any visible assistant text. The server reported 1 generated token." && empty.1.count == 2,
              "an empty answer retries once after a length stop and explains what came back")
        check(detail(run(.chat, [(200, #"{"choices":[{"message":{"content":" "},"finish_reason":"length"}],"usage":{"completion_tokens":1200}}"#),
                                 (200, #"{"choices":[{"message":{"content":""},"finish_reason":"length"}],"usage":{"completion_tokens":1200}}"#)]))
              == "Empty response · The model used its answer budget without returning visible assistant text. The server reported 1,200 generated tokens.", "a spent answer budget is explained")
        check(detail(run(.chat, [(200, "not json")])) == "Invalid response · The response did not match the expected capability format, or exceeded the response limit.",
              "a malformed answer is an invalid response")
        let closed = StubServer([])
        let address = closed.endpoint
        closed.stop()
        let unreachable = Connections.check(Connection(name: "x", endpoint: address, model: "m"), .models)
        check(unreachable["State"]?.string == "Unreachable" && unreachable["Detail"]?.string == "Could not complete a connection to the local endpoint. Check its address, TLS and server state.",
              "nothing listening is unreachable in Windows' words")
        do { _ = try ConnectionEditor.check(Connection(name: "x", endpoint: address, model: " "), .chat, key: "", cancelled: Cancellation()); check(false, "a chat check ran without a model ID") }
        catch { check("\(error)" == "Choose or enter the exact model ID before testing inference.", "a chat check needs the exact model ID first") }
    }
}
