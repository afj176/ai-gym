using System.Diagnostics;
using System.Text;
using System.Text.Json;

namespace AiGym;

/// <summary>Token lengths of conversations, counted by shared/runtime/Count-Tokens.py with a local base model's tokenizer.</summary>
public sealed record TokenLengths(int[] Counts)
{
    public int Median => Counts.Length == 0 ? 0 : Counts.Order().ElementAt(Counts.Length / 2);
    public int Percentile95 => Counts.Length == 0 ? 0 : Counts.Order().ElementAt(Math.Min(Counts.Length - 1, (int)Math.Ceiling(Counts.Length * .95) - 1));
    public int Longest => Counts.Length == 0 ? 0 : Counts.Max();
    public int Over(int limit) => Counts.Count(c => c > limit);

    /// <summary>Counts in <paramref name="buckets"/> equal-width bins from 0 to the longest, for a small bar chart.</summary>
    public int[] Histogram(int buckets)
    {
        var bins = new int[buckets];
        if (Counts.Length == 0) return bins;
        double width = Math.Max(1, Longest) / (double)buckets;
        foreach (int c in Counts) bins[Math.Min(buckets - 1, (int)(c / width))]++;
        return bins;
    }
}

public static class DatasetTokens
{
    /// <summary>The training lengths Training lab offers; conversations longer than the chosen one stop a run.</summary>
    public static readonly int[] TrainingLengths = [512, 1024, 2048, 4096];

    public static async Task<TokenLengths> Count(string python, string script, string baseModel, IReadOnlyList<GymExample> examples, CancellationToken ct)
    {
        if (string.IsNullOrWhiteSpace(python) || !File.Exists(python)) throw new InvalidOperationException("Set up Python in Training lab first; token counting uses the same Python as training.");
        if (string.IsNullOrWhiteSpace(baseModel) || !Directory.Exists(baseModel)) throw new InvalidOperationException("Choose a local Transformers base model in Training lab first; tokens are counted with its tokenizer.");
        string folder = Path.Combine(Path.GetTempPath(), "aigym-tokens-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(folder);
        try
        {
            string input = Path.Combine(folder, "input.jsonl"), output = Path.Combine(folder, "counts.json");
            await File.WriteAllTextAsync(input, string.Concat(examples.Select(x => JsonSerializer.Serialize(new { messages = x.messages }) + "\n")), new UTF8Encoding(false), ct);
            var start = new ProcessStartInfo(python) { RedirectStandardError = true, RedirectStandardOutput = true, UseShellExecute = false, CreateNoWindow = true };
            foreach (var argument in new[] { "-u", script, "--base", baseModel, "--input", input, "--output", output }) start.ArgumentList.Add(argument);
            using var process = Process.Start(start) ?? throw new InvalidOperationException("Python could not be started.");
            using var stop = ct.Register(() => { try { process.Kill(true); } catch (InvalidOperationException) { } });
            var error = process.StandardError.ReadToEndAsync(ct);
            _ = process.StandardOutput.ReadToEndAsync(ct);
            await process.WaitForExitAsync(ct);
            if (process.ExitCode != 0)
            {
                string reason = (await error).Trim().Split('\n').LastOrDefault()?.Trim() ?? "";
                throw new InvalidOperationException("Tokens could not be counted. " + (reason.Length > 0 ? reason : "Python stopped without a message."));
            }
            using var document = JsonDocument.Parse(await File.ReadAllTextAsync(output, ct));
            int[] counts = [.. document.RootElement.GetProperty("counts").EnumerateArray().Select(x => x.GetInt32())];
            if (counts.Length != examples.Count) throw new InvalidDataException("Token counts do not line up with the conversations.");
            return new(counts);
        }
        finally { try { Directory.Delete(folder, true); } catch (IOException) { } }
    }
}
