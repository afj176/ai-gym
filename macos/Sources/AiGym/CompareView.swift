import AiGymCore
import SwiftUI

/// Compare models (MainWindow.GymCompare.cs): two saved connections answer the same held-out prompts; the evidence is kept.
/// Set up says why it cannot run yet; Evidence lists the prompts, both answers, latency per example and the evidence file.
/// CompareLab (AiGymCore) holds the texts and figures; this view lays them out.
struct CompareView: View {
    enum Mode: String, CaseIterable { case setup = "Set up", evidence = "Evidence" }

    @EnvironmentObject var model: AppModel
    @Environment(\.gym) var gym
    @State private var mode = Mode.setup
    @State private var connections: [Connection] = []
    @State private var datasets: [Dataset] = []
    @State private var evidence: [Evidence] = []
    @State private var dataset = ""
    @State private var baseline = ""
    @State private var candidate = ""
    @State private var open: Evidence?
    @State private var example = 0
    @State private var running: Cancellation?
    @State private var progress = ""
    @State private var observed = 0
    @State private var expected = 0
    @State private var notice: Notice?
    @State private var emptyMoment = "compare.empty"
    @State private var chart = ChartState(CompareLab.latencyChart)
    @State private var measurements = false
    @State private var showExpected = false
    @State private var started = false

    var reason: String {
        CompareLab.setupReason(busy: running != nil, comparing: running != nil, connections: connections.count, datasets: datasets.count,
                               baseline: baseline, candidate: candidate, dataset: dataset)
    }

    var body: some View {
        Page("Compare models", "Read both responses against the same held-out prompt.", actions: { Button("New comparison") { mode = .setup } }) {
            NoticeBar(notice: $notice)
            Picker("View", selection: $mode) { ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().frame(width: 220)
                .cyclesViews($mode, through: Mode.allCases) // Shell: Ctrl+Tab
            switch mode {
            case .setup: setup
            case .evidence: evidenceCard
            }
        }
        .task(id: model.revision) { refresh() }
    }

    // MARK: Set up

    var setup: some View {
        Card {
            Eyebrow("Step 1")
            Heading("Set up the comparison", size: 20)
            Muted("Choose two distinct saved connections and a dataset. Up to ten held-out conversations are sent to both endpoints; expected responses are withheld from requests.")
            HStack {
                Picker("Baseline", selection: $baseline) { connectionOptions }
                Picker("Candidate", selection: $candidate) { connectionOptions }
            }
            Picker("Held-out dataset", selection: $dataset) {
                Text("Choose a saved dataset").tag("")
                ForEach(datasets) { Text($0.name).tag($0.id) }
            }
            if let data = datasets.first(where: { $0.id == dataset }) { Muted(CompareLab.datasetFact(data), small: true) }
            HStack {
                Button("Compare held-out responses") { run() }.buttonStyle(.borderedProminent).disabled(!reason.isEmpty)
                Button("Cancel") { running?.cancel() }.disabled(running == nil)
                Button("Refresh choices") { refresh() }.disabled(running != nil)
            }
            if !reason.isEmpty { Muted(reason, small: true) }
            if CompareLab.showSetupLinks(busy: running != nil, connections: connections.count, datasets: datasets.count) {
                HStack {
                    Button("Open Models & connections") { model.go(.models) }
                    Button("Open Datasets") { model.go(.datasets) }
                }
            }
            if running != nil {
                ProgressView(value: Double(observed), total: Double(max(1, expected)))
                Muted(progress, small: true)
            } else if !progress.isEmpty { Muted(progress, small: true) }
        }
    }

    @ViewBuilder var connectionOptions: some View {
        Text("Choose a saved connection").tag("")
        ForEach(connections) { Text("\($0.displayName) · \($0.model)").tag($0.id) }
    }

    // MARK: Evidence

    var evidenceCard: some View {
        Card {
            Eyebrow("Step 2")
            Heading("Read the evidence", size: 20)
            Muted("Responses and observed client latency for each held-out example. Exact matches are not a general quality score.")
            if !evidence.isEmpty {
                Picker("Saved comparison", selection: Binding(get: { open?.url.path ?? "" }, set: { path in
                    if let item = evidence.first(where: { $0.url.path == path }) { show(item) }
                })) {
                    if open == nil { Text("Open retained evidence").tag("") }
                    ForEach(evidence) { item in Text(savedTitle(item)).tag(item.url.path) }
                }
                .disabled(running != nil)
            }
            if let open { detail(open) } else {
                EmptyState(moment: emptyMoment, title: "No comparison open", detail: "Run a comparison, or open retained evidence from the list above. Nothing is shown until responses are actually observed.")
            }
        }
    }

    func savedTitle(_ item: Evidence) -> String {
        let modified = (try? item.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        return "\(TrainingLab.savedAt(modified)) · \(item.state) · \(Compare.sideName(item.data["Baseline"], saved: connections)) vs \(Compare.sideName(item.data["Candidate"], saved: connections))"
    }

    @ViewBuilder
    func detail(_ item: Evidence) -> some View {
        let a = Compare.sideName(item.data["Baseline"], saved: connections), b = Compare.sideName(item.data["Candidate"], saved: connections)
        let pairs = item.pairs
        let first = pairs.map(\.0), second = pairs.compactMap(\.1)
        VStack(alignment: .leading, spacing: 14) {
            HStack { Pose(moment: "compare.result", width: 84); Pill(item.state, color: gym.tone(item.state)); Heading("\(a)  vs  \(b)", size: 17) }
            HStack(alignment: .top, spacing: 16) {
                if !first.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Heading("Held-out prompts", size: 18)
                        ScrollView {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(Array(first.enumerated()), id: \.offset) { index, row in
                                    Button { example = index; showExpected = false } label: {
                                        Text(CompareLab.promptTitle(row, index)).lineLimit(2).padding(8).frame(maxWidth: .infinity, alignment: .leading)
                                            .background(RoundedRectangle(cornerRadius: 8).fill(example == index ? gym.tint : Color.clear)).contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .frame(maxHeight: 325)
                    }
                    .frame(width: 260)
                }
                VStack(alignment: .leading, spacing: 12) {
                    if let note = CompareLab.interruptedNote(item) { Muted(note) }
                    if first.indices.contains(example) {
                        inspect(example, first[example], second.indices.contains(example) ? second[example] : nil, a, b)
                    } else if first.isEmpty && example == 0, let pair = pairs.first {
                        inspect(0, pair.0, pair.1, a, b)
                    }
                    if CompareLab.waiting(item) {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("Example 1 · held-out prompt waiting for its first response").redacted(reason: .placeholder)
                            HStack(alignment: .top) {
                                Text(String(repeating: "Waiting for the baseline response. ", count: 3)).redacted(reason: .placeholder).frame(maxWidth: .infinity, alignment: .leading)
                                Text(String(repeating: "Waiting for the candidate response. ", count: 3)).redacted(reason: .placeholder).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(16).background(RoundedRectangle(cornerRadius: 11).stroke(gym.border))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            DisclosureGroup("Comparison measurements and evidence", isExpanded: $measurements) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        StatTile("Baseline exact matches", value: CompareLab.matches(first), detail: a)
                        StatTile("Baseline median latency", value: CompareLab.median(first), detail: "\(first.count) responses")
                        StatTile("Candidate exact matches", value: CompareLab.matches(second), detail: b)
                        StatTile("Candidate median latency", value: CompareLab.median(second), detail: "\(second.count) responses")
                    }
                    if !first.isEmpty { ChartPanel(state: $chart, table: CompareLab.latencyTable(item), height: 280) }
                    Muted(item.data["Qualification"]?.string ?? Compare.qualification, small: true)
                    ValueRow(label: "Evidence file", value: item.url.path)
                }
                .padding(.top, 6)
            }
        }
    }

    func inspect(_ index: Int, _ row: JSON, _ other: JSON?, _ a: String, _ b: String) -> some View {
        let entity = CompareLab.entity(row["EntityHash"]?.string ?? "")
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text("Example \(index + 1)").font(.system(size: 14, weight: .semibold))
                Muted(entity.text, small: true).help(entity.help)
            }
            if let prompt = row["Prompt"]?.array {
                ScrollView {
                    Text(prompt.map { "\($0["Role"]?.string ?? ""): \($0["Content"]?.string ?? "")" }.joined(separator: "\n\n"))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 190)
            }
            DisclosureGroup("Show expected reply", isExpanded: $showExpected) {
                ScrollView { Text(row["Expected"]?.string ?? "").textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 160)
            }
            HStack(alignment: .top) { answer("Baseline", a, row); answer("Candidate", b, other) }
        }
        .padding(16).background(RoundedRectangle(cornerRadius: 11).stroke(gym.border))
    }

    func answer(_ role: String, _ name: String, _ row: JSON?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(role) · \(name)").font(.system(size: 13, weight: .semibold))
            if let row {
                HStack(spacing: 8) {
                    Pill("\(ChartFormat.n0(row["Milliseconds"]?.int ?? 0)) ms")
                    if row["ExactMatch"]?.bool == true { Pill("Exact match", color: gym.accent) } else { Pill("Differs from expected") }
                    if let finish = CompareLab.finish(row["FinishReason"]?.string) { Pill(finish.text, color: finish.warn ? gym.warning : nil) }
                }
                ScrollView {
                    Text((row["Output"]?.string ?? "").isEmpty ? "(empty response)" : row["Output"]?.string ?? "").textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 260)
            } else {
                Muted("No response observed yet.")
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading).background(RoundedRectangle(cornerRadius: 12).fill(gym.raised))
    }

    // MARK: Work

    func show(_ item: Evidence) {
        if open?.url != item.url { example = 0; showExpected = false }
        open = item
        chart.caption = CompareLab.latencyCaption(item, baseline: Compare.sideName(item.data["Baseline"], saved: connections),
                                                  candidate: Compare.sideName(item.data["Candidate"], saved: connections))
        chart.loaded = item.pairs.count
    }

    func refresh() {
        connections = Connections.load()
        if let unreadable = Connections.readError() { notice = Notice(text: unreadable, tone: .error) } // Shell: profile safety
        runInBackground({ () -> [Dataset] in
            let found = Datasets.load().datasets.sorted { $0.imported > $1.imported }
            for data in found { _ = Datasets.split(data) }
            return found
        }, done: { found in
            datasets = found
            if !datasets.contains(where: { $0.id == dataset }) { dataset = "" }
            if running == nil, let id = LabHandoff.match(LabHandoff.takeCompareDataset(), in: datasets) { dataset = id; mode = .setup }
        }, failed: { _ in })
        evidence = Compare.list()
        if !connections.contains(where: { $0.id == baseline }) { baseline = "" }
        if !connections.contains(where: { $0.id == candidate }) { candidate = "" }
        // "Use in Compare" and "Compare on held-out prompts" land here with the candidate (and the run's dataset) chosen.
        if let wanted = model.compareCandidate, running == nil {
            if let picked = UseInCompare.open(wanted, baseline: baseline, connections: connections) {
                baseline = picked.baseline
                candidate = picked.candidate
            } else {
                notice = Notice(text: "That model's connection is not saved, so it could not be preselected. Start it again from Models & connections.", tone: .warn)
            }
            model.compareCandidate = nil
            mode = .setup
        }
        if let current = open, let fresh = evidence.first(where: { $0.url == current.url }) { show(fresh) }
        // Open the latest retained evidence, if any, instead of an empty panel.
        if !started {
            started = true
            if open == nil, let latest = evidence.first {
                show(latest)
                if model.compareCandidate == nil && mode == .setup && candidate.isEmpty { mode = .evidence }
            }
        }
    }

    func run() {
        guard let data = datasets.first(where: { $0.id == dataset }), let a = connections.first(where: { $0.id == baseline }),
              let b = connections.first(where: { $0.id == candidate }) else { return }
        // Shell: one lab operation at a time; Esc and closing cancel it.
        guard let cancel = model.beginOperation() else { notice = Notice(text: Shell.busyMessage, tone: .warn); return }
        running = cancel
        expected = Compare.prompts(data).count * 2
        observed = 0
        emptyMoment = "compare.running"
        mode = .evidence
        let prompts = expected / 2
        runInBackground({ try Compare.run(data, baseline: a, candidate: b, cancelled: cancel) { _, item in
            Task { @MainActor in
                observed = item.rows.count
                progress = CompareLab.progress(item, prompts: prompts)
                model.status = "Compare models · " + progress
                show(item)
            }
        } }, done: { item in
            running = nil; model.status = ""; model.endOperation(cancel) // Shell
            let completed = item.data["State"]?.string == "Completed"
            if completed { progress = ""; notice = Notice(text: CompareLab.completedNotice, tone: .success) }
            emptyMoment = "compare.empty"
            refresh()
            show(evidence.first { $0.url == item.url } ?? item)
            model.changed()
        }, failed: { error in
            running = nil; model.status = ""; model.endOperation(cancel) // Shell
            emptyMoment = "error"
            notice = Notice(text: describe(error), tone: .error)
            refresh()
        })
    }
}
