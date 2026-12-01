import AiGymCore
import SwiftUI

/// Home: the next step in the practice loop, with counts of what is saved.
struct HomeView: View {
    @EnvironmentObject var model: AppModel
    @State private var datasets: [Dataset] = []
    @State private var runs: [TrainingRunItem] = []
    @State private var comparisons = 0

    var latest: TrainingRunItem? { runs.first }

    var headline: String {
        if let latest { return latest.state == "Interrupted" ? "Pick up where you left off" : "Open your latest run" }
        return datasets.isEmpty ? "Train your first adapter" : "Set up your first run"
    }

    var detail: String {
        if let latest { return "\(latest.base) · \(latest.state == "Interrupted" ? "Paused at checkpoint" : latest.state)" }
        return datasets.isEmpty ? "Start with JSONL conversations you want your local model to learn from." : "Use a reviewed bundle to train a local LoRA adapter."
    }

    var moment: String {
        guard let latest else { return datasets.isEmpty ? "home.welcome" : "home.set-up-run" }
        let state = ["Starting": "Training", "Resuming": "Training"][latest.state] ?? latest.state
        return ["Interrupted", "Completed", "Training", "Ready"].contains(state) ? "home.latest.\(state)" : "home.latest.other"
    }

    var body: some View {
        Page("Home", "Your datasets, local models and adapter experiments.") {
            Hero {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(headline).font(.system(size: 29, weight: .bold))
                        Muted(detail)
                        Button(latest != nil ? "Open run" : datasets.isEmpty ? "Open Datasets" : "Open Training lab") {
                            if let latest { model.openRun = latest.id; model.go(.training) } else { model.go(datasets.isEmpty ? .datasets : .training) }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Spacer()
                    Pose(moment: moment, width: 206)
                }
            }
            Card {
                Heading("Your workflow", size: 20)
                destination("Datasets", datasets.isEmpty ? "Review examples and export a training bundle." : "\(datasets.count) saved · \(datasets.reduce(0) { $0 + $1.examples.count }) conversations", "Review data", .datasets)
                destination("Training lab", runs.isEmpty ? "Choose a local base model and a reviewed bundle." : "\(runs.count) retained · \(runs.filter { $0.state == "Completed" }.count) completed", "Open training", .training)
                destination("Compare models", comparisons == 0 ? "Read both answers against the same held-out prompt." : "\(comparisons) saved comparisons", "Open comparison", .compare)
            }
            HStack {
                Button("Models & connections") { model.go(.models) }
                Spacer()
                Button("Agent lab") { model.go(.lab) }
            }
        }
        .task(id: model.revision) { refresh() }
    }

    func destination(_ name: String, _ line: String, _ link: String, _ route: Route) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) { Heading(name, size: 16); Muted(line) }
            Button(link) { model.go(route) }
        }
    }

    func refresh() {
        runInBackground({ (Datasets.load().datasets, Training.listRuns(), Compare.list().count) }, done: { result in
            (datasets, runs, comparisons) = result
        }, failed: { _ in })
    }
}

/// Appearance: follow the system or pick Light/Dark, one of five palettes, and reduced motion.
struct AppearanceView: View {
    @EnvironmentObject var theme: ThemeModel
    @Environment(\.gym) var gym

    var body: some View {
        Page("Appearance", "Choose a palette and how AI Gym follows macOS.") {
            ZStack(alignment: .topTrailing) {
                Card {
                    Heading("Color mode", size: 19)
                    Picker("Color mode", selection: Binding(get: { theme.appearance.theme }, set: { value in theme.update { $0.theme = value } })) {
                        Label("Auto", systemImage: "desktopcomputer").tag("Default")
                        Label("Light", systemImage: "sun.max").tag("Light")
                        Label("Dark", systemImage: "moon").tag("Dark")
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 320)
                }
                .padding(.top, 60)
                Pose(moment: "appearance.header", width: 120).padding(.trailing, 20)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 10)], spacing: 10) {
                ForEach(Brand.palettes) { palette in
                    Button { theme.update { $0.palette = palette.name } } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(palette.name).font(.system(size: 17, weight: .bold))
                            Muted(palette.description)
                            HStack { swatch("Light", palette.light); swatch("Dark", palette.dark) }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 12).fill(theme.appearance.palette == palette.name ? gym.tint : gym.panel))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(theme.appearance.palette == palette.name ? gym.accent : gym.border, lineWidth: theme.appearance.palette == palette.name ? 2 : 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            Card {
                Toggle(isOn: Binding(get: { theme.appearance.reducedMotion }, set: { value in theme.update { $0.reducedMotion = value } })) {
                    VStack(alignment: .leading) { Text("Reduce app motion"); Muted("Turn off animated transitions in AI Gym.", small: true) }
                }
                .toggleStyle(.switch)
            }
        }
    }

    func swatch(_ label: String, _ colors: [String: String]) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 2).fill(Color(hex: colors["accent"] ?? "#000000")).frame(width: 4, height: 14)
            Text(label).font(.system(size: 12)).foregroundStyle(Color(hex: colors["ink"] ?? "#000000"))
        }
        .padding(.horizontal, 10).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(hex: colors["canvas"] ?? "#FFFFFF")))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(hex: colors["border"] ?? "#CCCCCC")))
    }
}
