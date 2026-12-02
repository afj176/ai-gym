import AiGymCore
import Foundation

/// Hugging Face and Kaggle against canned answers, so they need no network. Ports windows/tests/AiGym.DatasetChecks/HubChecks.cs
/// and KaggleChecks.cs, plus the Add dataset panels for both sources.
enum SourceNetChecks {
    /// Answers GETs from a table. A URL with queued statuses answers those first (for 429s); unknown URLs get `missing`.
    final class FakeWeb: WebTransport, @unchecked Sendable {
        var answers: [String: (status: Int, body: Data, location: String?)]
        var queued: [String: [Int]] = [:]
        var fallback: ((String) -> (status: Int, body: Data, location: String?)?)?
        var requests: [(url: String, token: Bool)] = []
        let missing: Int
        init(_ answers: [String: (status: Int, body: Data, location: String?)], missing: Int) { self.answers = answers; self.missing = missing }

        func get(_ url: URL, headers: [String: String], file: URL?, limit: Int64, progress: ((Int64, Int64?) -> Void)?, cancel: Cancellation?) throws -> WebAnswer {
            let key = url.absoluteString
            requests.append((key, headers["Authorization"] != nil))
            if var pending = queued[key], !pending.isEmpty {
                let status = pending.removeFirst()
                queued[key] = pending
                return WebAnswer(status: status)
            }
            guard let answer = answers[key] ?? fallback?(key) else { return WebAnswer(status: missing) }
            if answer.body.count > limit { throw DatasetError("The answer is larger than expected.") }
            if let file, (200..<300).contains(answer.status) {
                try answer.body.write(to: file)
                progress?(Int64(answer.body.count), nil)
                return WebAnswer(status: answer.status, location: answer.location)
            }
            return WebAnswer(status: answer.status, location: answer.location, body: answer.body)
        }
    }

    final class Box<T> { var value: T; init(_ value: T) { self.value = value } }

    static func json(_ text: String) -> (status: Int, body: Data, location: String?) { (200, Data(text.utf8), nil) }
    static func refused(_ action: () throws -> Void) -> String? {
        do { try action(); return nil } catch { return AddDatasetSession.describe(error) }
    }

    static func run(scratch base: URL, check: (Bool, String) -> Void) throws {
        let root = base.appendingPathComponent("source-net")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try hub(root: root, check)
        try kaggle(root: root, check)
        try panels(root: root.appendingPathComponent("panels"), check)
    }

    // MARK: Hugging Face

    static let id = "acme/support-chats", main = "1111111111111111111111111111111111111111", parquet = "2222222222222222222222222222222222222222"

    /// Real Parquet files for the fake Hub to serve: the train split's 250 rows in two files of 125.
    static let shards: [Data] = [0, 125].map { start in
        Data(ParquetWriter.flat([("question", true), ("answer", true), ("topic", true)],
                                (start..<(start + 125)).map { i -> [Any?] in ["Question \(i)", "Answer \(i)", "topic-\(i % 2)"] }, 125, codec: 1))
    }
    static var trainBytes: Int64 { Int64(shards[0].count + shards[1].count) }

    static func hubAnswers() -> [String: (status: Int, body: Data, location: String?)] {
        func file(_ split: String, _ name: String, _ size: Int) -> String {
            "{\"dataset\":\"\(id)\",\"config\":\"default\",\"split\":\"\(split)\",\"url\":\"https://huggingface.co/datasets/\(id)/resolve/refs%2Fconvert%2Fparquet/default/\(split)/\(name)\",\"filename\":\"\(name)\",\"size\":\(size)}"
        }
        let resolve = "https://huggingface.co/datasets/\(id)/resolve/\(parquet)/default/train/"
        return [
            "https://huggingface.co/api/datasets?limit=50&full=true&sort=downloads&direction=-1&search=support%20chats&filter=task_categories%3Atext-generation":
                json("[{\"id\":\"\(id)\",\"gated\":false,\"downloads\":1234,\"likes\":5,\"lastModified\":\"2026-01-02T03:04:05.000Z\",\"cardData\":{\"license\":\"cc-by-nc-4.0\"},\"tags\":[\"size_categories:1K<n<10K\",\"format:parquet\",\"task_categories:text-generation\",\"language:en\"]},{\"id\":\"acme/locked\",\"gated\":\"manual\",\"tags\":[\"license:mit\"]}]"),
            "https://huggingface.co/api/datasets/\(id)": json("{\"id\":\"\(id)\",\"sha\":\"\(main)\",\"gated\":false,\"cardData\":{\"license\":\"cc-by-nc-4.0\"},\"tags\":[]}"),
            "https://huggingface.co/api/datasets/\(id)/revision/refs%2Fconvert%2Fparquet": json("{\"id\":\"\(id)\",\"sha\":\"\(parquet)\"}"),
            "https://datasets-server.huggingface.co/parquet?dataset=acme%2Fsupport-chats":
                json("{\"parquet_files\":[\(file("train", "0001.parquet", shards[1].count)),\(file("train", "0000.parquet", shards[0].count)),\(file("test", "0000.parquet", 10)),{\"config\":\"default\",\"split\":\"odd\",\"url\":\"https://elsewhere.example/x.parquet\"}]}"),
            "https://datasets-server.huggingface.co/size?dataset=acme%2Fsupport-chats":
                json("{\"size\":{\"splits\":[{\"config\":\"default\",\"split\":\"test\",\"num_rows\":2,\"num_bytes_parquet_files\":10},{\"config\":\"default\",\"split\":\"train\",\"num_rows\":250,\"num_bytes_parquet_files\":\(trainBytes)},{\"config\":\"default\",\"split\":\"odd\",\"num_rows\":1,\"num_bytes_parquet_files\":1}]}}"),
            "https://datasets-server.huggingface.co/first-rows?dataset=acme%2Fsupport-chats&config=default&split=train":
                json("{\"features\":[{\"name\":\"question\",\"type\":{\"dtype\":\"string\",\"_type\":\"Value\"}},{\"name\":\"answer\",\"type\":{\"dtype\":\"string\",\"_type\":\"Value\"}},{\"name\":\"turns\",\"type\":[{\"role\":{\"dtype\":\"string\"}}]}],\"rows\":[{\"row_idx\":0,\"row\":{\"question\":\"Question 0\",\"answer\":\"Answer 0\",\"turns\":[]}},{\"row_idx\":1,\"row\":{\"question\":\"Question 1\",\"answer\":\"Answer\\nwith a second line\",\"turns\":[]}}]}"),
            // Files are served from the pinned commit and redirect to a storage host, which must not see the token.
            resolve + "0000.parquet": (302, Data(), "https://cas-bridge.xethub.hf.co/first"),
            "https://cas-bridge.xethub.hf.co/first": (200, shards[0], nil),
            resolve + "0001.parquet": (302, Data(), "https://cas-bridge.xethub.hf.co/second"),
            "https://cas-bridge.xethub.hf.co/second": (200, shards[1], nil),
            "https://huggingface.co/api/datasets?limit=50&full=true&sort=downloads&direction=-1&search=support%20chats":
                json("[{\"id\":\"acme/locked\",\"gated\":\"manual\",\"tags\":[]},{\"id\":\"\(id)\",\"gated\":false,\"downloads\":1234,\"cardData\":{\"license\":\"mit\"},\"tags\":[\"size_categories:1K<n<10K\"]}]"),
            "https://huggingface.co/api/datasets/acme/elsewhere": (302, Data(), "https://example.com/steal"),
            // A move to a Hugging Face storage host is followed, and the token stays behind.
            "https://huggingface.co/api/datasets/acme/moved": (302, Data(), "https://cdn-lfs.hf.co:443/moved"),
            "https://cdn-lfs.hf.co/moved": json("{\"id\":\"acme/moved\",\"gated\":false,\"tags\":[\"license:mit\"]}"),
            // A split of three 200 MB files: only the first is taken.
            "https://huggingface.co/api/datasets/acme/huge": json("{\"id\":\"acme/huge\",\"sha\":\"\(main)\",\"gated\":false,\"tags\":[]}"),
            "https://huggingface.co/api/datasets/acme/huge/revision/refs%2Fconvert%2Fparquet": json("{\"sha\":\"\(parquet)\"}"),
            "https://datasets-server.huggingface.co/parquet?dataset=acme%2Fhuge": json("{\"parquet_files\":[" + (0..<3).map {
                "{\"config\":\"default\",\"split\":\"train\",\"url\":\"https://huggingface.co/datasets/acme/huge/resolve/refs%2Fconvert%2Fparquet/default/train/000\($0).parquet\",\"size\":200000000}"
            }.joined(separator: ",") + "]}"),
            "https://datasets-server.huggingface.co/size?dataset=acme%2Fhuge": json("{\"size\":{\"splits\":[{\"config\":\"default\",\"split\":\"train\",\"num_rows\":9000000,\"num_bytes_parquet_files\":600000000}]}}"),
        ]
    }

    static func hub(root: URL, _ check: (Bool, String) -> Void) throws {
        let fake = FakeWeb(hubAnswers(), missing: 404)
        let client = HubDatasetClient(token: { "hf_test" }, transport: fake)

        let found = try client.search("support chats", task: "text-generation")
        check(found.count == 2 && found[0].id == id && found[0].license == "cc-by-nc-4.0" && found[0].nonCommercial && found[0].size == "1K<n<10K" && found[0].downloads == 1234
              && !found[0].gated && found[1].gated && found[1].license == "mit", "hub: search reads licence, size bucket, downloads and gating from the Hub's tags")
        let review = try client.review(id)
        check(review.revision == main && review.parquetRevision == parquet && review.splits.map(\.split) == ["train", "test"] && review.splits[0].rows == 250
              && review.files.filter({ $0.split == "train" }).count == 2, "hub: review pins both commits and lists splits with training first, leaving out splits with no Hub copy")
        check(review.splits[0].title == "train · 250 rows · \(HubDatasetClient.size(trainBytes))" && HubDatasetClient.size(5 << 20) == "5.0 MB" && HubDatasetClient.size(3 << 30) == "3.0 GB"
              && HubDatasetClient.size(12) == "12 bytes" && HubDatasetClient.size(2000) == "2 KB", "hub: splits and sizes read as Windows shows them")
        let preview = try client.firstRows(id, config: "default", split: "train")
        check(preview.columns == ["question", "answer", "turns"] && preview.types == ["string", "string", "list"] && preview.rows.count == 2 && preview.rows[1][1].text == "Answer\nwith a second line",
              "hub: first rows come with column names and types")

        // Download: both Parquet files of the split, in name order, from the pinned commit, through a storage host.
        let downloads = root.appendingPathComponent("hub")
        let reported = Box<Int64>(0)
        let download = try client.download(review, review.splits[0], root: downloads, progress: { done, _ in reported.value = done })
        let folder = "dataset-sources/huggingface/acme/support-chats/\(parquet)/default/train/"
        let firstBytes = try Data(contentsOf: download.paths[0])
        check(download.files == 2 && download.filesAvailable == 2 && download.bytes == trainBytes && download.paths.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
              && reported.value == trainBytes && download.paths.map { $0.path.hasSuffix(folder + "000\(download.paths.firstIndex(of: $0)!).parquet") } == [true, true]
              && firstBytes == shards[0], "hub: both Parquet files of the split are downloaded in name order under the pinned commit")
        check(fake.requests.filter { $0.url.contains("xethub") }.count == 2 && fake.requests.filter { $0.url.contains("xethub") }.allSatisfy { !$0.token }
              && fake.requests.filter { $0.url.hasPrefix("https://huggingface.co/") || $0.url.hasPrefix("https://datasets-server.huggingface.co/") }.allSatisfy(\.token),
              "hub: the token is sent to the Hub and its viewer, never to the storage host")
        check(!files(under: downloads).contains { $0.hasSuffix(".part") }, "hub: no partial file is left behind")
        let before = fake.requests.count
        _ = try client.download(review, review.splits[0], root: downloads)
        check(fake.requests.count == before, "hub: files already downloaded are not fetched again")
        let table = try DatasetSources.readParts(download.paths, label: HubDatasetClient.label(review, review.splits[0]), origin: HubDatasetClient.origin(review, review.splits[0]))
        let (map, _, sure) = DatasetSources.detect(table, DatasetSources.profile(table))
        let converted = try DatasetSources.convert(table, map).examples.count
        let partsSha = SHA256.hex(try download.paths.map { try SHA256.hex(file: $0) }.joined(separator: "\n"))
        check(table.rows.count == 250 && table.columns == ["question", "answer", "topic"] && table.format == "Parquet" && !table.truncated && table.file == "\(id) · train"
              && table.sha256 == partsSha
              && sure && map.shape == SourceShapes.promptResponse && converted == 250, "hub: the downloaded files read as one table and map to conversations")
        check(table.origin == "Hugging Face · \(id) · default/train · commit \(parquet) (Parquet copy of \(main))", "hub: the record names the dataset, split and both commits")

        // A file that is not the size the Hub listed is refused, and nothing is kept.
        let wrong = root.appendingPathComponent("hub-wrong")
        fake.answers["https://cas-bridge.xethub.hf.co/second"] = (200, shards[1] + Data([0]), nil)
        check(refused { _ = try client.download(review, review.splits[0], root: wrong) } == "A file is larger than Hugging Face listed.", "hub: a file larger than listed is refused")
        fake.answers["https://cas-bridge.xethub.hf.co/second"] = (200, shards[1].prefix(10), nil)
        check(refused { _ = try client.download(review, review.splits[0], root: wrong) } == "The download ended early. Try again.", "hub: a file shorter than listed is refused")
        check(!files(under: wrong).contains { $0.hasSuffix(".part") || $0.hasSuffix("0001.parquet") }, "hub: a refused download leaves no file behind")
        fake.answers["https://cas-bridge.xethub.hf.co/second"] = (200, shards[1], nil)

        // A split over 256 MB keeps its first files.
        let huge = try client.review("acme/huge")
        let chosen = HubDatasetClient.chosen(huge, huge.splits[0])
        check(chosen.files.map(\.path) == ["default/train/0000.parquet"] && chosen.bytes == 200_000_000
              && HubPanel.sizeNote(huge, huge.splits[0]) == "This split is 572.2 MB in 3 files. The first files, up to 256 MB, are downloaded."
              && HubPanel.sizeNote(review, review.splits[0]) == "\(HubDatasetClient.size(trainBytes)) over HTTPS from huggingface.co, at commit 2222222",
              "hub: a split over 256 MB downloads its first files, and says so")

        let moved = try client.search("acme/moved")
        check(moved.first?.id == "acme/moved" && fake.requests.last?.url == "https://cdn-lfs.hf.co/moved" && fake.requests.last?.token == false,
              "hub: a redirect to a Hugging Face storage host is followed without the token")
        check(refused { _ = try client.review("acme/elsewhere") } == "The Hub returned an unsupported download host.", "hub: a redirect to a host that is not Hugging Face is refused")
        check(refused { _ = try client.review("../evil") } == "Enter a Hugging Face dataset ID such as owner/name.", "hub: a dataset ID that is not owner/name is refused")
        check(refused { _ = try client.review("acme/missing") } == "The dataset was not found, or your account cannot open it.", "hub: a missing dataset is reported, not crashed on")
        let public_ = HubDatasetClient(token: { "" }, transport: fake)
        _ = try public_.search("acme/moved")
        check(fake.requests.suffix(2).allSatisfy { !$0.token }, "hub: without a saved token nothing is sent")
        let gatedWeb = FakeWeb([:], missing: 401)
        check(refused { _ = try HubDatasetClient(token: { "" }, transport: gatedWeb).review(id) }
                == "This dataset needs access. Open its page on Hugging Face to accept its terms, then add a Hugging Face read token under Models › Find models.",
              "hub: a gated dataset says how to get access with a read token")
    }

    // MARK: Kaggle

    static let reference = "acme/support-tweets", api = "https://www.kaggle.com/api/v1/datasets"
    static let csv = Data("tweet_id,inbound,text,in_response_to_tweet_id\n1,True,It is broken,\n2,False,Sorry! Try a restart,1\n3,True,Still broken,\n4,False,We will replace it,3\n".utf8)

    /// A zip archive with stored (uncompressed) entries.
    static func zip(_ entries: [(String, Data)]) -> Data {
        func crc32(_ data: Data) -> UInt32 {
            var crc: UInt32 = 0xFFFF_FFFF
            for byte in data {
                crc ^= UInt32(byte)
                for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
            }
            return ~crc
        }
        func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }
        func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(v >> (8 * UInt32($0)) & 0xFF) } }
        var out: [UInt8] = [], directory: [UInt8] = []
        for (name, body) in entries {
            let offset = UInt32(out.count), crc = crc32(body), size = UInt32(body.count), bytes = Array(name.utf8)
            out += le32(0x0403_4B50) + le16(20) + le16(0) + le16(0) + le16(0) + le16(0x21) + le32(crc) + le32(size) + le32(size) + le16(bytes.count) + le16(0) + bytes + Array(body)
            directory += le32(0x0201_4B50) + le16(20) + le16(20) + le16(0) + le16(0) + le16(0) + le16(0x21) + le32(crc) + le32(size) + le32(size) + le16(bytes.count)
                + le16(0) + le16(0) + le16(0) + le16(0) + le32(0) + le32(offset) + bytes
        }
        let start = UInt32(out.count)
        out += directory + le32(0x0605_4B50) + le16(0) + le16(0) + le16(entries.count) + le16(entries.count) + le32(UInt32(directory.count)) + le32(start) + le16(0)
        return Data(out)
    }

    static func kaggleAnswers() -> [String: (status: Int, body: Data, location: String?)] {
        let zipped = zip([("../../evil.csv", Data("a,b\n1,2\n".utf8)), ("big.csv", csv)])
        let dataset = "{\"ref\":\"\(reference)\",\"title\":\"Support tweets\",\"subtitle\":\"Replies from brands\",\"totalBytes\":4096,\"licenseName\":\"CC BY-NC-SA 4.0\",\"usabilityRating\":0.91,\"downloadCount\":560,\"lastUpdated\":\"2025-03-04T05:06:07Z\",\"currentVersionNumber\":7}"
        return [
            api + "/list?page=1&search=support%20tweets": json("[\(dataset),{\"ref\":\"bad ref\",\"title\":\"ignored\"}]"),
            api + "/view/" + reference: json(dataset),
            api + "/list/" + reference: json("{\"datasetFiles\":[{\"name\":\"sample.csv\",\"totalBytes\":\(csv.count)},{\"name\":\"twcs/big.csv\",\"totalBytes\":\(csv.count)}],\"nextPageToken\":\"next\"}"),
            api + "/list/" + reference + "?pageToken=next": json("{\"datasetFiles\":[{\"name\":\"notes.pdf\",\"totalBytes\":9},{\"name\":\"..\\\\..\\\\climb.csv\",\"totalBytes\":9}],\"nextPageToken\":\"\"}"),
            api + "/download/" + reference + "/sample.csv?datasetVersionNumber=7": (302, Data(), "https://storage.googleapis.com:443/bucket/sample.csv?sig=1"),
            "https://storage.googleapis.com/bucket/sample.csv?sig=1": (200, csv, nil),
            api + "/download/" + reference + "/twcs%2Fbig.csv?datasetVersionNumber=7": (302, Data(), "https://storage.googleapis.com/bucket/big.csv.zip"),
            "https://storage.googleapis.com/bucket/big.csv.zip": (200, zipped, nil),
            api + "/view/acme/elsewhere": (302, Data(), "https://example.com/steal"),
        ]
    }

    static func files(under root: URL) -> [String] {
        (FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String]) ?? []
    }

    static func kaggle(root: URL, _ check: (Bool, String) -> Void) throws {
        let fake = FakeWeb(kaggleAnswers(), missing: 403)
        let client = KaggleClient(transport: fake)
        let found = try client.search("support tweets")
        check(found.count == 1 && found[0].ref == reference && found[0].license == "CC BY-NC-SA 4.0" && found[0].nonCommercial && found[0].version == 7 && found[0].bytes == 4096
              && abs(found[0].usability - 0.91) < 1e-9, "kaggle: search reads licence, size, usability and the version, and drops entries without a usable name")
        let listed = try client.files(reference)
        check(listed.count == 4 && listed[0].readable && listed[1].name == "twcs/big.csv" && !listed[2].readable, "kaggle: every page of a dataset's file list is read, and unreadable file types are marked")
        check(KaggleFile(name: "data/train.PARQUET", bytes: 1).readable && !KaggleFile(name: "notes.pdf", bytes: 1).readable, "kaggle: Parquet files can be chosen, as on Windows")
        let plain = try client.download(found[0], listed[0], root: root)
        check((try Data(contentsOf: plain)) == csv && plain.path.hasSuffix("dataset-sources/kaggle/acme/support-tweets/v7/sample.csv"),
              "kaggle: a small file downloads as it is, under the pinned version, and an explicit :443 redirect is the same host")

        // Zips: the entry with the wanted name is chosen; names unzip would read as patterns or options never are.
        let archive = root.appendingPathComponent("probe.zip")
        try zip([("../../evil.csv", Data("x".utf8)), ("big.csv", csv)]).write(to: archive)
        check(KaggleClient.isZip(archive) && !KaggleClient.isZip(plain), "kaggle: a zip is recognised by its first four bytes")
        check(KaggleClient.entry(["../../evil.csv", "folder/", "data/BIG.csv"], wanted: "big.csv") == "data/BIG.csv" && KaggleClient.entry(["../../evil.csv"], wanted: "big.csv") == nil
              && KaggleClient.entry(["big[1].csv", "-big.csv"], wanted: "big[1].csv") == nil, "kaggle: only the entry with the wanted file name is unpacked")
        try FileManager.default.removeItem(at: archive)
        if FileManager.default.isExecutableFile(atPath: KaggleClient.unzip) {
            let unpacked = try client.download(found[0], listed[1], root: root)
            let left = files(under: root)
            check((try Data(contentsOf: unpacked)) == csv && unpacked.path.hasSuffix("v7/twcs/big.csv") && !left.contains { $0.hasSuffix("evil.csv") || $0.contains(".part") }
                  && !FileManager.default.fileExists(atPath: root.deletingLastPathComponent().appendingPathComponent("evil.csv").path),
                  "kaggle: a zipped file is unpacked to its own name only; other archive entries are ignored and nothing is left behind")
        } else {
            check(true, "kaggle: unzip is not installed here, so unpacking was not run (entry choice is checked above)")
        }
        let before = fake.requests.count
        _ = try client.download(found[0], listed[0], root: root)
        check(fake.requests.count == before, "kaggle: a file already downloaded is not fetched again")
        let table = DatasetSources.named(try DatasetSources.read(plain), label: reference + " · sample.csv", origin: KagglePanel.origin(found[0], listed[0]))
        let (map, _, sure) = DatasetSources.detect(table, DatasetSources.profile(table))
        let converted = try DatasetSources.convert(table, map).examples.count
        check(sure && map.shape == SourceShapes.threads && table.file == reference + " · sample.csv" && converted == 2
              && table.origin == "Kaggle · acme/support-tweets · version 7 · sample.csv", "kaggle: the downloaded file is read and mapped like one of your own")
        check(refused { _ = try client.download(found[0], listed[2], root: root) } == "notes.pdf is not a JSONL, JSON, CSV, TSV or Parquet file.", "kaggle: a file type that cannot be read is not downloaded")
        check(refused { _ = try client.download(found[0], listed[3], root: root) } == "Kaggle lists a file name that cannot be stored safely on this computer.", "kaggle: a file name that climbs out of the folder is refused")
        check(refused { _ = try client.view("acme/elsewhere") } == "Kaggle returned an unsupported download host.", "kaggle: a redirect to a host that is not Kaggle or its storage is refused")
        check(refused { _ = try client.view("acme/missing") }?.hasPrefix("Kaggle could not open this dataset.") == true, "kaggle: a dataset Kaggle will not open is reported, not crashed on")
        let folders = try KaggleClient.parts("a\\b.csv")
        check(refused { _ = try KaggleClient.parts("data/CON.csv") } != nil && refused { _ = try KaggleClient.parts("a:b.csv") } != nil && folders == ["a", "b.csv"],
              "kaggle: reserved names and characters are refused, back slashes are folders")
    }

    // MARK: The Add dataset panels

    static func panels(root: URL, _ check: (Bool, String) -> Void) throws {
        let hubWeb = FakeWeb(hubAnswers(), missing: 404), kaggleWeb = FakeWeb(kaggleAnswers(), missing: 403)
        let hubClient = HubDatasetClient(token: { "" }, transport: hubWeb)
        var session = AddDatasetSession(hub: hubClient, kaggle: KaggleClient(transport: kaggleWeb))
        check(session.source == .files && AddDatasetSession.sources.map(\.title) == ["Your files", "Hugging Face", "Kaggle"], "panels: Add starts on your files, with Hugging Face and Kaggle beside it")

        session.choose(.hub)
        check(session.hub.search() == nil && session.hub.status == "Type what the conversations are about, such as customer support.", "panels: an empty Hugging Face search asks for words")
        session.hub.query = "support chats"
        session.hub.task = 1
        let search = session.hub.search()!
        check(session.hub.searching && session.hub.status == "Searching Hugging Face…", "panels: a search shows that it is running")
        session.hub.finish(search, search.perform())
        check(session.hub.results.count == 2 && !session.hub.searching
              && session.hub.status == "2 datasets, most downloaded first. Size is the Hub's own bucket; exact rows show when you open one.", "panels: search results and their count")
        let first = session.hub.results[0]
        check(HubPanel.resultPills(first).map(\.text) == ["1K to 10K rows", "cc-by-nc-4.0", "parquet"] && HubPanel.resultPills(first)[1].tone == .warn
              && HubPanel.resultDetail(first) == "1,234 downloads last month · text-generation · updated 2026-01-02", "panels: a result shows size bucket, licence, downloads and tasks")
        check(HubPanel.resultPills(session.hub.results[1]).map(\.text) == ["mit", "Gated"], "panels: a gated result is marked")
        session.hub.hideGated = true
        let again = session.hub.search()!
        session.hub.finish(again, again.perform())
        check(session.hub.results.map(\.id) == [id], "panels: Hide gated leaves gated datasets out")

        // A newer job makes an older one's answer irrelevant.
        let stale = session.hub.search()!
        let open = session.hub.open(session.hub.results[0])
        session.hub.finish(stale, .success([]))
        check(session.hub.results.count == 1 && stale.isCancelled && session.hub.reviewing, "panels: an answer from a replaced job is ignored and that job is stopped")
        let rows = session.hub.finish(open, open.perform())
        check(rows != nil && session.hub.factPills.map(\.text) == ["cc-by-nc-4.0", "Public", "Commit 1111111"] && session.hub.splitTitles == ["train · 250 rows · \(HubDatasetClient.size(trainBytes))", "test · 2 rows · 10 bytes"]
              && session.hub.factNotes.first == "Non-commercial licence: an adapter trained on this data inherits that limit." && session.hub.factNotes.last == "Import a training split. AI Gym makes its own held-out side by entity, or read the test split too and choose it as your own held-out file in the Split step.",
              "panels: the review shows licence, access, commit, notes and splits, then loads the first rows")
        check(session.hub.previewNote == "Loading the first rows…" && session.hub.note == "\(HubDatasetClient.size(trainBytes)) over HTTPS from huggingface.co, at commit 2222222"
              && HubPanel.about == "Only the dataset's description and its Parquet files are fetched. Nothing in a dataset is ever run.", "panels: choosing a split says what is downloaded")
        session.hub.finish(rows!, rows!.perform())
        let grid = session.hub.previewGrid
        check(grid.columns == ["question", "answer", "turns"] && grid.types == ["string", "string", "list"] && grid.rows[1][1] == "Answer with a second line"
              && session.hub.previewNote == "First 2 rows, served by the Hub's dataset viewer. Nothing has been downloaded.", "panels: the first rows show with their types, one line per cell")

        let read = session.hub.read(root: root)!
        check(session.hub.reading && !session.hub.canRead && session.hub.read(root: root) == nil, "panels: one download at a time")
        let fractions = Box<[Double]>([])
        let result = read.perform { fractions.value.append($0) }
        for fraction in fractions.value { session.hub.progressed(read, fraction) }
        check(session.hub.progress == 1 && fractions.value.count == 2 && session.hub.note == "Reading the rows…", "panels: downloading reports progress, then reads the rows")
        check(session.finishHub(read, result) == nil && session.source == .files && session.items.count == 1 && session.name == "support-chats"
              && session.current?.table.format == "Parquet" && session.current?.table.rows.count == 250 && session.ready,
              "panels: the downloaded split joins the mapping step as one more source, named after the dataset")
        session.choose(.hub)
        let reread = session.hub.read(root: root)!
        session.finishHub(reread, reread.perform())
        check(session.items.count == 1, "panels: reading the same split again replaces it")

        session.choose(.kaggle)
        session.kaggle.query = "support tweets"
        let kSearch = session.kaggle.search()!
        session.kaggle.finish(kSearch, kSearch.perform())
        let hit = session.kaggle.results[0]
        check(session.kaggle.status == "1 dataset from Kaggle's first page of results." && KagglePanel.title(hit) == "Support tweets"
              && KagglePanel.resultDetail(hit) == "acme/support-tweets · 560 downloads · usability 9.1 of 10" && KagglePanel.resultPills(hit).map(\.text) == ["4 KB", "CC BY-NC-SA 4.0"],
              "panels: Kaggle results show title, downloads, usability, size and licence")
        let kOpen = session.kaggle.open(hit)
        session.kaggle.finish(kOpen, kOpen.perform())
        check(session.kaggle.files.count == 4 && session.kaggle.file?.name == "sample.csv" && session.kaggle.factPills.map(\.text) == ["CC BY-NC-SA 4.0", "Version 7", "Usability 9.1 of 10"]
              && session.kaggle.factLine == "acme/support-tweets · Replies from brands" && KagglePanel.fileDetail(session.kaggle.files[2]) == "9 bytes · this file type cannot be imported",
              "panels: a Kaggle dataset lists its files, starting on the smallest readable one")
        session.kaggle.chooseFile(2)
        session.kaggle.chooseFile(3)
        check(session.kaggle.file?.name == "sample.csv" && KagglePanel.fileDetail(session.kaggle.files[3]) == "9 bytes · this file name cannot be stored safely",
              "panels: a file that cannot be imported or stored cannot be chosen")
        let download = session.kaggle.download(root: root)!
        check(session.finishKaggle(download, download.perform()) == nil && session.items.count == 2 && session.name == "support-chats" && session.source == .files
              && session.current?.table.file == "acme/support-tweets · sample.csv", "panels: a Kaggle file joins the same mapping step")

        let checkJob = session.startCheck()
        session.finish(checkJob, checkJob.perform())
        check(session.stage == .check && session.report?.examples.count == 252 && session.canSave, "panels: both sources are checked together")
        let saved = session.save(root: root)
        let record = try Store.readJSON(root.appendingPathComponent("datasets/\(saved?.id ?? "").source"))
        let names = (record?["Files"]?.array ?? []).compactMap { $0["Format"]?.string }
        check(saved != nil && names == ["Parquet", "CSV"] && record?["Files"]?.array?.first?["Origin"]?.string?.hasSuffix("(Parquet copy of \(main))") == true && record?["Tokens"]?.isNull == true,
              "panels: the saved record names each source and how it was read")

        // Failures stay in the panel that caused them.
        session = AddDatasetSession(hub: hubClient, kaggle: KaggleClient(transport: kaggleWeb))
        let missing = session.hub.open(HubDataset(id: "acme/missing", license: "", tags: [], downloads: 0, likes: 0, updated: "", gated: false))
        check(session.hub.finish(missing, missing.perform()) == nil && session.hub.reviewError == "The dataset was not found, or your account cannot open it.", "panels: a review that fails says why")
        let stopped = session.hub.open(session.hub.opened!)
        session.stopSources()
        _ = session.hub.finish(stopped, stopped.perform())
        check(stopped.isCancelled && session.hub.reviewError == nil, "panels: stopping leaves no error behind")
    }
}
