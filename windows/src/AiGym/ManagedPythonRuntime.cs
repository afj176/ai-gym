using System.Formats.Tar;
using System.IO.Compression;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace AiGym;

internal sealed record PythonComputePlan(string Python, string Device, string DeviceName, long? FreeBytes, long? TotalBytes)
{
    public bool Gpu => Device != ManagedPythonRuntime.Cpu;
    public GpuSample? Budget => Gpu && FreeBytes.HasValue && TotalBytes.HasValue
        ? new(DateTimeOffset.UtcNow, [new(Device, DeviceName, null, TotalBytes / 1048576d, null, FreeBytes / 1048576d)],
            [], null, null, MatchedServingDevice: true) : null;
}

internal static partial class ManagedPythonRuntime
{
    public const string Cpu = "cpu", Cuda = "cuda", Xpu = "xpu", Rocm = "rocm";
    internal sealed record Recipe(string Id, string Backend, string Display, string Index, string Torch);
    sealed record ProbeResult(string? Device, string? DeviceName, long? FreeBytes, long? TotalBytes, string? Error);
    public static string Scripts => Path.Combine(AppContext.BaseDirectory, "model-runtime");
    static string Root => Path.Combine(Store.Root, "runtimes", "python-v1");
    static readonly string[] packages = ["transformers==5.5.0", "peft==0.18.1", "accelerate==1.13.0", "safetensors==0.7.0",
        "sentencepiece==0.2.1", "protobuf==6.33.5", "tiktoken==0.12.0"];
    const string Pypi = "https://pypi.org/simple";

    public static string? Backend(GraphicsAdapter? gpu) => gpu?.Vendor switch
    {
        0x10de => Cuda,
        0x8086 => Xpu,
        0x1002 or 0x1022 => Rocm,
        _ => null
    };

    public static string Label(string device) => device.Split(':')[0] switch
    {
        Cuda => "NVIDIA CUDA", Xpu => "Intel XPU", Rocm => "AMD ROCm", _ => "CPU"
    };

    public static bool ValidDevice(string? device) => device != null && DevicePattern().IsMatch(device);
    [GeneratedRegex(@"\A(?:cpu|(?:cuda|xpu|rocm|mps)(?::(?:0|[1-9][0-9]?))?)\z", RegexOptions.CultureInvariant)]
    private static partial Regex DevicePattern();

    public static Recipe For(string backend, Version? driver = null, GraphicsAdapter? gpu = null) => backend switch
    {
        Cpu => new("cpu-2141", Cpu, "CPU", "https://download.pytorch.org/whl/cpu", "torch==2.14.1+cpu"),
        Cuda when driver?.Major >= 580 => new("cu130-2141", Cuda, "NVIDIA CUDA 13", "https://download.pytorch.org/whl/cu130", "torch==2.14.1+cu130"),
        Cuda => new("cu128-2110", Cuda, "NVIDIA CUDA 12", "https://download.pytorch.org/whl/cu128", "torch==2.11.0+cu128"),
        Xpu when driver != null && driver >= new Version(32, 0, 101, 9033) =>
            new("xpu-2150", Xpu, "Intel XPU", "https://download.pytorch.org/whl/xpu", "torch==2.15.0+xpu"),
        Xpu => new("xpu-2141", Xpu, "Intel XPU", "https://download.pytorch.org/whl/xpu", "torch==2.14.1+xpu"),
        Rocm => AmdRecipe(gpu?.Name ?? ""),
        _ => throw new ArgumentException("Unknown Python compute backend.")
    };

    static Recipe AmdRecipe(string name)
    {
        // ROCm's published Windows hardware table maps these product families to package extras.
        string target = RadeonModel().Match(name).Groups[1].Value.Replace(" ", "").ToUpperInvariant() switch
        {
            "9070" or "R9700" or "R9700S" => "gfx1201",
            "9060" or "9050" or "R9600" or "R9600D" => "gfx1200",
            "7900" or "W7900" or "W7900D" or "W7800" => "gfx1100",
            "7800" or "7700" or "W7700" => "gfx1101",
            "7600" or "W7600" or "W7500" => "gfx1102",
            "8060S" or "8050S" => "gfx1151",
            _ => "all"
        };
        return new("rocm102-2150-" + target, Rocm, "AMD ROCm 10.2", "https://stable.repo.amd.com/rocm/whl-next",
            $"torch[device-{target}]==2.15.0+rocm10.2.0");
    }
    [GeneratedRegex(@"\b(?:RX\s+)?(9070|9060|9050|7900|7800|7700|7600|W7900D?|W7800|W7700|W7600|W7500|R9700S?|R9600D?|8060\s*S|8050\s*S)\b",
        RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex RadeonModel();

    static string EnvironmentFolder(Recipe recipe, bool packed) => Path.Combine(Root, (packed ? "packed-" : "") + recipe.Id);
    static string Python(string folder) => Path.Combine(folder, "Scripts", "python.exe");
    public static string? Installed(Recipe recipe, bool packed)
    {
        var folder = EnvironmentFolder(recipe, packed);
        var path = Python(folder);
        if (!File.Exists(path)) return null;
        try
        {
            using var marker = JsonDocument.Parse(File.ReadAllText(Path.Combine(folder, packed ? QuantizedRuntime.Marker : "verified.json")));
            return marker.RootElement.TryGetProperty("ready", out var ready) && ready.ValueKind == JsonValueKind.True ? path : null;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException) { return null; }
    }

    public static async Task<PythonComputePlan> Probe(string python, string backend, string? gpu, bool soleDevice,
        bool training, bool packed, CancellationToken ct)
    {
        if (!Path.IsPathFullyQualified(python) || !File.Exists(python) ||
            !Path.GetFileName(python).Equals("python.exe", StringComparison.OrdinalIgnoreCase))
            throw new InvalidOperationException("The selected Python executable is unavailable.");
        var work = WorkFolder();
        var resultPath = Path.Combine(work, "result.json");
        var args = new List<string> { "-u", Path.Combine(Scripts, "Check-PythonRuntime.py"), "--backend", backend, "--result", resultPath };
        if (gpu != null) args.AddRange(["--gpu", gpu]);
        if (soleDevice) args.Add("--allow-sole-device");
        if (training) args.Add("--training");
        if (packed) args.Add("--packed");
        var log = Path.Combine(work, "probe.log");
        uint code;
        try { code = await Run(python, args, log, TimeSpan.FromSeconds(90), null, ct); }
        catch (TimeoutException) when (backend != Cpu)
        {
            throw new InvalidOperationException($"{Label(backend)} timed out during the PyTorch compute check. Check the graphics driver or try another device. Log: {log}");
        }
        var result = File.Exists(resultPath) ? JsonSerializer.Deserialize<ProbeResult>(File.ReadAllText(resultPath)) : null;
        if (code != 0 || result?.Device is not { } device || result.DeviceName == null || !ValidDevice(device) || device.Split(':')[0] != backend)
            throw new InvalidOperationException(result?.Error ?? ModelServing.RuntimeFailure(log, code, "Python runtime check"));
        RemoveScratch(work);
        return new(python, device, result.DeviceName, result.FreeBytes, result.TotalBytes);
    }

    public static async Task<PythonComputePlan> Install(Recipe recipe, string? gpu, bool soleDevice, bool training,
        bool packed, Action<string> progress, CancellationToken ct)
    {
        string bootstrap = Path.Combine(Scripts, "python-bootstrap");
        string uv = Path.Combine(bootstrap, "uv.exe");
        if (!File.Exists(uv)) throw new InvalidOperationException("The Python installer is missing. Use the Windows installer or portable ZIP.");
        Directory.CreateDirectory(Root);
        using var lease = await InstallationLease(progress, ct);
        if (Installed(recipe, packed) is { } alreadyInstalled)
            return await Probe(alreadyInstalled, recipe.Backend, gpu, soleDevice, training, packed, ct);

        var baseRuntime = Installed(recipe, false);
        if (baseRuntime == null)
        {
            var basePython = await PrepareInterpreter(bootstrap, progress, ct);
            string target = EnvironmentFolder(recipe, false);
            string stage = target + ".partial-" + Guid.NewGuid().ToString("N");
            string work = WorkFolder();
            var overrides = new Dictionary<string, string?> { ["UV_CACHE_DIR"] = Path.Combine(Root, "wheel-cache"),
                ["UV_NO_PROGRESS"] = "1", ["PYTHONPATH"] = null, ["PYTHONHOME"] = null,
                ["UV_INDEX"] = null, ["UV_DEFAULT_INDEX"] = null, ["UV_INDEX_URL"] = null,
                ["UV_EXTRA_INDEX_URL"] = null, ["UV_FIND_LINKS"] = null, ["UV_CONFIG_FILE"] = null };
            var install = new[] { "--no-config", "pip", "install", "--link-mode", "copy", "--python", Python(stage), "--default-index", Pypi };
            // AMD distributes the Windows ROCm package wrapper as a source archive. The GPU libraries are wheels.
            string[] torchPackages = recipe.Backend == Rocm
                ? ["--index", recipe.Index, recipe.Torch, "rocm[libraries]==10.2.0"]
                : ["--only-binary", ":all:", "--index", recipe.Index, recipe.Torch];
            try
            {
                await Step(uv, ["--no-config", "venv", "--python", basePython, "--no-python-downloads", stage], work,
                    "Creating the isolated Python environment…", "venv", progress, overrides, ct);
                await Step(uv, [..install, ..torchPackages], work,
                    $"Downloading and installing PyTorch for {recipe.Display}…", "torch", progress, overrides, ct);
                await Step(uv, [..install, "--only-binary", ":all:", ..packages], work,
                    "Installing Transformers and LoRA dependencies…", "text", progress, overrides, ct);
                progress($"Checking {recipe.Display} on this machine…");
                await Probe(Python(stage), recipe.Backend, gpu, soleDevice, training, false, ct);
                File.WriteAllText(Path.Combine(stage, "verified.json"), JsonSerializer.Serialize(new { ready = true, recipe.Id, recipe.Torch }));
                ct.ThrowIfCancellationRequested();
                await CommitDirectory(stage, target, ct);
                baseRuntime = Python(target);
                RemoveScratch(work);
            }
            finally { RemoveScratch(stage); }
        }
        if (packed)
        {
            baseRuntime = await QuantizedRuntime.Prepare(baseRuntime, Scripts, ct, progress, EnvironmentFolder(recipe, true));
        }
        return await Probe(baseRuntime, recipe.Backend, gpu, soleDevice, training, packed, ct);
    }

    static async Task<FileStream> InstallationLease(Action<string> progress, CancellationToken ct)
    {
        string path = Path.Combine(Root, "installation.lease");
        while (true)
        {
            ct.ThrowIfCancellationRequested();
            try { return new FileStream(path, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None); }
            catch (IOException error) when ((error.HResult & 0xffff) is 32 or 33)
            {
                progress("Waiting for the active Python runtime installation…");
                await Task.Delay(700, ct);
            }
        }
    }

    static async Task<string> PrepareInterpreter(string bootstrap, Action<string> progress, CancellationToken ct)
    {
        string folder = Path.Combine(Root, "cpython-3.12.16");
        string path = Path.Combine(folder, "python", "python.exe");
        if (File.Exists(path)) return path;
        progress("Preparing AI Gym’s bundled Python interpreter…");
        string stage = folder + ".partial-" + Guid.NewGuid().ToString("N");
        Directory.CreateDirectory(stage);
        try
        {
            await using (var input = File.OpenRead(Path.Combine(bootstrap, "cpython.tar.gz")))
            await using (var gzip = new GZipStream(input, CompressionMode.Decompress))
                await TarFile.ExtractToDirectoryAsync(gzip, stage, overwriteFiles: false, cancellationToken: ct);
            if (!File.Exists(Path.Combine(stage, "python", "python.exe"))) throw new InvalidDataException("The Python bootstrap archive has an unexpected layout.");
            ct.ThrowIfCancellationRequested();
            await CommitDirectory(stage, folder, ct);
            return path;
        }
        finally { RemoveScratch(stage); }
    }

    static async Task CommitDirectory(string stage, string target, CancellationToken ct)
    {
        for (int attempt = 1; ; attempt++)
        {
            ct.ThrowIfCancellationRequested();
            try { Directory.Move(stage, target); return; }
            catch (Exception error) when (attempt < 8 && !Directory.Exists(target) &&
                error is IOException or UnauthorizedAccessException)
            {
                // Windows readers such as real-time scanning can briefly hold a just-extracted file.
                await Task.Delay(150 * attempt, ct);
            }
        }
    }

    static async Task Step(string tool, string[] args, string work, string message, string label,
        Action<string> progress, IReadOnlyDictionary<string, string?> overrides, CancellationToken ct)
    {
        progress(message);
        string log = Path.Combine(work, label + ".log");
        var code = await Run(tool, args, log, TimeSpan.FromMinutes(25), overrides, ct);
        if (code != 0) throw new IOException(ModelServing.RuntimeFailure(log, code, message.TrimEnd('…')));
    }

    static async Task<uint> Run(string executable, IReadOnlyList<string> args, string log, TimeSpan duration,
        IReadOnlyDictionary<string, string?>? overrides, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(duration);
        using var process = OwnedModelProcess.Start(executable, args, log, overrides: overrides);
        try { await process.Process.WaitForExitAsync(timeout.Token); }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        { throw new TimeoutException("Python setup exceeded its time limit. See " + log); }
        return process.ExitCode;
    }

    static string WorkFolder() => Directory.CreateDirectory(Path.Combine(Store.Root, "runtime-setup", "python", Guid.NewGuid().ToString("N"))).FullName;

    static void RemoveScratch(string path)
    {
        if (Directory.Exists(path))
            try { Directory.Delete(path, recursive: true); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
    }
}
