import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// HTTPS for dataset sources (Hugging Face and Kaggle). Unlike Connections, these talk to named public hosts, so
// redirects are never followed by URLSession: each client checks every hop's host itself, as HubDatasets.cs and
// KaggleDatasets.cs do with AllowAutoRedirect = false. The transport is a protocol so checks can answer from memory.

/// One HTTP answer. A 2xx body goes to `file` when one was asked for; otherwise it is in `body`.
public struct WebAnswer: Sendable {
    public let status: Int
    public let location: String?
    /// Content-Length, when the server sent one.
    public let length: Int64?
    public let body: Data
    /// Response headers with lower-case names (Link, Content-Range), for the model Hub's pagination and ranged reads.
    public let headers: [String: String]
    public init(status: Int, location: String? = nil, length: Int64? = nil, body: Data = Data(), headers: [String: String] = [:]) {
        self.status = status; self.location = location; self.length = length; self.body = body
        self.headers = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
    }
}

/// One GET with no redirects followed.
public protocol WebTransport: AnyObject, Sendable {
    /// - Parameters:
    ///   - file: where a 2xx body is written (created new); nil keeps the body in memory.
    ///   - limit: the most bytes a body may have; more fails the request.
    ///   - progress: bytes received so far, and the expected total when known.
    func get(_ url: URL, headers: [String: String], file: URL?, limit: Int64, progress: ((Int64, Int64?) -> Void)?, cancel: Cancellation?) throws -> WebAnswer
}

/// The HTTP status of a refused request, with the message a person sees.
public struct WebStatusError: Error, LocalizedError, CustomStringConvertible {
    public let status: Int
    public let description: String
    public init(_ status: Int, _ text: String) { self.status = status; description = text }
    public var errorDescription: String? { description }
}

public enum SourceWeb {
    public static let userAgent = "AiGym/1.2"
    public static let stopped = "Download stopped."

    /// Uri.EscapeDataString: everything but A–Z, a–z, 0–9 and - . _ ~ is percent-encoded.
    public static func escape(_ text: String) -> String {
        var allowed = CharacterSet()
        allowed.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    /// HTTPS on the default port with no user name, and a host the caller allows. The URL comes back without an explicit :443.
    static func checked(_ url: URL, refusal: String, allowed: (String) -> Bool) throws -> (url: URL, host: String) {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, let host = url.host?.lowercased(), !host.isEmpty,
              url.port == nil || url.port == 443, allowed(host) else { throw DatasetError(refusal) }
        if url.port == nil { return (url, host) }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { throw DatasetError(refusal) }
        parts.port = nil
        guard let plain = parts.url else { throw DatasetError(refusal) }
        return (plain, host)
    }

    /// The next hop of a redirect, absolute.
    static func next(_ location: String, from url: URL) throws -> URL {
        guard let next = URL(string: location, relativeTo: url)?.absoluteURL else { throw DatasetError("A redirect pointed nowhere usable.") }
        return next
    }

    /// Reads a JSON answer, refusing anything that is not JSON.
    static func json(_ answer: WebAnswer, _ who: String) throws -> JSON {
        do { return try JSONParser.parse(data: answer.body) } catch { throw DatasetError("\(who) returned something that is not JSON.") }
    }

    /// Reads a JSON answer keeping the raw text of every value, as row cells need.
    static func sourceJSON(_ answer: WebAnswer, _ who: String) throws -> SourceValue {
        var bytes = answer.body
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) }
        guard let text = String(data: bytes, encoding: .utf8) else { throw DatasetError("\(who) returned something that is not JSON.") }
        do { return try SourceJSON.parse(text) } catch { throw DatasetError("\(who) returned something that is not JSON.") }
    }

    /// Sleeps in short steps so a cancelled wait ends early.
    static func pause(_ seconds: TimeInterval, _ cancel: Cancellation?) throws {
        var left = seconds
        while left > 0 {
            if cancel?.isCancelled == true { throw DatasetError(stopped) }
            Thread.sleep(forTimeInterval: min(0.25, left))
            left -= 0.25
        }
    }
}

/// The real transport: URLSession, the system proxy, no cache, no redirects, a 60-second stall limit.
/// Dataset sources add Windows' limits: response headers within 45 seconds, an answer kept in memory (metadata) within
/// 45 seconds, and a download to a file never 60 seconds without data.
public final class URLSessionTransport: WebTransport, @unchecked Sendable {
    let headerTimeout: TimeInterval?
    let memoryTimeout: TimeInterval?
    let stallTimeout: TimeInterval

    public init(headerTimeout: TimeInterval? = nil, memoryTimeout: TimeInterval? = nil, stallTimeout: TimeInterval = 60) {
        self.headerTimeout = headerTimeout
        self.memoryTimeout = memoryTimeout
        self.stallTimeout = stallTimeout
    }

    /// As HubDatasets.cs and KaggleDatasets.cs time out.
    public static func datasetSources() -> URLSessionTransport { URLSessionTransport(headerTimeout: 45, memoryTimeout: 45, stallTimeout: 60) }

    final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let file: URL?
        let limit: Int64
        let progress: ((Int64, Int64?) -> Void)?
        let done = DispatchSemaphore(value: 0)
        var handle: FileHandle?
        var body = Data()
        var status = 0, location: String?, length: Int64?
        var headers: [String: String] = [:]
        var received: Int64 = 0
        var failure: Error?
        var finished = false
        let clock = NSLock()
        var responded = false
        var lastData = Date()

        func touch(response: Bool) {
            clock.lock()
            if response { responded = true }
            lastData = Date()
            clock.unlock()
        }

        func state() -> (responded: Bool, lastData: Date) {
            clock.lock(); defer { clock.unlock() }
            return (responded, lastData)
        }

        init(file: URL?, limit: Int64, progress: ((Int64, Int64?) -> Void)?) { self.file = file; self.limit = limit; self.progress = progress }

        func finish(_ error: Error?) {
            guard !finished else { return }
            finished = true
            if failure == nil { failure = error }
            try? handle?.close()
            handle = nil
            done.signal()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            touch(response: true)
            let http = response as? HTTPURLResponse
            status = http?.statusCode ?? 0
            location = http?.value(forHTTPHeaderField: "Location")
            length = response.expectedContentLength >= 0 ? response.expectedContentLength : nil
            for (name, value) in http?.allHeaderFields ?? [:] { if let name = name as? String, let value = value as? String { headers[name.lowercased()] = value } }
            if let file, (200..<300).contains(status) {
                guard FileManager.default.createFile(atPath: file.path, contents: nil), let opened = try? FileHandle(forWritingTo: file) else {
                    failure = DatasetError("The download could not be written to disk.")
                    completionHandler(.cancel); return
                }
                handle = opened
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !finished else { return }
            touch(response: false)
            received += Int64(data.count)
            if received > limit { failure = DatasetError("The answer is larger than expected."); dataTask.cancel(); return }
            if let handle {
                do { try handle.write(contentsOf: data) } catch { failure = error; dataTask.cancel(); return }
            } else if (200..<300).contains(status) || body.count < 65_536 {
                body.append(data)
            }
            progress?(received, length)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) { finish(error) }
    }

    public func get(_ url: URL, headers: [String: String], file: URL?, limit: Int64, progress: ((Int64, Int64?) -> Void)?, cancel: Cancellation?) throws -> WebAnswer {
        if cancel?.isCancelled == true { throw DatasetError(SourceWeb.stopped) }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 24 * 3600
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        let receiver = Receiver(file: file, limit: limit, progress: progress)
        let session = URLSession(configuration: config, delegate: receiver, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = "GET"
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let task = session.dataTask(with: request)
        cancel?.onCancel { receiver.failure = DatasetError(SourceWeb.stopped); task.cancel() }
        task.resume()
        let started = Date()
        let stalled = DatasetError("The server stopped answering. Try again.")
        while receiver.done.wait(timeout: .now() + 0.5) == .timedOut {
            let (responded, lastData) = receiver.state(), now = Date()
            let late = !responded ? headerTimeout.map { now.timeIntervalSince(started) > $0 } ?? false
                : file == nil ? memoryTimeout.map { now.timeIntervalSince(started) > $0 } ?? false
                : now.timeIntervalSince(lastData) > stallTimeout
            if late { receiver.failure = stalled; task.cancel(); receiver.done.wait(); break }
        }
        if cancel?.isCancelled == true { throw DatasetError(SourceWeb.stopped) }
        if let failure = receiver.failure {
            if failure is DatasetError { throw failure }
            let ns = failure as NSError
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorTimedOut { throw DatasetError("The server stopped answering. Try again.") }
            if ns.domain == NSURLErrorDomain { throw DatasetError("The download failed: \(ns.localizedDescription)") }
            throw failure
        }
        return WebAnswer(status: receiver.status, location: receiver.location, length: receiver.length, body: receiver.body, headers: receiver.headers)
    }
}
