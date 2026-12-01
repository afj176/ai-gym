using System.Diagnostics;
using System.Globalization;
using System.Text;

namespace AiGym;

public sealed record GpuReading(string Id, string Name, double? Load, double? TotalMiB, double? UsedMiB, double? FreeMiB, Version? Driver = null);
public sealed record GpuComputeProcess(string GpuId, int Pid, string Name, double? MemoryMiB);
public sealed record GpuSample(DateTimeOffset At, GpuReading[] Adapters, GpuComputeProcess[] Processes, string? Error, string? ProcessError, bool MatchedServingDevice = false);

/// <summary>Read-only driver and runtime telemetry. Never loads weights.</summary>
public static class GpuTelemetry
{
    internal static GpuSample? ForDevice(GpuSample? sample, string name)
    {
        if (sample == null || sample.Error != null) return null;
        var match = GraphicsAdapters.MatchName(name, sample.Adapters.Select(adapter => adapter.Name));
        return match == null ? null : sample with
        {
            Adapters = [sample.Adapters.First(adapter => adapter.Name == match)],
            MatchedServingDevice = true
        };
    }

    public static string? FindTool() => new[] {
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "nvidia-smi.exe"),
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "NVIDIA Corporation", "NVSMI", "nvidia-smi.exe")
    }.FirstOrDefault(File.Exists);

    public static async Task<GpuSample> Read(CancellationToken ct, bool includeProcesses = true, int timeoutSeconds = 3)
    {
        var tool = FindTool();
        if (tool == null) return new(DateTimeOffset.Now, [], [], "NVIDIA telemetry unavailable. Install or update your NVIDIA driver to provide nvidia-smi.", null);
        try
        {
            var adapters = ParseAdapters(await Query(tool, "index,uuid,name,utilization.gpu,memory.total,memory.used,memory.free,driver_version", false, ct, timeoutSeconds).ConfigureAwait(false));
            var at = DateTimeOffset.UtcNow;
            if (adapters.Length == 0) return new(at, [], [], "No NVIDIA GPUs reported by the driver.", null);
            if (!includeProcesses) return new(at, adapters, [], null, null);
            try { return new(at, adapters, ParseProcesses(await Query(tool, "gpu_uuid,pid,process_name,used_gpu_memory", true, ct).ConfigureAwait(false)), null, null); }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
            catch (Exception) { return new(at, adapters, [], null, "Compute process details unavailable from the driver."); }
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch (Exception) { return new(DateTimeOffset.Now, [], [], "GPU reading unavailable. The driver query failed or timed out; retrying automatically.", null); }
    }

    internal static async Task<GpuSample?> ReadVulkan(string runtime, GraphicsAdapter adapter, CancellationToken ct)
    {
        try
        {
            var output = await ReadTool(runtime, ["--list-devices"], ct).ConfigureAwait(false);
            var device = GraphicsAdapters.SelectDevice(GraphicsAdapters.ParseLlamaDevices(output.Output + "\n" + output.Error),
                adapter, ManagedLlamaRuntime.Vulkan);
            return device == null ? null : GraphicsAdapters.ReportedBudget(device);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch (Exception error) when (error is IOException or System.ComponentModel.Win32Exception or InvalidOperationException or OperationCanceledException)
        { return null; }
    }

    static async Task<string> Query(string tool, string fields, bool processes, CancellationToken ct, int timeoutSeconds = 3) =>
        (await ReadTool(tool, [$"--query-{(processes ? "compute-apps" : "gpu")}={fields}", "--format=csv,noheader,nounits"], ct, timeoutSeconds).ConfigureAwait(false)).Output;

    static async Task<(string Output, string Error)> ReadTool(string tool, string[] arguments, CancellationToken ct, int timeoutSeconds = 3)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
        timeout.CancelAfter(TimeSpan.FromSeconds(timeoutSeconds));
        using var process = new Process { StartInfo = new(tool) { UseShellExecute=false, CreateNoWindow=true,
            WorkingDirectory=Path.GetDirectoryName(tool)!, RedirectStandardOutput=true, RedirectStandardError=true } };
        foreach (var argument in arguments) process.StartInfo.ArgumentList.Add(argument);
        if (!process.Start()) throw new IOException("GPU query could not start.");
        try
        {
            var output = ReadBounded(process.StandardOutput, timeout.Token);
            var error = ReadBounded(process.StandardError, timeout.Token);
            await Task.WhenAll(output, error, process.WaitForExitAsync(timeout.Token)).ConfigureAwait(false);
            if (process.ExitCode != 0) throw new IOException("GPU driver query failed.");
            return (await output.ConfigureAwait(false), await error.ConfigureAwait(false));
        }
        finally { if (!process.HasExited) process.Kill(entireProcessTree:true); }
    }

    static async Task<string> ReadBounded(StreamReader reader, CancellationToken ct)
    {
        var text = new StringBuilder(); var buffer = new char[2048]; int count;
        while ((count = await reader.ReadAsync(buffer.AsMemory(), ct).ConfigureAwait(false)) > 0)
        {
            if (text.Length + count > 131072) throw new InvalidDataException("GPU query output exceeded its limit.");
            text.Append(buffer, 0, count);
        }
        return text.ToString();
    }

    public static double? Number(string value) => double.TryParse(value.Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out var n) && double.IsFinite(n) && n >= 0 ? n : null;

    public static GpuReading[] ParseAdapters(string csv) => Rows(csv).Select(row => {
        if (row.Length is not (7 or 8) || string.IsNullOrWhiteSpace(row[1])) throw new InvalidDataException("Malformed GPU telemetry.");
        var load = Number(row[3]);
        var driver = row.Length == 8 && Version.TryParse(row[7], out var version) ? version : null;
        return new GpuReading(row[1], row[2], load <= 100 ? load : null, Number(row[4]), Number(row[5]), Number(row[6]), driver);
    }).ToArray();

    public static GpuComputeProcess[] ParseProcesses(string csv) => Rows(csv).Select(row => {
        if (row.Length != 4 || !int.TryParse(row[1], out var pid) || pid <= 0) throw new InvalidDataException("Malformed GPU process telemetry.");
        return new GpuComputeProcess(row[0], pid, Path.GetFileName(row[2]), Number(row[3]));
    }).ToArray();

    static IEnumerable<string[]> Rows(string csv)
    {
        foreach (var line in csv.Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            var fields = new List<string>(); var field = new StringBuilder(); bool quoted = false;
            for (int i=0;i<line.Length;i++)
            {
                char ch=line[i];
                if(ch=='"') { if(quoted && i+1<line.Length && line[i+1]=='"') {field.Append('"');i++;} else quoted=!quoted; }
                else if(ch==',' && !quoted) {fields.Add(field.ToString().Trim());field.Clear();}
                else field.Append(ch);
            }
            if(quoted) throw new InvalidDataException("Malformed GPU CSV quoting.");
            fields.Add(field.ToString().Trim());yield return fields.ToArray();
        }
    }
}
