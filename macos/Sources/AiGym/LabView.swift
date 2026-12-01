import AiGymCore
import SwiftUI

/// Agent lab: plan with a local chat model, then review and approve every step before it runs.
struct LabView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.gym) var gym
    @State private var agents: [Connection] = []
    @State private var datasets: [Dataset] = []
    @State private var runs: [LabRun] = []
    @State private var agent = ""
    @State private var dataset = ""
    @State private var objective = ""
    @State private var open: LabRun?
    @State private var approved = false
    @State private var busy: Cancellation?
    @State private var notice: Notice?
    @State private var emptyMoment = "lab.empty"
    @State private var tick = 0

    /// AiModelChoices.For(Chat).
    static func chatChoices(_ items: [Connection]) -> [Connection] {
        items.filter { c in
            let last = c.lastCheck(.chat)?["State"]?.string
            if let managed = c.managedCapability, managed != Capability.chat.rawValue { return false }
            if last == "Unavailable" { return false }
            let otherPassed = c.checks.contains { $0["State"]?.string == "Passed" && ![0, 1].contains($0["Capability"]?.int ?? 0) }
            return last == "Passed" || c.managedCapability == Capability.chat.rawValue || !otherPassed
        }
    }

    var body: some View {
        Page("Agent lab", "A local model plans; you approve every step.") {
            NoticeBar(notice: $notice)
            Card {
                Heading("Plan an experiment", size: 20)
                Muted("The model can only choose from five fixed tools. Nothing runs until you review that step's exact arguments.")
                HStack {
                    Picker("Chat connection", selection: $agent) {
                        if agents.isEmpty { Text("No chat connections").tag("") }
                        ForEach(agents) { Text("\($0.displayName) · \($0.model)").tag($0.id) }
                    }
                    Picker("Dataset", selection: $dataset) {
                        Text("No dataset").tag("")
                        ForEach(datasets) { Text($0.name).tag($0.id) }
                    }
                }
                Text("Objective")
                TextEditor(text: $objective).font(.body).frame(minHeight: 80).padding(4).overlay(RoundedRectangle(cornerRadius: 8).stroke(gym.border))
                HStack {
                    Button("Propose plan") { propose() }.buttonStyle(.borderedProminent).disabled(busy != nil || agents.isEmpty)
                    if busy != nil { Button("Cancel") { busy?.cancel() } }
                }
            }
            Card {
                Heading("Saved experiments")
                if runs.isEmpty { Muted("No saved experiments yet.") }
                ForEach(runs) { run in
                    Button { open = run; approved = false } label: {
                        HStack {
                            Text(run.title)
                            Spacer()
                            Muted("\(run.steps.count) steps", small: true).frame(width: 70, alignment: .trailing)
                            Pill(run.state, color: gym.tone(run.state))
                        }
                        .padding(6).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            if let run = open { detail(run).id(tick) } else {
                Card { EmptyState(moment: emptyMoment, title: "No experiment open", detail: "Propose a plan above, or open a saved experiment. Each proposed step shows its tool and exact arguments before anything runs.") }
            }
        }
        .task(id: model.revision) { refresh() }
    }

    func pretty(_ raw: String?) -> String {
        guard let raw, let data = raw.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data),
              let text = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return raw ?? "" }
        return String(decoding: text, as: UTF8.self)
    }

    @ViewBuilder
    func detail(_ run: LabRun) -> some View {
        Card {
            HStack { Heading(run.title, size: 20); Pill(run.state, color: gym.tone(run.state)) }
            if let next = run.nextStep {
                let tool = Lab.tool(next["Tool"]?.string)
                Hero {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 8) {
                            Eyebrow("Next step")
                            Heading("\(next["Title"]?.string ?? "") · \(next["Tool"]?.string ?? "")", size: 16)
                            Muted((tool?.effect == "ModelRequest" ? "Sends a request to the bound local model. " : "Reads local data only. ") + (tool?.description ?? ""), small: true)
                            Text(pretty(next["Arguments"]?.string)).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                            Toggle("I reviewed the next step's exact arguments and want to run it.", isOn: $approved)
                            Button("Run reviewed step") { execute(run, next) }.buttonStyle(.borderedProminent).disabled(!approved || busy != nil)
                        }
                        Spacer()
                        Pose(moment: "lab.review-step", width: 117)
                    }
                }
            } else {
                Hero {
                    HStack {
                        VStack(alignment: .leading) {
                            Heading("Every step completed", size: 20)
                            Muted("Results are observations from your local tools and model. Review them before drawing conclusions.")
                        }
                        Spacer()
                        Pose(moment: "lab.done", width: 144)
                    }
                }
            }
            ForEach(Array(run.steps.enumerated()), id: \.offset) { number, step in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Eyebrow("Step \(number + 1)")
                        Text(step["Title"]?.string ?? "")
                        Spacer()
                        Pill(step["State"]?.string ?? "", color: gym.tone(step["State"]?.string ?? ""))
                    }
                    Muted("\(step["Tool"]?.string ?? "") · \(step["Arguments"]?.string ?? "")", small: true)
                    if let result = step["Result"], !result.isNull {
                        Text(result["Summary"]?.string ?? "")
                        DisclosureGroup("Result data") {
                            Text(String(pretty(result["Data"]?.string).prefix(20000))).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if let error = step["Error"]?.string, !error.isEmpty { Muted(error) }
                }
                .padding(10).background(RoundedRectangle(cornerRadius: 10).fill(gym.raised))
            }
            HStack { Spacer(); Button("Remove experiment", role: .destructive) { Lab.remove(run); open = nil; refresh() } }
        }
    }

    func refresh() {
        agents = Self.chatChoices(Connections.load())
        datasets = Datasets.load().datasets.sorted { $0.imported > $1.imported }
        runs = Lab.loadAll()
        if agent.isEmpty || !agents.contains(where: { $0.id == agent }) { agent = agents.first?.id ?? "" }
        if let current = open { open = runs.first { $0.id == current.id } }
    }

    func propose() {
        let prompt = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { notice = Notice(text: "Describe the experiment first.", tone: .warn); return }
        guard let chosen = agents.first(where: { $0.id == agent }) else { return }
        let data = datasets.first { $0.id == dataset }
        let cancel = Cancellation()
        busy = cancel
        model.status = "Planning with " + chosen.displayName
        runInBackground({ try Lab.propose(prompt, agent: chosen, dataset: data, cancelled: cancel) }, done: { run in
            busy = nil; model.status = ""
            refresh(); open = runs.first { $0.id == run.id } ?? run; approved = false
            notice = Notice(text: "Plan ready. Review each step's arguments before running it.", tone: .success)
        }, failed: { error in
            busy = nil; model.status = ""
            emptyMoment = "error"
            notice = Notice(text: describe(error), tone: .error)
        })
    }

    func execute(_ run: LabRun, _ step: JSON) {
        guard let id = step["Id"]?.string else { return }
        let cancel = Cancellation()
        busy = cancel
        let wasApproved = approved
        runInBackground({ try Lab.execute(run, stepId: id, approved: wasApproved, cancelled: cancel) { _ in Task { @MainActor in tick += 1 } } }, done: {
            busy = nil; approved = false; tick += 1
            refresh()
            if ["Failed", "SetupRequired"].contains(run.state) {
                let error = run.steps.first { $0["Id"]?.string == id }?["Error"]?.string ?? "The step did not complete."
                notice = Notice(text: error, tone: run.state == "Failed" ? .error : .warn)
            }
        }, failed: { error in
            busy = nil
            notice = Notice(text: describe(error), tone: .error)
        })
    }
}
