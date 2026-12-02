import Foundation

// ModelMemory.cs: bounded, metadata-only estimates for the single-request serving routes. Never reads tensor payloads.

public struct ModelMemoryProfile: Equatable, Sendable {
    public var weightBytes, kvBytesPerToken, workspaceBytes: Double
    public var maxContext: Int
    public var basis: String
    public var unknown: String?
    public var workspacePerToken: Double = 0
    public var contextDeclared = true
    public var slidingKvBytesPerToken: Double = 0
    public var slidingKvCapacity = 0
    public var contextAlignment = 1
}

public struct ModelFit: Equatable, Sendable {
    public let state, detail: String
    public let lowGiB, highGiB: Double?
    public var summary: String { lowGiB.map { String(format: "%@ · %.1f–%.1f GiB estimated", state, $0, highGiB ?? $0) } ?? state }
}

public struct GpuContextFit: Equatable, Sendable {
    public let tokens: Int?
    public let detail: String
}

public enum ModelMemory {
    static let gib = 1_073_741_824.0
    static let headerLimit = 16 * 1024 * 1024

    public static func automaticContext(_ limit: Int?) -> Int { min(max(limit ?? 2048, 64), 2048) }

    public static func contextChoices(_ limit: Int?, recommended: Int? = nil) -> [Int] {
        guard let limit, limit >= 64 else { return [0] }
        let presets = [1024, 2048, 4096, 8192, 16384, 32768, 65536, 131072, 262144, 524288]
        var values = [0] + presets.filter { $0 <= limit } + [limit]
        if let recommended, recommended >= 64, recommended <= limit { values.append(recommended) }
        return Array(Set(values)).sorted()
    }

    /// "Auto", "4K", "1M" or "3,000" as Windows labels context buttons.
    public static func label(_ tokens: Int) -> String {
        if tokens == 0 { return "Auto" }
        if tokens % 1_048_576 == 0 { return "\(tokens / 1_048_576)M" }
        if tokens % 1024 == 0 { return "\(tokens / 1024)K" }
        return AddDatasetSession.n(tokens)
    }

    struct Invalid: Error {}

    static func unknown(_ why: String) -> ModelMemoryProfile {
        ModelMemoryProfile(weightBytes: 0, kvBytesPerToken: 0, workspaceBytes: 0, maxContext: 4096, basis: "", unknown: why, contextDeclared: false)
    }

    public static func isQuantized(_ model: LocalModel) -> Bool { model.format.contains("GPTQ") || model.format.contains("AWQ") }

    /// Reads the profile of a model the library can start; anything unreadable gives "Estimate unavailable".
    public static func read(_ model: LocalModel) -> ModelMemoryProfile {
        do {
            guard model.task == "Chat" else { return unknown("This file has no managed serving adapter.") }
            if model.isGGUF {
                let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: model.path))
                defer { try? handle.close() }
                let length = Int64(try handle.seekToEnd())
                try handle.seek(toOffset: 0)
                let prefix = try handle.read(upToCount: headerLimit + 1) ?? Data()
                return try gguf(prefix, length: length, contextOnly: false)
            }
            return try transformers(URL(fileURLWithPath: model.path), quantized: isQuantized(model))
        } catch {
            return unknown("Model metadata could not be read safely. Check files and compatibility; no fit claim is made.")
        }
    }

    static func readJSON(_ url: URL, max: Int) throws -> JSON {
        let size = ((try FileManager.default.attributesOfItem(atPath: url.path))[.size] as? NSNumber)?.intValue ?? Int.max
        guard size <= max else { throw Invalid() }
        guard let json = try Store.readJSON(url) else { throw Invalid() }
        return json
    }

    static func number(_ json: JSON, _ key: String, _ fallback: Double = 0) -> Double {
        guard let value = json[key]?.double, value.isFinite, value >= 0 else { return fallback }
        return value
    }

    /// ModelMemory.ConfigContext: text_config first, then the usual context keys.
    public static func configContext(_ json: JSON) -> Int? {
        guard json.pairs != nil else { return nil }
        let config = json["text_config"]?.pairs != nil ? json["text_config"]! : json
        for key in ["max_position_embeddings", "n_positions", "n_ctx", "model_max_length"] {
            if case let .int(value)? = config[key], value >= 64, value <= Int(Int32.max) { return value }
        }
        return nil
    }

    static func transformers(_ folder: URL, quantized: Bool) throws -> ModelMemoryProfile {
        let c = try readJSON(folder.appendingPathComponent("config.json"), max: 1024 * 1024)
        let declared = configContext(c)
        func unavailable(_ why: String) -> ModelMemoryProfile {
            var profile = unknown(why); profile.maxContext = declared ?? 4096; profile.contextDeclared = declared != nil; return profile
        }
        let family = c["model_type"]?.string ?? ""
        if ["t5", "bart", "qwen3_moe", "mixtral"].contains(family) { return unavailable("Encoder-decoder and expert-model peaks need a runtime-specific estimate.") }
        var weights = 0.0
        var budget = Int64(headerLimit)
        var files: [String]
        let index = folder.appendingPathComponent("model.safetensors.index.json")
        if FileManager.default.fileExists(atPath: index.path) {
            let doc = try readJSON(index, max: 4 * 1024 * 1024)
            guard let map = doc["weight_map"]?.pairs else { throw Invalid() }
            var seen = Set<String>(); files = []
            for (_, value) in map { guard let name = value.string else { throw Invalid() }; if seen.insert(name).inserted { files.append(name) }; if files.count > 256 { break } }
        } else { files = ["model.safetensors"] }
        guard !files.isEmpty, files.count <= 256 else { throw Invalid() }
        for file in files {
            guard file == (file as NSString).lastPathComponent, file.lowercased().hasSuffix(".safetensors") else { throw Invalid() }
            let handle = try FileHandle(forReadingFrom: folder.appendingPathComponent(file))
            defer { try? handle.close() }
            let length = Int64(try handle.seekToEnd())
            try handle.seek(toOffset: 0)
            guard let head = try handle.read(upToCount: 8), head.count == 8 else { throw Invalid() }
            let size = head.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian
            guard size > 0, size <= UInt64(budget), Int64(size) <= max(0, length - 8) else { throw Invalid() }
            budget -= Int64(size)
            guard let text = try handle.read(upToCount: Int(size)), text.count == Int(size) else { throw Invalid() }
            guard let header = try JSONParser.parse(data: text).pairs else { throw Invalid() }
            for (name, tensor) in header where name != "__metadata__" {
                guard let shape = tensor["shape"]?.array, shape.count <= 8 else { throw Invalid() }
                var elements = 1.0
                for dimension in shape { guard let n = dimension.int, n >= 0, n <= 1_000_000_000 else { throw Invalid() }; elements *= Double(n) }
                let dtype = tensor["dtype"]?.string ?? ""
                guard let offsets = tensor["data_offsets"]?.array, offsets.count == 2, let begin = offsets[0].int, let end = offsets[1].int,
                      begin >= 0, end >= begin, Int64(end) <= length - 8 - Int64(size), elements.isFinite else { throw Invalid() }
                if ["F16", "BF16", "F32", "F64"].contains(dtype) { weights += elements * 2 }
                else if ["I64", "I32", "I16", "I8", "U8", "U16", "U32", "U64", "BOOL"].contains(dtype) { weights += Double(end - begin) }
                else { throw Invalid() }
            }
        }
        guard weights > 0, weights <= 1e15 else { throw Invalid() }
        let layers = number(c, "num_hidden_layers", number(c, "n_layer")), heads = number(c, "num_attention_heads", number(c, "n_head"))
        let hidden = number(c, "hidden_size", number(c, "n_embd"))
        let kvHeads = number(c, "num_key_value_heads", heads), headDim = number(c, "head_dim", heads > 0 ? hidden / heads : 0)
        let capacity = declared ?? 4096
        if layers <= 0 || layers > 1000 || heads <= 0 || heads > 1024 || kvHeads <= 0 || kvHeads > heads || headDim <= 0 || headDim > 8192 ||
            hidden <= 0 || hidden > 1_000_000 || number(c, "vocab_size") > 1_000_000 || number(c, "intermediate_size") > 10_000_000 ||
            [layers, heads, kvHeads, headDim, hidden].contains(where: { $0 != $0.rounded(.down) }) {
            return unavailable("Attention geometry is missing or outside the supported estimate.")
        }
        var workspace = gib * 0.75
        if quantized { workspace += max(hidden * number(c, "intermediate_size", hidden * 4) * 4, gib * 0.25) }
        return ModelMemoryProfile(weightBytes: weights, kvBytesPerToken: 2 * layers * kvHeads * headDim * 2, workspaceBytes: workspace, maxContext: capacity,
                                  basis: "Tensor headers, FP16/BF16 activations and full-context KV cache" + (quantized ? "; packed weights plus temporary dequantization" : ""),
                                  workspacePerToken: hidden * 12 + number(c, "vocab_size") * 4, contextDeclared: declared != nil)
    }

    /// The declared context of a GGUF from its first bytes (a ranged read of the header), or nil.
    public static func ggufContext(_ prefix: Data) -> Int? {
        guard let profile = try? gguf(prefix, length: Int64(prefix.count), contextOnly: true) else { return nil }
        return profile.contextDeclared ? profile.maxContext : nil
    }

    enum Value { case int(Int64), uint(UInt64), double(Double), bool(Bool), text(String), array([Value]?) }

    struct Reader {
        let data: Data
        let length: Int64
        var position = 0
        mutating func bound() throws { if position > ModelMemory.headerLimit || Int64(position) > length || position > data.count { throw Invalid() } }
        mutating func bytes(_ count: Int) throws -> Data {
            guard count >= 0, position + count <= data.count else { throw Invalid() }
            defer { position += count }
            return data.subdata(in: (data.startIndex + position)..<(data.startIndex + position + count))
        }
        mutating func le<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
            let chunk = try bytes(MemoryLayout<T>.size)
            return chunk.withUnsafeBytes { $0.loadUnaligned(as: T.self) }.littleEndian
        }
    }

    static func gguf(_ data: Data, length: Int64, contextOnly: Bool) throws -> ModelMemoryProfile {
        var r = Reader(data: data, length: length)
        guard try r.le(UInt32.self) == 0x46554747, [2, 3].contains(try r.le(UInt32.self)) else { throw Invalid() }
        let tensors = try r.le(UInt64.self), count = try r.le(UInt64.self)
        guard tensors > 0, tensors <= 200_000, count <= 100_000 else { throw Invalid() }
        var values: [String: Value] = [:]
        func text(_ keep: Bool) throws -> String {
            try r.bound()
            let size = try r.le(UInt64.self)
            guard size <= UInt64(min(Int64(headerLimit), length - Int64(r.position))) else { throw Invalid() }
            if keep && size <= 1024 { return String(decoding: try r.bytes(Int(size)), as: UTF8.self) }
            r.position += Int(size)
            try r.bound()
            return ""
        }
        func value(_ type: UInt32, _ keep: Bool, _ keepArray: Bool = false) throws -> Value {
            try r.bound()
            if type == 8 { return .text(try text(keep)) }
            if type == 9 {
                let element = try r.le(UInt32.self), size = try r.le(UInt64.self)
                guard element != 9, size <= 1_000_000 else { throw Invalid() }
                let keepEntries = keepArray && size <= 1000 && [0, 1, 2, 3, 4, 5, 7, 10, 11].contains(element)
                var entries: [Value] = []
                for _ in 0..<size { let entry = try value(element, false); if keepEntries { entries.append(entry) } }
                return .array(keepEntries ? entries : nil)
            }
            let v: Value
            switch type {
            case 0: v = .uint(UInt64(try r.le(UInt8.self)))
            case 1: v = .int(Int64(try r.le(Int8.self)))
            case 2: v = .uint(UInt64(try r.le(UInt16.self)))
            case 3: v = .int(Int64(try r.le(Int16.self)))
            case 4: v = .uint(UInt64(try r.le(UInt32.self)))
            case 5: v = .int(Int64(try r.le(Int32.self)))
            case 6: v = .double(Double(Float(bitPattern: try r.le(UInt32.self))))
            case 7: v = .bool(try r.le(UInt8.self) != 0)
            case 10: v = .uint(try r.le(UInt64.self))
            case 11: v = .int(try r.le(Int64.self))
            case 12: v = .double(Double(bitPattern: try r.le(UInt64.self)))
            default: throw Invalid()
            }
            try r.bound()
            return v
        }
        for _ in 0..<count {
            let key = try text(true)
            let type = try r.le(UInt32.self)
            let inkling = key.hasPrefix("inkling2_loop.")
            let keep = key == "general.architecture" || key.hasSuffix(".block_count") || key.hasSuffix(".embedding_length") || key.contains(".attention.head_count") ||
                key.hasSuffix(".attention.key_length") || key.hasSuffix(".attention.value_length") || key.hasSuffix(".context_length") || key.contains(".ssm.") ||
                key.hasSuffix(".full_attention_interval") || key.hasSuffix(".nextn_predict_layers") || key.hasSuffix(".attention.recurrent_layers") || inkling
            let keepArray = inkling && (key.hasSuffix(".attention.head_count_kv") || key.hasSuffix(".attention.sliding_window_pattern"))
            let v = try value(type, keep, keepArray)
            if keep { values[key] = v }
            if contextOnly, case let .text(family)? = values["general.architecture"], values[family + ".context_length"] != nil { break }
        }
        func double(_ v: Value?) -> Double? {
            switch v {
            case let .int(n)?: return Double(n)
            case let .uint(n)?: return Double(n)
            case let .double(n)?: return n
            default: return nil
            }
        }
        var architecture = ""
        if case let .text(name)? = values["general.architecture"] { architecture = name }
        let declaredValue = double(values[architecture + ".context_length"])
        let contextDeclared = declaredValue.map { $0.isFinite && $0 >= 64 } ?? false
        let capacity = contextDeclared ? Int(min(max(declaredValue!, 64), Double(Int32.max))) : 4096
        func unavailable(_ why: String) -> ModelMemoryProfile {
            var profile = unknown(why); profile.maxContext = capacity; profile.contextDeclared = contextDeclared; return profile
        }
        if contextOnly { return unavailable("Only context metadata was read.") }
        let supported = ["inkling2_loop", "qwen35", "llama", "qwen2", "qwen3", "gemma", "gemma2", "gemma3", "phi2", "phi3", "mistral", "gptneox", "gpt2"]
        guard supported.contains(architecture) else { return unavailable("This GGUF architecture needs a runtime-specific memory estimate.") }
        func n(_ key: String, _ fallback: Double = 0) -> Double {
            guard let value = double(values[architecture + "." + key]), value.isFinite, value > 0 else { return fallback }
            return value
        }
        if architecture == "inkling2_loop" {
            return inkling(values, weights: Double(length), capacity: capacity, declared: contextDeclared)
                ?? unavailable("The Inkling GGUF is missing usable loop or sliding-window metadata.")
        }
        let layers = n("block_count"), heads = n("attention.head_count"), kvHeads = n("attention.head_count_kv", heads), hidden = n("embedding_length")
        let keyLength = n("attention.key_length", heads > 0 ? hidden / heads : 0), valueLength = n("attention.value_length", keyLength)
        if layers <= 0 || layers > 1000 || kvHeads <= 0 || kvHeads > 1024 || keyLength <= 0 || keyLength > 8192 || valueLength <= 0 || valueLength > 8192 {
            return unavailable("GGUF attention metadata is insufficient for a fit estimate.")
        }
        if architecture == "qwen35" {
            if values["qwen35.attention.recurrent_layers"] != nil { return unavailable("Custom recurrent-layer maps need a dedicated estimate.") }
            let mtp = n("nextn_predict_layers"), trunk = layers - mtp, interval = n("full_attention_interval")
            let state = n("ssm.state_size"), inner = n("ssm.inner_size"), groups = n("ssm.group_count"), kernel = n("ssm.conv_kernel"), rank = n("ssm.time_step_rank")
            let geometry = [layers, mtp, trunk, interval, state, inner, groups, kernel, rank]
            if geometry.contains(where: { $0 != $0.rounded(.down) }) || mtp > 8 || trunk <= 0 || interval < 1 || interval > trunk || state <= 0 || state > 4096 ||
                inner <= 0 || inner > 1_000_000 || groups <= 0 || groups > 1024 || kernel < 1 || kernel > 64 || rank <= 0 || rank > 1024 || inner != state * rank {
                return unavailable("Qwen hybrid metadata is missing or outside the supported estimate.")
            }
            let attention = (trunk / interval).rounded(.down), recurrent = trunk - attention
            let stateBytes = recurrent * (state * inner + (kernel - 1) * (inner + 2 * groups * state)) * 4 * 2
            return ModelMemoryProfile(weightBytes: Double(length), kvBytesPerToken: (attention + mtp) * kvHeads * (keyLength + valueLength) * 2,
                                      workspaceBytes: gib * 0.75 + stateBytes, maxContext: capacity,
                                      basis: String(format: "Qwen hybrid: %.0f full-attention + %.0f recurrent layers; %.0f optional prediction blocks budgeted conservatively. FP16 KV + two FP32 recurrent-state allowances; one slot, no speculative decoding", attention, recurrent, mtp),
                                      contextDeclared: contextDeclared)
        }
        return ModelMemoryProfile(weightBytes: Double(length), kvBytesPerToken: layers * kvHeads * (keyLength + valueLength) * 2, workspaceBytes: gib * 0.75,
                                  maxContext: capacity, basis: "GGUF file size, FP16 KV cache and bounded prompt batching", contextDeclared: contextDeclared)
    }

    static func inkling(_ values: [String: Value], weights: Double, capacity: Int, declared: Bool) -> ModelMemoryProfile? {
        func field(_ key: String) -> Value? { values["inkling2_loop." + key] }
        func integer(_ v: Value?) -> Int {
            switch v {
            case let .int(n)? where n >= Int64(Int32.min) && n <= Int64(Int32.max): return Int(n)
            case let .uint(n)? where n <= UInt64(Int32.max): return Int(n)
            default: return -1
            }
        }
        let layers = integer(field("block_count"))
        let start = integer(field("loop.start")), end = integer(field("loop.end")), passes = integer(field("loop.count"))
        let window = integer(field("attention.sliding_window"))
        let key = integer(field("attention.key_length")), value = integer(field("attention.value_length"))
        var slidingKey = integer(field("attention.key_length_swa")), slidingValue = integer(field("attention.value_length_swa"))
        if slidingKey == -1 { slidingKey = key }
        if slidingValue == -1 { slidingValue = value }
        let inner = integer(field("embedding_length")), conv = integer(field("shortconv.l_cache"))
        guard (1...1000).contains(layers), start >= 0, end > start, end <= layers, (1...16).contains(passes), (1...131072).contains(window),
              [key, value, slidingKey, slidingValue].allSatisfy({ (1...8192).contains($0) }), (1...65536).contains(inner), (1...256).contains(conv),
              case let .array(pattern?)? = field("attention.sliding_window_pattern"), pattern.count == layers else { return nil }
        let heads = field("attention.head_count_kv")
        var perLayer: [Value]?
        if case let .array(entries)? = heads { guard let entries, entries.count == layers else { return nil }; perLayer = entries }
        var globalBytes = 0.0, slidingBytes = 0.0, globalVisits = 0, slidingVisits = 0
        for layer in 0..<layers {
            guard case let .bool(sliding) = pattern[layer] else { return nil }
            let kvHeads = integer(perLayer.map { $0[layer] } ?? heads)
            guard (1...1024).contains(kvHeads) else { return nil }
            let visits = layer >= start && layer < end ? passes : 1
            if sliding { slidingBytes += 2.0 * Double(visits * kvHeads * (slidingKey + slidingValue)); slidingVisits += visits }
            else { globalBytes += 2.0 * Double(visits * kvHeads * (key + value)); globalVisits += visits }
        }
        let microBatch = 128, alignment = 256
        let slidingCapacity = (window + microBatch + alignment - 1) / alignment * alignment
        let convolution = Double(globalVisits + slidingVisits) * Double(inner) * Double(conv) * 4 * 2
        return ModelMemoryProfile(weightBytes: weights, kvBytesPerToken: globalBytes, workspaceBytes: gib + convolution, maxContext: capacity,
                                  basis: "Inkling loop: \(globalVisits) full-context and \(slidingVisits) sliding-window KV caches, FP16",
                                  contextDeclared: declared, slidingKvBytesPerToken: slidingBytes, slidingKvCapacity: slidingCapacity, contextAlignment: alignment)
    }

    static func vramRange(_ profile: ModelMemoryProfile, _ context: Int) -> (low: Double, high: Double) {
        let tokens = min(context, profile.maxContext)
        let alignment = profile.contextAlignment
        let allocated = Double((Int64(tokens) + Int64(alignment) - 1) / Int64(alignment) * Int64(alignment))
        let cache = profile.kvBytesPerToken * allocated + profile.slidingKvBytesPerToken * min(allocated, Double(profile.slidingKvCapacity))
        let workspace = profile.workspaceBytes + profile.workspacePerToken * allocated
        return ((profile.weightBytes + cache + workspace) / gib, (profile.weightBytes * 1.12 + cache * 1.15 + workspace * 1.5) / gib)
    }

    static func gpuBudget(_ sample: GpuSample?, _ now: Date) -> (free: Double, reserve: Double, state: String?, detail: String) {
        guard let sample, sample.error == nil, now.timeIntervalSince(sample.at) <= 15 else { return (0, 0, "Waiting for GPU reading", "A fresh driver reading is needed.") }
        if sample.adapters.count != 1 || (!sample.matchedServingDevice && !(ProcessInfo.processInfo.environment["CUDA_VISIBLE_DEVICES"] ?? "").isEmpty) {
            return (0, 0, "Estimate unavailable", "The serving GPU could not be matched to a single driver reading.")
        }
        let gpu = sample.adapters[0]
        guard let free = gpu.freeMiB, let total = gpu.totalMiB, free.isFinite, total.isFinite, total > 0, free >= 0, free <= total else {
            return (0, 0, "GPU memory unavailable", "The driver did not report usable free memory.")
        }
        return (free / 1024, max(0.5, total / 1024 * 0.05), nil, "")
    }

    public static func assess(_ profile: ModelMemoryProfile?, _ sample: GpuSample?, context: Int, now: Date = Date()) -> ModelFit {
        guard let profile else { return ModelFit(state: "Estimate unavailable", detail: "Scan the library to read model metadata.", lowGiB: nil, highGiB: nil) }
        if let why = profile.unknown { return ModelFit(state: "Estimate unavailable", detail: why, lowGiB: nil, highGiB: nil) }
        let (low, high) = vramRange(profile, context)
        let tokens = min(context, profile.maxContext)
        let range = String(format: "Estimated %.1f–%.1f GiB at %@ context tokens.", low, high, AddDatasetSession.n(tokens))
        let (free, reserve, state, detail) = gpuBudget(sample, now)
        if let state { return ModelFit(state: state, detail: range + " " + detail, lowGiB: low, highGiB: high) }
        let fit = high + reserve <= free ? "Likely fits" : low + reserve <= free ? "Tight fit" : "Too large for available VRAM"
        return ModelFit(state: fit, detail: range + String(format: " %.1f GiB free with %.1f GiB kept spare.", free, reserve), lowGiB: low, highGiB: high)
    }

    public static func estimateGpuContext(_ profile: ModelMemoryProfile?, _ sample: GpuSample?, now: Date = Date()) -> GpuContextFit {
        guard let profile else { return GpuContextFit(tokens: nil, detail: "Scan the library to read model metadata.") }
        if let why = profile.unknown { return GpuContextFit(tokens: nil, detail: why) }
        let (free, reserve, state, detail) = gpuBudget(sample, now)
        if state != nil { return GpuContextFit(tokens: nil, detail: detail) }
        if profile.maxContext < 64 || vramRange(profile, 64).high + reserve > free {
            return GpuContextFit(tokens: 0, detail: String(format: "No context fits the conservative budget with %.1f GiB free.", free))
        }
        if !profile.contextDeclared { return GpuContextFit(tokens: nil, detail: "This file does not declare a model context limit.") }
        var low = 64, high = profile.maxContext
        while low < high {
            let middle = low + Int((Int64(high) - Int64(low) + 1) / 2)
            if vramRange(profile, middle).high + reserve <= free { low = middle } else { high = middle - 1 }
        }
        let tokens = low == profile.maxContext ? low : low >= 1024 ? low / 1024 * 1024 : low / 64 * 64
        return GpuContextFit(tokens: tokens, detail: String(format: "%.1f GiB free with %.1f GiB kept spare.", free, reserve))
    }
}
