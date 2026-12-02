import AiGymCore
import Foundation

/// The Models features ported from Windows: managed llama.cpp and Python installs, GPU detection and telemetry, memory
/// fit estimates, Hugging Face model search and resumable downloads, and the packed GPTQ/AWQ runtime surface.
/// Archives are built here, the network answers from memory and helper programs are faked, so nothing real runs.
enum ModelRuntimeChecks {
    // MARK: Fakes

    struct Reply { var status = 200; var body = Data(); var location: String?; var headers: [String: String] = [:] }

    /// Answers GETs from a handler, writing 2xx bodies to the file asked for and enforcing the byte limit.
    final class Web: WebTransport, @unchecked Sendable {
        var handler: (URL, [String: String]) throws -> Reply
        var requests: [(url: String, headers: [String: String])] = []
        let lock = NSLock()
        init(_ handler: @escaping (URL, [String: String]) throws -> Reply) { self.handler = handler }

        func get(_ url: URL, headers: [String: String], file: URL?, limit: Int64, progress: ((Int64, Int64?) -> Void)?, cancel: Cancellation?) throws -> WebAnswer {
            lock.lock(); requests.append((url.absoluteString, headers)); lock.unlock()
            let reply = try handler(url, headers)
            if (200..<300).contains(reply.status) && Int64(reply.body.count) > limit { throw DatasetError("The answer is larger than expected.") }
            if let file, (200..<300).contains(reply.status) {
                try reply.body.write(to: file)
                progress?(Int64(reply.body.count), Int64(reply.body.count))
                return WebAnswer(status: reply.status, location: reply.location, length: Int64(reply.body.count), headers: reply.headers)
            }
            return WebAnswer(status: reply.status, location: reply.location, length: Int64(reply.body.count), body: reply.body, headers: reply.headers)
        }
    }

    /// Runs nothing: a handler decides the exit code and output, which is written to the log as a real run would.
    final class Runner: ProcessRunner, @unchecked Sendable {
        var handler: (String, [String], [String: String?]) -> (Int32, String)
        var calls: [(String, [String])] = []
        init(_ handler: @escaping (String, [String], [String: String?]) -> (Int32, String)) { self.handler = handler }
        func run(_ executable: String, _ arguments: [String], environment: [String: String?], directory: URL?, log: URL?,
                 timeout: TimeInterval, cancel: Cancellation?) throws -> ProcessResult {
            calls.append((executable, arguments))
            let (code, output) = handler(executable, arguments, environment)
            if let log {
                try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(output.utf8).write(to: log)
            }
            return ProcessResult(code: code, output: output)
        }
    }

    // MARK: Archives

    struct TarItem { var name: String; var type: UInt8 = 0x30; var data = Data(); var link = ""; var mode = 0o644 }

    static func header(_ name: String, type: UInt8, size: Int, link: String, mode: Int) -> [UInt8] {
        var h = [UInt8](repeating: 0, count: 512)
        func put(_ text: String, _ at: Int, _ width: Int) { for (i, b) in Array(text.utf8).prefix(width).enumerated() { h[at + i] = b } }
        put(name, 0, 100)
        put(String(format: "%07o", mode), 100, 8)
        put("0000000", 108, 8); put("0000000", 116, 8)
        put(String(format: "%011o", size), 124, 12)
        put("00000000000", 136, 12)
        h[156] = type
        put(link, 157, 100)
        put("ustar", 257, 6); put("00", 263, 2)
        for i in 148..<156 { h[i] = 0x20 }
        let sum = h.reduce(0) { $0 + Int($1) }
        put(String(format: "%06o", sum), 148, 6); h[154] = 0; h[155] = 0x20
        return h
    }

    static func tar(_ items: [TarItem]) -> Data {
        var out = [UInt8]()
        func block(_ name: String, _ type: UInt8, _ data: Data, _ link: String, _ mode: Int) {
            out += header(name, type: type, size: data.count, link: link, mode: mode)
            out += [UInt8](data)
            out += [UInt8](repeating: 0, count: (512 - data.count % 512) % 512)
        }
        for item in items {
            if item.name.utf8.count > 99 {
                // A pax record carries the long name.
                let body = " path=\(item.name)\n"
                var length = body.utf8.count + 2
                while String(length).utf8.count + body.utf8.count != length { length = String(length).utf8.count + body.utf8.count }
                block("PaxHeader", 0x78, Data((String(length) + body).utf8), "", 0o644)
                block(String(item.name.suffix(90)), item.type, item.data, item.link, item.mode)
            } else {
                block(item.name, item.type, item.data, item.link, item.mode)
            }
        }
        out += [UInt8](repeating: 0, count: 1024)
        return Data(out)
    }

    static func gzip(_ data: Data, _ folder: URL) throws -> Data {
        let input = folder.appendingPathComponent("gz-\(UUID().uuidString).tar")
        try data.write(to: input)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: FileManager.default.isExecutableFile(atPath: "/usr/bin/gzip") ? "/usr/bin/gzip" : "/bin/gzip")
        process.arguments = ["-n", input.path]
        try process.run(); process.waitUntilExit()
        let output = URL(fileURLWithPath: input.path + ".gz")
        defer { try? FileManager.default.removeItem(at: output) }
        return try Data(contentsOf: output)
    }

    static func pin(_ url: String, _ data: Data) -> ModelRuntimes.Pin { .init(url, Int64(data.count), SHA256.hex(bytes: [UInt8](data))) }

    static func refused(_ action: () throws -> Void) -> String? {
        do { try action(); return nil } catch { return (error as? LocalizedError)?.errorDescription ?? "\(error)" }
    }

    // MARK: Run

    static func run(repo: URL, scratch base: URL, check: (Bool, String) -> Void) throws {
        let root = base.appendingPathComponent("model-runtimes")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let savedRunner = ModelRuntimes.runner, savedTransport = ModelRuntimes.transport, savedArch = ManagedLlama.architecture
        defer { ModelRuntimes.runner = savedRunner; ModelRuntimes.transport = savedTransport; ManagedLlama.architecture = savedArch }
        try hashes(check)
        try pins(repo: repo, check)
        try archives(root, check)
        try llama(root, check)
        try python(root, check)
        try gpu(check)
        try memory(root, check)
        try hub(check)
        try downloads(root, check)
    }

    static func hashes(_ check: (Bool, String) -> Void) throws {
        check(SHA1.hex(Array("abc".utf8)) == "A9993E364706816ABA3E25717850C26C9CD0D89D", "SHA-1 matches the standard vector")
        check(SHA1.hex(Array("blob 6\0hello\n".utf8)).lowercased() == "ce013625030ba8dba906f756967f9e9ca394464a", "Git blob SHA-1 matches git hash-object")
        check(SHA1.hex(Array(repeating: UInt8(0x61), count: 1000)) == "291E9A6C66994949B57BA5E650361E98FC36B1BA", "SHA-1 crosses block boundaries")
    }

    static func pins(repo: URL, _ check: (Bool, String) -> Void) throws {
        let manifest = try Store.readJSON(repo.appendingPathComponent("windows/scripts/LlamaRuntime.json"))
        check(manifest?["Tag"]?.string == ManagedLlama.tag, "managed llama.cpp pins the same release tag as Windows")
        let bootstrap = text(repo.appendingPathComponent("windows/scripts/Bundle-PythonBootstrap.ps1"))
        let ours = ManagedPython.uvPins.values.map(\.url) + ManagedPython.cpythonPins.values.map(\.url)
        check(bootstrap.contains("uv/releases/download/0.13.5/") && ours.allSatisfy { $0.contains("/0.13.5/") || $0.contains("/20261124/cpython-3.12.16") }
              && bootstrap.contains("20261124/cpython-3.12.16"), "managed Python pins the uv and CPython releases Windows bundles")
        check(ManagedLlama.pins.values.allSatisfy { $0.url.hasPrefix("https://github.com/ggml-org/llama.cpp/releases/download/\(ManagedLlama.tag)/llama-\(ManagedLlama.tag)-bin-macos-") && $0.sha256.count == 64 && $0.size > 1_000_000 },
              "macOS llama.cpp archives are pinned by size and SHA-256")
    }

    static func archives(_ root: URL, _ check: (Bool, String) -> Void) throws {
        let fm = FileManager.default
        let folder = root.appendingPathComponent("tar")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        func write(_ items: [TarItem]) throws -> URL {
            let url = folder.appendingPathComponent("t-\(UUID().uuidString).tar")
            try tar(items).write(to: url)
            return url
        }
        let longName = "top/" + String(repeating: "deep/", count: 25) + "file.txt"
        let good = try write([TarItem(name: "top/", type: 0x35, mode: 0o755), TarItem(name: "top/bin", data: Data("#!/bin/sh\n".utf8), mode: 0o755),
                              TarItem(name: "top/lib.1.dylib", data: Data("lib".utf8)), TarItem(name: "top/lib.dylib", type: 0x32, link: "lib.1.dylib"),
                              TarItem(name: "top/._bin", data: Data("apple double".utf8)), TarItem(name: longName, data: Data("long".utf8))])
        let entries = try TarArchive.entries(good)
        check(entries.map(\.name) == ["top/", "top/bin", "top/lib.1.dylib", "top/lib.dylib", longName], "tar listing reads ustar, links and pax long names, skipping AppleDouble")
        let out = folder.appendingPathComponent("good")
        try TarArchive.extract(good, into: out, cancel: nil) { $0.name }
        check(text(out.appendingPathComponent("top/bin")) == "#!/bin/sh\n" && fm.isExecutableFile(atPath: out.appendingPathComponent("top/bin").path)
              && (try? fm.destinationOfSymbolicLink(atPath: out.appendingPathComponent("top/lib.dylib").path)) == "lib.1.dylib"
              && text(out.appendingPathComponent(longName)) == "long", "safe archives unpack with modes and in-folder links")
        let gz = folder.appendingPathComponent("good.tar.gz")
        try gzip(try Data(contentsOf: good), folder).write(to: gz)
        let unzipped = folder.appendingPathComponent("good-again.tar")
        try TarArchive.gunzip(gz, to: unzipped, cancel: nil)
        check(try Data(contentsOf: unzipped) == (try Data(contentsOf: good)), ".tar.gz is uncompressed with the system gzip")

        let cases: [(String, [TarItem])] = [
            ("a parent-folder entry", [TarItem(name: "top/../../escape", data: Data("x".utf8))]),
            ("an absolute entry", [TarItem(name: "/tmp/escape", data: Data("x".utf8))]),
            ("a link that climbs out", [TarItem(name: "top/out", type: 0x32, link: "../../etc/passwd")]),
            ("an absolute link", [TarItem(name: "top/out", type: 0x32, link: "/etc/passwd")]),
            ("a hard link", [TarItem(name: "top/hard", type: 0x31, link: "top/bin")]),
            ("a write through a link", [TarItem(name: "top/dir", type: 0x32, link: "real"), TarItem(name: "top/dir/file", data: Data("x".utf8))]),
            ("a repeated name", [TarItem(name: "top/a", data: Data("1".utf8)), TarItem(name: "top/a", data: Data("2".utf8))]),
        ]
        for (label, items) in cases {
            let target = folder.appendingPathComponent("bad-\(UUID().uuidString)")
            let error = refused { try TarArchive.extract(try write(items), into: target, cancel: nil) { $0.name } }
            check(error != nil && !fm.fileExists(atPath: folder.deletingLastPathComponent().appendingPathComponent("escape").path), "unpacking refuses \(label)")
        }
        var skipped = [TarItem(name: "top/bin", data: Data("ok".utf8), mode: 0o755), TarItem(name: "top/hard", type: 0x31, link: "top/bin")]
        let partial = folder.appendingPathComponent("partial")
        try TarArchive.extract(try write(skipped), into: partial, cancel: nil) { $0.name == "top/bin" ? "bin" : nil }
        check(fm.fileExists(atPath: partial.appendingPathComponent("bin").path) && !fm.fileExists(atPath: partial.appendingPathComponent("hard").path),
              "only chosen entries are unpacked, to names AI Gym picks")
        skipped[0].name = "top/../bin"
        check(refused { try TarArchive.extract(try write(skipped), into: folder.appendingPathComponent("p2"), cancel: nil) { _ in nil } } != nil,
              "an unsafe name is refused even when it is not chosen")
    }

    static func llama(_ root: URL, _ check: (Bool, String) -> Void) throws {
        let fm = FileManager.default
        ManagedLlama.architecture = "arm64"
        let url = "https://github.com/ggml-org/llama.cpp/releases/download/\(ManagedLlama.tag)/llama-\(ManagedLlama.tag)-bin-macos-arm64.tar.gz"
        let archive = try gzip(tar([TarItem(name: "llama-\(ManagedLlama.tag)/", type: 0x35, mode: 0o755),
                                    TarItem(name: "llama-\(ManagedLlama.tag)/llama-server", data: Data("server".utf8), mode: 0o755),
                                    TarItem(name: "llama-\(ManagedLlama.tag)/llama-cli", data: Data("cli".utf8), mode: 0o755),
                                    TarItem(name: "llama-\(ManagedLlama.tag)/libllama.0.dylib", data: Data("lib".utf8)),
                                    TarItem(name: "llama-\(ManagedLlama.tag)/libllama.dylib", type: 0x32, link: "libllama.0.dylib"),
                                    TarItem(name: "llama-\(ManagedLlama.tag)/LICENSE", data: Data("MIT".utf8))]), root)
        let savedPins = ManagedLlama.pins
        defer { ManagedLlama.pins = savedPins }
        ManagedLlama.pins = ["arm64": pin(url, archive)]
        let cdn = "https://release-assets.githubusercontent.com/github-production-release-asset/llama.tar.gz"
        let web = Web { requested, _ in
            if requested.absoluteString == url { return Reply(status: 302, location: cdn) }
            if requested.absoluteString == cdn { return Reply(body: archive) }
            return Reply(status: 404)
        }
        ModelRuntimes.transport = web
        var gpuWorks = true
        let runner = Runner { exe, args, _ in
            if args == ["--list-devices"] { return gpuWorks ? (0, "Available devices:\n  MTL0: Apple M2 Pro (21845 MiB, 21844 MiB free)\n") : (0, "Available devices:\n") }
            if args == ["--version"] { return (0, "version: 12716") }
            return (1, "unexpected \(exe)")
        }
        ModelRuntimes.runner = runner
        check(ManagedLlama.backends == ["metal", "cpu"] && ManagedLlama.name("metal") == "Apple Metal", "Apple silicon offers Metal and CPU builds")
        check(ManagedLlama.installed("metal") == nil && ManagedLlama.resolve(.object([]), gpu: true).isEmpty, "nothing is managed before setup")
        gpuWorks = false
        check(refused { try ManagedLlama.install("metal", progress: { _ in }, cancel: nil) }?.contains("could not start the GPU") == true && ManagedLlama.installed("metal") == nil,
              "a Metal build that finds no GPU is not installed")
        gpuWorks = true
        var messages: [String] = []
        try ManagedLlama.install("metal", progress: { messages.append($0) }, cancel: nil)
        let server = ManagedLlama.installed("metal")
        let folder = ManagedLlama.folder("metal")
        check(server == folder.appendingPathComponent("llama-server").path && folder.lastPathComponent == "\(ManagedLlama.tag)-metal", "the verified build lands in runtimes/llama.cpp/<tag>-metal")
        check(text(folder.appendingPathComponent("verified.json")) == "{\"Tag\":\"\(ManagedLlama.tag)\",\"Backend\":\"metal\"}", "verified.json is written as Windows writes it")
        check(!fm.fileExists(atPath: folder.appendingPathComponent("llama-cli").path) && fm.fileExists(atPath: folder.appendingPathComponent("libllama.0.dylib").path)
              && (try? fm.destinationOfSymbolicLink(atPath: folder.appendingPathComponent("libllama.dylib").path)) == "libllama.0.dylib",
              "only llama-server and its libraries are unpacked")
        check(messages.contains { $0.hasPrefix("Extracting verified") } && runner.calls.contains { $0.1 == ["--list-devices"] }, "install reports progress and checks the GPU")
        check(ManagedLlama.installed("cpu") == server && ManagedLlama.resolve(.object([]), gpu: false) == server && ManagedLlama.resolve(.object([]), gpu: true) == server,
              "the arm64 build serves both Metal and CPU")
        let custom: JSON = .object([("LlamaServer", "/opt/llama-server"), ("UseManagedLlama", .null)])
        check(!ManagedLlama.usesManaged(custom) && ManagedLlama.resolve(custom, gpu: true) == "/opt/llama-server"
              && ManagedLlama.usesManaged(custom.setting("UseManagedLlama", true)), "a saved custom llama-server wins unless managed is chosen")
        check(((try? fm.contentsOfDirectory(atPath: ManagedLlama.root.path)) ?? []).allSatisfy { !$0.contains(".partial-") }, "no staging folders are left behind")

        // Integrity and host rules.
        try fm.removeItem(at: folder)
        ManagedLlama.pins = ["arm64": .init(url, Int64(archive.count), String(repeating: "0", count: 64))]
        check(refused { try ManagedLlama.install("metal", progress: { _ in }, cancel: nil) } == "The downloaded runtime did not match the pinned size and SHA-256."
              && ManagedLlama.installed("metal") == nil, "a download that does not match its pin is discarded")
        ManagedLlama.pins = ["arm64": pin(url, archive)]
        web.handler = { requested, _ in requested.absoluteString == url ? Reply(status: 302, location: "https://example.com/llama.tar.gz") : Reply(body: archive) }
        check(refused { try ManagedLlama.install("metal", progress: { _ in }, cancel: nil) } == "The runtime download redirected outside GitHub.", "redirects may not leave GitHub")
        web.handler = { _, _ in Reply(body: archive + Data([0])) }
        check(refused { try ManagedLlama.install("metal", progress: { _ in }, cancel: nil) } == "The runtime download is larger than expected.", "no more bytes than pinned are accepted")

        // Intel Macs get the CPU-only x64 build.
        ManagedLlama.architecture = "x64"
        check(ManagedLlama.backends == ["cpu"] && refused { try ManagedLlama.install("metal", progress: { _ in }, cancel: nil) }?.contains("Apple silicon") == true,
              "Intel Macs offer the CPU build only")
        let intel = GraphicsAdapter(name: "AMD Radeon Pro 5500M", vendor: 0x1002, dedicatedBytes: 8 << 30, unified: false)
        check(GraphicsAdapters.recommend(intel) == nil, "no GPU llama.cpp build is recommended on an Intel Mac")
        ManagedLlama.architecture = "arm64"
        check(GraphicsAdapters.recommend(GraphicsAdapter(name: "Apple M2 Pro", vendor: 0x106b, dedicatedBytes: 0, unified: true)) == "metal", "Apple silicon is recommended Metal")
    }

    static func python(_ root: URL, _ check: (Bool, String) -> Void) throws {
        let fm = FileManager.default
        ManagedLlama.architecture = "arm64"
        let uvURL = "https://github.com/astral-sh/uv/releases/download/0.13.5/uv-aarch64-apple-darwin.tar.gz"
        let pyURL = "https://github.com/astral-sh/python-build-standalone/releases/download/20261124/cpython-3.12.16%2B20261124-aarch64-apple-darwin-install_only_stripped.tar.gz"
        let uv = try gzip(tar([TarItem(name: "uv-aarch64-apple-darwin/uv", data: Data("uv".utf8), mode: 0o755),
                               TarItem(name: "uv-aarch64-apple-darwin/uvx", data: Data("uvx".utf8), mode: 0o755)]), root)
        let cpython = try gzip(tar([TarItem(name: "python/bin/python3.12", data: Data("py".utf8), mode: 0o755),
                                    TarItem(name: "python/bin/python3", type: 0x32, link: "python3.12"),
                                    TarItem(name: "python/lib/python3.12/os.py", data: Data("# os".utf8))]), root)
        let savedUv = ManagedPython.uvPins, savedPy = ManagedPython.cpythonPins
        defer { ManagedPython.uvPins = savedUv; ManagedPython.cpythonPins = savedPy }
        ManagedPython.uvPins = ["arm64": pin(uvURL, uv)]
        ManagedPython.cpythonPins = ["arm64": pin(pyURL, cpython)]
        ModelRuntimes.transport = Web { url, _ in url.absoluteString == uvURL ? Reply(body: uv) : url.absoluteString == pyURL ? Reply(body: cpython) : Reply(status: 404) }
        var steps: [[String]] = []
        var environments: [[String: String?]] = []
        var probeFails = false
        ModelRuntimes.runner = Runner { exe, args, env in
            if exe.hasSuffix("/uv") {
                steps.append(args); environments.append(env)
                if args.contains("venv"), let stage = args.last {
                    try? fm.createDirectory(atPath: stage + "/bin", withIntermediateDirectories: true)
                    fm.createFile(atPath: stage + "/bin/python3", contents: Data("venv".utf8), attributes: [.posixPermissions: 0o755])
                }
                return (0, "ok")
            }
            if let index = args.firstIndex(of: "--result") {
                let result = probeFails ? "{\"Error\":\"ValueError: PyTorch found no GPU\"}" : "{\"Device\":\"cpu\",\"DeviceName\":\"CPU\",\"FreeBytes\":null,\"TotalBytes\":null,\"Error\":null}"
                try? Data(result.utf8).write(to: URL(fileURLWithPath: args[index + 1]))
                return (probeFails ? 1 : 0, "")
            }
            return (1, "unexpected")
        }
        let recipe = try ManagedPython.recipe("cpu")
        check(recipe.torch == "torch==2.14.1" && recipe.index == "https://pypi.org/simple", "Apple silicon installs PyPI's PyTorch, which includes MPS")
        check(ManagedPython.installed(recipe, packed: false) == nil, "no Python runtime before setup")
        var messages: [String] = []
        let plan = try ManagedPython.install(recipe, gpu: nil, soleDevice: false, training: true, packed: false, progress: { messages.append($0) }, cancel: nil)
        let installed = ManagedPython.installed(recipe, packed: false)
        check(installed == ManagedPython.root.appendingPathComponent("macos-arm64-2141/bin/python3").path && plan.python == installed && plan.device == "cpu" && !plan.gpu,
              "the isolated environment is installed, checked and recorded")
        check(text(ManagedPython.root.appendingPathComponent("macos-arm64-2141/verified.json")) == "{\"ready\":true,\"Id\":\"macos-arm64-2141\",\"Torch\":\"torch==2.14.1\"}",
              "verified.json records the recipe as Windows does")
        check(fm.isExecutableFile(atPath: ManagedPython.root.appendingPathComponent("uv-0.13.5/uv").path)
              && (try? fm.destinationOfSymbolicLink(atPath: ManagedPython.root.appendingPathComponent("cpython-3.12.16/python/bin/python3").path)) == "python3.12",
              "uv and CPython are unpacked from their pinned archives")
        check(steps.count == 3 && steps[0].starts(with: ["--no-config", "venv", "--python"]) && steps[0].contains("--no-python-downloads")
              && steps[1].contains("torch==2.14.1") && steps[1].contains("--only-binary") && steps[2].contains("transformers==5.5.0") && steps[2].contains("peft==0.18.1"),
              "uv creates the environment, then installs PyTorch and the Transformers packages")
        check(environments.allSatisfy { $0["PYTHONPATH"] == .some(nil) && $0["UV_INDEX_URL"] == .some(nil) && ($0["UV_CACHE_DIR"] ?? nil)?.hasSuffix("python-v1/wheel-cache") == true },
              "setup ignores the person's Python and uv configuration")
        check(messages.contains("Creating the isolated Python environment…") && messages.contains { $0.hasPrefix("Downloading and installing PyTorch") }, "Python setup reports each step")
        probeFails = true
        check(refused { _ = try ManagedPython.probe(installed!, backend: "cpu", gpu: nil, soleDevice: false, training: true, packed: false, cancel: nil) } == "ValueError: PyTorch found no GPU",
              "a failed runtime check shows the script's error")
        check(refused { _ = try ManagedPython.probe("/usr/bin/env", backend: "cpu", gpu: nil, soleDevice: false, training: false, packed: false, cancel: nil) } == "The selected Python executable is unavailable.",
              "only a Python interpreter is probed")
        probeFails = false
        check(refused { _ = try ManagedPython.recipe("cuda") }?.contains("not available for macOS") == true && ManagedPython.backend(GraphicsAdapter(name: "Apple M2", vendor: 0x106b, dedicatedBytes: 0, unified: true)) == "mps"
              && (try? ManagedPython.recipe("mps"))?.id == (try? ManagedPython.recipe("cpu"))?.id && ManagedPython.label("mps:0") == "Apple Metal (MPS)" && TrainingSpec.validDevice("mps:0"),
              "an Apple GPU uses Metal (mps), from the same environment as CPU")
        ManagedLlama.architecture = "x64"
        check(refused { _ = try ManagedPython.recipe("cpu") }?.contains("Intel Macs") == true, "Intel Macs are told PyTorch has no current build for them")
        ManagedLlama.architecture = "arm64"

        // The packed GPTQ/AWQ runtime: the same surface, and Windows' requirement explained.
        check(QuantizedRuntime.marker == "aigym-quantized-runtime.json" && QuantizedRuntime.legacyMarker == "dbcowboy-quantized-runtime.json" && !QuantizedRuntime.isPrepared,
              "the quantized runtime markers match Windows")
        let error = refused { _ = try QuantizedRuntime.prepare(installed!, cancel: nil, progress: { _ in }) }
        let setupCall = (ModelRuntimes.runner as? Runner)?.calls.last
        check(error?.contains("Setup log:") == true && setupCall?.0 == installed! && setupCall?.1.contains { $0.hasSuffix("Setup-QuantizedRuntime.py") } == true
              && setupCall?.1.contains("--target") == true && setupCall?.1.contains("--manifest") == true,
              "quantized setup runs Setup-QuantizedRuntime.py with the chosen Python, and a setup that does not finish names its log")
        check(QuantizedRuntime.macRequirement.hasPrefix("This packed GPTQ/AWQ runtime supports CPU and NVIDIA CUDA on Windows.") && QuantizedRuntime.macRequirement.contains("run on the CPU"),
              "the Mac explains that packed models run on the CPU")
        let folder = QuantizedRuntime.folder
        try fm.createDirectory(at: folder.appendingPathComponent("bin"), withIntermediateDirectories: true)
        fm.createFile(atPath: QuantizedRuntime.managedPython, contents: Data(), attributes: [.posixPermissions: 0o755])
        try Data("{\"ready\":true}".utf8).write(to: folder.appendingPathComponent(QuantizedRuntime.legacyMarker))
        check(QuantizedRuntime.isPrepared, "a runtime prepared under the earlier marker name still counts")
        try fm.removeItem(at: folder)
    }

    static func gpu(_ check: (Bool, String) -> Void) throws {
        let silicon = """
        {"SPDisplaysDataType":[{"_name":"Apple M2 Pro","sppci_model":"Apple M2 Pro","sppci_cores":"19","sppci_vendor":"sppci_vendor_Apple","spdisplays_mtlgpufamilysupport":"spdisplays_metal3","sppci_device_type":"spdisplays_gpu"}]}
        """
        let intel = """
        {"SPDisplaysDataType":[{"_name":"Intel UHD Graphics 630","sppci_model":"Intel UHD Graphics 630","spdisplays_vendor":"sppci_vendor_intel","spdisplays_vram_shared":"1536 MB","spdisplays_mtlgpufamilysupport":"spdisplays_metal3"},{"_name":"AMD Radeon Pro 5500M","sppci_model":"AMD Radeon Pro 5500M","spdisplays_vendor-id":"0x1002","spdisplays_vram":"8 GB","spdisplays_mtlgpufamilysupport":"spdisplays_metal3"}]}
        """
        let apple = GraphicsAdapters.parseDisplays(silicon)
        check(apple == [GraphicsAdapter(name: "Apple M2 Pro", vendor: 0x106b, dedicatedBytes: 0, unified: true, cores: 19, metal: "Metal 3")], "system_profiler reports an Apple GPU with unified memory")
        let discrete = GraphicsAdapters.parseDisplays(intel)
        check(discrete.map(\.name) == ["AMD Radeon Pro 5500M", "Intel UHD Graphics 630"] && discrete[0].vendor == 0x1002 && discrete[0].dedicatedBytes == 8 << 30
              && discrete[1].vendor == 0x8086 && discrete[1].dedicatedBytes == 0, "discrete adapters come first, with their dedicated memory")
        check(GraphicsAdapters.parseDisplays("not json").isEmpty, "unreadable system_profiler output reports no adapter")
        let devices = GraphicsAdapters.parseLlamaDevices("Available devices:\n  MTL0: Apple M2 Pro (21845 MiB, 20000 MiB free)\n  BLAS: Accelerate\n")
        check(devices == [LlamaDevice(id: "MTL0", name: "Apple M2 Pro", totalMiB: 21845, freeMiB: 20000)]
              && GraphicsAdapters.selectDevice(devices, apple[0], backend: "metal")?.id == "MTL0", "llama.cpp's Metal device is read and matched")
        check(GpuTelemetry.reportedBudget(devices[0])?.adapters.first?.freeMiB == 20000, "a llama.cpp device line gives a memory budget")
        check(GpuTelemetry.parseUtilization(#"| |   "PerformanceStatistics" = {"In use system memory"=123,"Device Utilization %"=37,"Renderer Utilization %"=30}"#) == 37,
              "ioreg gives the GPU's utilisation")
        let vm = "Mach Virtual Memory Statistics: (page size of 16384 bytes)\nPages free:                               65536.\nPages active:                            100.\nPages inactive:                           65536.\nPages speculative:                        0.\n"
        check(GpuTelemetry.parseAvailable(vm) == 2 * 65536 * 16384, "vm_stat gives the memory macOS can hand out")
        let saved = ModelRuntimes.runner
        defer { ModelRuntimes.runner = saved }
        ModelRuntimes.runner = Runner { exe, args, _ in
            if exe.hasSuffix("ioreg") { return (0, #""Device Utilization %"=12"#) }
            if exe.hasSuffix("vm_stat") { return (0, vm) }
            if args == ["--list-devices"] { return (0, "MTL0: Apple M2 Pro (21845 MiB, 21845 MiB free)") }
            return (1, "")
        }
        // Linux has neither ioreg nor vm_stat, so the reading falls back exactly as a Mac without those tools would.
        let sample = GpuTelemetry.read(apple[0])
        check(sample.unified && sample.adapters.first?.name == "Apple M2 Pro" && sample.adapters.first?.totalMiB != nil, "a unified-memory reading names the chip and its working set")
        let built = GpuSample(at: Date(), adapters: [GpuReading(id: "MTL0", name: "Apple M2 Pro", load: 12, totalMiB: 21845, usedMiB: 5845, freeMiB: 16000, driver: "Metal 3")],
                              processError: "Per-process readings are unavailable for this GPU.", matchedServingDevice: true, unified: true)
        let shown = GpuTelemetry.summary(apple[0], built)
        check(shown.name == "Apple M2 Pro · 19-core GPU" && shown.stats == "GPU 12% · Unified memory 5.7 GiB used / 21.3 GiB total · 15.6 GiB free"
              && shown.processes == "Per-process readings are unavailable for this GPU." && shown.usedPercent != nil, "the GPU panel shows Windows' facts for unified memory")
        check(GpuTelemetry.summary(nil, nil).stats == "macOS did not report a hardware GPU." && GpuTelemetry.summary(discrete[0], nil).stats == "8.0 GiB dedicated memory · Live memory budget unavailable",
              "without a reading the panel says what it knows")
        check(GpuTelemetry.forDevice(built, "Apple M2 Pro")?.matchedServingDevice == true && GpuTelemetry.forDevice(built, "Radeon") == nil, "readings are matched to the chosen adapter by name")
    }

    /// A GGUF header: magic, version 3, tensor count, metadata.
    static func gguf(_ values: [(String, UInt32, Data)]) -> Data {
        var data = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func str(_ s: String) { u64(UInt64(s.utf8.count)); data.append(contentsOf: Array(s.utf8)) }
        u32(0x46554747); u32(3); u64(1); u64(UInt64(values.count))
        for (key, type, value) in values { str(key); u32(type); data.append(value) }
        return data
    }

    static func memory(_ root: URL, _ check: (Bool, String) -> Void) throws {
        func u32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        func text(_ s: String) -> Data { withUnsafeBytes(of: UInt64(s.utf8.count).littleEndian) { Data($0) } + Data(s.utf8) }
        let header = gguf([("general.architecture", 8, text("llama")), ("llama.block_count", 4, u32(32)), ("llama.context_length", 4, u32(8192)),
                           ("llama.embedding_length", 4, u32(4096)), ("llama.attention.head_count", 4, u32(32)), ("llama.attention.head_count_kv", 4, u32(8))])
        let file = root.appendingPathComponent("tiny.gguf")
        try (header + Data(count: 4096)).write(to: file)
        let model = LocalModel(name: "tiny", path: file.path, format: "GGUF", task: "Chat", note: "llama.cpp", size: Int64(header.count + 4096))
        let profile = ModelMemory.read(model)
        check(profile.unknown == nil && profile.maxContext == 8192 && profile.kvBytesPerToken == 32 * 8 * 256 * 2 && profile.weightBytes == Double(header.count + 4096)
              && profile.basis == "GGUF file size, FP16 KV cache and bounded prompt batching", "a GGUF header gives the KV cache per token and declared context")
        check(ModelMemory.ggufContext(header) == 8192, "the declared context is read from a GGUF prefix")
        check(ModelMemory.read(LocalModel(name: "x", path: file.path, format: "GGUF", task: "Inventory only", note: "", size: 0)).unknown == "This file has no managed serving adapter.",
              "inventory-only files get no estimate")
        let sample = GpuSample(at: Date(), adapters: [GpuReading(id: "MTL0", name: "Apple M2 Pro", load: nil, totalMiB: 16384, usedMiB: 0, freeMiB: 16384)], matchedServingDevice: true, unified: true)
        let fit = ModelMemory.assess(profile, sample, context: 4096)
        check(fit.state == "Likely fits" && fit.detail.hasPrefix("Estimated 1.3–1.7 GiB at 4,096 context tokens.") && fit.detail.hasSuffix("16.0 GiB free with 0.8 GiB kept spare."),
              "the fit names the estimate, the free memory and the reserve")
        let context = ModelMemory.estimateGpuContext(profile, sample)
        check(context.tokens == 8192, "the GPU context estimate stops at the declared limit")
        let small = GpuSample(at: Date(), adapters: [GpuReading(id: "MTL0", name: "Apple M2", load: nil, totalMiB: 2048, usedMiB: 1500, freeMiB: 548)], matchedServingDevice: true)
        check(ModelMemory.estimateGpuContext(profile, small).tokens == 0 && ModelMemory.assess(profile, small, context: 8192).state == "Too large for available VRAM",
              "too little free memory is reported as such")
        check(ModelMemory.assess(profile, GpuSample(at: Date().addingTimeInterval(-60), adapters: sample.adapters), context: 4096).state == "Waiting for GPU reading",
              "an old reading is not trusted")
        check(ModelMemory.contextChoices(8192) == [0, 1024, 2048, 4096, 8192] && ModelMemory.contextChoices(nil) == [0] && ModelMemory.contextChoices(3000, recommended: 2500) == [0, 1024, 2048, 2500, 3000],
              "context choices match Windows")
        check(ModelMemory.label(0) == "Auto" && ModelMemory.label(4096) == "4K" && ModelMemory.label(1_048_576) == "1M" && ModelMemory.label(3000) == "3,000", "context labels match Windows")
        check(ModelMemory.automaticContext(nil) == 2048 && ModelMemory.automaticContext(512) == 512, "automatic context matches Windows")

        // Transformers: tensor headers and config geometry.
        let folder = root.appendingPathComponent("tiny-transformers")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"model_type":"llama","num_hidden_layers":2,"num_attention_heads":4,"num_key_value_heads":2,"hidden_size":64,"vocab_size":100,"max_position_embeddings":2048}"#.utf8)
            .write(to: folder.appendingPathComponent("config.json"))
        let tensors = Data(#"{"a":{"dtype":"BF16","shape":[64,64],"data_offsets":[0,8192]},"__metadata__":{"format":"pt"}}"#.utf8)
        try (withUnsafeBytes(of: UInt64(tensors.count).littleEndian) { Data($0) } + tensors + Data(count: 8192)).write(to: folder.appendingPathComponent("model.safetensors"))
        let transformers = ModelMemory.read(LocalModel(name: "t", path: folder.path, format: "safetensors · llama", task: "Chat", note: "", size: 8192))
        check(transformers.unknown == nil && transformers.weightBytes == 8192 && transformers.kvBytesPerToken == 2 * 2 * 2 * 16 * 2 && transformers.maxContext == 2048
              && transformers.workspacePerToken == 64 * 12 + 400, "safetensors headers and the config give a Transformers estimate")
        check(ModelMemory.configContext(try JSONParser.parse(#"{"text_config":{"max_position_embeddings":32768},"max_position_embeddings":4096}"#)) == 32768,
              "a multimodal config's text context is used")
    }

    static let repoId = "acme/tiny-chat", revision = "0123456789abcdef0123456789abcdef01234567"
    static let weights = Data((0..<3000).map { UInt8($0 % 251) }), config = Data(#"{"model_type":"llama","max_position_embeddings":4096}"#.utf8)

    static func blob(_ data: Data) -> String { SHA1.hex(Array("blob \(data.count)\0".utf8) + [UInt8](data)).lowercased() }

    static func hubWeb(served: @escaping (String, Data, [String: String]) -> Reply = { _, data, headers in
        if let range = headers["Range"], let start = Int(range.dropFirst(6).split(separator: "-").first ?? "") {
            return Reply(status: 206, body: data.dropFirst(start), headers: ["Content-Range": "bytes \(start)-\(data.count - 1)/\(data.count)"])
        }
        return Reply(body: data)
    }) -> Web {
        let api = "https://huggingface.co/api/models/\(repoId)"
        let gguf = ModelRuntimeChecks.gguf([("general.architecture", 8, Data([5, 0, 0, 0, 0, 0, 0, 0]) + Data("llama".utf8)), ("llama.context_length", 4, Data([0, 0x20, 0, 0]))])
        return Web { url, headers in
            let address = url.absoluteString
            switch address {
            case "https://huggingface.co/api/models?limit=40&full=true&sort=downloads&direction=-1&search=tiny%20chat&author=unsloth&filter=gguf":
                return Reply(body: Data(#"[{"id":"unsloth/tiny-chat-GGUF","pipeline_tag":"text-generation","tags":["gguf"],"downloads":42,"lastModified":"2026-11-01T00:00:00.000Z"},{"id":"noowner"}]"#.utf8))
            case api:
                return Reply(body: Data("{\"id\":\"\(repoId)\",\"sha\":\"\(revision)\",\"gated\":\"auto\",\"pipeline_tag\":\"text-generation\",\"tags\":[\"safetensors\"],\"cardData\":{\"license\":\"apache-2.0\",\"base_model\":[\"acme/base-a\",\"acme/base-b\"]}}".utf8))
            case api + "/tree/\(revision)?recursive=true&limit=1000":
                let page = "[{\"type\":\"file\",\"path\":\"config.json\",\"size\":\(config.count),\"oid\":\"\(blob(config))\"},{\"type\":\"directory\",\"path\":\"sub\"}]"
                return Reply(body: Data(page.utf8), headers: ["Link": "<https://huggingface.co/api/models/\(repoId)/tree/\(revision)?recursive=true&limit=1000&cursor=abc>; rel=\"next\""])
            case api + "/tree/\(revision)?recursive=true&limit=1000&cursor=abc":
                let lfs = SHA256.hex(bytes: [UInt8](weights)).lowercased()
                let page = "[{\"type\":\"file\",\"path\":\"model.safetensors\",\"size\":\(weights.count),\"oid\":\"\(String(repeating: "a", count: 40))\",\"lfs\":{\"oid\":\"\(lfs)\",\"size\":\(weights.count)}},"
                    + "{\"type\":\"file\",\"path\":\"tiny-Q4_K_M.gguf\",\"size\":\(gguf.count),\"oid\":\"\(String(repeating: "b", count: 40))\",\"lfs\":{\"oid\":\"\(SHA256.hex(bytes: [UInt8](gguf)).lowercased())\"}},"
                    + "{\"type\":\"file\",\"path\":\"split-00001-of-00002.gguf\",\"size\":5,\"oid\":\"\(String(repeating: "c", count: 40))\",\"lfs\":{\"oid\":\"\(String(repeating: "d", count: 64))\"}},"
                    + "{\"type\":\"file\",\"path\":\"README.md\",\"size\":2,\"oid\":\"\(blob(Data("hi".utf8)))\"}]"
                return Reply(body: Data(page.utf8))
            case "https://huggingface.co/\(repoId)/resolve/\(revision)/config.json":
                return served("config.json", config, headers)
            case "https://huggingface.co/\(repoId)/resolve/\(revision)/README.md":
                return served("README.md", Data("hi".utf8), headers)
            case "https://huggingface.co/\(repoId)/resolve/\(revision)/model.safetensors":
                return Reply(status: 302, location: "https://cas-bridge.xethub.hf.co/xet/model.safetensors?signed=1")
            case "https://cas-bridge.xethub.hf.co/xet/model.safetensors?signed=1":
                return served("model.safetensors", weights, headers)
            case "https://huggingface.co/\(repoId)/resolve/\(revision)/tiny-Q4_K_M.gguf":
                return served("tiny-Q4_K_M.gguf", gguf, headers)
            default:
                return Reply(status: 404)
            }
        }
    }

    static func hub(_ check: (Bool, String) -> Void) throws {
        let web = hubWeb()
        let client = HubClient(token: { "hf_secret" }, transport: web)
        let found = try client.search(" tiny chat ", publisher: "Unsloth", format: "GGUF", cancel: nil)
        check(found.map(\.id) == ["unsloth/tiny-chat-GGUF"] && found[0].capability == "Chat" && found[0].format == "GGUF" && found[0].publisher == "unsloth",
              "model search asks the Hub with Windows' filters and keeps owner/name results")
        let exact = try client.search(repoId, publisher: "All publishers", format: "GGUF", cancel: nil)
        let matching = try client.search(repoId, publisher: "", format: "Safetensors", cancel: nil)
        check(exact.isEmpty && matching.map(\.id) == [repoId], "an exact ID opens that model when it matches the filters")
        let repo = try client.inspect(repoId, cancel: nil)
        check(repo.revision == revision && repo.license == "apache-2.0" && repo.gated && repo.baseModel == "acme/base-a, acme/base-b", "review reads the pinned commit, licence, gating and base model")
        check(repo.variants.map(\.name) == ["Safetensors bundle", "tiny-Q4_K_M.gguf"] || repo.variants.map(\.name) == ["tiny-Q4_K_M.gguf", "Safetensors bundle"],
              "variants are whole GGUF files and the root Safetensors bundle; an incomplete split is left out")
        let bundle = repo.variants.first { $0.format == "Safetensors" }!
        check(bundle.files.map(\.path) == ["config.json", "model.safetensors", "README.md"] && bundle.files[1].lfs && !bundle.files[0].lfs, "the bundle carries weights, configuration and readme with their hashes")
        check(web.requests.filter { $0.url.hasPrefix("https://huggingface.co/") }.allSatisfy { $0.headers["Authorization"] == "Bearer hf_secret" }, "the read token is sent to huggingface.co")
        let gguf = repo.variants.first { $0.format == "GGUF" }!
        let context = client.inspectContext(repo, gguf, cancel: nil)
        check(context.tokens == 8192 && context.source == "Pinned GGUF header" && web.requests.last?.headers["Range"] == "bytes=0-1048575", "a GGUF's context is read from a ranged header")
        check(client.inspectContext(repo, bundle, cancel: nil) == (4096, "Pinned config.json"), "a bundle's context is read from config.json")
        let split = HubClient.variants([HubFile(path: "big-00001-of-00002.gguf", size: 1, hash: "", lfs: true), HubFile(path: "big-00002-of-00002.gguf", size: 1, hash: "", lfs: true),
                                        HubFile(path: "mmproj-f16.gguf", size: 5, hash: "", lfs: true)])
        check(split.map(\.name) == ["big.gguf", "mmproj-f16.gguf"] && split[0].files.count == 2 && split[0].note.hasPrefix("Includes every shard")
              && split[1].note == "Projection companion file; not a standalone chat model.", "split GGUF shards group together and projections are labelled")
        for bad in ["../x", "a/../b", "/abs", "con.txt", "a\\b", "x.", "dir/aux", "a:b"] {
            check(refused { _ = try HubFormat.relative(bad) } != nil, "repository path \(bad) is refused")
        }
        check(refused { _ = try HubFormat.repo("acme/..x") } != nil && refused { _ = try HubFormat.repo("no-slash") } != nil, "only exact owner/model IDs are accepted")
        check(refused { _ = try HubClient.fileURL(repoId, "main", "config.json") } == "Download requires a pinned commit.", "downloads need a pinned commit")
        web.handler = { _, _ in Reply(status: 302, location: "https://evil.example/model") }
        check(refused { _ = try client.inspect(repoId, cancel: nil) } == "The Hub returned an unsupported download host.", "redirects may not leave the Hub")
        web.handler = { _, _ in Reply(status: 401) }
        check(refused { _ = try client.inspect(repoId, cancel: nil) } == "Access required. Open the model page to accept its access terms, then add a Hugging Face read token.",
              "a gated model asks for access and a token")
        check(HubFormat.size(1536) == "1,536 B" && HubFormat.size(5 << 20) == "5.0 MiB" && HubFormat.size(3 << 30) == "3.0 GiB", "sizes are shown as Windows shows them")
        check(HubClient.contentRange("bytes 10-19/20")! == (10, 19, 20) && HubClient.contentRange("bytes */20") == nil, "Content-Range is read strictly")
        check(refused { try HubToken.save("not-a-token") } == "Enter a Hugging Face token beginning with hf_.", "the Hugging Face access dialog accepts hf_ tokens only")
    }

    static func downloads(_ root: URL, _ check: (Bool, String) -> Void) throws {
        let fm = FileManager.default
        let data = root.appendingPathComponent("download-profile")
        let storage = root.appendingPathComponent("model-storage")
        try fm.createDirectory(at: storage, withIntermediateDirectories: true)
        // The first weights request breaks off halfway; the retry must ask for the rest only.
        var broken = true
        var ranges: [String] = []
        let web = hubWeb { name, bytes, headers in
            if let range = headers["Range"] { ranges.append(name + " " + range) }
            if name == "model.safetensors" && broken {
                broken = false
                return Reply(status: 200, body: bytes.prefix(1000))
            }
            if let range = headers["Range"], let start = Int(range.dropFirst(6).split(separator: "-").first ?? "") {
                return Reply(status: 206, body: bytes.dropFirst(start), headers: ["Content-Range": "bytes \(start)-\(bytes.count - 1)/\(bytes.count)"])
            }
            return Reply(body: bytes)
        }
        let client = HubClient(token: { "" }, transport: web)
        let repo = try client.inspect(repoId, cancel: nil)
        let bundle = repo.variants.first { $0.format == "Safetensors" }!
        let queue = try ModelDownloads(dataRoot: data, hub: client)
        check(refused { _ = try ModelDownloads(dataRoot: data, hub: client) } == "Another AI Gym instance owns the download queue.", "one AI Gym owns the download queue")
        let job = try queue.enqueue(repo, bundle, destination: storage.path)
        queue.waitIdle()
        var saved = queue.snapshot().first!
        check(saved.state == "Needs attention" && saved.detail == "Connection interrupted before the file was complete · partial files retained."
              && ModelDownloads.size(saved.staging + "/model.safetensors") == 1000, "an interrupted transfer keeps its partial file")
        let again = try queue.enqueue(repo, bundle, destination: storage.path)
        check(again.id == job.id, "the same download is never queued twice")
        try queue.resume(job.id)
        queue.waitIdle()
        saved = queue.snapshot().first!
        check(saved.state == "Ready in library" && saved.detail == "All selected files verified. Model has not been started." && saved.verifiedFiles == 3 && saved.completed != nil,
              "the retry finishes, verifies every file and publishes the bundle")
        check(ranges == ["model.safetensors bytes=1000-"], "the retry resumes from the bytes already on disk")
        check(saved.folder == storage.path + "/aigym-" + job.id.replacingOccurrences(of: "-", with: "") && (try? Data(contentsOf: URL(fileURLWithPath: saved.folder + "/model.safetensors"))) == weights
              && !fm.fileExists(atPath: saved.staging), "verified files move from staging to the library folder")
        check(web.requests.filter { !$0.url.hasPrefix("https://huggingface.co/") }.allSatisfy { $0.headers["Authorization"] == nil }, "no token is sent to storage hosts")
        check(ModelDownloads.readyFolders(dataRoot: data).map(\.folder) == [saved.folder] && ModelDownloads.readyFolders(dataRoot: data).first?.repository == repoId,
              "verified downloads are listed for the library scan")
        let state = text(data.appendingPathComponent("model-downloads.json"))
        let keys = ["\"Id\"", "\"Repository\"", "\"Revision\"", "\"Variant\"", "\"Format\"", "\"License\"", "\"StorageRoot\"", "\"Files\"", "\"State\"", "\"Detail\"", "\"Received\"",
                    "\"BytesPerSecond\"", "\"CurrentFile\"", "\"VerifiedFiles\"", "\"Created\"", "\"Completed\"", "\"LastByteAt\"", "\"Total\"", "\"Percent\"", "\"Name\"", "\"Folder\"",
                    "\"Staging\"", "\"Active\"", "\"Terminal\"", "\"ProgressText\"", "\"RateText\""]
        let positions = keys.compactMap { state.range(of: $0)?.lowerBound }
        check(positions.count == keys.count && positions == positions.sorted() && state.contains("\"Path\": \"model.safetensors\"") && state.contains("\"Lfs\": true")
              && state.contains("\"Percent\": 100"), "model-downloads.json has Windows' properties in Windows' order")
        queue.close()

        // A reopened queue keeps finished work; published files that changed need attention.
        try Data("tampered".utf8).write(to: URL(fileURLWithPath: saved.folder + "/README.md"))
        let reopened = try ModelDownloads(dataRoot: data, hub: client)
        check(reopened.snapshot().first?.state == "Needs attention" && reopened.snapshot().first?.detail.hasPrefix("Published files are missing or changed.") == true,
              "a published file that changed is noticed when the queue opens")
        try reopened.resume(job.id)
        reopened.waitIdle()
        check(reopened.snapshot().first?.detail == "A published file is missing or incomplete. Existing library files were preserved.",
              "a retry never overwrites a published model")
        try reopened.pause(job.id, cancel: true)
        check(reopened.snapshot().first?.state == "Cancelled", "a download can be cancelled")
        reopened.close()

        // An integrity failure throws the bad file away and keeps the others.
        let other = try ModelDownloads(dataRoot: root.appendingPathComponent("download-profile-2"), hub: HubClient(token: { "" }, transport: hubWeb { name, bytes, _ in
            Reply(body: name == "config.json" ? Data(repeating: 0x20, count: bytes.count) : bytes)
        }))
        let failed = try other.enqueue(repo, bundle, destination: storage.path)
        other.waitIdle()
        let failure = other.snapshot().first!
        check(failure.state == "Needs attention" && failure.detail == "Integrity check failed: config.json. Retry downloads this file again; other verified files are retained."
              && ModelDownloads.size(failure.staging + "/config.json") == 0 && ModelDownloads.size(failure.staging + "/model.safetensors") == Int64(weights.count),
              "a file that fails its hash is cleared and the others are kept")
        check(failed.id == failure.id, "the failed job keeps its identity for retry")
        other.close()

        let initial = try DownloadSettings.folder()
        check(DownloadSettings.defaultFolder == Store.url("Models").path && initial == DownloadSettings.defaultFolder,
              "downloads default to the profile's Models folder")
        try DownloadSettings.setFolder(storage.path)
        let settings = text(Store.url("model-download-settings.json")), chosen = try DownloadSettings.folder()
        check(settings == "{\n  \"Folder\": \"\(storage.path)\",\n  \"ProtectedToken\": \"\"\n}" && chosen == storage.path,
              "model-download-settings.json keeps Windows' shape with no token in the file")
    }
}
