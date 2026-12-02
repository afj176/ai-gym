using System.Net;
using System.Text;
using AiGym;

/// <summary>
/// Checks for Hugging Face datasets against canned Hub answers, so they need no network.
/// Set AIGYM_LIVE_HUB=1 to also run the same flow against the real Hub.
/// </summary>
static class HubChecks
{
    sealed class FakeHub(Dictionary<string, (HttpStatusCode Status, byte[] Body, string? Location)> answers) : HttpMessageHandler
    {
        public readonly List<(string Url, bool Token)> Requests = [];
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            string url = request.RequestUri!.AbsoluteUri;
            Requests.Add((url, request.Headers.Authorization != null));
            if (!answers.TryGetValue(url, out var answer)) return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
            var response = new HttpResponseMessage(answer.Status) { Content = new ByteArrayContent(answer.Body) };
            if (answer.Location != null) response.Headers.Location = new Uri(answer.Location);
            return Task.FromResult(response);
        }
    }

    public static void Run(string root, Action<bool, string> check)
    {
        const string id = "acme/support-chats", main = "1111111111111111111111111111111111111111", parquet = "2222222222222222222222222222222222222222";
        // A real Parquet file for the fake Hub to serve.
        byte[] Shard(int start) => ParquetWriter.Flat([("question", true), ("answer", true), ("topic", true)],
            Enumerable.Range(start, 4).Select(i => new object?[] { "Question " + i, "Answer " + i, "topic-" + i % 2 }).ToList(), 4, codec: 1);
        byte[] first = Shard(0), second = Shard(4);
        (HttpStatusCode, byte[], string?) Json(string text) => (HttpStatusCode.OK, Encoding.UTF8.GetBytes(text), null);
        string File(string name) => $"{{\"dataset\":\"{id}\",\"config\":\"default\",\"split\":\"train\",\"url\":\"https://huggingface.co/datasets/{id}/resolve/refs%2Fconvert%2Fparquet/default/train/{name}\",\"filename\":\"{name}\",\"size\":{(name == "0000.parquet" ? first.Length : second.Length)}}}";
        var answers = new Dictionary<string, (HttpStatusCode, byte[], string?)>
        {
            ["https://huggingface.co/api/datasets?limit=50&full=true&sort=downloads&direction=-1&search=support%20chats&filter=task_categories%3Atext-generation"] = Json($"[{{\"id\":\"{id}\",\"gated\":false,\"downloads\":1234,\"likes\":5,\"lastModified\":\"2026-01-02T03:04:05.000Z\",\"cardData\":{{\"license\":\"cc-by-nc-4.0\"}},\"tags\":[\"size_categories:1K<n<10K\",\"format:parquet\",\"task_categories:text-generation\",\"language:en\"]}},{{\"id\":\"acme/locked\",\"gated\":\"manual\",\"tags\":[\"license:mit\"]}}]"),
            [$"https://huggingface.co/api/datasets/{id}"] = Json($"{{\"id\":\"{id}\",\"sha\":\"{main}\",\"gated\":false,\"cardData\":{{\"license\":\"cc-by-nc-4.0\"}},\"tags\":[]}}"),
            [$"https://huggingface.co/api/datasets/{id}/revision/refs%2Fconvert%2Fparquet"] = Json($"{{\"id\":\"{id}\",\"sha\":\"{parquet}\"}}"),
            [$"https://datasets-server.huggingface.co/parquet?dataset=acme%2Fsupport-chats"] = Json($"{{\"parquet_files\":[{File("0000.parquet")},{File("0001.parquet")},{{\"config\":\"default\",\"split\":\"test\",\"url\":\"https://huggingface.co/datasets/{id}/resolve/refs%2Fconvert%2Fparquet/default/test/0000.parquet\",\"size\":10}}]}}"),
            [$"https://datasets-server.huggingface.co/size?dataset=acme%2Fsupport-chats"] = Json($"{{\"size\":{{\"splits\":[{{\"config\":\"default\",\"split\":\"test\",\"num_rows\":2,\"num_bytes_parquet_files\":10}},{{\"config\":\"default\",\"split\":\"train\",\"num_rows\":8,\"num_bytes_parquet_files\":{first.Length + second.Length}}}]}}}}"),
            [$"https://datasets-server.huggingface.co/first-rows?dataset=acme%2Fsupport-chats&config=default&split=train"] = Json("{\"features\":[{\"name\":\"question\",\"type\":{\"dtype\":\"string\",\"_type\":\"Value\"}},{\"name\":\"answer\",\"type\":{\"dtype\":\"string\",\"_type\":\"Value\"}},{\"name\":\"turns\",\"type\":[{\"role\":{\"dtype\":\"string\"}}]}],\"rows\":[{\"row_idx\":0,\"row\":{\"question\":\"Question 0\",\"answer\":\"Answer 0\",\"turns\":[]}},{\"row_idx\":1,\"row\":{\"question\":\"Question 1\",\"answer\":\"Answer 1\",\"turns\":[]}}]}"),
            // Files are served from the pinned commit and redirect to a storage host, which must not see the token.
            [$"https://huggingface.co/datasets/{id}/resolve/{parquet}/default/train/0000.parquet"] = (HttpStatusCode.Found, [], "https://cas-bridge.xethub.hf.co/first"),
            ["https://cas-bridge.xethub.hf.co/first"] = (HttpStatusCode.OK, first, null),
            [$"https://huggingface.co/datasets/{id}/resolve/{parquet}/default/train/0001.parquet"] = (HttpStatusCode.Found, [], "https://cas-bridge.xethub.hf.co/second"),
            ["https://cas-bridge.xethub.hf.co/second"] = (HttpStatusCode.OK, second, null),
            ["https://huggingface.co/api/datasets?limit=50&full=true&sort=downloads&direction=-1&search=support%20chats"] = Json($"[{{\"id\":\"acme/locked\",\"gated\":\"manual\",\"tags\":[]}},{{\"id\":\"{id}\",\"gated\":false,\"downloads\":1234,\"cardData\":{{\"license\":\"mit\"}},\"tags\":[\"size_categories:1K<n<10K\"]}}]"),
                        ["https://huggingface.co/api/datasets/acme/elsewhere"] = (HttpStatusCode.Found, [], "https://example.com/steal"),
        };
        var hub = new FakeHub(answers);
        using var client = new HubDatasetClient(() => "hf_test", hub);
        T Wait<T>(Task<T> task) => task.GetAwaiter().GetResult();

        var found = Wait(client.Search("support chats", "text-generation", "", default));
        check(found.Length == 2 && found[0] is { Id: id, License: "cc-by-nc-4.0", NonCommercial: true, Size: "1K<n<10K", Downloads: 1234, Gated: false } && found[1] is { Gated: true, License: "mit" }, "search reads licence, size bucket, downloads and gating from the Hub's tags");
        var review = Wait(client.Review(id, default));
        check(review.Revision == main && review.ParquetRevision == parquet && review.Splits.Select(s => s.Split).SequenceEqual(["train", "test"]) && review.Splits[0].Rows == 8 && review.Files.Count(f => f.Split == "train") == 2, "review pins both commits and lists splits with training first");
        var preview = Wait(client.FirstRows(id, "default", "train", default));
        check(preview.Columns.SequenceEqual(["question", "answer", "turns"]) && preview.Types.SequenceEqual(["string", "string", "list"]) && preview.Rows.Length == 2, "first rows come with column names and types");
        long reported = 0;
        var download = Wait(client.Download(review, review.Splits[0], root, (done, _) => reported = done, default));
        check(download.Files == 2 && download.FilesAvailable == 2 && download.Paths.All(System.IO.File.Exists) && reported == first.Length + second.Length && download.Paths[0].Contains(parquet), "both Parquet files of the split are downloaded under the pinned commit");
        check(hub.Requests.Where(r => r.Url.Contains("xethub")).All(r => !r.Token) && hub.Requests.Where(r => r.Url.StartsWith("https://huggingface.co/") || r.Url.StartsWith("https://datasets-server.huggingface.co/")).All(r => r.Token), "the token is sent to the Hub and its viewer, never to the storage host");
        int before = hub.Requests.Count;
        Wait(client.Download(review, review.Splits[0], root, null, default));
        check(hub.Requests.Count == before, "files already downloaded are not fetched again");
        var table = DatasetSources.ReadParts(download.Paths, id + " · train", "Hugging Face");
        var (map, _, sure) = DatasetSources.Detect(table, DatasetSources.Profile(table));
        check(table.Rows.Count == 8 && table.File == id + " · train" && sure && map.Shape == SourceShapes.PromptResponse && DatasetSources.Convert(table, map).Examples.Count == 8, "the downloaded files read as one table and map to conversations");
        void Refuse(Func<Task> action, string name) { try { action().GetAwaiter().GetResult(); } catch (Exception e) when (e is IOException or InvalidDataException) { check(true, name); return; } throw new Exception("Expected refusal: " + name); }
        Refuse(() => client.Review("acme/elsewhere", default), "a redirect to a host that is not Hugging Face is refused");
        Refuse(() => client.Review("../evil", default), "a dataset ID that is not owner/name is refused");
        Refuse(() => client.Review("acme/missing", default), "a missing dataset is reported, not crashed on");

        // Autopilot runs the same steps as tools: search, review, import. Gated results are left out of search.
        var (searchSummary, _, searched) = AutopilotTools.Search(client, "support chats", default).GetAwaiter().GetResult();
        check(searched.Results.Length == 1 && searched.Results[0].Id == id && searchSummary.Contains(id), "Autopilot search leaves out gated datasets and names what it found");
        var (reviewSummary, reviewData, reviewed) = AutopilotTools.Review(client, id, default).GetAwaiter().GetResult();
        check(reviewed.Review.Splits[0].Split == "train" && reviewed.Preview is { Columns.Length: 3 } && reviewSummary.Contains("26,872") == false && reviewSummary.Contains("train with 8 rows") && System.Text.Json.JsonSerializer.Serialize(reviewData).Contains("\"sampleRows\""), "Autopilot review reports splits, columns and sample rows without downloading");
        try { AutopilotTools.Import(client, root, id, "validation", 100, null, default).GetAwaiter().GetResult(); throw new Exception("Expected rejection: missing split"); }
        catch (ArgumentException e) { check(e.Message.Contains("train, test"), "Autopilot import refuses a split the dataset does not have, naming the ones it has"); }
        var (importSummary, _, imported) = AutopilotTools.Import(client, root, id, "train", 6, null, default).GetAwaiter().GetResult();
        var source = System.IO.File.ReadAllText(Path.Combine(root, "datasets", imported.Dataset.Id + ".source"));
        check(imported.Dataset.Examples.Length == 6 && imported.Mapping.Shape == SourceShapes.PromptResponse && importSummary.Contains("not approved") && source.Contains("added by Autopilot") && GymDatasets.Load(root).Datasets.Any(x => x.Id == imported.Dataset.Id), "Autopilot import saves a checked dataset of the chosen size, marked as added by Autopilot and not approved");
        try { AutopilotTools.Search(client, "x", default).GetAwaiter().GetResult(); throw new Exception("Expected rejection: one-letter search"); } catch (ArgumentException) { check(true, "Autopilot search refuses a query that is too short"); }

        if (Environment.GetEnvironmentVariable("AIGYM_LIVE_HUB") != "1") return;
        using var live = new HubDatasetClient();
        var hits = Wait(live.Search("customer support", "", "", default));
        var real = Wait(live.Review("bitext/Bitext-customer-support-llm-chatbot-training-dataset", default));
        var rows = Wait(live.FirstRows(real.Id, real.Splits[0].Config, real.Splits[0].Split, default));
        var files = Wait(live.Download(real, real.Splits[0], root, null, default));
        var liveTable = DatasetSources.ReadParts(files.Paths, real.Id, "Hugging Face");
        var (liveMap, why, _) = DatasetSources.Detect(liveTable, DatasetSources.Profile(liveTable));
        var converted = DatasetSources.Convert(liveTable, liveMap);
        Console.WriteLine($"LIVE search {hits.Length} hits, first {hits[0].Id} ({hits[0].Size}, {hits[0].License}); review {real.Splits[0]} at {real.ParquetRevision[..7]}; preview {string.Join(",", rows.Columns)}; table {liveTable.Rows.Count:N0} rows; {liveMap.Shape} entity={liveMap.EntityColumn}: {why} -> {converted.Examples.Count:N0} conversations, removed {string.Join("; ", converted.Removed.Select(r => r.Key + "=" + r.Value))}");
        check(hits.Length > 0 && liveTable.Rows.Count == real.Splits[0].Rows && converted.Examples.Count > 20000, "live: a real dataset is found, reviewed, downloaded and converted");
    }
}
