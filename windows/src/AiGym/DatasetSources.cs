using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace AiGym;

// Bring-your-own data: read a local file, detect its shape, turn its rows into conversations, then check and
// size the result. The output is an ordinary GymDataset, so review, the entity split and export are unchanged.
// shared/CONTRACTS.md ("Adding a dataset from your own files") describes the rules every client follows.

public sealed record SourceIssue(int Line, string Message);
/// <summary>What a column holds, for the preview: its kind, how many distinct values, how many blanks.</summary>
public sealed record SourceColumn(string Name, string Kind, int Distinct, bool DistinctCapped, int Empty, int MedianLength);

/// <summary>One local file as a table. A cell that the row does not have is <see cref="JsonValueKind.Undefined"/>.</summary>
public sealed class SourceTable
{
    public required string Path { get; init; }
    /// <summary>A name to show instead of the file name, for data that did not start as one local file.</summary>
    public string? Label { get; init; }
    public string File => Label ?? System.IO.Path.GetFileName(Path);
    /// <summary>Where the data was downloaded from, when it was. Recorded with the saved dataset.</summary>
    public string Origin { get; init; } = "";
    public required string Format { get; init; }
    public required string Encoding { get; init; }
    public string Delimiter { get; init; } = "";
    public required string Sha256 { get; init; }
    public required long Bytes { get; init; }
    public required string[] Columns { get; init; }
    public required List<JsonElement[]> Rows { get; init; }
    /// <summary>The first problems found, with their line numbers. <see cref="IssueCount"/> counts all of them.</summary>
    public List<SourceIssue> Issues { get; init; } = [];
    public int IssueCount { get; init; }
    /// <summary>True when the file holds more rows than were read.</summary>
    public bool Truncated { get; init; }
    public int Column(string? name) => name is null ? -1 : Array.IndexOf(Columns, name);
}

public sealed record SourceRule(string Column, string Op, string Value = "");

public static class SourceShapes
{
    public const string AiGym = "AiGym", Messages = "Messages", ShareGpt = "ShareGPT", Alpaca = "Alpaca", PromptResponse = "PromptResponse", TurnPerRow = "TurnPerRow", Threads = "Threads";
    public static readonly (string Id, string Title, string Hint)[] All =
    [
        (AiGym, "AI Gym rows", "entity and messages"),
        (Messages, "Messages", "role / content lists"),
        (ShareGpt, "ShareGPT", "from / value lists"),
        (Alpaca, "Alpaca", "instruction, input, output"),
        (PromptResponse, "Prompt + response", "one turn each per row"),
        (TurnPerRow, "One row per turn", "grouped by a conversation ID"),
        (Threads, "Threads by parent ID", "each reply points at the message it answers"),
    ];
}

/// <summary>How one file becomes conversations. Saved beside the dataset so the same import can be repeated.</summary>
public sealed record SourceMapping
{
    public string Shape { get; init; } = SourceShapes.PromptResponse;
    /// <summary>Messages and ShareGPT: the column holding the list of turns.</summary>
    public string? MessagesColumn { get; init; }
    /// <summary>Row shapes: the prompt, an optional extra input, the reply and an optional per-row system prompt.</summary>
    public string? UserColumn { get; init; }
    public string? InputColumn { get; init; }
    public string? AssistantColumn { get; init; }
    public string? SystemColumn { get; init; }
    /// <summary>One row per turn: which rows belong together, their order, who spoke and what they said.</summary>
    public string? ConversationColumn { get; init; }
    public string? OrderColumn { get; init; }
    public string? SpeakerColumn { get; init; }
    public string? TextColumn { get; init; }
    /// <summary>Threads: each row's own ID and the ID of the row it replies to.</summary>
    public string? IdColumn { get; init; }
    public string? ParentColumn { get; init; }
    /// <summary>Source speaker or role name to system, user, assistant or skip. Names compare without case.</summary>
    public Dictionary<string, string> Roles { get; init; } = [];
    /// <summary>The column that decides the split. Null gives each conversation its own entity.</summary>
    public string? EntityColumn { get; init; }
    /// <summary>Added as the first message of conversations that have no system message.</summary>
    public string SystemPrompt { get; init; } = "";
    public bool JoinTurns { get; init; } = true;
    public bool TrimTrailing { get; init; } = true;
    public bool SplitLong { get; init; } = true;
    /// <summary>Rows that match are left out. For one row per turn, a matching row leaves out its whole conversation.</summary>
    public SourceRule? Exclude { get; init; }
    /// <summary>One row per turn: assistant rows that match stay as context and are not learned from (weight 0).</summary>
    public SourceRule? ContextOnly { get; init; }
}

public sealed record SourceConversion(List<GymExample> Examples, SortedDictionary<string, int> Removed, int Conversations);

public sealed record CheckOptions(int Keep = DatasetSources.DefaultKeep, string Seed = "42", bool MaskPersonal = false);
public sealed record CheckReport(GymExample[] Examples, int Converted, int Duplicates, int Passed, int Leaks, int Emails, int Phones,
    int Entities, int HeldOutEntities, int Training, int HeldOut, long Bytes, int LongestCharacters)
{
    /// <summary>With a held-out file of the user's own: its entities in ordinal order, saved as the dataset's held-out list. Null for the 80/20 split.</summary>
    public string[]? OwnHeldOut { get; init; }
    /// <summary>With a held-out file: training conversations removed because their entity is also in the held-out file.</summary>
    public int SameEntity { get; init; }
    /// <summary>With a held-out file: training conversations left out by the size choice.</summary>
    public int SizeLeftOut { get; init; }
}

public static partial class DatasetSources
{
    public const long MaxFileBytes = 4096L * 1024 * 1024;
    /// <summary>Text files larger than this are read from their start only, and no file gives more than <see cref="MaxRows"/> rows.</summary>
    public const int MaxTextBytes = 96 * 1024 * 1024, MaxRows = 200000;
    public const int DefaultKeep = 10000, MaxIssues = 50, ProfileRows = 10000, DistinctCap = 1000;
    public static readonly string[] Extensions = [".jsonl", ".ndjson", ".json", ".csv", ".tsv", ".parquet"];

    // ---------------------------------------------------------------- reading

    public static SourceTable Read(string path, CancellationToken ct = default)
    {
        var info = new FileInfo(path);
        if (!info.Exists) throw new FileNotFoundException("The file is no longer there.", path);
        if (info.Length > MaxFileBytes) throw new InvalidDataException($"{info.Name} is larger than 4 GiB. Split it into smaller files first.");
        if (info.Length == 0) throw new InvalidDataException($"{info.Name} is empty.");
        string extension = info.Extension.ToLowerInvariant();
        if (!Extensions.Contains(extension)) throw new InvalidDataException($"{info.Name} is not a JSONL, JSON, CSV, TSV or Parquet file.");
        if (extension == ".parquet") return ReadParquet(path, info.Length, ct);
        if (extension == ".json" && info.Length > MaxTextBytes) throw new InvalidDataException($"{info.Name} is a single JSON document larger than 96 MiB. Save it as JSONL, one row per line, so it can be read from the start.");
        var (text, encoding, sha, cut) = Load(path);
        return extension switch
        {
            ".jsonl" or ".ndjson" => ReadLines(path, text, encoding, sha, info.Length, cut, ct),
            ".json" => ReadArray(path, text, encoding, sha, info.Length, ct),
            _ => ReadDelimited(path, text, encoding, sha, info.Length, extension == ".tsv" ? '\t' : null, true, cut, ct),
        };
    }

    /// <summary>The file's text and the hash of the whole file. A file over 96 MiB is read from its start up to the last complete line.</summary>
    static (string Text, string Encoding, string Sha256, bool Cut) Load(string path)
    {
        using var stream = File.OpenRead(path);
        string sha = System.Convert.ToHexString(SHA256.HashData(stream));
        stream.Position = 0;
        bool cut = stream.Length > MaxTextBytes;
        byte[] bytes = new byte[(int)Math.Min(stream.Length, MaxTextBytes)];
        stream.ReadExactly(bytes);
        if (cut)
        {
            bool wide = bytes.Length >= 2 && (bytes[0] == 0xFF && bytes[1] == 0xFE || bytes[0] == 0xFE && bytes[1] == 0xFF);
            // In UTF-8 and Latin-1 a line feed is always one byte, so cutting after it never splits a character.
            int end = wide ? bytes.Length & ~1 : Array.LastIndexOf(bytes, (byte)'\n') + 1;
            if (end <= 0) throw new InvalidDataException($"{System.IO.Path.GetFileName(path)} has no line breaks in its first 96 MiB.");
            bytes = bytes[..end];
        }
        var (text, encoding) = Decode(bytes);
        if (cut && text.LastIndexOf('\n') is > 0 and var last) text = text[..(last + 1)];
        return (text, encoding, sha, cut);
    }

    /// <summary>Reads a CSV or TSV again with a chosen delimiter or without a header row.</summary>
    public static SourceTable ReadDelimited(string path, char? delimiter, bool header, CancellationToken ct = default)
    {
        var (text, encoding, sha, cut) = Load(path);
        return ReadDelimited(path, text, encoding, sha, new FileInfo(path).Length, delimiter, header, cut, ct);
    }

    /// <summary>UTF-8 and UTF-16 by byte order mark, then UTF-8 if every byte is valid, otherwise Latin-1.</summary>
    static (string Text, string Encoding) Decode(byte[] bytes)
    {
        if (bytes.Length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) return (Encoding.UTF8.GetString(bytes, 3, bytes.Length - 3), "UTF-8");
        if (bytes.Length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) return (Encoding.Unicode.GetString(bytes, 2, bytes.Length - 2), "UTF-16");
        if (bytes.Length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) return (Encoding.BigEndianUnicode.GetString(bytes, 2, bytes.Length - 2), "UTF-16");
        try { return (new UTF8Encoding(false, true).GetString(bytes), "UTF-8"); }
        catch (DecoderFallbackException) { return (Encoding.Latin1.GetString(bytes), "Latin-1"); }
    }

    static SourceTable Table(string path, string format, string encoding, string delimiter, string sha, long bytes, List<Dictionary<string, JsonElement>> objects, List<SourceIssue> issues, int issueCount, bool cut = false)
    {
        if (objects.Count > MaxRows) { objects.RemoveRange(MaxRows, objects.Count - MaxRows); cut = true; }
        var columns = new List<string>(); var seen = new Dictionary<string, int>(StringComparer.Ordinal);
        foreach (var row in objects) foreach (var key in row.Keys) if (seen.TryAdd(key, columns.Count)) columns.Add(key);
        if (columns.Count > 500) throw new InvalidDataException($"{System.IO.Path.GetFileName(path)} has more than 500 columns.");
        var rows = new List<JsonElement[]>(objects.Count);
        foreach (var row in objects)
        {
            var cells = new JsonElement[columns.Count];
            foreach (var (key, value) in row) cells[seen[key]] = value;
            rows.Add(cells);
        }
        if (rows.Count == 0) throw new InvalidDataException(issueCount > 0 ? $"No row of {System.IO.Path.GetFileName(path)} could be read. {issues[0].Message}" : $"{System.IO.Path.GetFileName(path)} holds no rows.");
        return new SourceTable { Path = path, Format = format, Encoding = encoding, Delimiter = delimiter, Sha256 = sha, Bytes = bytes, Columns = [.. columns], Rows = rows, Issues = issues, IssueCount = issueCount, Truncated = cut };
    }

    static Dictionary<string, JsonElement>? Object(JsonElement value)
    {
        if (value.ValueKind != JsonValueKind.Object) return null;
        var row = new Dictionary<string, JsonElement>(StringComparer.Ordinal);
        foreach (var member in value.EnumerateObject()) row[member.Name] = member.Value.Clone();
        return row;
    }

    static SourceTable ReadLines(string path, string text, string encoding, string sha, long bytes, bool cut, CancellationToken ct)
    {
        var objects = new List<Dictionary<string, JsonElement>>(); var issues = new List<SourceIssue>(); int issueCount = 0, number = 0;
        foreach (var line in text.Split('\n'))
        {
            number++;
            if ((number & 1023) == 0) ct.ThrowIfCancellationRequested();
            if (objects.Count > MaxRows) break;
            if (string.IsNullOrWhiteSpace(line)) continue;
            string? problem = null;
            try
            {
                using var document = JsonDocument.Parse(line);
                if (Object(document.RootElement) is { } row) objects.Add(row); else problem = "Not a JSON object.";
            }
            catch (JsonException) { problem = "Not valid JSON."; }
            if (problem != null && issueCount++ < MaxIssues) issues.Add(new(number, problem));
        }
        return Table(path, "JSONL", encoding, "", sha, bytes, objects, issues, issueCount, cut);
    }

    static SourceTable ReadArray(string path, string text, string encoding, string sha, long bytes, CancellationToken ct)
    {
        JsonDocument document;
        try { document = JsonDocument.Parse(text); }
        catch (JsonException error) { throw new InvalidDataException($"{System.IO.Path.GetFileName(path)} is not valid JSON. {error.Message}", error); }
        using (document)
        {
            var root = document.RootElement;
            // A top-level object that wraps the rows in one list, such as {"data":[...]}, is unwrapped.
            if (root.ValueKind == JsonValueKind.Object)
            {
                var lists = root.EnumerateObject().Where(m => m.Value.ValueKind == JsonValueKind.Array).ToArray();
                if (lists.Length != 1) throw new InvalidDataException($"{System.IO.Path.GetFileName(path)} needs to be a list of rows, or an object holding one list of rows.");
                root = lists[0].Value;
            }
            if (root.ValueKind != JsonValueKind.Array) throw new InvalidDataException($"{System.IO.Path.GetFileName(path)} needs to be a list of rows.");
            var objects = new List<Dictionary<string, JsonElement>>(); var issues = new List<SourceIssue>(); int issueCount = 0, number = 0;
            foreach (var item in root.EnumerateArray())
            {
                number++;
                if ((number & 1023) == 0) ct.ThrowIfCancellationRequested();
                if (Object(item) is { } row) objects.Add(row);
                else if (issueCount++ < MaxIssues) issues.Add(new(number, "Item is not a JSON object."));
            }
            return Table(path, "JSON", encoding, "", sha, bytes, objects, issues, issueCount);
        }
    }

    static char Sniff(string text)
    {
        // The delimiter that splits the first lines into the same number of fields, more than one, wins.
        var sample = text.Length > 65536 ? text[..65536] : text;
        char best = ','; int bestScore = 0;
        foreach (char candidate in new[] { ',', '\t', ';', '|' })
        {
            var counts = Records(sample, candidate).Take(20).Select(r => r.Fields.Count).ToArray();
            if (counts.Length == 0 || counts[0] < 2) continue;
            int score = counts.Count(c => c == counts[0]) * counts[0];
            if (score > bestScore) { best = candidate; bestScore = score; }
        }
        return best;
    }

    /// <summary>RFC 4180 records: quoted fields may hold the delimiter, doubled quotes and line breaks.</summary>
    static IEnumerable<(List<string> Fields, int Line)> Records(string text, char delimiter)
    {
        var fields = new List<string>(); var field = new StringBuilder(); bool quoted = false, any = false; int line = 1, start = 1;
        for (int i = 0; i < text.Length; i++)
        {
            char c = text[i];
            if (quoted)
            {
                if (c == '"') { if (i + 1 < text.Length && text[i + 1] == '"') { field.Append('"'); i++; } else quoted = false; }
                else { if (c == '\n') line++; field.Append(c); }
                continue;
            }
            if (c == '"' && field.Length == 0) { quoted = true; any = true; }
            else if (c == delimiter) { fields.Add(field.ToString()); field.Clear(); any = true; }
            else if (c == '\n' || c == '\r')
            {
                if (c == '\r' && i + 1 < text.Length && text[i + 1] == '\n') i++;
                if (any || field.Length > 0) { fields.Add(field.ToString()); yield return (fields, start); fields = []; }
                field.Clear(); any = false; line++; start = line;
            }
            else { field.Append(c); any = true; }
        }
        if (any || field.Length > 0) { fields.Add(field.ToString()); yield return (fields, start); }
    }

    static SourceTable ReadDelimited(string path, string text, string encoding, string sha, long bytes, char? chosen, bool header, bool cut, CancellationToken ct)
    {
        char delimiter = chosen ?? Sniff(text);
        string[]? names = null; var objects = new List<Dictionary<string, JsonElement>>(); var issues = new List<SourceIssue>(); int issueCount = 0, count = 0;
        foreach (var (fields, line) in Records(text, delimiter))
        {
            if ((++count & 1023) == 0) ct.ThrowIfCancellationRequested();
            if (objects.Count > MaxRows) break;
            if (names == null)
            {
                names = header ? [.. fields.Select((f, i) => string.IsNullOrWhiteSpace(f) ? "column" + (i + 1) : f.Trim())] : [.. fields.Select((_, i) => "column" + (i + 1))];
                // Two columns with one name would silently lose data.
                for (int i = 0; i < names.Length; i++) for (int n = 2; Array.IndexOf(names, names[i]) != i; n++) names[i] = names[i] + " (" + n + ")";
                if (header) continue;
            }
            if (fields.Count > names.Length) { if (issueCount++ < MaxIssues) issues.Add(new(line, $"Has {fields.Count} fields but the header has {names.Length}.")); continue; }
            var row = new Dictionary<string, JsonElement>(StringComparer.Ordinal);
            for (int i = 0; i < fields.Count; i++) row[names[i]] = JsonSerializer.SerializeToElement(fields[i]);
            objects.Add(row);
        }
        string label = delimiter switch { ',' => "Comma", '\t' => "Tab", ';' => "Semicolon", '|' => "Pipe", _ => delimiter.ToString() };
        // A file cut at a line break may end inside a quoted field, so its last record is not trusted.
        if (cut && objects.Count > 1) objects.RemoveAt(objects.Count - 1);
        var table = Table(path, delimiter == '\t' ? "TSV" : "CSV", encoding, label, sha, bytes, objects, issues, issueCount, cut);
        // Rows shorter than the header keep their missing cells undefined; make sure every header column exists.
        if (names != null && table.Columns.Length < names.Length)
            return new SourceTable { Path = path, Format = table.Format, Encoding = encoding, Delimiter = label, Sha256 = sha, Bytes = bytes, Columns = names, Issues = issues, IssueCount = issueCount, Truncated = table.Truncated,
                Rows = [.. table.Rows.Select(r => { var cells = new JsonElement[names.Length]; for (int i = 0; i < table.Columns.Length; i++) cells[Array.IndexOf(names, table.Columns[i])] = r[i]; return cells; })] };
        return table;
    }

    /// <summary>The same table under a display name and with a note of where it was downloaded from.</summary>
    public static SourceTable Named(SourceTable table, string label, string origin) => new()
    {
        Path = table.Path, Label = label, Origin = origin, Format = table.Format, Encoding = table.Encoding, Delimiter = table.Delimiter, Sha256 = table.Sha256, Bytes = table.Bytes,
        Columns = table.Columns, Rows = table.Rows, Issues = table.Issues, IssueCount = table.IssueCount, Truncated = table.Truncated,
    };

    // ---------------------------------------------------------------- cells and columns

    /// <summary>A cell as text: strings as they are, numbers and booleans as written, lists and objects as JSON.</summary>
    public static string Text(JsonElement value) => value.ValueKind switch
    {
        JsonValueKind.String => value.GetString() ?? "",
        JsonValueKind.Undefined or JsonValueKind.Null => "",
        _ => value.GetRawText(),
    };

    public static SourceColumn[] Profile(SourceTable table)
    {
        int take = Math.Min(table.Rows.Count, ProfileRows);
        var result = new SourceColumn[table.Columns.Length];
        for (int c = 0; c < table.Columns.Length; c++)
        {
            var distinct = new HashSet<string>(StringComparer.Ordinal); var lengths = new List<int>(); var kinds = new HashSet<string>(); int empty = 0; bool capped = false;
            for (int r = 0; r < take; r++)
            {
                var cell = table.Rows[r][c]; string text = Text(cell);
                if (string.IsNullOrWhiteSpace(text)) { empty++; continue; }
                kinds.Add(cell.ValueKind switch
                {
                    JsonValueKind.Array => "list", JsonValueKind.Object => "object", JsonValueKind.Number => "number", JsonValueKind.True or JsonValueKind.False => "yes/no",
                    _ => double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out _) ? "number" : "text",
                });
                lengths.Add(text.Length);
                if (distinct.Count < DistinctCap) distinct.Add(text); else if (!distinct.Contains(text)) capped = true;
            }
            lengths.Sort();
            result[c] = new(table.Columns[c], kinds.Count == 0 ? "empty" : kinds.Count == 1 ? kinds.First() : kinds.Contains("text") ? "text" : "mixed", distinct.Count, capped, empty, lengths.Count == 0 ? 0 : lengths[lengths.Count / 2]);
        }
        return result;
    }

    // ---------------------------------------------------------------- detection

    static readonly Dictionary<string, string> KnownRoles = new(StringComparer.OrdinalIgnoreCase)
    {
        ["system"] = "system", ["user"] = "user", ["human"] = "user", ["customer"] = "user", ["client"] = "user", ["prompter"] = "user", ["question"] = "user",
        ["assistant"] = "assistant", ["gpt"] = "assistant", ["bot"] = "assistant", ["model"] = "assistant", ["agent"] = "assistant", ["support"] = "assistant", ["answer"] = "assistant", ["chatgpt"] = "assistant", ["bard"] = "assistant",
    };

    static string? Find(SourceColumn[] columns, params string[] names) =>
        names.Select(n => columns.FirstOrDefault(c => string.Equals(c.Name, n, StringComparison.OrdinalIgnoreCase))?.Name).FirstOrDefault(n => n != null);

    static bool IsTurnList(SourceTable table, string column, string role, string content)
    {
        int index = table.Column(column), seen = 0;
        foreach (var row in table.Rows.Take(200))
        {
            var cell = row[index];
            if (cell.ValueKind is JsonValueKind.Undefined or JsonValueKind.Null) continue;
            if (cell.ValueKind != JsonValueKind.Array) return false;
            foreach (var item in cell.EnumerateArray())
                if (item.ValueKind != JsonValueKind.Object || !item.TryGetProperty(role, out _) || !item.TryGetProperty(content, out _)) return false;
            seen++;
        }
        return seen > 0;
    }

    static Dictionary<string, string> RolesIn(IEnumerable<string> names)
    {
        var roles = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        foreach (var name in names.Where(n => !string.IsNullOrWhiteSpace(n)).Distinct(StringComparer.OrdinalIgnoreCase).Take(12))
            roles[name] = KnownRoles.GetValueOrDefault(name.Trim(), "skip");
        return roles;
    }

    static IEnumerable<string> TurnRoles(SourceTable table, string column, string key)
    {
        int index = table.Column(column);
        foreach (var row in table.Rows.Take(2000))
            if (row[index].ValueKind == JsonValueKind.Array)
                foreach (var item in row[index].EnumerateArray())
                    if (item.ValueKind == JsonValueKind.Object && item.TryGetProperty(key, out var role)) yield return Text(role);
    }

    /// <summary>The best guess at how this file maps to conversations, and a sentence saying why.</summary>
    public static (SourceMapping Mapping, string Why, bool Confident) Detect(SourceTable table, SourceColumn[] columns)
    {
        // An entity is worth suggesting only when values repeat, so that the split has groups to work with.
        string? Group(params string[] skip) => columns.Where(c => !skip.Contains(c.Name) && c.Kind is "text" or "number" && c.Distinct is >= 2 and <= 200 && c.Distinct < Math.Min(table.Rows.Count, ProfileRows) && !c.DistinctCapped && c.Empty == 0 && c.MedianLength <= 60)
            .OrderBy(c => Array.FindIndex(["intent", "category", "topic", "product", "label", "type", "source", "task"], n => c.Name.Contains(n, StringComparison.OrdinalIgnoreCase)) is var i && i >= 0 ? i : 99)
            .ThenByDescending(c => c.Distinct).FirstOrDefault()?.Name;

        if (Find(columns, "messages") is { } messages && IsTurnList(table, messages, "role", "content"))
        {
            var roles = RolesIn(TurnRoles(table, messages, "role"));
            if (Find(columns, "entity") is { } entity)
                return (new() { Shape = SourceShapes.AiGym, MessagesColumn = messages, EntityColumn = entity, Roles = roles }, "Rows already have an entity and a list of role / content messages.", true);
            return (new() { Shape = SourceShapes.Messages, MessagesColumn = messages, EntityColumn = Group(messages), Roles = roles }, "The messages column holds lists of role / content turns.", true);
        }
        foreach (var name in new[] { "conversations", "conversation", "messages", "dialog", "dialogue" })
            if (Find(columns, name) is { } list && IsTurnList(table, list, "from", "value"))
                return (new() { Shape = SourceShapes.ShareGpt, MessagesColumn = list, EntityColumn = Group(list), Roles = RolesIn(TurnRoles(table, list, "from")) }, $"The {list} column holds lists of from / value turns.", true);

        string? text = Find(columns, "text", "content", "message", "body", "utterance", "tweet"), speaker = Find(columns, "speaker", "role", "sender", "author", "from", "author_type", "sender_type");
        var parent = columns.FirstOrDefault(c => Regex.IsMatch(c.Name, @"^(parent(_?id)?|in_response_to.*id|in_reply_to.*id|reply_to.*id|parent_message_id)$", RegexOptions.IgnoreCase));
        string? own = Find(columns, "message_id", "tweet_id", "id", "post_id", "comment_id");
        // "inbound" is how support exports mark who wrote a message: true is the customer.
        speaker ??= Find(columns, "inbound");
        if (text != null && speaker != null && parent != null && own != null && own != parent.Name)
        {
            int index = table.Column(speaker);
            var roles = RolesIn(table.Rows.Take(ProfileRows).Select(r => Text(r[index])));
            if (speaker.Equals("inbound", StringComparison.OrdinalIgnoreCase)) roles = new(StringComparer.OrdinalIgnoreCase) { ["True"] = "user", ["False"] = "assistant" };
            return (new() { Shape = SourceShapes.Threads, IdColumn = own, ParentColumn = parent.Name, SpeakerColumn = speaker, TextColumn = text, Roles = roles, EntityColumn = Group(own, parent.Name, speaker, text) },
                $"Each row has its own {own} and a {parent.Name} naming the message it answers, so replies form threads.", true);
        }
        var conversation = columns.FirstOrDefault(c => Regex.IsMatch(c.Name, @"(conversation|ticket|thread|chat|session|dialog|case).*(id|key|number|no)$|^(conversation|ticket|thread|chat|session|dialogue?)$", RegexOptions.IgnoreCase) && (c.DistinctCapped || c.Distinct < Math.Min(table.Rows.Count, ProfileRows)));
        if (text != null && speaker != null && conversation != null && columns.First(c => c.Name == speaker).Distinct is >= 2 and <= 12)
        {
            string? order = Find(columns, "sent_at", "created_at", "timestamp", "time", "date", "datetime", "turn", "turn_index", "position", "sequence", "order", "index", "message_index");
            int index = table.Column(speaker);
            return (new() { Shape = SourceShapes.TurnPerRow, ConversationColumn = conversation.Name, OrderColumn = order, SpeakerColumn = speaker, TextColumn = text, EntityColumn = Group(conversation.Name, speaker, text, order ?? ""),
                Roles = RolesIn(table.Rows.Take(ProfileRows).Select(r => Text(r[index]))) }, $"{conversation.Name} repeats and {speaker} says who is talking, so each row looks like one turn of a conversation.", true);
        }

        if (Find(columns, "instruction") is { } instruction && Find(columns, "output", "response") is { } output)
            return (new() { Shape = SourceShapes.Alpaca, UserColumn = instruction, InputColumn = Find(columns, "input", "context"), AssistantColumn = output, SystemColumn = Find(columns, "system"), EntityColumn = Group(instruction, output) },
                $"{instruction} and {output} columns: an instruction dataset.", true);
        string? user = Find(columns, "prompt", "question", "query", "input", "user", "human", "request", "instruction", "source"), assistant = Find(columns, "response", "answer", "completion", "output", "assistant", "reply", "target", "gpt");
        // Names such as client_question and agent_answer: a text column whose name contains a prompt word, and one with a reply word.
        // A "refined" or "summary" column is a derived copy, so the plain one is preferred.
        string? Containing(params string[] words) => columns.Where(c => c.Kind == "text" && words.Any(w => c.Name.Contains(w, StringComparison.OrdinalIgnoreCase)))
            .OrderBy(c => Regex.IsMatch(c.Name, "refined|summary|rewritten|cleaned", RegexOptions.IgnoreCase) ? 1 : 0).ThenBy(c => c.Name.Length).FirstOrDefault()?.Name;
        string? system = Find(columns, "system", "system_prompt");
        if (user == null || assistant == null)
        {
            // "instruction" beside a question-like column is usually the system prompt, not what the person asked.
            string? asked = Containing("question", "prompt", "query", "request", "customer", "client", "user", "human");
            if (user is "instruction" or "Instruction" or "input" or "source" && asked != null && asked != user && system == null) { system = user; user = asked; }
            user ??= asked;
            assistant ??= Containing("answer", "response", "reply", "completion", "agent", "assistant");
        }
        if (user != null && assistant != null && user != assistant)
            return (new() { Shape = SourceShapes.PromptResponse, UserColumn = user, AssistantColumn = assistant, SystemColumn = system, EntityColumn = Group(user, assistant) },
                $"{user} looks like the prompt and {assistant} like the reply" + (system != null && system != "system" && system != "system_prompt" ? $", with {system} as the system prompt." : "."), true);

        // Nothing recognised: offer the two longest text columns so the form starts filled in.
        var longest = columns.Where(c => c.Kind == "text").OrderByDescending(c => c.MedianLength).Take(2).Select(c => c.Name).ToArray();
        var first = table.Columns.FirstOrDefault(c => longest.Contains(c)); var second = table.Columns.LastOrDefault(c => longest.Contains(c));
        return (new() { Shape = SourceShapes.PromptResponse, UserColumn = first, AssistantColumn = second == first ? null : second, EntityColumn = Group(longest) }, "The columns were not recognised. Choose which column is the prompt and which is the reply.", false);
    }

    // ---------------------------------------------------------------- conversion

    static bool Matches(SourceRule? rule, SourceTable table, JsonElement[] row)
    {
        if (rule is null) return false;
        int index = table.Column(rule.Column);
        if (index < 0) return false;
        string cell = Text(row[index]).Trim(), value = rule.Value.Trim();
        bool numeric = double.TryParse(cell, NumberStyles.Float, CultureInfo.InvariantCulture, out double a) & double.TryParse(value, NumberStyles.Float, CultureInfo.InvariantCulture, out double b);
        return rule.Op switch
        {
            "empty" => cell.Length == 0,
            "not empty" => cell.Length > 0,
            "=" => numeric ? a == b : string.Equals(cell, value, StringComparison.OrdinalIgnoreCase),
            "!=" => numeric ? a != b : !string.Equals(cell, value, StringComparison.OrdinalIgnoreCase),
            "<=" => numeric && a <= b,
            ">=" => numeric && a >= b,
            _ => false,
        };
    }

    static int Order(string a, string b)
    {
        if (double.TryParse(a, NumberStyles.Float, CultureInfo.InvariantCulture, out double x) && double.TryParse(b, NumberStyles.Float, CultureInfo.InvariantCulture, out double y)) return x.CompareTo(y);
        if (DateTimeOffset.TryParse(a, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var s) && DateTimeOffset.TryParse(b, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var t)) return s.CompareTo(t);
        return string.CompareOrdinal(a, b);
    }

    sealed record Draft(string Entity, List<GymMessage> Messages, string? Problem = null);

    public static SourceConversion Convert(SourceTable table, SourceMapping map, CancellationToken ct = default)
    {
        var removed = new SortedDictionary<string, int>(StringComparer.Ordinal); var examples = new List<GymExample>(); int conversations = 0;
        void Remove(string reason) => removed[reason] = removed.GetValueOrDefault(reason) + 1;
        string? Role(string name) => map.Roles.TryGetValue(name.Trim(), out var role) ? role : KnownRoles.GetValueOrDefault(name.Trim());
        int entityColumn = table.Column(map.EntityColumn);
        string Cell(JsonElement[] row, string? column) => table.Column(column) is >= 0 and var i ? Text(row[i]) : "";

        IEnumerable<Draft> Drafts()
        {
            if (map.Shape == SourceShapes.Threads)
            {
                int id = table.Column(map.IdColumn), up = table.Column(map.ParentColumn), speaker = table.Column(map.SpeakerColumn), text = table.Column(map.TextColumn);
                if (id < 0 || up < 0 || speaker < 0 || text < 0) throw new InvalidDataException("Choose the message ID, parent ID, speaker and text columns.");
                var byId = new Dictionary<string, int>(StringComparer.Ordinal); var answered = new HashSet<string>(StringComparer.Ordinal);
                for (int i = 0; i < table.Rows.Count; i++)
                {
                    string key = Text(table.Rows[i][id]).Trim();
                    if (key.Length > 0) byId.TryAdd(key, i);
                    string above = Text(table.Rows[i][up]).Trim();
                    if (above.Length > 0) answered.Add(above);
                }
                // One conversation per message that nothing replies to: the path from the first message down to it.
                for (int leaf = 0; leaf < table.Rows.Count; leaf++)
                {
                    string key = Text(table.Rows[leaf][id]).Trim();
                    if (key.Length == 0 || answered.Contains(key) || byId[key] != leaf) continue;
                    var path = new List<int>(); var seen = new HashSet<int>(); int at = leaf;
                    while (path.Count < 512 && seen.Add(at))
                    {
                        path.Add(at);
                        string above = Text(table.Rows[at][up]).Trim();
                        if (above.Length == 0 || !byId.TryGetValue(above, out at)) break;
                    }
                    path.Reverse();
                    if (path.Any(i => Matches(map.Exclude, table, table.Rows[i]))) { yield return new("", [], "Left out by your filter"); continue; }
                    var messages = new List<GymMessage>(); string? problem = null;
                    foreach (int i in path)
                    {
                        var row = table.Rows[i]; string role = Role(Text(row[speaker])) ?? "";
                        if (role == "skip") continue;
                        if (role is not ("system" or "user" or "assistant")) { problem = "Speaker has no role"; break; }
                        messages.Add(new(role, Text(row[text]), role == "assistant" && Matches(map.ContextOnly, table, row) ? 0 : null));
                    }
                    yield return new(entityColumn >= 0 ? Text(table.Rows[path[0]][entityColumn]) : Text(table.Rows[path[0]][id]).Trim(), messages, problem);
                }
                yield break;
            }
            if (map.Shape == SourceShapes.TurnPerRow)
            {
                int key = table.Column(map.ConversationColumn), speaker = table.Column(map.SpeakerColumn), text = table.Column(map.TextColumn), order = table.Column(map.OrderColumn);
                if (key < 0 || speaker < 0 || text < 0) throw new InvalidDataException("Choose the conversation ID, speaker and text columns.");
                var groups = new Dictionary<string, List<(JsonElement[] Row, int Index)>>(StringComparer.Ordinal); var keys = new List<string>();
                for (int i = 0; i < table.Rows.Count; i++)
                {
                    string id = Text(table.Rows[i][key]);
                    if (!groups.TryGetValue(id, out var rows)) { groups[id] = rows = []; keys.Add(id); }
                    rows.Add((table.Rows[i], i));
                }
                foreach (var id in keys)
                {
                    var rows = groups[id];
                    if (string.IsNullOrWhiteSpace(id)) { yield return new("", [], "No conversation ID"); continue; }
                    if (rows.Any(r => Matches(map.Exclude, table, r.Row))) { yield return new("", [], "Left out by your filter"); continue; }
                    if (order >= 0) rows = [.. rows.OrderBy(r => Text(r.Row[order]), Comparer<string>.Create(Order)).ThenBy(r => r.Index)];
                    var messages = new List<GymMessage>(); string? problem = null;
                    foreach (var (row, _) in rows)
                    {
                        string name = Text(row[speaker]), role = Role(name) ?? "";
                        if (role == "skip") continue;
                        if (role is not ("system" or "user" or "assistant")) { problem = "Speaker has no role"; break; }
                        messages.Add(new(role, Text(row[text]), role == "assistant" && Matches(map.ContextOnly, table, row) ? 0 : null));
                    }
                    yield return new(entityColumn >= 0 ? Text(rows[0].Row[entityColumn]) : id, messages, problem);
                }
                yield break;
            }
            for (int i = 0; i < table.Rows.Count; i++)
            {
                var row = table.Rows[i];
                if (Matches(map.Exclude, table, row)) { yield return new("", [], "Left out by your filter"); continue; }
                // The file name keeps row 1 of one file apart from row 1 of another when several are combined.
                string entity = entityColumn >= 0 ? Text(row[entityColumn]) : table.File + " · row " + (i + 1).ToString(CultureInfo.InvariantCulture);
                var messages = new List<GymMessage>(); string? problem = null;
                if (map.Shape is SourceShapes.AiGym or SourceShapes.Messages or SourceShapes.ShareGpt)
                {
                    bool share = map.Shape == SourceShapes.ShareGpt; int column = table.Column(map.MessagesColumn);
                    if (column < 0) throw new InvalidDataException("Choose the column that holds the messages.");
                    if (row[column].ValueKind != JsonValueKind.Array) problem = "Not a list of messages";
                    else foreach (var item in row[column].EnumerateArray())
                    {
                        if (item.ValueKind != JsonValueKind.Object || !item.TryGetProperty(share ? "from" : "role", out var who) || !item.TryGetProperty(share ? "value" : "content", out var said)) { problem = "Not a list of messages"; break; }
                        string role = Role(Text(who)) ?? "";
                        if (role == "skip") continue;
                        if (role is not ("system" or "user" or "assistant")) { problem = "Speaker has no role"; break; }
                        int? weight = role == "assistant" && item.TryGetProperty("weight", out var w) && w.ValueKind == JsonValueKind.Number && w.TryGetInt32(out int n) && n is 0 or 1 ? n : null;
                        messages.Add(new(role, Text(said), weight));
                    }
                }
                else
                {
                    if (table.Column(map.UserColumn) < 0 || table.Column(map.AssistantColumn) < 0) throw new InvalidDataException("Choose the prompt and reply columns.");
                    string system = Cell(row, map.SystemColumn), prompt = Cell(row, map.UserColumn), input = Cell(row, map.InputColumn);
                    if (!string.IsNullOrWhiteSpace(system)) messages.Add(new("system", system));
                    messages.Add(new("user", string.IsNullOrWhiteSpace(input) ? prompt : string.IsNullOrWhiteSpace(prompt) ? input : prompt + "\n\n" + input));
                    messages.Add(new("assistant", Cell(row, map.AssistantColumn)));
                }
                yield return new(entity, messages, problem);
            }
        }

        foreach (var draft in Drafts())
        {
            if ((++conversations & 1023) == 0) ct.ThrowIfCancellationRequested();
            if (draft.Problem != null) { Remove(draft.Problem); continue; }
            var messages = draft.Messages;
            if (!string.IsNullOrWhiteSpace(map.SystemPrompt) && (messages.Count == 0 || messages[0].role != "system")) messages.Insert(0, new("system", map.SystemPrompt.Trim()));
            if (map.JoinTurns)
                for (int i = messages.Count - 1; i > 0; i--)
                    if (messages[i].role == messages[i - 1].role && !string.IsNullOrWhiteSpace(messages[i].content) && !string.IsNullOrWhiteSpace(messages[i - 1].content))
                    {
                        // A joined reply is context only when every part of it was.
                        messages[i - 1] = new(messages[i].role, messages[i - 1].content + "\n" + messages[i].content, messages[i].weight == 0 && messages[i - 1].weight == 0 ? 0 : messages[i - 1].weight == 0 ? messages[i].weight : messages[i - 1].weight);
                        messages.RemoveAt(i);
                    }
            if (map.TrimTrailing) while (messages.Count > 0 && messages[^1].role != "assistant") messages.RemoveAt(messages.Count - 1);
            if (string.IsNullOrWhiteSpace(draft.Entity)) { Remove("No entity"); continue; }
            if (draft.Entity.Length > 500) { Remove("Entity is over 500 characters"); continue; }
            foreach (var part in Parts(messages, map.SplitLong))
            {
                string? problem = !part.Any(m => m.role == "assistant") ? "No assistant reply"
                    : part[^1].role != "assistant" ? "Last message is not from the assistant"
                    : !part.Any(m => m.role == "user") ? "No user message"
                    : part.Any(m => string.IsNullOrWhiteSpace(m.content)) ? "A message is blank"
                    : part.Any(m => m.content.Length > 32000) ? "A message is over 32,000 characters"
                    : part.Count > 64 ? "More than 64 messages"
                    : !part.Any(m => m.role == "assistant" && m.weight != 0) ? "No reply to learn from"
                    : null;
                if (problem != null) Remove(problem); else examples.Add(new(draft.Entity, [.. part]));
            }
        }
        return new(examples, removed, conversations);
    }

    /// <summary>A conversation of up to 64 messages is one part. A longer one is cut after assistant replies, repeating its system message.</summary>
    static IEnumerable<List<GymMessage>> Parts(List<GymMessage> messages, bool split)
    {
        if (messages.Count <= 64 || !split) { yield return messages; yield break; }
        var system = messages[0].role == "system" ? messages[0] : null; int start = system == null ? 0 : 1, room = system == null ? 64 : 63;
        while (start < messages.Count)
        {
            int end = Math.Min(messages.Count, start + room), cut = end;
            if (end < messages.Count) { cut = messages.FindLastIndex(end - 1, end - start, m => m.role == "assistant") + 1; if (cut <= start) cut = end; }
            var part = messages.GetRange(start, cut - start);
            if (system != null) part.Insert(0, system);
            yield return part;
            start = cut;
        }
    }

    // ---------------------------------------------------------------- check

    [GeneratedRegex(@"[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}")] private static partial Regex Email();
    [GeneratedRegex(@"(?<![\w.+-])\+?\(?\d(?:[\s().-]{0,2}\d){9,14}(?![\w-])")] private static partial Regex Phone();

    static string Hash(string text) => System.Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(text)));
    /// <summary>The text of a conversation without case, spacing or punctuation, for spotting copies across the split.</summary>
    static string Normal(GymExample example)
    {
        var builder = new StringBuilder(); bool gap = false;
        foreach (var message in example.messages)
        {
            foreach (char c in message.content)
                if (char.IsLetterOrDigit(c)) { if (gap && builder.Length > 0) builder.Append(' '); builder.Append(char.ToLowerInvariant(c)); gap = false; } else gap = true;
            builder.Append('\n'); gap = false;
        }
        return builder.ToString();
    }

    static HashSet<string> HeldOutEntities(IEnumerable<GymExample> examples)
    {
        var entities = examples.Select(x => x.entity).Distinct(StringComparer.Ordinal).ToArray();
        return entities.OrderBy(Hash, StringComparer.Ordinal).Take(Math.Max(1, (int)Math.Ceiling(entities.Length * .2))).ToHashSet(StringComparer.Ordinal);
    }

    /// <summary>
    /// Removes exact duplicates, optionally masks emails and phone numbers, keeps at most <see cref="CheckOptions.Keep"/>
    /// conversations spread evenly across entities, then removes held-out conversations that also appear in training.
    /// The same input, options and seed give the same result on every computer.
    /// </summary>
    public static CheckReport Check(IReadOnlyList<GymExample> converted, CheckOptions options, CancellationToken ct = default) => Check(converted, null, options, ct);

    /// <summary>
    /// The check with a held-out file of the user's own. Its conversations are the whole held-out side: duplicates are
    /// removed across both, a training conversation whose entity is also in the held-out file is removed, the size choice
    /// applies to training only, and held-out conversations that repeat a training one are removed.
    /// </summary>
    public static CheckReport Check(IReadOnlyList<GymExample> converted, IReadOnlyList<GymExample>? heldOutFile, CheckOptions options, CancellationToken ct = default)
    {
        int keep = Math.Clamp(options.Keep, 2, GymDatasets.MaxExamples), emails = 0, phones = 0;
        var unique = new List<(GymExample Example, string Key)>(); var seen = new HashSet<string>(StringComparer.Ordinal);
        var fromFile = new HashSet<string>(StringComparer.Ordinal);
        int trainingCount = converted.Count;
        foreach (var (source, index) in converted.Concat(heldOutFile ?? []).Select((x, i) => (x, i)))
        {
            if ((unique.Count & 1023) == 0) ct.ThrowIfCancellationRequested();
            var example = source;
            foreach (var message in source.messages) { emails += Email().Count(message.content); phones += Phone().Count(Email().Replace(message.content, " ")); }
            if (options.MaskPersonal) example = source with { messages = [.. source.messages.Select(m => m with { content = Phone().Replace(Email().Replace(m.content, "[EMAIL]"), "[PHONE]") })] };
            // Two conversations with the same messages are duplicates even under different entities.
            string key = Hash(JsonSerializer.Serialize(example.messages));
            if (seen.Add(key)) { unique.Add((example, key)); if (index >= trainingCount) fromFile.Add(key); }
        }
        int passed = unique.Count;
        if (heldOutFile != null) return CheckOwn(unique, fromFile, converted.Count + heldOutFile.Count, passed, keep, emails, phones, options);

        // Sampling without a random number generator: order by a hash of the seed, then deal one conversation per entity in turn.
        IEnumerable<(GymExample Example, string Key)> chosen = unique;
        if (unique.Count > keep)
        {
            var queues = unique.GroupBy(x => x.Example.entity, StringComparer.Ordinal).OrderBy(g => Hash(options.Seed + "\n" + g.Key), StringComparer.Ordinal)
                .Select(g => new Queue<(GymExample, string)>(g.OrderBy(x => Hash(options.Seed + "\n" + x.Key), StringComparer.Ordinal))).ToList();
            var picked = new HashSet<string>(StringComparer.Ordinal);
            while (picked.Count < keep)
                foreach (var queue in queues) { if (queue.Count > 0 && picked.Count < keep) picked.Add(queue.Dequeue().Item2); }
            chosen = unique.Where(x => picked.Contains(x.Key));
        }
        var examples = chosen.Select(x => x.Example).ToList();

        // A held-out conversation whose text also sits in training would make the test easier than it is.
        int leaks = 0;
        for (int round = 0; round < 8; round++)
        {
            var held = HeldOutEntities(examples);
            var training = examples.Where(x => !held.Contains(x.entity)).Select(Normal).ToHashSet(StringComparer.Ordinal);
            int before = examples.Count;
            examples.RemoveAll(x => held.Contains(x.entity) && training.Contains(Normal(x)));
            leaks += before - examples.Count;
            // Removing every conversation of an entity changes which entities are held out, so look again.
            if (before == examples.Count || HeldOutEntities(examples).SetEquals(held)) break;
        }

        var heldOut = examples.Count == 0 ? [] : HeldOutEntities(examples);
        int heldCount = examples.Count(x => heldOut.Contains(x.entity));
        long bytes = 0; int longest = 0;
        foreach (var example in examples) { bytes += Encoding.UTF8.GetByteCount(JsonSerializer.Serialize(example)) + 1; longest = Math.Max(longest, example.messages.Sum(m => m.content.Length)); }
        return new([.. examples], converted.Count, converted.Count - passed, passed, leaks, emails, phones, examples.Select(x => x.entity).Distinct(StringComparer.Ordinal).Count(), heldOut.Count, examples.Count - heldCount, heldCount, bytes, longest);
    }

    static CheckReport CheckOwn(List<(GymExample Example, string Key)> unique, HashSet<string> fromFile, int converted, int passed, int keep, int emails, int phones, CheckOptions options)
    {
        var heldEntities = unique.Where(x => fromFile.Contains(x.Key)).Select(x => x.Example.entity).ToHashSet(StringComparer.Ordinal);
        var training = unique.Where(x => !fromFile.Contains(x.Key)).ToList();
        int sameEntity = training.RemoveAll(x => heldEntities.Contains(x.Example.entity));
        // The size choice applies to training; the held-out file is kept whole.
        int sizeLeftOut = Math.Max(0, training.Count - keep);
        if (training.Count > keep)
        {
            var queues = training.GroupBy(x => x.Example.entity, StringComparer.Ordinal).OrderBy(g => Hash(options.Seed + "\n" + g.Key), StringComparer.Ordinal)
                .Select(g => new Queue<(GymExample, string)>(g.OrderBy(x => Hash(options.Seed + "\n" + x.Key), StringComparer.Ordinal))).ToList();
            var picked = new HashSet<string>(StringComparer.Ordinal);
            while (picked.Count < keep)
                foreach (var queue in queues) { if (queue.Count > 0 && picked.Count < keep) picked.Add(queue.Dequeue().Item2); }
            training = [.. training.Where(x => picked.Contains(x.Key))];
        }
        var trainingText = training.Select(x => Normal(x.Example)).ToHashSet(StringComparer.Ordinal);
        var held = unique.Where(x => fromFile.Contains(x.Key)).Select(x => x.Example).ToList();
        int leaks = held.RemoveAll(x => trainingText.Contains(Normal(x)));
        var examples = training.Select(x => x.Example).Concat(held).ToArray();
        var own = held.Select(x => x.entity).Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal).ToArray();
        long bytes = 0; int longest = 0;
        foreach (var example in examples) { bytes += Encoding.UTF8.GetByteCount(JsonSerializer.Serialize(example)) + 1; longest = Math.Max(longest, example.messages.Sum(m => m.content.Length)); }
        return new(examples, converted, converted - passed, passed, leaks, emails, phones, examples.Select(x => x.entity).Distinct(StringComparer.Ordinal).Count(), own.Length, training.Count, held.Count, bytes, longest)
        { OwnHeldOut = own, SameEntity = sameEntity, SizeLeftOut = sizeLeftOut };
    }

    // ---------------------------------------------------------------- save

    /// <summary>Why this result cannot be saved yet, or null when it can.</summary>
    public static string? Blocker(CheckReport report) =>
        report.Examples.Length < 2 ? "Fewer than two conversations are left. Check the mapping."
        : report.Entities < 2 ? "Every conversation has the same entity. Choose an entity column with at least two values, or none."
        : report.OwnHeldOut != null && report.HeldOut == 0 ? "No held-out conversations are left. Check the held-out file's mapping, or that it does not repeat training."
        : report.OwnHeldOut != null && report.Training == 0 ? "No training conversations are left: each one shares its entity with the held-out file. In the mapping, choose an entity whose values differ between the files, or none."
        : report.Examples.Length > GymDatasets.MaxExamples ? "Training and held-out conversations together are over 50,000. Keep fewer for training."
        : report.Bytes > GymDatasets.MaxSourceBytes ? "The result is larger than 128 MiB. Keep fewer conversations."
        : null;

    /// <summary>Saves the checked conversations as a dataset, with a record of where they came from beside it.</summary>
    /// <param name="tokenLimit">When conversations over a token length were left out before the check, that length and how many.</param>
    public static GymDataset Save(string root, string name, IReadOnlyList<(SourceTable Table, SourceMapping Mapping, SourceConversion Conversion)> sources, CheckOptions options, CheckReport report, (int Limit, int LeftOut, string Tokenizer)? tokenLimit = null, string? heldOutFile = null)
    {
        if (Blocker(report) is { } blocker) throw new InvalidDataException(blocker);
        name = name.Trim();
        if (name.Length is 0 or > 120 || name.IndexOfAny(System.IO.Path.GetInvalidFileNameChars()) >= 0) throw new InvalidDataException("Give the dataset a name of up to 120 characters without \\ / : * ? \" < > |.");
        var rows = report.Examples;
        var dataset = new GymDataset(Guid.NewGuid(), name, DateTimeOffset.UtcNow, GymFiles.Hash(string.Join("\n", sources.Select(s => s.Table.Sha256))), rows, GymFiles.Hash(JsonSerializer.Serialize(rows)), report.OwnHeldOut);
        GymDatasets.Save(root, dataset);
        GymFiles.Atomic(System.IO.Path.Combine(root, "datasets", dataset.Id + ".source"), new
        {
            Version = 1,
            Kind = "ai-gym-dataset-source",
            DatasetId = dataset.Id,
            Files = sources.Select(s => new { Name = s.Table.File, s.Table.Origin, s.Table.Path, s.Table.Sha256, s.Table.Bytes, s.Table.Format, s.Table.Encoding, s.Table.Delimiter, Rows = s.Table.Rows.Count, s.Mapping, s.Conversion.Conversations, Converted = s.Conversion.Examples.Count, s.Conversion.Removed }),
            Check = new { options.Keep, options.Seed, options.MaskPersonal, report.Converted, report.Duplicates, report.Leaks, Saved = rows.Length, Split = report.OwnHeldOut == null ? "entity" : "file", HeldOutFile = report.OwnHeldOut == null ? null : heldOutFile, report.SameEntity },
            Tokens = tokenLimit is { } t ? new { t.Limit, t.LeftOut, t.Tokenizer } : null,
        });
        return dataset;
    }
}
