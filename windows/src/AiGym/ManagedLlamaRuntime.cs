using System.IO.Compression;
using System.Security.Cryptography;
using System.Text.Json;

namespace AiGym;

/// <summary>Installs the same pinned llama.cpp release used by the Windows packages.</summary>
internal static class ManagedLlamaRuntime
{
    sealed record Asset(long Size, string Sha256);
    sealed record Manifest(string Tag, Dictionary<string, Asset> Assets);

    public const string Cpu = "cpu";
    public const string Cuda13 = "cuda-13.5";
    public const string Cuda12 = "cuda-12.4";
    public const string Vulkan = "vulkan";
    public static IReadOnlyList<string> Backends { get; } = [Cuda13, Cuda12, Vulkan, Cpu];
    static readonly Lazy<Manifest> manifest = new(() =>
    {
        using var stream = typeof(ManagedLlamaRuntime).Assembly.GetManifestResourceStream("AiGym.LlamaRuntime.json")
            ?? throw new InvalidDataException("Missing llama.cpp release manifest.");
        return JsonSerializer.Deserialize<Manifest>(stream) ?? throw new InvalidDataException("Missing llama.cpp release metadata.");
    });

    public static string Tag => manifest.Value.Tag;
    static string Root => Path.Combine(Store.Root, "runtimes", "llama.cpp");
    static string DirectoryName(string backend) => Tag + "-" + backend;
    public static string Name(string backend) => backend switch
    {
        Cuda13 => "NVIDIA CUDA 13.5",
        Cuda12 => "NVIDIA CUDA 12.4",
        Vulkan => "Vulkan",
        _ => "CPU"
    };

    static IEnumerable<string> ArchiveNames(string backend)
    {
        if (!Backends.Contains(backend)) throw new ArgumentException("Choose a supported llama.cpp build.");
        yield return $"llama-{Tag}-bin-win-{backend}-x64.zip";
        if (backend is Cuda13 or Cuda12) yield return $"cudart-llama-bin-win-{backend}-x64.zip";
    }

    public static long DownloadSize(string backend) => ArchiveNames(backend).Sum(name => manifest.Value.Assets[name].Size);

    public static string? Installed(string backend)
    {
        if (!Backends.Contains(backend)) return null;
        var folder = Path.Combine(Root, DirectoryName(backend));
        var local = Path.Combine(folder, "llama-server.exe");
        if (File.Exists(Path.Combine(folder, "verified.json")) && File.Exists(local)) return local;
        var bundled = Path.Combine(AppContext.BaseDirectory, "model-runtime", "llama.cpp", DirectoryName(backend), "llama-server.exe");
        return backend == Cpu && File.Exists(bundled) ? bundled : null;
    }

    public static string Resolve(ModelLibrarySettings settings, bool gpu, string? backend = null)
    {
        if (!settings.UsesManagedLlama) return settings.LlamaServer ?? "";
        if (!gpu) return Installed(Cpu) ?? "";
        if (backend != null) return backend == Cpu ? "" : Installed(backend) ?? "";
        return settings.ManagedCuda is { } selected && selected != Cpu && Installed(selected) is { } preferred
            ? preferred : Installed(Cuda13) ?? Installed(Cuda12) ?? Installed(Vulkan) ?? "";
    }

    public static async Task Install(string backend, Action<string> progress, CancellationToken ct)
    {
        if (Installed(backend) != null) return;
        var names = ArchiveNames(backend).ToArray();
        var target = Path.Combine(Root, DirectoryName(backend));
        var staging = target + ".partial-" + Guid.NewGuid().ToString("N");
        Directory.CreateDirectory(staging);
        try
        {
            using var http = new HttpClient(new SocketsHttpHandler { AllowAutoRedirect = false }) { Timeout = TimeSpan.FromSeconds(45) };
            foreach (var name in names)
            {
                var archive = Path.Combine(staging, name);
                await Download(http, name, archive, progress, ct).ConfigureAwait(false);
                progress("Extracting verified " + name + "…");
                Extract(archive, staging, ct);
                File.Delete(archive);
            }
            progress("Checking " + Name(backend) + "…");
            await Validate(staging, backend, ct).ConfigureAwait(false);
            File.WriteAllText(Path.Combine(staging, "verified.json"), JsonSerializer.Serialize(new { Tag, Backend = backend }));
            ct.ThrowIfCancellationRequested();
            try { Directory.Move(staging, target); }
            catch (IOException) when (Installed(backend) != null) { }
        }
        finally
        {
            if (Directory.Exists(staging))
                try { Directory.Delete(staging, true); }
                catch (IOException) { }
                catch (UnauthorizedAccessException) { }
        }
    }

    static async Task Validate(string staging, string backend, CancellationToken ct)
    {
        var server = Path.Combine(staging, "llama-server.exe");
        var log = Path.Combine(staging, "validation.log");
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(TimeSpan.FromSeconds(30));
        using (var process = OwnedModelProcess.Start(server, [backend == Cpu ? "--version" : "--list-devices"], log))
        {
            try { await process.Process.WaitForExitAsync(timeout.Token).ConfigureAwait(false); }
            catch (OperationCanceledException) when (!ct.IsCancellationRequested)
            { throw new IOException("llama.cpp validation timed out. Check your graphics driver and retry."); }
            var output = File.ReadAllText(log);
            if (process.ExitCode != 0 || (backend != Cpu &&
                GraphicsAdapters.SelectDevice(GraphicsAdapters.ParseLlamaDevices(output), null, backend) == null))
                throw new IOException(backend == Cpu ? "The bundled llama.cpp executable could not run."
                    : Name(backend) + " could not start a GPU. Update your graphics driver or try another build.");
        }
        File.Delete(log);
    }

    static async Task Download(HttpClient http, string name, string file, Action<string> progress, CancellationToken ct)
    {
        var asset = manifest.Value.Assets[name];
        var uri = new Uri($"https://github.com/ggml-org/llama.cpp/releases/download/{Tag}/{name}");
        for (int hops = 0; hops < 6; hops++)
        {
            if (uri.Scheme != "https" || (uri.Host != "github.com" && !uri.Host.EndsWith(".githubusercontent.com", StringComparison.OrdinalIgnoreCase)))
                throw new IOException("The runtime download redirected outside GitHub.");
            using var request = new HttpRequestMessage(HttpMethod.Get, uri);
            request.Headers.UserAgent.ParseAdd("AiGym/1.0");
            using var response = await http.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
            if ((int)response.StatusCode is >= 300 and < 400 && response.Headers.Location is { } redirect)
            {
                uri = new Uri(uri, redirect);
                continue;
            }
            response.EnsureSuccessStatusCode();
            await using var input = await response.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
            await using var output = new FileStream(file, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1 << 20, true);
            using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            byte[] buffer = new byte[1 << 20];
            long total = 0;
            var last = DateTimeOffset.MinValue;
            using var idle = CancellationTokenSource.CreateLinkedTokenSource(ct);
            while (true)
            {
                idle.CancelAfter(TimeSpan.FromSeconds(45));
                int read;
                try { read = await input.ReadAsync(buffer, idle.Token).ConfigureAwait(false); }
                catch (OperationCanceledException) when (!ct.IsCancellationRequested)
                { throw new IOException("The runtime download stalled. Retry when your connection is available."); }
                idle.CancelAfter(Timeout.InfiniteTimeSpan);
                if (read == 0) break;
                total += read;
                if (total > asset.Size) throw new InvalidDataException("The runtime download is larger than expected.");
                hash.AppendData(buffer, 0, read);
                await output.WriteAsync(buffer.AsMemory(0, read), ct).ConfigureAwait(false);
                if (DateTimeOffset.UtcNow - last >= TimeSpan.FromMilliseconds(500))
                {
                    last = DateTimeOffset.UtcNow;
                    progress($"Downloading {name} · {total / 1048576d:N0} of {asset.Size / 1048576d:N0} MiB");
                }
            }
            if (total != asset.Size || !Convert.ToHexString(hash.GetHashAndReset()).Equals(asset.Sha256, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("The downloaded runtime did not match the pinned size and SHA-256.");
            return;
        }
        throw new IOException("Too many redirects while downloading llama.cpp.");
    }

    internal static void Extract(string file, string directory, CancellationToken ct)
    {
        var root = Path.GetFullPath(directory).TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar;
        using var archive = ZipFile.OpenRead(file);
        if (archive.Entries.Count > 2000 || archive.Entries.Sum(entry => entry.Length) > 2L * 1024 * 1024 * 1024)
            throw new InvalidDataException("The runtime archive exceeds unpacking limits.");
        foreach (var entry in archive.Entries)
        {
            ct.ThrowIfCancellationRequested();
            var name = entry.FullName.Replace('\\', '/');
            var path = Path.GetFullPath(Path.Combine(root, name));
            if (!path.StartsWith(root, StringComparison.OrdinalIgnoreCase) || name.Contains(':') || (entry.ExternalAttributes >> 16 & 0xf000) == 0xa000)
                throw new InvalidDataException("The runtime archive contains an unsafe path.");
            if (name.EndsWith('/')) continue;
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            entry.ExtractToFile(path);
        }
    }
}
