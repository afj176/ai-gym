import Foundation

// Charts as Windows draws them (ChartModel.cs, ChartScene.cs, ChartView.cs): a definition maps a table's columns to
// series, ChartLayout turns the series into a scene of plain marks, and the same scene is drawn on screen, hit-tested
// for tooltips and written as SVG. The SwiftUI view only paints the marks.

/// The mappings and presentation of a chart; the rows are bound separately.
public struct ChartDefinition: Equatable, Sendable {
    public var kind = "Bar", x = ""
    public var values: [String] = []
    public var split = "", aggregate = "Sum", axis = "Auto", sort = "X ascending", title = "Chart", unit = "", palette = "Warm"
    public var legend = true
    public var resultSet = 0

    public init(kind: String = "Bar", x: String = "", values: [String] = [], split: String = "", aggregate: String = "Sum", axis: String = "Auto",
                sort: String = "X ascending", title: String = "Chart", unit: String = "", palette: String = "Warm", legend: Bool = true) {
        self.kind = kind; self.x = x; self.values = values; self.split = split; self.aggregate = aggregate; self.axis = axis
        self.sort = sort; self.title = title; self.unit = unit; self.palette = palette; self.legend = legend
    }

    /// Choosing Scatter also chooses Raw values on a numeric X axis, as ChartView does.
    public func withKind(_ kind: String) -> ChartDefinition {
        var next = self
        next.kind = kind
        if kind == "Scatter" { next.aggregate = "Raw"; next.axis = "Numeric" }
        return next
    }
}

public enum ChartCell: Equatable, Sendable {
    case null
    case number(Double)
    case text(String)
}

/// A small table: named columns and rows of cells, as a DataTable is to ChartModel.
public struct ChartTable: Equatable, Sendable {
    public var columns: [String]
    public var rows: [[ChartCell]]
    public init(columns: [String], rows: [[ChartCell]]) { self.columns = columns; self.rows = rows }
    public func index(_ column: String) -> Int? { columns.firstIndex(of: column) }
}

public struct ChartDatum: Equatable, Sendable {
    public let label: String
    public let x: Double
    public let y: Double?
}

public struct ChartSeries: Equatable, Sendable {
    public let name: String
    public let points: [ChartDatum]
}

public struct ChartDataset: Equatable, Sendable {
    public var series: [ChartSeries]
    public var axis: String
    public var message: String
    public var rows: Int
    public var skipped = 0
    public var scope = ""
    public var valid: Bool { message.isEmpty }
}

/// Invariant number formats used by the chart: "0.###", "G4" and "N0".
public enum ChartFormat {
    public static func n(_ value: Double) -> String {
        var text = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
        if text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        return text == "-0" ? "0" : text
    }

    public static func g4(_ value: Double) -> String {
        guard value != 0, value.isFinite else { return value.isFinite ? "0" : "\(value)" }
        let rounded = Double(String(format: "%.3e", locale: Locale(identifier: "en_US_POSIX"), value)) ?? value
        let roundedExponent = Int(floor(log10(abs(rounded))))
        if roundedExponent >= -5 && roundedExponent < 4 {
            let decimals = max(0, 3 - roundedExponent)
            var text = String(format: "%.\(decimals)f", locale: Locale(identifier: "en_US_POSIX"), rounded)
            if text.contains(".") {
                while text.hasSuffix("0") { text.removeLast() }
                if text.hasSuffix(".") { text.removeLast() }
            }
            return text
        }
        var mantissa = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), rounded / pow(10, Double(roundedExponent)))
        while mantissa.hasSuffix("0") { mantissa.removeLast() }
        if mantissa.hasSuffix(".") { mantissa.removeLast() }
        let sign = roundedExponent < 0 ? "-" : "+"
        let digits = String(abs(roundedExponent))
        return "\(mantissa)E\(sign)\(digits.count < 2 ? "0" + digits : digits)"
    }

    /// Whole number with thousands separators, as "N0" writes it in English.
    public static func n0(_ value: Double) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        formatter.roundingMode = .halfEven
        return formatter.string(from: NSNumber(value: value)) ?? "\(Int(value))"
    }

    public static func n0(_ value: Int) -> String { n0(Double(value)) }

    /// "0.0%" for a fraction.
    public static func percent(_ fraction: Double) -> String { String(format: "%.1f%%", locale: Locale(identifier: "en_US_POSIX"), fraction * 100) }
}

public enum ChartModel {
    public static let kinds = ["Bar", "Stacked bar", "Line", "Area", "Scatter", "Donut", "Big number"]
    public static let aggregates = ["Sum", "Average", "Count", "Raw"]
    public static let axes = ["Auto", "Category", "Numeric", "Time"]
    public static let sorts = ["X ascending", "X descending", "Result order"]
    public static let palettes = ["Warm", "Ocean", "Gym"]

    public static func text(_ cell: ChartCell) -> String {
        switch cell {
        case .null: return ""
        case .text(let value): return value
        case .number(let value):
            if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
            return "\(value)"
        }
    }

    public static func number(_ cell: ChartCell) -> Double? {
        if case .number(let value) = cell { return value.isFinite ? value : nil }
        guard case .text(let value) = cell, let parsed = Double(value.trimmingCharacters(in: .whitespaces)), parsed.isFinite else { return nil }
        return parsed
    }

    /// Dates only when the text looks like one, so ordinary numbers and categories are never read as dates.
    public static func time(_ cell: ChartCell) -> Double? {
        guard case .text(let text) = cell, text.contains("-") || text.contains("/") else { return nil }
        return parseTime(text)
    }

    static func parseTime(_ text: String) -> Double? {
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: text) { return (date.timeIntervalSince1970 * 1000).rounded() }
        for format in ["yyyy-MM-dd", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss", "yyyy/MM/dd", "MM/dd/yyyy"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "UTC")
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return (date.timeIntervalSince1970 * 1000).rounded() }
        }
        return nil
    }

    public static func build(_ table: ChartTable, _ definition: ChartDefinition) -> ChartDataset {
        func error(_ message: String) -> ChartDataset { ChartDataset(series: [], axis: "Category", message: message, rows: table.rows.count) }
        let values = definition.values
        guard kinds.contains(definition.kind) else { return error("Choose a supported chart type.") }
        guard !values.isEmpty else { return error("Select at least one value column.") }
        var required: [String] = []
        for name in values + (definition.kind == "Big number" ? [] : [definition.x]) + (definition.split.isEmpty ? [] : [definition.split]) where !required.contains(name) { required.append(name) }
        let missing = required.filter { table.index($0) == nil }
        if !missing.isEmpty { return error("Missing columns: " + missing.joined(separator: ", ") + ". Update the saved mappings.") }
        if definition.kind == "Scatter" && definition.aggregate != "Raw" { return error("Scatter requires Raw aggregation to preserve individual observations.") }
        if definition.kind == "Donut" && (values.count != 1 || !definition.split.isEmpty || definition.aggregate == "Raw") { return error("Donut requires one aggregated measure and no series split.") }
        let rows = table.rows
        let xi = table.index(definition.x)
        func cell(_ row: [ChartCell], _ column: String) -> ChartCell { table.index(column).map { row[$0] } ?? .null }
        let xValues: [ChartCell] = definition.kind == "Big number" || xi == nil ? [] : rows.map { $0[xi!] }.filter { $0 != .null }
        let axis: String
        if definition.axis == "Auto" {
            axis = !xValues.isEmpty && xValues.allSatisfy({ number($0) != nil }) ? "Numeric" : !xValues.isEmpty && xValues.allSatisfy({ time($0) != nil }) ? "Time" : "Category"
        } else { axis = definition.axis }
        if definition.kind == "Scatter" && axis != "Numeric" { return error("Scatter requires a numeric X axis.") }
        if definition.kind != "Big number" && axis != "Category" && xValues.contains(where: { axis == "Time" ? time($0) == nil : number($0) == nil }) {
            return error("X contains values incompatible with the selected axis.")
        }
        var labels: [String] = []
        var seen = Set<String>()
        for value in xValues { let label = text(value); if seen.insert(label).inserted { labels.append(label) } }
        func numeric(_ label: String) -> Double { axis == "Time" ? (parseTime(label) ?? 0) : (Double(label) ?? 0) }
        if definition.sort != "Result order" {
            labels = axis == "Category" ? labels.sorted { Array($0.utf16).lexicographicallyPrecedes(Array($1.utf16)) } : labels.sorted { numeric($0) < numeric($1) }
        }
        if definition.sort == "X descending" { labels.reverse() }
        var positions: [String: Int] = [:]
        for (index, label) in labels.enumerated() { positions[label] = index }
        func coordinate(_ label: String) -> Double { axis == "Category" ? Double(positions[label] ?? 0) : numeric(label) }
        var splits: [String?] = [""]
        if !definition.split.isEmpty {
            splits = []
            for row in rows {
                let value = cell(row, definition.split)
                let key: String? = value == .null ? nil : text(value)
                if !splits.contains(where: { $0 == key }) { splits.append(key) }
            }
        }
        if splits.count * values.count > 24 { return error("More than 24 series. Filter the query or choose a lower-cardinality series column.") }
        var series: [ChartSeries] = []
        var skipped = 0
        for split in splits {
            for value in values {
                let source = rows.filter { row in
                    guard !definition.split.isEmpty else { return true }
                    let c = cell(row, definition.split)
                    return (c == .null ? nil : text(c)) == split
                }
                let name = definition.split.isEmpty ? value : value + " · " + (split ?? "∅")
                var points: [ChartDatum] = []
                func aggregate(_ group: [[ChartCell]]) -> Double? {
                    if definition.aggregate == "Count" { return Double(group.count) }
                    var numbers: [Double] = []
                    for row in group {
                        let c = cell(row, value)
                        if c == .null { continue }
                        if let n = number(c) { numbers.append(n) } else { skipped += 1 }
                    }
                    if numbers.isEmpty { return nil }
                    let result = definition.aggregate == "Average" ? numbers.reduce(0) { $0 + $1 / Double(numbers.count) } : numbers.reduce(0, +)
                    return result.isFinite ? result : nil
                }
                if definition.kind == "Big number" {
                    if definition.aggregate == "Raw" { return error("Big number requires Sum, Average or Count.") }
                    points.append(ChartDatum(label: value, x: 0, y: aggregate(source)))
                } else if definition.aggregate == "Raw" {
                    for row in source where cell(row, definition.x) != .null {
                        let label = text(cell(row, definition.x))
                        var y: Double?
                        let c = cell(row, value)
                        if c != .null { if let n = number(c) { y = n } else { skipped += 1 } }
                        points.append(ChartDatum(label: label, x: coordinate(label), y: y))
                    }
                    if definition.sort != "Result order" {
                        let indexed = points.enumerated().map { ($0.offset, $0.element) }
                        points = indexed.sorted { a, b in
                            if a.1.x != b.1.x { return definition.sort == "X descending" ? a.1.x > b.1.x : a.1.x < b.1.x }
                            return a.0 < b.0
                        }.map(\.1)
                    }
                } else {
                    var groups: [String: [[ChartCell]]] = [:]
                    for row in source where cell(row, definition.x) != .null { groups[text(cell(row, definition.x)), default: []].append(row) }
                    for label in labels { points.append(ChartDatum(label: label, x: coordinate(label), y: groups[label].flatMap(aggregate))) }
                }
                series.append(ChartSeries(name: name, points: points))
            }
        }
        if series.allSatisfy({ $0.points.allSatisfy { $0.y == nil } }) { return error("No plottable values. NULL values are gaps; choose numeric measures or Count rows.") }
        if definition.kind == "Stacked bar" {
            let groups = Dictionary(grouping: series.flatMap(\.points), by: \.x)
            if groups.values.contains(where: { g in !g.reduce(0, { $0 + max(0, $1.y ?? 0) }).isFinite || !g.reduce(0, { $0 + min(0, $1.y ?? 0) }).isFinite }) {
                return error("Stacked totals exceed the numeric range. Rescale the query values.")
            }
        }
        if definition.kind == "Donut" {
            let points = series[0].points
            let total = points.reduce(0) { $0 + ($1.y ?? 0) }
            if points.contains(where: { ($0.y ?? 0) < 0 }) || total <= 0 { return error("Donut requires nonnegative values and a positive total.") }
            if !total.isFinite { return error("Donut total exceeds the numeric range. Rescale the query values.") }
        }
        if series.reduce(0, { $0 + $1.points.count }) > 12000 { return error("More than 12,000 plotted values. Aggregate or filter the query; no points were silently removed.") }
        return ChartDataset(series: series, axis: axis, message: "", rows: rows.count, skipped: skipped)
    }
}

/// One drawing command of a line or filled shape. Arcs are around a centre, from one angle to another (radians).
public enum ChartPathCommand: Equatable, Sendable {
    case move(Double, Double)
    case line(Double, Double)
    case arc(cx: Double, cy: Double, radius: Double, from: Double, to: Double)
    case close
}

public struct ChartMark: Equatable, Sendable {
    public var kind: String
    public var x, y, w, h: Double
    public var color: String
    public var text = ""
    public var path: [ChartPathCommand] = []
    public var tip = ""
    public var size = 12.0
    public var dashed = false

    public init(_ kind: String, _ x: Double, _ y: Double, _ w: Double, _ h: Double, _ color: String, text: String = "", path: [ChartPathCommand] = [],
                tip: String = "", size: Double = 12, dashed: Bool = false) {
        self.kind = kind; self.x = x; self.y = y; self.w = w; self.h = h; self.color = color
        self.text = text; self.path = path; self.tip = tip; self.size = size; self.dashed = dashed
    }

    /// The SVG path data, with arcs written as SVG arcs.
    public var pathData: String {
        let n = ChartFormat.n
        return path.map { command -> String in
            switch command {
            case .move(let x, let y): return "M \(n(x)),\(n(y))"
            case .line(let x, let y): return "L \(n(x)),\(n(y))"
            case .arc(let cx, let cy, let r, let from, let to):
                return "A \(n(r)),\(n(r)) 0 0 \(to > from ? 1 : 0) \(n(cx + r * cos(to))),\(n(cy + r * sin(to)))"
            case .close: return "Z"
            }
        }.joined(separator: " ")
    }

    /// The path as points, with each arc flattened, for drawing and for hit-testing filled shapes.
    public var polyline: [(Double, Double)] {
        var points: [(Double, Double)] = []
        for command in path {
            switch command {
            case .move(let x, let y), .line(let x, let y): points.append((x, y))
            case .arc(let cx, let cy, let r, let from, let to):
                let steps = max(2, Int((abs(to - from) / (.pi / 48)).rounded(.up)))
                for i in 1...steps {
                    let a = from + (to - from) * Double(i) / Double(steps)
                    points.append((cx + r * cos(a), cy + r * sin(a)))
                }
            case .close: break
            }
        }
        return points
    }
}

public struct ChartScene: Equatable, Sendable {
    public var width, height: Double
    public var marks: [ChartMark]
    public var background = "#17212d"

    public init(width: Double, height: Double, marks: [ChartMark], background: String = "#17212d") {
        self.width = width; self.height = height; self.marks = marks; self.background = background
    }

    static let lightColors: [String: String] = ["#DCE5EF": "#182236", "#384758": "#DCE2E8", "#E1AC5F": "#B55D32", "#65C8C1": "#087F76", "#A99AF2": "#6950B4",
                                                 "#ED8293": "#B7415C", "#91C46D": "#4D792D", "#65AFE6": "#176EA8", "#E9C971": "#82631B", "#C49AB9": "#87517B",
                                                 "#F0E442": "#807400", "#88CCEE": "#28758F", "#76E4C0": "#006B58", "#F2CC7A": "#8A5A00", "#3F5C58": "#D5E2DD", "#E6F0EC": "#102C2B"]

    public func lightSurface() -> ChartScene {
        var scene = self
        scene.background = "#FFFFFF"
        scene.marks = marks.map { m in var m = m; if let c = ChartScene.lightColors[m.color.uppercased()] { m.color = c }; return m }
        return scene
    }

    /// The Gym palette follows the app's palette: ink and grid become its muted and border colours, the first two series
    /// its accent and held-out colours, on its panel colour.
    public func gymSurface(_ palette: [String: String]) -> ChartScene {
        var scene = self
        scene.background = palette["panel"] ?? background
        let map = ["#DCE5EF": palette["muted"], "#384758": palette["border"], "#76E4C0": palette["accent"], "#F2CC7A": palette["heldOut"]]
        scene.marks = marks.map { m in var m = m; if let c = map[m.color.uppercased()] ?? nil { m.color = c }; return m }
        return scene
    }

    /// As ChartView draws a definition's palette: Gym follows the app palette; other palettes are dark, or light in Light mode.
    public func themed(_ definition: ChartDefinition, dark: Bool, palette: [String: String]) -> ChartScene {
        definition.palette == "Gym" ? gymSurface(palette) : dark ? self : lightSurface()
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&apos;")
    }

    public func svg() -> String {
        let n = ChartFormat.n, e = ChartScene.escape
        var svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"\(n(width))\" height=\"\(n(height))\" viewBox=\"0 0 \(n(width)) \(n(height))\" role=\"img\"><rect width=\"100%\" height=\"100%\" fill=\"\(e(background))\"/>"
        for m in marks {
            svg += "<g><title>" + e(m.tip) + "</title>"
            switch m.kind {
            case "Text": svg += "<text x=\"\(n(m.x))\" y=\"\(n(m.y + m.size))\" fill=\"\(m.color)\" font-family=\"-apple-system,Helvetica,sans-serif\" font-size=\"\(n(m.size))\">\(e(m.text))</text>"
            case "Rect": svg += "<rect x=\"\(n(m.x))\" y=\"\(n(m.y))\" width=\"\(n(m.w))\" height=\"\(n(m.h))\" fill=\"\(m.color)\"/>"
            case "Dot": svg += "<ellipse cx=\"\(n(m.x + m.w / 2))\" cy=\"\(n(m.y + m.h / 2))\" rx=\"\(n(m.w / 2))\" ry=\"\(n(m.h / 2))\" fill=\"\(m.color)\"/>"
            case "Line": svg += "<path d=\"\(m.pathData)\" fill=\"none\" stroke=\"\(m.color)\" stroke-width=\"2\"\(m.dashed ? " stroke-dasharray=\"6 5\"" : "")/>"
            default: svg += "<path d=\"\(m.pathData)\" fill=\"\(m.color)\" fill-opacity=\"0.7\"/>"
            }
            svg += "</g>"
        }
        return svg + "</svg>"
    }

    /// The topmost mark with a tooltip under a point: bars, points and checkpoint squares (with a few points of slack), and
    /// donut slices.
    public func hit(_ x: Double, _ y: Double) -> ChartMark? {
        for m in marks.reversed() where !m.tip.isEmpty {
            switch m.kind {
            case "Rect", "Dot":
                if x >= m.x - 3 && x <= m.x + m.w + 3 && y >= m.y - 3 && y <= m.y + m.h + 3 { return m }
            case "Fill":
                let points = m.polyline
                var inside = false
                var j = points.count - 1
                for i in points.indices {
                    let (xi, yi) = points[i], (xj, yj) = points[j]
                    if (yi > y) != (yj > y) && x < (xj - xi) * (y - yi) / (yj - yi) + xi { inside.toggle() }
                    j = i
                }
                if inside { return m }
            default: break
            }
        }
        return nil
    }
}

public enum ChartLayout {
    public static let warm = ["#E1AC5F", "#65C8C1", "#A99AF2", "#ED8293", "#91C46D", "#65AFE6", "#E9C971", "#C49AB9"]
    /// AI Gym brand series: bright accent first, then warm and cool companions that stay distinct on the raised surface.
    public static let gym = ["#76E4C0", "#F2CC7A", "#A99AF2", "#ED8293", "#65AFE6", "#91C46D", "#C49AB9", "#E1AC5F"]
    public static let ocean = ["#56B4E9", "#E69F00", "#009E73", "#CC79A7", "#F0E442", "#D55E00", "#88CCEE", "#AA4499"]

    public static func build(_ definition: ChartDefinition, _ data: ChartDataset, width: Double, height: Double, hidden: Set<String> = [], telemetry: Bool = false,
                             compactSurface: Bool = false, stepLimit: Int? = nil, checkpoints: Set<Int>? = nil) -> ChartScene {
        let width = max(telemetry || compactSurface ? 280 : 640, width)
        var height = max(100, height)
        let compact = !telemetry && height < 240 && definition.kind != "Big number" && definition.kind != "Donut"
        if !compact { height = max(height, 200 + (definition.legend ? (Double(data.series.count) / 3).rounded(.up) * 24 : 0)) }
        if definition.kind == "Big number" { height = max(height, 180 + (Double(data.series.count) / 3).rounded(.up) * 100) }
        var marks: [ChartMark] = []
        func scene() -> ChartScene { ChartScene(width: width, height: height, marks: marks) }
        let colors = definition.palette == "Ocean" ? ocean : definition.palette == "Gym" ? gym : warm
        func color(_ i: Int) -> String { colors[i % colors.count] }
        func text(_ value: String, _ x: Double, _ y: Double, _ size: Double = 12, _ color: String = "#DCE5EF") { marks.append(ChartMark("Text", x, y, 0, 0, color, text: value, size: size)) }
        text(definition.title + (compact && !definition.unit.isEmpty ? " · " + definition.unit : ""), 24, telemetry ? 8 : compact ? 2 : 12, telemetry ? 14 : compact ? 12 : 20)
        if !compact && !telemetry { text("\(ChartFormat.n0(data.rows)) visible loaded rows · \(definition.aggregate)" + (definition.unit.isEmpty ? "" : " · " + definition.unit), 24, 40) }
        if !data.scope.isEmpty && !telemetry { text(data.scope, 24, compact ? 20 : 60, 10) }
        if !data.valid { text(data.message, 24, 90); return scene() }
        let series = data.series.enumerated().map { (series: $0.element, index: $0.offset) }.filter { !hidden.contains($0.series.name) }
        if series.isEmpty { text("All series hidden. Enable a series above.", 24, 90); return scene() }
        let legendHeight = definition.legend && !compact ? (Double(data.series.count) / 3).rounded(.up) * 24 : 0
        if definition.legend && !compact {
            for (i, s) in data.series.enumerated() {
                text((hidden.contains(s.name) ? "○ " : "● ") + s.name, 24 + Double(i % 3) * (width - 48) / 3, (telemetry ? 31 : height - legendHeight) + Double(i / 3) * 24, 12, color(i))
            }
        }
        let left: Double = telemetry ? 62 : compact ? 55 : 90
        let top: Double = telemetry ? 38 + legendHeight : compact ? 44 : 84
        let w = width - left - 30
        let h = max(24, height - top - (telemetry ? 36 : compact ? 26 : 76) - (telemetry ? 0 : legendHeight))
        func format(_ n: Double) -> String { ChartFormat.n(n) + (definition.unit.isEmpty ? "" : " " + definition.unit) }
        if definition.kind == "Big number" {
            for (i, item) in series.enumerated() {
                let x = 24 + Double(i % 3) * (width - 48) / 3, y = 84 + Double(i / 3) * 100
                text(item.series.name, x, y, 14, color(item.index))
                text(item.series.points.first?.y.map(format) ?? "∅", x, y + 24, 32)
            }
            return scene()
        }
        if definition.kind == "Donut" {
            let points = series[0].series.points.filter { ($0.y ?? 0) > 0 }
            let total = points.reduce(0) { $0 + $1.y! }
            let radius = min(w * 0.3, h * 0.48), inner = radius * 0.58, cx = left + w * 0.32, cy = top + h / 2
            var angle = -Double.pi / 2
            for (index, p) in points.enumerated() {
                let end = angle + p.y! / total * .pi * 2
                // Two arcs per ring also handle the single-category full circle.
                let mid = (angle + end) / 2
                let path: [ChartPathCommand] = [.move(cx + radius * cos(angle), cy + radius * sin(angle)), .arc(cx: cx, cy: cy, radius: radius, from: angle, to: mid),
                                                .arc(cx: cx, cy: cy, radius: radius, from: mid, to: end), .line(cx + inner * cos(end), cy + inner * sin(end)),
                                                .arc(cx: cx, cy: cy, radius: inner, from: end, to: mid), .arc(cx: cx, cy: cy, radius: inner, from: mid, to: angle), .close]
                let label = "\(p.label): \(format(p.y!)) (\(ChartFormat.percent(p.y! / total)))"
                marks.append(ChartMark("Fill", 0, 0, 0, 0, color(index), path: path, tip: label))
                if index < max(1, Int(h / 22)) { text(label, left + w * 0.65, top + Double(index) * 22, 12, color(index)) }
                angle = end
            }
            text("Total " + format(total), left, top + h + 8)
            return scene()
        }
        let all = series.flatMap(\.series.points)
        let ys = all.compactMap(\.y)
        if ys.isEmpty { text("No values in visible series.", 24, 90); return scene() }
        var low = min(0, ys.min()!), high = max(0, ys.max()!)
        if definition.kind == "Stacked bar" {
            let totals = Dictionary(grouping: all, by: \.x).values
            low = min(0, totals.map { $0.reduce(0) { $0 + min(0, $1.y ?? 0) } }.min() ?? 0)
            high = max(0, totals.map { $0.reduce(0) { $0 + max(0, $1.y ?? 0) } }.max() ?? 0)
        }
        if low == high { high = low + 1 }
        var minX = all.map(\.x).min()!, maxX = all.map(\.x).max()!
        if minX == maxX { minX -= 0.5; maxX += 0.5 }
        if let stepLimit, stepLimit > 0 { minX = 0; maxX = max(maxX, Double(stepLimit)) }
        let descending = definition.sort == "X descending" && data.axis != "Category"
        func fraction(_ value: Double, _ a: Double, _ b: Double) -> Double {
            if a == b { return 0.5 }
            let range = b - a
            return range.isFinite ? (value - a) / range : (value / 2 - a / 2) / (b / 2 - a / 2)
        }
        func X(_ x: Double) -> Double { left + w * (0.04 + 0.92 * (descending ? 1 - fraction(x, minX, maxX) : fraction(x, minX, maxX))) }
        func Y(_ y: Double) -> Double { top + h * (1 - fraction(y, low, high)) }
        let intervals = compact ? 2 : 4
        for i in 0...intervals {
            let value = low * (1 - Double(i) / Double(intervals)) + high * (Double(i) / Double(intervals)), py = Y(value)
            marks.append(ChartMark("Line", 0, 0, 0, 0, "#384758", path: [.move(left, py), .line(left + w, py)]))
            text(ChartFormat.g4(value), 8, py - 8, telemetry ? 12 : compact ? 9 : 11)
        }
        var ticks: [ChartDatum] = []
        for p in all.sorted(by: { $0.x < $1.x }) where !ticks.contains(where: { $0.x == p.x }) { ticks.append(p) }
        if let stepLimit, stepLimit > 0 {
            var shown: [Double] = []
            for i in 0..<5 {
                let tick = (Double(stepLimit) * Double(i) / 4).rounded(.toNearestOrEven)
                if shown.contains(tick) { continue }
                shown.append(tick)
                text(ChartFormat.n0(tick), X(tick) - 13, top + h + 12, 11)
            }
        } else {
            let every = max(1, Int((Double(ticks.count) / 8).rounded(.up)))
            for (i, p) in ticks.enumerated() where i % every == 0 {
                let label: String
                if data.axis == "Time" {
                    let formatter = DateFormatter()
                    formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(identifier: "UTC"); formatter.dateFormat = "yyyy-MM-dd"
                    label = formatter.string(from: Date(timeIntervalSince1970: p.x / 1000))
                } else { label = p.label.count > 18 ? String(p.label.prefix(17)) + "…" : p.label }
                text(label, X(p.x) - 24, top + h + 12, 11)
            }
        }
        let spacing = ticks.count > 1 ? zip(ticks, ticks.dropFirst()).map { abs(X($1.x) - X($0.x)) }.min()! : w * 0.5
        let barWidth = max(0.5, min(90, spacing * 0.72))
        var positive: [Double: Double] = [:], negative: [Double: Double] = [:]
        for (s, index) in series {
            let heldOut = stepLimit != nil && index == 1 && definition.kind == "Line"
            var segment: [(Double, Double)] = []
            let showPoints = !telemetry || s.points.filter({ $0.y != nil }).count <= 120
            func flush() {
                if segment.count < 2 { segment.removeAll(); return }
                let path: [ChartPathCommand] = [.move(segment[0].0, segment[0].1)] + segment.dropFirst().map { .line($0.0, $0.1) }
                if definition.kind == "Area" {
                    marks.append(ChartMark("Fill", 0, 0, 0, 0, color(index), path: path + [.line(segment.last!.0, Y(0)), .line(segment[0].0, Y(0)), .close]))
                }
                marks.append(ChartMark("Line", 0, 0, 0, 0, color(index), path: path, dashed: heldOut))
                segment.removeAll()
            }
            for p in s.points {
                guard let value = p.y else { if !heldOut { flush() }; continue }
                var px = X(p.x)
                let py = Y(value)
                let tip = "\(s.name) · \(p.label): \(format(value))"
                if definition.kind == "Bar" || definition.kind == "Stacked bar" {
                    var start = 0.0, bw = barWidth
                    if definition.kind == "Stacked bar" {
                        if value >= 0 { start = positive[p.x] ?? 0; positive[p.x] = start + value } else { start = negative[p.x] ?? 0; negative[p.x] = start + value }
                    } else {
                        bw /= Double(series.count)
                        px += (Double(series.firstIndex { $0.index == index } ?? 0) - Double(series.count - 1) / 2) * bw
                    }
                    marks.append(ChartMark("Rect", px - bw / 2, min(Y(start), Y(start + value)), bw, max(0.5, abs(Y(start) - Y(start + value))), color(index), tip: tip))
                } else {
                    segment.append((px, py))
                    // Every observation stays in the line path; dense live series skip the separate point marks.
                    if index == 0, checkpoints?.contains(Int(p.x)) == true {
                        marks.append(ChartMark("Rect", px - 4, py - 4, 8, 8, color(index), tip: "Checkpoint · " + tip))
                    } else if showPoints { marks.append(ChartMark("Dot", px - 3, py - 3, 6, 6, color(index), tip: tip)) }
                }
            }
            if definition.kind == "Line" || definition.kind == "Area" { flush() }
        }
        return scene()
    }
}

/// What ChartView keeps between draws: the definition the person shaped, hidden series and zoom. Changing the
/// definition shows every series again, as ChartView.Save does.
public struct ChartState: Equatable, Sendable {
    public static let zooms: [(label: String, scale: Double)] = [("100%", 1), ("150%", 1.5), ("200%", 2), ("300%", 3)]
    public var definition: ChartDefinition
    public var hidden: Set<String> = []
    public var zoom = 0
    public var telemetry = true
    public var compact = true
    public var stepLimit: Int?
    public var checkpoints: Set<Int>?
    public var caption: String?
    public var loaded = 0
    public var truncated = false

    public init(_ definition: ChartDefinition) { self.definition = definition }

    public var scale: Double { ChartState.zooms[max(0, min(zoom, ChartState.zooms.count - 1))].scale }

    public mutating func update(_ change: (inout ChartDefinition) -> Void) {
        var next = definition
        change(&next)
        guard next != definition else { return }
        definition = next
        hidden.removeAll()
    }

    public mutating func setKind(_ kind: String) { update { $0 = $0.withKind(kind) } }

    public mutating func toggle(_ series: String) {
        if hidden.contains(series) { hidden.remove(series) } else { hidden.insert(series) }
    }

    public func dataset(_ table: ChartTable?) -> ChartDataset {
        var data = table.map { ChartModel.build($0, definition) } ?? ChartDataset(series: [], axis: "Category", message: "This chart has no data to show.", rows: 0)
        data.scope = "Result \(definition.resultSet + 1) · \(ChartFormat.n0(data.rows)) visible / \(ChartFormat.n0(loaded)) loaded" + (truncated ? " · Query display cap reached: totals may be incomplete" : "")
        return data
    }

    /// The scene for a plot area of this size (already zoomed).
    public func scene(_ data: ChartDataset, width: Double, height: Double) -> ChartScene {
        let tall = definition.kind == "Big number" ? max(height, 180 + Double(data.series.count / 3) * 100) : height
        return ChartLayout.build(definition, data, width: width, height: tall, hidden: hidden, telemetry: telemetry, compactSurface: compact,
                                 stepLimit: stepLimit, checkpoints: checkpoints)
    }

    /// Exports keep their annotations: at least 1000 × 500.
    public func exportScene(_ data: ChartDataset, width: Double, height: Double) -> ChartScene {
        scene(data, width: max(1000, width), height: max(500, height))
    }

    public func captionText(_ data: ChartDataset) -> String {
        if let caption { return caption }
        if telemetry { return "\(ChartFormat.n0(data.rows)) retained optimizer observations · gaps indicate no held-out measurement" }
        return "Result \(definition.resultSet + 1) · \(ChartFormat.n0(data.rows)) visible / \(ChartFormat.n0(loaded)) loaded rows · loaded rows only"
            + (truncated ? " · Query display cap reached: totals may be incomplete" : "")
            + (data.skipped > 0 ? " · \(data.skipped) nonnumeric values skipped" : "") + " · NULL measures are gaps; NULL X omitted · Count counts rows"
            + (data.valid ? "" : " · " + data.message)
    }

    public static let exportInvalid = "Resolve chart mappings before exporting."
    public static func exported(_ name: String) -> String { "Exported \(name) · visible series · loaded rows only" }
    public static func exportFailed(_ error: String) -> String { "Export failed: \(error)" }
}
