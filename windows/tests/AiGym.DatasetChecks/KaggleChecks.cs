using System.IO.Compression;
using System.Net;
using System.Text;
using AiGym;

/// <summary>
/// Checks for Kaggle datasets against canned answers, so they need no network.
/// Set AIGYM_LIVE_HUB=1 to also run the same flow against the real Kaggle.
/// </summary>
static class KaggleChecks
{
    sealed class FakeKaggle(Dictionary<string, (HttpStatusCode Status, byte[] Body, string? Location)> answers) : HttpMessageHandler
    {
        public int Requests;
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            Requests++;
            if (!answers.TryGetValue(request.RequestUri!.AbsoluteUri, out var answer)) return Task.FromResult(new HttpResponseMessage(HttpStatusCode.Forbidden));
            var response = new HttpResponseMessage(answer.Status) { Content = new ByteArrayContent(answer.Body) };
            if (answer.Location != null) response.Headers.Location = new Uri(answer.Location);
            return Task.FromResult(response);
        }
    }

    public static void Run(string root, Action<bool, string> check)
    {
        const string reference = "acme/support-tweets", api = "https://www.kaggle.com/api/v1/datasets";
        byte[] csv = Encoding.UTF8.GetBytes("tweet_id,inbound,text,in_response_to_tweet_id\n1,True,It is broken,\n2,False,Sorry! Try a restart,1\n3,True,Still broken,\n4,False,We will replace it,3\n");
        byte[] Zip(params (string Name, byte[] Body)[] entries)
        {
            using var memory = new MemoryStream();
            using (var archive = new ZipArchive(memory, ZipArchiveMode.Create, true))
                foreach (var (name, body) in entries) { using var stream = archive.CreateEntry(name).Open(); stream.Write(body); }
            return memory.ToArray();
        }
        // Kaggle zips large files. The archive here also carries an entry that tries to climb out of its folder.
        byte[] zipped = Zip(("../../evil.csv", Encoding.UTF8.GetBytes("a,b\n1,2\n")), ("big.csv", csv));
        (HttpStatusCode, byte[], string?) Json(string text) => (HttpStatusCode.OK, Encoding.UTF8.GetBytes(text), null);
        string dataset = $"{{\"ref\":\"{reference}\",\"title\":\"Support tweets\",\"subtitle\":\"Replies from brands\",\"totalBytes\":4096,\"licenseName\":\"CC BY-NC-SA 4.0\",\"usabilityRating\":0.91,\"downloadCount\":560,\"lastUpdated\":\"2025-03-04T05:06:07Z\",\"currentVersionNumber\":7}}";
        var answers = new Dictionary<string, (HttpStatusCode, byte[], string?)>
        {
            [api + "/list?page=1&search=support%20tweets"] = Json($"[{dataset},{{\"ref\":\"bad ref\",\"title\":\"ignored\"}}]"),
            [api + "/view/" + reference] = Json(dataset),
            [api + "/list/" + reference] = Json("{\"datasetFiles\":[{\"name\":\"sample.csv\",\"totalBytes\":" + csv.Length + "},{\"name\":\"twcs/big.csv\",\"totalBytes\":" + csv.Length + "}],\"nextPageToken\":\"next\"}"),
            [api + "/list/" + reference + "?pageToken=next"] = Json("{\"datasetFiles\":[{\"name\":\"notes.pdf\",\"totalBytes\":9},{\"name\":\"..\\\\..\\\\climb.csv\",\"totalBytes\":9}],\"nextPageToken\":\"\"}"),
            [api + "/download/" + reference + "/sample.csv?datasetVersionNumber=7"] = (HttpStatusCode.Found, [], "https://storage.googleapis.com:443/bucket/sample.csv?sig=1"),
            ["https://storage.googleapis.com/bucket/sample.csv?sig=1"] = (HttpStatusCode.OK, csv, null),
            [api + "/download/" + reference + "/twcs%2Fbig.csv?datasetVersionNumber=7"] = (HttpStatusCode.Found, [], "https://storage.googleapis.com/bucket/big.csv.zip"),
            ["https://storage.googleapis.com/bucket/big.csv.zip"] = (HttpStatusCode.OK, zipped, null),
            [api + "/view/acme/elsewhere"] = (HttpStatusCode.Found, [], "https://example.com/steal"),
        };
        var fake = new FakeKaggle(answers);
        using var client = new KaggleClient(fake);
        T Wait<T>(Task<T> task) => task.GetAwaiter().GetResult();
        void Refuse(Func<Task> action, string name) { try { action().GetAwaiter().GetResult(); } catch (Exception e) when (e is IOException or InvalidDataException) { check(true, name); return; } throw new Exception("Expected refusal: " + name); }

        var found = Wait(client.Search("support tweets", default));
        check(found.Length == 1 && found[0] is { Ref: reference, License: "CC BY-NC-SA 4.0", NonCommercial: true, Version: 7, Bytes: 4096 } && Math.Abs(found[0].Usability - 0.91) < 1e-9, "Kaggle search reads licence, size, usability and the version, and drops entries without a usable name");
        var files = Wait(client.Files(reference, default));
        check(files.Length == 4 && files[0].Readable && files[1].Name == "twcs/big.csv" && !files[2].Readable, "every page of a dataset's file list is read, and unreadable file types are marked");
        string plain = Wait(client.Download(found[0], files[0], root, null, default));
        check(File.ReadAllBytes(plain).SequenceEqual(csv) && plain.Replace('\\', '/').EndsWith("dataset-sources/kaggle/acme/support-tweets/v7/sample.csv"), "a small file downloads as it is, under the pinned version");
        string unpacked = Wait(client.Download(found[0], files[1], root, null, default));
        check(File.ReadAllBytes(unpacked).SequenceEqual(csv) && unpacked.Replace('\\', '/').EndsWith("v7/twcs/big.csv") && !Directory.EnumerateFiles(root, "evil.csv", SearchOption.AllDirectories).Any() && !File.Exists(Path.Combine(root, "..", "evil.csv")) && !Directory.EnumerateFiles(root, "*.part*", SearchOption.AllDirectories).Any(), "a zipped file is unpacked to its own name only; other archive entries are ignored and nothing is left behind");
        int before = fake.Requests;
        Wait(client.Download(found[0], files[0], root, null, default));
        check(fake.Requests == before, "a file already downloaded is not fetched again");
        var table = DatasetSources.Named(DatasetSources.Read(unpacked), reference + " · big.csv", "Kaggle");
        var (map, _, sure) = DatasetSources.Detect(table, DatasetSources.Profile(table));
        check(sure && map.Shape == SourceShapes.Threads && table.File == reference + " · big.csv" && DatasetSources.Convert(table, map).Examples.Count == 2, "the downloaded file is read and mapped like one of your own");
        Refuse(() => client.Download(found[0], files[2], root, null, default), "a file type that cannot be read is not downloaded");
        Refuse(() => client.Download(found[0], files[3], root, null, default), "a file name that climbs out of the folder is refused");
        Refuse(() => client.View("acme/elsewhere", default), "a redirect to a host that is not Kaggle or its storage is refused");
        Refuse(() => client.View("acme/missing", default), "a dataset Kaggle will not open is reported, not crashed on");

        if (Environment.GetEnvironmentVariable("AIGYM_LIVE_HUB") != "1") return;
        using var live = new KaggleClient();
        var hits = Wait(live.Search("customer support", default));
        var real = Wait(live.View("thoughtvector/customer-support-on-twitter", default));
        var listed = Wait(live.Files(real.Ref, default));
        string sample = Wait(live.Download(real, listed.First(f => f.Name == "sample.csv"), root, null, default));
        var liveTable = DatasetSources.Read(sample);
        var (liveMap, why, _) = DatasetSources.Detect(liveTable, DatasetSources.Profile(liveTable));
        var converted = DatasetSources.Convert(liveTable, liveMap);
        Console.WriteLine($"LIVE Kaggle search {hits.Length} hits, first {hits[0].Ref}; {real.Ref} v{real.Version} {real.License}; files {string.Join(", ", listed.Select(f => f.Name + " " + f.Bytes))}; sample {liveTable.Rows.Count} rows; {liveMap.Shape}: {why} -> {converted.Examples.Count} conversations, removed {string.Join("; ", converted.Removed.Select(r => r.Key + "=" + r.Value))}");
        check(hits.Length > 0 && real.Version > 0 && liveTable.Rows.Count > 50 && liveMap.Shape == SourceShapes.Threads, "live: a real Kaggle dataset is found, listed, downloaded and recognised as threads");
    }
}
