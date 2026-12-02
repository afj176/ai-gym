using System.Text.Json;
using AiGym;

/// <summary>Checks for enriching a dataset with a model, using a scripted stand-in for the model.</summary>
static class EnrichChecks
{
    public static void Run(string root, Action<bool, string> check)
    {
        GymExample Row(string entity, string question, string answer) => new(entity, [new("system", "Be brief."), new("user", question), new("assistant", answer)]);
        var rows = Enumerable.Range(0, 40).Select(i => Row("topic-" + i % 10, $"How do I reset device number {i}?", $"Hold the button on device {i} for ten seconds.")).ToArray();
        var data = new GymDataset(Guid.NewGuid(), "devices", DateTimeOffset.UtcNow, GymFiles.Hash("source"), rows, GymFiles.Hash(JsonSerializer.Serialize(rows)));
        var held = GymDatasets.HeldOut(data);
        var options = new EnrichOptions("", PerConversation: 3, Conversations: 6);

        var seeds = DatasetEnrich.Seeds(data, options);
        check(seeds.Length == 6 && seeds.All(i => !held.Contains(rows[i].entity)) && seeds.SequenceEqual(DatasetEnrich.Seeds(data, options)) && !seeds.SequenceEqual(DatasetEnrich.Seeds(data, options with { Seed = "7" })), "seeds come only from the training side and depend on the seed alone");

        // The stand-in model: three rewrites per message (one changes a fact, one barely differs), then grades by whether the device number survived.
        int calls = 0; var seen = new List<string>();
        Task<string> Model(IReadOnlyList<(string Role, string Content)> messages, int maxTokens, CancellationToken ct)
        {
            calls++;
            string user = messages[^1].Content;
            if (messages[0].Content.StartsWith("You write alternative"))
            {
                seen.Add(messages[0].Content);
                string number = System.Text.RegularExpressions.Regex.Match(user, @"number (\d+)").Groups[1].Value;
                return Task.FromResult($"1. my device {number} is stuck, what is the way to restart it\n- \"Resetting gadget 999, how?\"\nHow do I reset device number {number}??\n4. an extra line that was not asked for");
            }
            bool sameFact = !user.Contains("999");
            return Task.FromResult(sameFact ? "{\"score\": 5, \"reason\": \"Same device and request.\"}" : "```json\n{\"score\":2,\"reason\":\"The device number changed.\"}\n```");
        }
        var items = DatasetEnrich.Rewrite(data, seeds, options, Model).GetAwaiter().GetResult();
        check(items.Count == 18 && items.Count(x => x.Status == "Kept" && x.Keep && x.Score == 5) == 6 && items.Count(x => x.Status == "Low score" && !x.Keep && x.Reason == "The device number changed.") == 6 && items.Count(x => x.Status == "Near-copy") == 6, "each seed gets three rewrites: one kept, one scored low for changing a fact, one filtered as a near-copy");
        check(calls == 6 + 12 && seen.All(s => s.Contains("exactly 3 rewrites") && s.Contains(DatasetEnrich.DefaultInstructions)) && items.All(x => !x.Rewrite.StartsWith("1.") && !x.Rewrite.StartsWith('-') && !x.Rewrite.Contains('"')), "numbering, bullets and quotes are stripped, extra lines are ignored, and near-copies are not sent for grading");
        check(DatasetEnrich.Lines("```json\n[\"one\", \"two\"]\n```").SequenceEqual(["one", "two"]) && Math.Abs(DatasetEnrich.Similarity("Reset the device now", "reset THE device, now!") - 1) < 1e-9, "a JSON list answer is accepted, and similarity ignores case and punctuation");

        // A model that rewrites the reply, or writes a heading, instead of the person's message.
        Task<string> Confused(IReadOnlyList<(string Role, string Content)> messages, int maxTokens, CancellationToken ct) =>
            Task.FromResult(messages[0].Content.StartsWith("You write alternative") ? "The reply should still be:\nHold the button on device 1 for ten seconds now.\nhow can I reset device 1" :"{\"score\":5}");
        var confused = DatasetEnrich.Rewrite(data, [1], options, Confused).GetAwaiter().GetResult();
        check(confused.Count == 3 && confused.Take(2).All(x => x.Status == "Not usable") && confused[2].Keep, "a heading or a copy of the reply is not kept; a real rewrite is");
        check(seen.All(s => s.Contains("Background only") && s.Contains("Hold the button")), "the reply is given to the model as background in the system message");
        var ungraded = DatasetEnrich.Rewrite(data, seeds.Take(1).ToArray(), options with { Grade = false }, Model).GetAwaiter().GetResult();
        check(ungraded.Count(x => x.Keep) == 2, "with grading off, everything that is not a near-copy is kept");
        var again = DatasetEnrich.Rewrite(data, seeds.Take(1).ToArray(), options, Model, alreadyWritten: items.Where(x => x.Keep).Select(x => x.Rewrite)).GetAwaiter().GetResult();
        check(again.Count(x => x.Keep) == 0, "a rewrite that repeats one from an earlier batch is filtered");

        var enriched = DatasetEnrich.Build(data, items, "devices + rewrites");
        var added = enriched.Examples.Skip(rows.Length).ToArray();
        check(enriched.Examples.Length == 46 && enriched.Examples.Take(40).SequenceEqual(rows) && added.All(x => x.origin == "generated" && !held.Contains(x.entity) && x.messages[0].content == "Be brief." && x.messages[2].content.StartsWith("Hold the button")), "kept rewrites are added as generated rows that keep their seed's entity, system prompt and reply");
        check(GymDatasets.HeldOut(enriched).SetEquals(held) && enriched.Examples.Where(x => held.Contains(x.entity)).SequenceEqual(rows.Where(x => held.Contains(x.entity))), "the held-out side is exactly what it was before");
        DatasetEnrich.Save(root, data, enriched, options, "test-model", items);
        using var record = JsonDocument.Parse(File.ReadAllText(Path.Combine(root, "datasets", enriched.Id + ".source")));
        check(GymDatasets.Load(root).Datasets.Single().Examples.Count(x => x.origin == "generated") == 6 && record.RootElement.GetProperty("Kind").GetString() == "ai-gym-dataset-enrichment" && record.RootElement.GetProperty("Model").GetString() == "test-model" && record.RootElement.GetProperty("Kept").GetInt32() == 6 && record.RootElement.GetProperty("Filtered").GetProperty("Low score").GetInt32() == 6, "the enriched dataset loads, and its record names the model and what was filtered");
        check(DatasetEnrich.Seeds(enriched, options with { Conversations = 5000 }).All(i => enriched.Examples[i].origin != "generated"), "generated rows are never used as seeds for more rewrites");
        // A dataset with a held-out list of the user's own: seeds come from the rest, and the list is carried over.
        var ownData = data with { HeldOut = [held.Order(StringComparer.Ordinal).First()] };
        var ownEnriched = DatasetEnrich.Build(ownData, items, "own split + rewrites");
        check(DatasetEnrich.Seeds(ownData, options with { Conversations = 5000 }).All(i => !ownData.HeldOut!.Contains(ownData.Examples[i].entity))
              && ownEnriched.HeldOut is { Length: 1 } carried && carried[0] == ownData.HeldOut![0], "with a held-out list of your own, seeds avoid it and the enriched dataset keeps it");
        foreach (var item in items) item.Keep = false;
        try { DatasetEnrich.Build(data, items, "empty"); throw new Exception("Expected rejection: nothing to keep"); } catch (InvalidDataException) { check(true, "a result with no kept rewrites is refused"); }
    }
}
