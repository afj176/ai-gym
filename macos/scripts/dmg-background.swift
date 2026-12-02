// Draws the AI Gym disk image background: Scope's installer welcome pose, an arrow from the app to Applications and
// the instruction, on the Studio palette. Run by build-dmg.sh on a Mac:
//   swift dmg-background.swift <shared/brand folder> <background.png> <background@2x.png>
// The icon positions here must match the ones build-dmg.sh gives Finder (window 640 × 420 points).
import AppKit
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 4 else {
    FileHandle.standardError.write(Data("usage: dmg-background.swift <brand folder> <out.png> <out@2x.png>\n".utf8))
    exit(2)
}
let brand = URL(fileURLWithPath: arguments[1])
let size = NSSize(width: 640, height: 420)
let appIcon = NSPoint(x: 160, y: 250), applications = NSPoint(x: 480, y: 250) // Finder coordinates: top left origin

func color(_ hex: String) -> NSColor {
    let value = UInt64(hex.dropFirst(), radix: 16) ?? 0
    return NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255, blue: CGFloat(value & 0xFF) / 255, alpha: 1)
}

/// The Studio palette's light colours, and the pose shown for the "installer.welcome" moment (shared/brand/scope.json).
func palette() -> [String: String] {
    guard let data = try? Data(contentsOf: brand.appendingPathComponent("palettes.json")),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let palettes = json["palettes"] as? [[String: Any]],
          let studio = palettes.first(where: { $0["name"] as? String == "Studio" }) ?? palettes.first,
          let light = studio["light"] as? [String: String] else { return [:] }
    return light
}

func pose(_ moment: String) -> NSImage? {
    guard let data = try? Data(contentsOf: brand.appendingPathComponent("scope.json")),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let poses = json["poses"] as? [[String: Any]],
          let file = poses.first(where: { ($0["moments"] as? [String])?.contains(moment) == true })?["file"] as? String else { return nil }
    return NSImage(contentsOf: brand.appendingPathComponent("scope/\(file).png"))
}

let colors = palette()
let canvas = color(colors["canvas"] ?? "#F3F4F7"), ink = color(colors["ink"] ?? "#191E2B")
let muted = color(colors["muted"] ?? "#505A6F"), accent = color(colors["accent"] ?? "#354ED2")
let scope = pose("installer.welcome")

func render(scale: CGFloat, to url: URL) throws {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { throw CocoaError(.fileWriteUnknown) }
    rep.size = size // points, so the @2x file is marked as 144 dpi
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high

    canvas.setFill()
    NSRect(origin: .zero, size: size).fill()

    // Scope at 3:2, centred above the icons.
    if let scope {
        let width: CGFloat = 210, height = width * 2 / 3
        scope.draw(in: NSRect(x: (size.width - width) / 2, y: size.height - 14 - height, width: width, height: height),
                   from: .zero, operation: .sourceOver, fraction: 1)
    }

    // An arrow from the app to Applications, between the two icons (AppKit draws from the bottom left).
    let y = size.height - appIcon.y
    let arrow = NSBezierPath()
    arrow.lineWidth = 4
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.move(to: NSPoint(x: appIcon.x + 80, y: y))
    arrow.line(to: NSPoint(x: applications.x - 80, y: y))
    arrow.move(to: NSPoint(x: applications.x - 96, y: y + 14))
    arrow.line(to: NSPoint(x: applications.x - 80, y: y))
    arrow.line(to: NSPoint(x: applications.x - 96, y: y - 14))
    accent.setStroke()
    arrow.stroke()

    let centered = NSMutableParagraphStyle()
    centered.alignment = .center
    let title: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 17, weight: .semibold), .foregroundColor: ink, .paragraphStyle: centered]
    let detail: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12.5), .foregroundColor: muted, .paragraphStyle: centered]
    NSAttributedString(string: "Drag AI Gym to Applications", attributes: title).draw(in: NSRect(x: 0, y: 52, width: size.width, height: 24))
    NSAttributedString(string: "Then open it from Applications or Launchpad.", attributes: detail).draw(in: NSRect(x: 0, y: 32, width: size.width, height: 18))

    NSGraphicsContext.restoreGraphicsState()
    guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    try png.write(to: url)
}

do {
    try render(scale: 1, to: URL(fileURLWithPath: arguments[2]))
    try render(scale: 2, to: URL(fileURLWithPath: arguments[3]))
} catch {
    FileHandle.standardError.write(Data("Could not draw the disk image background: \(error)\n".utf8))
    exit(1)
}
