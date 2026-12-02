import Foundation

// HubModels.cs: Hugging Face model search, repository review and file transport. Only huggingface.co and its
// *.huggingface.co / *.hf.co storage hosts are contacted, redirects are checked hop by hop, and the read token (HubToken,
// in the Keychain) is sent to huggingface.co only, never to the storage hosts it redirects to.

public struct HubModel: Equatable, Sendable, Identifiable {
    public let id, task: String
    public let tags: [String]
    public let downloads: Int64
    public let updated: String
    public var name: String { String(id.split(separator: "/").last ?? "") }
    public var publisher: String { id.contains("/") ? String(id.split(separator: "/")[0]) : "" }
    public var format: String { tags.contains("gguf") ? "GGUF" : tags.contains("safetensors") ? "Safetensors" : "Inspect files" }
    public var capability: String {
        switch task {
        case "text-generation": return "Chat"
        case "sentence-similarity", "feature-extraction": return "Embeddings"
        case "text-ranking": return "Reranking"
        default: return task.isEmpty ? "Inspect model card" : task
        }
    }
}

public struct HubFile: Equatable, Sendable {
    public let path: String
    public let size: Int64
    public let hash: String
    public let lfs: Bool
    public init(path: String, size: Int64, hash: String, lfs: Bool) { self.path = path; self.size = size; self.hash = hash; self.lfs = lfs }
    var json: JSON { .object([("Path", .string(path)), ("Size", .int(Int(size))), ("Hash", .string(hash)), ("Lfs", .bool(lfs))]) }
}

public struct HubVariant: Equatable, Sendable, Identifiable, Hashable {
    public let name, format: String
    public let files: [HubFile]
    public let note: String
    public var id: String { name }
    public var bytes: Int64 { files.reduce(0) { $0 + $1.size } }
    public var title: String { name + " · " + HubFormat.size(bytes) }
    public static func == (a: HubVariant, b: HubVariant) -> Bool { a.name == b.name && a.format == b.format && a.files == b.files }
    public func hash(into hasher: inout Hasher) { hasher.combine(name) }
}

public struct HubRepository: Equatable, Sendable {
    public let id, revision, license: String
    public let gated: Bool
    public let variants: [HubVariant]
    public let baseModel: String
}

public enum HubFormat {
    /// HubFormat.Size: "0.0 GiB", "0.0 MiB" or "N B".
    public static func size(_ bytes: Int64) -> String {
        if bytes >= 1 << 30 { return String(format: "%.1f GiB", Double(bytes) / Double(1 << 30)) }
        if bytes >= 1 << 20 { return String(format: "%.1f MiB", Double(bytes) / 1_048_576) }
        return AddDatasetSession.n(Int(bytes)) + " B"
    }

    static func matches(_ pattern: String, _ text: String, _ options: NSRegularExpression.Options = []) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return false }
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    public static func repo(_ value: String) throws -> String {
        guard matches("^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,95}/[a-zA-Z0-9][a-zA-Z0-9_.-]{0,95}$", value), !value.contains("..") else {
            throw RuntimeError("Enter an exact Hugging Face owner/model ID.")
        }
        return value
    }

    /// The same rule as Windows, so a download that works on one client is stored the same way on the other.
    public static func relative(_ value: String) throws -> String {
        let bad = value.isEmpty || Store.isBlank(value) || value.count > 220 || value.contains("\\") || value.hasPrefix("/") ||
            value.split(separator: "/", omittingEmptySubsequences: false).contains { part in
                part.isEmpty || part == "." || part == ".." || part.hasSuffix(".") || part.hasSuffix(" ") ||
                    part.unicodeScalars.contains { $0.value < 32 || "<>:\"|?*".unicodeScalars.contains($0) } ||
                    matches("^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(?:\\.|$)", String(part), .caseInsensitive)
            }
        if bad { throw RuntimeError("Repository contains a path that cannot be safely stored on Windows.") }
        return value
    }

    public static func under(_ root: String, _ relative: String) throws -> String {
        _ = try self.relative(relative)
        let base = (root as NSString).standardizingPath
        let full = ((base as NSString).appendingPathComponent(relative) as NSString).standardizingPath
        guard full.lowercased().hasPrefix(base.lowercased() + "/") else { throw RuntimeError("File escaped model storage.") }
        return full
    }

    /// Refuses storage reached through a symbolic link, as Windows refuses reparse points.
    /// Top-level system links such as macOS's /var and /tmp (to /private) are not the person's storage choice and are allowed.
    public static func noLinks(_ path: String) throws {
        var current = (path as NSString).standardizingPath
        while !current.isEmpty && current != "/" {
            let parent = (current as NSString).deletingLastPathComponent
            if parent != "/" && TarArchive.isLink(current) { throw RuntimeError("Choose storage without symbolic links.") }
            current = parent
        }
    }
}

public final class HubClient: @unchecked Sendable {
    let transport: WebTransport
    let token: () -> String

    public init(token: @escaping () -> String = HubToken.load, transport: WebTransport = URLSessionTransport()) {
        self.token = token
        self.transport = transport
    }

    public static func modelPage(_ id: String) -> URL? { (try? HubFormat.repo(id)).flatMap { URL(string: "https://huggingface.co/" + $0) } }

    public static func fileURL(_ id: String, _ revision: String, _ path: String) throws -> URL {
        _ = try HubFormat.repo(id); _ = try HubFormat.relative(path)
        guard HubFormat.matches("^[a-fA-F0-9]{40}$", revision) else { throw RuntimeError("Download requires a pinned commit.") }
        guard let url = URL(string: "https://huggingface.co/" + id + "/resolve/" + revision + "/" + path.split(separator: "/").map { SourceWeb.escape(String($0)) }.joined(separator: "/")) else {
            throw RuntimeError("Download requires a pinned commit.")
        }
        return url
    }

    static func allowed(_ host: String) -> Bool { host == "huggingface.co" || host.hasSuffix(".huggingface.co") || host.hasSuffix(".hf.co") }

    static func failure(_ status: Int) -> String {
        switch status {
        case 401, 403: return "Access required. Open the model page to accept its access terms, then add a Hugging Face read token."
        case 404: return "Repository, revision or file was not found, or your account cannot access it."
        case 429: return "Hugging Face rate limit reached. Wait before retrying."
        default: return "Hugging Face request failed (HTTP \(status)). Retry when the connection is available."
        }
    }

    /// One GET with Hub redirects followed by hand. `range` asks for bytes from `range.lowerBound` (to the optional end).
    public func send(_ start: URL, offset: Int64 = 0, rangeEnd: Int64? = nil, file: URL? = nil, limit: Int64 = 16 << 20,
                     progress: ((Int64, Int64?) -> Void)? = nil, cancel: Cancellation?) throws -> WebAnswer {
        var url = start
        for _ in 0..<6 {
            let (checked, host) = try SourceWeb.checked(url, refusal: "The Hub returned an unsupported download host.", allowed: HubClient.allowed)
            url = checked
            var headers = ["User-Agent": SourceWeb.userAgent]
            let secret = token()
            if host == "huggingface.co" && !secret.isEmpty { headers["Authorization"] = "Bearer " + secret }
            if offset > 0 || rangeEnd != nil { headers["Range"] = "bytes=\(offset)-" + (rangeEnd.map(String.init) ?? "") }
            if let file { try? FileManager.default.removeItem(at: file) }
            let answer = try transport.get(url, headers: headers, file: file, limit: limit, progress: progress, cancel: cancel)
            if (300..<400).contains(answer.status), let location = answer.location { url = try SourceWeb.next(location, from: url); continue }
            guard (200..<300).contains(answer.status) else { throw WebStatusError(answer.status, HubClient.failure(answer.status)) }
            return answer
        }
        throw RuntimeError("Too many download redirects.")
    }

    func json(_ url: URL, cancel: Cancellation?) throws -> (JSON, next: String?) {
        let answer = try send(url, cancel: cancel)
        var next: String?
        for part in (answer.headers["link"] ?? "").split(separator: ",") {
            let link = String(part)
            if let regex = try? NSRegularExpression(pattern: #"<([^>]+)>;\s*rel="next""#),
               let match = regex.firstMatch(in: link, range: NSRange(link.startIndex..., in: link)),
               let range = Range(match.range(at: 1), in: link) { next = String(link[range]) }
        }
        do { return (try JSONParser.parse(data: answer.body), next) } catch { throw RuntimeError("Hugging Face returned something that is not JSON.") }
    }

    static func text(_ e: JSON?, _ key: String) -> String { e?[key]?.string ?? "" }

    static func model(_ m: JSON) -> HubModel? {
        guard let id = m["id"]?.string else { return nil }
        return HubModel(id: id, task: text(m, "pipeline_tag"), tags: (m["tags"]?.array ?? []).map { $0.string ?? "" },
                        downloads: Int64(m["downloads"]?.int ?? 0), updated: text(m, "lastModified"))
    }

    /// HubClient.Search: an exact owner/name opens that model; otherwise the 40 most downloaded matches.
    public func search(_ query: String, publisher: String, format: String, cancel: Cancellation?) throws -> [HubModel] {
        let query = Store.trim(query)
        if HubFormat.matches("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", query) {
            _ = try HubFormat.repo(query)
            guard let url = URL(string: "https://huggingface.co/api/models/" + query), let entry = HubClient.model(try json(url, cancel: cancel).0) else { return [] }
            let publisherOK = publisher != "Unsloth" || entry.publisher.lowercased() == "unsloth"
            let formatOK = !["GGUF", "Safetensors"].contains(format) || entry.format == format
            return publisherOK && formatOK ? [entry] : []
        }
        var address = "https://huggingface.co/api/models?limit=40&full=true&sort=downloads&direction=-1&search=" + SourceWeb.escape(query)
        if publisher == "Unsloth" { address += "&author=unsloth" }
        if ["GGUF", "Safetensors"].contains(format) { address += "&filter=" + format.lowercased() }
        guard let url = URL(string: address) else { throw RuntimeError("The Hub address could not be built.") }
        return (try json(url, cancel: cancel).0.array ?? []).compactMap(HubClient.model).filter { $0.id.contains("/") }
    }

    /// HubClient.Inspect: the pinned commit, its files with integrity metadata and the downloadable variants.
    public func inspect(_ id: String, cancel: Cancellation?) throws -> HubRepository {
        _ = try HubFormat.repo(id)
        guard let infoURL = URL(string: "https://huggingface.co/api/models/" + id) else { throw RuntimeError("Enter an exact Hugging Face owner/model ID.") }
        let info = try json(infoURL, cancel: cancel).0
        let revision = HubClient.text(info, "sha")
        guard HubFormat.matches("^[a-fA-F0-9]{40}$", revision) else { throw RuntimeError("Hub did not return a pinned commit.") }
        let card = info["cardData"]
        let license = HubClient.text(card, "license")
        let gated: Bool = { switch info["gated"] { case nil, .null?, .bool(false)?: return false; default: return true } }()
        var next: String? = "https://huggingface.co/api/models/" + id + "/tree/" + revision + "?recursive=true&limit=1000"
        var files: [HubFile] = [], pages = 0
        while let address = next {
            pages += 1
            if pages > 30 { throw RuntimeError("Repository has too many files to review safely.") }
            guard let url = URL(string: address), url.host == "huggingface.co", url.path.hasPrefix("/api/models/" + id + "/tree/" + revision) else {
                throw RuntimeError("Invalid Hub pagination link.")
            }
            let page = try json(url, cancel: cancel)
            for item in page.0.array ?? [] {
                guard HubClient.text(item, "type") == "file" else { continue }
                let path = try HubFormat.relative(HubClient.text(item, "path"))
                guard let size = item["size"]?.int else { throw RuntimeError("File integrity metadata is missing or unsupported.") }
                let large = item["lfs"]
                let lfs = large?.pairs != nil
                let hash = lfs ? HubClient.text(large, "oid") : HubClient.text(item, "oid")
                guard size >= 0, HubFormat.matches(lfs ? "^[a-fA-F0-9]{64}$" : "^[a-fA-F0-9]{40}$", hash) else {
                    throw RuntimeError("File integrity metadata is missing or unsupported.")
                }
                files.append(HubFile(path: path, size: Int64(size), hash: hash.lowercased(), lfs: lfs))
            }
            next = page.next
        }
        guard Set(files.map { $0.path.lowercased() }).count == files.count else { throw RuntimeError("Repository paths collide on Windows.") }
        var variants = HubClient.variants(files)
        if let index = files.first(where: { $0.path == "model.safetensors.index.json" }) {
            guard index.size <= 16 * 1024 * 1024 else { throw RuntimeError("Weight index is too large to validate.") }
            let indexed = try json(try HubClient.fileURL(id, revision, index.path), cancel: cancel).0
            guard let map = indexed["weight_map"]?.pairs else { throw RuntimeError("Weight index has no file map.") }
            var required: [String] = []
            for (_, value) in map {
                let path = try HubFormat.relative(value.string ?? "")
                if !required.contains(where: { $0.lowercased() == path.lowercased() }) { required.append(path) }
            }
            if required.isEmpty || required.contains(where: { path in path.contains("/") || !path.hasSuffix(".safetensors") || !files.contains { $0.path == path } }) {
                throw RuntimeError("Safetensors index references missing or unsupported weight files.")
            }
            variants = variants.map { v in
                v.format != "Safetensors" ? v : HubVariant(name: v.name, format: v.format,
                    files: v.files.filter { !$0.path.lowercased().hasSuffix(".safetensors") || required.contains($0.path) }, note: v.note)
            }
        }
        var baseModel = HubClient.text(info, "base_model")
        if baseModel.isEmpty, let basis = card?["base_model"] {
            if let one = basis.string { baseModel = one }
            else if let many = basis.array { baseModel = many.compactMap(\.string).prefix(4).joined(separator: ", ") }
        }
        return HubRepository(id: id, revision: revision, license: license.isEmpty ? "Not declared · review model card" : license, gated: gated,
                             variants: variants, baseModel: baseModel)
    }

    /// HubClient.InspectContext: the GGUF header's context (a ranged read of its first MiB) or config.json's.
    public func inspectContext(_ repository: HubRepository, _ variant: HubVariant, cancel: Cancellation?) -> (tokens: Int?, source: String) {
        do {
            if variant.format == "GGUF", let gguf = variant.files.first(where: { $0.path.lowercased().hasSuffix(".gguf") }) {
                let maximum: Int64 = 1024 * 1024
                let answer = try send(try HubClient.fileURL(repository.id, repository.revision, gguf.path), offset: 0, rangeEnd: maximum - 1, limit: maximum, cancel: cancel)
                guard answer.status == 206, let range = HubClient.contentRange(answer.headers["content-range"]), range.from == 0, range.to < maximum else { return (nil, "") }
                return (ModelMemory.ggufContext(answer.body.prefix(Int(maximum))), "Pinned GGUF header")
            }
            if let config = variant.files.first(where: { $0.path == "config.json" && $0.size <= 1024 * 1024 }) {
                let document = try json(try HubClient.fileURL(repository.id, repository.revision, config.path), cancel: cancel).0
                return (ModelMemory.configContext(document), "Pinned config.json")
            }
        } catch {
            // A repository can be reviewed and downloaded even if its context is undisclosed.
        }
        return (nil, "")
    }

    /// "bytes 0-1023/2048" as (from, to, length).
    public static func contentRange(_ header: String?) -> (from: Int64, to: Int64, length: Int64?)? {
        guard let header, let regex = try? NSRegularExpression(pattern: #"^\s*bytes\s+(\d+)-(\d+)/(\d+|\*)\s*$"#),
              let match = regex.firstMatch(in: header, range: NSRange(header.startIndex..., in: header)) else { return nil }
        func group(_ i: Int) -> String { Range(match.range(at: i), in: header).map { String(header[$0]) } ?? "" }
        guard let from = Int64(group(1)), let to = Int64(group(2)), to >= from else { return nil }
        return (from, to, Int64(group(3)))
    }

    /// HubClient.Variants: whole GGUF files (every shard of a split one) and one coherent root Safetensors bundle.
    public static func variants(_ files: [HubFile]) -> [HubVariant] {
        var variants: [HubVariant] = []
        let shard = try! NSRegularExpression(pattern: #"-(\d{5})-of-(\d{5})\.gguf$"#, options: .caseInsensitive)
        func shardMatch(_ path: String) -> NSTextCheckingResult? { shard.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) }
        var groups: [(key: String, files: [HubFile])] = []
        for file in files where file.path.lowercased().hasSuffix(".gguf") {
            let key = shard.stringByReplacingMatches(in: file.path, range: NSRange(file.path.startIndex..., in: file.path), withTemplate: ".gguf")
            if let index = groups.firstIndex(where: { $0.key == key }) { groups[index].files.append(file) } else { groups.append((key, [file])) }
        }
        for group in groups {
            let ordered = group.files.sorted { Array($0.path.utf16).lexicographicallyPrecedes(Array($1.path.utf16)) }
            let split = shardMatch(ordered[0].path)
            if let split {
                let total = Int(Range(split.range(at: 2), in: ordered[0].path).map { String(ordered[0].path[$0]) } ?? "") ?? -1
                let complete = total == ordered.count && ordered.enumerated().allSatisfy { i, f in
                    f.path.lowercased().hasSuffix(String(format: "-%05d-of-%05d.gguf", i + 1, ordered.count)) }
                if !complete { continue }
            }
            let note = split != nil ? "Includes every shard. Split GGUF is inventory-only in the current local serving adapter."
                : group.key.lowercased().contains("mmproj") ? "Projection companion file; not a standalone chat model." : "llama.cpp · compatibility checked on start"
            variants.append(HubVariant(name: group.key, format: "GGUF", files: ordered, note: note))
        }
        // Only coherent root bundles are offered; custom code and unrelated binary formats are never executed or fetched.
        let rootWeights = files.filter { !$0.path.contains("/") && $0.path.lowercased().hasSuffix(".safetensors") }
        let numbered = HubFormat.matches(#"-\d+-of-\d+\.safetensors$"#, rootWeights.first?.path ?? "")
        if files.contains(where: { $0.path == "config.json" }) && !rootWeights.isEmpty &&
            ((rootWeights.count == 1 && !numbered) || files.contains(where: { $0.path == "model.safetensors.index.json" })) {
            let bundle = files.filter { f in
                !f.path.hasPrefix(".git") && ((!f.path.contains("/") && [".safetensors", ".json", ".model", ".txt", ".tiktoken"].contains { f.path.lowercased().hasSuffix($0) }) ||
                    HubFormat.matches(#"^\d+_[A-Za-z]+/config\.json$"#, f.path) || ["README.md", "LICENSE", "LICENSE.md"].contains(f.path))
            }
            variants.append(HubVariant(name: "Safetensors bundle", format: "Safetensors", files: bundle,
                                       note: "Weights, tokenizer and configuration. Architecture support is checked locally; no repository Python code is run."))
        }
        // OrderBy is stable: equal sizes keep their order.
        return variants.enumerated().sorted { ($0.element.bytes, $0.offset) < ($1.element.bytes, $1.offset) }.map(\.element)
    }
}
