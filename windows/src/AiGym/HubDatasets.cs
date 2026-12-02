using System.Net;
using System.Net.Http.Headers;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace AiGym;

// Hugging Face datasets: search, review before download, then fetch one split as Parquet at a pinned commit.
// Only metadata and Parquet files are fetched. A dataset's loading script or other code is never downloaded or run.

public sealed record HubDataset(string Id, string License, string[] Tags, long Downloads, long Likes, string Updated, bool Gated)
{
    public string Name => Id.Split('/').Last();
    public string Publisher => Id.Contains('/') ? Id.Split('/')[0] : "";
    IEnumerable<string> Tagged(string prefix) => Tags.Where(t => t.StartsWith(prefix, StringComparison.Ordinal)).Select(t => t[prefix.Length..]);
    /// <summary>The Hub's size bucket, such as 10K&lt;n&lt;100K. Search results carry no exact row count.</summary>
    public string Size => Tagged("size_categories:").FirstOrDefault() ?? "";
    public string[] Tasks => [.. Tagged("task_categories:")];
    public string[] Formats => [.. Tagged("format:")];
    public string[] Languages => [.. Tagged("language:")];
    public bool NonCommercial => License.Contains("-nc", StringComparison.OrdinalIgnoreCase);
}
public sealed record HubSplit(string Config, string Split, long Rows, long ParquetBytes)
{
    public override string ToString() => $"{(Config == "default" ? "" : Config + " · ")}{Split} · {Rows:N0} rows · {HubDatasetClient.Size(ParquetBytes)}";
}
public sealed record HubParquetFile(string Config, string Split, string Path, long Size);
/// <summary>Everything known before download. <see cref="ParquetRevision"/> is the commit of the Hub's Parquet copy that files are fetched from.</summary>
public sealed record HubDatasetReview(string Id, string Revision, string ParquetRevision, string License, bool Gated, HubSplit[] Splits, HubParquetFile[] Files);
public sealed record HubPreview(string[] Columns, string[] Types, JsonElement[][] Rows);
public sealed record HubDownload(string[] Paths, int Files, int FilesAvailable, long Bytes);

public sealed class HubDatasetClient : IDisposable
{
    /// <summary>One split is downloaded up to this size; later Parquet files of a larger split are left on the Hub.</summary>
    public const long MaxDownloadBytes = 256L * 1024 * 1024;
    const string Api = "https://huggingface.co/api/datasets", Viewer = "https://datasets-server.huggingface.co";
    readonly HttpClient client;
    readonly Func<string> token;

    public HubDatasetClient(Func<string>? token = null, HttpMessageHandler? handler = null)
    {
        this.token = token ?? (() => "");
        client = new(handler ?? new HttpClientHandler { AllowAutoRedirect = false, AutomaticDecompression = DecompressionMethods.None }) { Timeout = Timeout.InfiniteTimeSpan };
        client.DefaultRequestHeaders.UserAgent.ParseAdd("AiGym/1.2");
    }

    public static string Size(long bytes) => bytes >= 1L << 30 ? $"{bytes / (double)(1L << 30):0.0} GB" : bytes >= 1L << 20 ? $"{bytes / 1048576d:0.0} MB" : bytes >= 1024 ? $"{bytes / 1024d:0} KB" : $"{bytes:N0} bytes";
    public static string Repo(string value)
    {
        // Dataset IDs are owner/name; a few old ones have no owner.
        if (!Regex.IsMatch(value, @"^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,95}(/[a-zA-Z0-9][a-zA-Z0-9_.-]{0,95})?$") || value.Contains("..")) throw new InvalidDataException("Enter a Hugging Face dataset ID such as owner/name.");
        return value;
    }
    static string Part(string value) => Regex.IsMatch(value, @"^[A-Za-z0-9][A-Za-z0-9_.+-]{0,119}$") && !value.Contains("..") ? value : throw new InvalidDataException("The Hub returned a subset, split or file name that cannot be stored safely.");
    public static Uri Page(string id) => new("https://huggingface.co/datasets/" + Repo(id));

    async Task<HttpResponseMessage> Send(Uri uri, long offset, CancellationToken ct)
    {
        for (int redirects = 0; redirects < 6; redirects++)
        {
            bool hub = uri.Host is "huggingface.co" or "datasets-server.huggingface.co";
            if (uri.Scheme != "https" || !uri.IsDefaultPort || uri.UserInfo.Length > 0 || !(hub || uri.Host.EndsWith(".huggingface.co", StringComparison.OrdinalIgnoreCase) || uri.Host.EndsWith(".hf.co", StringComparison.OrdinalIgnoreCase))) throw new IOException("The Hub returned an unsupported download host.");
            using var request = new HttpRequestMessage(HttpMethod.Get, uri);
            // The token goes to the Hub and its dataset viewer only, never to the storage hosts they redirect to.
            if (hub && token() is { Length: > 0 } secret) request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", secret);
            if (offset > 0) request.Headers.Range = new RangeHeaderValue(offset, null);
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct); timeout.CancelAfter(TimeSpan.FromSeconds(45));
            var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, timeout.Token).ConfigureAwait(false);
            if ((int)response.StatusCode is >= 300 and < 400 && response.Headers.Location is { } next) { uri = next.IsAbsoluteUri ? next : new Uri(uri, next); response.Dispose(); continue; }
            if (!response.IsSuccessStatusCode)
            {
                var code = response.StatusCode; response.Dispose();
                throw new IOException(code switch
                {
                    HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden => "This dataset needs access. Open its page on Hugging Face to accept its terms, then add a Hugging Face read token under Models › Find models.",
                    HttpStatusCode.NotFound => "The dataset was not found, or your account cannot open it.",
                    HttpStatusCode.TooManyRequests => "Hugging Face rate limit reached. Wait a minute before trying again.",
                    _ when uri.Host.StartsWith("datasets-server", StringComparison.Ordinal) => "Hugging Face has no preview of this dataset, so it cannot be reviewed here. Download its files from the dataset page and add them as your own files.",
                    _ => $"Hugging Face answered {(int)code}.",
                });
            }
            return response;
        }
        throw new IOException("Too many download redirects.");
    }

    async Task<JsonDocument> Json(string url, CancellationToken ct)
    {
        using var response = await Send(new Uri(url), 0, ct).ConfigureAwait(false);
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(ct); timeout.CancelAfter(TimeSpan.FromSeconds(45));
        await using var stream = await response.Content.ReadAsStreamAsync(timeout.Token).ConfigureAwait(false);
        using var buffer = new MemoryStream(); var bytes = new byte[65536]; int read;
        while ((read = await stream.ReadAsync(bytes, timeout.Token).ConfigureAwait(false)) > 0) { if (buffer.Length + read > 32 * 1024 * 1024) throw new IOException("Hub metadata exceeds the supported size."); buffer.Write(bytes, 0, read); }
        try { return JsonDocument.Parse(buffer.ToArray()); }
        catch (JsonException error) { throw new IOException("Hugging Face returned something that is not JSON.", error); }
    }

    static string Text(JsonElement e, string key) => e.ValueKind == JsonValueKind.Object && e.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() ?? "" : "";
    static long Number(JsonElement e, string key) => e.ValueKind == JsonValueKind.Object && e.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.Number && value.TryGetInt64(out long n) ? n : 0;
    static bool Gate(JsonElement e) => e.TryGetProperty("gated", out var gate) && gate.ValueKind is not (JsonValueKind.False or JsonValueKind.Null);
    static string License(JsonElement e, string[] tags)
    {
        if (e.TryGetProperty("cardData", out var card) && card.ValueKind == JsonValueKind.Object && card.TryGetProperty("license", out var license))
        {
            if (license.ValueKind == JsonValueKind.String) return license.GetString() ?? "";
            if (license.ValueKind == JsonValueKind.Array) return string.Join(", ", license.EnumerateArray().Where(x => x.ValueKind == JsonValueKind.String).Select(x => x.GetString()));
        }
        return tags.FirstOrDefault(t => t.StartsWith("license:", StringComparison.Ordinal))?["license:".Length..] ?? "";
    }
    static HubDataset Read(JsonElement e)
    {
        string[] tags = e.TryGetProperty("tags", out var list) && list.ValueKind == JsonValueKind.Array ? [.. list.EnumerateArray().Where(t => t.ValueKind == JsonValueKind.String).Select(t => t.GetString()!)] : [];
        return new(Text(e, "id"), License(e, tags), tags, Number(e, "downloads"), Number(e, "likes"), Text(e, "lastModified"), Gate(e));
    }

    /// <summary>Searches by words, or opens one dataset when the query is an exact owner/name ID. Sorted by downloads.</summary>
    public async Task<HubDataset[]> Search(string query, string task, string license, CancellationToken ct)
    {
        query = query.Trim();
        if (Regex.IsMatch(query, @"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"))
        {
            using var direct = await Json(Api + "/" + Repo(query), ct).ConfigureAwait(false);
            return [Read(direct.RootElement)];
        }
        string url = Api + "?limit=50&full=true&sort=downloads&direction=-1&search=" + Uri.EscapeDataString(query);
        if (task.Length > 0) url += "&filter=" + Uri.EscapeDataString("task_categories:" + task);
        if (license.Length > 0) url += "&filter=" + Uri.EscapeDataString("license:" + license);
        using var document = await Json(url, ct).ConfigureAwait(false);
        if (document.RootElement.ValueKind != JsonValueKind.Array) throw new IOException("Hugging Face returned an unexpected search result.");
        return [.. document.RootElement.EnumerateArray().Select(Read).Where(d => d.Id.Length > 0)];
    }

    /// <summary>Commit, licence, access, and every subset and split with its row count and Parquet size.</summary>
    public async Task<HubDatasetReview> Review(string id, CancellationToken ct)
    {
        Repo(id);
        string revision, license; bool gated;
        using (var info = await Json(Api + "/" + id, ct).ConfigureAwait(false))
        {
            revision = Text(info.RootElement, "sha"); gated = Gate(info.RootElement); license = Read(info.RootElement).License;
        }
        string parquetRevision;
        using (var converted = await Json(Api + "/" + id + "/revision/" + Uri.EscapeDataString("refs/convert/parquet"), ct).ConfigureAwait(false)) parquetRevision = Text(converted.RootElement, "sha");
        if (!Regex.IsMatch(revision, "^[a-f0-9]{40}$") || !Regex.IsMatch(parquetRevision, "^[a-f0-9]{40}$")) throw new IOException("Hugging Face did not return a commit to pin this dataset to.");
        var files = new List<HubParquetFile>();
        using (var parquet = await Json(Viewer + "/parquet?dataset=" + Uri.EscapeDataString(id), ct).ConfigureAwait(false))
        {
            if (!parquet.RootElement.TryGetProperty("parquet_files", out var list) || list.ValueKind != JsonValueKind.Array) throw new IOException("Hugging Face lists no Parquet files for this dataset.");
            foreach (var file in list.EnumerateArray())
            {
                // The path is taken from the listed URL but the commit is ours, so every file comes from the pinned commit.
                var match = Regex.Match(Text(file, "url"), @"/resolve/refs%2Fconvert%2Fparquet/(.+)$");
                if (!match.Success) continue;
                string path = Uri.UnescapeDataString(match.Groups[1].Value);
                foreach (var part in path.Split('/')) Part(part);
                files.Add(new(Text(file, "config"), Text(file, "split"), path, Number(file, "size")));
            }
        }
        var splits = new List<HubSplit>();
        using (var size = await Json(Viewer + "/size?dataset=" + Uri.EscapeDataString(id), ct).ConfigureAwait(false))
            if (size.RootElement.TryGetProperty("size", out var body) && body.TryGetProperty("splits", out var list) && list.ValueKind == JsonValueKind.Array)
                foreach (var split in list.EnumerateArray())
                    splits.Add(new(Text(split, "config"), Text(split, "split"), Number(split, "num_rows"), Number(split, "num_bytes_parquet_files")));
        // Keep only splits that have files to download, training splits first.
        splits = [.. splits.Where(s => files.Any(f => f.Config == s.Config && f.Split == s.Split)).OrderBy(s => s.Split.StartsWith("train", StringComparison.OrdinalIgnoreCase) ? 0 : 1)];
        if (splits.Count == 0) throw new IOException("Hugging Face lists no downloadable split for this dataset.");
        return new(id, revision, parquetRevision, license, gated, [.. splits], [.. files]);
    }

    /// <summary>The first rows of a split with their column types, from the Hub's dataset viewer. Nothing is downloaded to disk.</summary>
    public async Task<HubPreview> FirstRows(string id, string config, string split, CancellationToken ct)
    {
        using var document = await Json($"{Viewer}/first-rows?dataset={Uri.EscapeDataString(Repo(id))}&config={Uri.EscapeDataString(config)}&split={Uri.EscapeDataString(split)}", ct).ConfigureAwait(false);
        var root = document.RootElement;
        if (!root.TryGetProperty("features", out var features) || !root.TryGetProperty("rows", out var rows)) throw new IOException("Hugging Face returned no preview rows.");
        static string Type(JsonElement type) => type.ValueKind switch
        {
            JsonValueKind.Array => "list",
            JsonValueKind.Object when type.TryGetProperty("dtype", out var dtype) && dtype.ValueKind == JsonValueKind.String => dtype.GetString()!,
            JsonValueKind.Object when type.TryGetProperty("_type", out var kind) && kind.ValueKind == JsonValueKind.String => kind.GetString()!.ToLowerInvariant(),
            JsonValueKind.Object => "struct",
            _ => "",
        };
        string[] columns = [.. features.EnumerateArray().Select(f => Text(f, "name"))];
        string[] types = [.. features.EnumerateArray().Select(f => f.TryGetProperty("type", out var type) ? Type(type) : "")];
        var cells = rows.EnumerateArray().Take(100).Select(r => r.TryGetProperty("row", out var row) ? columns.Select(c => row.TryGetProperty(c, out var cell) ? cell.Clone() : default).ToArray() : new JsonElement[columns.Length]).ToArray();
        return new(columns, types, cells);
    }

    /// <summary>
    /// Downloads a split's Parquet files, in order, into <paramref name="root"/> until <see cref="MaxDownloadBytes"/> would be passed.
    /// Files already there with the right size are reused. Each file is written beside its target and renamed when complete.
    /// </summary>
    public async Task<HubDownload> Download(HubDatasetReview review, HubSplit split, string root, Action<long, long>? progress, CancellationToken ct)
    {
        var all = review.Files.Where(f => f.Config == split.Config && f.Split == split.Split).OrderBy(f => f.Path, StringComparer.Ordinal).ToArray();
        var chosen = new List<HubParquetFile>(); long total = 0;
        foreach (var file in all) { if (chosen.Count > 0 && total + file.Size > MaxDownloadBytes) break; chosen.Add(file); total += file.Size; }
        if (chosen.Count == 0) throw new IOException("This split has no Parquet files.");
        if (total > 4 * MaxDownloadBytes) throw new IOException($"The first file of this split is {Size(total)}, which is too large to open here.");
        string folder = Path.Combine(root, "dataset-sources", "huggingface", Repo(review.Id).Replace('/', Path.DirectorySeparatorChar), review.ParquetRevision);
        var paths = new List<string>(); long done = 0;
        foreach (var file in chosen)
        {
            string target = Path.GetFullPath(Path.Combine(folder, file.Path.Replace('/', Path.DirectorySeparatorChar)));
            if (!target.StartsWith(Path.GetFullPath(folder) + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)) throw new IOException("A file would be stored outside the dataset folder.");
            paths.Add(target);
            if (File.Exists(target) && new FileInfo(target).Length == file.Size) { done += file.Size; progress?.Invoke(done, total); continue; }
            Directory.CreateDirectory(Path.GetDirectoryName(target)!);
            string part = target + "." + Guid.NewGuid().ToString("N") + ".part";
            try
            {
                var uri = new Uri($"https://huggingface.co/datasets/{review.Id}/resolve/{review.ParquetRevision}/{string.Join('/', file.Path.Split('/').Select(Uri.EscapeDataString))}");
                using var response = await Send(uri, 0, ct).ConfigureAwait(false);
                await using var input = await response.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
                await using (var output = new FileStream(part, FileMode.CreateNew, FileAccess.Write, FileShare.None, 1 << 16, true))
                {
                    var buffer = new byte[1 << 16]; long written = 0;
                    while (true)
                    {
                        using var stall = CancellationTokenSource.CreateLinkedTokenSource(ct); stall.CancelAfter(TimeSpan.FromSeconds(60));
                        int read = await input.ReadAsync(buffer, stall.Token).ConfigureAwait(false);
                        if (read == 0) break;
                        written += read;
                        if (written > file.Size) throw new IOException("A file is larger than Hugging Face listed.");
                        await output.WriteAsync(buffer.AsMemory(0, read), ct).ConfigureAwait(false);
                        progress?.Invoke(done + written, total);
                    }
                    if (written != file.Size) throw new IOException("The download ended early. Try again.");
                }
                File.Move(part, target, true);
                done += file.Size;
            }
            finally { if (File.Exists(part)) File.Delete(part); }
        }
        return new([.. paths], chosen.Count, all.Length, total);
    }

    public void Dispose() => client.Dispose();
}
