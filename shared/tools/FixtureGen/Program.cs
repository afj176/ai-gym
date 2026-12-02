using System.Text;
using System.Text.Json;
using AiGym;

// Usage: dotnet run --project shared/tools/FixtureGen -- shared/fixtures/datasets
// Each case folder holds input.jsonl (written here) and what the Windows reference produces for it.
// The macOS and Linux clients must reproduce expected.json, train.jsonl and evaluation.jsonl, and read dataset.json.
var output = Path.GetFullPath(args.Length > 0 ? args[0] : Path.Combine("shared", "fixtures", "datasets"));
var utf8 = new UTF8Encoding(false);
string Row(string entity, params (string Role, string Content)[] messages) =>
    JsonSerializer.Serialize(new { entity, messages = messages.Select(m => new { role = m.Role, content = m.Content }) });

var cases = new Dictionary<string, byte[]>
{
    ["basic"] = utf8.GetBytes(string.Join("\n", Enumerable.Range(0, 12).Select(i => Row("entity-" + i / 2, ("user", "Question " + i), ("assistant", "Answer " + i)))) + "\n"),
    // Escaping is the hard part of parity: quotes, backslashes, HTML-sensitive characters, controls, non-ASCII and non-BMP text.
    ["unicode"] = utf8.GetBytes(string.Join("\n",
    [
        Row("café-naïve", ("system", "Answer briefly."), ("user", "Quote \"this\" and a back\\slash?"), ("assistant", "Sure: <b>&</b> 'quoted' + `ticks`")),
        Row("東京", ("user", "Tabs\tand\nnewlines\r\nhere"), ("assistant", "Control \u0001 char and DEL \u007f")),
        Row("emoji-\U0001F642", ("user", "Emoji \U0001F642\U0001F44D\U0001F3FD and line sep \x2028 para \x2029"), ("assistant", "Non-BMP \U0001D11E and ü")),
        Row("plain", ("user", "Hello"), ("assistant", "Hi")),
        Row("plain", ("user", "Hello again"), ("assistant", "Hi again")),
        Row("ümlaut", ("user", "Ä Ö Ü ß €"), ("assistant", "£ ¥ © ®")),
    ]) + "\n"),
    // CRLF line endings, a UTF-8 byte order mark and blank lines are accepted on import.
    ["crlf-bom"] = [.. new byte[] { 0xEF, 0xBB, 0xBF }, .. utf8.GetBytes("\r\n" + string.Join("\r\n\r\n", Enumerable.Range(0, 7).Select(i => Row("e" + i, ("user", "Q" + i), ("assistant", "A" + i)))) + "\r\n")],
    ["many-entities"] = utf8.GetBytes(string.Join("\n", Enumerable.Range(0, 46).Select(i => Row($"customer-{i % 23:00}", ("user", $"Ticket {i}"), ("assistant", $"Resolved {i}"))))),
    // Optional members: "weight" on assistant replies (0 keeps a reply as context only) and "origin" on rows a model wrote.
    ["weights"] = utf8.GetBytes(string.Join("\n",
    [
        """{"entity":"billing","messages":[{"role":"user","content":"I was charged twice"},{"role":"assistant","content":"Not my problem.","weight":0},{"role":"user","content":"Can someone help?"},{"role":"assistant","content":"Sorry about that. I have refunded the duplicate charge."}]}""",
        """{"entity":"billing","messages":[{"role":"user","content":"Refund please"},{"role":"assistant","content":"Done, it will arrive in 3 days.","weight":1}],"origin":"generated"}""",
        """{"entity":"router","origin":"generated","messages":[{"content":"Light is red","role":"user"},{"weight":1,"role":"assistant","content":"Restart it and wait two minutes."}],"note":"unknown members are ignored"}""",
        """{"entity":"router","messages":[{"role":"system","content":"Be brief."},{"role":"user","content":"No signal"},{"role":"assistant","content":"Check the cable.","weight":null}],"origin":null}""",
        Row("wifi", ("user", "Slow in the evening"), ("assistant", "Try the 5 GHz band.")),
        Row("mesh", ("user", "How do I reset it?"), ("assistant", "Hold the button for ten seconds.")),
    ]) + "\n"),
};
var invalid = new Dictionary<string, string>
{
    ["one-entity"] = Row("solo", ("user", "Q"), ("assistant", "A")) + "\n" + Row("solo", ("user", "Q2"), ("assistant", "A2")),
    ["no-assistant-last"] = Row("a", ("user", "Q"), ("assistant", "A")) + "\n" + Row("b", ("assistant", "A"), ("user", "Q")),
    ["no-user"] = Row("a", ("user", "Q"), ("assistant", "A")) + "\n" + Row("b", ("system", "S"), ("assistant", "A")),
    ["bad-role"] = Row("a", ("user", "Q"), ("assistant", "A")) + "\n" + Row("b", ("tool", "T"), ("user", "Q"), ("assistant", "A")),
    ["blank-content"] = Row("a", ("user", "Q"), ("assistant", "A")) + "\n" + Row("b", ("user", " "), ("assistant", "A")),
    ["not-json"] = "Messages: hello\n" + Row("b", ("user", "Q"), ("assistant", "A")),
    ["null-rows"] = "null\nnull",
    ["null-messages"] = "{\"entity\":\"a\",\"messages\":[null,null]}\n{\"entity\":\"b\",\"messages\":[null,null]}",
    ["bad-weight"] = Row("a", ("user", "Q"), ("assistant", "A")) + "\n" + """{"entity":"b","messages":[{"role":"user","content":"Q"},{"role":"assistant","content":"A","weight":2}]}""",
    ["fractional-weight"] = Row("a", ("user", "Q"), ("assistant", "A")) + "\n" + """{"entity":"b","messages":[{"role":"user","content":"Q"},{"role":"assistant","content":"A","weight":1.0}]}""",
    ["boolean-weight"] = Row("a", ("user", "Q"), ("assistant", "A")) + "\n" + """{"entity":"b","messages":[{"role":"user","content":"Q"},{"role":"assistant","content":"A","weight":true}]}""",
    ["weight-on-user"] = Row("a", ("user", "Q"), ("assistant", "A")) + "\n" + """{"entity":"b","messages":[{"role":"user","content":"Q","weight":1},{"role":"assistant","content":"A"}]}""",
    ["nothing-to-learn"] = Row("a", ("user", "Q"), ("assistant", "A")) + "\n" + """{"entity":"b","messages":[{"role":"user","content":"Q"},{"role":"assistant","content":"A","weight":0}]}""",
    ["bad-origin"] = Row("a", ("user", "Q"), ("assistant", "A")) + "\n" + """{"entity":"b","messages":[{"role":"user","content":"Q"},{"role":"assistant","content":"A"}],"origin":"scraped"}""",
    ["empty-entity"] = Row("a", ("user", "Q"), ("assistant", "A")) + "\n" + Row("", ("user", "Q"), ("assistant", "A")),
};

Directory.CreateDirectory(output);
int index = 0;
foreach (var (name, bytes) in cases)
{
    var folder = Path.Combine(output, name);
    if (Directory.Exists(folder)) Directory.Delete(folder, true);
    Directory.CreateDirectory(folder);
    var input = Path.Combine(folder, "input.jsonl");
    File.WriteAllBytes(input, bytes);
    var imported = GymDatasets.Import(input);
    // A fixed identity and import time keep dataset.json reproducible; everything else is exactly what Windows saves.
    var data = imported with
    {
        Id = Guid.Parse($"00000000-0000-4000-8000-{++index:000000000000}"),
        Imported = new DateTimeOffset(2026, 12, 1, 9, 30, 0, 123, TimeSpan.Zero).AddTicks(4567),
    };
    GymFiles.Atomic(Path.Combine(folder, "dataset.json"), data);
    var held = GymDatasets.HeldOut(data);
    string train = GymDatasets.BundleLines(data, held, false), evaluation = GymDatasets.BundleLines(data, held, true);
    File.WriteAllText(Path.Combine(folder, "train.jsonl"), train, utf8);
    File.WriteAllText(Path.Combine(folder, "evaluation.jsonl"), evaluation, utf8);
    GymFiles.Atomic(Path.Combine(folder, "expected.json"), new
    {
        name = data.Name,
        sourceHash = data.SourceHash,
        contentHash = data.ContentHash,
        examples = data.Examples.Length,
        entities = data.Examples.Select(x => x.entity).Distinct(StringComparer.Ordinal).Count(),
        heldOut = held.Order(StringComparer.Ordinal).ToArray(),
        trainSha256 = GymFiles.Hash(train),
        evaluationSha256 = GymFiles.Hash(evaluation),
        manifestExamples = data.Examples.Select(x => new { EntityHash = GymFiles.Hash(x.entity), Split = held.Contains(x.entity) ? "evaluation" : "train" }),
    });
    Console.WriteLine($"fixture {name}: {data.Examples.Length} examples, {held.Count} held-out entities");
}
// Managed connection ids: ModelServing derives a stable Guid from the task and upper-cased model path.
var ids = new[] { ("/models/qwen2.5-0.5b", (string?)null), ("/home/user/models/tiny.gguf", null), ("/models/base", "/runs/0000/adapter") }
    .Select(x =>
    {
        string text = "Chat\n" + x.Item1.ToUpperInvariant() + (x.Item2 is null ? "" : "\n" + x.Item2.ToUpperInvariant());
        return new { Task = "Chat", Model = x.Item1, Adapter = x.Item2, Id = new Guid(System.Security.Cryptography.SHA256.HashData(utf8.GetBytes(text))[..16]).ToString() };
    });
GymFiles.Atomic(Path.Combine(output, "..", "managed-ids.json"), ids);
// Golden cases for adding a dataset from your own files sit beside the dataset cases.
SourceFixtures.Write(Path.GetFullPath(Path.Combine(output, "..", "sources")));
var rejected = Path.Combine(output, "invalid");
if (Directory.Exists(rejected)) Directory.Delete(rejected, true);
Directory.CreateDirectory(rejected);
foreach (var (name, text) in invalid)
{
    var path = Path.Combine(rejected, name + ".jsonl");
    File.WriteAllText(path, text, utf8);
    try { GymDatasets.Import(path); throw new Exception("Windows accepted invalid fixture " + name); }
    catch (InvalidDataException) { Console.WriteLine("invalid " + name + ": rejected"); }
}
