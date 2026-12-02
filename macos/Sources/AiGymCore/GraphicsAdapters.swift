import Foundation
#if canImport(Metal)
import Metal
#endif

// GraphicsAdapters.cs and GpuTelemetry.cs for macOS. Windows asks DXGI for adapters and nvidia-smi or llama.cpp's
// Vulkan device list for live memory. A Mac reports its graphics through `system_profiler SPDisplaysDataType -json`,
// the chip through sysctl, utilisation through `ioreg` (IOAccelerator PerformanceStatistics) and free memory through
// `vm_stat`. Apple silicon shares one memory pool between CPU and GPU, so the GPU budget is Metal's recommended working
// set, capped by the memory the system has available right now.

public struct GraphicsAdapter: Hashable, Sendable {
    public let name: String
    /// PCI vendor: 0x106b Apple, 0x1002 AMD, 0x8086 Intel, 0x10de NVIDIA.
    public let vendor: UInt32
    /// Dedicated video memory; 0 for unified or shared memory.
    public let dedicatedBytes: UInt64
    /// Apple silicon: the GPU uses the same memory as the CPU.
    public let unified: Bool
    public let cores: Int?
    /// "Metal 3", "Metal 4" and so on, when macOS reports it.
    public let metal: String?
    public init(name: String, vendor: UInt32, dedicatedBytes: UInt64, unified: Bool, cores: Int? = nil, metal: String? = nil) {
        self.name = name; self.vendor = vendor; self.dedicatedBytes = dedicatedBytes; self.unified = unified; self.cores = cores; self.metal = metal
    }
    public var nvidia: Bool { vendor == 0x10de }
    public var apple: Bool { vendor == 0x106b }
}

public struct LlamaDevice: Equatable, Sendable {
    public let id, name: String
    public let totalMiB, freeMiB: Double
    public init(id: String, name: String, totalMiB: Double, freeMiB: Double) { self.id = id; self.name = name; self.totalMiB = totalMiB; self.freeMiB = freeMiB }
}

public struct GpuReading: Equatable, Sendable {
    public let id, name: String
    public let load, totalMiB, usedMiB, freeMiB: Double?
    public let driver: String?
    public init(id: String, name: String, load: Double?, totalMiB: Double?, usedMiB: Double?, freeMiB: Double?, driver: String? = nil) {
        self.id = id; self.name = name; self.load = load; self.totalMiB = totalMiB; self.usedMiB = usedMiB; self.freeMiB = freeMiB; self.driver = driver
    }
}

public struct GpuComputeProcess: Equatable, Sendable {
    public let gpuId: String
    public let pid: Int
    public let name: String
    public let memoryMiB: Double?
}

public struct GpuSample: Equatable, Sendable {
    public let at: Date
    public let adapters: [GpuReading]
    public let processes: [GpuComputeProcess]
    public let error: String?
    public let processError: String?
    public let matchedServingDevice: Bool
    /// True when the memory figures describe unified memory shared with the CPU.
    public let unified: Bool
    public init(at: Date, adapters: [GpuReading], processes: [GpuComputeProcess] = [], error: String? = nil, processError: String? = nil,
                matchedServingDevice: Bool = false, unified: Bool = false) {
        self.at = at; self.adapters = adapters; self.processes = processes; self.error = error; self.processError = processError
        self.matchedServingDevice = matchedServingDevice; self.unified = unified
    }
}

public enum GraphicsAdapters {
    nonisolated(unsafe) static var cached: [GraphicsAdapter]?
    static let lock = NSLock()

    /// The Mac's graphics adapters, largest dedicated memory first; read once per launch. Empty where macOS tools are absent.
    public static func detect(refresh: Bool = false) -> [GraphicsAdapter] {
        lock.lock(); defer { lock.unlock() }
        if !refresh, let cached { return cached }
        var found: [GraphicsAdapter] = []
        if FileManager.default.isExecutableFile(atPath: "/usr/sbin/system_profiler"),
           let result = try? ModelRuntimes.runner.run("/usr/sbin/system_profiler", ["SPDisplaysDataType", "-json"], environment: [:], directory: nil,
                                                      log: nil, timeout: 15, cancel: nil), result.code == 0 {
            found = parseDisplays(result.output)
        }
        cached = found
        return found
    }

    static func hex(_ text: String) -> UInt32? {
        let digits = text.lowercased().components(separatedBy: "0x").last?.prefix { $0.isHexDigit } ?? ""
        return digits.isEmpty ? nil : UInt32(digits, radix: 16)
    }

    /// "8 GB", "1536 MB" as bytes.
    static func size(_ text: String) -> UInt64 {
        let parts = text.split(separator: " ")
        guard let first = parts.first, let value = Double(first) else { return 0 }
        let unit = parts.count > 1 ? parts[1].uppercased() : "MB"
        return UInt64(value * (unit.hasPrefix("G") ? 1_073_741_824 : unit.hasPrefix("T") ? 1_099_511_627_776 : 1_048_576))
    }

    /// Reads `system_profiler SPDisplaysDataType -json`.
    public static func parseDisplays(_ text: String) -> [GraphicsAdapter] {
        guard let json = try? JSONParser.parse(text), let items = json["SPDisplaysDataType"]?.array else { return [] }
        let adapters: [GraphicsAdapter] = items.compactMap { item in
            let name = Store.trim(item["sppci_model"]?.string ?? item["_name"]?.string ?? "")
            guard !name.isEmpty else { return nil }
            let vendorText = (item["spdisplays_vendor-id"]?.string ?? "") + " " + (item["spdisplays_vendor"]?.string ?? "") + " " + (item["sppci_vendor"]?.string ?? "")
            let lower = vendorText.lowercased()
            let vendor: UInt32 = hex(item["spdisplays_vendor-id"]?.string ?? "") ?? (lower.contains("apple") ? 0x106b : lower.contains("amd") || lower.contains("ati") ? 0x1002 :
                lower.contains("intel") ? 0x8086 : lower.contains("nvidia") ? 0x10de : (name.hasPrefix("Apple") ? 0x106b : 0))
            let dedicated = size(item["spdisplays_vram"]?.string ?? item["sppci_vram"]?.string ?? "")
            let metal = (item["spdisplays_mtlgpufamilysupport"]?.string ?? item["spdisplays_metal"]?.string).map { value -> String in
                let raw = value.replacingOccurrences(of: "spdisplays_", with: "")
                return raw.hasPrefix("metal") ? "Metal " + raw.dropFirst(5) : raw
            }
            let unified = vendor == 0x106b
            return GraphicsAdapter(name: name, vendor: vendor, dedicatedBytes: unified ? 0 : dedicated, unified: unified,
                                   cores: Int(item["sppci_cores"]?.string ?? "") ?? item["sppci_cores"]?.int, metal: metal?.trimmingCharacters(in: .whitespaces))
        }
        return adapters.sorted { ($0.unified ? 1 : 0, $0.dedicatedBytes) > ($1.unified ? 1 : 0, $1.dedicatedBytes) }
    }

    /// Apple silicon runs the arm64 llama.cpp build with Metal. Intel Macs run the x64 build, which is CPU-only.
    public static func recommend(_ adapter: GraphicsAdapter?, preference: String? = nil) -> String? {
        guard let adapter, adapter.apple, ManagedLlama.architecture == "arm64" else { return nil }
        return ManagedLlama.metal
    }

    static func key(_ name: String) -> String {
        name.replacingOccurrences(of: "(R)", with: "", options: .caseInsensitive).replacingOccurrences(of: "(TM)", with: "", options: .caseInsensitive)
            .filter { $0.isLetter || $0.isNumber }.uppercased()
    }

    /// The one name that matches, ignoring (R), (TM), spacing and case; nil when none or several do.
    public static func matchName(_ name: String, _ names: [String]) -> String? {
        let wanted = key(name)
        let matches = names.filter { key($0) == wanted }
        return matches.count == 1 ? matches[0] : nil
    }

    static let deviceLine = try! NSRegularExpression(pattern: #"^\s*((?:CUDA|Vulkan|ROCm|HIP|SYCL|OpenCL|MUSA|MTL|Metal)\d+)\s*:\s*(.+?)\s*\((\d+)\s+MiB,\s*(\d+)\s+MiB free\)\s*$"#, options: .anchorsMatchLines)

    /// `llama-server --list-devices` lines such as "MTL0: Apple M2 Pro (21845 MiB, 21844 MiB free)".
    public static func parseLlamaDevices(_ output: String) -> [LlamaDevice] {
        let range = NSRange(output.startIndex..., in: output)
        return deviceLine.matches(in: output, range: range).compactMap { match in
            func group(_ i: Int) -> String { Range(match.range(at: i), in: output).map { String(output[$0]) } ?? "" }
            guard let total = Double(group(3)), let free = Double(group(4)) else { return nil }
            return LlamaDevice(id: group(1), name: group(2).trimmingCharacters(in: .whitespaces), totalMiB: total, freeMiB: free)
        }
    }

    public static func selectDevice(_ devices: [LlamaDevice], _ adapter: GraphicsAdapter?, backend: String?) -> LlamaDevice? {
        let candidates = devices.filter { device in
            switch backend {
            case ManagedLlama.metal: return device.id.hasPrefix("MTL") || device.id.hasPrefix("Metal")
            default: return true
            }
        }
        guard let adapter else { return candidates.max { $0.totalMiB < $1.totalMiB } }
        if let match = matchName(adapter.name, candidates.map(\.name)) { return candidates.first { $0.name == match } }
        // Apple silicon has exactly one GPU; llama.cpp names it as the chip does.
        return adapter.apple && candidates.count == 1 ? candidates[0] : nil
    }
}

/// Read-only GPU telemetry. Never loads weights.
public enum GpuTelemetry {
    public static func forDevice(_ sample: GpuSample?, _ name: String) -> GpuSample? {
        guard let sample, sample.error == nil else { return nil }
        guard let match = GraphicsAdapters.matchName(name, sample.adapters.map(\.name)) else { return nil }
        return GpuSample(at: sample.at, adapters: [sample.adapters.first { $0.name == match }!], processes: sample.processes, error: nil,
                         processError: sample.processError, matchedServingDevice: true, unified: sample.unified)
    }

    /// Metal's recommended working set for the default GPU, in bytes.
    public static func metalWorkingSet() -> UInt64? {
        #if canImport(Metal)
        if let device = MTLCreateSystemDefaultDevice() { return device.recommendedMaxWorkingSetSize }
        #endif
        return nil
    }

    /// "Device Utilization %" from `ioreg -r -d 1 -w 0 -c IOAccelerator`.
    public static func parseUtilization(_ text: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: #""Device Utilization %"\s*=\s*(\d+)"#),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text), let value = Double(text[range]), value <= 100 else { return nil }
        return value
    }

    /// Bytes the system can hand out now from `vm_stat`: free, inactive and speculative pages.
    public static func parseAvailable(_ text: String) -> UInt64? {
        func value(_ label: String) -> UInt64? {
            guard let regex = try? NSRegularExpression(pattern: "^" + NSRegularExpression.escapedPattern(for: label) + #":\s+(\d+)\.?\s*$"#, options: .anchorsMatchLines),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text) else { return nil }
            return UInt64(text[range])
        }
        guard let pageRegex = try? NSRegularExpression(pattern: #"page size of (\d+) bytes"#),
              let match = pageRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text), let page = UInt64(text[range]), let free = value("Pages free") else { return nil }
        return (free + (value("Pages inactive") ?? 0) + (value("Pages speculative") ?? 0)) * page
    }

    static func tool(_ path: String, _ arguments: [String], timeout: TimeInterval, cancel: Cancellation?) -> String? {
        guard FileManager.default.isExecutableFile(atPath: path),
              let result = try? ModelRuntimes.runner.run(path, arguments, environment: [:], directory: nil, log: nil, timeout: timeout, cancel: cancel),
              result.code == 0 else { return nil }
        return result.output
    }

    /// One reading for the adapter. On Apple silicon the budget is Metal's working set (from Metal, else llama.cpp's
    /// device list, else three quarters of RAM), capped by memory the system has available now. Other Macs report
    /// the adapter without a live memory budget, as Windows does for adapters without nvidia-smi or Vulkan budgets.
    public static func read(_ adapter: GraphicsAdapter?, llamaServer: String? = nil, timeout: TimeInterval = 3, cancel: Cancellation? = nil) -> GpuSample {
        let now = Date()
        guard let adapter else { return GpuSample(at: now, adapters: [], error: "macOS did not report a graphics adapter.") }
        let load = tool("/usr/sbin/ioreg", ["-r", "-d", "1", "-w", "0", "-c", "IOAccelerator"], timeout: timeout, cancel: cancel).flatMap(parseUtilization)
        guard adapter.unified else {
            return GpuSample(at: now, adapters: [GpuReading(id: "GPU0", name: adapter.name, load: load, totalMiB: nil, usedMiB: nil, freeMiB: nil, driver: adapter.metal)],
                             processError: "Per-process readings are unavailable for this GPU.")
        }
        var workingSet = metalWorkingSet().map { Double($0) / 1_048_576 }
        if workingSet == nil, let server = llamaServer,
           let output = tool(server, ["--list-devices"], timeout: max(timeout, 8), cancel: cancel),
           let device = GraphicsAdapters.selectDevice(GraphicsAdapters.parseLlamaDevices(output), adapter, backend: ManagedLlama.metal) {
            workingSet = device.totalMiB
        }
        let physical = Double(ProcessInfo.processInfo.physicalMemory) / 1_048_576
        let total = workingSet ?? physical * 0.75
        let available = tool("/usr/bin/vm_stat", [], timeout: timeout, cancel: cancel).flatMap(parseAvailable).map { Double($0) / 1_048_576 }
        guard let available else {
            return GpuSample(at: now, adapters: [GpuReading(id: "MTL0", name: adapter.name, load: load, totalMiB: total, usedMiB: nil, freeMiB: nil, driver: adapter.metal)],
                             processError: "Per-process readings are unavailable for this GPU.", unified: true)
        }
        let free = min(total, available)
        return GpuSample(at: now, adapters: [GpuReading(id: "MTL0", name: adapter.name, load: load, totalMiB: total, usedMiB: total - free, freeMiB: free, driver: adapter.metal)],
                         processError: "Per-process readings are unavailable for this GPU.", matchedServingDevice: true, unified: true)
    }

    /// GraphicsAdapters.ReportedBudget for a llama.cpp device line.
    public static func reportedBudget(_ device: LlamaDevice) -> GpuSample? {
        guard device.totalMiB > 0, device.freeMiB >= 0, device.freeMiB < device.totalMiB else { return nil }
        return GpuSample(at: Date(), adapters: [GpuReading(id: device.id, name: device.name, load: nil, totalMiB: device.totalMiB, usedMiB: nil, freeMiB: device.freeMiB)],
                         matchedServingDevice: true)
    }

    /// The text Windows shows under the GPU name, for the same facts.
    public static func summary(_ adapter: GraphicsAdapter?, _ sample: GpuSample?) -> (name: String, stats: String, processes: String, details: String, usedPercent: Double?) {
        guard let adapter else {
            return ("CPU available", "macOS did not report a hardware GPU.", "No GPU detected.", "Use CPU to serve GGUF models with system RAM.", nil)
        }
        func memory(_ value: Double?) -> String { value.map { String(format: "%.1f GiB", $0 / 1024) } ?? "Unavailable" }
        guard let gpu = sample?.adapters.first, gpu.totalMiB != nil else {
            var stats = adapter.dedicatedBytes >= 1 << 30 ? String(format: "%.1f GiB dedicated memory", Double(adapter.dedicatedBytes) / 1_073_741_824)
                : adapter.unified ? "Unified memory" : "Shared graphics memory"
            stats += " · Live memory budget unavailable"
            return (adapter.name, stats, "Per-process readings are unavailable for this GPU.",
                    adapter.unified ? "AI Gym checks Metal and model fit at launch. Unified memory is shared with apps and macOS."
                        : "AI Gym checks the driver and model fit at launch. Shared graphics memory depends on available system RAM.", nil)
        }
        let load = gpu.load.map { String(format: "%.0f%%", $0) } ?? "—"
        let stats = gpu.usedMiB != nil
            ? "GPU \(load) · \(sample?.unified == true ? "Unified memory" : "VRAM") \(memory(gpu.usedMiB)) used / \(memory(gpu.totalMiB)) total · \(memory(gpu.freeMiB)) free"
            : "GPU \(load) · Metal working set \(memory(gpu.totalMiB)) · free memory unavailable"
        let formatter = DateFormatter()
        formatter.timeStyle = .medium
        formatter.dateStyle = .none
        let details = "Updated \(formatter.string(from: sample?.at ?? Date())) · Refreshes while Models is open.\n"
            + (sample?.unified == true ? "Metal can use up to its working set of the memory macOS shares with apps; what is free at launch varies with system load."
                : "Memory available at launch can vary with system load and driver allocations.")
        let used = gpu.usedMiB.flatMap { used in gpu.totalMiB.map { $0 > 0 ? min(100, max(0, used / $0 * 100)) : 0 } }
        return (adapter.name + (adapter.cores.map { " · \($0)-core GPU" } ?? ""), stats, sample?.processError ?? "No compute processes reported.", details, used)
    }
}
