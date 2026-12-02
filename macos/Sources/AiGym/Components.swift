import AiGymCore
import AppKit
import SwiftUI

/// Scope at a 3:2 ratio for a named moment from shared/brand/scope.json.
struct Pose: View {
    let moment: String
    var width: CGFloat
    var body: some View {
        Group {
            if let image = PoseCache.image(Brand.momentURL(moment)) {
                Image(nsImage: image).resizable().interpolation(.high).aspectRatio(3 / 2, contentMode: .fit)
            } else {
                Color.clear
            }
        }
        .frame(width: width, height: width * 2 / 3)
        .accessibilityHidden(true)
    }
}

enum PoseCache {
    @MainActor static var cache: [URL: NSImage] = [:]
    @MainActor static func image(_ url: URL) -> NSImage? {
        if let hit = cache[url] { return hit }
        let image = NSImage(contentsOf: url)
        cache[url] = image
        return image
    }
}

struct Heading: View {
    let text: String
    var size: CGFloat = 18
    init(_ text: String, size: CGFloat = 18) { self.text = text; self.size = size }
    var body: some View { Text(text).font(.system(size: size, weight: .bold)).frame(maxWidth: .infinity, alignment: .leading) }
}

struct Muted: View {
    @Environment(\.gym) var gym
    let text: String
    var small = false
    init(_ text: String, small: Bool = false) { self.text = text; self.small = small }
    var body: some View {
        Text(text).font(.system(size: small ? 12 : 13.5)).foregroundStyle(gym.muted).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
    }
}

struct Eyebrow: View {
    @Environment(\.gym) var gym
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text.uppercased()).font(.system(size: 11, weight: .bold)).kerning(1).foregroundStyle(gym.muted) }
}

struct Card<Content: View>: View {
    @Environment(\.gym) var gym
    var spacing: CGFloat = 10
    let content: Content
    init(spacing: CGFloat = 10, @ViewBuilder content: () -> Content) { self.spacing = spacing; self.content = content() }
    var body: some View {
        VStack(alignment: .leading, spacing: spacing) { content }
            .padding(.horizontal, 18).padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(gym.panel))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(gym.border))
    }
}

struct Hero<Content: View>: View {
    @Environment(\.gym) var gym
    let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View {
        content.padding(20).frame(maxWidth: .infinity, alignment: .leading).background(RoundedRectangle(cornerRadius: 12).fill(gym.tint))
    }
}

struct Tile: View {
    @Environment(\.gym) var gym
    let caption: String
    let value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.system(size: 20, weight: .bold))
            Muted(caption, small: true)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(gym.raised))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(gym.border))
    }
}

struct Pill: View {
    @Environment(\.gym) var gym
    let text: String
    var color: Color?
    init(_ text: String, color: Color? = nil) { self.text = text; self.color = color }
    var body: some View {
        Text(text).font(.system(size: 12, weight: .semibold)).padding(.horizontal, 10).padding(.vertical, 2)
            .foregroundStyle(color ?? gym.muted).background(Capsule().fill(gym.raised))
    }
}

struct EmptyState<Actions: View>: View {
    let moment: String
    let title: String
    let detail: String
    let actions: Actions
    init(moment: String, title: String, detail: String, @ViewBuilder actions: () -> Actions) {
        self.moment = moment; self.title = title; self.detail = detail; self.actions = actions()
    }
    var body: some View {
        VStack(spacing: 10) {
            Pose(moment: moment, width: 198)
            Text(title).font(.system(size: 20, weight: .bold)).multilineTextAlignment(.center)
            Text(detail).font(.system(size: 13.5)).multilineTextAlignment(.center).frame(maxWidth: 520).opacity(0.8)
            HStack { actions }
        }
        .padding(.vertical, 20).frame(maxWidth: .infinity)
    }
}

extension EmptyState where Actions == EmptyView {
    init(moment: String, title: String, detail: String) { self.init(moment: moment, title: title, detail: detail) { EmptyView() } }
}

struct Notice: Equatable {
    enum Tone { case info, success, warn, error }
    var text: String
    var tone: Tone
}

struct NoticeBar: View {
    @Environment(\.gym) var gym
    @Binding var notice: Notice?
    var body: some View {
        if let notice {
            HStack(alignment: .top) {
                Text(notice.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                Button { self.notice = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 10).fill(gym.raised))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(color(notice.tone)))
        }
    }
    func color(_ tone: Notice.Tone) -> Color {
        switch tone { case .info: return gym.border; case .success: return gym.success; case .warn: return gym.warning; case .error: return gym.danger }
    }
}

/// A page: large title, subtitle and optional actions, scrolling content clamped to a readable width.
struct Page<Content: View, Actions: View>: View {
    @Environment(\.gym) var gym
    let title: String
    let subtitle: String
    let actions: Actions
    let content: Content
    init(_ title: String, _ subtitle: String, @ViewBuilder actions: () -> Actions, @ViewBuilder content: () -> Content) {
        self.title = title; self.subtitle = subtitle; self.actions = actions(); self.content = content()
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.system(size: 30, weight: .bold))
                        Muted(subtitle)
                    }
                    Spacer()
                    actions
                }
                content
            }
            .padding(.horizontal, 28).padding(.vertical, 24)
            .frame(maxWidth: 1180, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(gym.canvas)
    }
}

extension Page where Actions == EmptyView {
    init(_ title: String, _ subtitle: String, @ViewBuilder content: () -> Content) { self.init(title, subtitle, actions: { EmptyView() }, content: content) }
}

/// Runs work off the main thread and delivers the result back on it.
func runInBackground<T>(_ work: @escaping @Sendable () throws -> T, done: @escaping @MainActor (T) -> Void, failed: @escaping @MainActor (Error) -> Void) {
    Task.detached {
        do {
            let value = try work()
            await MainActor.run { done(value) }
        } catch {
            await MainActor.run { failed(error) }
        }
    }
}

func describe(_ error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? "\(error)" }

func chooseFolder(_ title: String) -> URL? {
    let panel = NSOpenPanel()
    panel.title = title
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    return panel.runModal() == .OK ? panel.url : nil
}

func chooseFile(_ title: String, extensions: [String]) -> URL? {
    let panel = NSOpenPanel()
    panel.title = title
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    // No extensions: any file, such as a llama-server or python executable.
    if !extensions.isEmpty { panel.allowedFileTypes = extensions }
    return panel.runModal() == .OK ? panel.url : nil
}

func chooseFiles(_ title: String, extensions: [String]) -> [URL] {
    let panel = NSOpenPanel()
    panel.title = title
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = true
    panel.allowedFileTypes = extensions
    return panel.runModal() == .OK ? panel.urls : []
}

/// Ctrl+Tab and Ctrl+Shift+Tab move through a page's segmented views, wrapping, as Windows' ViewSwitcher does.
struct ViewCycling<Value: Hashable>: ViewModifier {
    @Binding var selection: Value
    let values: [Value]

    func body(content: Content) -> some View {
        content.background(
            ZStack {
                Button("Next view") { step(reverse: false) }.keyboardShortcut(.tab, modifiers: .control)
                Button("Previous view") { step(reverse: true) }.keyboardShortcut(.tab, modifiers: [.control, .shift])
            }
            .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        )
    }

    func step(reverse: Bool) {
        guard let index = values.firstIndex(of: selection), let next = Shell.cycle(index, count: values.count, reverse: reverse) else { return }
        selection = values[next]
    }
}

extension View {
    /// Lets Ctrl+Tab and Ctrl+Shift+Tab switch `selection` through `values` (the page's segmented views).
    func cyclesViews<Value: Hashable>(_ selection: Binding<Value>, through values: [Value]) -> some View {
        modifier(ViewCycling(selection: selection, values: values))
    }
}
