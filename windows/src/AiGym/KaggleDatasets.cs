using System.IO.Compression;
using System.Net;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace AiGym;

// Kaggle datasets: search, list the files of a dataset, then download one file at a pinned version.
// A Kaggle dataset is a bundle of files with no row preview, so a file is previewed only after it is downloaded.
// Public datasets need no account. Nothing in a dataset is ever run.

public sealed record KaggleDataset(string Ref, string Title, string Subtitle, long Bytes, string License, double Usability, long Downloads, string Updated, int Version)
{
    public bool NonCommercial => Regex.IsMatch(License, @"\bNC\b|non-?commercial", RegexOptions.IgnoreCase);
}
public sealed record KaggleFile(string Name, long Bytes)
{
    /// <summary>Whether Add dataset can read this kind of file.</summary>
    public bool Readable => DatasetSources.Extensions.Contains(Path.GetExtension(Name).ToLowerInvariant());
}

public sealed class KaggleClient : IDisposable
{
    /// <summary>The most one file may take to download, and the most it may unpack to.</summary>
    public const long MaxDownloadBytes = 2048L * 1024 * 1024, MaxFileBytes = DatasetSources.MaxFileBytes;
    const string Api = "https://www.kaggle.com/api/v1/datasets";
    readonly HttpClient client;

    public KaggleClient(HttpMessageHandler? handler = null)
    {
        client = new(handler ?? new HttpClientHandler { AllowAutoRedirect = false, AutomaticDecompression = DecompressionMethods.None }) { Timeout = Timeout.InfiniteTimeSpan };
        client.DefaultRequestHeaders.UserAgent.ParseAdd("AiGym/1.2");
    }

    public static string Reference(string value)
    {
        if (!Regex.IsMatch(value, @"^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,95}/[a-zA-Z0-9][a-zA-Z0-9_.-]{0,95}$") || value.Contains("..")) throw new InvalidDataException("Enter a Kaggle dataset as owner/name.");
        return value;
    }
    public static Uri Page(string reference) => new("https://www.kaggle.com/datasets/" + Reference(reference));
    /// <summary>A file name from Kaggle as a safe relative path: no drive, no parent folder, no reserved characters.</summary>
    static string[] Parts(string name)
    {
        var parts = name.Replace('\\', '/').Split('/');
        if (name.Length is 0 or > 240 || parts.Any(p => p.Length == 0 || p is "." or ".." || p.EndsWith('.') || p.EndsWith(' ') || p.Any(c => c < 32 || "<>:\"|?*".Contains(c)) || Regex.IsMatch(p, @"^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(?:\.|$)", RegexOptions.IgnoreCase)))
            throw new InvalidDataException("Kaggle lists a file name that cannot be stored safely on this computer.");
        return parts;
    }

    async Task<HttpResponseMessage> Send(Uri uri, CancellationToken ct)
    {
        for (int redirects = 0; redirects < 6; redirects++)
        {
            // Kaggle answers on www.kaggle.com and hands file downloads to Google Cloud Storage.
            if (uri.Scheme != "https" || !uri.IsDefaultPort || uri.UserInfo.Length > 0 || uri.Host is not ("www.kaggle.com" or "storage.googleapis.com")) throw new IOException("Kaggle returned an unsupported download host.");
            using var request = new HttpRequestMessage(HttpMethod.Get, uri);
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct); timeout.CancelAfter(TimeSpan.FromSeconds(45));
            var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, timeout.Token).ConfigureAwait(false);
            if ((int)response.StatusCode is >= 300 and < 400 && response.Headers.Location is { } next) { uri = next.IsAbsoluteUri ? next : new Uri(uri, next); response.Dispose(); continue; }
            if (!response.IsSuccessStatusCode)
            {
                var code = response.StatusCode; response.Dispose();
                throw new IOException(code switch
                {
                    HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden or HttpStatusCode.NotFound => "Kaggle could not open this dataset. It may not exist, be private, or need its rules accepted on Kaggle's website first. Download it there and add the file as your own.",
                    HttpStatusCode.TooManyRequests => "Kaggle's rate limit was reached. Wait a minute before trying again.",
                    _ => $"Kaggle answered {(int)code}.",
                });
            }
            return response;
        }
        throw new IOException("Too many download redirects.");
    }

    async Task<JsonDocument> Json(string url, CancellationToken ct)
    {
        using var response = await Send(new Uri(url), ct).ConfigureAwait(false);
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct); timeout.CancelAfter(TimeSpan.FromSeconds(45));
        await using var stream = await response.Content.ReadAsStreamAsync(timeout.Token).ConfigureAwait(false);
        using var buffer = new MemoryStream(); var bytes = new byte[65536]; int read;
        while ((read = await stream.ReadAsync(bytes, timeout.Token).ConfigureAwait(false)) > 0) { if (buffer.Length + read > 32 * 1024 * 1024) throw new IOException("Kaggle's answer exceeds the supported size."); buffer.Write(bytes, 0, read); }
        try { return JsonDocument.Parse(buffer.ToArray()); }
        catch (JsonException error) { throw new IOException("Kaggle returned something that is not JSON.", error); }
    }

    static string Text(JsonElement e, string key) => e.ValueKind == JsonValueKind.Object && e.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() ?? "" : "";
    static double Number(JsonElement e, string key) => e.ValueKind == JsonValueKind.Object && e.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.Number && value.TryGetDouble(out double n) ? n : 0;
    static KaggleDataset Read(JsonElement e) => new(Text(e, "ref"), Text(e, "title"), Text(e, "subtitle"), (long)Number(e, "totalBytes"), Text(e, "licenseName"), Number(e, "usabilityRating"), (long)Number(e, "downloadCount"), Text(e, "lastUpdated"), (int)Number(e, "currentVersionNumber"));

    /// <summary>Searches by words, or opens one dataset when the query is an exact owner/name. Kaggle returns 20 per page.</summary>
    public async Task<KaggleDataset[]> Search(string query, CancellationToken ct)
    {
        query = query.Trim();
        if (Regex.IsMatch(query, @"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")) return [await View(query, ct).ConfigureAwait(false)];
        using var document = await Json(Api + "/list?page=1&search=" + Uri.EscapeDataString(query), ct).ConfigureAwait(false);
        if (document.RootElement.ValueKind != JsonValueKind.Array) throw new IOException("Kaggle returned an unexpected search result.");
        return [.. document.RootElement.EnumerateArray().Select(Read).Where(d => Regex.IsMatch(d.Ref, @"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"))];
    }

    /// <summary>Licence, size and the current version, which downloads are pinned to.</summary>
    public async Task<KaggleDataset> View(string reference, CancellationToken ct)
    {
        using var document = await Json(Api + "/view/" + Reference(reference), ct).ConfigureAwait(false);
        var dataset = Read(document.RootElement);
        if (dataset.Version < 1) throw new IOException("Kaggle did not return a version to pin this dataset to.");
        return dataset with { Ref = reference };
    }

    /// <summary>The files of a dataset with their sizes, up to 2,000.</summary>
    public async Task<KaggleFile[]> Files(string reference, CancellationToken ct)
    {
        var files = new List<KaggleFile>(); string token = "";
        for (int page = 0; page < 20; page++)
        {
            using var document = await Json(Api + "/list/" + Reference(reference) + (token.Length > 0 ? "?pageToken=" + Uri.EscapeDataString(token) : ""), ct).ConfigureAwait(false);
            if (document.RootElement.TryGetProperty("datasetFiles", out var list) && list.ValueKind == JsonValueKind.Array)
                foreach (var file in list.EnumerateArray()) if (Text(file, "name") is { Length: > 0 } name) files.Add(new(name, (long)Number(file, "totalBytes")));
            token = Text(document.RootElement, "nextPageToken");
            if (token.Length == 0) break;
        }
        return [.. files];
    }

    /// <summary>
    /// Downloads one file of a dataset at a pinned version into <paramref name="root"/> and returns where it is.
    /// Kaggle sends large files zipped; the one file inside is unpacked. A file already there is reused.
    /// </summary>
    public async Task<string> Download(KaggleDataset dataset, KaggleFile file, string root, Action<long, long>? progress, CancellationToken ct)
    {
        if (!file.Readable) throw new InvalidDataException($"{file.Name} is not a JSONL, JSON, CSV, TSV or Parquet file.");
        if (file.Bytes > MaxFileBytes) throw new IOException($"{file.Name} is larger than 4 GiB.");
        string folder = Path.GetFullPath(Path.Combine([root, "dataset-sources", "kaggle", .. Reference(dataset.Ref).Split('/'), "v" + dataset.Version]));
        string target = Path.GetFullPath(Path.Combine([folder, .. Parts(file.Name)]));
        if (!target.StartsWith(folder + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)) throw new IOException("A file would be stored outside the dataset folder.");
        if (File.Exists(target) && new FileInfo(target).Length == file.Bytes) { progress?.Invoke(file.Bytes, file.Bytes); return target; }
        Directory.CreateDirectory(Path.GetDirectoryName(target)!);
        string part = target + "." + Guid.NewGuid().ToString("N") + ".part", unpacked = part + ".out";
        try
        {
            var uri = new Uri($"{Api}/download/{dataset.Ref}/{Uri.EscapeDataString(file.Name)}?datasetVersionNumber={dataset.Version}");
            using (var response = await Send(uri, ct).ConfigureAwait(false))
            {
                long total = response.Content.Headers.ContentLength ?? file.Bytes, written = 0;
                await using var input = await response.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
                await using var output = new FileStream(part, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1 << 16, true);
                var buffer = new byte[1 << 16];
                while (true)
                {
                    using var stall = CancellationTokenSource.CreateLinkedTokenSource(ct); stall.CancelAfter(TimeSpan.FromSeconds(60));
                    int read = await input.ReadAsync(buffer, stall.Token).ConfigureAwait(false);
                    if (read == 0) break;
                    written += read;
                    if (written > MaxDownloadBytes) throw new IOException($"{file.Name} is more than 2 GiB to download.");
                    await output.WriteAsync(buffer.AsMemory(0, read), ct).ConfigureAwait(false);
                    progress?.Invoke(written, Math.Max(total, written));
                }
                if (response.Content.Headers.ContentLength is { } expected && written != expected) throw new IOException("The download ended early. Try again.");
            }
            // A zip starts with "PK\x03\x04". Only the entry with the wanted file name is unpacked, to a path chosen here, never one from the archive.
            bool zipped;
            using (var probe = File.OpenRead(part)) { var magic = new byte[4]; zipped = probe.Read(magic) == 4 && magic[0] == 0x50 && magic[1] == 0x4B && magic[2] == 0x03 && magic[3] == 0x04; }
            if (zipped && !file.Name.EndsWith(".zip", StringComparison.OrdinalIgnoreCase))
            {
                using var archive = ZipFile.OpenRead(part);
                string wanted = Path.GetFileName(file.Name.Replace('\\', '/'));
                var entry = archive.Entries.FirstOrDefault(e => string.Equals(Path.GetFileName(e.FullName.Replace('\\', '/')), wanted, StringComparison.OrdinalIgnoreCase)) ?? throw new IOException("The archive Kaggle sent does not hold " + wanted + ".");
                if (entry.Length > MaxFileBytes) throw new IOException($"{file.Name} unpacks to more than 4 GiB.");
                await using (var source = entry.Open())
                await using (var output = new FileStream(unpacked, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1 << 16, true))
                {
                    var buffer = new byte[1 << 16]; long written = 0; int read;
                    while ((read = await source.ReadAsync(buffer, ct).ConfigureAwait(false)) > 0)
                    {
                        // The declared size is not trusted: stop a zip that keeps unpacking.
                        if ((written += read) > MaxFileBytes) throw new IOException($"{file.Name} unpacks to more than 4 GiB.");
                        await output.WriteAsync(buffer.AsMemory(0, read), ct).ConfigureAwait(false);
                    }
                }
                File.Move(unpacked, target, true);
            }
            else File.Move(part, target, true);
            return target;
        }
        finally
        {
            if (File.Exists(part)) File.Delete(part);
            if (File.Exists(unpacked)) File.Delete(unpacked);
        }
    }

    public void Dispose() => client.Dispose();
}
