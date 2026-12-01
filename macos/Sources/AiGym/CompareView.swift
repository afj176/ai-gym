import AiGymCore
import SwiftUI

/// Compare models: two saved connections answer the same held-out prompts; the evidence is kept.
struct CompareView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.gym) var gym
    @State private var connections: [Connection] = []
    @State private var datasets: [Dataset] = []
    @State private var evidence: [Evidence] = []
    @State private var dataset = ""
    @State private var baseline = ""
    @State private var candidate = ""
    @State private var open: Evidence?
    @State private var running: Cancellation?
    @State private var progress = ""
    @State private var notice: Notice?
    @State private var emptyMoment = "compare.empty"

    var body: some View {
        Page("Compare models", "Read both answers against the same held-out prompts.") {
            NoticeBar(notice: $notice)
            Card {
                Heading("New comparison", size: 20)
                Muted("Sends up to ten held-out prompts to both connections, one at a time. Expected answers are withheld from the models.")
                Picker("Dataset", selection: $dataset) {
                    if datasets.isEmpty { Text("No saved datasets").tag("") }
                    ForEach(datasets) { Text($0.name).tag($0.id) }
                }
                HStack {
                    Picker("Baseline", selection: $baseline) { connectionOptions }
                    Picker("Candidate", selection: $candidate) { connectionOptions }
                }
                HStack {
                    Button("Run comparison") { run() }.buttonStyle(.borderedProminent).disabled(running != nil || connections.count < 2 || datasets.isEmpty)
                    if running != nil { Button("Cancel") { running?.cancel() } }
                    Muted(progress)
                }
            }
            Card {
                Heading("Saved comparisons")
                if evidence.isEmpty { Muted("No saved comparisons yet.") }
                ForEach(evidence) { item in
                    Button { open = item } label: {
                        HStack {
                            Text("\(Compare.sideName(item.data["Baseline"], saved: connections)) vs \(Compare.sideName(item.data["Candidate"], saved: connections))")
                            Spacer()
                            Muted("\(item.rows.count / 2) prompts", small: true).frame(width: 90, alignment: .trailing)
                            Pill(item.state, color: gym.tone(item.state))
                        }
                        .padding(6).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            if let open { detail(open) } else {
                Card { EmptyState(moment: emptyMoment, title: "No comparison open", detail: "Run a comparison, or open retained evidence from the list above. Nothing is shown until responses are actually observed.") }
            }
        }
        .task(id: model.revision) { refresh() }
    }

    @ViewBuilder var connectionOptions: some View {
        if connections.isEmpty { Text("No saved connections").tag("") }
        ForEach(connections) { Text("\($0.displayName) · \($0.model)").tag($0.id) }
    }

    func median(_ values: [Int]) -> String {
        guard !values.isEmpty else { return "—" }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        let value = sorted.count % 2 == 0 ? Double(sorted[mid - 1] + sorted[mid]) / 2 : Double(sorted[mid])
        return "\(Int(value.rounded())) ms"
    }

    @ViewBuilder
    func detail(_ item: Evidence) -> some View {
        let a = Compare.sideName(item.data["Baseline"], saved: connections), b = Compare.sideName(item.data["Candidate"], saved: connections)
        let pairs = item.pairs
        let base = pairs.map(\.0), cand = pairs.compactMap(\.1)
        Card {
            HStack { Pose(moment: "compare.result", width: 84); Heading("\(a) vs \(b)", size: 20); Pill(item.state, color: gym.tone(item.state)) }
            Muted(item.data["Qualification"]?.string ?? Compare.qualification, small: true)
            HStack {
                Tile(caption: "Baseline exact matches", value: "\(base.filter { $0["ExactMatch"]?.bool == true }.count) of \(base.count)")
                Tile(caption: "Candidate exact matches", value: "\(cand.filter { $0["ExactMatch"]?.bool == true }.count) of \(cand.count)")
                Tile(caption: "Baseline median latency", value: median(base.compactMap { $0["Milliseconds"]?.int }))
                Tile(caption: "Candidate median latency", value: median(cand.compactMap { $0["Milliseconds"]?.int }))
            }
            ForEach(Array(pairs.enumerated()), id: \.offset) { number, pair in
                VStack(alignment: .leading, spacing: 8) {
                    Eyebrow("Held-out prompt \(number + 1)")
                    Text((pair.0["Prompt"]?.array ?? []).map { "\($0["Role"]?.string ?? ""): \($0["Content"]?.string ?? "")" }.joined(separator: "\n\n")).textSelection(.enabled)
                    VStack(alignment: .leading, spacing: 4) { Eyebrow("Expected (withheld from both models)"); Text(pair.0["Expected"]?.string ?? "").textSelection(.enabled) }
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading).background(RoundedRectangle(cornerRadius: 10).fill(gym.raised))
                    HStack(alignment: .top) { answer(a, pair.0); answer(b, pair.1) }
                }
                .padding(12).background(RoundedRectangle(cornerRadius: 10).stroke(gym.border))
            }
        }
    }

    func answer(_ label: String, _ row: JSON?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Eyebrow(label)
                Spacer()
                if let row { Pill(row["ExactMatch"]?.bool == true ? "Exact match" : "Differs", color: row["ExactMatch"]?.bool == true ? gym.success : nil) }
            }
            Text(row?["Output"]?.string ?? "Not observed.").textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            if let row { Muted("\(row["Milliseconds"]?.int ?? 0) ms · \(row["FinishReason"]?.string ?? "")", small: true) }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading).background(RoundedRectangle(cornerRadius: 10).fill(gym.raised))
    }

    func refresh() {
        connections = Connections.load()
        datasets = Datasets.load().datasets.sorted { $0.imported > $1.imported }
        evidence = Compare.list()
        if dataset.isEmpty || !datasets.contains(where: { $0.id == dataset }) { dataset = datasets.first?.id ?? "" }
        if baseline.isEmpty || !connections.contains(where: { $0.id == baseline }) { baseline = connections.first?.id ?? "" }
        if let wanted = model.compareCandidate, connections.contains(where: { $0.id == wanted }) {
            candidate = wanted
            if baseline == wanted { baseline = connections.first { $0.id != wanted }?.id ?? "" }
            model.compareCandidate = nil
        }
        if candidate.isEmpty || !connections.contains(where: { $0.id == candidate }) || candidate == baseline {
            candidate = connections.first { $0.id != baseline }?.id ?? ""
        }
    }

    func run() {
        guard let data = datasets.first(where: { $0.id == dataset }), let a = connections.first(where: { $0.id == baseline }),
              let b = connections.first(where: { $0.id == candidate }) else { return }
        guard a.id != b.id else { notice = Notice(text: "Choose two different connections.", tone: .warn); return }
        let cancel = Cancellation()
        running = cancel
        emptyMoment = "compare.running"
        runInBackground({ try Compare.run(data, baseline: a, candidate: b, cancelled: cancel) { message, item in
            Task { @MainActor in progress = message; open = item; model.status = "Comparing · " + message }
        } }, done: { item in
            running = nil; progress = ""; model.status = ""
            let completed = item.data["State"]?.string == "Completed"
            notice = Notice(text: completed ? "Comparison saved." : "Comparison cancelled. Completed rows are kept.", tone: completed ? .success : .info)
            emptyMoment = "compare.empty"
            refresh(); open = evidence.first { $0.url == item.url } ?? item
            model.changed()
        }, failed: { error in
            running = nil; progress = ""; model.status = ""
            emptyMoment = "error"
            notice = Notice(text: "Comparison stopped: \(describe(error)). Completed rows are kept.", tone: .error)
            refresh()
        })
    }
}
