using System.Buffers.Binary;
using System.Globalization;
using System.IO.Compression;
using System.Numerics;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace AiGym;

// Parquet is what Hugging Face serves for every dataset. AI Gym reads it with its own small reader below, written so that
// macOS (Swift, Foundation only) and Linux (Python, standard library only) can port it line for line. Its specification
// is "Reading Parquet" in shared/CONTRACTS.md; pyarrow is the reference it is checked against.
public static partial class DatasetSources
{
    /// <summary>Rows read from one Parquet file. Larger files are read up to this many rows and marked as cut short.</summary>
    public static int MaxParquetRows => RowLimit;
    /// <summary>Page bytes one file may unpack to while its rows are read.</summary>
    public const long MaxParquetUnpackedBytes = 1L << 30;
    /// <summary>Values (one per leaf column per row, list element or null) one file may hold in the rows that are read.</summary>
    public const long MaxParquetValues = 1L << 25;

    /// <summary>Reads the Parquet files of one split as a single table, up to <see cref="MaxParquetRows"/> rows.</summary>
    public static SourceTable ReadParts(IReadOnlyList<string> paths, string label, string origin, CancellationToken ct = default)
    {
        var parts = new List<SourceTable>(); int rows = 0; bool truncated = false;
        foreach (var path in paths)
        {
            if (rows >= MaxParquetRows) { truncated = true; break; }
            var part = Read(path, ct);
            if (parts.Count > 0 && !part.Columns.SequenceEqual(parts[0].Columns)) throw new InvalidDataException("The files of this split do not have the same columns.");
            parts.Add(part); rows += part.Rows.Count; truncated |= part.Truncated;
        }
        if (parts.Count == 0) throw new InvalidDataException("There are no files to read.");
        var all = new List<JsonElement[]>(Math.Min(rows, MaxParquetRows));
        foreach (var part in parts) foreach (var row in part.Rows) { if (all.Count >= MaxParquetRows) { truncated = true; break; } all.Add(row); }
        return new SourceTable
        {
            Path = parts[0].Path, Label = label, Origin = origin, Format = "Parquet", Encoding = "Parquet", Columns = parts[0].Columns, Rows = all, Truncated = truncated,
            Bytes = parts.Sum(p => p.Bytes), Sha256 = parts.Count == 1 ? parts[0].Sha256 : System.Convert.ToHexString(SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(string.Join("\n", parts.Select(p => p.Sha256))))),
        };
    }

    // Nested columns are at most 32 deep, and a map adds two JSON levels for each of its own.
    static readonly JsonSerializerOptions RowOptions = new() { MaxDepth = 256 };

    static SourceTable ReadParquet(string path, long bytes, CancellationToken ct)
    {
        string name = System.IO.Path.GetFileName(path);
        using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16);
        string sha = System.Convert.ToHexString(SHA256.HashData(stream));
        var rows = new List<JsonElement[]>();
        var reader = new ParquetReader(stream, ct);
        try
        {
            reader.Read(MaxParquetRows, line =>
            {
                // Each row arrives as one JSON array of its cells, in column order.
                var cells = new JsonElement[reader.Columns.Length]; int i = 0;
                foreach (var cell in JsonSerializer.Deserialize<JsonElement>(line, RowOptions).EnumerateArray()) cells[i++] = cell;
                if ((rows.Count & 8191) == 8191) Capacity.Guard("Reading " + name);
                rows.Add(cells);
            });
        }
        catch (ParquetError error)
        {
            throw new InvalidDataException(error.Kind switch
            {
                ParquetError.NotParquet => $"{name} is not a Parquet file.",
                ParquetError.Unsupported => $"{name} could not be read as Parquet. It uses {error.Message}, which AI Gym does not read. Save it again with pyarrow's defaults, or as JSONL or CSV.",
                ParquetError.Unpacked => $"{name} could not be read as Parquet. Its first rows unpack to more than 1 GiB.",
                ParquetError.Values => $"{name} could not be read as Parquet. Its first rows hold more than 33,554,432 values.",
                ParquetError.Columns => $"{name} has more than 500 columns.",
                _ => $"{name} could not be read as Parquet. It looks damaged: {error.Message}.",
            }, error);
        }
        if (rows.Count == 0) throw new InvalidDataException($"{name} holds no rows.");
        return new SourceTable { Path = path, Format = "Parquet", Encoding = "Parquet", Sha256 = sha, Bytes = bytes, Columns = reader.Columns, Rows = rows, Truncated = reader.Truncated };
    }
}

/// <summary>Why a Parquet file could not be read. <see cref="Exception.Message"/> is the detail or the feature.</summary>
public sealed class ParquetError(int kind, string detail) : Exception(detail)
{
    public const int Damaged = 0, NotParquet = 1, Unsupported = 2, Unpacked = 3, Values = 4, Columns = 5;
    public int Kind { get; } = kind;
}

/// <summary>
/// Reads the rows of one Parquet file as JSON text, one array of cells per row. Every length and offset is checked
/// against the bytes that hold it, so a damaged file ends in a <see cref="ParquetError"/>, never a crash or a hang.
/// </summary>
public sealed class ParquetReader(Stream stream, CancellationToken ct = default)
{
    // Physical types, repetitions and annotations (what a leaf's values mean).
    const int BOOLEAN = 0, INT32 = 1, INT64 = 2, INT96 = 3, FLOAT = 4, DOUBLE = 5, BYTE_ARRAY = 6, FIXED = 7;
    const int REQUIRED = 0, OPTIONAL = 1, REPEATED = 2;
    const int AsPlain = 0, AsString = 1, AsDecimal = 2, AsDate = 3, AsTime = 4, AsTimestamp = 5, AsUnsigned = 6, AsUuid = 7, AsFloat16 = 8;
    const int MaxDepth = 32, MaxFooterBytes = 64 << 20, MaxHeaderBytes = 16 << 20, MaxColumns = 500, MaxDecimalBytes = 32;
    // Days from 1970-01-01 to 0001-01-01 and to 9999-12-31: dates outside them stay numbers.
    const long FirstDay = -719162, LastDay = 2932896;

    public string[] Columns { get; private set; } = [];
    /// <summary>True when the file holds more rows than were read.</summary>
    public bool Truncated { get; private set; }

    long fileLength, footerStart, unpacked, values;

    sealed class Field
    {
        public string Name = "";
        public int Repetition, Type = -1, Length, Converted = -1, Scale, Def, Rep;
        public Dictionary<int, object>? Logical;
        public bool Group;
        public List<Field> Children = [];
        public Leaf? Leaf;
    }

    sealed class Leaf
    {
        public string[] Path = [];
        public int Type, Length, MaxDef, MaxRep, As = AsPlain, Scale, Digits;
        public bool Utc;
        // The entries of the row group being read: levels and, where the value is present, its JSON text.
        public List<byte> Def = [], Rep = [];
        public List<string?> Cells = [];
        public int[] Starts = [];
        public int Index;
    }

    // What a schema node becomes in JSON. Leaves under one node are numbered First .. First + Count - 1.
    sealed class Node
    {
        public int Kind; // 0 value, 1 struct, 2 list, 3 map
        public string Key = "";
        public int NullDef = -1; // when not -1, the node is null where the first leaf's definition level is below it
        public int RepLevel, RepDef; // lists and maps: the repetition level of the repeated field, and the level at which an element exists
        public int First, Count;
        public Node[] Children = [];
    }

    static ParquetError Damaged(string detail) => new(ParquetError.Damaged, detail);
    static ParquetError Unsupported(string feature) => new(ParquetError.Unsupported, feature);

    // ------------------------------------------------------------------------------------------------ file and footer

    public void Read(int maxRows, Action<string> row)
    {
        fileLength = stream.Length;
        if (fileLength < 12) throw new ParquetError(ParquetError.NotParquet, "");
        byte[] head = ReadAt(0, 4), tail = ReadAt(fileLength - 8, 8);
        if (Encoding.ASCII.GetString(tail, 4, 4) == "PARE") throw Unsupported("encryption");
        if (Encoding.ASCII.GetString(head) != "PAR1" || Encoding.ASCII.GetString(tail, 4, 4) != "PAR1") throw new ParquetError(ParquetError.NotParquet, "");
        long footerLength = BinaryPrimitives.ReadUInt32LittleEndian(tail);
        if (footerLength > fileLength - 12) throw Damaged("its footer is longer than the file");
        if (footerLength > MaxFooterBytes) throw Unsupported("a footer over 64 MiB");
        footerStart = fileLength - 8 - footerLength;
        var footer = ReadAt(footerStart, (int)footerLength);
        Dictionary<int, object> meta;
        try { meta = new Compact(footer).Struct(0); }
        catch (CompactEnd) { throw Damaged("its footer is cut short"); }
        if (meta.ContainsKey(8)) throw Unsupported("encryption");

        // The schema is a tree written depth first; its leaves are the columns of every row group, in order.
        var elements = List(meta, 2) ?? throw Damaged("it has no schema");
        if (elements.Count == 0) throw Damaged("it has no schema");
        var leaves = new List<Leaf>(); int index = 0;
        var root = Element(elements, ref index, 0, 0, 0, [], leaves);
        if (index != elements.Count) throw Damaged("its schema has elements outside the tree");
        if (!root.Group) throw Damaged("its schema has no columns");
        if (root.Children.Count > MaxColumns) throw new ParquetError(ParquetError.Columns, "");
        var top = new Node[root.Children.Count]; var names = new HashSet<string>(StringComparer.Ordinal);
        for (int i = 0; i < top.Length; i++)
        {
            if (!names.Add(root.Children[i].Name)) throw Damaged($"two columns are named {root.Children[i].Name}");
            top[i] = Value(root.Children[i]);
        }
        Columns = [.. root.Children.Select(c => c.Name)];

        var groups = List(meta, 4) ?? [];
        long total = 0; int read = 0;
        foreach (var item in groups)
        {
            var group = item as Dictionary<int, object> ?? throw Damaged("a row group is not a structure");
            long count = Int(group, 3) ?? throw Damaged("a row group has no row count");
            if (count < 0) throw Damaged("a row group has a negative row count");
            total = count > long.MaxValue - total ? long.MaxValue : total + count;
        }
        foreach (var item in groups)
        {
            var group = (Dictionary<int, object>)item;
            long count = Int(group, 3)!.Value;
            var chunks = List(group, 1) ?? throw Damaged("a row group has no columns");
            if (chunks.Count != leaves.Count) throw Damaged("a row group does not match the schema");
            if (count == 0) continue;
            if (read >= maxRows) break;
            var metas = new Dictionary<int, object>[leaves.Count]; long groupBytes = 0, groupValues = 0;
            for (int c = 0; c < leaves.Count; c++)
            {
                var chunk = chunks[c] as Dictionary<int, object> ?? throw Damaged("a column is not a structure");
                if (chunk.ContainsKey(8) || chunk.ContainsKey(9)) throw Unsupported("encryption");
                if (chunk.ContainsKey(1)) throw Unsupported("columns kept in another file");
                var cm = Struct(chunk, 3) ?? throw Damaged("a column has no metadata");
                var path = List(cm, 3) ?? throw Damaged("a column has no path");
                if (path.Count != leaves[c].Path.Length || path.Where((p, i) => p is not byte[] b || Encoding.UTF8.GetString(b) != leaves[c].Path[i]).Any()) throw Damaged("a column does not match the schema");
                if (Int(cm, 1) != leaves[c].Type) throw Damaged("a column's type does not match the schema");
                groupBytes = Add(groupBytes, Math.Max(0, Int(cm, 6) ?? 0)); groupValues = Add(groupValues, Math.Max(0, Int(cm, 5) ?? 0));
                metas[c] = cm;
            }
            // A later row group that would pass a limit is left out, and the table is marked as cut short.
            if (read > 0 && (Add(unpacked, groupBytes) > DatasetSources.MaxParquetUnpackedBytes || Add(values, groupValues) > DatasetSources.MaxParquetValues)) break;
            int need = (int)Math.Min(count, maxRows - read);
            for (int c = 0; c < leaves.Count; c++) Chunk(leaves[c], metas[c], need);
            var line = new StringBuilder();
            int[] from = new int[leaves.Count], to = new int[leaves.Count];
            for (int r = 0; r < need; r++)
            {
                if ((r & 1023) == 0) ct.ThrowIfCancellationRequested();
                for (int c = 0; c < leaves.Count; c++) { from[c] = leaves[c].Starts[r]; to[c] = leaves[c].Starts[r + 1]; }
                line.Clear().Append('[');
                for (int i = 0; i < top.Length; i++) { if (i > 0) line.Append(','); Write(line, top[i], leaves, from, to); }
                row(line.Append(']').ToString());
            }
            read += need;
            foreach (var leaf in leaves) { leaf.Def = []; leaf.Rep = []; leaf.Cells = []; leaf.Starts = []; }
        }
        Truncated = total > read;
    }

    static long Add(long a, long b) => a > long.MaxValue - b ? long.MaxValue : a + b;

    byte[] ReadAt(long offset, int count)
    {
        var buffer = new byte[count];
        stream.Position = offset;
        stream.ReadExactly(buffer);
        return buffer;
    }

    // ------------------------------------------------------------------------------------------------ schema

    Field Element(List<object> elements, ref int index, int depth, int parentDef, int parentRep, string[] parentPath, List<Leaf> leaves)
    {
        if (index >= elements.Count) throw Damaged("its schema is cut short");
        if (depth > MaxDepth) throw Unsupported("columns nested more than 32 deep");
        var e = elements[index++] as Dictionary<int, object> ?? throw Damaged("a schema element is not a structure");
        var field = new Field
        {
            Name = Bytes(e, 4) is { } name ? Encoding.UTF8.GetString(name) : throw Damaged("a schema element has no name"),
            Repetition = depth == 0 ? REQUIRED : Int32(e, 3) ?? REQUIRED,
            Type = Int32(e, 1) ?? -1, Length = Int32(e, 2) ?? 0, Converted = Int32(e, 6) ?? -1, Scale = Int32(e, 7) ?? 0,
            Logical = Struct(e, 10),
        };
        if (field.Repetition is < REQUIRED or > REPEATED) throw Damaged("a schema element has an unknown repetition");
        field.Def = parentDef + (field.Repetition == REQUIRED ? 0 : 1);
        field.Rep = parentRep + (field.Repetition == REPEATED ? 1 : 0);
        string[] path = depth == 0 ? [] : [.. parentPath, field.Name];
        int? children = Int32(e, 5);
        if (children is not null || depth == 0)
        {
            field.Group = true;
            if (children is not { } n || n <= 0) throw Damaged("a group in its schema has no fields");
            for (int i = 0; i < n; i++) field.Children.Add(Element(elements, ref index, depth + 1, field.Def, field.Rep, path, leaves));
            return field;
        }
        if (field.Type is < BOOLEAN or > FIXED) throw Damaged("a column has an unknown type");
        if (field.Type == FIXED && field.Length <= 0) throw Damaged("a fixed-length column has no length");
        var leaf = new Leaf { Path = path, Type = field.Type, Length = field.Length, MaxDef = field.Def, MaxRep = field.Rep };
        Annotate(field, leaf);
        leaf.Index = leaves.Count;
        field.Leaf = leaf; leaves.Add(leaf);
        return field;
    }

    // The logical type, when there is one, says what the values mean; otherwise the older converted type does.
    static void Annotate(Field f, Leaf leaf)
    {
        int t = f.Type;
        if (f.Logical is { } logical)
        {
            if (logical.ContainsKey(1) || logical.ContainsKey(4) || logical.ContainsKey(12)) { if (t == BYTE_ARRAY) leaf.As = AsString; }
            else if (Struct(logical, 5) is { } dec) Decimal(leaf, t, Int32(dec, 1) ?? 0);
            else if (logical.ContainsKey(6)) { if (t == INT32) leaf.As = AsDate; }
            else if (Struct(logical, 7) is { } time) { int d = Unit(time); if ((d == 3 && t == INT32) || (d >= 6 && t == INT64)) { leaf.As = AsTime; leaf.Digits = d; } }
            else if (Struct(logical, 8) is { } stamp) { int d = Unit(stamp); if (d > 0 && t == INT64) { leaf.As = AsTimestamp; leaf.Digits = d; leaf.Utc = Bool(stamp, 1) ?? false; } }
            else if (Struct(logical, 10) is { } integer) { if (Bool(integer, 2) == false && t is (INT32 or INT64)) leaf.As = AsUnsigned; }
            else if (logical.ContainsKey(14)) { if (t == FIXED && f.Length == 16) leaf.As = AsUuid; }
            else if (logical.ContainsKey(15)) { if (t == FIXED && f.Length == 2) leaf.As = AsFloat16; }
            return;
        }
        switch (f.Converted)
        {
            case 0 or 4 or 19: if (t == BYTE_ARRAY) leaf.As = AsString; break;
            case 5: Decimal(leaf, t, f.Scale); break;
            case 6: if (t == INT32) leaf.As = AsDate; break;
            case 7: if (t == INT32) { leaf.As = AsTime; leaf.Digits = 3; } break;
            case 8: if (t == INT64) { leaf.As = AsTime; leaf.Digits = 6; } break;
            case 9 or 10: if (t == INT64) { leaf.As = AsTimestamp; leaf.Digits = f.Converted == 9 ? 3 : 6; leaf.Utc = true; } break;
            case 11 or 12 or 13 or 14: if (t is INT32 or INT64) leaf.As = AsUnsigned; break;
        }
    }

    static void Decimal(Leaf leaf, int type, int scale)
    {
        if (type is (INT32 or INT64 or BYTE_ARRAY or FIXED) && scale is (>= 0 and <= 1000)) { leaf.As = AsDecimal; leaf.Scale = scale; }
    }

    static int Unit(Dictionary<int, object> time) => Struct(time, 2) is { } unit ? unit.ContainsKey(1) ? 3 : unit.ContainsKey(2) ? 6 : unit.ContainsKey(3) ? 9 : 0 : 0;

    static bool IsList(Field f) => f.Logical is { } l ? l.ContainsKey(3) : f.Converted == 3;
    static bool IsMap(Field f) => f.Logical is { } l ? l.ContainsKey(2) : f.Converted is 1 or 2;

    // A field as it appears in its parent: a repeated field is a list of its values, which are never null.
    static Node Value(Field f)
    {
        if (f.Repetition == REPEATED)
        {
            var element = Inner(f);
            return new Node { Kind = 2, Key = Key(f.Name), RepLevel = f.Rep, RepDef = f.Def, First = element.First, Count = element.Count, Children = [element] };
        }
        var node = Inner(f);
        node.Key = Key(f.Name);
        node.NullDef = f.Repetition == OPTIONAL ? f.Def : -1;
        return node;
    }

    // What a field holds, leaving aside whether it is optional or repeated.
    static Node Inner(Field f)
    {
        if (!f.Group) return new Node { Kind = 0, First = f.Leaf!.Index, Count = 1 };
        if (IsList(f) && f.Children.Count == 1 && f.Children[0].Repetition == REPEATED)
        {
            var r = f.Children[0];
            // Older writers put the element itself in the repeated field (two-level lists); the rules are parquet-format's.
            bool twoLevel = !r.Group || r.Children.Count > 1 || r.Name == "array" || r.Name == f.Name + "_tuple";
            var element = twoLevel ? Inner(r) : Value(r.Children[0]);
            return new Node { Kind = 2, RepLevel = r.Rep, RepDef = r.Def, First = element.First, Count = element.Count, Children = [element] };
        }
        if (IsMap(f) && f.Children.Count == 1 && f.Children[0] is { Repetition: REPEATED, Group: true } kv && kv.Children.Count == 2)
        {
            Node key = Value(kv.Children[0]), value = Value(kv.Children[1]);
            return new Node { Kind = 3, RepLevel = kv.Rep, RepDef = kv.Def, First = key.First, Count = key.Count + value.Count, Children = [key, value] };
        }
        var fields = f.Children.Select(Value).ToArray();
        return new Node { Kind = 1, First = fields[0].First, Count = fields.Sum(c => c.Count), Children = fields };
    }

    // ------------------------------------------------------------------------------------------------ rows

    // Writes the value of one node for the entries from[c] .. to[c] - 1 of each leaf c beneath it.
    static void Write(StringBuilder line, Node node, List<Leaf> leaves, int[] from, int[] to)
    {
        var first = leaves[node.First]; int at = from[node.First];
        if (at >= to[node.First]) throw Damaged("its nested columns do not agree");
        int def = first.Def[at];
        if (node.NullDef >= 0 && def < node.NullDef) { line.Append("null"); return; }
        switch (node.Kind)
        {
            case 0:
                line.Append(first.Cells[at] ?? "null");
                return;
            case 1:
                line.Append('{');
                for (int i = 0; i < node.Children.Length; i++)
                {
                    if (i > 0) line.Append(',');
                    line.Append(node.Children[i].Key).Append(':');
                    Write(line, node.Children[i], leaves, from, to);
                }
                line.Append('}');
                return;
        }
        if (def < node.RepDef) { line.Append("[]"); return; }
        line.Append('[');
        int[] cursor = (int[])from.Clone(), subFrom = (int[])from.Clone(), subTo = (int[])to.Clone();
        bool firstElement = true;
        while (cursor[node.First] < to[node.First])
        {
            // An element runs until the next entry repeated at this list's level.
            for (int c = node.First; c < node.First + node.Count; c++)
            {
                if (cursor[c] >= to[c]) throw Damaged("its nested columns do not agree");
                int end = cursor[c] + 1;
                while (end < to[c] && leaves[c].Rep[end] > node.RepLevel) end++;
                subFrom[c] = cursor[c]; subTo[c] = end;
            }
            if (!firstElement) line.Append(',');
            firstElement = false;
            if (node.Kind == 2) Write(line, node.Children[0], leaves, subFrom, subTo);
            else
            {
                line.Append("{\"key\":"); Write(line, node.Children[0], leaves, subFrom, subTo);
                line.Append(",\"value\":"); Write(line, node.Children[1], leaves, subFrom, subTo);
                line.Append('}');
            }
            for (int c = node.First; c < node.First + node.Count; c++) cursor[c] = subTo[c];
        }
        for (int c = node.First; c < node.First + node.Count; c++) if (cursor[c] != to[c]) throw Damaged("its nested columns do not agree");
        line.Append(']');
    }

    // ------------------------------------------------------------------------------------------------ column chunks and pages

    // Reads the pages of one column chunk until it holds `need` whole rows, then notes where each row starts.
    void Chunk(Leaf leaf, Dictionary<int, object> meta, int need)
    {
        int codec = Int32(meta, 4) ?? 0;
        if (codec is not (0 or 1 or 2 or 6)) throw Unsupported(codec switch { 3 => "LZO compression", 4 => "Brotli compression", 5 or 7 => "LZ4 compression", _ => $"compression codec {codec}" });
        long start = Int(meta, 9) ?? throw Damaged("a column has no data offset");
        if (Int(meta, 11) is long dictionaryAt && dictionaryAt > 0 && dictionaryAt < start) start = dictionaryAt;
        long size = Int(meta, 7) ?? throw Damaged("a column has no size");
        if (start < 4 || size < 0 || start > footerStart || size > footerStart - start) throw Damaged("a column lies outside the file");
        long pos = start, end = start + size;
        string[]? dictionary = null; int rows = 0;
        while (pos < end && (rows < need || (leaf.MaxRep > 0 && rows == need)))
        {
            ct.ThrowIfCancellationRequested();
            var (header, headerLength) = PageHeader(pos, end);
            pos += headerLength;
            int type = Int32(header, 1) ?? throw Damaged("a page has no type");
            int full = Int32(header, 2) ?? throw Damaged("a page has no size");
            int packed = Int32(header, 3) ?? throw Damaged("a page has no size");
            if (full < 0 || packed < 0 || packed > end - pos) throw Damaged("a page is larger than its column");
            long body = pos; pos += packed;
            if (type == 1) continue; // index pages are not needed
            if (type == 2)
            {
                if (dictionary != null || leaf.Def.Count > 0) throw Damaged("a dictionary page is out of place");
                var dh = Struct(header, 7) ?? throw Damaged("a dictionary page has no header");
                int n = Int32(dh, 1) ?? throw Damaged("a dictionary page has no count");
                int encoding = Int32(dh, 2) ?? 0;
                if (encoding is not (0 or 2)) throw Unsupported($"{Feature(encoding)} for dictionary pages");
                if (n < 0) throw Damaged("a dictionary page has a negative count");
                Count(n);
                var data = Unpack(codec, body, packed, full);
                dictionary = new string[n];
                Plain(leaf, data, 0, data.Length, n, dictionary);
                continue;
            }
            if (type != 0 && type != 3) throw Damaged($"a page has unknown type {type}");
            int count, valueEncoding; byte[] values; int at;
            var rep = new int[0]; var def = new int[0];
            if (type == 0)
            {
                var dh = Struct(header, 5) ?? throw Damaged("a data page has no header");
                count = Int32(dh, 1) ?? throw Damaged("a data page has no count");
                valueEncoding = Int32(dh, 2) ?? throw Damaged("a data page has no encoding");
                if (count < 0) throw Damaged("a data page has a negative count");
                Count(count);
                values = Unpack(codec, body, packed, full);
                at = 0; rep = new int[count]; def = new int[count];
                if (leaf.MaxRep > 0) at = LevelsV1(values, at, Int32(dh, 4) ?? 3, leaf.MaxRep, rep);
                if (leaf.MaxDef > 0) at = LevelsV1(values, at, Int32(dh, 3) ?? 3, leaf.MaxDef, def);
            }
            else
            {
                var dh = Struct(header, 8) ?? throw Damaged("a data page has no header");
                count = Int32(dh, 1) ?? throw Damaged("a data page has no count");
                valueEncoding = Int32(dh, 4) ?? throw Damaged("a data page has no encoding");
                int defLength = Int32(dh, 5) ?? 0, repLength = Int32(dh, 6) ?? 0;
                bool compressed = Bool(dh, 7) ?? true;
                if (count < 0 || defLength < 0 || repLength < 0 || (long)defLength + repLength > packed || (long)defLength + repLength > full) throw Damaged("a page's levels do not fit in it");
                Count(count);
                Budget(full);
                var raw = ReadAt(body, packed);
                rep = new int[count]; def = new int[count];
                if (leaf.MaxRep > 0) Hybrid(raw.AsSpan(0, repLength), BitWidth(leaf.MaxRep), count, rep, leaf.MaxRep);
                if (leaf.MaxDef > 0) Hybrid(raw.AsSpan(repLength, defLength), BitWidth(leaf.MaxDef), count, def, leaf.MaxDef);
                int levels = repLength + defLength;
                values = compressed && codec != 0 ? Decompress(codec, raw.AsSpan(levels), full - levels)
                    : packed == full ? raw[levels..] : throw Damaged("a page is not the size its header says");
                at = 0;
            }
            int present = 0;
            foreach (int d in def) if (d == leaf.MaxDef) present++;
            var cells = new string[present];
            Decode(leaf, valueEncoding, values, at, values.Length, present, dictionary, cells);
            int next = 0;
            for (int i = 0; i < count; i++)
            {
                if (leaf.Def.Count == 0 && rep[i] != 0) throw Damaged("a column does not start at a row");
                if (rep[i] == 0) rows++;
                leaf.Rep.Add((byte)rep[i]); leaf.Def.Add((byte)def[i]);
                leaf.Cells.Add(def[i] == leaf.MaxDef ? cells[next++] : null);
            }
        }
        if (rows < need) throw Damaged("a column has fewer rows than its row group");
        // Note where each of the first `need` rows starts; the entries after them are not needed.
        var starts = new int[need + 1]; int found = 0, cut = leaf.Rep.Count;
        for (int i = 0; i < leaf.Rep.Count; i++)
        {
            if (leaf.Rep[i] != 0) continue;
            if (found == need) { cut = i; break; }
            starts[found++] = i;
        }
        starts[need] = cut;
        leaf.Starts = starts;
    }

    void Count(long n)
    {
        if (n > DatasetSources.MaxParquetValues - values) throw new ParquetError(ParquetError.Values, "");
        values += n;
    }

    void Budget(long bytes)
    {
        if (bytes > DatasetSources.MaxParquetUnpackedBytes - unpacked) throw new ParquetError(ParquetError.Unpacked, "");
        unpacked += bytes;
    }

    // A page header's length is only known once it is parsed, so it is parsed from a window that grows until it fits.
    (Dictionary<int, object> Header, int Length) PageHeader(long pos, long end)
    {
        int window = (int)Math.Min(end - pos, 1 << 16);
        while (true)
        {
            var bytes = ReadAt(pos, window);
            try { var reader = new Compact(bytes); var header = reader.Struct(0); return (header, reader.Position); }
            catch (CompactEnd)
            {
                if (window >= end - pos) throw Damaged("a page header is cut short");
                if (window >= MaxHeaderBytes) throw Unsupported("a page header over 16 MiB");
                window = (int)Math.Min(Math.Min(end - pos, MaxHeaderBytes), (long)window * 4);
            }
        }
    }

    byte[] Unpack(int codec, long at, int packed, int full)
    {
        Budget(full);
        var raw = ReadAt(at, packed);
        if (codec == 0) return packed == full ? raw : throw Damaged("a page is not the size its header says");
        return Decompress(codec, raw, full);
    }

    // The unpacked size comes from the page header; it is checked against what the packed data says before the output is
    // made, so a damaged header cannot make a large buffer for nothing.
    static byte[] Decompress(int codec, ReadOnlySpan<byte> input, int full)
    {
        if (full < 0) throw Damaged("a page has a negative size");
        if (input.Length == 0 && full == 0) return [];
        switch (codec)
        {
            case 1:
            {
                int p = 0;
                if (Varint(input, ref p) != (ulong)full) throw Damaged("a snappy page does not unpack to the size its header says");
                var output = new byte[full];
                Snappy(input[p..], output);
                return output;
            }
            case 2:
                try
                {
                    using var gzip = new GZipStream(new MemoryStream(input.ToArray()), CompressionMode.Decompress);
                    using var output = new MemoryStream(Math.Min(full, 1 << 20));
                    var buffer = new byte[1 << 16];
                    while (true)
                    {
                        int n = gzip.Read(buffer, 0, buffer.Length);
                        if (n == 0) break;
                        if (n > full - output.Length) throw Damaged("a page does not unpack to the size its header says");
                        output.Write(buffer, 0, n);
                    }
                    if (output.Length != full) throw Damaged("a page does not unpack to the size its header says");
                    return output.ToArray();
                }
                catch (InvalidDataException) { throw Damaged("a gzip page is broken"); }
            default:
            {
                try
                {
                    ulong declared = ZstdSharp.Decompressor.GetDecompressedSize(input);
                    if (declared != (ulong)full && declared < ulong.MaxValue - 1) throw Damaged("a page does not unpack to the size its header says");
                }
                catch (ZstdSharp.ZstdException) { }
                var output = new byte[full];
                try
                {
                    using var zstd = new ZstdSharp.Decompressor();
                    if (zstd.Unwrap(input, output) != full) throw Damaged("a page does not unpack to the size its header says");
                }
                catch (ZstdSharp.ZstdException) { throw Damaged("a zstd page is broken or unpacks to more than its header says"); }
                return output;
            }
        }
    }

    // Snappy's raw block format, after its unpacked length: literals and copies of earlier output.
    static void Snappy(ReadOnlySpan<byte> input, byte[] output)
    {
        int p = 0, o = 0;
        while (p < input.Length)
        {
            int tag = input[p++]; long length, offset;
            switch (tag & 3)
            {
                case 0:
                    length = tag >> 2;
                    if (length >= 60)
                    {
                        int extra = (int)length - 59;
                        if (extra > input.Length - p) throw Damaged("a snappy page is cut short");
                        length = 0;
                        for (int i = 0; i < extra; i++) length |= (long)input[p + i] << (8 * i);
                        p += extra;
                    }
                    length++;
                    if (length > input.Length - p || length > output.Length - o) throw Damaged("a snappy page is broken");
                    input.Slice(p, (int)length).CopyTo(output.AsSpan(o));
                    p += (int)length; o += (int)length;
                    continue;
                case 1:
                    if (p >= input.Length) throw Damaged("a snappy page is cut short");
                    length = 4 + ((tag >> 2) & 7); offset = ((tag >> 5) << 8) | input[p++];
                    break;
                case 2:
                    if (2 > input.Length - p) throw Damaged("a snappy page is cut short");
                    length = (tag >> 2) + 1; offset = BinaryPrimitives.ReadUInt16LittleEndian(input[p..]); p += 2;
                    break;
                default:
                    if (4 > input.Length - p) throw Damaged("a snappy page is cut short");
                    length = (tag >> 2) + 1; offset = BinaryPrimitives.ReadUInt32LittleEndian(input[p..]); p += 4;
                    break;
            }
            if (offset == 0 || offset > o || length > output.Length - o) throw Damaged("a snappy page is broken");
            for (int i = 0; i < length; i++) { output[o] = output[o - offset]; o++; }
        }
        if (o != output.Length) throw Damaged("a snappy page does not unpack to the size its header says");
    }

    // ------------------------------------------------------------------------------------------------ levels and values

    static int BitWidth(long max) { int width = 0; while (max > 0) { width++; max >>= 1; } return width; }

    // Version 1 pages prefix each level run with its length in 4 bytes.
    static int LevelsV1(byte[] page, int at, int encoding, int max, int[] output)
    {
        if (encoding != 3) throw Unsupported($"{Feature(encoding)} for levels");
        if (4 > page.Length - at) throw Damaged("levels are cut short");
        long length = BinaryPrimitives.ReadUInt32LittleEndian(page.AsSpan(at));
        if (length > page.Length - at - 4) throw Damaged("levels are cut short");
        Hybrid(page.AsSpan(at + 4, (int)length), BitWidth(max), output.Length, output, max);
        return at + 4 + (int)length;
    }

    // The RLE / bit-packed hybrid: runs of one repeated value, and groups of 8 values packed least significant bit first.
    static void Hybrid(ReadOnlySpan<byte> data, int width, int count, int[] output, long max)
    {
        int p = 0, n = 0;
        while (n < count)
        {
            if (p >= data.Length) throw Damaged("levels or indices are cut short");
            ulong header = Varint(data, ref p);
            if ((header & 1) == 0)
            {
                ulong run = header >> 1; int bytes = (width + 7) / 8;
                if (bytes > data.Length - p) throw Damaged("levels or indices are cut short");
                ulong value = 0;
                for (int i = 0; i < bytes; i++) value |= (ulong)data[p + i] << (8 * i);
                p += bytes;
                if (value > (ulong)max) throw Damaged("a level or index is out of range");
                int take = run > (ulong)(count - n) ? count - n : (int)run;
                for (int i = 0; i < take; i++) output[n++] = (int)value;
            }
            else
            {
                ulong groups = header >> 1;
                int take = groups > (ulong)(count - n) / 8 + 1 ? count - n : (int)Math.Min((ulong)(count - n), groups * 8);
                long bit = (long)p * 8;
                for (int i = 0; i < take; i++)
                {
                    ulong value = Bits(data, bit + (long)i * width, width);
                    if (value > (ulong)max) throw Damaged("a level or index is out of range");
                    output[n++] = (int)value;
                }
                ulong runBytes = groups > (ulong)data.Length ? ulong.MaxValue : groups * (ulong)width;
                p = runBytes >= (ulong)(data.Length - p) ? data.Length : p + (int)runBytes;
            }
        }
    }

    // Reads `width` bits (at most 64) starting at bit `offset`, least significant bit first.
    static ulong Bits(ReadOnlySpan<byte> data, long offset, int width)
    {
        if (width == 0) return 0;
        long first = offset >> 3, last = (offset + width - 1) >> 3;
        if (last >= data.Length) throw Damaged("packed values are cut short");
        int shift = (int)(offset & 7);
        ulong value = (ulong)(data[(int)first] >> shift); int filled = 8 - shift;
        for (long i = first + 1; i <= last; i++) { value |= (ulong)data[(int)i] << filled; filled += 8; }
        return width == 64 ? value : value & ((1UL << width) - 1);
    }

    static ulong Varint(ReadOnlySpan<byte> data, ref int p)
    {
        ulong value = 0;
        for (int i = 0; i < 10; i++)
        {
            if (p >= data.Length) throw Damaged("a number is cut short");
            byte b = data[p++];
            value |= (ulong)(b & 0x7F) << (7 * i);
            if ((b & 0x80) == 0) return value;
        }
        throw Damaged("a number is too long");
    }

    static long Zigzag(ulong v) => (long)(v >> 1) ^ -(long)(v & 1);

    static string EncodingName(int encoding) => encoding switch
    {
        0 => "PLAIN", 1 => "GROUP_VAR_INT", 2 => "PLAIN_DICTIONARY", 3 => "RLE", 4 => "BIT_PACKED", 5 => "DELTA_BINARY_PACKED",
        6 => "DELTA_LENGTH_BYTE_ARRAY", 7 => "DELTA_BYTE_ARRAY", 8 => "RLE_DICTIONARY", 9 => "BYTE_STREAM_SPLIT", _ => "",
    };

    static string Feature(int encoding) => EncodingName(encoding) is { Length: > 0 } name ? $"the {name} encoding" : $"an unknown encoding ({encoding})";

    static string TypeName(int type) => type switch
    {
        BOOLEAN => "BOOLEAN", INT32 => "INT32", INT64 => "INT64", INT96 => "INT96", FLOAT => "FLOAT", DOUBLE => "DOUBLE", BYTE_ARRAY => "BYTE_ARRAY", _ => "FIXED_LEN_BYTE_ARRAY",
    };

    static int Width(Leaf leaf) => leaf.Type switch { INT32 or FLOAT => 4, INT64 or DOUBLE => 8, INT96 => 12, _ => leaf.Length };

    // Decodes `count` present values of one page into their JSON text.
    static void Decode(Leaf leaf, int encoding, byte[] data, int p, int end, int count, string[]? dictionary, string[] output)
    {
        if (count == 0) return;
        Exception Wrong() => Unsupported($"{Feature(encoding)} for {TypeName(leaf.Type)} values");
        switch (encoding)
        {
            case 0:
                Plain(leaf, data, p, end, count, output);
                return;
            case 2 or 8:
            {
                if (dictionary == null) throw Damaged("a page uses a dictionary its column does not have");
                if (p >= end) throw Damaged("dictionary indices are cut short");
                int width = data[p];
                if (width > 32) throw Damaged("dictionary indices are wider than 32 bits");
                var indices = new int[count];
                Hybrid(data.AsSpan(p + 1, end - p - 1), width, count, indices, int.MaxValue);
                for (int i = 0; i < count; i++)
                {
                    if (indices[i] >= dictionary.Length) throw Damaged("a dictionary index is out of range");
                    output[i] = dictionary[indices[i]];
                }
                return;
            }
            case 3:
            {
                if (leaf.Type != BOOLEAN) throw Wrong();
                if (4 > end - p) throw Damaged("values are cut short");
                long length = BinaryPrimitives.ReadUInt32LittleEndian(data.AsSpan(p));
                if (length > end - p - 4) throw Damaged("values are cut short");
                var bits = new int[count];
                Hybrid(data.AsSpan(p + 4, (int)length), 1, count, bits, 1);
                for (int i = 0; i < count; i++) output[i] = bits[i] != 0 ? "true" : "false";
                return;
            }
            case 5:
            {
                if (leaf.Type is not (INT32 or INT64)) throw Wrong();
                var numbers = DeltaBinary(data, ref p, end, count, leaf.Type == INT32);
                var buffer = new byte[8];
                for (int i = 0; i < count; i++)
                {
                    BinaryPrimitives.WriteInt64LittleEndian(buffer, numbers[i]);
                    output[i] = Json(leaf, buffer.AsSpan(0, leaf.Type == INT32 ? 4 : 8));
                }
                return;
            }
            case 6:
            {
                if (leaf.Type != BYTE_ARRAY) throw Wrong();
                var lengths = DeltaBinary(data, ref p, end, count, true);
                for (int i = 0; i < count; i++)
                {
                    if (lengths[i] < 0 || lengths[i] > end - p) throw Damaged("values are cut short");
                    output[i] = Json(leaf, data.AsSpan(p, (int)lengths[i]));
                    p += (int)lengths[i];
                }
                return;
            }
            case 7:
            {
                if (leaf.Type is not (BYTE_ARRAY or FIXED)) throw Wrong();
                var prefixes = DeltaBinary(data, ref p, end, count, true);
                var lengths = DeltaBinary(data, ref p, end, count, true);
                byte[] previous = [];
                for (int i = 0; i < count; i++)
                {
                    if (prefixes[i] < 0 || prefixes[i] > previous.Length) throw Damaged("a shared prefix is longer than the value before it");
                    if (lengths[i] < 0 || lengths[i] > end - p) throw Damaged("values are cut short");
                    var value = new byte[prefixes[i] + lengths[i]];
                    previous.AsSpan(0, (int)prefixes[i]).CopyTo(value);
                    data.AsSpan(p, (int)lengths[i]).CopyTo(value.AsSpan((int)prefixes[i]));
                    p += (int)lengths[i];
                    if (leaf.Type == FIXED && value.Length != leaf.Length) throw Damaged("a fixed-length value has the wrong length");
                    output[i] = Json(leaf, value);
                    previous = value;
                }
                return;
            }
            case 9:
            {
                if (leaf.Type is not (FLOAT or DOUBLE or INT32 or INT64 or FIXED)) throw Wrong();
                int width = Width(leaf);
                if ((long)width * count > end - p) throw Damaged("values are cut short");
                var value = new byte[width];
                for (int i = 0; i < count; i++)
                {
                    for (int b = 0; b < width; b++) value[b] = data[p + b * count + i];
                    output[i] = Json(leaf, value);
                }
                return;
            }
            default:
                throw Unsupported(Feature(encoding));
        }
    }

    static void Plain(Leaf leaf, byte[] data, int p, int end, int count, string[] output)
    {
        if (leaf.Type == BOOLEAN)
        {
            if ((count + 7L) / 8 > end - p) throw Damaged("values are cut short");
            for (int i = 0; i < count; i++) output[i] = ((data[p + i / 8] >> (i % 8)) & 1) != 0 ? "true" : "false";
            return;
        }
        if (leaf.Type == BYTE_ARRAY)
        {
            for (int i = 0; i < count; i++)
            {
                if (4 > end - p) throw Damaged("values are cut short");
                long length = BinaryPrimitives.ReadUInt32LittleEndian(data.AsSpan(p));
                if (length > end - p - 4) throw Damaged("values are cut short");
                output[i] = Json(leaf, data.AsSpan(p + 4, (int)length));
                p += 4 + (int)length;
            }
            return;
        }
        int width = Width(leaf);
        if ((long)width * count > end - p) throw Damaged("values are cut short");
        for (int i = 0; i < count; i++) output[i] = Json(leaf, data.AsSpan(p + i * width, width));
    }

    // DELTA_BINARY_PACKED: a header, the first value, then blocks of a minimum delta, one bit width per miniblock and the
    // miniblocks, each packed to its full size. 32-bit values wrap around as 32-bit integers do.
    static long[] DeltaBinary(byte[] data, ref int p, int end, int expected, bool is32)
    {
        var span = data.AsSpan(0, end);
        ulong blockSize = Varint(span, ref p), miniblocks = Varint(span, ref p), total = Varint(span, ref p);
        long first = Zigzag(Varint(span, ref p));
        if (blockSize == 0 || blockSize % 128 != 0 || blockSize > 1 << 20 || miniblocks == 0 || blockSize % miniblocks != 0 || blockSize / miniblocks % 32 != 0)
            throw Damaged("a delta-encoded block has an invalid size");
        if (total != (ulong)expected) throw Damaged("a delta-encoded run does not hold the values its page says");
        var result = new long[expected];
        if (expected == 0) return result;
        result[0] = is32 ? (int)first : first;
        int perMiniblock = (int)(blockSize / miniblocks), filled = 1;
        while (filled < expected)
        {
            long minDelta = Zigzag(Varint(span, ref p));
            if ((long)miniblocks > end - p) throw Damaged("a delta-encoded block is cut short");
            int widths = p; p += (int)miniblocks;
            for (int m = 0; m < (int)miniblocks && filled < expected; m++)
            {
                int width = data[widths + m];
                if (width > (is32 ? 32 : 64)) throw Damaged("a delta-encoded miniblock is too wide");
                long bytes = (long)perMiniblock * width / 8;
                if (bytes > end - p) throw Damaged("a delta-encoded miniblock is cut short");
                var block = span.Slice(p, (int)bytes);
                for (int i = 0; i < perMiniblock && filled < expected; i++)
                {
                    ulong delta = Bits(block, (long)i * width, width);
                    long value = unchecked((long)((ulong)result[filled - 1] + (ulong)minDelta + delta));
                    result[filled++] = is32 ? (int)value : value;
                }
                p += (int)bytes;
            }
        }
        return result;
    }

    // ------------------------------------------------------------------------------------------------ values as JSON

    static readonly CultureInfo Invariant = CultureInfo.InvariantCulture;

    /// <summary>One value, in its PLAIN little-endian bytes, as JSON text.</summary>
    static string Json(Leaf leaf, ReadOnlySpan<byte> v)
    {
        switch (leaf.Type)
        {
            case BOOLEAN: return v[0] != 0 ? "true" : "false";
            case INT32:
            {
                int x = BinaryPrimitives.ReadInt32LittleEndian(v);
                return leaf.As switch
                {
                    AsDecimal => Str(DecimalText(new BigInteger(x), leaf.Scale)),
                    AsDate => x < FirstDay || x > LastDay ? x.ToString(Invariant) : Str(DateText(x)),
                    AsTime => TimeText(x, leaf.Digits),
                    AsUnsigned => ((uint)x).ToString(Invariant),
                    _ => x.ToString(Invariant),
                };
            }
            case INT64:
            {
                long x = BinaryPrimitives.ReadInt64LittleEndian(v);
                return leaf.As switch
                {
                    AsDecimal => Str(DecimalText(new BigInteger(x), leaf.Scale)),
                    AsTimestamp => Timestamp(x, leaf.Digits, leaf.Utc),
                    AsTime => TimeText(x, leaf.Digits),
                    AsUnsigned => ((ulong)x).ToString(Invariant),
                    _ => x.ToString(Invariant),
                };
            }
            case INT96:
            {
                // Nanoseconds of the day, then the Julian day number; 2440588 is 1970-01-01.
                long nanos = BinaryPrimitives.ReadInt64LittleEndian(v), perDay = 86_400_000_000_000;
                long days = BinaryPrimitives.ReadInt32LittleEndian(v[8..]) - 2440588L + FloorDiv(nanos, perDay);
                long rest = nanos - FloorDiv(nanos, perDay) * perDay;
                return days < FirstDay || days > LastDay ? "null" : Str(Clock(days, rest, 9, false));
            }
            case FLOAT: return Float(BinaryPrimitives.ReadSingleLittleEndian(v));
            case DOUBLE: return Double(BinaryPrimitives.ReadDoubleLittleEndian(v));
        }
        if (leaf.As == AsDecimal)
        {
            if (v.Length > MaxDecimalBytes) throw Damaged("a decimal value is wider than 32 bytes");
            return Str(DecimalText(new BigInteger(v, isUnsigned: false, isBigEndian: true), leaf.Scale));
        }
        if (leaf.As == AsString) return Str(Encoding.UTF8.GetString(v));
        if (leaf.As == AsUuid) { string hex = System.Convert.ToHexString(v).ToLowerInvariant(); return Str($"{hex[..8]}-{hex[8..12]}-{hex[12..16]}-{hex[16..20]}-{hex[20..]}"); }
        if (leaf.As == AsFloat16) return Float((float)BinaryPrimitives.ReadHalfLittleEndian(v));
        return Str(System.Convert.ToBase64String(v));
    }

    static long FloorDiv(long a, long b) { long q = a / b; return a % b < 0 ? q - 1 : q; }

    static long Power(int digits) { long p = 1; for (int i = 0; i < digits; i++) p *= 10; return p; }

    static string Timestamp(long x, int digits, bool utc)
    {
        long perDay = 86400 * Power(digits), days = FloorDiv(x, perDay);
        if (days < FirstDay || days > LastDay) return x.ToString(Invariant);
        return Str(Clock(days, x - days * perDay, digits, utc));
    }

    static string TimeText(long x, int digits)
    {
        long perSecond = Power(digits);
        if (x < 0 || x >= 86400 * perSecond) return x.ToString(Invariant);
        long seconds = x / perSecond;
        return Str($"{seconds / 3600:D2}:{seconds / 60 % 60:D2}:{seconds % 60:D2}.{(x % perSecond).ToString(Invariant).PadLeft(digits, '0')}");
    }

    static string Clock(long days, long rest, int digits, bool utc)
    {
        long perSecond = Power(digits), seconds = rest / perSecond;
        return $"{DateText(days)}T{seconds / 3600:D2}:{seconds / 60 % 60:D2}:{seconds % 60:D2}.{(rest % perSecond).ToString(Invariant).PadLeft(digits, '0')}{(utc ? "Z" : "")}";
    }

    // Days since 1970-01-01 to a proleptic Gregorian date (Howard Hinnant's civil_from_days).
    static string DateText(long z)
    {
        z += 719468;
        long era = (z >= 0 ? z : z - 146096) / 146097, doe = z - era * 146097;
        long yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365, doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        long mp = (5 * doy + 2) / 153, day = doy - (153 * mp + 2) / 5 + 1, month = mp < 10 ? mp + 3 : mp - 9;
        long year = yoe + era * 400 + (month <= 2 ? 1 : 0);
        return $"{year:D4}-{month:D2}-{day:D2}";
    }

    static string DecimalText(BigInteger unscaled, int scale)
    {
        string digits = BigInteger.Abs(unscaled).ToString(Invariant);
        if (scale > 0)
        {
            digits = digits.PadLeft(scale + 1, '0');
            digits = digits[..^scale] + "." + digits[^scale..];
        }
        return unscaled.Sign < 0 ? "-" + digits : digits;
    }

    static string Double(double x) =>
        double.IsNaN(x) ? "\"NaN\"" : double.IsPositiveInfinity(x) ? "\"Infinity\"" : double.IsNegativeInfinity(x) ? "\"-Infinity\""
        : x == 0 ? (double.IsNegative(x) ? "-0" : "0") : Shortest(x.ToString("R", Invariant));

    static string Float(float x) =>
        float.IsNaN(x) ? "\"NaN\"" : float.IsPositiveInfinity(x) ? "\"Infinity\"" : float.IsNegativeInfinity(x) ? "\"-Infinity\""
        : x == 0 ? (float.IsNegative(x) ? "-0" : "0") : Shortest(x.ToString("R", Invariant));

    /// <summary>
    /// Rewrites a shortest round-trip number (any notation) the way ECMAScript's Number::toString does: digits k, point
    /// position n; plain when -6 &lt; n &lt;= 21, otherwise d.ddde±x.
    /// </summary>
    static string Shortest(string text)
    {
        bool negative = text.StartsWith('-');
        if (negative) text = text[1..];
        int exponent = 0, e = text.IndexOfAny(['E', 'e']);
        if (e >= 0) { exponent = int.Parse(text[(e + 1)..], NumberStyles.AllowLeadingSign, Invariant); text = text[..e]; }
        int dot = text.IndexOf('.');
        string whole = dot < 0 ? text : text[..dot], fraction = dot < 0 ? "" : text[(dot + 1)..];
        string digits = whole + fraction; int n = whole.Length + exponent;
        while (digits.Length > 1 && digits[0] == '0') { digits = digits[1..]; n--; }
        digits = digits.TrimEnd('0');
        int k = digits.Length;
        string result;
        if (k <= n && n <= 21) result = digits + new string('0', n - k);
        else if (0 < n && n <= 21) result = digits[..n] + "." + digits[n..];
        else if (-6 < n && n <= 0) result = "0." + new string('0', -n) + digits;
        else result = (k == 1 ? digits : digits[..1] + "." + digits[1..]) + "e" + (n - 1 < 0 ? "-" : "+") + Math.Abs(n - 1).ToString(Invariant);
        return negative ? "-" + result : result;
    }

    /// <summary>A JSON string: quote, backslash and control characters escaped, everything else as it is.</summary>
    static string Str(string s)
    {
        var b = new StringBuilder(s.Length + 2).Append('"');
        foreach (char c in s)
        {
            switch (c)
            {
                case '"': b.Append("\\\""); break;
                case '\\': b.Append("\\\\"); break;
                case '\b': b.Append("\\b"); break;
                case '\f': b.Append("\\f"); break;
                case '\n': b.Append("\\n"); break;
                case '\r': b.Append("\\r"); break;
                case '\t': b.Append("\\t"); break;
                default:
                    if (c < 0x20) b.Append("\\u00").Append(((int)c).ToString("x2", Invariant)); else b.Append(c);
                    break;
            }
        }
        return b.Append('"').ToString();
    }

    static string Key(string name) => Str(name);

    // ------------------------------------------------------------------------------------------------ Thrift metadata

    static long? Int(Dictionary<int, object> s, int id) => s.TryGetValue(id, out var v) ? v as long? ?? throw Damaged("its metadata has a field of the wrong type") : null;
    static int? Int32(Dictionary<int, object> s, int id) => Int(s, id) is { } v ? v is >= int.MinValue and <= int.MaxValue ? (int)v : throw Damaged("its metadata has a number out of range") : null;
    static bool? Bool(Dictionary<int, object> s, int id) => s.TryGetValue(id, out var v) ? v as bool? ?? throw Damaged("its metadata has a field of the wrong type") : null;
    static byte[]? Bytes(Dictionary<int, object> s, int id) => s.TryGetValue(id, out var v) ? v as byte[] ?? throw Damaged("its metadata has a field of the wrong type") : null;
    static List<object>? List(Dictionary<int, object> s, int id) => s.TryGetValue(id, out var v) ? v as List<object> ?? throw Damaged("its metadata has a field of the wrong type") : null;
    static Dictionary<int, object>? Struct(Dictionary<int, object> s, int id) => s.TryGetValue(id, out var v) ? v as Dictionary<int, object> ?? throw Damaged("its metadata has a field of the wrong type") : null;

    sealed class CompactEnd : Exception;

    /// <summary>
    /// Thrift's compact protocol, read without a schema: a structure is a map from field id to value; integers are long,
    /// binary is byte[], lists and sets are List&lt;object&gt;, maps are a list of keys and values.
    /// </summary>
    sealed class Compact(byte[] data)
    {
        int pos;
        public int Position => pos;

        byte Next() => pos < data.Length ? data[pos++] : throw new CompactEnd();

        ulong Varint()
        {
            ulong value = 0;
            for (int i = 0; i < 10; i++)
            {
                byte b = Next();
                value |= (ulong)(b & 0x7F) << (7 * i);
                if ((b & 0x80) == 0) return value;
            }
            throw Damaged("a number in its metadata is too long");
        }

        long Zigzag() => ParquetReader.Zigzag(Varint());

        public Dictionary<int, object> Struct(int depth)
        {
            if (depth > MaxDepth) throw Damaged("its metadata is nested too deeply");
            var fields = new Dictionary<int, object>(); int last = 0;
            while (true)
            {
                byte header = Next();
                if (header == 0) return fields;
                int type = header & 0x0F, delta = header >> 4;
                if (delta == 0) { long id = Zigzag(); if (id is < short.MinValue or > short.MaxValue) throw Damaged("its metadata has a field id out of range"); last = (int)id; }
                else last += delta;
                fields[last] = type == 1 ? true : type == 2 ? false : Value(type, depth);
            }
        }

        object Value(int type, int depth)
        {
            switch (type)
            {
                case 3: return (long)(sbyte)Next();
                case 4 or 5 or 6: return Zigzag();
                case 7: { if (8 > data.Length - pos) throw new CompactEnd(); double d = BinaryPrimitives.ReadDoubleLittleEndian(data.AsSpan(pos)); pos += 8; return d; }
                case 8:
                {
                    ulong n = Varint();
                    if (n > (ulong)(data.Length - pos)) throw new CompactEnd();
                    var bytes = data.AsSpan(pos, (int)n).ToArray(); pos += (int)n;
                    return bytes;
                }
                case 9 or 10:
                {
                    if (depth >= MaxDepth) throw Damaged("its metadata is nested too deeply");
                    byte header = Next(); ulong n = (ulong)(header >> 4); int element = header & 0x0F;
                    if (n == 15) n = Varint();
                    // Every element takes at least one byte, so a longer list cannot fit.
                    if (n > (ulong)(data.Length - pos)) throw new CompactEnd();
                    var list = new List<object>((int)n);
                    for (ulong i = 0; i < n; i++) list.Add(Element(element, depth + 1));
                    return list;
                }
                case 11:
                {
                    if (depth >= MaxDepth) throw Damaged("its metadata is nested too deeply");
                    ulong n = Varint();
                    var list = new List<object>();
                    if (n == 0) return list;
                    if (n > (ulong)(data.Length - pos)) throw new CompactEnd();
                    byte types = Next();
                    for (ulong i = 0; i < n; i++) { list.Add(Element(types >> 4, depth + 1)); list.Add(Element(types & 0x0F, depth + 1)); }
                    return list;
                }
                case 12: return Struct(depth + 1);
                default: throw Damaged("its metadata has a value of unknown type");
            }
        }

        // Inside lists and maps a boolean is one byte, 1 for true.
        object Element(int type, int depth) => type is 1 or 2 ? Next() == 1 : Value(type, depth);
    }
}
