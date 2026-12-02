using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using AiGym;

/// <summary>
/// Checks for AI Gym's own Parquet reader: every input in shared/tools/FixtureGen/parquet must read exactly as pyarrow
/// reads it (the .pyarrow.jsonl sidecars), large files are cut at 200,000 rows, what is not supported is refused with
/// its name, and damaged files are refused without crashing or hanging.
/// </summary>
static class ParquetChecks
{
    public static void Run(string root, Action<bool, string> check)
    {
        string inputs = Inputs();
        var files = Directory.GetFiles(inputs, "*.parquet").Order(StringComparer.Ordinal).ToArray();
        check(files.Length >= 14, "the pyarrow Parquet inputs are present");
        foreach (var file in files)
        {
            var table = DatasetSources.Read(file);
            var sidecar = File.ReadAllLines(Path.ChangeExtension(file, null) + ".pyarrow.jsonl", Encoding.UTF8);
            using var header = JsonDocument.Parse(sidecar[0]);
            var expectedColumns = header.RootElement.GetProperty("columns").EnumerateArray().Select(c => c.GetString()!).ToArray();
            var lines = table.Rows.Select(Line).ToList();
            string sha = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(string.Join("\n", lines))));
            int differ = -1;
            for (int i = 0; i < Math.Min(lines.Count, sidecar.Length - 1); i++) if (lines[i] != sidecar[i + 1]) { differ = i; break; }
            if (differ >= 0) Console.WriteLine($"  {Path.GetFileName(file)} row {differ}:\n  AI Gym  {lines[differ]}\n  pyarrow {sidecar[differ + 1]}");
            check(table.Columns.SequenceEqual(expectedColumns) && lines.Count == header.RootElement.GetProperty("rows").GetInt32() && sha == header.RootElement.GetProperty("sha256").GetString() && !table.Truncated
                && table.Format == "Parquet" && table.Sha256 == Convert.ToHexString(SHA256.HashData(File.ReadAllBytes(file))),
                $"{Path.GetFileName(file)} reads exactly as pyarrow reads it");
        }

        // More rows than are read: three row groups of 100,000, cut at 200,000, also across the files of a split.
        string big = Path.Combine(root, "big.parquet");
        File.WriteAllBytes(big, ParquetWriter.Flat([("n", false), ("text", true)], Enumerable.Range(0, 300000).Select(i => new object?[] { (long)i, i % 5 == 0 ? null : "row " + i }).ToList(), 100000, codec: 1));
        DatasetSources.RowLimit = 200000;
        var cut = DatasetSources.Read(big);
        check(cut.Rows.Count == DatasetSources.MaxParquetRows && cut.Truncated && cut.Rows[^1][0].GetInt64() == 199999 && cut.Rows[5][1].ValueKind == JsonValueKind.Null && cut.Rows[6][1].GetString() == "row 6", "a Parquet file of 300,000 rows is read up to 200,000 and marked as cut short");
        string small = Path.Combine(root, "small.parquet");
        File.WriteAllBytes(small, ParquetWriter.Flat([("n", false), ("text", true)], Enumerable.Range(0, 1000).Select(i => new object?[] { (long)i, "x" }).ToList(), 400));
        var parts = DatasetSources.ReadParts([small, big], "split", "test");
        check(parts.Rows.Count == DatasetSources.MaxParquetRows && parts.Truncated && parts.Rows[1000][0].GetInt64() == 0, "the files of a split are read together up to 200,000 rows");
        DatasetSources.RowLimit = DatasetSources.MaxRows;
        var whole = DatasetSources.Read(small);
        check(whole.Rows.Count == 1000 && !whole.Truncated && whole.Columns.SequenceEqual(["n", "text"]), "a Parquet file of several row groups is read whole");

        // What is not supported is named; the rest of the message tells the user what to do.
        string Message(string name, byte[] bytes)
        {
            string path = Path.Combine(root, name);
            File.WriteAllBytes(path, bytes);
            try { DatasetSources.Read(path); return ""; }
            catch (InvalidDataException e) { return e.Message; }
        }
        var rows = new List<object?[]> { new object?[] { 1L, "a" }, new object?[] { 2L, null } };
        (string, bool)[] columns = [("n", false), ("text", true)];
        check(Message("lz4.parquet", ParquetWriter.Flat(columns, rows, 10, codec: 5)) == "lz4.parquet could not be read as Parquet. It uses LZ4 compression, which AI Gym does not read. Save it again with pyarrow's defaults, or as JSONL or CSV.", "LZ4 compression is refused by name");
        check(Message("lz4raw.parquet", ParquetWriter.Flat(columns, rows, 10, codec: 7)).Contains("It uses LZ4 compression,"), "LZ4_RAW compression is refused by name");
        check(Message("brotli.parquet", ParquetWriter.Flat(columns, rows, 10, codec: 4)).Contains("It uses Brotli compression,"), "Brotli compression is refused by name");
        check(Message("lzo.parquet", ParquetWriter.Flat(columns, rows, 10, codec: 3)).Contains("It uses LZO compression,"), "LZO compression is refused by name");
        check(Message("codec.parquet", ParquetWriter.Flat(columns, rows, 10, codec: 42)).Contains("It uses compression codec 42,"), "an unknown codec is refused by number");
        check(Message("encoding.parquet", ParquetWriter.Flat(columns, rows, 10, valueEncoding: 12)).Contains("It uses an unknown encoding (12),"), "an unknown encoding is refused by number");
        check(Message("bitpacked.parquet", ParquetWriter.Flat(columns, rows, 10, levelEncoding: 4)).Contains("It uses the BIT_PACKED encoding for levels,"), "BIT_PACKED levels are refused by name");
        check(Message("rle-text.parquet", ParquetWriter.Flat([("text", true)], [["a"]], 10, valueEncoding: 3)).Contains("It uses the RLE encoding for BYTE_ARRAY values,"), "an encoding used on the wrong type is refused by name");
        check(Message("crypto.parquet", ParquetWriter.Flat(columns, rows, 10, encryptedColumn: true)).Contains("It uses encryption,"), "an encrypted column is refused");
        var sealedFooter = ParquetWriter.Flat(columns, rows, 10); "PARE"u8.CopyTo(sealedFooter.AsSpan(sealedFooter.Length - 4));
        check(Message("sealed.parquet", sealedFooter) == "sealed.parquet could not be read as Parquet. It uses encryption, which AI Gym does not read. Save it again with pyarrow's defaults, or as JSONL or CSV.", "a file with an encrypted footer is refused");
        check(Message("other.parquet", ParquetWriter.Flat(columns, rows, 10, filePath: "part-2.parquet")).Contains("It uses columns kept in another file,"), "columns kept in another file are refused");
        check(Message("text.parquet", "PAR1 not really"u8.ToArray()) == "text.parquet is not a Parquet file.", "a file that is not Parquet is named as such");
        check(Message("none.parquet", ParquetWriter.Flat(columns, [], 10)) == "none.parquet holds no rows.", "a Parquet file without rows is refused");
        var wide = Enumerable.Range(0, 501).Select(i => ("c" + i, true)).ToArray();
        check(Message("wide.parquet", ParquetWriter.Flat(wide, [wide.Select(_ => (object?)"x").ToArray()], 10)) == "wide.parquet has more than 500 columns.", "a Parquet file with more than 500 columns is refused");
        check(Message("short.parquet", ParquetWriter.Flat(columns, rows, 10)[..^30].Concat(ParquetWriter.Flat(columns, rows, 10)[^8..]).ToArray()).StartsWith("short.parquet could not be read as Parquet. It looks damaged: "), "a damaged file is refused as damaged");

        // Damaged files: bytes flipped, overwritten or cut, in files of every kind. Each must read or be refused, quickly.
        var random = new Random(20261201); int tried = 0, refused = 0;
        var bases = files.Select(File.ReadAllBytes).Append(ParquetWriter.Flat(columns, Enumerable.Range(0, 50).Select(i => new object?[] { (long)i, i % 3 == 0 ? null : "v" + i }).ToList(), 20, codec: 1)).ToArray();
        string fuzz = Path.Combine(root, "fuzz.parquet");
        string? failure = null;
        foreach (var original in bases)
        {
            for (int round = 0; round < 240 && failure == null; round++)
            {
                var bytes = (byte[])original.Clone();
                switch (round % 4)
                {
                    case 0: for (int k = random.Next(1, 9); k > 0; k--) bytes[random.Next(bytes.Length)] ^= (byte)random.Next(1, 256); break;
                    case 1: { int at = random.Next(4, bytes.Length - 8); for (int k = 0; k < 16 && at + k < bytes.Length - 8; k++) bytes[at + k] = (byte)random.Next(256); break; }
                    case 2: { int footer = BitConverter.ToInt32(bytes, bytes.Length - 8), at = bytes.Length - 8 - random.Next(1, Math.Max(2, footer)); if (at > 4) bytes[at] = (byte)random.Next(256); break; }
                    default: { int keep = random.Next(4, bytes.Length - 8); bytes = [.. bytes[..keep], .. bytes[^8..]]; break; }
                }
                File.WriteAllBytes(fuzz, bytes);
                var task = Task.Run(() => { try { DatasetSources.Read(fuzz); return true; } catch (InvalidDataException) { return false; } });
                tried++;
                try
                {
                    if (!task.Wait(TimeSpan.FromSeconds(20))) failure = $"a damaged file took over 20 seconds (round {round})";
                    else if (!task.Result) refused++;
                }
                catch (AggregateException e) { failure = $"a damaged file threw {e.InnerException!.GetType().Name}: {e.InnerException.Message} (round {round})\n{e.InnerException.StackTrace}"; File.Copy(fuzz, Path.Combine(root, "fuzz-failure.parquet"), true); }
            }
        }
        if (failure != null) Console.WriteLine("  " + failure);
        check(failure == null && refused > tried / 4, $"{tried} damaged Parquet files are read or refused, never crash or hang ({refused} refused)");
    }

    static string Line(JsonElement[] row) => "[" + string.Join(",", row.Select(c => c.ValueKind == JsonValueKind.Undefined ? "null" : c.GetRawText())) + "]";

    public static string Inputs()
    {
        for (var dir = new DirectoryInfo(AppContext.BaseDirectory); dir != null; dir = dir.Parent)
        {
            string candidate = Path.Combine(dir.FullName, "shared", "tools", "FixtureGen", "parquet");
            if (Directory.Exists(candidate)) return candidate;
        }
        throw new DirectoryNotFoundException("shared/tools/FixtureGen/parquet was not found above " + AppContext.BaseDirectory);
    }
}

/// <summary>
/// Writes small flat Parquet files for the checks: optional INT64 or UTF-8 columns, PLAIN values in version 1 pages,
/// one page per column per row group. The codec is only recorded, except snappy, which is written as literals.
/// </summary>
static class ParquetWriter
{
    public static byte[] Flat((string Name, bool Text)[] columns, IList<object?[]> rows, int groupSize, int codec = 0, int valueEncoding = 0, int levelEncoding = 3, bool encryptedColumn = false, string? filePath = null)
    {
        var file = new MemoryStream(); file.Write("PAR1"u8);
        var groups = new List<object>();
        for (int start = 0; start < rows.Count; start += groupSize)
        {
            int count = Math.Min(groupSize, rows.Count - start); long groupStart = file.Position;
            var chunks = new List<object>();
            for (int c = 0; c < columns.Length; c++)
            {
                var levels = new MemoryStream(); var values = new MemoryStream();
                var defs = new List<int>();
                for (int r = start; r < start + count; r++)
                {
                    var value = rows[r][c]; defs.Add(value is null ? 0 : 1);
                    if (value is long n) values.Write(BitConverter.GetBytes(n));
                    else if (value is string s) { var b = Encoding.UTF8.GetBytes(s); values.Write(BitConverter.GetBytes(b.Length)); values.Write(b); }
                }
                // Definition levels as RLE runs of bit width 1, after their 4-byte length.
                var runs = new MemoryStream();
                for (int i = 0; i < defs.Count;)
                {
                    int j = i; while (j < defs.Count && defs[j] == defs[i]) j++;
                    Varint(runs, (ulong)(j - i) << 1); runs.WriteByte((byte)defs[i]); i = j;
                }
                levels.Write(BitConverter.GetBytes((int)runs.Length)); runs.WriteTo(levels);
                var body = levels.ToArray().Concat(values.ToArray()).ToArray();
                var packed = codec == 1 ? Snappy(body) : body;
                var header = Struct((1, 0), (2, body.Length), (3, packed.Length), (5, Struct((1, count), (2, valueEncoding), (3, levelEncoding), (4, 3))));
                long offset = file.Position; file.Write(header); file.Write(packed);
                var meta = Struct((1, columns[c].Text ? 6 : 2), (2, new List<object> { 0, 3 }), (3, new List<object> { columns[c].Name }), (4, codec), (5, (long)count),
                    (6, (long)(header.Length + body.Length)), (7, (long)(header.Length + packed.Length)), (9, offset));
                var chunk = new List<(int, object)> { (2, offset), (3, meta) };
                if (filePath != null) chunk.Add((1, filePath));
                if (encryptedColumn) chunk.Add((8, Struct((1, Struct()))));
                chunks.Add(Struct([.. chunk]));
            }
            groups.Add(Struct((1, chunks), (2, file.Position - groupStart), (3, (long)count)));
        }
        var schema = new List<object> { Struct((4, "schema"), (5, columns.Length)) };
        foreach (var (name, text) in columns)
            schema.Add(text ? Struct((1, 6), (3, 1), (4, name), (6, 0), (10, Struct((1, Struct())))) : Struct((1, 2), (3, 1), (4, name)));
        var footer = Struct((1, 1), (2, schema), (3, (long)rows.Count), (4, groups));
        file.Write(footer); file.Write(BitConverter.GetBytes(footer.Length)); file.Write("PAR1"u8);
        return file.ToArray();
    }

    // Snappy as literals only, at most 65,536 bytes each.
    static byte[] Snappy(byte[] data)
    {
        var output = new MemoryStream(); Varint(output, (ulong)data.Length);
        for (int at = 0; at < data.Length; at += 65536)
        {
            int n = Math.Min(65536, data.Length - at);
            output.WriteByte(61 << 2); output.WriteByte((byte)(n - 1)); output.WriteByte((byte)((n - 1) >> 8));
            output.Write(data, at, n);
        }
        return output.ToArray();
    }

    static void Varint(Stream s, ulong v) { while (v >= 0x80) { s.WriteByte((byte)(v | 0x80)); v >>= 7; } s.WriteByte((byte)v); }
    static void Zigzag(Stream s, long v) => Varint(s, (ulong)((v << 1) ^ (v >> 63)));

    // Thrift compact: int is i32, long is i64, string is binary, byte[] a nested structure, List<object> a list.
    static byte[] Struct(params (int Id, object Value)[] fields)
    {
        var s = new MemoryStream(); int last = 0;
        foreach (var (id, value) in fields.OrderBy(f => f.Id))
        {
            int type = Type(value);
            if (id - last is > 0 and <= 15) s.WriteByte((byte)(((id - last) << 4) | type)); else { s.WriteByte((byte)type); Zigzag(s, id); }
            last = id; Write(s, value);
        }
        s.WriteByte(0);
        return s.ToArray();
    }

    static int Type(object value) => value switch { int => 5, long => 6, string => 8, byte[] => 12, List<object> => 9, _ => throw new ArgumentException() };

    static void Write(Stream s, object value)
    {
        switch (value)
        {
            case int i: Zigzag(s, i); break;
            case long l: Zigzag(s, l); break;
            case string text: { var b = Encoding.UTF8.GetBytes(text); Varint(s, (ulong)b.Length); s.Write(b); break; }
            case byte[] nested: s.Write(nested); break;
            case List<object> list:
                int type = list.Count == 0 ? 12 : Type(list[0]);
                if (list.Count < 15) s.WriteByte((byte)((list.Count << 4) | type)); else { s.WriteByte((byte)(0xF0 | type)); Varint(s, (ulong)list.Count); }
                foreach (var item in list) Write(s, item);
                break;
        }
    }
}
