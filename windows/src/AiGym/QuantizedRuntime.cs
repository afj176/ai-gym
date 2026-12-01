using System.Text.Json;

namespace AiGym;

public static class QuantizedRuntime
{
    public static string ManagedPython => Path.Combine(Store.Root,"runtimes","quantized-text","Scripts","python.exe");
    /// <summary>Written by scripts/Setup-QuantizedRuntime.py, which uses the same two names.</summary>
    public const string Marker = "aigym-quantized-runtime.json";
    /// <summary>The marker name used before AI Gym was its own app. A runtime prepared then still counts as prepared.</summary>
    public const string LegacyMarker = "dbcowboy-quantized-runtime.json";
    public static bool IsPrepared
    {
        get
        {
            try
            {
                var folder=Path.Combine(Store.Root,"runtimes","quantized-text");
                var marker=Path.Combine(folder,Marker);if(!File.Exists(marker))marker=Path.Combine(folder,LegacyMarker);
                using var doc=JsonDocument.Parse(File.ReadAllText(marker));
                return File.Exists(ManagedPython)&&doc.RootElement.TryGetProperty("ready",out var ready)&&ready.ValueKind==JsonValueKind.True;
            }
            catch(Exception e) when(e is IOException or UnauthorizedAccessException or JsonException){return false;}
        }
    }

    public static async Task<string> Prepare(string sourcePython, string scripts, CancellationToken cancellation, Action<string> progress,
        string? managedFolder = null)
    {
        var folder=managedFolder ?? Path.Combine(Store.Root,"runtimes","quantized-text");
        var targetPython = Path.Combine(folder, "Scripts", "python.exe");
        var logFolder = managedFolder == null ? Path.Combine(Store.Root, "runtime-setup") : Path.Combine(Store.Root, "runtime-setup", Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(logFolder);
        var manifest=Path.Combine(logFolder,"quantized-status.json");
        var log=Path.Combine(logFolder,"quantized-setup.log");
        if(File.Exists(manifest))File.WriteAllText(manifest,"{}");
        using var process=OwnedModelProcess.Start(sourcePython,[Path.Combine(scripts,"Setup-QuantizedRuntime.py"),"--target",folder,"--manifest",manifest],log);
        using var timeout=CancellationTokenSource.CreateLinkedTokenSource(cancellation);timeout.CancelAfter(TimeSpan.FromMinutes(15));
        string message="Preparing quantized runtime…";bool ready=false;
        try
        {
            while(true)
            {
                timeout.Token.ThrowIfCancellationRequested();
                try
                {
                    using var doc=JsonDocument.Parse(File.ReadAllText(manifest));
                    if(doc.RootElement.TryGetProperty("status",out var status))message=status.GetString()??message;
                    ready=doc.RootElement.TryGetProperty("ready",out var value)&&value.ValueKind==JsonValueKind.True;
                    progress(message);
                }catch(Exception e) when(e is IOException or JsonException or UnauthorizedAccessException) { }
                if(process.Process.HasExited)break;
                await Task.Delay(500,timeout.Token);
            }
            if(process.ExitCode!=0 || !ready || !File.Exists(targetPython))throw new InvalidOperationException(message+" Setup log: "+log);
            return targetPython;
        }
        catch(OperationCanceledException) when(!cancellation.IsCancellationRequested){throw new TimeoutException("Quantized runtime setup exceeded 15 minutes. Setup log: "+log);}
    }
}
