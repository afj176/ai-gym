using System.Text.Json;

namespace AiGym;

// Autopilot: Agent lab tools that find and add a dataset from Hugging Face. Each runs only after the user approves
// its step, and does what the Datasets screens do with the same code. Approving a dataset for export stays with the user.

/// <summary>What a tool did, for the screen that shows it happening.</summary>
public abstract record AutopilotShow;
public sealed record AutopilotSearch(string Query, HubDataset[] Results) : AutopilotShow;
public sealed record AutopilotReview(HubDataset Dataset, HubDatasetReview Review, HubPreview? Preview) : AutopilotShow;
public sealed record AutopilotImported(GymDataset Dataset, SourceMapping Mapping, CheckReport Report) : AutopilotShow;

public static class AutopilotTools
{
    public const int SearchResults = 8, PreviewRows = 3;

    static string Clip(string text, int length) => text.Length <= length ? text : text[..length] + "…";

    /// <summary>The most downloaded matches, without gated ones, which Autopilot cannot open.</summary>
    public static async Task<(string Summary, object Data, AutopilotSearch Show)> Search(HubDatasetClient hub, string query, CancellationToken ct)
    {
        query = query.Trim();
        if (query.Length is < 2 or > 200) throw new ArgumentException("Search for 2–200 characters.");
        var found = (await hub.Search(query, "", "", ct)).Where(d => !d.Gated).Take(SearchResults).ToArray();
        var data = found.Select(d => new { dataset = d.Id, license = d.License.Length == 0 ? "none stated" : d.License, nonCommercial = d.NonCommercial, rows = d.Size, downloads = d.Downloads, tasks = d.Tasks }).ToArray();
        string summary = found.Length == 0 ? $"No open datasets found for \"{query}\"." : $"{found.Length} open datasets for \"{query}\", most downloaded first: {string.Join(", ", found.Take(3).Select(d => d.Id))}.";
        return (summary, new { query, results = data }, new(query, found));
    }

    /// <summary>Licence, splits and the first rows with column types, so a plan can choose a split. Nothing is downloaded.</summary>
    public static async Task<(string Summary, object Data, AutopilotReview Show)> Review(HubDatasetClient hub, string id, CancellationToken ct)
    {
        var review = await hub.Review(HubDatasetClient.Repo(id.Trim()), ct);
        if (review.Gated) throw new LabSetupException($"{review.Id} is gated. Accept its terms on Hugging Face and add a read token, or add it yourself from Datasets.");
        var split = review.Splits[0];
        HubPreview? preview = null;
        try { preview = await hub.FirstRows(review.Id, split.Config, split.Split, ct); } catch (IOException) { }
        var dataset = new HubDataset(review.Id, review.License, [], 0, 0, "", review.Gated);
        var data = new
        {
            dataset = review.Id,
            commit = review.Revision,
            license = review.License.Length == 0 ? "none stated" : review.License,
            splits = review.Splits.Select(s => new { config = s.Config, split = s.Split, rows = s.Rows, bytes = s.ParquetBytes }),
            columns = preview is null ? [] : preview.Columns.Select((c, i) => new { name = c, type = preview.Types[i] }).ToArray(),
            sampleRows = preview is null ? [] : preview.Rows.Take(PreviewRows).Select(r => preview.Columns.Select((c, i) => new { c, v = Clip(DatasetSources.Text(r[i]), 200) }).ToDictionary(x => x.c, x => x.v)).ToArray(),
        };
        string summary = $"{review.Id}: {review.Splits.Length} split{(review.Splits.Length == 1 ? "" : "s")}, first is {split.Split} with {split.Rows:N0} rows; licence {data.license}"
            + (preview is null ? "." : $"; columns {string.Join(", ", preview.Columns.Take(8))}.");
        return (summary, data, new(dataset, review, preview));
    }

    /// <summary>
    /// Downloads one split, maps it with what detection suggests, checks it, keeps up to <paramref name="keep"/> conversations
    /// and saves a new dataset. Refuses when the columns are not recognised, so nothing is saved on a guess.
    /// </summary>
    public static async Task<(string Summary, object Data, AutopilotImported Show)> Import(HubDatasetClient hub, string root, string id, string split, int keep, Action<string, int?, int?>? progress, CancellationToken ct)
    {
        if (keep is < 2 or > GymDatasets.MaxExamples) throw new ArgumentException("Keep between 2 and 1,000,000 conversations.");
        var review = await hub.Review(HubDatasetClient.Repo(id.Trim()), ct);
        if (review.Gated) throw new LabSetupException($"{review.Id} is gated. Add it yourself from Datasets after accepting its terms.");
        var chosen = review.Splits.FirstOrDefault(s => string.Equals(s.Split, split.Trim(), StringComparison.OrdinalIgnoreCase) || string.Equals(s.Config + "/" + s.Split, split.Trim(), StringComparison.OrdinalIgnoreCase))
            ?? throw new ArgumentException($"{review.Id} has no split called {split}. It has: {string.Join(", ", review.Splits.Select(s => s.Split))}.");
        // Check the columns on the free preview first, so a dataset that cannot be mapped is refused before a large download.
        try
        {
            var preview = await hub.FirstRows(review.Id, chosen.Config, chosen.Split, ct);
            var sample = new SourceTable { Path = review.Id, Label = review.Id, Format = "Parquet", Encoding = "Parquet", Sha256 = "", Bytes = 0, Columns = preview.Columns, Rows = [.. preview.Rows] };
            if (sample.Rows.Count > 0 && !DatasetSources.Detect(sample, DatasetSources.Profile(sample)).Confident)
                throw new LabSetupException($"The columns of {review.Id} were not recognised ({string.Join(", ", preview.Columns.Take(8))}), so nothing was downloaded. Add it from Datasets and map the columns yourself.");
        }
        catch (IOException) { }
        var download = await hub.Download(review, chosen, root, (done, total) => progress?.Invoke("Downloading", (int)(done >> 10), (int)(total >> 10)), ct);
        progress?.Invoke("Reading and mapping the rows", null, null);
        return await Task.Run(() =>
        {
            string label = review.Id + " · " + (chosen.Config == "default" ? "" : chosen.Config + " · ") + chosen.Split;
            string origin = $"Hugging Face · {review.Id} · {chosen.Config}/{chosen.Split} · commit {review.ParquetRevision} (Parquet copy of {review.Revision}) · added by Autopilot";
            var table = DatasetSources.ReadParts(download.Paths, label, origin, ct);
            var (map, why, sure) = DatasetSources.Detect(table, DatasetSources.Profile(table));
            if (!sure) throw new LabSetupException($"The columns of {review.Id} were not recognised ({string.Join(", ", table.Columns.Take(8))}). Add it from Datasets and map the columns yourself.");
            var conversion = DatasetSources.Convert(table, map, ct);
            var options = new CheckOptions(keep);
            var report = DatasetSources.Check(conversion.Examples, options, ct);
            if (DatasetSources.Blocker(report) is { } blocker) throw new LabSetupException(blocker);
            var dataset = DatasetSources.Save(root, review.Id.Split('/').Last(), [(table, map, conversion)], options, report);
            var data = new
            {
                datasetId = dataset.Id, name = dataset.Name, source = origin, shape = map.Shape, entityColumn = map.EntityColumn, why,
                rows = table.Rows.Count, conversations = conversion.Examples.Count, removed = conversion.Removed, duplicates = report.Duplicates, leaks = report.Leaks,
                saved = report.Examples.Length, entities = report.Entities, heldOutEntities = report.HeldOutEntities, training = report.Training, heldOut = report.HeldOut,
                emails = report.Emails, phones = report.Phones,
            };
            string summary = $"Saved {report.Examples.Length:N0} conversations as {dataset.Name} ({SourceShapes.All.First(s => s.Id == map.Shape).Title}, entity {map.EntityColumn ?? "per row"}). "
                + "It is not approved for export: review it in Datasets first.";
            return (summary, (object)data, new AutopilotImported(dataset, map, report));
        }, ct);
    }
}
