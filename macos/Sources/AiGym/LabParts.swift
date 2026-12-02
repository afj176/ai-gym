import AiGymCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A path or fingerprint with Copy and, for folders, Open folder (ValueRow in MainWindow.Design.cs).
struct ValueRow: View {
    @Environment(\.gym) var gym
    let label: String
    let value: String
    var folder = false

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Muted(label, small: true)
                Text(value).font(.system(size: 12.5, design: .monospaced)).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(value)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { copy() } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(.borderless).help("Copy " + label.lowercased()).accessibilityLabel("Copy " + label.lowercased())
            if folder {
                Button { openFolder() } label: { Image(systemName: "folder") }
                    .buttonStyle(.borderless).help("Open folder").accessibilityLabel("Open folder")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(gym.raised))
    }

    func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    /// Only ever opens an existing folder in Finder.
    func openFolder() {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: value, isDirectory: &directory), directory.boolValue else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: value, isDirectory: true))
    }
}

/// A figure with its caption and an optional detail line (StatTile on Windows).
struct StatTile: View {
    @Environment(\.gym) var gym
    let caption: String
    let tile: TrainingLab.Tile

    init(_ caption: String, _ tile: TrainingLab.Tile) { self.caption = caption; self.tile = tile }
    init(_ caption: String, value: String, detail: String = "") { self.caption = caption; self.tile = TrainingLab.Tile(value: value, detail: detail) }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Muted(caption, small: true)
            Text(tile.value).font(.system(size: 20, weight: .bold))
            if !tile.detail.isEmpty { Muted(tile.detail, small: true) }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(gym.raised))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(gym.border))
    }
}

/// Paints a ChartScene from AiGymCore: the same marks Windows draws and the SVG export writes.
struct ChartCanvas: View {
    let scene: ChartScene

    var body: some View {
        Canvas { context, _ in
            context.fill(Path(CGRect(x: 0, y: 0, width: scene.width, height: scene.height)), with: .color(Color(hex: scene.background)))
            for mark in scene.marks {
                let color = Color(hex: mark.color)
                switch mark.kind {
                case "Text":
                    context.draw(Text(mark.text).font(.system(size: mark.size)).foregroundColor(color), at: CGPoint(x: mark.x, y: mark.y), anchor: .topLeading)
                case "Rect":
                    context.fill(Path(CGRect(x: mark.x, y: mark.y, width: mark.w, height: mark.h)), with: .color(color))
                case "Dot":
                    context.fill(Path(ellipseIn: CGRect(x: mark.x, y: mark.y, width: mark.w, height: mark.h)), with: .color(color))
                case "Line":
                    context.stroke(path(mark, closed: false), with: .color(color), style: StrokeStyle(lineWidth: 2, dash: mark.dashed ? [6, 5] : []))
                default:
                    context.fill(path(mark, closed: true), with: .color(color.opacity(0.7)))
                }
            }
        }
        .frame(width: scene.width, height: scene.height)
    }

    func path(_ mark: ChartMark, closed: Bool) -> Path {
        var path = Path()
        let points = mark.polyline
        guard let first = points.first else { return path }
        path.move(to: CGPoint(x: first.0, y: first.1))
        for point in points.dropFirst() { path.addLine(to: CGPoint(x: point.0, y: point.1)) }
        if closed { path.closeSubpath() }
        return path
    }
}

/// ChartView: chart type, settings (mappings, appearance and visible series), PNG and SVG export and zoom, with a
/// tooltip for the point under the pointer. Compact charts keep the toolbar behind "Chart tools".
@MainActor
struct ChartPanel: View {
    @EnvironmentObject var theme: ThemeModel
    @Environment(\.colorScheme) var scheme
    @Environment(\.gym) var gym
    @Binding var state: ChartState
    let table: ChartTable?
    var height: CGFloat = 265
    @State private var tools = false
    @State private var settings = false
    @State private var hover: CGPoint?
    @State private var tip: String?
    @State private var note: String?
    @State private var size = CGSize(width: 600, height: 265)

    var palette: [String: String] {
        let palette = Brand.palette(theme.appearance.palette)
        return (scheme == .dark ? palette?.dark : palette?.light) ?? [:]
    }

    func scene(_ data: ChartDataset, export: Bool = false) -> ChartScene {
        let width = Double(max(280, size.width)) * state.scale, height = Double(max(100, size.height)) * state.scale
        let scene = export ? state.exportScene(data, width: width, height: height) : state.scene(data, width: width, height: height)
        return scene.themed(state.definition, dark: scheme == .dark, palette: palette)
    }

    var body: some View {
        let data = state.dataset(table)
        let shown = scene(data)
        VStack(alignment: .leading, spacing: 6) {
            if state.compact {
                HStack { Spacer(); Button("Chart tools") { tools.toggle() } }
            }
            if !state.compact || tools { toolbar(data) }
            ScrollView([.horizontal, .vertical]) {
                ChartCanvas(scene: shown)
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point):
                            hover = point
                            tip = shown.hit(point.x, point.y)?.tip
                        case .ended:
                            hover = nil
                            tip = nil
                        }
                    }
                    .overlay(alignment: .topLeading) {
                        if let tip, let hover {
                            Text(tip).font(.system(size: 12)).padding(.horizontal, 8).padding(.vertical, 4)
                                .background(RoundedRectangle(cornerRadius: 6).fill(gym.raised)).overlay(RoundedRectangle(cornerRadius: 6).stroke(gym.border))
                                .offset(x: hover.x + 14, y: hover.y + 14).allowsHitTesting(false)
                        }
                    }
                    .accessibilityLabel("Chart · " + (state.definition.title.isEmpty ? state.definition.kind : state.definition.title))
            }
            .frame(height: height)
            .background(GeometryReader { geo in
                Color.clear.onAppear { size = geo.size }.onChange(of: geo.size) { _, value in size = value }
            })
            Muted(note ?? state.captionText(data), small: true)
        }
    }

    func toolbar(_ data: ChartDataset) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                Picker("Chart type", selection: Binding(get: { state.definition.kind }, set: { state.setKind($0); note = nil })) {
                    ForEach(ChartModel.kinds, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden().frame(width: 130).accessibilityLabel("Chart type")
                Button("Chart settings") { settings.toggle() }
                    .popover(isPresented: $settings) { settingsView(data).padding(14).frame(width: 520) }
                Button("Export PNG") { export(data, svg: false) }
                Button("Export SVG") { export(data, svg: true) }
                Picker("Zoom", selection: $state.zoom) {
                    ForEach(Array(ChartState.zooms.enumerated()), id: \.offset) { Text($0.element.label).tag($0.offset) }
                }
                .labelsHidden().frame(width: 90).accessibilityLabel("Chart zoom")
            }
            .padding(4)
        }
    }

    func choice(_ title: String, _ items: [String], _ value: String, _ set: @escaping (inout ChartDefinition, String) -> Void) -> some View {
        Picker(title, selection: Binding(get: { value }, set: { picked in state.update { set(&$0, picked) }; note = nil })) {
            ForEach(items, id: \.self) { Text($0).tag($0) }
        }
    }

    @ViewBuilder
    func settingsView(_ data: ChartDataset) -> some View {
        let columns = table?.columns ?? []
        let d = state.definition
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                choice("X", Array(Set(columns + (d.x.isEmpty ? [] : [d.x]))).sorted(), d.x) { $0.x = $1 }
                choice("Split series", ["(none)"] + columns, d.split.isEmpty ? "(none)" : d.split) { $0.split = $1 == "(none)" ? "" : $1 }
                choice("Aggregate", ChartModel.aggregates, d.aggregate) { $0.aggregate = $1 }
                choice("X axis", ChartModel.axes, d.axis) { $0.axis = $1 }
                choice("Order", ChartModel.sorts, d.sort) { $0.sort = $1 }
                Text("Values:")
                HStack {
                    ForEach(columns, id: \.self) { name in
                        Toggle(name, isOn: Binding(get: { state.definition.values.contains(name) }, set: { on in
                            state.update { definition in
                                if on { if !definition.values.contains(name) { definition.values.append(name) } } else { definition.values.removeAll { $0 == name } }
                            }
                        }))
                    }
                }
                TextField("Title", text: Binding(get: { state.definition.title }, set: { value in state.update { $0.title = String(value.prefix(100)) } }))
                TextField("Unit", text: Binding(get: { state.definition.unit }, set: { value in state.update { $0.unit = String(value.prefix(24)) } }))
                choice("Colors", ChartModel.palettes, d.palette) { $0.palette = $1 }
                Toggle("Legend", isOn: Binding(get: { state.definition.legend }, set: { value in state.update { $0.legend = value } }))
                Text("Visible series").padding(.top, 6)
                HStack {
                    ForEach(data.series.map(\.name), id: \.self) { name in
                        Toggle(name, isOn: Binding(get: { !state.hidden.contains(name) }, set: { _ in state.toggle(name) }))
                    }
                }
            }
        }
        .frame(maxHeight: 360)
    }

    /// Exports what is shown (visible series), at least 1000 × 500 so reports keep their annotations.
    func export(_ data: ChartDataset, svg: Bool) {
        guard data.valid else { note = ChartState.exportInvalid; return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = svg ? "chart.svg" : "chart.png"
        panel.allowedContentTypes = [svg ? UTType.svg : UTType.png]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let exported = scene(data, export: true)
        do {
            if svg {
                try Data(exported.svg().utf8).write(to: url)
            } else {
                let renderer = ImageRenderer(content: ChartCanvas(scene: exported))
                renderer.scale = 1
                guard let image = renderer.cgImage, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                    throw LabError("The chart could not be drawn.")
                }
                try png.write(to: url)
            }
            note = ChartState.exported(url.lastPathComponent)
        } catch {
            note = ChartState.exportFailed(describe(error))
        }
    }
}
