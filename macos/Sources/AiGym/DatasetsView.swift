import AiGymCore
import SwiftUI

/// Datasets: add AI Gym JSONL or your own files, review every example and the entity split, approve, export a bundle.
struct DatasetsView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.gym) var gym
    @State private var saved: [Dataset] = []
    @State private var selected: String?
    @State private var notice: Notice?
    @State private var filter = 0
    @State private var index = 0
    @State private var approved = false
    @State private var exporting = false
    @State private var exported = false
    /// The bundle folder the last export wrote, shown with Copy, Open folder and Use in Training lab.
    @State private var exportedPath: String?
    @State private var dropTargeted = false
    /// Importing one AI Gym JSONL file; a large one takes a while.
    @State private var importing = false
    /// The newest reading of the saved datasets; an older one that arrives later is dropped.
    @State private var refreshRun = 0
    @State private var emptyMoment = "datasets.empty"
    /// The Add dataset view is shown in place of the detail; the selection before it opened comes back on Cancel.
    @State private var adding = false
    @State private var beforeAdding: String?
    @State private var session = AddDatasetSession()
    /// The Enrich view is shown in place of the detail of the dataset it enriches.
    @State private var enriching = false
    @State private var enrich = EnrichSession()

    var current: Dataset? { saved.first { $0.id == selected } }

    var body: some View {
        Page("Datasets", "Add conversations, review the split and export a training bundle.") {
            NoticeBar(notice: $notice)
            HStack(alignment: .top, spacing: 16) {
                Card {
                    Heading("Saved datasets")
                    Button("Add dataset") { addDataset() }.buttonStyle(.borderedProminent).frame(maxWidth: .infinity).disabled(session.loading || importing)
                    if importing { Muted("Reading files…", small: true) }
                    Button("Find one on Hugging Face or Kaggle") { addOnline() }.frame(maxWidth: .infinity)
                    ForEach(saved) { data in
                        Button { adding = false; closeEnrich(); selected = data.id; filter = 0; index = 0; approved = false; exported = false; exportedPath = nil } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(data.name).font(.system(size: 14, weight: .bold))
                                Muted("\(data.examples.count) examples · \(data.entities) entities", small: true)
                            }
                            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 8).fill(selected == data.id ? gym.tint : Color.clear))
                        }
                        .buttonStyle(.plain)
                    }
                    Muted("An AI Gym JSONL file imports directly. CSV, TSV, JSON and other JSONL files open a step that turns their rows into conversations. Entity groups stay together in the deterministic 80/20 split.", small: true)
                }
                .frame(width: 300)
                if adding {
                    AddDatasetView(session: $session, notice: $notice, saved: { data in added(data) }, closed: { closeAdd() })
                } else if enriching && enrich.dataset != nil {
                    EnrichView(session: $enrich, notice: $notice, saved: { data in added(data) }, closed: { closeEnrich() })
                } else if let data = current { detail(data) } else {
                    Card {
                        EmptyState(moment: saved.isEmpty ? emptyMoment : "datasets.choose",
                                   title: saved.isEmpty ? "Bring some conversations" : "Choose a dataset",
                                   detail: saved.isEmpty ? "Add a dataset to see its examples, the train / held-out split and its fingerprint here." : "Select a saved dataset on the left to review its examples and split.")
                    }
                }
            }
        }
        .task(id: model.revision) { refresh() }
        .task(id: model.autopilotSequence) { await showAutopilot() }
        // Shell: a dataset chosen in the title bar search opens here.
        .onAppear { openRequested(model.openDataset) }
        .onChange(of: model.openDataset) { _, id in openRequested(id) }
        // Dropping files anywhere on the page adds them, same as the picker.
        .dropDestination(for: URL.self) { urls, _ in dropped(urls); return true } isTargeted: { dropTargeted = $0 }
        .overlay(alignment: .top) {
            if dropTargeted {
                Text(DatasetDrop.caption).font(.system(size: 13, weight: .semibold)).padding(.horizontal, 14).padding(.vertical, 6)
                    .background(Capsule().fill(gym.tint)).overlay(Capsule().stroke(gym.accent)).padding(.top, 12).allowsHitTesting(false)
            }
        }
    }

    /// Dropped files: the supported ones are added as the file picker adds them; other file types are not imported.
    func dropped(_ urls: [URL]) {
        let accepted = DatasetDrop.accepted(urls.filter(\.isFileURL))
        guard !accepted.isEmpty else { notice = Notice(text: DatasetDrop.unsupported, tone: .warn); return }
        addFrom(accepted)
    }

    /// Shell: selects a dataset from the title bar search, as Windows selects it in the list.
    func openRequested(_ id: String?) {
        guard let id else { return }
        adding = false; closeEnrich(); selected = id; filter = 0; index = 0; approved = false; exported = false
        model.openDataset = nil
    }

    @ViewBuilder
    func detail(_ data: Dataset) -> some View {
        // Worked out once per dataset, off the main thread (refresh), so drawing a large one does no work.
        let split = Datasets.split(data)
        let held = split.held
        let heldExamples = split.heldOut.count
        let count = filter == 0 ? data.examples.count : filter == 1 ? split.training.count : heldExamples
        VStack(spacing: 14) {
            Card {
                Eyebrow("Selected dataset")
                Heading(data.name, size: 22)
                Muted("Imported " + data.imported.formatted(date: .abbreviated, time: .shortened), small: true)
                HStack { Tile(caption: "Examples", value: "\(data.examples.count)"); Tile(caption: "Entities", value: "\(data.entities)"); Tile(caption: "Held-out entities", value: "\(held.count)") }
                GeometryReader { geo in
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 6).fill(gym.accent).frame(width: max(20, (geo.size.width - 4) * CGFloat(data.examples.count - heldExamples) / CGFloat(data.examples.count)))
                        RoundedRectangle(cornerRadius: 6).fill(gym.heldOut)
                    }
                }
                .frame(height: 10)
                Muted("\(data.examples.count - heldExamples) training · \(heldExamples) held out. " + Datasets.splitNote(data), small: true)
                ValueRow(label: "Source SHA-256", value: data.sourceHash)
                HStack {
                    Button("Enrich with AI") { startEnrich(data) }
                    Muted("A chat model on this computer writes more ways to ask. The result is a new dataset; this one is not changed.", small: true)
                }
            }
            Card {
                Eyebrow("Step 2")
                Heading("Review the examples")
                Muted("Page through every conversation. Held-out entities never appear in the training split.")
                HStack {
                    Picker("Split", selection: $filter) { Text("All examples").tag(0); Text("Training").tag(1); Text("Held out").tag(2) }
                        .labelsHidden().frame(width: 180).onChange(of: filter) { _, _ in index = 0 }
                    Spacer()
                    Muted(count == 0 ? "No examples in this split" : "Example \(min(index, count - 1) + 1) of \(count)").frame(width: 200, alignment: .trailing)
                }
                if count > 0 {
                    let at = min(index, count - 1)
                    let example = data.examples[filter == 0 ? at : Int(filter == 1 ? split.training[at] : split.heldOut[at])]
                    HStack {
                        Pill(held.contains(example.entity) ? "Held out" : "Training", color: held.contains(example.entity) ? gym.heldOut : gym.accent)
                        Muted("Entity · \(example.entity)" + (example.origin == "generated" ? " · Generated by a model" : ""), small: true)
                    }
                    ForEach(Array(example.messages.enumerated()), id: \.offset) { _, message in
                        VStack(alignment: .leading, spacing: 4) {
                            Eyebrow(message.weight == 0 ? "\(message.role) · not learned from" : message.role)
                            Text(message.content).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(10).background(RoundedRectangle(cornerRadius: 10).fill(gym.raised))
                    }
                    HStack {
                        Button("Previous") { index = max(0, index - 1) }.disabled(index == 0)
                        Button("Next") { index = min(count - 1, index + 1) }.disabled(index >= count - 1)
                    }
                }
            }
            Card {
                Eyebrow("Step 3")
                Heading("Approve and export")
                Toggle("I reviewed these examples and the split. Export them for training.", isOn: $approved)
                HStack {
                    Button("Export training bundle") { export(data) }.buttonStyle(.borderedProminent).disabled(!approved || exporting)
                    Spacer()
                    if exported { Pose(moment: "datasets.exported", width: 144) }
                }
                Muted("Writes train.jsonl, evaluation.jsonl and a SHA-256 manifest into a new folder. Existing bundles are never overwritten.", small: true)
                if exported, let exportedPath {
                    ValueRow(label: DatasetDrop.exportedTo, value: exportedPath, folder: true)
                    Button("Use in Training lab") { LabHandoff.trainingBundle = exportedPath; model.go(.training) }.buttonStyle(.borderedProminent)
                }
            }
        }
    }

    func refresh() {
        refreshRun += 1
        let run = refreshRun
        runInBackground({ () -> (datasets: [Dataset], skipped: [SkippedDataset]) in
            let result = Datasets.load()
            for data in result.datasets { _ = data.entities; _ = Datasets.split(data) }
            return (result.datasets.sorted { $0.imported > $1.imported }, result.skipped)
        }, done: { result in
            guard run == refreshRun else { return }
            saved = result.datasets
            if !result.skipped.isEmpty {
                notice = Notice(text: "Some saved datasets could not be read and were left on disk: " + result.skipped.map { "\($0.file) (\($0.reason))" }.joined(separator: "; "), tone: .warn)
            }
        }, failed: { _ in })
    }

    /// Shows a dataset just saved without waiting for the list to be read again.
    func show(_ data: Dataset) {
        if !saved.contains(where: { $0.id == data.id }) { saved.insert(data, at: 0) }
        refresh()
        selected = data.id
    }

    /// An AI Gym JSONL file chosen on its own still imports directly. Anything else opens the Add dataset view.
    func addDataset() {
        let urls = chooseFiles("Add a dataset", extensions: AddDatasetSession.fileTypes)
        guard !urls.isEmpty else { return }
        addFrom(urls)
    }

    /// Chosen or dropped files: an AI Gym JSONL file on its own imports directly; anything else opens (or joins) Add dataset.
    func addFrom(_ urls: [URL]) {
        if exporting || importing || session.loading || session.saving { notice = Notice(text: DatasetDrop.busy, tone: .warn); return }
        if model.operationActive { notice = Notice(text: Shell.busyMessage, tone: .warn); return } // Shell: as Windows refuses imports
        let already = adding
        importing = true
        runInBackground({ () -> Dataset? in
            guard let data = AddDatasetSession.directImport(urls, adding: already) else { return nil }
            try Datasets.save(data)
            _ = Datasets.split(data)
            return data
        }, done: { data in
            importing = false
            if let data { imported(data, from: urls[0]); return }
            if !adding { beforeAdding = selected }
            closeEnrich()
            adding = true
            selected = nil
            if session.source != .files { session.stopSources(); session.choose(.files) }
            openSources(urls, session: $session, notice: $notice)
        }, failed: { error in
            importing = false
            emptyMoment = error is DatasetError ? "datasets.issues" : "error"
            notice = Notice(text: describe(error), tone: .error)
        })
    }

    /// Opens the Add dataset view on Hugging Face, or where it was if it is already open.
    func addOnline() {
        closeEnrich()
        if !adding {
            beforeAdding = selected
            session.choose(.hub)
        }
        adding = true
        selected = nil
    }

    func imported(_ data: Dataset, from url: URL) {
        emptyMoment = "datasets.imported"
        show(data)
        approved = false
        exported = false
        notice = Notice(text: "Imported \(data.examples.count) examples from \(url.lastPathComponent). Review them before approving export.", tone: .success)
        model.changed()
    }

    /// After Save the new dataset is selected for the usual review.
    func added(_ data: Dataset) {
        adding = false
        enriching = false
        show(data)
        filter = 0
        index = 0
        approved = false
        exported = false
        emptyMoment = "datasets.imported"
        notice = Notice(text: "Saved \(data.examples.count) conversations as \(data.name). Review them before approving export.", tone: .success)
        model.changed()
    }

    /// Cancel: forget the files and show what was selected before.
    func closeAdd() {
        adding = false
        session.close()
        session = AddDatasetSession()
        selected = beforeAdding
    }

    /// Opens Enrich with AI on a dataset, with the saved connections that can chat.
    func startEnrich(_ data: Dataset) {
        runInBackground({ EnrichSession.order(data) }, done: { order in
            // Another dataset may have been chosen meanwhile.
            guard selected == data.id, !adding else { return }
            enrich.open(data, connections: Connections.load(), order: order)
            enriching = true
        }, failed: { _ in })
    }

    /// Leaves Enrich, stopping any model calls; what the dataset showed before comes back.
    func closeEnrich() {
        enrich.stop()
        enriching = false
    }

    /// Autopilot: shows on these screens what an approved Agent lab step just did, as if it had been typed and clicked here.
    /// The search is typed into the Hugging Face panel, the review opens with its first rows, and a saved dataset is selected for
    /// the usual review. Approving it for export stays with the user.
    func showAutopilot() async {
        guard let shown = model.autopilot else { return }
        model.autopilot = nil
        if case let .imported(dataset, _, _) = shown {
            adding = false
            closeEnrich()
            session.close()
            session = AddDatasetSession()
            show(dataset)
            filter = 0
            index = 0
            approved = false
            exported = false
            emptyMoment = "datasets.imported"
            notice = Notice(text: "Autopilot saved \(dataset.examples.count) conversations as \(dataset.name). Only you can approve it for export, below. Agent lab is waiting for you.", tone: .success)
            return
        }
        if !adding { beforeAdding = selected }
        closeEnrich()
        adding = true
        selected = nil
        if case let .search(query, _) = shown {
            notice = Notice(text: "Autopilot is searching Hugging Face for \"\(query)\", as approved in Agent lab.", tone: .info)
            session.stopSources()
            session.choose(.hub)
            session.hub.query = ""
            for character in query {
                session.hub.query.append(character)
                try? await Task.sleep(nanoseconds: 35_000_000)
                if Task.isCancelled { break }
            }
        } else {
            notice = Notice(text: "Autopilot is reviewing a dataset, as approved in Agent lab. Nothing is downloaded yet.", tone: .info)
        }
        session.showAutopilot(shown)
    }

    func export(_ data: Dataset) {
        guard let parent = chooseFolder("Choose where to create the bundle folder") else { return }
        let safe = String(data.name.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "-" }.prefix(40))
        var target = parent.appendingPathComponent("ai-gym-bundle-\(safe.isEmpty ? "dataset" : safe)")
        var suffix = 2
        while FileManager.default.fileExists(atPath: target.path) { target = parent.appendingPathComponent("ai-gym-bundle-\(safe)-\(suffix)"); suffix += 1 }
        // Shell: export is the window's one lab operation (Esc stops it before the bundle is written).
        guard let operation = model.beginOperation() else { notice = Notice(text: Shell.busyMessage, tone: .warn); return }
        exporting = true
        let destination = target
        runInBackground({ () -> URL in
            if operation.isCancelled { throw CancellationError() }
            let path = try Datasets.export(data, to: destination)
            Datasets.rememberBundle(name: data.name, path: path)
            return path
        }, done: { path in
            exporting = false; model.endOperation(operation) // Shell
            exported = true
            exportedPath = path.path
            notice = Notice(text: DatasetDrop.exported, tone: .success)
        }, failed: { error in
            exporting = false; model.endOperation(operation) // Shell
            notice = Notice(text: error is CancellationError ? Shell.cancelledMessage : describe(error), tone: error is CancellationError ? .info : .error)
        })
    }
}
