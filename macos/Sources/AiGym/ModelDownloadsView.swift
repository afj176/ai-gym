import AiGymCore
import AppKit
import SwiftUI

// Models → Discover and Downloads (MainWindow.ModelDownloads.cs): search Hugging Face, inspect a pinned repository,
// review and queue a verified download, follow the queue, and set the Hugging Face read token.

/// Downloads in the status bar, as Windows shows its download tray: unfinished work, or what finished recently.
struct DownloadTray: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            if let queue = model.downloads {
                let jobs = queue.snapshot()
                let unfinished = jobs.filter { !$0.terminal }
                let recent = jobs.contains { $0.completed.map { Date().timeIntervalSince($0) < 120 } ?? false }
                if !unfinished.isEmpty || recent {
                    let active = jobs.first { $0.active } ?? unfinished.first
                    Button {
                        model.modelsTab = "Downloads"
                        model.go(.models)
                    } label: {
                        if let active {
                            Text("Downloads · \(unfinished.count) unfinished · \(active.name) · \(active.state) · \(active.progressText)").lineLimit(1)
                        } else {
                            Text("Downloads · \(jobs.filter { $0.state == "Ready in library" }.count) ready in library").lineLimit(1)
                        }
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }
}

/// The Hugging Face access dialog: public repositories need no token; the token lives in the Keychain.
struct HubAccessSheet: View {
    @Environment(\.dismiss) var dismiss
    @State private var token = ""
    @State private var error = ""
    let saved = !HubToken.load().isEmpty

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Hugging Face access").font(.title2.bold())
            Text("Public repositories do not require a token. For gated models, accept access terms on the model page first.")
            SecureField(saved ? "A token is saved · enter to replace" : "hf_…", text: $token)
            Muted("Stored in your macOS Keychain. Used only for Hugging Face acquisition, separately from inference connection keys.", small: true)
            if !error.isEmpty { Text(error).foregroundStyle(.red) }
            HStack {
                Button("Remove token", role: .destructive) { HubToken.clear(); token = ""; dismiss() }.disabled(!saved)
                Spacer()
                Button("Close") { token = ""; dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save token") {
                    do { try HubToken.save(token); token = ""; dismiss() } catch { self.error = describe(error) }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22).frame(width: 480)
    }
}

/// Review download: everything that will be fetched, where it goes and the pinned commit, before anything is queued.
struct ReviewDownloadSheet: View {
    @Environment(\.dismiss) var dismiss
    let repo: HubRepository
    let variant: HubVariant
    let destination: String
    let reviewedId: String
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Review download").font(.title2.bold())
            Text(repo.id).font(.headline)
            Text(variant.name)
            Text("\(HubFormat.size(variant.bytes)) · \(variant.files.count) \(variant.files.count == 1 ? "file" : "files")")
            Text("License: \(repo.license)")
            Muted(variant.note)
            Text("Destination: \((destination as NSString).appendingPathComponent("aigym-" + reviewedId.replacingOccurrences(of: "-", with: "")))").textSelection(.enabled)
            Muted(DownloadSettings.space(destination), small: true)
            Muted("Pinned revision: \(repo.revision)", small: true)
            DisclosureGroup("Review files") {
                ScrollView {
                    Text(variant.files.map { "\($0.path) · \(HubFormat.size($0.size))" }.joined(separator: "\n"))
                        .font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                .frame(maxHeight: 160)
            }
            Text("Files are downloaded and verified before appearing in Library. The model stays stopped.")
            HStack {
                Spacer()
                Button("Back") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Download model") { confirm(); dismiss() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22).frame(width: 560)
    }
}

struct DiscoverView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.gym) var gym
    @Binding var notice: Notice?
    @State private var query = ""
    @State private var publisher = "All publishers"
    @State private var format = "All formats"
    @State private var results: [HubModel] = []
    @State private var status = "Search Hugging Face to find models. Unsloth is a publisher on Hugging Face."
    @State private var searching = false
    @State private var searched = false
    @State private var selected: HubModel?
    @State private var repo: HubRepository?
    @State private var inspecting = false
    @State private var note = ""
    @State private var variant: HubVariant?
    @State private var context = ""
    @State private var reviewing: (repo: HubRepository, variant: HubVariant, id: String)?
    @State private var access = false
    @State private var tick = 0
    @State private var pinnedId: String?
    @State private var searchToken = Cancellation()
    @State private var inspectToken = Cancellation()

    init(notice: Binding<Notice?>) { _notice = notice }

    var jobs: [ModelDownload] { _ = tick; return model.downloads?.snapshot() ?? [] }
    /// The download this repository is pinned to, as Windows pins the inspector to an existing job until another variant is chosen.
    var pinned: ModelDownload? { pinnedId.flatMap { id in jobs.first { $0.id == id } } }

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    TextField("Search Hugging Face models…", text: $query).onSubmit { search() }
                    Picker("Publisher", selection: $publisher) { ForEach(["All publishers", "Unsloth"], id: \.self) { Text($0) } }.frame(width: 190)
                    Picker("Format", selection: $format) { ForEach(["All formats", "GGUF", "Safetensors"], id: \.self) { Text($0) } }.frame(width: 170)
                    Button("Search") { search() }.buttonStyle(.borderedProminent)
                }
                .onChange(of: publisher) { _, _ in if searched { search() } }
                .onChange(of: format) { _, _ in if searched { search() } }
                Muted(searching ? "Searching Hugging Face…" : status)
                if searching && results.isEmpty { ProgressView().frame(maxWidth: .infinity) }
                if !searching && results.isEmpty {
                    Card {
                        EmptyState(moment: "models.search-empty", title: searched ? "No models found" : "Search for a model",
                                   detail: searched ? "Try a different search, publisher or format." : "Results from Hugging Face appear here. Nothing is downloaded until you review and confirm a download.")
                    }
                }
                ForEach(results) { entry in
                    Button { inspect(entry) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) { Text(entry.name).font(.headline); Muted(entry.id, small: true) }
                            Spacer()
                            Pill(entry.capability)
                            Pill(entry.format)
                            Text(localStatus(entry.id)).font(.system(size: 12)).frame(width: 150, alignment: .trailing)
                        }
                        .padding(10).background(RoundedRectangle(cornerRadius: 10).fill(selected?.id == entry.id ? gym.tint : gym.panel)).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity)
            inspector.frame(width: 360)
        }
        .onReceive(Timer.publish(every: 0.75, on: .main, in: .common).autoconnect()) { _ in tick += 1 }
        .sheet(isPresented: $access) { HubAccessSheet() }
        .sheet(isPresented: Binding(get: { reviewing != nil }, set: { if !$0 { reviewing = nil } })) {
            if let reviewing {
                ReviewDownloadSheet(repo: reviewing.repo, variant: reviewing.variant, destination: (try? DownloadSettings.folder()) ?? DownloadSettings.defaultFolder,
                                    reviewedId: reviewing.id) { enqueue(reviewing.repo, reviewing.variant, reviewing.id) }
            }
        }
    }

    var inspector: some View {
        Card {
            Text(selected?.name ?? "Find your next model").font(.title3.bold())
            Muted(selected?.id ?? "Select a repository to inspect its downloadable files.")
            if let selected, let page = HubClient.modelPage(selected.id) { Link("View model card ↗", destination: page) }
            if let selected { Text(facts(selected)).font(.system(size: 13)) }
            if inspecting { ProgressView() }
            if let repo, !repo.variants.isEmpty {
                if let pinned {
                    LabeledContent("Selected variant", value: pinned.variant)
                } else {
                    Picker("Variant / files", selection: Binding(get: { variant }, set: { value in variant = value; readContext() })) {
                        ForEach(repo.variants) { Text($0.title).tag(Optional($0)) }
                    }
                }
                if !context.isEmpty { Muted(context, small: true) }
            }
            LabeledContent("Download storage", value: pinned?.folder ?? ((try? DownloadSettings.folder()) ?? DownloadSettings.defaultFolder))
            if pinned == nil { Button("Change download storage") { chooseStorage() } }
            if let pinned {
                Muted("Selected download: \(pinned.variant)\nDestination and files are fixed for this job.", small: true)
                Text(pinned.state).font(.headline).foregroundStyle(pinned.state == "Ready in library" ? gym.success : pinned.state == "Needs attention" ? gym.warning : gym.ink)
                if !pinned.terminal { ProgressView(value: pinned.state == "Verifying files" ? Double(pinned.verifiedFiles) / Double(max(1, pinned.files.count)) : pinned.percent / 100) }
                Muted(pinned.progressText + "\n" + pinned.rateText(), small: true)
            } else if let variant {
                Muted(variantNote(variant), small: true)
            }
            if !note.isEmpty { Muted(note, small: true) }
            HStack {
                Button(pinned == nil ? "Review download" : "Open download") { primary() }
                    .buttonStyle(.borderedProminent).disabled(pinned == nil && (repo == nil || variant == nil))
                if let pinned, !pinned.terminal || pinned.state == "Paused" {
                    Button(DownloadsView.actionLabel(pinned)) { DownloadsView.act(pinned, model: model, notice: $notice) }.disabled(pinned.state == "Pausing")
                }
            }
            if pinned != nil { Button("Choose another variant") { pinnedId = nil } }
            Button("Hugging Face access") { access = true }
        }
    }

    func facts(_ selected: HubModel) -> String {
        var text = "Publisher: \(selected.publisher) · Hosted on Hugging Face"
        if let r = repo {
            text += "\nTask: \(selected.task)\nLicense: \(r.license)\nRevision: \(String(r.revision.prefix(12)))"
            if !r.baseModel.isEmpty { text += "\nBase model: \(r.baseModel)" }
            if r.gated { text += " · Access terms may apply" }
        }
        return text
    }

    func variantNote(_ variant: HubVariant) -> String {
        let folder = (try? DownloadSettings.folder()) ?? DownloadSettings.defaultFolder
        let count = variant.files.count == 1 ? " file · " : " files · "
        return variant.note + "\n" + HubFormat.size(variant.bytes) + " · \(variant.files.count)" + count + DownloadSettings.space(folder)
    }

    func localStatus(_ id: String) -> String {
        guard let job = jobs.last(where: { $0.repository == id && $0.state != "Cancelled" }) else { return "Not downloaded here" }
        return job.state + (job.state == "Downloading" ? String(format: " · %.0f%%", job.percent) : "")
    }

    func search() {
        searchToken.cancel()
        let token = Cancellation()
        searchToken = token
        searching = true
        let (text, who, kind, hub) = (query, publisher, format, model.hub)
        runInBackground({ try hub.search(text, publisher: who, format: kind, cancel: token) }, done: { found in
            guard !token.isCancelled else { return }
            searching = false; searched = true
            results = found.filter { $0.capability == "Chat" }
            selected = nil; repo = nil; variant = nil; note = ""; context = ""; pinnedId = nil
            status = results.isEmpty ? "No models found. Try a different search or filter."
                : "\(results.count) \(results.count == 1 ? "model" : "models") from Hugging Face · most downloaded first · refine search for more"
            if let first = results.first { inspect(first) }
        }, failed: { error in
            guard !token.isCancelled else { return }
            searching = false; searched = true
            status = error is WebStatusError || error is RuntimeError ? describe(error) : "Search unavailable. Check your connection and try again."
        })
    }

    func inspect(_ entry: HubModel) {
        inspectToken.cancel()
        let token = Cancellation()
        inspectToken = token
        selected = entry; repo = nil; variant = nil; context = ""; pinnedId = nil
        note = "Reading pinned files and integrity metadata…"
        inspecting = true
        let hub = model.hub
        runInBackground({ try hub.inspect(entry.id, cancel: token) }, done: { found in
            guard !token.isCancelled else { return }
            inspecting = false
            repo = found
            pinnedId = jobs.last { $0.repository == found.id && $0.state != "Cancelled" }?.id
            variant = pinned.flatMap { job in found.variants.first { $0.name == job.variant } } ?? found.variants.first
            note = found.variants.isEmpty ? "No complete GGUF or supported Safetensors bundle was found. Review the model card for other formats." : ""
            readContext()
        }, failed: { error in
            guard !token.isCancelled else { return }
            inspecting = false
            note = error is WebStatusError || error is RuntimeError ? describe(error) : "Could not read this repository. Check access and retry."
        })
    }

    func readContext() {
        context = ""
        guard let repo, let variant else { return }
        context = "Reading the selected file’s context metadata…"
        let hub = model.hub
        runInBackground({ hub.inspectContext(repo, variant, cancel: nil) }, done: { result in
            guard self.variant == variant else { return }
            context = result.tokens.map { "Model context limit · \(AddDatasetSession.n($0)) tokens · \(result.source)" } ?? "Model context limit · Unknown"
        }, failed: { _ in })
    }

    func primary() {
        if let pinned { model.modelsTab = "Downloads:" + pinned.id; return }
        guard let repo, let variant else { return }
        if let existing = jobs.first(where: { $0.repository == repo.id && $0.revision == repo.revision && $0.variant == variant.name && $0.state != "Cancelled" }) {
            pinnedId = existing.id
            model.modelsTab = "Downloads:" + existing.id; return
        }
        reviewing = (repo, variant, UUID().uuidString.lowercased())
    }

    func enqueue(_ repo: HubRepository, _ variant: HubVariant, _ id: String) {
        guard let queue = model.downloads else { notice = Notice(text: model.downloadsError ?? "Downloads are unavailable.", tone: .error); return }
        do { pinnedId = try queue.enqueue(repo, variant, destination: try DownloadSettings.folder(), reviewedId: id).id; tick += 1 }
        catch { notice = Notice(text: describe(error), tone: .error) }
    }

    func chooseStorage() {
        guard let url = chooseFolder("Choose where downloaded models are stored") else { return }
        do { try DownloadSettings.setFolder(url.path); tick += 1 } catch { notice = Notice(text: describe(error), tone: .error) }
    }
}

struct DownloadsView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.gym) var gym
    @Binding var notice: Notice?
    @Binding var selectedId: String?
    let findModels: () -> Void
    @State private var query = ""
    @State private var status = "All statuses"
    @State private var tick = 0

    init(notice: Binding<Notice?>, selectedId: Binding<String?>, findModels: @escaping () -> Void) {
        _notice = notice; _selectedId = selectedId; self.findModels = findModels
    }

    static let statuses = ["All statuses", "Downloading", "Queued", "Verifying files", "Paused", "Needs attention", "Ready in library", "Cancelled"]

    static func actionLabel(_ j: ModelDownload) -> String {
        switch j.state {
        case "Paused": return "Resume"
        case "Needs attention": return "Retry"
        case "Ready in library": return "View in library"
        case "Cancelled": return "Find models"
        case "Pausing": return "Pausing…"
        default: return "Pause"
        }
    }

    @MainActor static func act(_ job: ModelDownload, model: AppModel, notice: Binding<Notice?>) {
        guard let queue = model.downloads else { return }
        do {
            switch job.state {
            case "Ready in library": model.modelsTab = "Library"; model.changed()
            case "Paused", "Needs attention": try queue.resume(job.id)
            case "Downloading", "Queued", "Verifying files": try queue.pause(job.id)
            case "Cancelled": model.modelsTab = "Discover"
            default: break
            }
        } catch { notice.wrappedValue = Notice(text: describe(error), tone: .error) }
    }

    var jobs: [ModelDownload] { _ = tick; return model.downloads?.snapshot() ?? [] }
    var shown: [ModelDownload] {
        jobs.filter { (status == "All statuses" || $0.state == status) && (query.isEmpty || ($0.repository + " " + $0.variant).lowercased().contains(query.lowercased())) }
    }

    var body: some View {
        if let error = model.downloadsError {
            Card { EmptyState(moment: "models.downloads-empty", title: "Downloads unavailable",
                              detail: "Another AI Gym instance may own the queue, or saved download settings need repair. Existing files and settings have been preserved.\n\(error)") }
        } else {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    Muted(jobs.isEmpty ? "No downloads yet" : Dictionary(grouping: jobs, by: \.state).sorted { $0.key < $1.key }.map { "\($0.value.count) \($0.key.lowercased())" }.joined(separator: " · "))
                    HStack {
                        TextField("Search downloads…", text: $query)
                        Picker("Status", selection: $status) { ForEach(Self.statuses, id: \.self) { Text($0) } }.frame(width: 220)
                    }
                    if jobs.isEmpty {
                        Card { EmptyState(moment: "models.downloads-empty", title: "Your downloads will appear here",
                                          detail: "Find a model in Discover, choose its files, then review the download.") { Button("Find models") { findModels() } } }
                    }
                    ForEach(shown) { job in
                        Button { selectedId = job.id } label: { row(job) }.buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: .infinity)
                detail.frame(width: 360)
            }
            .onReceive(Timer.publish(every: 0.75, on: .main, in: .common).autoconnect()) { _ in tick += 1 }
            .onAppear { if selectedId == nil { selectedId = jobs.first?.id } }
        }
    }

    func row(_ j: ModelDownload) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) { Text(j.name).font(.headline); Muted(j.repository + " · " + j.variant, small: true) }
            Spacer()
            VStack(alignment: .leading, spacing: 3) {
                Text(j.state + (j.state == "Downloading" ? String(format: " · %.0f%%", j.percent) : "")).foregroundStyle(tone(j.state))
                if j.active || j.state == "Paused" {
                    ProgressView(value: j.state == "Verifying files" ? Double(j.verifiedFiles) / Double(max(1, j.files.count)) : j.percent / 100)
                }
                Muted(j.active || j.state == "Paused" ? j.progressText + (j.rateText().isEmpty ? "" : " · " + j.rateText())
                      : j.state == "Ready in library" ? "Files verified · " + HubFormat.size(j.total) : j.detail, small: true)
            }
            .frame(width: 280, alignment: .leading)
            Button(Self.actionLabel(j)) { act(j) }.disabled(j.state == "Pausing")
        }
        .padding(10).background(RoundedRectangle(cornerRadius: 10).fill(selectedId == j.id ? gym.tint : gym.panel)).contentShape(Rectangle())
    }

    func tone(_ state: String) -> Color { state == "Ready in library" ? gym.success : state == "Needs attention" ? gym.warning : gym.ink }

    func act(_ job: ModelDownload) {
        if job.state == "Cancelled" { findModels(); return }
        Self.act(job, model: model, notice: $notice)
        tick += 1
    }

    var detail: some View {
        Card {
            if let j = jobs.first(where: { $0.id == selectedId }) {
                if j.active || j.state == "Queued" { Pose(moment: "models.downloading", width: 117) }
                Text(j.name).font(.title3.bold())
                Muted(j.repository + " · " + j.variant)
                if let page = HubClient.modelPage(j.repository) { Link("View model card ↗", destination: page) }
                Text(j.state == "Downloading" ? String(format: "%.0f%%", j.percent) : j.state).font(.title2.bold()).foregroundStyle(tone(j.state))
                if !j.terminal { ProgressView(value: j.state == "Verifying files" ? Double(j.verifiedFiles) / Double(max(1, j.files.count)) : j.percent / 100) }
                Text(j.state == "Ready in library" ? "\(j.files.count) \(j.files.count == 1 ? "file" : "files") verified · " + HubFormat.size(j.total) : j.progressText)
                if !j.rateText().isEmpty { Muted(j.rateText(), small: true) }
                HStack {
                    Button(Self.actionLabel(j)) { act(j) }.buttonStyle(.borderedProminent).disabled(j.state == "Pausing")
                    if !j.terminal {
                        Button("Cancel download") { do { try model.downloads?.pause(j.id, cancel: true) } catch { notice = Notice(text: describe(error), tone: .error) } }
                            .disabled(j.state == "Pausing")
                    }
                }
                Muted(j.detail + (["Paused", "Cancelled"].contains(j.state) ? "\nRetained partial files: " + j.staging : ""), small: true)
                DisclosureGroup("Files") {
                    Text(fileLines(j)).font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }
                LabeledContent("Destination folder", value: j.folder)
                DisclosureGroup("Details") {
                    Text("Source: Hugging Face\nPublisher: \(j.repository.split(separator: "/").first ?? "")\nLicense: \(j.license)\nPinned commit: \(j.revision)\nCreated: \(j.created.formatted(date: .abbreviated, time: .shortened))"
                         + (j.completed.map { "\nVerified: \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "") + "\nIntegrity: SHA-256 for LFS; Git blob SHA-1 for repository files.")
                        .font(.system(size: 12)).textSelection(.enabled)
                }
                Muted("Models remain stopped until you choose Start & connect in Library.", small: true)
            } else {
                Text("Select a download").font(.title3.bold())
                Muted("Progress, verified files and destination appear here.")
            }
            Divider()
            Heading("Download storage", size: 16)
            let folder = (try? DownloadSettings.folder()) ?? DownloadSettings.defaultFolder
            Text(folder).font(.system(size: 12)).textSelection(.enabled)
            Muted(DownloadSettings.space(folder), small: true)
            Button("Change download folder") {
                guard let url = chooseFolder("Choose where downloaded models are stored") else { return }
                do { try DownloadSettings.setFolder(url.path); tick += 1 } catch { notice = Notice(text: describe(error), tone: .error) }
            }
            Muted("Applies to future downloads. Existing models and captured download destinations stay where they are.", small: true)
        }
    }

    func fileLines(_ j: ModelDownload) -> String {
        var preceding: Int64 = 0
        return j.files.enumerated().map { i, f in
            let bytes = min(max(j.received - preceding, 0), f.size)
            preceding += f.size
            return f.path + "\n" + (i < j.verifiedFiles ? "Verified · " : "") + HubFormat.size(bytes) + " / " + HubFormat.size(f.size)
        }.joined(separator: "\n\n")
    }
}
