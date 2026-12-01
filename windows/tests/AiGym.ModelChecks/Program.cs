using AiGym;
using System.IO.Compression;
using System.Net;
using System.Text;
using System.Text.Json;

var root=Path.Combine(Path.GetFullPath(args[0]),"gym-models-"+Guid.NewGuid());Directory.CreateDirectory(root);
int passed=0;
void Check(bool value,string name){if(!value)throw new Exception(name);Console.WriteLine("PASS "+name);passed++;}
async Task Reject(Func<Task> action,string name){try{await action();}catch(Exception e)when(e is ArgumentException or InvalidDataException or IOException){Check(true,name);return;}throw new Exception("Expected rejection: "+name);}
try{
    Environment.SetEnvironmentVariable("AIGYM_DATA_HOME",root);Check(Store.Root==root,"profile folder override");
    Store.Write("appearance.json",new AppPreferences("Dark"));Check(Store.Read<AppPreferences>("appearance.json")?.Theme=="Dark","profile persistence");
    File.WriteAllText(Path.Combine(root,"appearance.json"),"{\"Theme\":\"Dark\"}");
    Check(Store.Read<AppPreferences>("appearance.json") is { Theme: "Dark", Palette: "Studio" },"existing profile inherits the Studio palette");
    Check(ModelMemory.ContextChoices(null).SequenceEqual([0]),"unknown model context offers Auto");
    Check(ModelMemory.ContextChoices(6000, 3072).SequenceEqual([0,1024,2048,3072,4096,6000]),"model context presets include the exact limit and fit recommendation");
    Check(ModelMemory.AutomaticContext(512) == 512 && ModelMemory.AutomaticContext(null) == 2048,"automatic launch context honors small limits");
    using (var config = JsonDocument.Parse("""{"text_config":{"max_position_embeddings":16384}}"""))
        Check(ModelMemory.ConfigContext(config.RootElement) == 16384,"nested model config keeps its declared context");
    using (var config = JsonDocument.Parse("""{"text_config":{"model_max_length":1048576}}"""))
        Check(ModelMemory.ConfigContext(config.RootElement) == 1048576,"Inkling text config exposes the million-token model limit");
    var quantized=Path.Combine(root,"runtimes","quantized-text");Directory.CreateDirectory(Path.Combine(quantized,"Scripts"));File.WriteAllText(QuantizedRuntime.ManagedPython,"");
    bool noMarker=QuantizedRuntime.IsPrepared;File.WriteAllText(Path.Combine(quantized,QuantizedRuntime.LegacyMarker),"{\"ready\":true}");bool legacy=QuantizedRuntime.IsPrepared;
    File.WriteAllText(Path.Combine(quantized,QuantizedRuntime.Marker),"{}");bool unfinished=QuantizedRuntime.IsPrepared;File.WriteAllText(Path.Combine(quantized,QuantizedRuntime.Marker),"{\"ready\":true}");
    Check(!noMarker&&legacy&&!unfinished&&QuantizedRuntime.IsPrepared,"quantized runtime prepared under the earlier marker name still counts; the current marker wins");
    var weights=Path.Combine(root,"model.gguf");File.WriteAllBytes(weights,"GGUFtest-fixture"u8.ToArray());
    var model=new LocalModel("Fixture",weights,"Fixture","GGUF","Chat",16,"Supported GGUF");
    var nvidia = new GraphicsAdapter("NVIDIA GeForce RTX 5090 Laptop GPU", 0x10de, 24UL << 30);
    var amd = new GraphicsAdapter("AMD Radeon RX 7900 XTX", 0x1002, 24UL << 30);
    var intel = new GraphicsAdapter("Intel(R) Graphics", 0x8086, 128UL << 20);
    Check(ManagedPythonRuntime.Backend(amd) == ManagedPythonRuntime.Rocm &&
        ManagedPythonRuntime.Backend(intel) == ManagedPythonRuntime.Xpu &&
        ManagedPythonRuntime.For(ManagedPythonRuntime.Rocm, gpu: amd).Torch.Contains("device-gfx1100") &&
        ManagedPythonRuntime.For(ManagedPythonRuntime.Backend(nvidia)!, new Version(595, 71)).Id == "cu130-2141" &&
        ManagedPythonRuntime.For(ManagedPythonRuntime.Backend(nvidia)!, new Version(555, 85)).Id == "cu128-2110",
        "Python selects ROCm, XPU and the appropriate CUDA package");
    Check(new[] { "cpu", "cuda", "cuda:0", "xpu:0", "rocm:2" }.All(ManagedPythonRuntime.ValidDevice) &&
        new[] { "CPU:0", "cuda:999", "xpu:-1", "rocm:0\n", "vulkan:0" }.All(device => !ManagedPythonRuntime.ValidDevice(device)),
        "Python launch and training accept explicit bounded CPU, CUDA, XPU and ROCm devices");
    Check(GraphicsAdapters.Recommend(nvidia, new Version(595, 71), true) == ManagedLlamaRuntime.Cuda13 &&
        GraphicsAdapters.Recommend(nvidia, new Version(555, 85), true) == ManagedLlamaRuntime.Vulkan &&
        GraphicsAdapters.Recommend(new("NVIDIA GeForce RTX 3080", 0x10de, 10UL << 30), new Version(555, 85), true) == ManagedLlamaRuntime.Cuda12,
        "GPU recommendation accounts for driver generation and avoids CUDA 12.4 on Blackwell");
    Check(GraphicsAdapters.Recommend(amd, null, true) == ManagedLlamaRuntime.Vulkan &&
        GraphicsAdapters.Recommend(intel, null, true) == ManagedLlamaRuntime.Vulkan &&
        GraphicsAdapters.Recommend(new("Other Vulkan GPU", 0x1234, 8UL << 30), null, true) == ManagedLlamaRuntime.Vulkan &&
        GraphicsAdapters.Recommend(intel, null, false) == null,
        "Vulkan covers AMD, Intel and other vendors and requires a system Vulkan loader");
    var runtimeDevices = GraphicsAdapters.ParseLlamaDevices("""
        Available devices:
          Vulkan0: Intel Graphics (37025 MiB, 37025 MiB free)
          Vulkan1: NVIDIA GeForce RTX 5090 Laptop GPU (24137 MiB, 23369 MiB free)
        """);
    Check(GraphicsAdapters.SelectDevice(runtimeDevices, nvidia, ManagedLlamaRuntime.Vulkan)?.Id == "Vulkan1" &&
        GraphicsAdapters.SelectDevice(runtimeDevices, intel, ManagedLlamaRuntime.Vulkan)?.Id == "Vulkan0" &&
        GraphicsAdapters.SelectDevice(runtimeDevices, amd, ManagedLlamaRuntime.Vulkan) == null &&
        GraphicsAdapters.SelectDevice(runtimeDevices, nvidia, ManagedLlamaRuntime.Cuda13) == null,
        "backend probe binds the selected Windows adapter to the actual llama.cpp device");
    Check(GraphicsAdapters.ReportedBudget(runtimeDevices[0]) == null &&
        GraphicsAdapters.ReportedBudget(runtimeDevices[1])?.Adapters[0].FreeMiB == 23369,
        "Vulkan heap size alone cannot masquerade as current free memory");
    Check(ModelServing.Arguments(model,"fixture",18210,true,root,"manifest",new(4096),"Vulkan1").Contains("Vulkan1") &&
        ManagedLlamaRuntime.DownloadSize(ManagedLlamaRuntime.Vulkan) == 39090288,
        "Vulkan uses the probed device and downloads only its own verified archive");
    var managedSettings = new ModelLibrarySettings([], "", "", false);
    var customSettings = managedSettings with { LlamaServer = Path.Combine(root, "custom", "llama-server.exe") };
    Directory.CreateDirectory(Path.GetDirectoryName(customSettings.LlamaServer)!);
    File.WriteAllText(customSettings.LlamaServer, "");
    Check(ModelServing.HasRuntime(model, customSettings) && customSettings.MergeRuntimeSelection(managedSettings).UsesManagedLlama,
        "legacy paths still resolve as custom and unrelated profile saves keep the current mode");
    string managedRoot = Path.Combine(root, "runtimes", "llama.cpp");
    string cudaFolder = Path.Combine(managedRoot, ManagedLlamaRuntime.Tag + "-" + ManagedLlamaRuntime.Cuda13);
    Directory.CreateDirectory(cudaFolder);
    File.WriteAllText(Path.Combine(cudaFolder, "llama-server.exe"), "");
    Check(!ModelServing.HasRuntime(model, managedSettings), "a partial or unverified runtime is unavailable");
    File.WriteAllText(Path.Combine(cudaFolder, "verified.json"), "{}");
    Check(ModelServing.HasRuntime(model, managedSettings) &&
        !ManagedLlamaRuntime.Resolve(managedSettings, false).Equals(ManagedLlamaRuntime.Resolve(managedSettings, true), StringComparison.OrdinalIgnoreCase),
        "verified managed CUDA selection is independent from the CPU build");
    var unsafeArchive = Path.Combine(root, "unsafe.zip");
    using (var zip = ZipFile.Open(unsafeArchive, ZipArchiveMode.Create)) zip.CreateEntry("../outside.txt");
    await Reject(() => Task.Run(() => ManagedLlamaRuntime.Extract(unsafeArchive, cudaFolder, default)),
        "managed runtime rejects archives that escape staging");
    var inklingFile = Path.Combine(root, "loop-cache.gguf");
    WriteInklingHeader(inklingFile);
    var inkling = ModelMemory.Read(model with { Path = inklingFile }) with { WeightBytes = 17627940768L };
    Check(inkling.Unknown == null && inkling.MaxContext == 1048576 && inkling.KvBytesPerToken == 32768 &&
        inkling.SlidingKvBytesPerToken == 163840 && inkling.SlidingKvCapacity == 1280,
        "Inkling GGUF counts full and sliding cache visits across the loop");
    var selectedCuda = Environment.GetEnvironmentVariable("CUDA_VISIBLE_DEVICES");
    try
    {
        Environment.SetEnvironmentVariable("CUDA_VISIBLE_DEVICES", null);
        var at = DateTimeOffset.UtcNow;
        GpuSample Sample(double free) => new(at, [new("fixture-gpu", "24 GiB GPU", null, 24463, 24463 - free, free)], [], null, null);
        var sample = Sample(24137);
        var fit = ModelMemory.EstimateGpuContext(inkling, sample, at);
        Check(fit.Tokens is > 32768 and < 131072 && ModelMemory.Assess(inkling, sample, fit.Tokens.Value, at).State == "Likely fits" &&
            ModelMemory.Assess(inkling, sample, fit.Tokens.Value + 1024, at).State != "Likely fits",
            "Auto selects the largest rounded context within the same conservative VRAM fit estimate");
        Check(ModelMemory.Assess(inkling, sample, inkling.MaxContext, at).State == "Too large for available VRAM",
            "the declared million-token maximum remains separate from current GPU fit");
        Check(ModelMemory.EstimateGpuContext(inkling, Sample(23000), at).Tokens is int reduced && reduced > 0 && reduced < fit.Tokens,
            "Auto adjusts to less free memory");
        Check(ModelMemory.EstimateGpuContext(inkling, Sample(19000), at).Tokens == 0 &&
            ModelMemory.EstimateGpuContext(inkling, sample, at.AddSeconds(16)).Tokens == null,
            "insufficient VRAM and stale telemetry produce separate outcomes");
        var multiple = sample with { Adapters = [sample.Adapters[0], sample.Adapters[0] with { Id = "other-gpu" }] };
        Check(ModelMemory.EstimateGpuContext(inkling, multiple, at).Tokens == null &&
            ModelMemory.EstimateGpuContext(inkling with { ContextDeclared = false }, sample, at).Tokens == null,
            "Auto makes no fit claim for ambiguous GPUs or undeclared context limits");
        Check(ModelMemory.EstimateGpuContext(inkling with { MaxContext = 4097 }, sample, at).Tokens == 4097,
            "Auto preserves an exact model limit when it fits");
    }
    finally { Environment.SetEnvironmentVariable("CUDA_VISIBLE_DEVICES", selectedCuda); }
    var argv=ModelServing.Arguments(model,"exact-model",18210,true,root,"manifest",new(4096));
    Check(argv.Contains("CUDA0")&&argv.Contains("4096")&&argv.Contains("exact-model"),"GPU launch retains model identity and selected context");
    Check(ModelServing.Arguments(model,"cpu",18210,false,root,"manifest").Contains("none"),"CPU launch remains available");
    await Reject(()=>Task.Run(()=>ModelServing.Arguments(model with{Task="Embeddings"},"bad",18210,false,root,"manifest")),"embedding models are not served");
    await Reject(()=>Task.Run(()=>ModelServing.Arguments(model with{Task="Reranking"},"bad",18210,false,root,"manifest")),"reranking models are not served");
    await Reject(()=>Task.Run(()=>ModelServing.Arguments(model,"bad",22,false,root,"manifest")),"invalid launch port rejected");
    await Reject(()=>Task.Run(()=>ModelServing.Arguments(model,"bad",18210,false,root,"manifest",new(0))),"invalid context rejected");
    foreach(var url in new[]{"https://example.com/","http://127.0.0.1/?key=secret","http://user:secret@127.0.0.1/","file:///D:/model"})await Reject(()=>Task.Run(()=>LocalAiClient.ValidateEndpoint(url)),"endpoint rejects external or unsafe address");
    Check(LocalAiClient.ValidateEndpoint("http://127.0.0.1:18210/").IsLoopback,"loopback endpoint accepted");
    var handler=new Fixture();using var client=new LocalAiClient(handler);var profile=new AiEndpointProfile{Endpoint="http://127.0.0.1:18210/",Model="fixture-model"};
    handler.Body="{\"data\":[{\"id\":\"fixture-model\"}]}";var listing=await client.Check(profile,AiCapability.Models,"fixture-key",default);Check(listing.Models?.Single()=="fixture-model"&&handler.Path=="/v1/models","model discovery uses correct route");
    Check(handler.Authorization=="Bearer fixture-key","selected endpoint key used");
    handler.Body="{\"choices\":[{\"message\":{\"content\":\"OK\"}}]}";Check((await client.Check(profile,AiCapability.Chat,"",default)).State=="Passed","synthetic chat capability check");
    using(var sent=JsonDocument.Parse(handler.RequestBody!))Check(sent.RootElement.GetProperty("model").GetString()==profile.Model,"capability request binds exact model");
    await Reject(()=>client.Check(profile,AiCapability.Embeddings,"",default),"embedding transport unavailable in AI Gym");
    handler.Body = """{"choices":[{"message":{"role":"assistant","content":""},"finish_reason":"stop"}],"usage":{"completion_tokens":1}}""";
    var emptyChat = await client.Check(profile,AiCapability.Chat,"",default);
    Check(emptyChat.State == "Empty response" && emptyChat.Detail.Contains("1 generated token"),"valid chat JSON with no visible text reports an empty response");
    handler.Body = """{"choices":[{"message":{"content":"   "},"finish_reason":"length"}]}""";
    Check((await client.Check(profile,AiCapability.Chat,"",default)).Detail.Contains("answer budget"),"empty chat at the output limit reports its finish reason");
    handler.Replies.Enqueue("""{"choices":[{"message":{"content":null,"reasoning_content":"thinking"},"finish_reason":"length"}]}""");
    handler.Replies.Enqueue("""{"choices":[{"message":{"content":"OK"},"finish_reason":"stop"}]}""");
    handler.TokenBudgets.Clear();
    Check((await client.Check(profile,AiCapability.Chat,"",default)).State == "Passed" && handler.TokenBudgets.SequenceEqual([32,128]),
        "reasoning that exhausts the chat probe gets one larger attempt and still needs visible text");
    handler.Body="{\"choices\":[]}";Check((await client.Check(profile,AiCapability.Chat,"",default)).State=="Invalid response","malformed capability response rejected");
    handler.Status=HttpStatusCode.Unauthorized;Check((await client.Check(profile,AiCapability.Chat,"",default)).State=="Failed","authentication failure is not readiness");handler.Status=HttpStatusCode.OK;
    handler.ContentType="text/event-stream";handler.Body="data: {\"model\":\"fixture-model\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hello\"},\"finish_reason\":null}]}\n\ndata: {\"model\":\"fixture-model\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
    var output=new StringBuilder();var result=await client.StreamChat(profile,"",[new("user","Fixture prompt")],64,x=>output.Append(x),default);Check(output.ToString()=="Hello"&&result.FinishReason=="stop"&&result.ObservedModel==profile.Model,"streaming preserves observed model and finish reason");
    Check(handler.Path=="/v1/chat/completions","stream uses chat route");
    AiMessage[] prompt=[new("user","Fixture prompt")];
    var adapter=new TransformersAdapter{Context=4096,Prompt=100};using var adapterClient=new LocalAiClient(adapter);
    Check(await adapterClient.FitOutput(profile,"",prompt,512,default)==512,"output limit kept when it fits the loaded context");
    adapter.Context=512;Check(await adapterClient.FitOutput(profile,"",prompt,512,default)==412,"output limit lowered to the room left beside the prompt");
    var capped = profile with { RequestBudgetTokens = 256 };
    Check(await adapterClient.FitOutput(capped,"",prompt,512,default)==156,"explicit client budget includes the measured prompt");
    adapter.Prompt=512;await Reject(()=>adapterClient.FitOutput(profile,"",prompt,512,default),"prompt filling the context is refused before sending");
    handler.ContentType="application/json";handler.Body="{\"data\":[{\"id\":\"fixture-model\"}]}";Check(await client.FitOutput(profile,"",prompt,512,default)==512,"unmeasurable server keeps the requested limit");
    await Reject(()=>client.FitOutput(capped,"",prompt,512,default),"explicit client budget requires exact prompt counting");
    Console.WriteLine($"{passed} focused model checks passed");
}finally{Directory.Delete(root,true);}

static void WriteInklingHeader(string path)
{
    // This fixture uses the published IQ4_NL metadata layout without carrying any model weights.
    using var stream = File.Create(path);
    using var writer = new BinaryWriter(stream, Encoding.UTF8);
    void Text(string value)
    {
        var bytes = Encoding.UTF8.GetBytes(value);
        writer.Write((ulong)bytes.Length);
        writer.Write(bytes);
    }
    void Scalar(string name, uint value)
    {
        Text("inkling2_loop." + name);
        writer.Write(4u);
        writer.Write(value);
    }
    writer.Write("GGUF"u8);
    writer.Write(3u);
    writer.Write(1ul);
    writer.Write(13ul);
    Text("general.architecture");
    writer.Write(8u);
    Text("inkling2_loop");
    Scalar("block_count", 24);
    Scalar("context_length", 1048576);
    Scalar("embedding_length", 2304);
    Scalar("attention.key_length", 128);
    Scalar("attention.value_length", 128);
    Scalar("attention.sliding_window", 1024);
    Scalar("shortconv.l_cache", 4);
    Scalar("loop.start", 6);
    Scalar("loop.end", 18);
    Scalar("loop.count", 3);
    Text("inkling2_loop.attention.head_count_kv");
    writer.Write(9u);
    writer.Write(4u);
    writer.Write(24ul);
    for (int i = 0; i < 24; i++) writer.Write(8u);
    Text("inkling2_loop.attention.sliding_window_pattern");
    writer.Write(9u);
    writer.Write(7u);
    writer.Write(24ul);
    for (int i = 0; i < 24; i++) writer.Write(i % 6 != 5);
}

/// <summary>The metadata and token-count routes of AI Gym's Transformers text adapter (scripts/Serve-Transformers.py).</summary>
sealed class TransformersAdapter:HttpMessageHandler{
    public int Context,Prompt;
    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request,CancellationToken ct){
        string? body=request.RequestUri!.AbsolutePath switch{
            "/v1/models"=>$"{{\"data\":[{{\"id\":\"fixture-model\",\"owned_by\":\"ai-gym-transformers\",\"meta\":{{\"n_ctx\":{Context},\"n_ctx_train\":{Context},\"chat_token_count\":\"v1\",\"n_ctx_output\":null}}}}]}}",
            "/v1/chat/token-count"=>$"{{\"model\":\"fixture-model\",\"prompt_tokens\":{Prompt},\"context_tokens\":{Context},\"output_context_tokens\":null}}",
            _=>null};
        return Task.FromResult(body==null?new HttpResponseMessage(HttpStatusCode.NotFound):new HttpResponseMessage(HttpStatusCode.OK){Content=new StringContent(body,Encoding.UTF8,"application/json")});
    }
}
sealed class Fixture:HttpMessageHandler{
    public string Body="{}",ContentType="application/json";public HttpStatusCode Status=HttpStatusCode.OK;public string? Path,Authorization,RequestBody;
    public Queue<string> Replies { get; } = new();
    public List<int> TokenBudgets { get; } = [];
    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request,CancellationToken ct)
    {
        Path=request.RequestUri!.AbsolutePath;Authorization=request.Headers.Authorization?.ToString();
        RequestBody=request.Content==null?null:await request.Content.ReadAsStringAsync(ct);
        if (Path == "/v1/chat/completions" && RequestBody is not null)
        {
            using var body = JsonDocument.Parse(RequestBody);
            if (body.RootElement.TryGetProperty("max_tokens", out var budget)) TokenBudgets.Add(budget.GetInt32());
        }
        return new(Status){Content=new StringContent(Replies.TryDequeue(out var reply) ? reply : Body,Encoding.UTF8,ContentType)};
    }
}
