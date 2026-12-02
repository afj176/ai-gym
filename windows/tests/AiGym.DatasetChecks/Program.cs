using System.Text.Json;
using AiGym;

var root=Path.Combine(args.Length>0?Path.GetFullPath(args[0]):Path.GetTempPath(),"aigym-dataset-checks-"+Guid.NewGuid());Directory.CreateDirectory(root);
int checks=0;
void Check(bool value,string name){if(!value)throw new Exception(name);Console.WriteLine("PASS "+name);checks++;}
void Reject(Action action,string name){try{action();}catch(Exception e)when(e is InvalidDataException or IOException){Check(true,name);return;}throw new Exception("Expected rejection: "+name);}
try
{
    var source=Path.Combine(root,"examples.jsonl");
    var rows=Enumerable.Range(0,12).Select(i=>new GymExample("entity-"+(i/2),[new("user","Question "+i),new("assistant","Answer "+i)])).ToArray();
    File.WriteAllLines(source,rows.Select(x=>JsonSerializer.Serialize(x)));
    var data=GymDatasets.Import(source);GymDatasets.Save(root,data);
    Check(GymDatasets.List(root).Single().SourceHash==data.SourceHash,"saved dataset retains source identity");
    var held=GymDatasets.HeldOut(data);Check(held.Count==2,"ceil 20 percent split uses distinct entities");
    Check(GymDatasets.HeldOut(data with{Examples=rows.Reverse().ToArray()}).SetEquals(held),"split is independent of row order");
    var bundle=Path.Combine(root,"bundle");GymDatasets.Export(data,bundle);
    using var manifest=JsonDocument.Parse(File.ReadAllText(Path.Combine(bundle,"manifest.json")));
    var m=manifest.RootElement;var provenance=m.GetProperty("Examples").EnumerateArray().ToArray();
    var train=provenance.Where(x=>x.GetProperty("Split").GetString()=="train").Select(x=>x.GetProperty("EntityHash").GetString()).ToHashSet();
    var eval=provenance.Where(x=>x.GetProperty("Split").GetString()=="evaluation").Select(x=>x.GetProperty("EntityHash").GetString()).ToHashSet();
    Check(!train.Overlaps(eval),"entity identities never cross train/evaluation boundary");
    Check(File.ReadAllLines(Path.Combine(bundle,"train.jsonl")).Length==8&&File.ReadAllLines(Path.Combine(bundle,"evaluation.jsonl")).Length==4,"all examples retained in correct split");
    Check(m.GetProperty("Files").GetProperty("TrainSha256").GetString()==GymFiles.Hash(File.ReadAllText(Path.Combine(bundle,"train.jsonl"))),"manifest binds exact training bytes");
    Check(m.GetProperty("Files").GetProperty("EvaluationSha256").GetString()==GymFiles.Hash(File.ReadAllText(Path.Combine(bundle,"evaluation.jsonl"))),"manifest binds exact evaluation bytes");
    Reject(()=>GymDatasets.Export(data,bundle),"existing bundle cannot be overwritten");
    File.WriteAllText(source,JsonSerializer.Serialize(rows[0]));Reject(()=>GymDatasets.Import(source),"single entity cannot become training bundle");
    File.WriteAllLines(source,[JsonSerializer.Serialize(new{entity="a",messages=new[]{new{role="user",content="Q"}}}),JsonSerializer.Serialize(rows[2])]);Reject(()=>GymDatasets.Import(source),"missing assistant target rejected");
    File.WriteAllText(source,"null\nnull");Reject(()=>GymDatasets.Import(source),"null records rejected");
    File.WriteAllText(source,"{\"entity\":\"a\",\"messages\":[null,null]}\n");Reject(()=>GymDatasets.Import(source),"null messages rejected without a null dereference");
    var altered=data with{Examples=rows.Select((x,i)=>i==0?x with{messages=[new("user","changed"),new("assistant","changed")]}:x).ToArray()};
    Reject(()=>GymDatasets.Save(root,altered),"changed saved content cannot retain the old integrity hash");
    Check(!Directory.EnumerateDirectories(root,".aigym-*").Any(),"export staging cleaned");
    Check(JsonSerializer.Serialize(rows[0])=="{\"entity\":\"entity-0\",\"messages\":[{\"role\":\"user\",\"content\":\"Question 0\"},{\"role\":\"assistant\",\"content\":\"Answer 0\"}]}","absent weight and origin are not written, so older datasets keep their hashes");
    var weighted=Path.Combine(root,"weighted.jsonl");
    File.WriteAllLines(weighted,[JsonSerializer.Serialize(new GymExample("a",[new("user","Q"),new("assistant","Rude",0),new("user","Again"),new("assistant","Kind",1)],"generated")),JsonSerializer.Serialize(rows[2])]);
    var kept=GymDatasets.Import(weighted);GymDatasets.Save(root,kept);var reread=GymDatasets.List(root).Single(x=>x.Id==kept.Id);
    Check(reread.Examples[0].messages[1].weight==0&&reread.Examples[0].messages[3].weight==1&&reread.Examples[0].origin=="generated"&&reread.Examples[1].origin is null,"weight and origin survive import, save and load");
    Check(GymDatasets.BundleLines(kept,[],false).Contains("\"content\":\"Rude\",\"weight\":0")&&!GymDatasets.BundleLines(kept,[],false).Contains("origin"),"bundle rows carry weight but not origin");
    File.WriteAllLines(weighted,[JsonSerializer.Serialize(new GymExample("a",[new("user","Q"),new("assistant","A",0)])),JsonSerializer.Serialize(rows[2])]);Reject(()=>GymDatasets.Import(weighted),"a conversation with no reply to learn from is rejected");
    File.WriteAllLines(weighted,[JsonSerializer.Serialize(new GymExample("a",[new("user","Q",1),new("assistant","A")])),JsonSerializer.Serialize(rows[2])]);Reject(()=>GymDatasets.Import(weighted),"weight on a user message is rejected");
    var broken=Path.Combine(root,"datasets","broken.json");File.WriteAllText(broken,"{ not json");
    var tampered=Path.Combine(root,"datasets","tampered.json");File.WriteAllText(tampered,JsonSerializer.Serialize(altered));
    var loaded=GymDatasets.Load(root);
    Check(loaded.Datasets.Single(x=>x.Id!=kept.Id).Id==data.Id&&loaded.Skipped.Select(x=>x.File).Order().SequenceEqual(["broken.json","tampered.json"])&&loaded.Skipped.All(x=>x.Reason.Length>0),"unreadable dataset files are skipped with a reason, not hiding valid ones");
    Check(File.Exists(broken)&&File.Exists(tampered),"skipped dataset files stay on disk");
    var lengths=new TokenLengths([10,40,20,30,5000,25,15,35,45,50]);
    Check(lengths.Median==35&&lengths.Percentile95==5000&&lengths.Longest==5000&&lengths.Over(2048)==1&&lengths.Histogram(4).Sum()==10&&lengths.Histogram(4)[3]==1,"token length median, 95th percentile, longest and over-limit count");
    try{await DatasetTokens.Count("",Path.Combine(root,"x.py"),root,[],default);throw new Exception("Expected rejection: no python");}catch(InvalidOperationException e){Check(e.Message.Contains("Training lab"),"counting tokens without Python explains where to set it up");}
    var sources=Path.Combine(root,"sources");Directory.CreateDirectory(sources);SourceChecks.Run(sources,Check);
    var parquetRoot=Path.Combine(root,"parquet");Directory.CreateDirectory(parquetRoot);ParquetChecks.Run(parquetRoot,Check);
    var hubRoot=Path.Combine(root,"hub");Directory.CreateDirectory(hubRoot);HubChecks.Run(hubRoot,Check);
    var kaggleRoot=Path.Combine(root,"kaggle");Directory.CreateDirectory(kaggleRoot);KaggleChecks.Run(kaggleRoot,Check);
    var enrichRoot=Path.Combine(root,"enrich");Directory.CreateDirectory(enrichRoot);EnrichChecks.Run(enrichRoot,Check);
    Console.WriteLine($"{checks} dataset checks passed");
}
finally { Directory.Delete(root,true); }
