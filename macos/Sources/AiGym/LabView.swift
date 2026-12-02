import AiGymCore
import SwiftUI

/// Agent lab: plan with a local chat model, then review and approve every step before it runs.
/// Autopilot's hub.* steps show on the Datasets screens as they complete; after a search or review, the planning model fills in
/// the remaining steps from the real result (Lab.refine). The open experiment and the running step live in AppModel, so they
/// survive going to Datasets and back.
struct LabView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.gym) var gym
    @State private var agents: [Connection] = []
    @State private var datasets: [Dataset] = []
    @State private var runs: [LabRun] = []
    @State private var agent = ""
    @State private var dataset = ""
    @State private var objective = ""
    @State private var approved = false
    @State private var emptyMoment = "lab.empty"

    /// AiModelChoices.For(Chat).
    static func chatChoices(_ items: [Connection]) -> [Connection] { Connections.chatChoices(items) }

    var busy: Cancellation? { model.labBusy }

    var body: some View {
        Page("Agent lab", "A local model plans; you approve every step.") {
            NoticeBar(notice: $model.labNotice)
            Card {
                Heading("Plan an experiment", size: 20)
                Muted("The model can only choose from \(Lab.tools.count) fixed tools, including Autopilot's Hugging Face search, review and import. Nothing runs until you review that step's exact arguments.")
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
                    Button { if busy == nil { model.labOpen = run; approved = false } } label: {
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
            if let run = model.labOpen { detail(run).id(model.labTick) } else {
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

    static func effect(_ tool: LabTool?) -> String {
        switch tool?.effect {
        case "ModelRequest": return "Sends a request to the bound local model. "
        case "Network": return "Reads from Hugging Face; nothing is downloaded or saved. "
        case "SavesFiles": return "Downloads one split from Hugging Face and saves a new dataset. It is never approved for export by this step. "
        default: return "Reads local data only. "
        }
    }

    /// The last progress event of the running step, such as rows read of rows expected.
    func progressLine(_ run: LabRun) -> String? {
        guard busy != nil, let last = run.events.last, last["Kind"]?.string == "Progress" else { return nil }
        let message = last["Message"]?.string ?? ""
        if let done = last["Completed"]?.int, let total = last["Total"]?.int, total > 0 { return "\(message) · \(AddDatasetSession.n(done)) of \(AddDatasetSession.n(total))" }
        return message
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
                            Muted(Self.effect(tool) + (tool?.description ?? ""), small: true)
                            Text(pretty(next["Arguments"]?.string)).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                            Toggle("I reviewed the next step's exact arguments and want to run it.", isOn: $approved)
                            HStack(spacing: 10) {
                                Button("Run reviewed step") { execute(run, next) }.buttonStyle(.borderedProminent).disabled(!approved || busy != nil)
                                if busy != nil { Button("Cancel") { busy?.cancel() } }
                            }
                            if let line = progressLine(run) { Muted(line, small: true) }
                        }
                        Spacer()
                        Pose(moment: "lab.review-step", width: 117)
                    }
                }
            } else {
                Hero {
                    HStack {
                        VStack(alignment: .leading, spacing: 6) {
                            Heading("Every step completed", size: 20)
                            Muted("Results are observations from your local tools and model. Review them before drawing conclusions.")
                            if run.steps.contains(where: { $0["Result"]?["RequiresReview"]?.bool == true }) {
                                Muted("Autopilot saved a dataset. It is not approved for export: review its examples in Datasets and approve it there yourself.")
                                Button("Open Datasets") { model.go(.datasets) }
                            }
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
                        if let qualification = result["Qualification"]?.string, !qualification.isEmpty { Muted(qualification, small: true) }
                        DisclosureGroup("Result data") {
                            Text(String(pretty(result["Data"]?.string).prefix(20000))).font(.system(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if let error = step["Error"]?.string, !error.isEmpty { Muted(error) }
                }
                .padding(10).background(RoundedRectangle(cornerRadius: 10).fill(gym.raised))
            }
            HStack { Spacer(); Button("Remove experiment", role: .destructive) { Lab.remove(run); model.labOpen = nil; refresh() }.disabled(busy != nil) }
        }
    }

    func refresh() {
        agents = Self.chatChoices(Connections.load())
        if let unreadable = Connections.readError() { model.labNotice = Notice(text: unreadable, tone: .error) } // Shell: profile safety
        runInBackground({ Datasets.load().datasets.sorted { $0.imported > $1.imported } }, done: { datasets = $0 }, failed: { _ in })
        // While a step runs, the open experiment is the one in memory: on disk it reads as Running, which loading treats as interrupted.
        let live = busy != nil ? model.labOpen : nil
        runs = Lab.loadAll().map { run in live.flatMap { $0.id == run.id ? $0 : nil } ?? run }
        if agent.isEmpty || !agents.contains(where: { $0.id == agent }) { agent = agents.first?.id ?? "" }
        if let current = model.labOpen, live == nil { model.labOpen = runs.first { $0.id == current.id } }
    }

    func propose() {
        let prompt = objective.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { model.labNotice = Notice(text: "Describe the experiment first.", tone: .warn); return }
        guard let chosen = agents.first(where: { $0.id == agent }) else { return }
        let data = datasets.first { $0.id == dataset }
        guard !model.operationActive else { model.labNotice = Notice(text: Shell.busyMessage, tone: .warn); return } // Shell: one lab operation
        let cancel = Cancellation()
        let app = model
        app.labBusy = cancel
        app.status = "Planning with " + chosen.displayName
        runInBackground({ try Lab.propose(prompt, agent: chosen, dataset: data, cancelled: cancel) }, done: { run in
            app.labBusy = nil; app.status = ""
            refresh(); app.labOpen = runs.first { $0.id == run.id } ?? run; approved = false
            app.labNotice = Notice(text: "Plan ready. Review each step's arguments before running it.", tone: .success)
        }, failed: { error in
            app.labBusy = nil; app.status = ""
            emptyMoment = "error"
            app.labNotice = Notice(text: describe(error), tone: .error)
        })
    }

    /// Runs the reviewed step, then, after a Hugging Face search or review, lets the planning model fill in the remaining steps
    /// from its result. Both happen off the main thread and report to AppModel, so leaving this page does not lose them.
    func execute(_ run: LabRun, _ step: JSON) {
        guard let id = step["Id"]?.string, approved else { return }
        guard !model.operationActive else { model.labNotice = Notice(text: Shell.busyMessage, tone: .warn); return } // Shell: one lab operation
        let cancel = Cancellation()
        let app = model
        app.labBusy = cancel
        approved = false
        let number = (run.steps.firstIndex { $0["Id"]?.string == id } ?? 0) + 1
        let feeds = Lab.feedsLaterSteps.contains(step["Tool"]?.string ?? "")
        runInBackground({ () -> Bool? in
            try Lab.execute(run, stepId: id, approved: true, cancelled: cancel) { _ in Task { @MainActor in app.labTick += 1 } }
            return try Lab.refine(run, after: id, cancelled: cancel)
        }, done: { refined in
            app.labBusy = nil
            app.labTick += 1
            refresh()
            let done = run.steps.first { $0["Id"]?.string == id }
            switch done?["State"]?.string {
            case "Completed":
                let text = refined == true ? "Step \(number) completed. The model filled in the remaining steps from its result; review the next one below."
                    : refined == false || (feeds && run.nextStep != nil) ? "Step \(number) completed, but the model could not fill in the next steps from its result. Check their arguments before approving."
                    : "Step \(number) completed. Review its result below."
                app.labNotice = Notice(text: text, tone: .success)
            case "Cancelled": app.labNotice = Notice(text: "Step \(number) was cancelled. Completed steps are kept; approve it again to retry.", tone: .info)
            case "SetupRequired": app.labNotice = Notice(text: "Step \(number) needs setup: \(done?["Error"]?.string ?? "")", tone: .warn)
            default: app.labNotice = Notice(text: "Step \(number) failed: \(done?["Error"]?.string ?? "The step did not complete.")", tone: .error)
            }
        }, failed: { error in
            app.labBusy = nil
            app.labTick += 1
            refresh()
            app.labNotice = Notice(text: describe(error), tone: .error)
        })
    }
}
