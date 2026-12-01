import AiGymCore
import AppKit
import SwiftUI

enum Route: String, CaseIterable, Identifiable {
    case home = "Home", datasets = "Datasets", training = "Training lab", compare = "Compare models", lab = "Agent lab", models = "Models & connections", appearance = "Appearance"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .home: return "house"
        case .datasets: return "doc.text"
        case .training: return "list.bullet"
        case .compare: return "rectangle.split.2x1"
        case .lab: return "gearshape.2"
        case .models: return "server.rack"
        case .appearance: return "paintpalette"
        }
    }
}

/// Long-lived work owned by the window: model servers, the one active training run and navigation.
@MainActor
final class AppModel: ObservableObject {
    @Published var route: Route? = .home
    @Published var status = ""
    @Published var openRun: String?
    @Published var compareCandidate: String?
    @Published var revision = 0
    let serving = Serving()
    let training = TrainingOperation()

    func go(_ route: Route) { self.route = route }
    func changed() { revision += 1 }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            model?.serving.stopAll()
            if model?.training.isRunning == true { model?.training.stop() }
        }
    }
}

@main
struct AiGymApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel()
    @StateObject private var theme = ThemeModel()

    var body: some Scene {
        WindowGroup("AI Gym") {
            Themed { MainView() }
                .environmentObject(model)
                .environmentObject(theme)
                .preferredColorScheme(theme.scheme)
                .frame(minWidth: 980, minHeight: 640)
                .onAppear { delegate.model = model }
        }
        .defaultSize(width: 1320, height: 860)
        .commands { SidebarCommands() }
    }
}

struct MainView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var theme: ThemeModel
    @Environment(\.gym) var gym

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 8) {
                List(selection: $model.route) {
                    ForEach(Route.allCases.filter { $0 != .appearance }) { route in
                        Label(route.rawValue, systemImage: route.symbol).tag(route)
                    }
                }
                .listStyle(.sidebar)
                Picker("Color mode", selection: Binding(get: { theme.appearance.theme }, set: { value in theme.update { $0.theme = value } })) {
                    Image(systemName: "desktopcomputer").help("Follow the system").tag("Default")
                    Image(systemName: "sun.max").help("Light").tag("Light")
                    Image(systemName: "moon").help("Dark").tag("Dark")
                }
                .pickerStyle(.segmented).labelsHidden().padding(.horizontal, 12)
                Button { model.route = .appearance } label: { Label("Appearance", systemImage: "paintpalette").frame(maxWidth: .infinity, alignment: .leading) }
                    .buttonStyle(.borderless).padding(.horizontal, 14).padding(.bottom, 10)
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 232)
        } detail: {
            VStack(spacing: 0) {
                Group {
                    switch model.route ?? .home {
                    case .home: HomeView()
                    case .datasets: DatasetsView()
                    case .training: TrainingView()
                    case .compare: CompareView()
                    case .lab: LabView()
                    case .models: ModelsView()
                    case .appearance: AppearanceView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                HStack(spacing: 8) {
                    Circle().fill(gym.accent).frame(width: 6, height: 6)
                    Text(model.status.isEmpty ? "Ready · local AI workspace" : model.status).lineLimit(1)
                    Spacer()
                    Text("AI Gym \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.8.8")")
                }
                .font(.system(size: 12)).foregroundStyle(gym.muted)
                .padding(.horizontal, 14).padding(.vertical, 5)
                .background(gym.chrome)
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                HStack(spacing: 8) {
                    if let icon = PoseCache.image(Brand.iconURL) { Image(nsImage: icon).resizable().frame(width: 22, height: 22) }
                    Text("AI Gym").font(.headline)
                }
            }
        }
        .navigationTitle("")
    }
}
