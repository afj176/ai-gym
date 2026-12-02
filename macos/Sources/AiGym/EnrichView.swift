import AiGymCore
import SwiftUI

/// Enrich with AI: a local chat model rewrites the opening user message of training conversations. EnrichSession (AiGymCore)
/// holds every rule and text; this view only draws it and runs its model calls off the main thread. The result is saved as a
/// new dataset. Shown in place of the dataset detail on the Datasets page, as Windows does (MainWindow.GymEnrich.cs).
struct EnrichView: View {
    @EnvironmentObject var model: AppModel // Shell: one lab operation at a time
    @Environment(\.gym) var gym
    @Binding var session: EnrichSession
    @Binding var notice: Notice?
    let saved: (Dataset) -> Void
    let closed: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Eyebrow("Enrich with AI")
                Heading(session.dataset?.name ?? "", size: 22)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            settingsCard
            HStack(spacing: 10) {
                Button("Try \(Enrich.trialSize) first") { if !refused() { run(session.trial()) } }.buttonStyle(.borderedProminent).disabled(!session.canTrial)
                Button("Run the rest") { if !refused() { run(session.rest()) } }.disabled(!session.canRunRest)
                Button("Stop") { session.stop() }.disabled(!session.running)
                if !session.items.isEmpty && !session.running { Button("Start over") { session.startOver() } }
                if session.running { ProgressView(value: session.progress).frame(width: 220) }
                Muted(session.status, small: true)
            }
            if !session.items.isEmpty { reviewCard }
            saveCard
        }
    }

    var settingsCard: some View {
        Card {
            Eyebrow("Step 1")
            Heading("More ways to ask")
            Muted("The model rewrites the first user message of training conversations in new words. Replies stay exactly as they are.")
            VStack(alignment: .leading, spacing: 4) {
                Picker("Writer model", selection: $session.model) {
                    if session.models.isEmpty { Text("No chat connections").tag("") }
                    ForEach(session.models) { Text("\($0.displayName) · \($0.model)").tag($0.id) }
                }
                .frame(maxWidth: 520)
                Muted(session.modelNote, small: true)
            }
            Text("Instructions for the rewrites").font(.system(size: 13, weight: .semibold))
            TextEditor(text: $session.instructions).font(.body).frame(minHeight: 96, maxHeight: 200).padding(4)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(gym.border))
            HStack(spacing: 18) {
                Stepper("Rewrites for each conversation: \(session.perConversation)", value: $session.perConversation, in: 1...Enrich.maxPerConversation)
                Stepper("Conversations to rewrite: \(AddDatasetSession.n(session.conversations))", value: $session.conversations, in: 1...max(1, session.training), step: 50)
            }
            Toggle("Let the model score each rewrite, and keep only 4 or 5 out of 5", isOn: $session.grade)
            Muted(session.plan, small: true)
            Text(EnrichSession.heldOutNote).font(.system(size: 12.5)).frame(maxWidth: .infinity, alignment: .leading)
                .padding(12).background(RoundedRectangle(cornerRadius: 10).fill(gym.tint))
        }
        .disabled(session.settingsLocked)
    }

    func clip(_ text: String) -> String { text.count > 600 ? String(text.prefix(600)) + "…" : text }

    var reviewCard: some View {
        Card(spacing: 12) {
            Eyebrow("Step 2")
            Heading("Review what the model wrote", size: 20)
            HStack(spacing: 12) {
                Picker("Filter rewrites", selection: $session.filter) {
                    ForEach(Array(EnrichSession.filters.enumerated()), id: \.offset) { Text($0.element).tag($0.offset) }
                }
                .labelsHidden().frame(width: 160)
                Text(session.summary).font(.system(size: 14, weight: .semibold))
                Spacer()
            }
            ForEach(session.shown.map { $0.index }, id: \.self) { index in
                let item = session.items[index]
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Eyebrow("Original")
                        Text(clip(item.original)).font(.system(size: 13)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Eyebrow("Rewrite")
                        Text(clip(item.rewrite)).font(.system(size: 13)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Pill(item.status + (item.score.map { " · \($0) of 5" } ?? ""), color: item.status == "Kept" ? gym.accent : gym.warning)
                        if !item.reason.isEmpty { Muted(item.reason, small: true) }
                        Toggle("Keep", isOn: Binding(get: { session.items[index].keep }, set: { session.setKeep(index, $0) }))
                            .disabled(session.running)
                    }
                    .frame(width: 200, alignment: .leading)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(item.keep ? gym.raised : gym.panel))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(gym.border))
            }
            if !session.listNote.isEmpty { Muted(session.listNote, small: true) }
        }
    }

    var saveCard: some View {
        Card {
            TextField("Name of the new dataset", text: $session.name)
            HStack(spacing: 10) {
                Button("Save as a new dataset") { save() }.buttonStyle(.borderedProminent).disabled(!session.canSave)
                Button("Cancel") { session.stop(); closed() }
                Muted(session.saveReason, small: true)
            }
            Muted(EnrichSession.saveNote, small: true)
        }
    }

    /// Runs a trial or the rest off the main thread, one conversation at a time; Stop keeps what was written.
    /// Shell: Windows refuses a model run while another lab operation owns the window.
    func refused() -> Bool {
        guard model.operationActive else { return false }
        notice = Notice(text: Shell.busyMessage, tone: .warn)
        return true
    }

    func run(_ job: EnrichSession.Job?) {
        guard let job else { return }
        _ = model.adoptOperation(job.cancellation) // Shell: Esc and closing stop the run
        let binding = $session, app = model
        runInBackground({ job.perform(progress: { done, _ in Task { @MainActor in binding.wrappedValue.progressed(job, done) } }) },
                        done: { batch in app.endOperation(job.cancellation); if let error = session.finish(job, batch) { notice = Notice(text: error, tone: .error) } },
                        failed: { _ in app.endOperation(job.cancellation) })
    }

    func save() {
        guard let job = session.startSave() else { return }
        runInBackground({ job.perform() }, done: { result in if let data = session.finish(job, result) { saved(data) } }, failed: { _ in })
    }
}
