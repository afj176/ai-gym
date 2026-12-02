using System.Text;
using System.Text.Json;
using AiGym;

/// <summary>
/// Golden cases for "Adding a dataset from your own files": input files and, for each, what Windows reads, detects,
/// converts and checks. macOS and Linux must reproduce every value in expected.json from the same inputs.
/// </summary>
static class SourceFixtures
{
    public static void Write(string root)
    {
        var utf8 = new UTF8Encoding(false);
        if (Directory.Exists(root)) Directory.Delete(root, true);
        Directory.CreateDirectory(root);

        // name -> (input file name, bytes, mapping changes applied after detection, check options)
        var cases = new List<(string Name, string File, byte[] Bytes, Func<SourceMapping, SourceMapping>? Edit, CheckOptions Options)>();
        void Text(string name, string file, string text, Func<SourceMapping, SourceMapping>? edit = null, CheckOptions? options = null) => cases.Add((name, file, utf8.GetBytes(text), edit, options ?? new()));

        Text("turns-csv", "tickets.csv", string.Join("\r\n",
            "ticket_id,sent_at,speaker,text,product,csat",
            "T-1,2025-07-01 09:14:02,customer,\"Hi, my router keeps dropping\",Home Fiber,",
            "T-1,2025-07-01 09:16:40,agent,\"Sorry! Which lights are on?\r\nPlease check \"\"WAN\"\".\",Home Fiber,",
            "T-1,2025-07-01 09:19:05,customer,Power and WAN,Home Fiber,",
            "T-1,2025-07-01 09:19:30,customer,The internet light blinks orange,Home Fiber,",
            "T-1,2025-07-01 09:21:31,agent,The line lost sync,Home Fiber,5",
            "T-2,2025-07-01 09:25:48,agent,I refunded the duplicate,Billing,1",
            "T-2,2025-07-01 09:22:10,customer,I was charged twice. Mail pat@example.com or call +1 (555) 010-9999,Billing,",
            "T-2,2025-07-01 09:30:00,customer,thanks,Billing,",
            "T-3,2025-07-02 10:00:00,customer,Anyone there?,Billing,",
            "T-4,2025-07-02 11:00:00,customer,How do I reset the mesh?,Mesh,",
            "T-4,2025-07-02 11:01:00,agent,Hold the button for ten seconds,Mesh,4",
            "T-5,2025-07-03 08:00:00,customer,Is fibre in my street? Reach sam.lee@example.org or 020 7946 0958,Home Fiber,",
            "T-5,2025-07-03 08:02:00,agent,Yes it is,Home Fiber,3") + "\r\n",
            m => m with { ContextOnly = new("csat", "<=", "2"), SystemPrompt = "Be kind." }, new(MaskPersonal: true));
        Text("pairs-jsonl", "faq.jsonl", "{\"question\":\"What is the return window?\",\"answer\":\"30 days.\",\"topic\":\"returns\"}\nnot json\n\n{\"question\":\"Do you ship abroad?\",\"answer\":\"Yes, to 40 countries.\",\"topic\":\"shipping\"}\n[1,2]\n{\"question\":\"  \",\"answer\":\"Blank question\",\"topic\":\"returns\"}\n{\"question\":\"Can I return sale items?\",\"answer\":\"Yes, within 14 days.\",\"topic\":\"returns\"}\n{\"question\":\"do you ship abroad\",\"answer\":\"Yes, to 40 countries.\",\"topic\":\"shipping\"}\n");
        Text("sharegpt-json", "share.json", "{\"data\":[{\"id\":\"a\",\"conversations\":[{\"from\":\"system\",\"value\":\"Brief.\"},{\"from\":\"human\",\"value\":\"Hi\"},{\"from\":\"gpt\",\"value\":\"Hello\"}]},{\"id\":\"b\",\"conversations\":[{\"from\":\"human\",\"value\":\"Bye\"},{\"from\":\"gpt\",\"value\":\"Goodbye\"},{\"from\":\"tool\",\"value\":\"x\"}]},{\"id\":\"c\",\"conversations\":[{\"from\":\"human\",\"value\":\"Caf\\u00e9 \\ud83d\\ude42?\"},{\"from\":\"gpt\",\"value\":\"Oui <b>&</b>\"}]}]}");
        Text("alpaca-jsonl", "alpaca.jsonl", "{\"instruction\":\"Translate to French\",\"input\":\"cheese\",\"output\":\"fromage\",\"category\":\"translate\"}\n{\"instruction\":\"Name a colour\",\"input\":\"\",\"output\":\"Blue\",\"category\":\"open\"}\n{\"instruction\":\"Translate to French\",\"input\":\"bread\",\"output\":\"pain\",\"category\":\"translate\"}\n{\"instruction\":\"Name a fruit\",\"input\":\"\",\"output\":\"Pear\",\"category\":\"open\"}\n");
        Text("messages-jsonl", "messages.jsonl", "{\"messages\":[{\"role\":\"user\",\"content\":\"Q\"},{\"role\":\"assistant\",\"content\":\"Rude\",\"weight\":0},{\"role\":\"user\",\"content\":\"Q2\"},{\"role\":\"assistant\",\"content\":\"Kind\"}],\"lang\":\"en\"}\n{\"messages\":[{\"role\":\"user\",\"content\":\"Bonjour\"},{\"role\":\"assistant\",\"content\":\"Salut\"}],\"lang\":\"fr\"}\n{\"messages\":[{\"role\":\"user\",\"content\":\"Hello\"},{\"role\":\"assistant\",\"content\":\"Hi\"}],\"lang\":\"en\"}\n");
        Text("threads-csv", "tweets.csv", string.Join("\n",
            "tweet_id,author_id,inbound,text,in_response_to_tweet_id",
            "1,cust1,True,My phone will not charge,",
            "2,AcmeCare,False,Sorry! Which model is it?,1",
            "3,cust1,True,The X200,2",
            "4,AcmeCare,False,Try a different cable first,3",
            "5,cust1,True,thanks,4",
            "6,cust2,True,Where is my order?,",
            "7,AcmeCare,False,It ships tomorrow,6",
            "8,AcmeCare,False,Here is the tracking link,6",
            "9,cust3,True,Nobody answers,") + "\n");
        Text("named-columns", "briefed.jsonl", "{\"conversation_id\":\"a1\",\"instruction\":\"You are an agent at Acme.\",\"client_question\":\"Where is my card?\",\"agent_answer\":\"It ships today.\",\"refined_agent_answer\":\"It ships today!\"}\n{\"conversation_id\":\"a2\",\"instruction\":\"You are an agent at Beta.\",\"client_question\":\"Can I close my account?\",\"agent_answer\":\"Yes, from Settings.\",\"refined_agent_answer\":\"Yes.\"}\n");
        cases.Add(("latin-semicolon", "latin.csv", Encoding.Latin1.GetBytes("prompt;response;lang\ncafé?;oui;fr\nnaïve?;yes;en\n"), null, new()));
        cases.Add(("utf16-tsv", "wide.tsv", [0xFF, 0xFE, .. Encoding.Unicode.GetBytes("prompt\tresponse\tgroup\nA\tB\tx\nC\tD\ty\n")], null, new()));
        // Many rows across ten entities, sampled to 50 with a seed, with one held-out conversation that repeats a training one.
        var many = new StringBuilder();
        for (int i = 0; i < 300; i++) many.Append(JsonSerializer.Serialize(new { prompt = "Question " + i, response = "Answer " + i, group = "g" + i % 10 })).Append('\n');
        many.Append(JsonSerializer.Serialize(new { prompt = "Is it  LEAKED?", response = "Yes, it is.", group = "g1" })).Append('\n');
        many.Append(JsonSerializer.Serialize(new { prompt = "is it leaked", response = "yes it is", group = "g9" })).Append('\n');
        many.Append(JsonSerializer.Serialize(new { prompt = "Question 5", response = "Answer 5", group = "g3" })).Append('\n');
        Text("sample-seed", "many.jsonl", many.ToString(), null, new(Keep: 50, Seed: "7"));
        Text("leak-all", "many-all.jsonl", many.ToString(), null, new(Keep: 1000));
        // A conversation of 150 turns is cut into parts of at most 64 messages.
        var lengthy = new StringBuilder("chat,who,text\n");
        for (int i = 0; i < 150; i++) lengthy.Append($"c1,{(i % 2 == 0 ? "user" : "assistant")},turn {i}\n");
        lengthy.Append("c2,user,short\nc2,assistant,reply\n");
        Text("long-split", "long.csv", lengthy.ToString(), m => m with { Shape = SourceShapes.TurnPerRow, ConversationColumn = "chat", SpeakerColumn = "who", TextColumn = "text", SystemPrompt = "S", Roles = new() { ["user"] = "user", ["assistant"] = "assistant" } });
        // Parquet written by pyarrow (shared/tools/make_parquet_inputs.py): every client must read these as Windows does,
        // which is as pyarrow does (each input's .pyarrow.jsonl). Inputs that are there for their types get a mapping.
        string parquetInputs = Path.GetFullPath(Path.Combine(root, "..", "..", "tools", "FixtureGen", "parquet"));
        foreach (var input in Directory.GetFiles(parquetInputs, "*.parquet").Order(StringComparer.Ordinal))
        {
            string stem = Path.GetFileNameWithoutExtension(input);
            Func<SourceMapping, SourceMapping>? edit = stem.StartsWith("nested-") ? m => m with { Shape = SourceShapes.Messages, MessagesColumn = "messages" }
                : stem.StartsWith("scalars-") ? m => m with { Shape = SourceShapes.PromptResponse, UserColumn = "text", AssistantColumn = "large_text" } : null;
            cases.Add(("parquet-" + stem, Path.GetFileName(input), File.ReadAllBytes(input), edit, new()));
        }

        // A held-out file of the user's own: its conversations are the whole held-out side. One shares an entity with
        // training, one repeats a training conversation exactly and one in other words; training is sampled to 6.
        var train = new StringBuilder();
        for (int i = 0; i < 12; i++) train.Append(JsonSerializer.Serialize(new { prompt = "Train question " + i, response = "Train answer " + i, topic = "t" + i % 4 })).Append('\n');
        train.Append(JsonSerializer.Serialize(new { prompt = "Shared topic", response = "Leaves training", topic = "exam-a" })).Append('\n');
        const string exam = "{\"prompt\":\"Exam 1\",\"response\":\"Answer 1\",\"topic\":\"exam-a\"}\n{\"prompt\":\"Exam 2\",\"response\":\"Answer 2\",\"topic\":\"exam-b\"}\n"
            + "{\"prompt\":\"Train question 3\",\"response\":\"Train answer 3\",\"topic\":\"exam-c\"}\n{\"prompt\":\"train QUESTION 0\",\"response\":\"train answer 0!\",\"topic\":\"exam-d\"}\n";
        var heldOutCase = ("held-out-file", "train.jsonl", utf8.GetBytes(train.ToString()), "exam.jsonl", utf8.GetBytes(exam));

        var index = new List<object>();
        foreach (var (name, file, bytes, edit, options) in cases.Append(("held-out-file", "train.jsonl", heldOutCase.Item3, m => m with { EntityColumn = "topic" }, new CheckOptions(Keep: 6))))
        {
            string folder = Path.Combine(root, name);
            Directory.CreateDirectory(folder);
            string input = Path.Combine(folder, file);
            File.WriteAllBytes(input, bytes);
            var table = DatasetSources.Read(input);
            var columns = DatasetSources.Profile(table);
            var (detected, why, confident) = DatasetSources.Detect(table, columns);
            var map = edit is null ? detected : edit(detected);
            var conversion = DatasetSources.Convert(table, map);
            SourceTable? heldTable = null; SourceConversion? heldConversion = null;
            if (name == heldOutCase.Item1)
            {
                string heldInput = Path.Combine(folder, heldOutCase.Item4);
                File.WriteAllBytes(heldInput, heldOutCase.Item5);
                heldTable = DatasetSources.Read(heldInput);
                heldConversion = DatasetSources.Convert(heldTable, DatasetSources.Detect(heldTable, DatasetSources.Profile(heldTable)).Mapping with { EntityColumn = "topic" });
            }
            var report = DatasetSources.Check(conversion.Examples, heldConversion?.Examples, options);
            var expected = new
            {
                file,
                format = table.Format,
                encoding = table.Encoding,
                delimiter = table.Delimiter,
                sha256 = table.Sha256,
                columns = table.Columns,
                rows = table.Rows.Count,
                cells = table.Rows.Take(3).Select(r => r.Select(DatasetSources.Text).ToArray()).ToArray(),
                issueCount = table.IssueCount,
                issues = table.Issues,
                profile = columns,
                detected = new { mapping = detected, why, confident },
                mapping = map,
                options,
                conversion = new { conversations = conversion.Conversations, examples = conversion.Examples.Count, conversion.Removed, contentHash = GymFiles.Hash(JsonSerializer.Serialize(conversion.Examples)) },
                check = new
                {
                    report.Converted, report.Duplicates, report.Passed, report.Leaks, report.Emails, report.Phones, report.Entities, report.HeldOutEntities, report.Training, report.HeldOut, report.Bytes, report.LongestCharacters,
                    examples = report.Examples.Length,
                    contentHash = GymFiles.Hash(JsonSerializer.Serialize(report.Examples)),
                    blocker = DatasetSources.Blocker(report),
                    report.OwnHeldOut, report.SameEntity, report.SizeLeftOut,
                },
                heldOutFile = heldTable is null ? null : new { file = heldTable.File, sha256 = heldTable.Sha256, examples = heldConversion!.Examples.Count, contentHash = GymFiles.Hash(JsonSerializer.Serialize(heldConversion.Examples)) },
            };
            GymFiles.Atomic(Path.Combine(folder, "expected.json"), expected);
            File.WriteAllText(Path.Combine(folder, "examples.jsonl"), string.Concat(report.Examples.Select(x => JsonSerializer.Serialize(x) + "\n")), utf8);
            index.Add(new { name, file });
            Console.WriteLine($"source {name}: {table.Format} {table.Rows.Count} rows, {map.Shape}, {conversion.Examples.Count} converted, {report.Examples.Length} kept");
        }
    }
}
