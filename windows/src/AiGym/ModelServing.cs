using System.Net;
using System.Net.Sockets;

namespace AiGym;
public enum ModelStartupPhase { Inspecting, Loading, Checking, Ready }

public sealed class ModelGpuUnavailableException(string message, bool canTryOtherBackend = true) : InvalidOperationException(message)
{
    public bool CanTryOtherBackend { get; } = canTryOtherBackend;
}

public sealed record ServedModel(Guid Id, LocalModel Model, AiEndpointProfile Profile, OwnedModelProcess Owner, string Log, ModelLaunchOptions? Options=null, string Runtime="")
{
    public override string ToString() => $"{Model.Name}\n{Model.Task} · {Profile.Endpoint} · {(!Owner.IsRunning ? "Stopped unexpectedly" : "Running · owned by AI Gym")}";
}
public sealed class ModelServing : IDisposable
{
    readonly List<ServedModel> running = [];
    public IReadOnlyList<ServedModel> Running => running;

    static string RuntimePath(LocalModel model, ModelLibrarySettings settings, bool gpu, string? backend) =>
        ModelAdapters.IsQuantized(model) ? settings.QuantizedPython : ModelAdapters.UsesPython(model) ? settings.Python : ManagedLlamaRuntime.Resolve(settings, gpu, backend);

    public static bool HasRuntime(LocalModel model, ModelLibrarySettings settings, bool gpu = true, string? backend = null)
    {
        var path = RuntimePath(model, settings, gpu, backend);
        return !string.IsNullOrWhiteSpace(path) && Path.IsPathFullyQualified(path) && File.Exists(path) &&
            (ModelAdapters.UsesPython(model) ? path.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)
                : Path.GetFileName(path).Equals("llama-server.exe", StringComparison.OrdinalIgnoreCase));
    }

    public static string[] Arguments(LocalModel model, string alias, int port, bool gpu, string scriptDirectory, string manifest, ModelLaunchOptions? options=null, string? gpuDevice = null,
        string? pythonDevice = null, string? pythonGpuName = null)
    {
        if(model.Task!="Chat")throw new ArgumentException("This app serves language models only.");
        options??=new(4096);options.Validate();
        if (!model.Launchable || !Path.IsPathFullyQualified(model.Path) || string.IsNullOrWhiteSpace(alias) || port is < 1024 or > 65535) throw new ArgumentException("Invalid model launch plan.");
        if (!ModelAdapters.UsesPython(model))
        {
            using var input = File.OpenRead(model.Path); Span<byte> header = stackalloc byte[4];
            if (input.Read(header) != 4 || !header.SequenceEqual("GGUF"u8)) throw new InvalidDataException("Model is no longer a GGUF file.");
            return ["-m", model.Path, "--host", "127.0.0.1", "--port", port.ToString(), "--alias", alias, "-c", options.ContextTokens.ToString(), "--parallel", "1", "-b", "256", "-ub", "128", "--reasoning", "auto", "--spec-type", "none", "--device", gpu ? gpuDevice ?? "CUDA0" : "none", "--split-mode", "none", "-ngl", gpu ? "99" : "0"];
        }
        var script=Path.Combine(scriptDirectory,"Serve-Transformers.py");
        if(!File.Exists(script))throw new FileNotFoundException("The packaged chat serving adapter is missing.",script);
        var device = pythonDevice ?? (gpu ? ManagedPythonRuntime.Cuda : ManagedPythonRuntime.Cpu);
        if (!ManagedPythonRuntime.ValidDevice(device)) throw new ArgumentException("Invalid Python launch device.");
        var argv=new List<string>{script,"--model-dir",model.Path,"--model-id",alias,"--device",device,"--port",port.ToString(),"--manifest",manifest,"--context",options.ContextTokens.ToString()};
        if (!string.IsNullOrWhiteSpace(pythonGpuName)) argv.AddRange(["--device-name", pythonGpuName]);
        if(model.AdapterPath!=null){if(!Directory.Exists(model.AdapterPath)||!Path.IsPathFullyQualified(model.AdapterPath))throw new ArgumentException("Invalid local adapter selection.");argv.Add("--adapter-dir");argv.Add(model.AdapterPath);}
        return argv.ToArray();
    }
    internal async Task<ServedModel> Start(LocalModel model, ModelLibrarySettings settings, bool gpu, string scriptDirectory, CancellationToken ct, Action<string>? progress = null, ModelLaunchOptions? options=null,Action<ModelStartupPhase>? phase=null,bool automaticContext=false, string? backend=null, GraphicsAdapter? adapter=null,
        PythonComputePlan? pythonCompute = null)
    {
        phase?.Invoke(ModelStartupPhase.Inspecting);
        options ??= new(); options.Validate();
        ModelMemoryProfile? metadata = null;
        if(model.Task=="Chat")
        {
            metadata=await Task.Run(()=>ModelMemory.Read(model,ct),ct);
            if(!automaticContext && metadata.ContextDeclared&&options.ContextTokens>metadata.MaxContext)throw new ArgumentException($"Requested context {options.ContextTokens:N0} exceeds this model's declared {metadata.MaxContext:N0}-token capacity.");
        }
        if (running.Any(x => x.Owner.IsRunning && x.Model.Path.Equals(model.Path, StringComparison.OrdinalIgnoreCase)&&x.Model.AdapterPath==model.AdapterPath)) throw new InvalidOperationException("This model/adapter is already running in AI Gym.");
        if (running.Count(x => x.Owner.IsRunning) >= 3) throw new InvalidOperationException("Up to three managed servers can run at once. Stop one before starting another.");
        var id = Guid.NewGuid(); var alias = "aigym-" + model.Task.ToLowerInvariant() + "-" + id.ToString("N")[..12];
        int port = Enumerable.Range(18210,20).FirstOrDefault(Available);
        if (port == 0) throw new InvalidOperationException("Managed server ports 18210–18229 are occupied.");
        var folder = Path.Combine(Store.Root, "model-servers", id.ToString("N"));
        Directory.CreateDirectory(folder); var log = Path.Combine(folder, "runtime.log");
        var runtime = RuntimePath(model, settings, gpu, backend);
        if (!HasRuntime(model, settings, gpu, backend))
            throw new ArgumentException(ModelAdapters.UsesPython(model) ? "Choose an existing Python executable in Setup." :
                settings.UsesManagedLlama ? "Set up the managed llama.cpp runtime for this compute device in Models → Setup." :
                "Choose an existing llama-server.exe or switch to the managed runtime in Models → Setup.");
        var accelerator = gpu && !ModelAdapters.UsesPython(model)
            ? await ProbeGpu(runtime, settings.Python, folder, adapter, backend, progress, ct)
            : default;
        if (accelerator.Device is { } selectedGpu) progress?.Invoke($"Using {selectedGpu.Name} · {selectedGpu.Id}");
        if (automaticContext)
        {
            var limit = metadata is { ContextDeclared: true } ? metadata.MaxContext : (int?)null;
            int context = ModelMemory.AutomaticContext(limit);
            if (gpu)
            {
                progress?.Invoke("Checking free VRAM for Auto context…");
                GpuSample? sample;
                if (accelerator.Device is { } target)
                {
                    sample = target.Id.StartsWith("CUDA", StringComparison.Ordinal)
                        ? GpuTelemetry.ForDevice(await GpuTelemetry.Read(ct, includeProcesses: false), target.Name)
                        : null;
                    sample ??= GraphicsAdapters.ReportedBudget(target);
                }
                else sample = pythonCompute == null ? await GpuTelemetry.Read(ct, includeProcesses: false) : pythonCompute.Budget;
                var fit = ModelMemory.EstimateGpuContext(metadata, sample);
                if (fit.Tokens == 0)
                    throw new ModelGpuUnavailableException(fit.Detail + " Free up VRAM, select a context manually, or choose CPU.", canTryOtherBackend: false);
                context = fit.Tokens ?? context;
                progress?.Invoke(fit.Tokens.HasValue ? $"Auto selected {context:N0} tokens from the current VRAM estimate."
                    : $"Auto selected the {context:N0}-token fallback. GPU fit is unverified. {fit.Detail}");
            }
            options = new(context);
        }
        var argv = Arguments(model, alias, port, gpu, scriptDirectory, Path.Combine(folder, "manifest.json"), options, accelerator.Device?.Id,
            pythonCompute?.Device, pythonCompute?.Gpu == true ? pythonCompute.DeviceName : null);
        File.WriteAllText(Path.Combine(folder,"launch.json"),System.Text.Json.JsonSerializer.Serialize(new { Runtime=runtime, Arguments=argv, CudaLibraries=accelerator.Libraries, Gpu=accelerator.Device?.Name ?? (pythonCompute?.Gpu == true ? pythonCompute.DeviceName : null), Python=settings.Python, SettingsRead=SettingsReadDiagnostics(), AppVersion=typeof(ModelServing).Assembly.GetName().Version?.ToString() },new System.Text.Json.JsonSerializerOptions{WriteIndented=true}));
        ct.ThrowIfCancellationRequested();
        phase?.Invoke(ModelStartupPhase.Loading);
        var owner = OwnedModelProcess.Start(runtime, argv, log,accelerator.Libraries);
        var profileId = new Guid(System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(model.Task + "\n" + Path.GetFullPath(model.Path).ToUpperInvariant()+(model.AdapterPath==null?"":"\n"+Path.GetFullPath(model.AdapterPath).ToUpperInvariant())))[..16]);
        var profile = new AiEndpointProfile { Id = profileId, Name = model.Name, ManagedCapability = AiCapability.Chat, Endpoint = $"http://127.0.0.1:{port}/", Model = alias };
        try
        {
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct); deadline.CancelAfter(TimeSpan.FromMinutes(5));
            using var client = new LocalAiClient(); AiCheck? listing = null;
            while (true)
            {
                deadline.Token.ThrowIfCancellationRequested();
                var status=ReadStatus(Path.Combine(folder,"manifest.json"));
                if(status!=null)progress?.Invoke(status);
                if (owner.Process.HasExited)
                {
                    string detail = RuntimeFailure(log, owner.ExitCode);
                    if (detail.Contains("unknown model architecture", StringComparison.OrdinalIgnoreCase))
                        detail = (settings.UsesManagedLlama
                            ? "This GGUF requires an updated llama.cpp build. You can select a newer executable in Models → Setup. "
                            : "This llama.cpp build does not support the model's GGUF architecture. ") + detail;
                    if (gpu && !settings.UsesManagedLlama && detail.Contains("unknown model architecture", StringComparison.OrdinalIgnoreCase))
                        throw new ModelGpuUnavailableException(detail);
                    if (accelerator.Device != null && System.Text.RegularExpressions.Regex.IsMatch(detail,
                        @"(?i)cuda error|vulkan error|no kernel image|out of memory|failed to allocate|ErrorOutOfDeviceMemory"))
                        throw new ModelGpuUnavailableException(detail);
                    throw new InvalidOperationException(status == null ? detail : status + " " + detail);
                }
                listing = await client.Check(profile, AiCapability.Models, "", deadline.Token);
                if (listing.State == "Passed" && listing.Models?.Contains(alias, StringComparer.Ordinal) == true) break;
                await Task.Delay(750, deadline.Token);
            }
            var capability=AiCapability.Chat;
            phase?.Invoke(ModelStartupPhase.Checking);
            var inference = await client.Check(profile, capability, "", deadline.Token);
            var context = await client.ObserveContext(profile, "", deadline.Token);
            profile = profile with { Checks = [listing, inference], ObservedContext = context };
            var served = new ServedModel(id, model, profile, owner, log, options, runtime); running.Add(served);if(inference.State=="Passed")phase?.Invoke(ModelStartupPhase.Ready); return served;
        }
        catch(OperationCanceledException) when(!ct.IsCancellationRequested) {owner.Dispose();throw new TimeoutException("Model startup exceeded five minutes. Try a smaller model or inspect the runtime log: "+log);}
        catch { owner.Dispose(); throw; }
    }
    static async Task<(LlamaDevice? Device, string? Libraries)> ProbeGpu(string runtime, string python, string folder,
        GraphicsAdapter? adapter, string? backend, Action<string>? progress, CancellationToken ct)
    {
        progress?.Invoke($"Checking {adapter?.Name ?? "the available GPUs"}…");
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct);
        deadline.CancelAfter(TimeSpan.FromSeconds(30));
        string? detail = null;
        int attempt = 0;
        foreach (var libraries in backend == ManagedLlamaRuntime.Vulkan ? [null] : RuntimeDiscovery.CudaLibraryCandidates(runtime, python))
        {
            ct.ThrowIfCancellationRequested();
            if (deadline.IsCancellationRequested) break;
            var log = Path.Combine(folder, attempt++ == 0 ? "devices.log" : $"devices-retry-{attempt - 1}.log");
            using var probe = OwnedModelProcess.Start(runtime, ["--list-devices"], log, libraries);
            try { await probe.Process.WaitForExitAsync(deadline.Token); }
            catch (OperationCanceledException) when (!ct.IsCancellationRequested)
            {
                throw new ModelGpuUnavailableException("The GPU device check exceeded 30 seconds. Log: " + log);
            }
            if (probe.ExitCode == 0)
            {
                var device = GraphicsAdapters.SelectDevice(GraphicsAdapters.ParseLlamaDevices(File.ReadAllText(log)), adapter, backend);
                if (device != null) return (device, libraries);
            }
            detail = RuntimeFailure(log, probe.ExitCode, "GPU device check");
        }
        throw new ModelGpuUnavailableException($"The selected GGUF runtime could not use {adapter?.Name ?? "a GPU"}. " + detail);
    }

    static object SettingsReadDiagnostics()
    {
        var path=Path.Combine(Store.Root,"model-library.json");
        try
        {
            var bytes=File.ReadAllBytes(path);var text=System.Text.Encoding.UTF8.GetString(bytes).TrimStart('\uFEFF');
            var saved=System.Text.Json.JsonSerializer.Deserialize<ModelLibrarySettings>(text);
            return new { Path=path, Exists=File.Exists(path), Sha256=Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(bytes)), Runtime=saved?.LlamaServer, Python=saved?.Python };
        }
        catch(Exception error){return new {Path=path,Exists=File.Exists(path),Error=error.GetType().Name,Detail=error.Message};}
    }
    public static string RuntimeFailure(string log,uint exitCode,string context="Runtime exited before readiness")
    {
        string detail="No runtime output was captured.";
        try
        {
            using var stream=new FileStream(log,FileMode.Open,FileAccess.Read,FileShare.ReadWrite|FileShare.Delete);
            var offset=Math.Max(0,stream.Length-16384);stream.Position=offset;
            using var reader=new StreamReader(stream);var tail=reader.ReadToEnd();
            if(offset>0){var newline=tail.IndexOf('\n');tail=newline<0?"":tail[(newline+1)..];}
            var lines=tail.Split('\n').Select(x=>new string(x.TrimEnd('\r').Where(c=>!char.IsControl(c)||c=='\t').ToArray())).Where(x=>!string.IsNullOrWhiteSpace(x)).ToArray();
            var errors=lines.Where(x=>System.Text.RegularExpressions.Regex.IsMatch(x,@"(?i)error|failed|invalid|fatal|exception|\bE\s")).Take(3).ToArray();
            var selected=errors.Length>0?errors:lines.TakeLast(5).ToArray();
            if(selected.Length>0)detail=string.Join("\n",selected);
            if(detail.Length>1800)detail=detail[..1800]+"…";
        }
        catch(Exception e) when(e is IOException or UnauthorizedAccessException) { }
        return $"{context} (exit {exitCode}, 0x{exitCode:X8}).\n{detail}\nLog: {log}";
    }
    static string? ReadStatus(string path)
    {
        try { using var doc=System.Text.Json.JsonDocument.Parse(File.ReadAllText(path));return doc.RootElement.TryGetProperty("status",out var status)?status.GetString():null; }
        catch(Exception e) when(e is IOException or UnauthorizedAccessException or System.Text.Json.JsonException){return null;}
    }
    static bool Available(int port) { try { var listener = new TcpListener(IPAddress.Loopback,port); listener.Start(); listener.Stop(); return true; } catch (SocketException) { return false; } }
    public void Stop(ServedModel server) { if (!running.Remove(server)) throw new InvalidOperationException("This server is not owned by this app session."); server.Owner.Dispose(); }
    public void Dispose() { foreach (var server in running) server.Owner.Dispose(); running.Clear(); }
}
