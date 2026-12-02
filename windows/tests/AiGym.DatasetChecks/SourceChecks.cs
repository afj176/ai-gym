using System.Text;
using System.Text.Json;
using AiGym;

/// <summary>Checks for bringing your own files: reading, shape detection, conversion, the check step and saving.</summary>
static class SourceChecks
{
    public static void Run(string root, Action<bool, string> check)
    {
        string Write(string name, string text, Encoding? encoding = null) { var path = Path.Combine(root, name); File.WriteAllText(path, text, encoding ?? new UTF8Encoding(false)); return path; }
        (SourceTable Table, SourceMapping Map, string Why, bool Sure) Open(string path) { var table = DatasetSources.Read(path); var (map, why, sure) = DatasetSources.Detect(table, DatasetSources.Profile(table)); return (table, map, why, sure); }
        void Reject(Action action, string name) { try { action(); } catch (Exception e) when (e is InvalidDataException or IOException) { check(true, name); return; } throw new Exception("Expected rejection: " + name); }

        // One row per turn, in a CSV with quoted commas, doubled quotes, a line break inside a field and CRLF endings.
        var tickets = Open(Write("tickets.csv", string.Join("\r\n",
            "ticket_id,sent_at,speaker,text,product,csat",
            "T-1,2025-07-01 09:14:02,customer,\"Hi, my router keeps dropping\",Home Fiber,",
            "T-1,2025-07-01 09:16:40,agent,\"Sorry! Which lights are on?\r\nPlease check \"\"WAN\"\".\",Home Fiber,",
            "T-1,2025-07-01 09:19:05,customer,Power and WAN,Home Fiber,",
            "T-1,2025-07-01 09:19:30,customer,The internet light blinks orange,Home Fiber,",
            "T-1,2025-07-01 09:21:31,agent,The line lost sync,Home Fiber,5",
            "T-2,2025-07-01 09:25:48,agent,I refunded the duplicate,Billing,1",
            "T-2,2025-07-01 09:22:10,customer,I was charged twice,Billing,",
            "T-2,2025-07-01 09:30:00,customer,thanks,Billing,",
            "T-3,2025-07-02 10:00:00,customer,Anyone there?,Billing,",
            "T-4,2025-07-02 11:00:00,customer,How do I reset the mesh?,Mesh,",
            "T-4,2025-07-02 11:01:00,agent,Hold the button for ten seconds,Mesh,4") + "\r\n"));
        check(tickets.Table.Format == "CSV" && tickets.Table.Delimiter == "Comma" && tickets.Table.Rows.Count == 11 && tickets.Table.Columns.Length == 6, "CSV: quoted fields, embedded line breaks and CRLF are read as 11 rows of 6 columns");
        check(DatasetSources.Text(tickets.Table.Rows[1][3]) == "Sorry! Which lights are on?\r\nPlease check \"WAN\".", "CSV: doubled quotes and line breaks inside a field are kept");
        check(tickets.Sure && tickets.Map.Shape == SourceShapes.TurnPerRow && tickets.Map.ConversationColumn == "ticket_id" && tickets.Map.SpeakerColumn == "speaker" && tickets.Map.TextColumn == "text" && tickets.Map.OrderColumn == "sent_at", "one row per turn is detected with its ID, order, speaker and text columns");
        check(tickets.Map.Roles["customer"] == "user" && tickets.Map.Roles["agent"] == "assistant" && tickets.Map.EntityColumn == "product", "speakers map to roles and a repeating column is suggested as the entity");
        var turns = DatasetSources.Convert(tickets.Table, tickets.Map);
        check(turns.Conversations == 4 && turns.Examples.Count == 3 && turns.Removed["No assistant reply"] == 1, "tickets become conversations; one with no agent reply is removed with its reason");
        var first = turns.Examples[0];
        check(first.entity == "Home Fiber" && first.messages.Select(m => m.role).SequenceEqual(["user", "assistant", "user", "assistant"]) && first.messages[2].content == "Power and WAN\nThe internet light blinks orange", "back-to-back turns from one speaker are joined");
        check(turns.Examples[1].messages.Select(m => m.content).SequenceEqual(["I was charged twice", "I refunded the duplicate"]), "turns are ordered by time and customer turns after the last reply are dropped");
        var marked = DatasetSources.Convert(tickets.Table, tickets.Map with { ContextOnly = new("csat", "<=", "2"), SystemPrompt = "Be kind." });
        check(marked.Examples.Count == 2 && marked.Removed["No reply to learn from"] == 1 && marked.Examples[0].messages[0] == new GymMessage("system", "Be kind."), "a context-only rule sets weight 0, a system prompt is added, and a conversation with nothing left to learn is removed");
        check(DatasetSources.Convert(tickets.Table, tickets.Map with { Exclude = new("product", "=", "billing") }).Examples.Select(x => x.entity).SequenceEqual(["Home Fiber", "Mesh"]), "an exclude rule leaves whole conversations out");
        check(DatasetSources.Convert(tickets.Table, tickets.Map with { EntityColumn = null }).Examples.Select(x => x.entity).SequenceEqual(["T-1", "T-2", "T-4"]), "without an entity column each conversation is its own entity");

        // Prompt and response pairs in JSONL with bad lines.
        var faq = Open(Write("faq.jsonl", "{\"question\":\"What is the return window?\",\"answer\":\"30 days.\",\"topic\":\"returns\"}\nnot json\n\n{\"question\":\"Do you ship abroad?\",\"answer\":\"Yes, to 40 countries.\",\"topic\":\"shipping\"}\n[1,2]\n{\"question\":\"  \",\"answer\":\"Blank question\",\"topic\":\"returns\"}\n"));
        check(faq.Table.Rows.Count == 3 && faq.Table.IssueCount == 2 && faq.Table.Issues.Select(i => i.Line).SequenceEqual([2, 5]), "JSONL: bad lines are reported with their line numbers and the rest is read");
        check(faq.Map.Shape == SourceShapes.PromptResponse && faq.Map.UserColumn == "question" && faq.Map.AssistantColumn == "answer" && faq.Map.EntityColumn == "topic", "prompt and response columns are detected");
        var pairs = DatasetSources.Convert(faq.Table, faq.Map);
        check(pairs.Examples.Count == 2 && pairs.Removed["A message is blank"] == 1, "a blank prompt is removed with its reason");

        // Column names that only contain a prompt or reply word, as many public datasets use.
        var named = Open(Write("named.jsonl", "{\"conversation_id\":\"a1\",\"client_question\":\"Where is my card?\",\"agent_answer\":\"It ships today.\",\"refined_agent_answer\":\"It ships today!\"}\n{\"conversation_id\":\"a2\",\"client_question\":\"Can I close my account?\",\"agent_answer\":\"Yes, from Settings.\",\"refined_agent_answer\":\"Yes.\"}\n"));
        check(named.Sure && named.Map.Shape == SourceShapes.PromptResponse && named.Map.UserColumn == "client_question" && named.Map.AssistantColumn == "agent_answer" && named.Map.SystemColumn == null, "prompt and reply columns are found by words in their names, preferring the plain column over a refined copy");

        var briefed = Open(Write("briefed.jsonl", "{\"instruction\":\"You are an agent at Acme.\",\"client_question\":\"Where is my card?\",\"agent_answer\":\"It ships today.\"}\n{\"instruction\":\"You are an agent at Beta.\",\"client_question\":\"Can I close my account?\",\"agent_answer\":\"Yes.\"}\n"));
        var briefedRows = DatasetSources.Convert(briefed.Table, briefed.Map).Examples;
        check(briefed.Map.UserColumn == "client_question" && briefed.Map.SystemColumn == "instruction" && briefedRows[0].messages.Select(m => m.role).SequenceEqual(["system", "user", "assistant"]) && briefedRows[0].messages[1].content == "Where is my card?", "an instruction column beside a question column becomes the system prompt, not the user message");

        // The common public shapes.
        var share = Open(Write("share.json", "{\"data\":[{\"id\":\"a\",\"conversations\":[{\"from\":\"system\",\"value\":\"Brief.\"},{\"from\":\"human\",\"value\":\"Hi\"},{\"from\":\"gpt\",\"value\":\"Hello\"}]},{\"id\":\"b\",\"conversations\":[{\"from\":\"human\",\"value\":\"Bye\"},{\"from\":\"gpt\",\"value\":\"Goodbye\"},{\"from\":\"tool\",\"value\":\"x\"}]}]}"));
        check(share.Table.Format == "JSON" && share.Map.Shape == SourceShapes.ShareGpt && share.Map.Roles["human"] == "user" && share.Map.Roles["gpt"] == "assistant" && share.Map.Roles["tool"] == "skip", "ShareGPT lists inside a wrapping object are detected, with unknown speakers set to skip");
        var shared = DatasetSources.Convert(share.Table, share.Map);
        check(shared.Examples.Count == 2 && shared.Examples[0].messages[0].role == "system" && shared.Examples[1].messages.Length == 2 && shared.Examples[1].entity == "share.json · row 2", "ShareGPT turns convert, skipped speakers are left out and rows get their own entity");
        var alpaca = Open(Write("alpaca.jsonl", "{\"instruction\":\"Translate to French\",\"input\":\"cheese\",\"output\":\"fromage\"}\n{\"instruction\":\"Name a colour\",\"input\":\"\",\"output\":\"Blue\"}\n"));
        var instructions = DatasetSources.Convert(alpaca.Table, alpaca.Map);
        check(alpaca.Map.Shape == SourceShapes.Alpaca && instructions.Examples[0].messages[0].content == "Translate to French\n\ncheese" && instructions.Examples[1].messages[0].content == "Name a colour", "Alpaca rows join the instruction and its input");
        var native = Open(Write("native.jsonl", "{\"entity\":\"a\",\"messages\":[{\"role\":\"user\",\"content\":\"Q\"},{\"role\":\"assistant\",\"content\":\"Rude\",\"weight\":0},{\"role\":\"user\",\"content\":\"Q2\"},{\"role\":\"assistant\",\"content\":\"Kind\"}]}\n{\"entity\":\"b\",\"messages\":[{\"role\":\"user\",\"content\":\"Q\"},{\"role\":\"assistant\",\"content\":\"A\"}]}\n"));
        var kept = DatasetSources.Convert(native.Table, native.Map);
        check(native.Map.Shape == SourceShapes.AiGym && kept.Examples[0].entity == "a" && kept.Examples[0].messages[1].weight == 0 && kept.Examples[0].messages[3].weight is null, "AI Gym rows keep their entity and weights");

        // Other encodings and delimiters.
        var latin = DatasetSources.Read(Write("latin.csv", "prompt;response\ncafé?;oui\n", Encoding.Latin1));
        check(latin.Encoding == "Latin-1" && latin.Delimiter == "Semicolon" && DatasetSources.Text(latin.Rows[0][0]) == "café?", "a Latin-1 file with semicolons is read without mangling its text");
        check(DatasetSources.Read(Write("wide.tsv", "prompt\tresponse\nA\tB\n", Encoding.Unicode)) is { Encoding: "UTF-16", Format: "TSV", Rows.Count: 1 }, "a UTF-16 TSV is read");
        check(DatasetSources.ReadDelimited(Path.Combine(root, "latin.csv"), ';', false) is { Rows.Count: 2 } bare && bare.Columns.SequenceEqual(["column1", "column2"]), "a file without a header row gets numbered columns");
        Reject(() => DatasetSources.Read(Write("broken.parquet", "PAR1 not really")), "a broken Parquet file is refused with a clear message");
        // Parquet with a nested list of structs, the way Hugging Face stores chat datasets (written by pyarrow).
        string parquetPath = Path.Combine(root, "chat.parquet");
        File.Copy(Path.Combine(ParquetChecks.Inputs(), "chat-snappy.parquet"), parquetPath);
        var parquet = Open(parquetPath);
        var chats = DatasetSources.Convert(parquet.Table, parquet.Map);
        check(parquet.Table.Format == "Parquet" && parquet.Table.Rows.Count == 6 && parquet.Map.Shape == SourceShapes.Messages && chats.Examples.Count == 6 && chats.Examples[5].messages[1].content == "Answer 5", "Parquet with a nested messages list is read, detected and converted");
        Reject(() => DatasetSources.Read(Write("empty.csv", "a,b\n")), "a file with no rows is refused");

        // A conversation longer than 64 messages is cut after assistant replies, repeating the system message.
        var longRows = new StringBuilder("chat,who,text\n");
        for (int i = 0; i < 150; i++) longRows.Append($"c1,{(i % 2 == 0 ? "user" : "assistant")},turn {i}\n");
        var longChat = Open(Write("long.csv", longRows.ToString()));
        var parts = DatasetSources.Convert(longChat.Table, longChat.Map with { ConversationColumn = "chat", SpeakerColumn = "who", TextColumn = "text", Shape = SourceShapes.TurnPerRow, SystemPrompt = "S", Roles = new() { ["user"] = "user", ["assistant"] = "assistant" } });
        check(parts.Examples.Count == 3 && parts.Examples.All(x => x.messages.Length <= 64 && x.messages[0].role == "system" && x.messages[^1].role == "assistant") && parts.Examples.Sum(x => x.messages.Length - 1) == 150, "a 150-turn conversation becomes three parts of at most 64 messages, losing nothing");
        check(DatasetSources.Convert(longChat.Table, longChat.Map with { ConversationColumn = "chat", SpeakerColumn = "who", TextColumn = "text", Shape = SourceShapes.TurnPerRow, SplitLong = false, Roles = new() { ["user"] = "user", ["assistant"] = "assistant" } }).Removed["More than 64 messages"] == 1, "with splitting off, an over-long conversation is removed with its reason");

        // Threads: replies point at the message they answer, as in support exports from social media.
        var tweets = Open(Write("tweets.csv", string.Join("\n",
            "tweet_id,author_id,inbound,text,in_response_to_tweet_id",
            "1,cust1,True,My phone will not charge,",
            "2,AcmeCare,False,Sorry! Which model is it?,1",
            "3,cust1,True,The X200,2",
            "4,AcmeCare,False,Try a different cable first,3",
            "5,cust1,True,thanks,4",
            "6,cust2,True,Where is my order?,",
            "7,AcmeCare,False,It ships tomorrow,6",
            "8,AcmeCare,False,Here is the tracking link,6",
            "9,cust3,True,Nobody answers,") + "\n"));
        check(tweets.Sure && tweets.Map.Shape == SourceShapes.Threads && tweets.Map.IdColumn == "tweet_id" && tweets.Map.ParentColumn == "in_response_to_tweet_id" && tweets.Map.SpeakerColumn == "inbound" && tweets.Map.Roles["True"] == "user" && tweets.Map.Roles["False"] == "assistant", "threads by parent ID are detected, with inbound meaning the customer");
        var threads = DatasetSources.Convert(tweets.Table, tweets.Map);
        check(threads.Examples.Count == 3 && threads.Removed["No assistant reply"] == 1 && threads.Examples[0].messages.Select(m => m.content).SequenceEqual(["My phone will not charge", "Sorry! Which model is it?", "The X200", "Try a different cable first"]) && threads.Examples[0].entity == "cust1", "each thread is followed from its first message to its last reply");
        check(threads.Examples[1].messages[1].content == "It ships tomorrow" && threads.Examples[2].messages[1].content == "Here is the tracking link", "a message with two replies gives one conversation per reply");

        // A text file over 96 MiB is read from its start, up to the row limit.
        string bigPath = Path.Combine(root, "big.csv");
        using (var big = new StreamWriter(bigPath, false, new UTF8Encoding(false)))
        {
            big.Write("prompt,response,topic\n");
            string filler = new('x', 400);
            for (int i = 0; i < 260000; i++) big.Write($"Question {i} {filler},\"Answer, {i}\",topic-{i % 7}\n");
        }
        DatasetSources.TextLimit = 96 * 1024 * 1024;
        var bigTable = DatasetSources.Read(bigPath);
        check(new FileInfo(bigPath).Length > DatasetSources.TextLimit && bigTable.Truncated && bigTable.Rows.Count is > 100000 and <= DatasetSources.MaxRows && DatasetSources.Text(bigTable.Rows[^1][1]).StartsWith("Answer, ") && bigTable.Sha256.Length == 64, "a 110 MiB CSV is read from its start, marked as cut short, and ends on a whole row");
        DatasetSources.TextLimit = DatasetSources.MaxTextBytes;
        DatasetSources.RowLimit = 5;
        check(DatasetSources.Read(bigPath) is { Truncated: true, Rows.Count: 5 }, "a file over the row limit is cut there and says so");
        DatasetSources.RowLimit = DatasetSources.MaxRows;
        check(DatasetSources.Read(bigPath) is { Truncated: false, Rows.Count: 260000 }, "a 110 MiB CSV of 260,000 rows is read whole");

        // Too little memory is refused with a reason, before the work and during it.
        string Refused(Action work) { try { work(); return ""; } catch (InvalidDataException error) { return error.Message; } }
        Capacity.Free = () => 1L << 30;
        check(Refused(() => DatasetSources.Read(bigPath)) is var early && early.StartsWith("big.csv needs about ") && early.Contains("512 MB is available"), "a file that would not fit in memory is refused before it is read");
        int asked = 0;
        Capacity.Free = () => ++asked < 3 ? 64L << 30 : 0;
        check(Refused(() => DatasetSources.Read(bigPath)).StartsWith("Reading big.csv was stopped because"), "reading stops with a reason when memory runs low");
        Capacity.Free = Capacity.ReadFree;
        try { Capacity.RequireDisk(root, long.MaxValue); check(false, "a full disk is refused"); } catch (IOException error) { check(error.Message.EndsWith("Nothing was saved."), "a full disk is refused before saving"); }
        using (var stopped = new CancellationTokenSource())
        {
            stopped.Cancel();
            try { DatasetSources.ReadDelimited(bigPath, ',', false, stopped.Token); check(false, "reading can be cancelled"); } catch (OperationCanceledException) { check(true, "reading can be cancelled"); }
        }
        File.Delete(bigPath);
        // Encodings are streamed: UTF-16 and UTF-8 marks, characters across buffer edges, and an old-Mac line ending.
        foreach (var (encoding, label) in new (Encoding, string)[] { (new UnicodeEncoding(false, true), "UTF-16"), (new UnicodeEncoding(true, true), "UTF-16"), (new UTF8Encoding(true), "UTF-8"), (new UTF8Encoding(false), "UTF-8") })
        {
            string wide = Path.Combine(root, "wide.csv"), text = new string('é', 70000) + "😀 \"x\"";
            File.WriteAllText(wide, "prompt,response\r\n\"" + text.Replace("\"", "\"\"") + "\",b\rc,d\n", encoding);
            var read = DatasetSources.Read(wide);
            check(read.Encoding == label && read.Rows.Count == 2 && read.Columns is ["prompt", "response"] && DatasetSources.Text(read.Rows[0][0]) == text && DatasetSources.Text(read.Rows[1][0]) == "c", "a streamed " + encoding.WebName + " file keeps every character");
        }

        // Check: duplicates, masking, sampling and leaks across the split.
        GymExample Row(string entity, string question, string answer) => new(entity, [new("user", question), new("assistant", answer)]);
        var many = Enumerable.Range(0, 300).Select(i => Row("entity-" + i % 10, "Question " + i, "Answer " + i)).ToList();
        many.Add(Row("entity-3", "Question 5", "Answer 5"));
        many.Add(Row("entity-1", "Mail me at pat@example.com or call +1 (555) 010-9999", "Order 12345 is on its way"));
        var all = DatasetSources.Check(many, new(Keep: 1000));
        check(all.Converted == 302 && all.Duplicates == 1 && all.Examples.Length == 301 && all.Emails == 1 && all.Phones == 1 && all.Entities == 10 && all.HeldOutEntities == 2 && all.Training + all.HeldOut == 301, "exact duplicates are removed across entities, and emails and phone numbers are counted");
        check(all.Examples.Any(x => x.messages[0].content.Contains("pat@example.com")) && DatasetSources.Check(many, new(Keep: 1000, MaskPersonal: true)).Examples.Any(x => x.messages[0].content == "Mail me at [EMAIL] or call [PHONE]" && x.messages[1].content == "Order 12345 is on its way"), "masking replaces emails and phone numbers and leaves short numbers alone");
        var sample = DatasetSources.Check(many, new(Keep: 50));
        check(sample.Examples.Length == 50 && sample.Examples.GroupBy(x => x.entity).All(g => g.Count() == 5), "a sample of 50 takes the same number from each of 10 entities");
        check(sample.Examples.SequenceEqual(DatasetSources.Check(Enumerable.Reverse(many).ToList(), new(Keep: 50)).Examples.Reverse()) && !sample.Examples.SequenceEqual(DatasetSources.Check(many, new(Keep: 50, Seed: "7")).Examples), "the sample depends on the seed and content, not on row order");
        check(sample.Examples.SequenceEqual(many.Where(sample.Examples.Contains)), "sampled conversations keep their original order");
        var heldEntity = GymDatasets.HeldOut(new(Guid.NewGuid(), "x", DateTimeOffset.UtcNow, "", [.. many])).First();
        var trainEntity = many.Select(x => x.entity).First(e => e != heldEntity && !GymDatasets.HeldOut(new(Guid.NewGuid(), "x", DateTimeOffset.UtcNow, "", [.. many])).Contains(e));
        var leaky = many.Append(Row(trainEntity, "Is it  LEAKED?", "Yes, it is.")).Append(Row(heldEntity, "is it leaked", "yes it is")).ToList();
        var guarded = DatasetSources.Check(leaky, new(Keep: 1000));
        check(guarded.Leaks == 1 && guarded.Examples.Any(x => x.messages[0].content == "Is it  LEAKED?") && !guarded.Examples.Any(x => x.messages[0].content == "is it leaked"), "a held-out conversation that repeats a training one, ignoring case and punctuation, is removed");

        // Saving produces an ordinary dataset plus a record of its sources.
        var report = DatasetSources.Check([.. turns.Examples, .. pairs.Examples], new());
        var saved = DatasetSources.Save(root, "support mix", [(tickets.Table, tickets.Map, turns), (faq.Table, faq.Map, pairs)], new(), report);
        var loaded = GymDatasets.Load(root).Datasets.Single(x => x.Id == saved.Id);
        using var source = JsonDocument.Parse(File.ReadAllText(Path.Combine(root, "datasets", saved.Id + ".source")));
        check(loaded.Examples.Length == 5 && loaded.Name == "support mix" && source.RootElement.GetProperty("Files").GetArrayLength() == 2 && source.RootElement.GetProperty("Files")[0].GetProperty("Sha256").GetString() == tickets.Table.Sha256 && source.RootElement.GetProperty("Files")[0].GetProperty("Mapping").GetProperty("Shape").GetString() == "TurnPerRow", "saving writes a loadable dataset and a source record with file hashes and mappings");
        check(DatasetSources.Blocker(DatasetSources.Check([Row("a", "Q", "A"), Row("a", "Q2", "A2")], new())) is { } why && why.Contains("entity"), "a result with one entity explains why it cannot be saved");
        Reject(() => DatasetSources.Save(root, "bad:name", [(faq.Table, faq.Map, pairs)], new(), report), "a name that cannot be a file name is refused");

        // A held-out file of the user's own replaces the 80/20 split.
        var trainSide = Enumerable.Range(0, 40).Select(i => Row("topic-" + i % 4, "Train question " + i, "Train answer " + i)).ToList();
        trainSide.Add(Row("exam-1", "Shared entity question", "Shared entity answer"));
        trainSide.Add(Row("topic-0", "Copied question", "Copied answer"));
        var testSide = new List<GymExample> { Row("exam-1", "Exam question 1", "Exam answer 1"), Row("exam-2", "Exam question 2", "Exam answer 2"),
            Row("exam-2", "copied QUESTION", "copied answer"), Row("exam-3", "Train question 3", "Train answer 3") };
        var own = DatasetSources.Check(trainSide, testSide, new(Keep: 1000));
        check(own.OwnHeldOut is ["exam-1", "exam-2"] && own.HeldOut == 2 && own.SameEntity == 1 && own.Duplicates == 1 && own.Leaks == 1 && own.Training == 41
              && own.Examples.Take(own.Training).All(x => !x.entity.StartsWith("exam")) && own.Examples.Skip(own.Training).All(x => x.entity.StartsWith("exam")),
            "with a held-out file, its conversations are the held-out side, shared entities leave training, and duplicates and copies are removed");
        var ownSample = DatasetSources.Check(trainSide, testSide, new(Keep: 20));
        check(ownSample.Training == 20 && ownSample.OwnHeldOut!.Length == 2 && ownSample.SizeLeftOut == 21, "the size choice applies to training; the held-out file is kept whole");
        check(DatasetSources.Blocker(DatasetSources.Check(trainSide, [Row("exam-9", "Train question 1", "Train answer 1")], new())) is { } none && none.Contains("No held-out"),
            "a held-out file with nothing left explains why it cannot be saved");
        var ownSaved = DatasetSources.Save(root, "own split", [(faq.Table, faq.Map, pairs), (tickets.Table, tickets.Map, turns)], new(Keep: 1000), own, heldOutFile: tickets.Table.File);
        var ownLoaded = GymDatasets.Load(root).Datasets.Single(x => x.Id == ownSaved.Id);
        using var ownSource = JsonDocument.Parse(File.ReadAllText(Path.Combine(root, "datasets", ownSaved.Id + ".source")));
        check(ownLoaded.HeldOut is ["exam-1", "exam-2"] && GymDatasets.HeldOut(ownLoaded).SetEquals(["exam-1", "exam-2"])
              && ownSource.RootElement.GetProperty("Check").GetProperty("Split").GetString() == "file" && ownSource.RootElement.GetProperty("Check").GetProperty("HeldOutFile").GetString() == tickets.Table.File,
            "the saved dataset carries its held-out list, the split follows it, and the source record names the file");
        check(!File.ReadAllText(Path.Combine(root, "datasets", saved.Id + ".json")).Contains("\"HeldOut\"") && GymDatasets.HeldOut(loaded).Count == 1,
            "a dataset with the 80/20 split writes no held-out list");
        var exported = Path.Combine(root, "own-bundle");
        GymDatasets.Export(ownLoaded, exported);
        check(File.ReadAllLines(Path.Combine(exported, "evaluation.jsonl")).Length == 2 && File.ReadAllText(Path.Combine(exported, "manifest.json")).Contains("held-out file the user supplied"),
            "an export holds out exactly the held-out file's conversations");
        foreach (var bad in new string[][] { [], ["nobody"], ["exam-1", "exam-1"], [.. ownLoaded.Examples.Select(x => x.entity).Distinct()] })
        {
            try { GymDatasets.Validate(ownLoaded with { HeldOut = bad }); check(false, "a bad held-out list is refused: " + string.Join(",", bad)); }
            catch (InvalidDataException) { }
        }
        check(true, "an empty, unknown, repeated or all-entities held-out list is refused");
    }
}
