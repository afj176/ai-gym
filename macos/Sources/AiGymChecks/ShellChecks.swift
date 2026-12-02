import AiGymCore
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// The window shell (title bar search, running indicator, one lab operation, Ctrl+Tab, closing), profile files that are
/// never overwritten while unreadable, and child processes that die with the app (a stand-in process plays AI Gym).
enum ShellChecks {
    static func run(repo: URL, scratch: URL, check: (Bool, String) -> Void) throws {
        ownedSpawns(repo, check)
        names(check)
        search(check)
        operations(check)
        try profiles(check)
        try children(scratch: scratch, check: check)
    }

    /// Every child process starts through OwnedProcess, so none can outlive the app: no other app source may create a
    /// Process or set an executable itself (Linux's check does the same for its sources).
    static func ownedSpawns(_ repo: URL, _ check: (Bool, String) -> Void) {
        let pattern = try! NSRegularExpression(pattern: #"\bProcess\s*\(\s*\)|\.executableURL\s*=|\blaunchPath\s*=|\bposix_spawn\b|\bProcess\.run\("#)
        var offenders: [String] = []
        var seen = 0
        for target in ["AiGym", "AiGymCore"] {
            let folder = repo.appendingPathComponent("macos/Sources/\(target)")
            let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            for file in files where file.hasSuffix(".swift") && file != "OwnedProcess.swift" {
                guard let text = try? String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8) else { continue }
                seen += 1
                for (n, line) in text.components(separatedBy: "\n").enumerated()
                    where pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil && !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                    offenders.append("\(target)/\(file):\(n + 1)")
                }
            }
        }
        if !offenders.isEmpty { print("Direct process spawns: " + offenders.joined(separator: ", ")) }
        check(seen > 20 && offenders.isEmpty, "no app source starts a process except through OwnedProcess")
    }

    static func names(_ check: (Bool, String) -> Void) {
        check(Shell.friendlyName("bartowski/Llama-3.2-1B-Q8_0") == "Llama-3.2 · 1B", "friendly name drops the quantization and sets off the size")
        check(Shell.friendlyName("Qwen2.5-7B-Instruct-UD-Q4_K_XL") == "Qwen2.5-7B Instruct", "friendly name keeps Windows' Instruct rule")
        check(Shell.running([]) == nil, "no running pill when nothing runs")
        let one = Shell.running([("Llama-3.2-1B-Q8_0", "http://127.0.0.1:18210/")])
        check(one?.text == "Running · Llama-3.2 · 1B" && one?.tooltip == "Llama-3.2 · 1B · http://127.0.0.1:18210/"
              && one?.accessibility == "Running in AI Gym: Llama-3.2 · 1B", "one running model reads as Windows' title bar pill")
        let two = Shell.running([("a", "http://127.0.0.1:1/"), ("b", "http://127.0.0.1:2/")])
        check(two?.text == "2 models running" && two?.accessibility == "2 models running in AI Gym" && two?.tooltip.components(separatedBy: "\n").count == 2,
              "several running models are counted")
        check(Shell.cycle(0, count: 5, reverse: false) == 1 && Shell.cycle(4, count: 5, reverse: false) == 0 && Shell.cycle(0, count: 5, reverse: true) == 4
              && Shell.cycle(0, count: 1, reverse: false) == nil, "Ctrl+Tab and Ctrl+Shift+Tab wrap through the views")
        check(Shell.closeStep(workActive: true, downloadsOpen: true) == .stopWork && Shell.closeStep(workActive: false, downloadsOpen: true) == .pauseDownloads
              && Shell.closeStep(workActive: false, downloadsOpen: false) == .close, "closing stops work first, then pauses downloads, then closes")
    }

    static func search(_ check: (Bool, String) -> Void) {
        let models = [LocalModel(name: "Llama-3.2-1B-Q8_0", path: "/m/a.gguf", format: "GGUF", task: "Chat", note: "", size: 1),
                      LocalModel(name: "bge-small", path: "/m/e", format: "Transformers", task: "Embedding", note: "", size: 1)]
        var managed = Connection(name: "Llama chat", endpoint: "http://127.0.0.1:18210/", model: "x", managedCapability: 1)
        managed.id = "c1"
        var models0 = Connection(name: "Lister", endpoint: "http://127.0.0.1:18211/", model: "y", managedCapability: 0)
        models0.id = "c2"
        var mine = Connection(name: "Home", endpoint: "http://127.0.0.1:8080/", model: "z")
        mine.id = "c3"
        let commands = TitleSearch.commands(models: models, connections: [managed, models0, mine], datasets: [("d1", "Support chats"), ("d2", "Support chats")])
        let labels = commands.map(\.label)
        check(Array(labels.prefix(12)) == ["Home", "Datasets", "Training lab", "Compare models", "Agent lab", "Appearance", "Models · Model library",
                                           "Models · Running models", "Models · Runtime setup", "Models · Find models on Hugging Face", "Models · Model downloads", "Connections"],
              "search lists pages and Models views in Windows' order")
        check(Array(labels.dropFirst(12)) == ["Model · Llama-3.2 · 1B · GGUF", "Connection · Llama chat", "Connection · Home", "Dataset · Support chats", "Dataset · Support chats (2)"],
              "search adds chat models, chat connections and datasets, numbering repeats")
        check(commands.first { $0.label == "Connection · Home" }?.target == .connection(id: "c3") && commands.first { $0.label == "Models · Runtime setup" }?.target == .modelsView("Setup"),
              "search results open the right place")
        check(TitleSearch.filter(labels, "  support ") == ["Dataset · Support chats", "Dataset · Support chats (2)"] && TitleSearch.filter(labels, "").count == labels.count,
              "search filters ignoring case and surrounding spaces")
        check(TitleSearch.filter((0..<60).map { "Item \($0)" }, "item").count == 40, "search shows at most 40 suggestions")
        check(TitleSearch.submit(labels, text: "compare") == "Compare models" && TitleSearch.submit(labels, text: "x", chosen: "Datasets") == "Datasets"
              && TitleSearch.submit(labels, text: "nothing like it") == nil, "Return opens the chosen or first matching result")
    }

    static func operations(_ check: (Bool, String) -> Void) {
        let gate = OperationGate()
        var paused = false
        let first = gate.begin { paused = true }
        check(first != nil && gate.isActive && gate.begin() == nil, "a second lab operation is refused while one runs")
        check(Shell.busyMessage == "Finish or cancel the current lab operation first.", "the refusal uses Windows' words")
        gate.cancel()
        check(first?.isCancelled == true && paused, "Esc cancels the running operation and its own stop")
        gate.end(Cancellation())
        check(gate.isActive, "a stale operation cannot end the current one")
        gate.end(first)
        check(!gate.isActive && gate.begin() != nil, "the next operation can start once it ends")
        let other = Cancellation()
        check(!gate.adopt(other), "an operation made elsewhere is refused while one runs")
        gate.end(gate.current)
        check(gate.adopt(other) && gate.current === other, "an operation made elsewhere is taken when the window is free")
        gate.end(other)
        check(Shell.workingStatus == "Working · press Esc to stop at the next safe point" && Shell.stoppingStatus == "Stopping active work. Close again when it finishes.",
              "busy and closing status match Windows")
    }

    static func profiles(_ check: (Bool, String) -> Void) throws {
        func bytes(_ name: String) -> Data? { try? Data(contentsOf: Store.url(name)) }
        func write(_ name: String, _ text: String) throws {
            try FileManager.default.createDirectory(at: Store.root, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: Store.url(name))
        }

        // appearance.json
        try write("appearance.json", "{ \"Theme\": \"Dark\", ")
        var look = Appearance.load()
        check(look.readError?.hasPrefix("Appearance could not be read: ") == true && look.theme == "Default", "unreadable appearance.json is reported and the defaults apply")
        look.theme = "Light"
        do { try look.save(); check(false, "appearance saved over an unreadable file") }
        catch { check(describe(error) == "Repair appearance.json before changing appearance." && bytes("appearance.json") == Data("{ \"Theme\": \"Dark\", ".utf8),
                      "appearance changes are refused and the unreadable file is kept") }
        look.window = SavedWindowPlacement(x: 1, y: 2, width: 900, height: 700)
        look.savePlacement()
        check(bytes("appearance.json") == Data("{ \"Theme\": \"Dark\", ".utf8), "window placement is not saved over an unreadable appearance.json")
        try write("appearance.json", #"{"Theme":5}"#)
        check(Appearance.load().readError != nil, "appearance.json with the wrong types is unreadable")
        try write("appearance.json", #"{"Theme":"Dark","FontSize":15,"ReducedMotion":true,"Window":{"X":40,"Y":30,"Width":1200,"Height":800,"Maximized":true},"Palette":"Studio","Later":1}"#)
        look = Appearance.load()
        check(look.readError == nil && look.theme == "Dark" && look.reducedMotion && look.window == SavedWindowPlacement(x: 40, y: 30, width: 1200, height: 800, maximized: true),
              "window placement is read from appearance.json")
        look.window = SavedWindowPlacement.tracked(look.window, frame: (0, 0, 2000, 1400), maximized: true, minimized: false)
        check(look.window == SavedWindowPlacement(x: 40, y: 30, width: 1200, height: 800, maximized: true), "while maximized the restored frame is kept")
        look.window = SavedWindowPlacement.tracked(look.window, frame: (10, 20, 1000, 700), maximized: false, minimized: false)
        check(SavedWindowPlacement.tracked(look.window, frame: (0, 0, 1, 1), maximized: false, minimized: true) == look.window, "a minimized window records nothing")
        look.savePlacement()
        let saved = try Store.read("appearance.json")
        check(saved?["Window"]?["X"]?.int == 10 && saved?["Window"]?["Maximized"]?.bool == false && saved?["FontSize"]?.int == 15 && saved?["Later"]?.int == 1
              && saved?.pairs?.map(\.0) == ["Theme", "FontSize", "ReducedMotion", "Window", "Palette", "Later"], "placement is saved with the appearance, keeping Windows' fields")
        let placed = SavedWindowPlacement(x: 100, y: 100, width: 1000, height: 700)
        check(placed.restorable(on: [(0, 0, 1440, 900)]) && !placed.restorable(on: [(3000, 0, 1440, 900)]) && !SavedWindowPlacement(x: 0, y: 0, width: 300, height: 700).restorable(on: [(0, 0, 1440, 900)]),
              "a placement is restored only onto a display that still exists, and only when large enough")

        // ai-connections.json
        try write("ai-connections.json", "[ { \"Id\": ")
        check(Connections.load().isEmpty && Connections.readError() == "AI settings could not be read. Existing file preserved. Repair ai-connections.json before saving.",
              "unreadable ai-connections.json is reported with Windows' words")
        do { try Connections.upsert(Connection(name: "x", endpoint: "http://127.0.0.1:1/", model: "m")); check(false, "connection saved over an unreadable file") }
        catch { check(describe(error) == "Repair ai-connections.json before saving; existing file preserved." && bytes("ai-connections.json") == Data("[ { \"Id\": ".utf8),
                      "connections are not saved over an unreadable file") }
        try write("ai-connections.json", #"{"Id":"x"}"#)
        check(Connections.readError() != nil, "ai-connections.json that is not a list is unreadable")
        try FileManager.default.removeItem(at: Store.url("ai-connections.json"))
        check(Connections.readError() == nil && Connections.load().isEmpty, "a missing ai-connections.json is simply empty")

        // model-library.json
        try write("model-library.json", "{\"Locations\": [")
        check(Models.librarySettingsError()?.hasPrefix("Model settings could not be read: ") == true && Models.librarySettings()["IncludeCommon"]?.bool == true,
              "unreadable model-library.json is reported and the defaults apply")
        do { try Models.saveLibrarySettings(Models.librarySettings()); check(false, "model settings saved over an unreadable file") }
        catch { check(describe(error) == "Repair model-library.json before changing settings; the unreadable file is preserved." && bytes("model-library.json") == Data("{\"Locations\": [".utf8),
                      "model settings are not saved over an unreadable file") }
        try write("model-library.json", #"{"Locations":[{"Path":"relative/models"}],"LlamaServer":"","Python":""}"#)
        check(Models.librarySettingsError() == "Model settings could not be read: Invalid model location settings.", "relative model locations make the settings unreadable, as on Windows")
        try FileManager.default.removeItem(at: Store.url("model-library.json"))
        try Models.saveLibrarySettings(Models.librarySettings())
        check(Models.librarySettingsError() == nil, "readable model settings save normally")

        // training-bundles.json and model-download-settings.json
        try write("training-bundles.json", "[{")
        Datasets.rememberBundle(name: "b", path: Store.url("bundle"))
        check(bytes("training-bundles.json") == Data("[{".utf8), "an unreadable recent-bundle list is kept")
        try write("model-download-settings.json", "{\"Folder\": ")
        do { try DownloadSettings.setFolder(Store.url("Models").path); check(false, "download settings saved over an unreadable file") }
        catch { check(bytes("model-download-settings.json") == Data("{\"Folder\": ".utf8), "unreadable download settings are kept") }
        for name in ["appearance.json", "training-bundles.json", "model-download-settings.json"] { try? FileManager.default.removeItem(at: Store.url(name)) }
    }

    /// True while `pid` is a live process (a zombie on Linux counts as gone).
    static func alive(_ pid: Int32) -> Bool {
        guard pid > 0, kill(pid, 0) == 0 else { return false }
        if let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8), let close = stat.lastIndex(of: ")") {
            return !stat[stat.index(after: close)...].trimmingCharacters(in: .whitespaces).hasPrefix("Z")
        }
        return true
    }

    static func gone(_ pid: Int32, within seconds: Double) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { if !alive(pid) { return true }; Thread.sleep(forTimeInterval: 0.1) }
        return !alive(pid)
    }

    static func pid(in file: URL, within seconds: Double = 10) -> Int32? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let text = try? String(contentsOf: file, encoding: .utf8), let value = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) { return value }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return nil
    }

    static func children(scratch: URL, check: (Bool, String) -> Void) throws {
        let sh = "/bin/sh"
        let sleep = FileManager.default.isExecutableFile(atPath: "/bin/sleep") ? "/bin/sleep" : "/usr/bin/sleep"
        let folder = scratch.appendingPathComponent("owned-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The stand-in for AI Gym is spawned directly rather than through Foundation, which on Linux reaps and signals the
        // children it started on its own schedule; the checks also look for the program's end before waiting on its watchdog.
        func standIn() -> pid_t {
            var pid: pid_t = 0
            var argv: [UnsafeMutablePointer<CChar>?] = [strdup(sleep), strdup("120"), nil]
            var envp: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin"), nil]
            defer { (argv + envp).forEach { free($0) } }
            guard posix_spawn(&pid, sleep, nil, nil, &argv, &envp) == 0 else { return -1 }
            return pid
        }
        func end(_ pid: pid_t) { kill(pid, SIGKILL); var status: Int32 = 0; _ = waitpid(pid, &status, 0) }

        do { _ = try OwnedProcess.make(folder.appendingPathComponent("missing").path, []); check(false, "a missing program started") }
        catch { check(true, "a missing program is refused before it starts") }

        // Exit status and output pass through the watchdog unchanged.
        let exits = try OwnedProcess.make(sh, ["-c", "echo through; exit 3"])
        let pipe = Pipe()
        exits.standardOutput = pipe
        try exits.run()
        let printed = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        exits.waitUntilExit()
        check(exits.terminationStatus == 3 && printed == "through\n", "the program's output and exit status pass through the watchdog")
        // The watchdog adds nothing of its own: bash 3.2 (macOS's /bin/sh) would report the watcher it kills.
        for shell in [OwnedProcess.shell, "/bin/bash"] where FileManager.default.isExecutableFile(atPath: shell) {
            let fails = try OwnedProcess.make(sh, ["-c", "\(sleep) 1; echo first >&2; echo reason >&2; exit 1"])
            fails.executableURL = URL(fileURLWithPath: shell)
            let errors = Pipe()
            fails.standardError = errors
            try fails.run()
            let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            fails.waitUntilExit()
            if text != "first\nreason\n" { print("  stderr: \(text)") }
            check(fails.terminationStatus == 1 && text == "first\nreason\n", "only the program writes to its standard error (\(shell))")
        }

        // AI Gym (the stand-in) dies: the program and the helper it started stop.
        let app = standIn()
        let childFile = folder.appendingPathComponent("child"), helperFile = folder.appendingPathComponent("helper")
        let owned = try OwnedProcess.make(sh, ["-c", "echo $$ > '\(childFile.path)'; \(sleep) 120 & echo $! > '\(helperFile.path)'; wait"], parent: app)
        try owned.run()
        guard let child = pid(in: childFile), let helper = pid(in: helperFile) else { check(false, "the owned program started"); return }
        let leads = getpgid(owned.processIdentifier) == owned.processIdentifier
        check(alive(child) && alive(helper), "the owned program runs while AI Gym runs")
        end(app)
        check(gone(child, within: 8), "the program stops when AI Gym dies")
        check(!leads || gone(helper, within: 8), leads ? "helpers the program started stop with it" : "the wrapper does not lead a process group here; the program itself was stopped")
        owned.waitUntilExit()
        check(true, "the watchdog exits after the program")
        if alive(helper) { kill(helper, SIGKILL) }

        // The wrapper itself is SIGKILLed: its watcher still stops the program.
        let app2 = standIn()
        let file2 = folder.appendingPathComponent("child2")
        let owned2 = try OwnedProcess.make(sh, ["-c", "echo $$ > '\(file2.path)'; exec \(sleep) 120"], parent: app2)
        try owned2.run()
        guard let child2 = pid(in: file2) else { check(false, "the second owned program started"); return }
        kill(owned2.processIdentifier, SIGKILL)
        check(gone(child2, within: 8), "killing the watchdog still stops the program")
        owned2.waitUntilExit()

        // terminate() reaches the program, and forceKill ends it at once.
        let file3 = folder.appendingPathComponent("child3")
        let owned3 = try OwnedProcess.make(sh, ["-c", "echo $$ > '\(file3.path)'; exec \(sleep) 120"], parent: app2)
        try owned3.run()
        guard let child3 = pid(in: file3) else { check(false, "the third owned program started"); return }
        owned3.terminate()
        check(gone(child3, within: 5), "terminate stops the program, not just the watchdog")
        owned3.waitUntilExit()
        let file4 = folder.appendingPathComponent("child4")
        let owned4 = try OwnedProcess.make(sh, ["-c", "trap '' TERM; echo $$ > '\(file4.path)'; while :; do \(sleep) 1; done"], parent: app2)
        try owned4.run()
        guard let child4 = pid(in: file4) else { check(false, "the fourth owned program started"); return }
        OwnedProcess.forceKill(owned4)
        check(gone(child4, within: 8), "force kill stops a program that ignores SIGTERM")
        owned4.waitUntilExit()
        end(app2)
    }

    static func describe(_ error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? "\(error)" }
}
