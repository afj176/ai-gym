import AiGymCore
import SwiftUI

/// Datasets: import JSONL, review every example and the entity split, approve, export a bundle.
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
    @State private var emptyMoment = "datasets.empty"

    var current: Dataset? { saved.first { $0.id == selected } }

    var body: some View {
        Page("Datasets", "Import conversations, review the split and export a training bundle.") {
            NoticeBar(notice: $notice)
            HStack(alignment: .top, spacing: 16) {
                Card {
                    Heading("Saved datasets")
                    Button("Import JSONL") { importFile() }.buttonStyle(.borderedProminent).frame(maxWidth: .infinity)
                    ForEach(saved) { data in
                        Button { selected = data.id; filter = 0; index = 0; approved = false; exported = false } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(data.name).font(.system(size: 14, weight: .bold))
                                Muted("\(data.examples.count) examples · \(data.entities) entities", small: true)
                            }
                            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 8).fill(selected == data.id ? gym.tint : Color.clear))
                        }
                        .buttonStyle(.plain)
                    }
                    Muted("Each line needs an entity and role/content messages ending in an assistant response. Entity groups stay together in the deterministic 80/20 split.", small: true)
                }
                .frame(width: 300)
                if let data = current { detail(data) } else {
                    Card {
                        EmptyState(moment: saved.isEmpty ? emptyMoment : "datasets.choose",
                                   title: saved.isEmpty ? "Bring some conversations" : "Choose a dataset",
                                   detail: saved.isEmpty ? "Import a JSONL file to see its examples, the train / held-out split and its fingerprint here." : "Select a saved dataset on the left to review its examples and split.")
                    }
                }
            }
        }
        .task(id: model.revision) { refresh() }
    }

    @ViewBuilder
    func detail(_ data: Dataset) -> some View {
        let held = Datasets.heldOut(data)
        let heldExamples = data.examples.filter { held.contains($0.entity) }.count
        let items = data.examples.filter { filter == 0 || held.contains($0.entity) == (filter == 2) }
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
                Muted("\(data.examples.count - heldExamples) training · \(heldExamples) held out. \(held.count) of \(data.entities) entities are held out: the first ceil(20%) in SHA-256 order. An entity's examples always stay on one side.", small: true)
                Text("Source SHA-256 \(data.sourceHash)").font(.system(size: 12)).foregroundStyle(gym.muted).textSelection(.enabled)
            }
            Card {
                Eyebrow("Step 2")
                Heading("Review the examples")
                Muted("Page through every conversation. Held-out entities never appear in the training split.")
                HStack {
                    Picker("Split", selection: $filter) { Text("All examples").tag(0); Text("Training").tag(1); Text("Held out").tag(2) }
                        .labelsHidden().frame(width: 180).onChange(of: filter) { _, _ in index = 0 }
                    Spacer()
                    Muted(items.isEmpty ? "No examples in this split" : "Example \(min(index, items.count - 1) + 1) of \(items.count)").frame(width: 200, alignment: .trailing)
                }
                if !items.isEmpty {
                    let example = items[min(index, items.count - 1)]
                    HStack {
                        Pill(held.contains(example.entity) ? "Held out" : "Training", color: held.contains(example.entity) ? gym.heldOut : gym.accent)
                        Muted("Entity · \(example.entity)", small: true)
                    }
                    ForEach(Array(example.messages.enumerated()), id: \.offset) { _, message in
                        VStack(alignment: .leading, spacing: 4) {
                            Eyebrow(message.role)
                            Text(message.content).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(10).background(RoundedRectangle(cornerRadius: 10).fill(gym.raised))
                    }
                    HStack {
                        Button("Previous") { index = max(0, index - 1) }.disabled(index == 0)
                        Button("Next") { index = min(items.count - 1, index + 1) }.disabled(index >= items.count - 1)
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
            }
        }
    }

    func refresh() {
        let result = Datasets.load()
        saved = result.datasets.sorted { $0.imported > $1.imported }
        if !result.skipped.isEmpty {
            notice = Notice(text: "Some saved datasets could not be read and were left on disk: " + result.skipped.map { "\($0.file) (\($0.reason))" }.joined(separator: "; "), tone: .warn)
        }
    }

    func importFile() {
        guard let url = chooseFile("Import JSONL conversations", extensions: ["jsonl"]) else { return }
        runInBackground({ () -> Dataset in
            let data = try Datasets.importJSONL(url)
            try Datasets.save(data)
            return data
        }, done: { data in
            emptyMoment = "datasets.imported"
            refresh()
            selected = data.id
            approved = false
            exported = false
            notice = Notice(text: "Imported \(data.examples.count) examples from \(url.lastPathComponent). Review them before approving export.", tone: .success)
            model.changed()
        }, failed: { error in
            emptyMoment = error is DatasetError ? "datasets.issues" : "error"
            notice = Notice(text: describe(error), tone: .error)
        })
    }

    func export(_ data: Dataset) {
        guard let parent = chooseFolder("Choose where to create the bundle folder") else { return }
        let safe = String(data.name.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "-" }.prefix(40))
        var target = parent.appendingPathComponent("ai-gym-bundle-\(safe.isEmpty ? "dataset" : safe)")
        var suffix = 2
        while FileManager.default.fileExists(atPath: target.path) { target = parent.appendingPathComponent("ai-gym-bundle-\(safe)-\(suffix)"); suffix += 1 }
        exporting = true
        let destination = target
        runInBackground({ () -> URL in
            let path = try Datasets.export(data, to: destination)
            Datasets.rememberBundle(name: data.name, path: path)
            return path
        }, done: { path in
            exporting = false
            exported = true
            notice = Notice(text: "Exported a verified bundle to \(path.path). Open Training lab to use it.", tone: .success)
        }, failed: { error in
            exporting = false
            notice = Notice(text: describe(error), tone: .error)
        })
    }
}
