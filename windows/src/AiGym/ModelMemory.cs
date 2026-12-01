using System.Text;
using System.Text.Json;

namespace AiGym;

public sealed record ModelLaunchOptions(int ContextTokens=2048)
{
    public void Validate(){if(ContextTokens < 64)throw new ArgumentException("Choose a whole context window of at least 64 tokens, within the model's declared capacity.");}
}
public sealed record ModelMemoryProfile(double WeightBytes,double KvBytesPerToken,double WorkspaceBytes,int MaxContext,string Basis,string? Unknown=null,double WorkspacePerToken=0,bool ContextDeclared=true,
    double SlidingKvBytesPerToken=0,int SlidingKvCapacity=0,int ContextAlignment=1);
public sealed record ModelFit(string State,string Detail,double? LowGiB=null,double? HighGiB=null)
{
    public string Summary=>LowGiB.HasValue?$"{State} · {LowGiB:0.0}–{HighGiB:0.0} GiB estimated":State;
}
public sealed record GpuContextFit(int? Tokens, string Detail);

/// <summary>Bounded, metadata-only estimates for the actual single-request serving routes. Never reads tensor payloads.</summary>
public static class ModelMemory
{
    public static int AutomaticContext(int? limit) => Math.Clamp(limit ?? 2048, 64, 2048);

    public static int[] ContextChoices(int? limit, int? recommended = null)
    {
        if (limit is not >= 64) return [0];
        int[] presets = [1024, 2048, 4096, 8192, 16384, 32768, 65536, 131072, 262144, 524288];
        return new[] { 0 }.Concat(presets.Where(value => value <= limit))
            .Append(limit.Value).Concat(recommended is >= 64 && recommended <= limit ? [recommended.Value] : [])
            .Distinct().Order().ToArray();
    }

    const double GiB=1073741824;
    const long HeaderLimit=16*1024*1024;
    public static ModelMemoryProfile Read(LocalModel model,CancellationToken ct=default)
    {
        try
        {
            ct.ThrowIfCancellationRequested();
            if(!model.Launchable)return Unknown("This file has no managed serving adapter.");
            if(model.Format=="GGUF")return ReadGguf(model.Path,ct);
            using var config=ReadJson(Path.Combine(model.Path,"config.json"),1024*1024);
            var c = config.RootElement;
            var declared = ConfigContext(c);
            ModelMemoryProfile Unavailable(string why) => Unknown(why) with { MaxContext = declared ?? 4096, ContextDeclared = declared != null };
            var family = String(c, "model_type");
            if (family is "t5" or "bart" or "qwen3_moe" or "mixtral") return Unavailable("Encoder-decoder and expert-model peaks need a runtime-specific estimate.");
            double weights=0;long headerBudget=HeaderLimit;
            string[] files;
            var index=Path.Combine(model.Path,"model.safetensors.index.json");
            if(File.Exists(index)) {using var doc=ReadJson(index,4*1024*1024);files=doc.RootElement.GetProperty("weight_map").EnumerateObject().Select(x=>x.Value.GetString()!).Distinct().Take(257).ToArray();}
            else files=["model.safetensors"];
            if(files.Length is 0 or >256)throw new InvalidDataException();
            const int floatBytes=2;
            foreach(var file in files)
            {
                ct.ThrowIfCancellationRequested();
                if(file!=Path.GetFileName(file) || !file.EndsWith(".safetensors",StringComparison.OrdinalIgnoreCase))throw new InvalidDataException();
                using var input=File.OpenRead(Path.Combine(model.Path,file));using var reader=new BinaryReader(input);
                var size=reader.ReadUInt64();if(size==0 || size>(ulong)headerBudget || size>(ulong)Math.Max(0,input.Length-8))throw new InvalidDataException();
                headerBudget-=(long)size;using var doc=JsonDocument.Parse(reader.ReadBytes((int)size));
                foreach(var tensor in doc.RootElement.EnumerateObject())
                {
                    if(tensor.Name=="__metadata__")continue;
                    var t=tensor.Value;var shape=t.GetProperty("shape");double elements=1;
                    if(shape.GetArrayLength()>8)throw new InvalidDataException();
                    foreach(var dimension in shape.EnumerateArray()){var n=dimension.GetInt64();if(n<0 || n>1_000_000_000)throw new InvalidDataException();elements*=n;}
                    var dtype=String(t,"dtype");var offsets=t.GetProperty("data_offsets");var begin=offsets[0].GetInt64();var end=offsets[1].GetInt64();
                    if(begin<0 || end<begin || end>input.Length-8-(long)size || !double.IsFinite(elements))throw new InvalidDataException();
                    if(dtype is "F16" or "BF16" or "F32" or "F64")weights+=elements*floatBytes;
                    else if(dtype is "I64" or "I32" or "I16" or "I8" or "U8" or "U16" or "U32" or "U64" or "BOOL")weights+=end-begin;
                    else throw new InvalidDataException();
                }
            }
            if(weights<=0 || weights>1e15)throw new InvalidDataException();
            var layers=Number(c,"num_hidden_layers",Number(c,"n_layer"));var heads=Number(c,"num_attention_heads",Number(c,"n_head"));var hidden=Number(c,"hidden_size",Number(c,"n_embd"));
            var kvHeads=Number(c,"num_key_value_heads",heads);var headDim=Number(c,"head_dim",heads>0?hidden/heads:0);
            int capacity = declared ?? 4096;
            if(layers<=0 || layers>1000 || heads<=0 || heads>1024 || kvHeads<=0 || kvHeads>heads || headDim<=0 || headDim>8192 || hidden<=0 || hidden>1_000_000 || Number(c,"vocab_size")>1_000_000 || Number(c,"intermediate_size")>10_000_000 || new[]{layers,heads,kvHeads,headDim,hidden}.Any(x=>x!=Math.Floor(x)))return Unavailable("Attention geometry is missing or outside the supported estimate.");
            var workspace=GiB*.75;
            if(ModelAdapters.IsQuantized(model))workspace+=Math.Max(hidden*Number(c,"intermediate_size",hidden*4)*4,GiB*.25);
            return new(weights,2*layers*kvHeads*headDim*2,workspace,capacity,"Tensor headers, FP16/BF16 activations and full-context KV cache"+(ModelAdapters.IsQuantized(model)?"; packed weights plus temporary dequantization":""),WorkspacePerToken:hidden*12+Number(c,"vocab_size")*4,ContextDeclared:declared != null);
        }
        catch(Exception e) when(e is IOException or InvalidDataException or UnauthorizedAccessException or JsonException or InvalidOperationException or KeyNotFoundException or ArgumentException or OverflowException){return Unknown("Model metadata could not be read safely. Check files and compatibility; no fit claim is made.");}
    }
    static ModelMemoryProfile Unknown(string why)=>new(0,0,0,4096,"",why,ContextDeclared:false);
    static JsonDocument ReadJson(string file,long max){using var stream=File.OpenRead(file);if(stream.Length>max)throw new InvalidDataException();return JsonDocument.Parse(stream);}
    static double Number(JsonElement value,string key,double fallback=0)=>value.TryGetProperty(key,out var n)&&n.ValueKind==JsonValueKind.Number&&n.TryGetDouble(out var d)&&double.IsFinite(d)&&d>=0?d:fallback;
    static string String(JsonElement value,string key)=>value.TryGetProperty(key,out var s)&&s.ValueKind==JsonValueKind.String?s.GetString()!:"";

    public static int? ConfigContext(JsonElement config)
    {
        if (config.ValueKind != JsonValueKind.Object) return null;
        if (config.TryGetProperty("text_config", out var text) && text.ValueKind == JsonValueKind.Object) config = text;
        foreach (string key in new[] { "max_position_embeddings", "n_positions", "n_ctx", "model_max_length" })
            if (config.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.Number &&
                value.TryGetInt32(out int context) && context >= 64) return context;
        return null;
    }

    public static int? GgufContext(Stream prefix, CancellationToken ct)
    {
        var info = ReadGguf(prefix, ct, contextOnly: true);
        return info.ContextDeclared ? info.MaxContext : null;
    }

    static ModelMemoryProfile ReadGguf(string file, CancellationToken ct)
    {
        using var input = File.OpenRead(file);
        return ReadGguf(input, ct, contextOnly: false);
    }

    static ModelMemoryProfile ReadGguf(Stream input, CancellationToken ct, bool contextOnly)
    {
        using var reader = new BinaryReader(input, Encoding.UTF8, leaveOpen: true);
        if(reader.ReadUInt32()!=0x46554747 || reader.ReadUInt32() is not (2 or 3))throw new InvalidDataException();
        var tensors=reader.ReadUInt64();var count=reader.ReadUInt64();if(tensors==0 || tensors>200_000 || count>100_000)throw new InvalidDataException();
        var values=new Dictionary<string,object>();
        void Bound(){ct.ThrowIfCancellationRequested();if(input.Position>HeaderLimit || input.Position>input.Length)throw new InvalidDataException();}
        string Text(bool keep){Bound();var size=reader.ReadUInt64();if(size>(ulong)Math.Min(HeaderLimit,input.Length-input.Position))throw new InvalidDataException();if(keep&&size<=1024)return Encoding.UTF8.GetString(reader.ReadBytes((int)size));input.Seek((long)size,SeekOrigin.Current);Bound();return "";}
        object? Value(uint type,bool keep,bool keepArray=false)
        {
            Bound();if(type==8)return Text(keep);
            if(type==9)
            {
                var element=reader.ReadUInt32();
                var length=reader.ReadUInt64();
                if(element==9 || length>1_000_000)throw new InvalidDataException();
                var entries = keepArray && length <= 1000 && (element is 0 or 1 or 2 or 3 or 4 or 5 or 7 or 10 or 11) ? new object[(int)length] : null;
                for (ulong j = 0; j < length; j++)
                {
                    var entry = Value(element, false);
                    if (entries != null) entries[(int)j] = entry!;
                }
                return entries;
            }
            object v=type switch{0=>reader.ReadByte(),1=>reader.ReadSByte(),2=>reader.ReadUInt16(),3=>reader.ReadInt16(),4=>reader.ReadUInt32(),5=>reader.ReadInt32(),6=>reader.ReadSingle(),7=>reader.ReadBoolean(),10=>reader.ReadUInt64(),11=>reader.ReadInt64(),12=>reader.ReadDouble(),_=>throw new InvalidDataException()};Bound();return v;
        }
        for(ulong i=0;i<count;i++){
            var key=Text(true);var type=reader.ReadUInt32();
            bool inkling = key.StartsWith("inkling2_loop.", StringComparison.Ordinal);
            bool keep = key=="general.architecture" || key.EndsWith(".block_count") || key.EndsWith(".embedding_length") || key.Contains(".attention.head_count") || key.EndsWith(".attention.key_length") || key.EndsWith(".attention.value_length") || key.EndsWith(".context_length") || key.Contains(".ssm.") || key.EndsWith(".full_attention_interval") || key.EndsWith(".nextn_predict_layers") || key.EndsWith(".attention.recurrent_layers") || inkling;
            bool keepArray = inkling && (key.EndsWith(".attention.head_count_kv") || key.EndsWith(".attention.sliding_window_pattern"));
            var value=Value(type,keep,keepArray);
            if(keep)values[key]=value??"unsupported array";
            if (contextOnly && values.GetValueOrDefault("general.architecture") is string family && values.ContainsKey(family + ".context_length")) break;
        }
        var architecture=values.GetValueOrDefault("general.architecture") as string??"";
        bool contextDeclared=values.TryGetValue(architecture+".context_length",out var declared)&&declared is not string and not bool&&double.IsFinite(Convert.ToDouble(declared))&&Convert.ToDouble(declared)>=64;
        int capacity=contextDeclared?(int)Math.Clamp(Convert.ToDouble(declared),64,int.MaxValue):4096;
        ModelMemoryProfile Unavailable(string why)=>Unknown(why) with {MaxContext=capacity,ContextDeclared=contextDeclared};
        if (contextOnly) return Unavailable("Only context metadata was read.");
        if(architecture is not ("inkling2_loop" or "qwen35" or "llama" or "qwen2" or "qwen3" or "gemma" or "gemma2" or "gemma3" or "phi2" or "phi3" or "mistral" or "gptneox" or "gpt2"))return Unavailable("This GGUF architecture needs a runtime-specific memory estimate.");
        double N(string key,double fallback=0){var v=values.GetValueOrDefault(architecture+"."+key);if(v==null || v is string or bool or object[])return fallback;var n=Convert.ToDouble(v);return double.IsFinite(n)&&n>0?n:fallback;}
        if (architecture == "inkling2_loop")
            return ReadInklingCache(values, input.Length, capacity, contextDeclared)
                ?? Unavailable("The Inkling GGUF is missing usable loop or sliding-window metadata.");
        var layers=N("block_count");var heads=N("attention.head_count");var kvHeads=N("attention.head_count_kv",heads);var hidden=N("embedding_length");
        var keyLength=N("attention.key_length",heads>0?hidden/heads:0);var valueLength=N("attention.value_length",keyLength);
        if(layers<=0 || layers>1000 || kvHeads<=0 || kvHeads>1024 || keyLength<=0 || keyLength>8192 || valueLength<=0 || valueLength>8192)return Unavailable("GGUF attention metadata is insufficient for a fit estimate.");
        if(architecture=="qwen35")
        {
            // One request/slot, no speculative decoder. Include a second FP32 state allowance.
            if(values.ContainsKey("qwen35.attention.recurrent_layers"))return Unavailable("Custom recurrent-layer maps need a dedicated estimate.");
            var mtp=N("nextn_predict_layers");var trunk=layers-mtp;var interval=N("full_attention_interval");
            var state=N("ssm.state_size");var inner=N("ssm.inner_size");var groups=N("ssm.group_count");var kernel=N("ssm.conv_kernel");var rank=N("ssm.time_step_rank");
            var geometry=new[]{layers,mtp,trunk,interval,state,inner,groups,kernel,rank};
            if(geometry.Any(x=>x!=Math.Floor(x)) || mtp>8 || trunk<=0 || interval<1 || interval>trunk || state<=0 || state>4096 || inner<=0 || inner>1_000_000 || groups<=0 || groups>1024 || kernel<1 || kernel>64 || rank<=0 || rank>1024 || inner!=state*rank)return Unavailable("Qwen hybrid metadata is missing or outside the supported estimate.");
            var attention=Math.Floor(trunk/interval);var recurrent=trunk-attention;
            var stateBytes=recurrent*(state*inner+(kernel-1)*(inner+2*groups*state))*4*2;
            return new(input.Length,(attention+mtp)*kvHeads*(keyLength+valueLength)*2,GiB*.75+stateBytes,capacity,$"Qwen hybrid: {attention:0} full-attention + {recurrent:0} recurrent layers; {mtp:0} optional prediction blocks budgeted conservatively. FP16 KV + two FP32 recurrent-state allowances; one slot, no speculative decoding",ContextDeclared:contextDeclared);
        }
        return new(input.Length,layers*kvHeads*(keyLength+valueLength)*2,GiB*.75,capacity,"GGUF file size, FP16 KV cache and bounded prompt batching",ContextDeclared:contextDeclared);
    }

    static ModelMemoryProfile? ReadInklingCache(Dictionary<string,object> values,long weights,int capacity,bool declared)
    {
        object? Field(string key) => values.GetValueOrDefault("inkling2_loop." + key);
        static int Integer(object? value) => value switch
        {
            byte n => n, sbyte n => n, ushort n => n, short n => n,
            uint n when n <= int.MaxValue => (int)n, int n => n,
            ulong n when n <= int.MaxValue => (int)n,
            long n when n is >= int.MinValue and <= int.MaxValue => (int)n,
            _ => -1
        };
        int layers = Integer(Field("block_count"));
        int start = Integer(Field("loop.start")), end = Integer(Field("loop.end")), passes = Integer(Field("loop.count"));
        int window = Integer(Field("attention.sliding_window"));
        int key = Integer(Field("attention.key_length")), value = Integer(Field("attention.value_length"));
        int slidingKey = Integer(Field("attention.key_length_swa")), slidingValue = Integer(Field("attention.value_length_swa"));
        if (slidingKey == -1) slidingKey = key;
        if (slidingValue == -1) slidingValue = value;
        int inner = Integer(Field("embedding_length")), conv = Integer(Field("shortconv.l_cache"));
        if (layers is < 1 or > 1000 || start < 0 || end <= start || end > layers || passes is < 1 or > 16 ||
            window is < 1 or > 131072 || new[] { key, value, slidingKey, slidingValue }.Any(x => x is < 1 or > 8192) ||
            inner is < 1 or > 65536 || conv is < 1 or > 256 ||
            Field("attention.sliding_window_pattern") is not object[] pattern || pattern.Length != layers)
            return null;

        var heads = Field("attention.head_count_kv");
        if (heads is object[] perLayer && perLayer.Length != layers) return null;
        double globalBytes = 0, slidingBytes = 0;
        int globalVisits = 0, slidingVisits = 0;
        for (int layer = 0; layer < layers; layer++)
        {
            if (pattern[layer] is not bool sliding) return null;
            int kvHeads = Integer(heads is object[] entries ? entries[layer] : heads);
            if (kvHeads is < 1 or > 1024) return null;
            int visits = layer >= start && layer < end ? passes : 1;
            if (sliding)
            {
                slidingBytes += 2.0 * visits * kvHeads * (slidingKey + slidingValue);
                slidingVisits += visits;
            }
            else
            {
                globalBytes += 2.0 * visits * kvHeads * (key + value);
                globalVisits += visits;
            }
        }
        // llama.cpp retains an independent cache per visit and pads the sliding window plus one microbatch.
        const int microBatch = 128, cacheAlignment = 256;
        int slidingCapacity = (window + microBatch + cacheAlignment - 1) / cacheAlignment * cacheAlignment;
        double convolution = (double)(globalVisits + slidingVisits) * inner * conv * 4 * 2;
        return new(weights, globalBytes, GiB + convolution, capacity,
            $"Inkling loop: {globalVisits} full-context and {slidingVisits} sliding-window KV caches, FP16",
            ContextDeclared: declared, SlidingKvBytesPerToken: slidingBytes, SlidingKvCapacity: slidingCapacity,
            ContextAlignment: cacheAlignment);
    }
    static (double Low, double High) VramRange(ModelMemoryProfile profile, int context)
    {
        int tokens = Math.Min(context, profile.MaxContext);
        int alignment = profile.ContextAlignment;
        long allocated = ((long)tokens + alignment - 1) / alignment * alignment;
        double cache = profile.KvBytesPerToken * allocated
            + profile.SlidingKvBytesPerToken * Math.Min(allocated, profile.SlidingKvCapacity);
        double workspace = profile.WorkspaceBytes + profile.WorkspacePerToken * allocated;
        return ((profile.WeightBytes + cache + workspace) / GiB,
            (profile.WeightBytes * 1.12 + cache * 1.15 + workspace * 1.5) / GiB);
    }

    static (double Free, double Reserve, string? State, string Detail) GpuBudget(GpuSample? sample, DateTimeOffset now)
    {
        if (sample == null || sample.Error != null || now - sample.At > TimeSpan.FromSeconds(15))
            return (0, 0, "Waiting for GPU reading", "A fresh driver reading is needed.");
        if (sample.Adapters.Length != 1 || (!sample.MatchedServingDevice && !string.IsNullOrEmpty(Environment.GetEnvironmentVariable("CUDA_VISIBLE_DEVICES"))))
            return (0, 0, "Estimate unavailable", "The serving GPU could not be matched to a single driver reading.");
        var gpu = sample.Adapters[0];
        if (gpu.FreeMiB is not double free || gpu.TotalMiB is not double total || !double.IsFinite(free) ||
            !double.IsFinite(total) || total <= 0 || free < 0 || free > total)
            return (0, 0, "GPU memory unavailable", "The driver did not report usable free memory.");
        return (free / 1024, Math.Max(.5, total / 1024 * .05), null, "");
    }

    public static ModelFit Assess(ModelMemoryProfile? profile, GpuSample? sample, int context, DateTimeOffset? now = null)
    {
        if (profile == null) return new("Estimate unavailable", "Scan the library to read model metadata.");
        if (profile.Unknown != null) return new("Estimate unavailable", profile.Unknown);
        var (low, high) = VramRange(profile, context);
        int tokens = Math.Min(context, profile.MaxContext);
        var range = $"Estimated {low:0.0}–{high:0.0} GiB at {tokens:N0} context tokens.";
        var (free, reserve, state, detail) = GpuBudget(sample, now ?? DateTimeOffset.UtcNow);
        if (state != null) return new(state, range + " " + detail, low, high);
        string fit = high + reserve <= free ? "Likely fits" : low + reserve <= free ? "Tight fit" : "Too large for available VRAM";
        return new(fit, $"{range} {free:0.0} GiB free with {reserve:0.0} GiB kept spare.", low, high);
    }

    public static GpuContextFit EstimateGpuContext(ModelMemoryProfile? profile, GpuSample? sample, DateTimeOffset? now = null)
    {
        if (profile == null) return new(null, "Scan the library to read model metadata.");
        if (profile.Unknown != null) return new(null, profile.Unknown);
        var (free, reserve, state, detail) = GpuBudget(sample, now ?? DateTimeOffset.UtcNow);
        if (state != null) return new(null, detail);
        if (profile.MaxContext < 64 || VramRange(profile, 64).High + reserve > free)
            return new(0, $"No context fits the conservative budget with {free:0.0} GiB free.");
        if (!profile.ContextDeclared)
            return new(null, "This file does not declare a model context limit.");

        int low = 64, high = profile.MaxContext;
        // Use the same upper estimate and reserve as the individual fit label.
        while (low < high)
        {
            int middle = low + (int)(((long)high - low + 1) / 2);
            if (VramRange(profile, middle).High + reserve <= free) low = middle;
            else high = middle - 1;
        }
        int tokens = low == profile.MaxContext ? low : low >= 1024 ? low / 1024 * 1024 : low / 64 * 64;
        return new(tokens, $"{free:0.0} GiB free with {reserve:0.0} GiB kept spare.");
    }
}
