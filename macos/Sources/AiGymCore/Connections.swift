import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Saved model connections (ai-connections.json), loopback-only endpoints, capability checks and streaming chat.
/// Mirrors AiConnections.cs and AiChat.cs. Keys never go into the shared file; see Keys.
public enum Capability: Int, Sendable { case models = 0, chat = 1 }

public struct EndpointError: Error, LocalizedError, CustomStringConvertible {
    public let description: String
    public var errorDescription: String? { description }
}

public struct Connection: Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var endpoint: String
    public var model: String
    public var managedCapability: Int?
    public var requestBudget: Int?
    public var observedContext: JSON?
    public var checks: [JSON]
    public var extra: [(String, JSON)] = []

    public init(id: String = UUID().uuidString.lowercased(), name: String, endpoint: String, model: String, managedCapability: Int? = nil) {
        self.id = id; self.name = name; self.endpoint = endpoint; self.model = model
        self.managedCapability = managedCapability; self.checks = []
    }

    public static func == (a: Connection, b: Connection) -> Bool { a.id == b.id && a.endpoint == b.endpoint && a.model == b.model && a.checks == b.checks }

    public var displayName: String { name.replacingOccurrences(of: " \u{00B7} managed chat", with: "") }

    public func lastCheck(_ capability: Capability) -> JSON? { checks.last { $0["Capability"]?.int == capability.rawValue } }

    public static func from(_ raw: JSON) -> Connection {
        var c = Connection(id: (raw["Id"]?.string ?? "").lowercased(), name: raw["Name"]?.string ?? "Local AI connection",
                           endpoint: raw["Endpoint"]?.string ?? "", model: raw["Model"]?.string ?? "", managedCapability: raw["ManagedCapability"]?.int)
        c.requestBudget = raw["RequestBudgetTokens"]?.int
        c.observedContext = raw["ObservedContext"].flatMap { $0.isNull ? nil : $0 }
        c.checks = raw["Checks"]?.array ?? []
        let known: Set<String> = ["Id", "Name", "Endpoint", "Model", "ManagedCapability", "Secret", "RequestBudgetTokens", "ObservedContext", "Checks"]
        c.extra = (raw.pairs ?? []).filter { !known.contains($0.0) }
        return c
    }

    public var json: JSON {
        func verbatimAt(_ value: JSON) -> JSON {
            guard let at = value["At"]?.string else { return value }
            return value.setting("At", .verbatim(at))
        }
        return .object([("Id", .verbatim(id)), ("Name", .string(name)), ("Endpoint", .string(endpoint)), ("Model", .string(model)),
                         ("ManagedCapability", .optional(managedCapability)), ("Secret", ""), ("RequestBudgetTokens", .optional(requestBudget)),
                         ("ObservedContext", observedContext.map(verbatimAt) ?? .null), ("Checks", .array(checks.map(verbatimAt)))] + extra)
    }
}

public enum Connections {
    public static let file = "ai-connections.json"
    static let lock = NSLock()

    /// LocalAiClient.ValidateEndpoint: loopback only, never resolved through DNS; returns the normalized base URL.
    public static func validate(_ value: String) throws -> String {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme), let rawHost = parts.host, !rawHost.isEmpty else {
            throw EndpointError(description: "Use an http or https address such as http://127.0.0.1:8080/.")
        }
        if parts.user != nil || parts.password != nil || parts.query != nil || parts.fragment != nil {
            throw EndpointError(description: "Remove the user name, query or fragment from the address.")
        }
        var host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        if host == "localhost" {
            host = "127.0.0.1"
        } else if let v4 = ipv4(host) {
            guard v4[0] == 127 else { throw EndpointError(description: "Use localhost or a loopback address. AI Gym only connects to servers on this computer.") }
            host = v4.map(String.init).joined(separator: ".")
        } else if host.contains(":") {
            guard isIPv6Loopback(host) else {
                throw EndpointError(description: host.contains(".") ? "Use 127.0.0.1 instead of an IPv4-mapped address." : "Use localhost or a loopback address. AI Gym only connects to servers on this computer.")
            }
            host = "::1"
        } else {
            throw EndpointError(description: "Use localhost or a loopback address. AI Gym only connects to servers on this computer.")
        }
        guard ["", "/", "/v1", "/v1/"].contains(parts.path) else { throw EndpointError(description: "Use the server root or /v1 as the path.") }
        let shown = host.contains(":") ? "[\(host)]" : host
        let defaultPort = scheme == "http" ? 80 : 443
        let port = parts.port.flatMap { $0 == defaultPort ? nil : $0 }
        return "\(scheme)://\(shown)\(port.map { ":\($0)" } ?? "")/"
    }

    static func ipv4(_ host: String) -> [Int]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let values = parts.compactMap { Int($0) }
        return values.count == 4 && values.allSatisfy { (0...255).contains($0) } ? values : nil
    }

    static func isIPv6Loopback(_ host: String) -> Bool {
        if host.contains(".") { return false }
        let halves = host.components(separatedBy: "::")
        guard halves.count <= 2 else { return false }
        func groups(_ s: String) -> [Int]? { s.isEmpty ? [] : s.split(separator: ":").map { Int($0, radix: 16) ?? -1 }.allSatisfy { $0 >= 0 } ? s.split(separator: ":").map { Int($0, radix: 16)! } : nil }
        guard let head = groups(halves[0]), let tail = halves.count == 2 ? groups(halves[1]) : [] else { return false }
        let all = head + Array(repeating: 0, count: max(0, 8 - head.count - tail.count)) + tail
        return all.count == 8 && all.dropLast().allSatisfy { $0 == 0 } && all.last == 1
    }

    /// The saved connections; an unreadable file reads as none (see `readError`) and is never saved over.
    public static func load() -> [Connection] {
        (read().json?.array ?? []).filter { $0.pairs != nil }.map(Connection.from)
    }

    static func read() -> ProfileRead {
        Store.profile(file) { value in
            guard let items = value.array else { return "The file does not hold a list of connections." }
            return items.allSatisfy { $0.pairs != nil || $0.isNull } ? nil : "A saved connection is not an object."
        }
    }

    /// Windows' wording when ai-connections.json exists but cannot be read; nil when it is readable or absent.
    public static func readError() -> String? {
        read().error == nil ? nil : "AI settings could not be read. Existing file preserved. Repair ai-connections.json before saving."
    }

    public static let repairMessage = "Repair ai-connections.json before saving; existing file preserved."

    public static func saveAll(_ items: [Connection]) throws {
        lock.lock(); defer { lock.unlock() }
        if read().error != nil { throw LabError(repairMessage) }
        try Store.write(file, .array(items.map(\.json)))
    }

    /// Others first, then the changed or added one, as Windows writes it.
    public static func upsert(_ connection: Connection) throws {
        try saveAll(load().filter { $0.id != connection.id } + [connection])
    }

    /// Saves a checked connection in its place, as Windows writes a check result.
    public static func replace(_ connection: Connection) throws {
        let items = load()
        guard items.contains(where: { $0.id == connection.id }) else { return try upsert(connection) }
        try saveAll(items.map { $0.id == connection.id ? connection : $0 })
    }

    public static func remove(_ id: String) throws {
        try saveAll(load().filter { $0.id != id })
        Keys.shared.forget(id)
    }

    public static func now() -> String { Store.timestamp().string ?? "" }

    // MARK: HTTP (loopback only, no proxy, no redirects)

    public struct HTTPError: Error, CustomStringConvertible {
        public let status: Int
        public let body: String
        public var description: String { "HTTP \(status)" }
    }

    final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    static func session(timeout: TimeInterval, delegate: URLSessionDelegate? = nil) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: delegate ?? NoRedirect(), delegateQueue: nil)
    }

    static func makeRequest(_ endpoint: String, _ method: String, _ path: String, key: String, body: JSON?, timeout: TimeInterval) throws -> URLRequest {
        let base = try validate(endpoint)
        var request = URLRequest(url: URL(string: base + path)!, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = Data(NetJSON.write(body).utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if !key.isEmpty { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        return request
    }

    public static func request(_ endpoint: String, _ method: String, _ path: String, key: String = "", body: JSON? = nil, timeout: TimeInterval = 60, limit: Int = 32 << 20,
                               cancelled: Cancellation? = nil) throws -> JSON? {
        let request = try makeRequest(endpoint, method, path, key: key, body: body, timeout: timeout)
        let urlSession = session(timeout: timeout)
        defer { urlSession.finishTasksAndInvalidate() }
        let done = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var data: Data?; var response: URLResponse?; var error: Error? }
        let box = Box()
        let task = urlSession.dataTask(with: request) { data, response, error in box.data = data; box.response = response; box.error = error; done.signal() }
        cancelled?.onCancel { task.cancel() }
        task.resume()
        done.wait()
        if let error = box.error { throw error }
        let data = box.data ?? Data()
        if data.count > limit { throw JSONError(description: "The response is larger than expected.") }
        let status = (box.response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw HTTPError(status: status, body: String(decoding: data.prefix(2000), as: UTF8.self)) }
        return data.isEmpty ? nil : try JSONParser.parse(data: data)
    }

    public static let modelRequired = "Choose or enter the exact model ID before testing inference."

    /// A check that did not get a usable answer, in LocalAiClient.Check's words.
    static func failure(_ error: Error) -> (String, String) {
        if let http = error as? HTTPError {
            if [404, 405, 501].contains(http.status) {
                return ("Unavailable", "HTTP \(http.status): this endpoint does not expose this capability in its current configuration. Other capabilities can still work. Check the server route and configuration.")
            }
            if [401, 403].contains(http.status) { return ("Failed", "HTTP \(http.status): check this connection's API key and server access settings.") }
            return ("Failed", "HTTP \(http.status): the server could not complete this check. Retry or inspect its local logs.")
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            if ns.code == NSURLErrorTimedOut { return ("Timed out", "No completed response within 60 seconds; model load time may contribute.") }
            return ("Unreachable", "Could not complete a connection to the local endpoint. Check its address, TLS and server state.")
        }
        return ("Invalid response", "The response did not match the expected capability format, or exceeded the response limit.")
    }

    /// DescribeResponse for an empty chat answer: why no visible text came back, and how many tokens the server reported.
    static func emptyDetail(_ finish: String?, _ data: JSON?) -> String {
        var detail: String
        switch finish {
        case "stop"?: detail = "The model stopped before returning any visible assistant text."
        case "length"?: detail = "The model used its answer budget without returning visible assistant text."
        case "content_filter"?: detail = "The server filtered the answer and returned no visible assistant text."
        default: detail = "The model returned no visible assistant text."
        }
        if let tokens = data?["usage"]?["completion_tokens"]?.int, tokens >= 0 {
            let formatter = NumberFormatter()
            formatter.numberStyle = .decimal
            formatter.locale = Locale(identifier: "en_US")
            detail += " The server reported \(formatter.string(from: NSNumber(value: tokens)) ?? String(tokens)) generated \(tokens == 1 ? "token" : "tokens")."
        }
        return detail
    }

    /// LocalAiClient.Check for Models or Chat; returns the record that replaces the older check for that capability.
    /// Both chat probes share one 60-second deadline, and responses are limited to 1 MiB, as on Windows.
    public static func check(_ connection: Connection, _ capability: Capability, key: String = "", cancelled: Cancellation? = nil) -> JSON {
        var state = "Passed", detail = "", models: JSON = .null
        let deadline = Date().addingTimeInterval(60)
        struct Malformed: Error {}
        do {
            switch capability {
            case .models:
                let data = try request(connection.endpoint, "GET", "v1/models", key: key, limit: 1 << 20, cancelled: cancelled)
                guard let listed = data?["data"]?.array else { throw Malformed() }
                let ids = listed.map { $0["id"]?.string }
                if ids.contains(where: { $0 == nil || Store.isBlank($0) }) { throw Malformed() }
                var unique: [String] = []
                for id in ids.compactMap({ $0 }) where !unique.contains(id) { unique.append(id) }
                models = .array(unique.map { .string($0) })
                let names = ids.compactMap { $0 }.joined(separator: ", ")
                detail = ids.isEmpty ? "Server returned no model IDs; inference remains untested." : "Model IDs: " + String(names.prefix(2000))
            case .chat:
                guard !Store.isBlank(connection.model) else { return .object([("Capability", .int(capability.rawValue)), ("State", "Invalid response"), ("Detail", .string(modelRequired)), ("At", Store.timestamp()), ("Models", .null)]) }
                for budget in [32, 128] {
                    let body: JSON = .object([("model", .string(connection.model)), ("messages", .array([.object([("role", "user"), ("content", "Reply with OK.")])])),
                                              ("max_tokens", .int(budget)), ("stream", false), ("temperature", 0),
                                              ("chat_template_kwargs", .object([("enable_thinking", false)])), ("reasoning_effort", "none")])
                    let remaining = deadline.timeIntervalSinceNow
                    if remaining <= 0 { throw NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut) }
                    let data = try request(connection.endpoint, "POST", "v1/chat/completions", key: key, body: body, timeout: remaining, limit: 1 << 20, cancelled: cancelled)
                    guard let choice = data?["choices"]?.array?.first, let message = choice["message"], message.pairs != nil else { throw Malformed() }
                    let answer = message["content"]?.string ?? ""
                    let finish = choice["finish_reason"]?.string
                    if !Store.isBlank(answer) { state = "Passed"; detail = "Completed a bounded synthetic chat request. No user content was included."; break }
                    // Some templates still generate reasoning when asked not to; retry once only when the budget ran out.
                    state = "Empty response"; detail = emptyDetail(finish, data)
                    if finish != "length" { break }
                }
            }
        } catch {
            (state, detail) = failure(error)
        }
        return .object([("Capability", .int(capability.rawValue)), ("State", .string(state)), ("Detail", .string(detail)), ("At", Store.timestamp()), ("Models", models)])
    }

    public static func record(_ connection: inout Connection, _ result: JSON) {
        let capability = result["Capability"]?.int
        connection.checks = connection.checks.filter { $0["Capability"]?.int != capability } + [result]
        if capability == Capability.chat.rawValue && result["State"]?.string == "Passed" {
            connection.observedContext = observeContext(connection, key: Keys.shared.get(connection.id))
        }
    }

    // MARK: Output fitting (ChatServer / MeasureChat / FitOutput)

    struct ServerInfo { let context: Int?; let exact: Bool; let llama: Bool; let managed: Bool; let decoder: Int? }

    static func chatServer(_ c: Connection, key: String) throws -> ServerInfo? {
        let models: JSON?
        do { models = try request(c.endpoint, "GET", "v1/models", key: key, timeout: 15) }
        catch let error as HTTPError where [404, 405, 501].contains(error.status) { return nil }
        guard let entry = models?["data"]?.array?.first(where: { $0["id"]?.string == c.model }) else {
            throw JSONError(description: "The server no longer lists the saved model ID.")
        }
        let meta = entry["meta"]
        do {
            let props = try request(c.endpoint, "GET", "props", key: key, timeout: 15)
            let llama = props?["build_info"] != nil && props?["chat_template"] != nil
            return ServerInfo(context: props?["default_generation_settings"]?["n_ctx"]?.int ?? meta?["n_ctx"]?.int, exact: llama, llama: llama, managed: false, decoder: nil)
        } catch let error as HTTPError where [404, 405, 501].contains(error.status) {
            let managed = entry["owned_by"]?.string == "ai-gym-transformers" && meta?["chat_token_count"]?.string == "v1"
            return ServerInfo(context: meta?["n_ctx"]?.int, exact: managed, llama: false, managed: managed, decoder: meta?["n_ctx_output"]?.int)
        }
    }

    static func messagesJSON(_ messages: [Message]) -> JSON { .array(messages.map { .object([("role", .string($0.role)), ("content", .string($0.content))]) }) }

    static func measure(_ c: Connection, key: String, _ info: ServerInfo, _ messages: [Message]) throws -> Int {
        if info.managed {
            let result = try request(c.endpoint, "POST", "v1/chat/token-count", key: key, body: .object([("model", .string(c.model)), ("messages", messagesJSON(messages))]), timeout: 30)
            guard let tokens = result?["prompt_tokens"]?.int else { throw JSONError(description: "The token count was missing.") }
            return tokens
        }
        let body: JSON = .object([("model", .string(c.model)), ("messages", messagesJSON(messages)), ("stream", true), ("max_tokens", 1),
                                  ("stream_options", .object([("include_usage", true)])), ("reasoning_format", "auto")])
        guard let prompt = try request(c.endpoint, "POST", "apply-template", key: key, body: body, timeout: 30)?["prompt"]?.string,
              let tokens = try request(c.endpoint, "POST", "tokenize", key: key, body: .object([("content", .string(prompt)), ("add_special", false), ("parse_special", true)]), timeout: 30)?["tokens"]?.array else {
            throw JSONError(description: "The server could not count tokens.")
        }
        return tokens.count
    }

    public static func fitOutput(_ c: Connection, key: String, _ messages: [Message], wanted: Int) throws -> Int {
        let budget = (c.requestBudget ?? 0) >= 64 ? c.requestBudget : nil
        let info: ServerInfo, prompt: Int
        do {
            guard let found = try chatServer(c, key: key), found.exact, let context = found.context, context > 0 else {
                if budget != nil { throw EndpointError(description: "This server cannot count tokens, so the request budget cannot be applied.") }
                return wanted
            }
            info = found
            prompt = try measure(c, key: key, found, messages)
        } catch let error as EndpointError {
            throw error
        } catch {
            if budget != nil { throw EndpointError(description: "The request budget could not be applied: \(error)") }
            return wanted
        }
        var wanted = wanted
        if let budget {
            wanted = min(wanted, budget - prompt)
            if wanted <= 0 { throw EndpointError(description: "The prompt alone fills this connection's request budget.") }
        }
        let context = info.context!
        let available = info.decoder ?? max(0, context - prompt)
        if available == 0 || prompt > context { throw EndpointError(description: "The prompt (\(prompt) tokens) leaves no room in the \(context)-token context.") }
        return min(wanted, available)
    }

    public static func observeContext(_ c: Connection, key: String) -> JSON? {
        guard let info = try? chatServer(c, key: key), let context = info.context else { return nil }
        return .object([("Tokens", .int(context)), ("ExactCounting", .bool(info.exact)), ("At", Store.timestamp())])
    }

    // MARK: Streaming chat (StreamChat / ReadChatStream)

    public struct ChatError: Error, LocalizedError, CustomStringConvertible {
        public let description: String
        public init(_ text: String) { description = text }
        public var errorDescription: String? { description }
    }

    public struct ChatResult: Sendable { public let finishReason: String; public let observedModel: String? }

    /// Parses server-sent events exactly as ReadChatStream does; content is passed to onText, reasoning is not.
    final class StreamParser {
        var buffer = Data(), dataLines: [String] = [], finish: String?, observed: String?, output = 0, reasoning = 0
        var result: ChatResult?
        let onText: (String) -> Void
        init(onText: @escaping (String) -> Void) { self.onText = onText }

        func feed(_ chunk: Data) throws {
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let raw = buffer[buffer.startIndex..<newline]
                buffer = Data(buffer[buffer.index(after: newline)...])
                guard var line = String(data: raw, encoding: .utf8) else { throw ChatError("The stream was not valid UTF-8.") }
                if line.hasSuffix("\r") { line.removeLast() }
                if line.hasPrefix("data:") {
                    dataLines.append(line.hasPrefix("data: ") ? String(line.dropFirst(6)) : String(line.dropFirst(5)))
                    if dataLines.reduce(0, { $0 + $1.count }) > 256 * 1024 { throw ChatError("A streamed event was too large.") }
                    continue
                }
                if !line.isEmpty || dataLines.isEmpty { continue }
                let payload = dataLines.joined(separator: "\n")
                dataLines = []
                try event(payload)
                if result != nil { return }
            }
        }

        func event(_ payload: String) throws {
            if payload == "[DONE]" {
                guard let finish else { throw ChatError("The stream ended without a finish reason.") }
                if finish == "stop" && output == 0 {
                    throw ChatError(reasoning > 0 ? "The model stopped after thinking without an answer." : "The model returned an empty response.")
                }
                result = ChatResult(finishReason: finish, observedModel: observed)
                return
            }
            let event = try JSONParser.parse(payload)
            if let error = event["error"] { throw ChatError("The server reported an error: \(NetJSON.write(error).prefix(500))") }
            if let model = event["model"]?.string {
                if observed == nil { observed = model } else if model != observed { throw ChatError("The responding model changed during the answer.") }
            }
            let choices = event["choices"]?.array ?? []
            if choices.isEmpty { return }
            if finish != nil { throw ChatError("The server kept streaming after it finished.") }
            guard choices.count == 1, (choices[0]["index"]?.int ?? 0) == 0 else { throw ChatError("Expected exactly one answer.") }
            let delta = choices[0]["delta"]
            for name in ["reasoning_content", "reasoning"] { if let r = delta?[name]?.string { reasoning += r.count } }
            if let calls = delta?["tool_calls"]?.array, !calls.isEmpty { throw ChatError("The model asked to call a tool, which AI Gym does not offer here.") }
            if let text = delta?["content"]?.string, !text.isEmpty {
                output += text.count
                if output + reasoning > 4 * 1024 * 1024 { throw ChatError("The answer was too long.") }
                onText(text)
            }
            if let reason = choices[0]["finish_reason"], !reason.isNull {
                guard let r = reason.string, ["stop", "length"].contains(r) else { throw ChatError("The answer ended with '\(NetJSON.write(reason))'.") }
                finish = r
            }
        }
    }

    final class StreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let parser: StreamParser
        let done = DispatchSemaphore(value: 0)
        var failure: Error?
        var finished = false

        init(parser: StreamParser) { self.parser = parser }

        func finish(_ error: Error?) {
            guard !finished else { return }
            finished = true
            failure = error
            done.signal()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            if !(200..<300).contains(status) {
                finish([400, 422].contains(status) ? ChatError("The server refused the request (\(status)). Reduce the output limit or the prompt.") : ChatError("The server returned \(status)."))
                completionHandler(.cancel); return
            }
            let media = (http?.value(forHTTPHeaderField: "Content-Type") ?? "").split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            if media != "text/event-stream" { finish(ChatError("The server did not stream its answer.")); completionHandler(.cancel); return }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !finished else { return }
            do {
                try parser.feed(data)
                if parser.result != nil { finish(nil); dataTask.cancel() }
            } catch {
                finish(error); dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if parser.result == nil { finish(error.map { ChatError("The stream failed: \($0.localizedDescription)") } ?? ChatError("The server closed the stream before it finished.")) }
            else { finish(nil) }
        }
    }

    public static func streamChat(_ c: Connection, key: String, _ messages: [Message], maxTokens: Int?, cancelled: Cancellation? = nil,
                                  timeout: TimeInterval = 900, onText: @escaping (String) -> Void) throws -> ChatResult {
        guard (1...400).contains(messages.count) else { throw ChatError("Send between 1 and 400 messages.") }
        guard messages.allSatisfy({ ["system", "user", "assistant"].contains($0.role) && !Store.isBlank($0.content) }) else { throw ChatError("Every message needs a role and some text.") }
        guard messages.reduce(0, { $0 + $1.content.utf16.count }) <= 4 * 1024 * 1024 else { throw ChatError("The conversation is too long to send.") }
        var pairs: [(String, JSON)] = [("model", .string(c.model)), ("messages", messagesJSON(messages)), ("stream", true)]
        if let maxTokens { pairs.append(("max_tokens", .int(maxTokens))) }
        var request = try makeRequest(c.endpoint, "POST", "v1/chat/completions", key: key, body: .object(pairs), timeout: timeout)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let parser = StreamParser(onText: onText)
        let delegate = StreamDelegate(parser: parser)
        let urlSession = session(timeout: timeout, delegate: delegate)
        defer { urlSession.invalidateAndCancel() }
        let task = urlSession.dataTask(with: request)
        cancelled?.onCancel { delegate.finish(ChatError("Cancelled.")); task.cancel() }
        task.resume()
        delegate.done.wait()
        if let failure = delegate.failure { throw failure }
        guard let result = parser.result else { throw ChatError("The server closed the stream before it finished.") }
        return result
    }
}

/// A cancellation flag that background work polls and that can run a handler once when set.
public final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var handlers: [() -> Void] = []
    public init() {}
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    public func cancel() {
        lock.lock()
        guard !cancelled else { lock.unlock(); return }
        cancelled = true
        let run = handlers
        handlers = []
        lock.unlock()
        run.forEach { $0() }
    }
    public func onCancel(_ handler: @escaping () -> Void) {
        lock.lock()
        if cancelled { lock.unlock(); handler(); return }
        handlers.append(handler)
        lock.unlock()
    }
}

/// API keys live in the macOS Keychain when remembered, otherwise for this session only; never in ai-connections.json.
public final class Keys: @unchecked Sendable {
    public static let shared = Keys()
    private var session: [String: String] = [:]
    private let lock = NSLock()

    public func get(_ id: String) -> String {
        lock.lock(); defer { lock.unlock() }
        if let key = session[id] { return key }
        return KeychainStore.read(id) ?? ""
    }

    public func set(_ id: String, _ key: String, remember: Bool) {
        lock.lock(); session[id] = key; lock.unlock()
        if remember && !key.isEmpty { KeychainStore.write(id, key) } else { KeychainStore.delete(id) }
    }

    public func setSession(_ id: String, _ key: String) { lock.lock(); session[id] = key; lock.unlock() }

    public func forget(_ id: String) {
        lock.lock(); session[id] = nil; lock.unlock()
        KeychainStore.delete(id)
    }

    public var canRemember: Bool { KeychainStore.available }

    /// Whether a key for this connection is remembered in the Keychain (the editor's "Remember" starts from this).
    public func remembered(_ id: String) -> Bool { KeychainStore.read(id) != nil }
}
