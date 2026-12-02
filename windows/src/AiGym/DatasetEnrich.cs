using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace AiGym;

// Enrich a dataset with a local model: rewrite the user's opening message of training conversations in new words,
// keep the replies as they are, filter what comes back, and save the result as a new dataset.
// Held-out conversations are never used as seeds, and every new row keeps its seed's entity, so the split stays clean.

/// <summary>Sends chat messages to the chosen local model and returns its answer text.</summary>
public delegate Task<string> AskModel(IReadOnlyList<(string Role, string Content)> messages, int maxTokens, CancellationToken ct);

public sealed record EnrichOptions(string Instructions, int PerConversation = 2, int Conversations = 500, string Seed = "42", bool Grade = true);

/// <summary>One rewrite the model wrote, with what the filters decided. <see cref="Keep"/> can be changed by the reviewer.</summary>
public sealed class EnrichItem
{
    /// <summary>Index of the conversation in the original dataset that this rewrites.</summary>
    public required int Source { get; init; }
    public required string Original { get; init; }
    public required string Rewrite { get; init; }
    /// <summary>"Kept", "Near-copy", "Low score", "No score" or "Not usable".</summary>
    public required string Status { get; init; }
    public string Reason { get; init; } = "";
    public int? Score { get; init; }
    public bool Keep { get; set; }
}

public static partial class DatasetEnrich
{
    public const int MaxPerConversation = 5, MaxConversations = 5000, TrialSize = 20;
    public const string DefaultInstructions = "Rewrite the message the way a different person might say it. Vary length, tone and wording. Keep every fact the same (names, products, amounts, error messages). Do not add details the reply does not cover.";

    static string Hash(string text) => GymFiles.Hash(text);
    [GeneratedRegex(@"[^\p{L}\p{Nd}]+")] private static partial Regex NotWord();
    static string Normal(string text) => NotWord().Replace(text.ToLowerInvariant(), " ").Trim();
    /// <summary>Share of words two texts have in common, from 0 to 1, ignoring case and punctuation.</summary>
    public static double Similarity(string a, string b)
    {
        var x = Normal(a).Split(' ', StringSplitOptions.RemoveEmptyEntries).ToHashSet(StringComparer.Ordinal);
        var y = Normal(b).Split(' ', StringSplitOptions.RemoveEmptyEntries).ToHashSet(StringComparer.Ordinal);
        if (x.Count == 0 || y.Count == 0) return x.Count == y.Count ? 1 : 0;
        return x.Count(y.Contains) / (double)(x.Count + y.Count - x.Count(y.Contains));
    }

    static int UserTurn(GymExample example) => Array.FindIndex(example.messages, m => m.role == "user");

    /// <summary>
    /// The conversations to rewrite, as indexes into the dataset: training side only, never generated rows,
    /// ordered by a hash of the seed so the same choice is made every time.
    /// </summary>
    public static int[] Seeds(GymDataset data, EnrichOptions options)
    {
        var held = GymDatasets.HeldOut(data);
        return [.. Enumerable.Range(0, data.Examples.Length)
            .Where(i => !held.Contains(data.Examples[i].entity) && data.Examples[i].origin != "generated" && UserTurn(data.Examples[i]) >= 0)
            .OrderBy(i => Hash(options.Seed + "\n" + Hash(JsonSerializer.Serialize(data.Examples[i].messages))), StringComparer.Ordinal)
            .Take(Math.Clamp(options.Conversations, 1, MaxConversations))];
    }

    /// <summary>The lines of a model's answer as separate rewrites: a JSON list of strings, or one per line without bullets or numbers.</summary>
    public static string[] Lines(string answer)
    {
        string text = Regex.Replace(answer.Trim(), @"^```[a-zA-Z]*\s*|\s*```$", "").Trim();
        if (text.StartsWith('['))
            try { return [.. JsonSerializer.Deserialize<JsonElement[]>(text)!.Where(x => x.ValueKind == JsonValueKind.String).Select(x => x.GetString()!.Trim()).Where(x => x.Length > 0)]; }
            catch (JsonException) { }
        return [.. text.Split('\n').Select(line => Regex.Replace(line.Trim(), @"^(?:[-*•]\s+|\d{1,2}[.):]\s+)", "").Trim().Trim('"', '“', '”').Trim()).Where(line => line.Length > 0)];
    }

    /// <summary>
    /// Asks the model for rewrites of each seed's opening user message, then filters them: unusable text, near-copies
    /// (of the original, of any message already in the dataset, or of another rewrite), and, when grading is on,
    /// anything the model itself scores below 4 of 5 for keeping the same meaning and facts.
    /// </summary>
    public static async Task<List<EnrichItem>> Rewrite(GymDataset data, IReadOnlyList<int> seeds, EnrichOptions options, AskModel ask, Action<int, int>? progress = null, CancellationToken ct = default, IEnumerable<string>? alreadyWritten = null)
    {
        int per = Math.Clamp(options.PerConversation, 1, MaxPerConversation);
        string instructions = string.IsNullOrWhiteSpace(options.Instructions) ? DefaultInstructions : options.Instructions.Trim();
        var known = data.Examples.Where(x => UserTurn(x) >= 0).Select(x => Normal(x.messages[UserTurn(x)].content)).ToHashSet(StringComparer.Ordinal);
        foreach (var text in alreadyWritten ?? []) known.Add(Normal(text));
        var items = new List<EnrichItem>();
        for (int done = 0; done < seeds.Count; done++)
        {
            ct.ThrowIfCancellationRequested();
            progress?.Invoke(done, seeds.Count);
            var example = data.Examples[seeds[done]]; int turn = UserTurn(example);
            string original = example.messages[turn].content;
            string reply = example.messages.Skip(turn + 1).FirstOrDefault(m => m.role == "assistant")?.content ?? "";
            // The reply goes in the system message as background only. Placed next to the message, models tend to rewrite or quote it instead.
            string answer = await ask(
            [
                ("system", $"You write alternative versions of a person's message for a training dataset. {instructions} "
                    + $"Rewrite only the person's message, never the reply, and do not answer it. Reply with exactly {per} rewrite{(per == 1 ? "" : "s")} as a JSON array of strings, and nothing else."
                    + (reply.Length > 0 ? $"\n\nBackground only, do not rewrite or quote it: this message was answered with:\n{reply}" : "")),
                ("user", original),
            ], Math.Clamp(per * (original.Length / 2 + 96), 128, 2048), ct).ConfigureAwait(false);
            foreach (string rewrite in Lines(answer).Take(per))
            {
                EnrichItem Item(string status, string reason = "", int? score = null) => new() { Source = seeds[done], Original = original, Rewrite = rewrite, Status = status, Reason = reason, Score = score, Keep = status == "Kept" };
                string normal = Normal(rewrite);
                if (normal.Length == 0 || rewrite.Length > 32000) { items.Add(Item("Not usable", "The model returned no usable text.")); continue; }
                if (reply.Length > 0 && (Similarity(reply, rewrite) >= 0.6 || Regex.IsMatch(rewrite, @"^(the )?(reply|response|answer|rewrite)s?\b.*:\s*$", RegexOptions.IgnoreCase)))
                { items.Add(Item("Not usable", "The model copied the reply or wrote a heading instead of a rewrite.")); continue; }
                double same = Similarity(original, rewrite);
                if (same >= 0.9) { items.Add(Item("Near-copy", $"{same * 100:0}% the same words as the original.")); continue; }
                if (!known.Add(normal)) { items.Add(Item("Near-copy", "The same as a message already in the dataset or another rewrite.")); continue; }
                if (!options.Grade) { items.Add(Item("Kept")); continue; }
                string verdict = await ask(
                [
                    // Only the two messages are compared. A reply that answers the original badly would otherwise sink every rewrite of it.
                    ("system", "You compare a rewritten message with the original for a training dataset. Score it from 1 to 5. "
                        + "5: the same request and every fact (names, numbers, products, problems), in different words. "
                        + "4: the same request and facts, with only tone, filler or wording changed. "
                        + "3: adds or leaves out a minor detail. 2: changes or invents a fact. 1: asks for something different. "
                        + "Different wording, length, tone or typos are expected and never lower the score. Reply with only JSON: {\"score\": 1-5, \"reason\": \"one short sentence in your own words\"}."),
                    ("user", $"Original:\n{original}\n\nRewrite:\n{rewrite}"),
                ], 160, ct).ConfigureAwait(false);
                var match = Regex.Match(verdict, "\"score\"\\s*:\\s*\"?([1-5])");
                if (!match.Success) match = Regex.Match(verdict.Trim(), @"^([1-5])\b");
                var why = Regex.Match(verdict, "\"reason\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"");
                string reason = why.Success ? Regex.Unescape(why.Groups[1].Value) : "";
                if (!match.Success) { known.Remove(normal); items.Add(Item("No score", "The model's check could not be read.")); continue; }
                int score = match.Groups[1].Value[0] - '0';
                if (score < 4) known.Remove(normal);
                items.Add(Item(score >= 4 ? "Kept" : "Low score", reason, score));
            }
        }
        progress?.Invoke(seeds.Count, seeds.Count);
        return items;
    }

    /// <summary>The original conversations followed by one new conversation per kept rewrite, marked as generated.</summary>
    public static GymDataset Build(GymDataset data, IEnumerable<EnrichItem> items, string name)
    {
        var added = items.Where(x => x.Keep).Select(item =>
        {
            var source = data.Examples[item.Source]; int turn = UserTurn(source);
            return new GymExample(source.entity, [.. source.messages.Select((m, i) => i == turn ? m with { content = item.Rewrite.Trim() } : m)], "generated");
        }).ToArray();
        if (added.Length == 0) throw new InvalidDataException("No rewrites are marked to keep.");
        GymExample[] rows = [.. data.Examples, .. added];
        if (rows.Length > GymDatasets.MaxExamples) throw new InvalidDataException("The result would hold more than 1,000,000 conversations. Keep fewer rewrites.");
        name = name.Trim();
        if (name.Length is 0 or > 120 || name.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0) throw new InvalidDataException("Give the dataset a name of up to 120 characters without \\ / : * ? \" < > |.");
        // New rows keep their seed's entity, so a held-out list of the user's own still holds.
        return new(Guid.NewGuid(), name, DateTimeOffset.UtcNow, Hash(data.SourceHash + "\n" + Hash(JsonSerializer.Serialize(added))), rows, Hash(JsonSerializer.Serialize(rows)), data.HeldOut);
    }

    /// <summary>Saves the enriched dataset beside a record of which model wrote its new rows, and how.</summary>
    public static void Save(string root, GymDataset original, GymDataset enriched, EnrichOptions options, string model, IReadOnlyCollection<EnrichItem> items)
    {
        GymDatasets.Save(root, enriched);
        GymFiles.Atomic(Path.Combine(root, "datasets", enriched.Id + ".source"), new
        {
            Version = 1,
            Kind = "ai-gym-dataset-enrichment",
            DatasetId = enriched.Id,
            From = new { original.Id, original.Name, original.ContentHash },
            Recipe = "rewrite-opening-user-message",
            Model = model,
            Instructions = string.IsNullOrWhiteSpace(options.Instructions) ? DefaultInstructions : options.Instructions.Trim(),
            options.PerConversation,
            options.Seed,
            options.Grade,
            Written = items.Count,
            Kept = items.Count(x => x.Keep),
            Filtered = items.Where(x => x.Status != "Kept").GroupBy(x => x.Status).ToDictionary(g => g.Key, g => g.Count()),
        });
    }
}
