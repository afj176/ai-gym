import AiGymCore
import SwiftUI

/// Model locations (the Windows locations panel): download storage, managed model folders, folders included in
/// Library, common folders and their availability, the last scan and Scan details. Wording comes from ModelLibrary.
struct ModelLocationsView: View {
    @Binding var settings: JSON
    @Binding var notice: Notice?
    let scanning: Bool
    let lastScan: Date?
    let scanDetails: String
    let scan: ((() -> Void)?) -> Void
    let close: () -> Void
    @State private var selected: String?
    @State private var tick = 0

    init(settings: Binding<JSON>, notice: Binding<Notice?>, scanning: Bool, lastScan: Date?, scanDetails: String,
         scan: @escaping ((() -> Void)?) -> Void, close: @escaping () -> Void) {
        _settings = settings; _notice = notice
        self.scanning = scanning; self.lastScan = lastScan; self.scanDetails = scanDetails; self.scan = scan; self.close = close
    }

    var body: some View {
        let _ = tick
        let custom = Models.customLocations(settings)
        let ready = ModelDownloads.readyFolders()
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Model locations").font(.system(size: 23, weight: .bold))
                Spacer()
                Button("Close") { close() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Download storage").font(.system(size: 20, weight: .semibold))
                    let folder = (try? DownloadSettings.folder()) ?? DownloadSettings.defaultFolder
                    LabeledContent("Default download folder") { Text(folder).textSelection(.enabled) }
                    Muted(DownloadSettings.space(folder), small: true)
                    Button("Change download folder") {
                        guard let url = chooseFolder("Choose where downloaded models are stored") else { return }
                        do { try DownloadSettings.setFolder(url.path); tick += 1 } catch { notice = Notice(text: describe(error), tone: .error) }
                    }
                    Muted("Applies to future downloads. Existing models and captured download destinations stay where they are.", small: true)
                    DisclosureGroup("Managed model folders") {
                        Text(ModelLibrary.managedFolders(ready.map { ($0.repository, $0.folder) })).font(.system(size: 12)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Divider()
                    Text("Folders included in Library").font(.system(size: 20, weight: .semibold))
                    Muted("Existing folders are indexed in place. Adding a folder does not copy its models.", small: true)
                    HStack {
                        Button("Add model folder") { addLocation() }.buttonStyle(.borderedProminent)
                        Button("Stop scanning this folder") { removeLocation() }.disabled(selected == nil)
                    }
                    ForEach(custom, id: \.path) { location in
                        let row = ModelLibrary.customRow(location)
                        Button { selected = location.path } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.title).font(.system(size: 14))
                                Text(row.path).font(.system(size: 12))
                                Muted(row.state, small: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                            .background(RoundedRectangle(cornerRadius: 8).fill(selected == location.path ? Color.accentColor.opacity(0.18) : Color.clear))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(location.name), \(location.path), \(row.state)")
                    }
                    Toggle("Include common model folders", isOn: Binding(get: { settings["IncludeCommon"]?.bool ?? true }, set: { value in
                        save(settings.setting("IncludeCommon", .bool(value)))
                    }))
                    DisclosureGroup("Common folders · availability") {
                        Text(ModelLibrary.commonAvailability(Models.commonLocations())).font(.system(size: 12)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Muted(ModelLibrary.locationSummary(verified: ready.count, lastScan: lastScan), small: true)
                    Button("Scan library") { scan(nil) }.disabled(scanning)
                    if scanning { ProgressView().progressViewStyle(.linear) }
                    DisclosureGroup("Scan details") {
                        Text(scanDetails).font(.system(size: 12)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(16)
            }
        }
        .frame(width: 560, height: 640)
    }

    func save(_ next: JSON) {
        do { try Models.saveLibrarySettings(next); settings = next }
        catch { notice = Notice(text: describe(error), tone: .error) }
    }

    func addLocation() {
        guard let url = chooseFolder("Add a model folder") else { return }
        do {
            let next = try ModelLibrary.addingLocation(settings, path: url.path)
            try Models.saveLibrarySettings(next)
            settings = next
            scan(nil)
        } catch { notice = Notice(text: describe(error), tone: .error) }
    }

    func removeLocation() {
        guard let path = selected else { return }
        let next = settings.setting("Locations", .array((settings["Locations"]?.array ?? []).filter { $0["Path"]?.string != path }))
        do {
            try Models.saveLibrarySettings(next)
            settings = next
            selected = nil
            scan { notice = Notice(text: ModelLibrary.folderExcluded, tone: .info) }
        } catch { notice = Notice(text: describe(error), tone: .error) }
    }
}
