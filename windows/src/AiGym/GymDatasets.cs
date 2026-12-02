using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace AiGym;

/// <summary>weight is optional and only valid on assistant messages: 0 keeps the reply as context without learning from it.</summary>
public sealed record GymMessage(string role, string content, [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] int? weight = null);
/// <summary>origin is optional: "generated" marks a row a model wrote. Both optional members are omitted when absent, so older datasets hash as before.</summary>
public sealed record GymExample(string entity, GymMessage[] messages, [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? origin = null);
/// <summary>HeldOut is optional: the entities a held-out file of the user's own supplied. When present it replaces the 80/20 split; absent, it is not written.</summary>
public sealed record GymDataset(Guid Id, string Name, DateTimeOffset Imported, string SourceHash, GymExample[] Examples, string ContentHash = "",
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string[]? HeldOut = null);
public sealed record SkippedDataset(string File, string Reason);
public static class GymFiles
{
    public static void Atomic<T>(string path, T value)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var temp=path+"."+Guid.NewGuid()+".tmp";
        try { using(var stream=File.Create(temp))JsonSerializer.Serialize(stream,value,Indented); File.Move(temp,path,true); }
        finally { if(File.Exists(temp))File.Delete(temp); }
    }
    static readonly JsonSerializerOptions Indented=new(){WriteIndented=true};
    /// <summary>The hash of a value's compact JSON, written straight into the hash so a large dataset is never held as one string.</summary>
    public static string HashJson<T>(T value)
    {
        using var sha=SHA256.Create();
        using(var stream=new CryptoStream(Stream.Null,sha,CryptoStreamMode.Write))JsonSerializer.Serialize(stream,value);
        return Convert.ToHexString(sha.Hash!);
    }
    public static string HashFile(string path){using var stream=File.OpenRead(path);return Convert.ToHexString(SHA256.HashData(stream));}
    /// <summary>The text between line feeds, one line at a time. When a hash is given it receives the whole text as UTF-8.</summary>
    public static IEnumerable<string> Lines(TextReader reader,IncrementalHash? hash=null)
    {
        var buffer=new char[1<<16];var line=new StringBuilder();var encoder=new UTF8Encoding(false).GetEncoder();var bytes=new byte[Encoding.UTF8.GetMaxByteCount(buffer.Length+1)];
        for(int count;(count=reader.Read(buffer,0,buffer.Length))>0;)
        {
            if(hash!=null)hash.AppendData(bytes,0,encoder.GetBytes(buffer,0,count,bytes,0,false));
            int start=0;
            for(int i;start<count&&(i=Array.IndexOf(buffer,'\n',start,count-start))>=0;start=i+1)
            {
                line.Append(buffer,start,i-start);yield return line.ToString();line.Clear();
            }
            line.Append(buffer,start,count-start);
        }
        if(hash!=null)hash.AppendData(bytes,0,encoder.GetBytes(buffer,0,0,bytes,0,true));
        yield return line.ToString();
    }
    public static string Hash(string text)=>Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(text)));
}
/// <summary>Refuses work that this computer's free memory or disk cannot hold, with a reason, instead of running out part way.</summary>
public static class Capacity
{
    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
    struct MemoryStatus { public uint Length,Load; public ulong TotalPhysical,FreePhysical,TotalCommit,FreeCommit,TotalVirtual,FreeVirtual,FreeExtended; }
    [System.Runtime.InteropServices.DllImport("kernel32.dll")] static extern bool GlobalMemoryStatusEx(ref MemoryStatus status);
    /// <summary>Left free for the rest of the computer.</summary>
    public const long Reserve=512L<<20;
    /// <summary>Memory needed to open and map a text file, and to load a saved dataset, as multiples of the file's size.</summary>
    public const int OpenFactor=7,LoadFactor=3;
    /// <summary>Free memory in bytes. Replaceable by the checks.</summary>
    public static Func<long> Free {get;set;}=ReadFree;
    public static long ReadFree()
    {
        if(!OperatingSystem.IsWindows())return long.MaxValue;
        var status=new MemoryStatus{Length=(uint)System.Runtime.InteropServices.Marshal.SizeOf<MemoryStatus>()};
        return GlobalMemoryStatusEx(ref status)?(long)Math.Min(status.FreePhysical,status.FreeCommit):long.MaxValue;
    }
    public static string Size(long bytes)=>bytes>=1L<<30?string.Create(System.Globalization.CultureInfo.InvariantCulture,$"{bytes/(double)(1L<<30):0.0} GB"):$"{Math.Max(0,bytes>>20)} MB";
    /// <summary>Before starting: the estimate must fit in free memory with the reserve left over.</summary>
    public static void Require(string what,long bytes)
    {
        long free=Free();
        if(free-Reserve>=bytes)return;
        throw new InvalidDataException($"{what} needs about {Size(bytes)} of memory, and {Size(Math.Max(0,free-Reserve))} is available. Close other apps, stop a running model, or split the file.");
    }
    /// <summary>During long work: stops while there is still memory to say so.</summary>
    public static void Guard(string what)
    {
        if(Free()>=Reserve/2)return;
        GC.Collect();
        if(Free()>=Reserve/2)return;
        throw new InvalidDataException($"{what} was stopped because this computer is almost out of memory. Close other apps, stop a running model, or use a smaller file.");
    }
    public static void RequireDisk(string folder,long bytes)
    {
        long free;
        try { free=new DriveInfo(Path.GetPathRoot(Path.GetFullPath(folder))!).AvailableFreeSpace; }
        catch(Exception error) when(error is ArgumentException or IOException or UnauthorizedAccessException) { return; }
        if(free<bytes)throw new IOException($"This needs about {Size(bytes)} of disk space, and {Size(free)} is free. Nothing was saved.");
    }
}
public static class GymDatasets
{
    public const int MaxExamples=1000000;
    public const long MaxSourceBytes=1L<<30,MaxSavedBytes=2L<<30;
    // Pages list datasets often. A file that has not changed since it was verified is not read again while something still holds it.
    static readonly System.Collections.Concurrent.ConcurrentDictionary<string,(long Length,DateTime Written,WeakReference<GymDataset> Data)> verified=new(StringComparer.OrdinalIgnoreCase);
    public static GymDataset Import(string path)
    {
        long length=new FileInfo(path).Length;
        if(length>MaxSourceBytes)throw new InvalidDataException("Dataset exceeds 1 GiB.");
        Capacity.Require(Path.GetFileName(path),length*Capacity.LoadFactor);
        var examples=new List<GymExample>();int number=0;
        using var hash=IncrementalHash.CreateHash(HashAlgorithmName.SHA256);using var reader=new StreamReader(path);
        foreach(var line in GymFiles.Lines(reader,hash))
        {
            if((++number&8191)==0)Capacity.Guard("Reading "+Path.GetFileName(path));
            if(string.IsNullOrWhiteSpace(line))continue;
            if(examples.Count>=MaxExamples)throw new InvalidDataException("Use at most 1,000,000 examples.");
            GymExample row;
            try { row=JsonSerializer.Deserialize<GymExample>(line)??throw new InvalidDataException("Empty example."); }
            // A raw parser message ("'M' is an invalid start of a value") does not tell the user which file or line is wrong.
            catch(JsonException error) { throw new InvalidDataException($"Row {examples.Count+1} of {Path.GetFileName(path)} is not valid JSON. Choose a JSONL file with one conversation per line. ({error.Message})",error); }
            if(string.IsNullOrWhiteSpace(row.entity)||row.entity.Length>500||row.messages is not {Length:>1 and <=64}||row.messages.Any(m=>m is null)||row.messages[^1].role!="assistant"||!row.messages.Any(m=>m.role=="user")||row.messages.Any(m=>m.role is not ("system" or "user" or "assistant")||string.IsNullOrWhiteSpace(m.content)||m.content.Length>32000||m.weight is not (null or 0 or 1)||m.weight is not null&&m.role!="assistant")||!row.messages.Any(m=>m.role=="assistant"&&m.weight!=0)||row.origin is not (null or "generated"))
                throw new InvalidDataException($"Invalid example at row {examples.Count+1}. Each needs an entity and bounded user/assistant messages, ending with assistant, with at least one assistant reply to learn from.");
            examples.Add(row);
        }
        if(examples.Count<2||examples.Select(x=>x.entity).Distinct(StringComparer.Ordinal).Count()<2)throw new InvalidDataException("Use at least two examples from distinct entities.");
        var rows=examples.ToArray();
        var dataset=new GymDataset(Guid.NewGuid(),Path.GetFileNameWithoutExtension(path),DateTimeOffset.UtcNow,Convert.ToHexString(hash.GetHashAndReset()),rows,GymFiles.HashJson(rows));
        return dataset;
    }
    public static void Validate(GymDataset dataset)
    {
        if(dataset.Id==Guid.Empty||dataset.Name is null||dataset.SourceHash is null||dataset.Examples is not {Length:>=2 and <=MaxExamples}||dataset.Examples.Any(x=>x?.entity is null||x.messages is null||x.messages.Any(m=>m?.role is null||m.content is null))||dataset.ContentHash!=GymFiles.HashJson(dataset.Examples))throw new InvalidDataException("Saved dataset content changed or is invalid. Re-import the reviewed source.");
        if(dataset.HeldOut is { } held)
        {
            var entities=dataset.Examples.Select(x=>x.entity).ToHashSet(StringComparer.Ordinal);
            if(held.Length==0||held.Any(x=>x is null||!entities.Contains(x))||held.Distinct(StringComparer.Ordinal).Count()!=held.Length||held.Length>=entities.Count)
                throw new InvalidDataException("The saved dataset's held-out list does not match its conversations. Re-import the reviewed source.");
        }
    }
    public static void Save(string root,GymDataset dataset)
    {
        Validate(dataset);
        var path=Path.Combine(root,"datasets",dataset.Id+".json");
        GymFiles.Atomic(path,dataset);
        if(new FileInfo(path).Length>MaxSavedBytes){File.Delete(path);throw new InvalidDataException("The saved dataset would exceed its 2 GiB size bound. Keep fewer conversations.");}
        Remember(path,dataset);
    }
    static void Remember(string path,GymDataset dataset){var info=new FileInfo(path);verified[path]=(info.Length,info.LastWriteTimeUtc,new(dataset));}
    /// <summary>Valid saved datasets. Files that cannot be read are skipped and stay on disk; see <see cref="Load"/>.</summary>
    public static IEnumerable<GymDataset> List(string root)=>Load(root).Datasets;
    /// <summary>Reads every saved dataset. One unreadable file never hides the others: it is left untouched and reported with its reason.</summary>
    public static (GymDataset[] Datasets,SkippedDataset[] Skipped) Load(string root)
    {
        var folder=Path.Combine(root,"datasets");if(!Directory.Exists(folder))return([],[]);
        var datasets=new List<GymDataset>();var skipped=new List<SkippedDataset>();
        foreach(var file in Directory.EnumerateFiles(folder,"*.json"))
        {
            try
            {
                var info=new FileInfo(file);
                if(info.Length>MaxSavedBytes)throw new InvalidDataException("Saved dataset exceeds its 2 GiB size bound.");
                if(verified.TryGetValue(file,out var known)&&known.Length==info.Length&&known.Written==info.LastWriteTimeUtc&&known.Data.TryGetTarget(out var held)){datasets.Add(held);continue;}
                Capacity.Require("This dataset",info.Length*Capacity.LoadFactor);
                GymDataset dataset;
                using(var stream=File.OpenRead(file))dataset=JsonSerializer.Deserialize<GymDataset>(stream)??throw new InvalidDataException("The file holds no dataset.");
                Validate(dataset);Remember(file,dataset);datasets.Add(dataset);
            }
            catch(Exception error) when(error is IOException or UnauthorizedAccessException or JsonException or InvalidDataException or OutOfMemoryException)
            {
                skipped.Add(new(Path.GetFileName(file),error.Message));
            }
        }
        return(datasets.ToArray(),skipped.ToArray());
    }
    /// <summary>The held-out entities: the dataset's own list when it has one, otherwise the first ceil(20%) by entity hash.</summary>
    public static HashSet<string> HeldOut(GymDataset data)=>data.HeldOut is { } own?own.ToHashSet(StringComparer.Ordinal):data.Examples.Select(x=>x.entity).Distinct(StringComparer.Ordinal).OrderBy(GymFiles.Hash,StringComparer.Ordinal).Take(Math.Max(1,(int)Math.Ceiling(data.Examples.Select(x=>x.entity).Distinct(StringComparer.Ordinal).Count()*.2))).ToHashSet(StringComparer.Ordinal);
    /// <summary>The exact text of train.jsonl or evaluation.jsonl: compact {"messages":[...]} rows in dataset order, each followed by LF.</summary>
    public static string BundleLines(GymDataset data,HashSet<string> held,bool evaluation)=>string.Concat(BundleRows(data,held,evaluation));
    static IEnumerable<string> BundleRows(GymDataset data,HashSet<string> held,bool evaluation)=>data.Examples.Where(x=>held.Contains(x.entity)==evaluation).Select(x=>JsonSerializer.Serialize(new{messages=x.messages})+"\n");
    public static void Export(GymDataset data,string destination)
    {
        Validate(data);
        destination=Path.GetFullPath(destination);
        if(Directory.Exists(destination)||File.Exists(destination))throw new IOException("Export needs a new folder; existing bundles are preserved.");
        var parent=Path.GetDirectoryName(destination)!;Directory.CreateDirectory(parent);
        var stage=Path.Combine(parent,".aigym-"+Guid.NewGuid());Directory.CreateDirectory(stage);
        try
        {
            var held=HeldOut(data);
            // One conversation per line, each ending in LF on every platform, so bundles hash the same wherever they are exported.
            foreach(var split in new[]{"train","evaluation"}){
                using var writer=new StreamWriter(Path.Combine(stage,split+".jsonl"),false,new UTF8Encoding(false));
                foreach(var row in BundleRows(data,held,split=="evaluation"))writer.Write(row);
            }
            GymFiles.Atomic(Path.Combine(stage,"manifest.json"),new{Version=1,Kind="ai-gym-training-handoff",data.Id,data.Name,data.SourceHash,CreatedUtc=DateTimeOffset.UtcNow,SplitPolicy=data.HeldOut is null?"Exact entity SHA-256 order; first ceil(20%) held out. Semantic duplicates require review.":"The entities of a held-out file the user supplied. Semantic duplicates require review.",Examples=data.Examples.Select(x=>new{EntityHash=GymFiles.Hash(x.entity),Split=held.Contains(x.entity)?"evaluation":"train"}),Files=new{TrainSha256=GymFiles.HashFile(Path.Combine(stage,"train.jsonl")),EvaluationSha256=GymFiles.HashFile(Path.Combine(stage,"evaluation.jsonl"))}});
            Directory.Move(stage,destination);
        }
        finally { if(Directory.Exists(stage))Directory.Delete(stage,true); }
    }
}
