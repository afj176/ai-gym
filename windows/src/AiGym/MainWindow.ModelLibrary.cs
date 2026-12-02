using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.Windows.Storage.Pickers;

namespace AiGym;

public sealed partial class MainWindow
{
    readonly ModelServing modelServing = new();
    Action? refreshModelLibrary;
    Action? refreshAiConnectionList;
    Action<Guid>? selectManagedAiConnection;


    FrameworkElement BuildModelLibrary()
    {
        ModelLibrarySettings DiscoveredSettings()
        {
            var runtime = RuntimeDiscovery.Find();
            return new([], RuntimeDiscovery.ExplicitLlamaServer(), runtime.Python);
        }
        ModelLibrarySettings NormalizeRuntimePaths(ModelLibrarySettings selected) => selected with
        {
            LlamaServer = selected.LlamaServer ?? "",
            Python = selected.Python ?? "",
            QuantizedPython = string.IsNullOrEmpty(selected.QuantizedPython) && QuantizedRuntime.IsPrepared
                ? QuantizedRuntime.ManagedPython : selected.QuantizedPython ?? ""
        };
        ModelLibrarySettings settings; bool readable = true;
        try { settings = ModelLibrarySettings.ReadSaved(Path.Combine(Store.Root,"model-library.json")) ?? DiscoveredSettings();
            if(settings.Locations==null || settings.Locations.Count>30 || settings.Locations.Any(x=>x==null || string.IsNullOrWhiteSpace(x.Path) || !Path.IsPathFullyQualified(x.Path))) throw new InvalidDataException("Invalid model location settings.");
            settings=NormalizeRuntimePaths(settings);
        }
        catch { settings = new([],"",""); readable = false; }
        Action? refreshRuntimeInventory=null;Action<bool>? runtimeBusy=null,focusRuntimeInspector=null;Action<int>? selectRuntime=null;Button? setupCancel=null;
        var setupStages=StageRail("Inspect","Prepare","Validate");
        var setupProgress=BrandControl(new ProgressBar{Height=4,IsIndeterminate=true,Visibility=Visibility.Collapsed});
        GpuSample? gpuSample=null, vulkanSample=null;
        var memoryProfiles=new Dictionary<string,ModelMemoryProfile>(StringComparer.OrdinalIgnoreCase);
        var registeredDownloads=new Dictionary<Guid,LocalModel[]>();
        FrameworkElement? libraryTop=null;Grid? libraryLayout=null;
        var discovered = Array.Empty<LocalModel>(); CancellationTokenSource? scan = null; bool scanned = false;
        availableTrainingModels = () => discovered.Where(m => ModelAdapters.UsesPython(m) && m.AdapterPath == null &&
            !ModelAdapters.IsQuantized(m) && File.Exists(Path.Combine(m.Path, "config.json")));
        trainingPythonPath = () => settings.Python;
        modelScanBusy=()=>scan!=null;cancelModelScan=()=>scan?.Cancel();
        var title = Heading("Models",30);
        var caption = Muted("Find local model files, start one, and keep its saved connection. A saved connection is a configuration, not a running model.",14);
        var summary = Text("Ready to discover your local collection.",13);
        var activity = new InfoBar { IsOpen=true, IsClosable=true, Severity=InfoBarSeverity.Informational, Message="Scanning reads names, sizes and model metadata. It never downloads, moves or loads weights." };
        var search = new TextBox { PlaceholderText="Find a model or connection…", MinWidth=180, HorizontalAlignment=HorizontalAlignment.Stretch };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(search,"Search local models by name, format or folder");
        var resourceKind=new ComboBox{ItemsSource=new[]{"All resources","Local weights","Connections"},SelectedIndex=0,MinWidth=140};
        Accessible(resourceKind,"Filter resources by kind");
        var sort = new ComboBox { ItemsSource=new[]{"Suggested order","Name","Size · largest first","Size · smallest first"},SelectedIndex=0,MinWidth=150 };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(sort,"Sort model collection");
        var list = new ListView { SelectionMode=ListViewSelectionMode.Single, HorizontalContentAlignment=HorizontalAlignment.Stretch };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(list,"Local models and saved connections");
        var resourceTable=ColumnTable(list,("Resource","Title",2.1),("Kind","Kind",1.6),("State / observation","State",1.8));
        list.ItemTemplate=(DataTemplate)Microsoft.UI.Xaml.Markup.XamlReader.Load("<DataTemplate xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml'><Border BorderBrush='{ThemeResource GymBorderBrush}' BorderThickness='0,0,0,1'><Grid MinHeight='58' Padding='12,8' ColumnSpacing='12'><Grid.ColumnDefinitions><ColumnDefinition Width='2.1*'/><ColumnDefinition Width='1.6*'/><ColumnDefinition Width='1.8*'/></Grid.ColumnDefinitions><Grid ColumnSpacing='10'><Grid.ColumnDefinitions><ColumnDefinition Width='24'/><ColumnDefinition Width='*'/></Grid.ColumnDefinitions><SymbolIcon Symbol='{Binding Icon}' Width='20'/><StackPanel Grid.Column='1' VerticalAlignment='Center' Spacing='3'><TextBlock Text='{Binding Title}' FontSize='13' FontWeight='SemiBold' TextTrimming='CharacterEllipsis'/><TextBlock Text='{Binding Task}' FontSize='11' Foreground='{ThemeResource TextFillColorSecondaryBrush}' TextTrimming='CharacterEllipsis'/></StackPanel></Grid><StackPanel Grid.Column='1' VerticalAlignment='Center' Spacing='3'><TextBlock Text='{Binding Kind}' FontSize='12' TextTrimming='CharacterEllipsis'/><TextBlock Text='{Binding Facts}' FontSize='11' TextTrimming='CharacterEllipsis' Foreground='{ThemeResource TextFillColorSecondaryBrush}'/></StackPanel><TextBlock Grid.Column='2' Text='{Binding State}' VerticalAlignment='Center' FontSize='12' TextWrapping='Wrap' MaxLines='2' TextTrimming='CharacterEllipsis'/></Grid></Border></DataTemplate>");
        // Rows carry no action button: "Use in Compare" sits in the detail pane of the selected row.
        var modelTitle=Display(Text("Choose a model",23)); modelTitle.MaxLines=2;modelTitle.TextTrimming=TextTrimming.CharacterEllipsis; var modelFacts=Text("Your local collection will appear here after scanning.",14); var modelPath=new TextBox { Header="Stored on this computer",IsReadOnly=true,TextWrapping=TextWrapping.Wrap };
        var adapters = GraphicsAdapters.Detect();
        bool hasVulkan = GraphicsAdapters.VulkanAvailable;
        var computeChoices = new[] { "GPU · Automatic", "CPU" }.Concat(adapters.Length > 1 ? adapters.Select(adapter => adapter.Name) : []);
        var device = new ComboBox { Header = "Compute", ItemsSource = computeChoices.ToArray(),
            SelectedIndex = adapters.Length == 0 ? 1 : 0, HorizontalAlignment = HorizontalAlignment.Stretch };
        GraphicsAdapter? SelectedGpu() => adapters.ElementAtOrDefault(device.SelectedIndex >= 2 ? device.SelectedIndex - 2 : 0);
        string? RecommendedBuild(GraphicsAdapter? adapter, GpuSample? sample) => GraphicsAdapters.Recommend(adapter,
            adapter?.Nvidia == true ? GpuTelemetry.ForDevice(sample, adapter.Name)?.Adapters[0].Driver : null,
            hasVulkan, settings.ManagedCuda);
        GpuSample? SelectedGpuBudget()
        {
            var adapter = SelectedGpu();
            if (adapter == null) return null;
            var sample = RecommendedBuild(adapter, gpuSample) == ManagedLlamaRuntime.Vulkan ? vulkanSample : gpuSample;
            return GpuTelemetry.ForDevice(sample, adapter.Name);
        }
        LocalModel? startupModel = null;
        var contextChoices = new ContentControl { HorizontalContentAlignment = HorizontalAlignment.Stretch };
        var contextBasis = Muted("", 12);
        var modelMaximum = Label("", 13);
        var gpuMaximum = Label("", 13);
        var contextChoice = Stack(modelMaximum, gpuMaximum, Label("Serving context window", 13), contextChoices, contextBasis);
        var contextButtons = new List<(int Tokens, Microsoft.UI.Xaml.Controls.Primitives.ToggleButton Button)>();
        int selectedContext = 0;
        int? contextCap = null;
        string? contextPath = null;
        void SetContext(int tokens)
        {
            selectedContext = tokens;
            foreach (var (value, button) in contextButtons) button.IsChecked = value == selectedContext;
            UpdateFit();
        }
        void BuildContextChoices()
        {
            contextButtons.Clear();
            foreach (int tokens in ModelMemory.ContextChoices(contextCap))
            {
                string label = tokens switch
                {
                    0 => "Auto",
                    _ when tokens % 1048576 == 0 => $"{tokens / 1048576}M",
                    _ when tokens % 1024 == 0 => $"{tokens / 1024}K",
                    _ => tokens.ToString("N0")
                };
                var button = BrandControl(new Microsoft.UI.Xaml.Controls.Primitives.ToggleButton
                {
                    Content = label, MinWidth = 0, Padding = new Thickness(6, 4, 6, 4),
                    MinHeight = 29, HorizontalAlignment = HorizontalAlignment.Stretch, IsEnabled = startupModel == null
                });
                Accessible(button, tokens == 0 ? "Automatic context window" : $"{tokens:N0} context tokens");
                ToolTipService.SetToolTip(button, tokens == 0 ? "Use current free VRAM on GPU. CPU uses the default context." : $"{tokens:N0} tokens");
                contextButtons.Add((tokens, button));
                button.Checked += (_, _) => { if (tokens != selectedContext) SetContext(tokens); };
                button.Click += (_, _) => { if (tokens == selectedContext) button.IsChecked = true; };
            }
            contextChoices.Content = FlowGrid(48, contextButtons.Select(x => (FrameworkElement)x.Button).ToArray());
            SetContext(contextButtons.Any(x => x.Tokens == selectedContext) ? selectedContext : 0);
        }
        var fitTitle=Text("",15);fitTitle.FontWeight=Microsoft.UI.Text.FontWeights.SemiBold;
        var fitDetail=Text("",12);var fitBasis=Text("",12);
        Button? applyRecommendation=null,connectionEdit=null;FrameworkElement? fileOptions=null;
        var fitPanel=Stack(fitTitle,fitDetail);
        int startupStage=0;var startupStages=StageRail("Inspect","Load","Check","Ready");var startupDetail=Text("",12);var startupElapsed=Text("",11);var startupProgress=BrandControl(new ProgressBar{Height=4,Visibility=Visibility.Collapsed});var startupClock=new DispatcherTimer{Interval=TimeSpan.FromSeconds(1)};DateTimeOffset? startupAt=null;
        var startupCancel=Button("Cancel startup",(_,_)=>aiOperation?.Cancel());startupCancel.IsEnabled=false;
        Guid? startupChatProfile = null;
        var startupChat = Button("Use in Compare", (_, _) => { if (startupChatProfile is {} id && aiOperation == null) OpenModelInCompare(id); }, true); startupChat.Visibility = Visibility.Collapsed;
        startupDetail.MaxLines=2;startupDetail.TextTrimming=TextTrimming.CharacterEllipsis;startupDetail.RegisterPropertyChangedCallback(TextBlock.TextProperty,(_,_)=>ToolTipService.SetToolTip(startupDetail,startupDetail.Text));
        var startupBody=Stack(startupStages.View,startupDetail,startupProgress,Toolbar(startupElapsed,startupCancel,startupChat,Button("Open running models",(_,_)=>selectModelView?.Invoke(1))));startupBody.Spacing=5;
        var startupHud=CardFrame(startupBody);startupHud.Padding=new Thickness(8);startupHud.Visibility=Visibility.Collapsed;
        startupClock.Tick+=(_,_)=>{if(startupAt is {} at)startupElapsed.Text="Elapsed · "+(DateTimeOffset.UtcNow-at).ToString(@"mm\:ss");};Closed+=(_,_)=>startupClock.Stop();
        var launchDetail=Text("Models run only when you choose Start. Existing external servers are never stopped or adopted.",12);
        var selectedStatus=Text("",12);
        var selectedPurpose=Text("",15);
        var exactName=new TextBox { Header="Model name on disk",IsReadOnly=true,TextWrapping=TextWrapping.Wrap };
        var collectionStatus=Text("",12);
        // One Scope moment for the empty or filtered-out library.
        var noMatchesState=EmptyState("02-lean-left","No models match","Try a different name or capability, or clear your filters.");var noMatchesTitle=noMatchesState.Title;var noMatchesHelp=noMatchesState.Body;
        var clearFilters=Button("Clear filters",(_,_)=>{search.Text="";resourceKind.SelectedIndex=0;});
        var noMatchesActions=Row(clearFilters);noMatchesActions.HorizontalAlignment=HorizontalAlignment.Center;var noMatches=Stack(noMatchesState.View,noMatchesActions);
        var selectionHint=Stack(Heading("Find the right model for the job.",20),Muted("Choose a local language model for training, comparison and experiments.",14),Muted("1   Choose a model\n2   Start it and check its capability\n3   Use its saved connection in Compare models or Agent lab",13));
        var servingState=EmptyState("17-connect","Nothing running here yet","Choose a model from your collection, then start it. AI Gym checks its capability and saves a connection for Compare models and Agent lab.");var servingActions=Row();servingActions.HorizontalAlignment=HorizontalAlignment.Center;var servingEmpty=Stack(servingState.View,servingActions);
        FrameworkElement? servingControls=null;
        var scanProgress=BrandControl(new ProgressBar { IsIndeterminate=true,Visibility=Visibility.Collapsed,Height=3,HorizontalAlignment=HorizontalAlignment.Stretch });
        Button? cancelScan=null;
        // The first scan shows skeleton rows in the shape of the collection instead of an empty library.
        var scanSkeleton=CardFrame(Stack(Fluent.Skeleton(.3,.9,.75),Fluent.Skeleton(.38,.85,.7),Fluent.Skeleton(.26,.9,.6),Fluent.Skeleton(.34,.8,.72)));scanSkeleton.Visibility=Visibility.Collapsed;scanSkeleton.VerticalAlignment=VerticalAlignment.Top;
        ((StackPanel)scanSkeleton.Child).Spacing=22;
        void ScanPlaceholder(){bool empty=resourceTable.Visibility==Visibility.Collapsed,first=scan!=null&&discovered.Length==0&&empty;scanSkeleton.Visibility=first?Visibility.Visible:Visibility.Collapsed;noMatches.Visibility=empty&&!first?Visibility.Visible:Visibility.Collapsed;}
        DateTimeOffset? lastScan=null;
        var llama=new TextBox { Header="llama-server.exe · for GGUF chat",Text=settings.LlamaServer,IsReadOnly=true };
        var python=new TextBox { Header="Python with PyTorch + Transformers",Text=settings.Python,IsReadOnly=true };
        var quantizedPython=new TextBox {Header="Quantized text runtime",Text=settings.QuantizedPython,IsReadOnly=true};
        Expander? quantizedSetup=null;
        var quantizedStatus=Text("Set up once, then start GPTQ and AWQ models from your library.",13);
        var selectedRuntime=Text("",12);
        var running=new ListView { SelectionMode=ListViewSelectionMode.Single,MaxHeight=340 };
        running.HorizontalContentAlignment=HorizontalAlignment.Stretch;
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(running,"Models running in AI Gym");
        running.ItemTemplate=(DataTemplate)Microsoft.UI.Xaml.Markup.XamlReader.Load("<DataTemplate xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation'><Border Padding='16' Margin='0,4' CornerRadius='10' BorderThickness='1' Background='{ThemeResource GymSurfaceBrush}' BorderBrush='{ThemeResource GymBorderBrush}'><StackPanel Spacing='6'><TextBlock Text='{Binding Model.Name}' FontSize='17' FontWeight='SemiBold' TextWrapping='Wrap'/><TextBlock Text='{Binding Model.Task}'/><TextBlock Text='{Binding Profile.Endpoint}' FontSize='13' Foreground='{ThemeResource TextFillColorSecondaryBrush}'/></StackPanel></Border></DataTemplate>");
        var serverSummary=Text("Choose a running server to inspect or stop it.",14);
        var serverDetail=new TextBox { Header="Server details",IsReadOnly=true,AcceptsReturn=true,TextWrapping=TextWrapping.Wrap,MinHeight=140 };
        var locations=new ListView { MaxHeight=340,SelectionMode=ListViewSelectionMode.Single };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(locations,"Folders included in Library");
        var common=BrandControl(new CheckBox { Content="Include common model folders", IsChecked=settings.IncludeCommon });
        var folders=Text("",12);
        var views=new ViewSwitcher {UseSegments=true,Pills=true};
        var emptyAdd=Button("Add local folder",(_,_)=>openModelLocations?.Invoke());noMatchesActions.Children.Add(Button("Find models",(_,_)=>views.SelectedIndex=3,true));noMatchesActions.Children.Add(emptyAdd);
        var scanNotes=new TextBox { IsReadOnly=true,AcceptsReturn=true,TextWrapping=TextWrapping.Wrap,MaxHeight=200 };
        var runtimePaths=Text("",12);
        string LlamaSummary() => settings.UsesManagedLlama
            ? $"Managed llama.cpp {ManagedLlamaRuntime.Tag} · " +
                (ManagedLlamaRuntime.Resolve(settings, true).Length > 0 ? "GPU runtime installed" : "GPU setup on first launch") + " · " +
                (ManagedLlamaRuntime.Resolve(settings, false).Length > 0 ? "CPU ready" : "CPU setup available")
            : $"Custom llama.cpp · {(File.Exists(llama.Text) ? "Path selected" : "Choose executable")}";
        Border Card(UIElement child)
        {
            var card=(Border)Microsoft.UI.Xaml.Markup.XamlReader.Load("<Border xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' Padding='16' CornerRadius='12' BorderThickness='1' Background='{ThemeResource GymSurfaceBrush}' BorderBrush='{ThemeResource GymBorderBrush}'/>");
            card.Child=child;card.VerticalAlignment=VerticalAlignment.Top;return card;
        }
        void Save(int editedRuntime=-1)
        {
            if(!readable) throw new InvalidOperationException("Repair model-library.json before changing settings; the unreadable file is preserved.");
            var saved=ModelLibrarySettings.ReadSaved(Path.Combine(Store.Root,"model-library.json"))??settings;
            settings=(settings with { LlamaServer=llama.Text,Python=python.Text,IncludeCommon=common.IsChecked==true,QuantizedPython=quantizedPython.Text }).MergeRuntimeSelection(saved,editedRuntime);
            Store.Write("model-library.json",settings);
            llama.Text=settings.LlamaServer;python.Text=settings.Python;quantizedPython.Text=settings.QuantizedPython;
        }
        void ReloadRuntimePaths()
        {
            if(!readable)return;
            var selected = ModelLibrarySettings.ReadSaved(Path.Combine(Store.Root,"model-library.json")) ?? DiscoveredSettings();
            settings = settings.MergeRuntimeSelection(NormalizeRuntimePaths(selected));
            llama.Text=settings.LlamaServer;python.Text=settings.Python;quantizedPython.Text=settings.QuantizedPython;
            refreshRuntimeInventory?.Invoke();
        }
        void ShowLocations()
        {
            runtimePaths.Text=$"{LlamaSummary()}\nPython inference runtime: {python.Text}";
            quantizedStatus.Text=File.Exists(quantizedPython.Text)?"Runtime selected · compatibility is checked when you start a quantized model.":"Set up once, then start GPTQ and AWQ models from your library.";
            refreshRuntimeInventory?.Invoke();
            locations.ItemsSource=settings.Locations.Select(x=>
            {
                var state=Directory.Exists(x.Path)?"Included · folder found":"Included · folder unavailable";
                var item=new ListViewItem{Tag=x,HorizontalContentAlignment=HorizontalAlignment.Stretch,Content=Stack(Text(x.Name+" · Custom folder",14),Text(x.Path,12),Text(state,12))};
                // The row's content is a panel, so screen readers need the folder spelled out.
                Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(item,$"{x.Name}, {x.Path}, {state}");
                return item;
            }).ToArray();
            folders.Text=string.Join("\n",ModelDiscovery.CommonLocations().Select(x=>$"{x.Name} · {(Directory.Exists(x.Path)?"Found":"Not found")}\n{x.Path}"));
        }
        void Render()
        {
            var path=(list.SelectedItem as ModelResourceEntry)?.Key; string q=search.Text.Trim();
            var found=discovered.Where(x=>x.Task=="Chat" && (q.Length==0 || (x.Name+" "+x.Source+" "+x.Path+" "+x.Format+" "+ModelLibraryCard.FriendlyName(x.Name)).Contains(q,StringComparison.OrdinalIgnoreCase)));
            found=sort.SelectedIndex switch { 1=>found.OrderBy(x=>x.Name,StringComparer.OrdinalIgnoreCase),2=>found.OrderByDescending(x=>x.Bytes),3=>found.OrderBy(x=>x.Bytes),_=>found.OrderByDescending(x=>x.Launchable).ThenBy(x=>x.Name,StringComparer.OrdinalIgnoreCase) };
            var cards=found.Select(x=>new ModelLibraryCard(x,State(x))).ToArray();
            foreach(var card in cards)card.Fit=CardFit(card.Model);
            var endpoints=Store.Read<List<AiEndpointProfile>>("ai-connections.json")??[];
            var entries=cards.Select(c=>new ModelResourceEntry(c,null)).Concat(endpoints.Where(p=>(p.ManagedCapability is null or AiCapability.Chat)&&(q.Length==0||(p.Name+" "+p.Model+" "+p.Endpoint).Contains(q,StringComparison.OrdinalIgnoreCase))).Select(p=>new ModelResourceEntry(null,p))).Where(e=>resourceKind.SelectedIndex switch{1=>e.File!=null,2=>e.Connection!=null,_=>true}).ToArray();
            // A managed connection's dated check outlives its server (the app may have closed since), so it is offered
            // for Compare only while this session is serving it.
            foreach (var entry in entries) entry.ChatProfileId = entry.Connection is {} connection && connection.Checks.Any(c => c.Capability == AiCapability.Chat && c.State == "Passed")
                && (connection.ManagedCapability == null || modelServing.Running.Any(s => s.Owner.IsRunning && s.Profile.Id == connection.Id && s.Profile.Endpoint == connection.Endpoint)) ? connection.Id : modelServing.Running.FirstOrDefault(s => s.Owner.IsRunning && s.Model.Task == "Chat" && s.Model.Path == entry.File?.Model.Path && s.Model.AdapterPath == entry.File?.Model.AdapterPath && s.Profile.Checks.Any(c => c.Capability == AiCapability.Chat && c.State == "Passed"))?.Profile.Id;
            list.ItemsSource=entries; list.SelectedItem=entries.FirstOrDefault(x=>x.Key==path)??entries.FirstOrDefault();
            // The startup panel's "Use in Compare" belongs to the model it started; once that server stops, so does the panel.
            if(startupChatProfile is {} started && !modelServing.Running.Any(s=>s.Owner.IsRunning&&s.Profile.Id==started)){startupChatProfile=null;startupChat.Visibility=Visibility.Collapsed;startupHud.Visibility=Visibility.Collapsed;}
            var liveCount=modelServing.Running.Count(x=>x.Owner.IsRunning);
            summary.Text=$"{discovered.Length} local models and files · {discovered.Count(x=>x.Launchable)} supported for local serving · {liveCount} running";
            // Count what the filter actually shows: under Connections no files are listed, so entries minus cards went negative.
            collectionStatus.Text=$"{entries.Count(e=>e.File!=null)} local files · {entries.Count(e=>e.Connection!=null)} saved connections shown"+(lastScan.HasValue?$" · Scanned {lastScan.Value.ToLocalTime():t}":"");
            noMatches.Visibility=entries.Length==0?Visibility.Visible:Visibility.Collapsed;resourceTable.Visibility=entries.Length==0?Visibility.Collapsed:Visibility.Visible;list.Visibility=entries.Length==0?Visibility.Collapsed:Visibility.Visible;ScanPlaceholder();
            noMatchesTitle.Text=discovered.Length==0?"Your collection starts here":"No models match";
            noMatchesHelp.Text=discovered.Length==0?"Scan common folders, or add the folder where your model weights live. Scan warnings appear above.":"Try a different name or capability, or clear your filters.";
            clearFilters.Visibility=discovered.Length==0?Visibility.Collapsed:Visibility.Visible;emptyAdd.Visibility=discovered.Length==0?Visibility.Visible:Visibility.Collapsed;
            servingEmpty.Visibility=modelServing.Running.Count==0?Visibility.Visible:Visibility.Collapsed;
            if(servingControls!=null)servingControls.Visibility=modelServing.Running.Count>0?Visibility.Visible:Visibility.Collapsed;
            var runningId=(running.SelectedItem as ServedModel)?.Id;
            running.ItemsSource=modelServing.Running.ToArray();running.SelectedItem=modelServing.Running.FirstOrDefault(x=>x.Id==runningId);
        }
        string State(LocalModel model)
        {
            var server=modelServing.Running.FirstOrDefault(x=>x.Model.Path.Equals(model.Path,StringComparison.OrdinalIgnoreCase)&&x.Model.AdapterPath==model.AdapterPath&&x.Owner.IsRunning);
            if(server!=null)return server.Profile.Checks.Any(x=>x.Capability==AiCapability.Chat&&x.State=="Passed")?"Running · capability verified":"Running · check needs attention";
            if(startupModel?.Path==model.Path&&startupModel.AdapterPath==model.AdapterPath)return "Starting · "+new[]{"Inspect","Load","Check","Ready"}[Math.Clamp(startupStage,0,3)]+" · not yet verified";
            return model.Launchable?"Stopped · check on start":"Not available for local serving";
        }
        string CardFit(LocalModel model)
        {
            if(!model.Launchable || modelServing.Running.Any(x=>x.Model.Path==model.Path&&x.Owner.IsRunning))return "";
            var fit = ModelMemory.EstimateGpuContext(memoryProfiles.GetValueOrDefault(model.Path), SelectedGpuBudget());
            return fit.Tokens switch
            {
                > 0 => $"Estimated GPU fit · {fit.Tokens:N0} tokens",
                0 => "No context fits current VRAM budget",
                _ => "GPU context estimate unavailable"
            };
        }
        void UpdateFit()
        {
            if (list.ItemsSource is IEnumerable<ModelResourceEntry> entries)
                foreach (var card in entries.Select(e => e.File).OfType<ModelLibraryCard>()) card.Fit = CardFit(card.Model);
            var model = (list.SelectedItem as ModelResourceEntry)?.File?.Model;
            fitPanel.Visibility = contextChoice.Visibility = model?.Launchable == true ? Visibility.Visible : Visibility.Collapsed;
            if (model == null || !model.Launchable) return;

            var profile = memoryProfiles.GetValueOrDefault(model.Path);
            var live = modelServing.Running.FirstOrDefault(x => x.Model.Path == model.Path &&
                x.Model.AdapterPath == model.AdapterPath && x.Owner.IsRunning);
            var selectedBudget = SelectedGpuBudget();
            var budget = ModelMemory.EstimateGpuContext(profile, selectedBudget);
            bool cpu = device.SelectedIndex == 1;
            int fallback = ModelMemory.AutomaticContext(contextCap);
            int context = selectedContext > 0 ? selectedContext : !cpu && budget.Tokens is > 0 ? budget.Tokens.Value : fallback;

            modelMaximum.Text = contextCap is int limit ? $"Model maximum · {limit:N0} tokens" : "Model maximum · Unknown";
            gpuMaximum.Text = live != null
                ? live.Profile.ObservedContext is { } observed ? $"Server loaded · {observed.Tokens:N0} tokens" : "Server loaded · Context unreported"
                : budget.Tokens switch
                {
                    > 0 => $"GPU fit estimate · {budget.Tokens:N0} tokens",
                    0 => "GPU fit estimate · No context fits",
                    _ => "GPU fit estimate · Unavailable"
                };
            contextBasis.Text = (live, selectedContext, cpu, budget.Tokens) switch
            {
                (not null, _, _, _) => $"Requested at launch · {live.Options?.ContextTokens:N0} tokens",
                (_, > 0, _, _) => $"At launch · {context:N0} tokens",
                (_, _, true, _) => $"Auto · {context:N0} tokens for CPU",
                (_, _, _, 0) => "Auto needs more free VRAM.",
                (_, _, _, null) => "Auto checks the selected GPU at launch.",
                _ => $"Auto · {context:N0} tokens based on free VRAM"
            };
            var fit = ModelMemory.Assess(profile, selectedBudget, context);
            fitTitle.Text = live != null ? "Running" : cpu ? "CPU selected" : selectedContext == 0 && budget.Tokens == 0 ? "Insufficient GPU headroom" : fit.State;
            fitDetail.Text = live != null ? "Free VRAM already reflects this server's allocation." :
                cpu ? "CPU serving uses system RAM. AI Gym does not estimate system RAM fit." :
                selectedContext == 0 && budget.Tokens == 0 ? budget.Detail : fit.Detail;
            if (budget.Tokens == null) ToolTipService.SetToolTip(gpuMaximum, budget.Detail);
            else ToolTipService.SetToolTip(gpuMaximum, null);
            fitBasis.Text = (profile?.Unknown ?? profile?.Basis ?? "Model metadata unavailable") +
                ". Based on model metadata, runtime headroom and the current reading for one GPU. Auto rechecks free VRAM at launch. " +
                "GGUF uses one slot, 256-token batches and 128-token microbatches. Context includes prompt, reasoning and output.";
            if (applyRecommendation != null)
            {
                applyRecommendation.IsEnabled = aiOperation == null;
                applyRecommendation.Visibility = live != null || (selectedContext == 0 && cpu == (budget.Tokens == 0))
                    ? Visibility.Collapsed : Visibility.Visible;
            }
        }
        void ProfilesChanged() { refreshAiConnectionList?.Invoke(); }
        void ResetStoppedProfile(ServedModel server)
        {
            var saved=Store.Read<List<AiEndpointProfile>>("ai-connections.json") ?? [];
            if(saved.Any(x=>x.Id==server.Profile.Id && x.Endpoint==server.Profile.Endpoint && x.Model==server.Profile.Model)) Store.Write("ai-connections.json",saved.Select(x=>x.Id==server.Profile.Id && x.Endpoint==server.Profile.Endpoint && x.Model==server.Profile.Model ? x with { Checks=[] } : x).ToList());
            ProfilesChanged();
        }
        Action? adaptive=null;
        Button? start=null;
        void UpdateRuntime(LocalModel? model)
        {
            if (model?.Launchable != true || start == null) { selectedRuntime.Text = ""; return; }
            bool gpu = device.SelectedIndex != 1;
            var adapter = SelectedGpu();
            var backend = gpu
                ? adapter?.Nvidia == true && gpuSample == null ? null : RecommendedBuild(adapter, gpuSample)
                : ManagedLlamaRuntime.Cpu;
            bool available = ModelServing.HasRuntime(model, settings, gpu, backend);
            start.Content = "Start & connect";
            var compute = gpu ? $"{adapter?.Name ?? "No GPU detected"} · {(backend != null ? ManagedLlamaRuntime.Name(backend) : "checking graphics support")}" : "CPU";
            var pythonBackend = gpu ? ManagedPythonRuntime.Backend(adapter) : ManagedPythonRuntime.Cpu;
            selectedRuntime.Text = ModelAdapters.UsesPython(model)
                ? (ModelAdapters.IsQuantized(model) ? "GPT-QModel" : "PyTorch + Transformers") +
                    (pythonBackend == null ? " · choose CPU or a supported GPU" : $" · {ManagedPythonRuntime.Label(pythonBackend)}") +
                    " · checked at launch"
                : settings.UsesManagedLlama
                    ? $"{compute} · " + (available ? "runtime ready" : "setup available at launch")
                    : "Custom llama.cpp · " + (available ? "runtime selected" : "setup needed");
        }
        void Selection()
        {
            var card=(list.SelectedItem as ModelResourceEntry)?.File;var m=card?.Model;
            modelTitle.Text=card?.Title ?? "Choose a model"; modelFacts.Text=m==null ? "Select a card to see serving options." : $"{card!.Task} · {m.Format} · {m.Size}";modelPath.Text=m?.Path ?? "";exactName.Text=m?.Name??"";
            var connection=(list.SelectedItem as ModelResourceEntry)?.Connection;
            if(connection!=null){modelTitle.Text=connection.Name;modelFacts.Text=connection.Model+"\n"+connection.Endpoint;modelPath.Text=connection.Endpoint;exactName.Text=connection.Model;}
            if(connectionEdit!=null)connectionEdit.Visibility=connection!=null?Visibility.Visible:Visibility.Collapsed;
            if(fileOptions!=null)fileOptions.Visibility=m!=null?Visibility.Visible:Visibility.Collapsed;
            selectedPurpose.Text=connection==null?card?.Purpose??"":string.Join("\n",connection.Checks.GroupBy(c=>c.Capability).Select(g=>g.Last()).Select(c=>c.Capability+" · "+c.State+" · "+c.At.LocalDateTime.ToString("g")));
            if(start!=null) { start.IsEnabled=m?.Launchable==true && aiOperation==null && !modelServing.Running.Any(x=>x.Model.Path==m.Path&&x.Model.AdapterPath==m.AdapterPath&&x.Owner.IsRunning);start.Visibility=m?.Launchable==true?Visibility.Visible:Visibility.Collapsed; }
            device.Visibility=m?.Launchable==true?Visibility.Visible:Visibility.Collapsed;
            int? limit = m != null && memoryProfiles.TryGetValue(m.Path, out var capacity) && capacity.ContextDeclared ? capacity.MaxContext : null;
            if (m?.Path != contextPath || contextCap != limit)
            {
                if (m?.Path != contextPath) selectedContext = 0;
                contextPath = m?.Path;
                contextCap = limit;
                BuildContextChoices();
            }
            UpdateFit();adaptive?.Invoke();
            selectedStatus.Text=m==null?"":State(m);
            UpdateRuntime(m);
            launchDetail.Text=m==null?"":m.Launchable?m.Support+"\nStart checks capability and saves a connection. Models run locally.":m.Support;
        }
        async Task Scan()
        {
            if(scan!=null)return; activity.IsOpen=true; using var ct=new CancellationTokenSource();scan=ct;ScanPlaceholder();scanProgress.Visibility=Visibility.Visible;if(cancelScan!=null)cancelScan.Visibility=Visibility.Visible;activity.Severity=InfoBarSeverity.Informational;activity.Message="Discovering model files… You can cancel at any time.";
            try
            {
                var roots=(common.IsChecked==true ? ModelDiscovery.CommonLocations() : []).Concat(settings.Locations).Concat((modelDownloads?.Snapshot()??[]).Where(j=>j.State=="Ready in library").Select(j=>new ModelLocation("Downloaded · "+j.Repository,j.Folder))).DistinctBy(x=>x.Path,StringComparer.OrdinalIgnoreCase).ToArray();
                var result=await Task.Run(()=>ModelDiscovery.Scan(roots,ct.Token));
                result=result with{Models=result.Models.Where(x=>x.Task=="Chat").Select(DownloadIdentity).ToArray()};
                var profiles=await Task.Run(()=>result.Models.Where(x=>x.Launchable).ToDictionary(x=>x.Path,x=>ModelMemory.Read(x,ct.Token),StringComparer.OrdinalIgnoreCase),ct.Token);
                memoryProfiles=profiles;discovered=result.Models.Concat(registeredDownloads.Values.SelectMany(m=>m)).DistinctBy(m=>m.Path+"|"+m.AdapterPath,StringComparer.OrdinalIgnoreCase).ToArray();lastScan=result.At;Render();Selection();if(currentRoute=="Training")refreshTrainingInputs?.Invoke();
                activity.Severity=result.Limited || result.Notes.Length>0 ? InfoBarSeverity.Warning : InfoBarSeverity.Success;
                activity.Message=$"Found {result.Models.Length} models · inspected {result.FilesSeen:N0} entries · {result.At.ToLocalTime():t}. "+(result.Limited?"Scan limit reached; add narrower folders for a complete inventory. ":"")+(result.Notes.Length>0?$"{result.Notes.Length} access/link notes. ":"")+"No weights loaded.";
                scanNotes.Text=$"Inspected {result.FilesSeen:N0} entries in {roots.Length} configured folders.\n"+string.Join("\n",roots.Select(x=>$"{x.Name}: {x.Path}"))+"\n"+string.Join("\n",result.Notes);
                activity.IsOpen=result.Limited || result.Notes.Length>0 || result.Models.Length==0;
                if(result.Models.Length==0)
                {
                    activity.Severity=result.Notes.Length>0 || result.Limited ? InfoBarSeverity.Warning : InfoBarSeverity.Informational;
                    activity.Message=roots.Length==0 ? "No scan locations enabled. Open Library → Model locations to include common folders or add a model folder."
                        : result.Notes.Length>0 ? $"No models discovered · {result.FilesSeen:N0} entries inspected. Some files could not be read. Open Library → Model locations → Scan details for the paths and errors."
                        : result.Limited ? "No models discovered before the scan limit. Add a narrower folder in Runtime setup and scan again."
                        : $"No model weights found · {result.FilesSeen:N0} entries inspected. Check Library → Model locations for found folders, or add the folder containing your weights.";
                }
                if(result.RedirectionBlocked)
                {
                    activity.IsOpen=true; activity.Severity=InfoBarSeverity.Warning;
                    activity.Message="Windows blocked access through local model links. Close AI Gym and reopen it from the Windows Start menu, then scan again. This can happen when the app is opened by the installer. Details: Library → Model locations → Scan details.";
                }
            }
            catch(OperationCanceledException){activity.Message="Scan cancelled. Previous results retained.";}
            catch(Exception e){activity.Severity=InfoBarSeverity.Error;activity.Message="Discovery needs attention: "+e.Message;}
            finally{scan=null;ScanPlaceholder();scanProgress.Visibility=Visibility.Collapsed;if(cancelScan!=null)cancelScan.Visibility=Visibility.Collapsed;}
        }
        LocalModel DownloadIdentity(LocalModel model)
        {
            var job=(modelDownloads?.Snapshot()??[]).FirstOrDefault(j=>j.State=="Ready in library"&&(model.Path.Equals(j.Folder,StringComparison.OrdinalIgnoreCase)||model.Path.StartsWith(j.Folder+Path.DirectorySeparatorChar,StringComparison.OrdinalIgnoreCase)));
            return job==null?model:model with{Name=job.Name+(job.Format=="GGUF"?" · "+Path.GetFileNameWithoutExtension(model.Path):""),Source=job.Repository};
        }
        async Task PickRuntime(bool isPython)
        {
            if(aiOperation!=null)return;
            try { var picker=new FileOpenPicker(AppWindow.Id);picker.FileTypeFilter.Add(".exe");var file=await picker.PickSingleFileAsync();if(file==null)return;
                if(isPython)python.Text=file.Path;
                else
                {
                    if (!Path.GetFileName(file.Path).Equals("llama-server.exe", StringComparison.OrdinalIgnoreCase))
                        throw new ArgumentException("Choose llama-server.exe from your llama.cpp build.");
                    llama.Text=file.Path; settings=settings with { UseManagedLlama = false };
                }
                Save(isPython?1:0);ShowLocations();Selection();
            }catch(Exception e){await Notice("Runtime",e.Message);}
        }
        void OpenRuntimeSetup(LocalModel? model)
        {
            views.SelectedIndex = 2;
            selectRuntime?.Invoke(model == null ? 0 : ModelAdapters.IsQuantized(model) ? 2 : ModelAdapters.UsesPython(model) ? 1 : 0);
            // The quantized setup controls live beside the compact inspector, in the main pane.
            focusRuntimeInspector?.Invoke(model == null || !ModelAdapters.IsQuantized(model));
        }
        start=Button("Start & connect",async(_,_)=>
        {
            if((list.SelectedItem as ModelResourceEntry)?.File is not ModelLibraryCard card || aiOperation!=null)return;var m=card.Model;
            try{ReloadRuntimePaths();}catch(Exception error){await Notice("Model settings","Could not reload saved runtime paths: "+error.Message);return;}
            if(!readable){await Notice("Model settings","Repair the unreadable model settings before starting a server.");return;}
            bool startOnGpu = device.SelectedIndex != 1;
            bool pythonModel = ModelAdapters.UsesPython(m);
            var requestedGpu = startOnGpu ? SelectedGpu() : null;
            int contextSelection = selectedContext;
            using var ct=new CancellationTokenSource();activity.IsOpen=false;aiOperation=ct;start!.IsEnabled=false;scanProgress.Visibility=Visibility.Visible;if(cancelScan!=null)cancelScan.Visibility=Visibility.Visible;activity.Severity=InfoBarSeverity.Informational;activity.Message="Starting "+card.Title+"… Checking the server before saving its connection.";
            startupCancel.IsEnabled=true;startupAt=DateTimeOffset.UtcNow;startupElapsed.Text="Elapsed · 00:00";startupClock.Start();startupStage=0;foreach(var (label,index) in new[]{"Inspect","Load","Check","Ready"}.Select((label,index)=>(label,index)))startupStages.Label(index,label);startupStages.Set(0);startupHud.Visibility=Visibility.Visible;startupDetail.Text="Inspecting · "+card.Title;startupProgress.Visibility=Visibility.Visible;startupProgress.IsIndeterminate=new Windows.UI.ViewManagement.UISettings().AnimationsEnabled&&!preferences.ReducedMotion;
            startupChatProfile = null; startupChat.Visibility = Visibility.Collapsed;
            device.IsEnabled=false;foreach(var choice in contextButtons)choice.Button.IsEnabled=false;if(applyRecommendation!=null)applyRecommendation.IsEnabled=false;startupModel=m;Render();Selection();
            try
            {
                var launchSettings = settings;
                var launchOptions = contextSelection == 0 ? null : new ModelLaunchOptions(contextSelection);
                void Progress(string message) { startupDetail.Text = message; activity.Message = card.Title + " · " + message; }
                Task<ServedModel> StartOnDevice(bool gpu, ModelLibrarySettings runtimeSettings, string? backend = null, PythonComputePlan? pythonCompute = null) => modelServing.Start(
                    m, runtimeSettings, gpu, Path.Combine(AppContext.BaseDirectory, "model-runtime"), ct.Token, Progress,
                    launchOptions, phase => { startupStage = (int)phase; startupStages.Set(phase == ModelStartupPhase.Ready ? 4 : startupStage); startupDetail.Text = phase + " · " + card.Title; Render(); Selection(); },
                    automaticContext: contextSelection == 0, backend, gpu ? requestedGpu : null, pythonCompute);

                async Task<ServedModel> StartManaged(string backend, string? reason = null)
                {
                    bool gpu = backend != ManagedLlamaRuntime.Cpu;
                    bool needsDownload = ManagedLlamaRuntime.Installed(backend) == null;
                    if (needsDownload || reason != null)
                    {
                        string label = ManagedLlamaRuntime.Name(backend);
                        string target = gpu ? requestedGpu?.Name ?? "your GPU" : "the CPU";
                        string action = needsDownload
                            ? $"Download and verify llama.cpp {label} ({ManagedLlamaRuntime.DownloadSize(backend) / 1048576d:N0} MiB), then start {card.Title} on {target}."
                            : $"Start {card.Title} on {target} using the installed {label} runtime.";
                        if (gpu) action += " You can also start on CPU, which uses system RAM and may take longer.";
                        var choice = await ModelLaunchChoice(needsDownload ? "Install a runtime and start?" : $"Use {label} and start?",
                            reason == null ? action : action + "\n\n" + reason,
                            needsDownload ? "Install & start" : "Start on GPU", gpu ? "Use CPU" : "");
                        ct.Token.ThrowIfCancellationRequested();
                        if (choice == ContentDialogResult.Secondary) return await StartManaged(ManagedLlamaRuntime.Cpu);
                        if (choice != ContentDialogResult.Primary) throw new OperationCanceledException();
                    }
                    try
                    {
                        if (needsDownload)
                        {
                            activity.IsOpen = true;
                            Progress($"Preparing {ManagedLlamaRuntime.Name(backend)}…");
                            await ManagedLlamaRuntime.Install(backend, message => DispatcherQueue.TryEnqueue(() =>
                            {
                                if (aiOperation == ct && startupStage == 0) Progress(message);
                            }), ct.Token);
                        }
                    }
                    catch (Exception ex) when (gpu && ex is not OperationCanceledException)
                    { throw new ModelGpuUnavailableException("Runtime setup failed. " + ex.Message); }
                    ct.Token.ThrowIfCancellationRequested();
                    if (!gpu) device.SelectedIndex = 1;
                    return await StartOnDevice(gpu, launchSettings with { UseManagedLlama = true }, backend);
                }
                async Task<ServedModel> CpuFallback(string detail)
                {
                    if (!await OfferModelCpuRetry(detail)) throw new OperationCanceledException();
                    ct.Token.ThrowIfCancellationRequested();
                    device.SelectedIndex = 1;
                    return await StartManaged(ManagedLlamaRuntime.Cpu);
                }

                async Task<ServedModel> Launch()
                {
                    if (pythonModel)
                    {
                        bool packed = ModelAdapters.IsQuantized(m);
                        string customPython = packed ? launchSettings.QuantizedPython : launchSettings.Python;
                        activity.IsOpen = true;
                        bool soleDevice = requestedGpu != null && adapters.Count(gpu => ManagedPythonRuntime.Backend(gpu) ==
                            ManagedPythonRuntime.Backend(requestedGpu)) == 1;
                        async Task<ServedModel> StartPython(bool gpu)
                        {
                            var plan = await PreparePythonCompute(gpu, requestedGpu, soleDevice, customPython,
                                training: false, packed, Progress, ct.Token);
                            if (!plan.Gpu) device.SelectedIndex = 1;
                            var resolved = packed ? launchSettings with { QuantizedPython = plan.Python } : launchSettings with { Python = plan.Python };
                            return await StartOnDevice(plan.Gpu, resolved, pythonCompute: plan);
                        }
                        try { return await StartPython(startOnGpu); }
                        catch (ModelGpuUnavailableException error) when (startOnGpu)
                        {
                            if (!await OfferModelCpuRetry(error.Message)) throw new OperationCanceledException();
                            return await StartPython(false);
                        }
                    }
                    bool custom = !launchSettings.UsesManagedLlama && ModelServing.HasRuntime(m, launchSettings, startOnGpu);
                    if (!startOnGpu) return custom ? await StartOnDevice(false, launchSettings) : await StartManaged(ManagedLlamaRuntime.Cpu);

                    Progress("Detecting graphics hardware…");
                    var sample = requestedGpu?.Nvidia == true ? await GpuTelemetry.Read(ct.Token, includeProcesses: false, timeoutSeconds: 8) : null;
                    if (requestedGpu?.Nvidia == true && GpuTelemetry.ForDevice(sample, requestedGpu.Name)?.Adapters[0].Driver == null)
                    {
                        sample = GpuTelemetry.ForDevice(gpuSample, requestedGpu.Name)?.Adapters[0].Driver != null
                            ? gpuSample : await GpuTelemetry.Read(ct.Token, includeProcesses: false, timeoutSeconds: 5);
                    }
                    var backend = RecommendedBuild(requestedGpu, sample);
                    try
                    {
                        if (custom) return await StartOnDevice(true, launchSettings);
                        if (backend != null) return await StartManaged(backend);
                        return await CpuFallback(requestedGpu == null ? "Windows did not report a hardware GPU." :
                            $"A supported graphics driver was not detected for {requestedGpu.Name}. Updating the driver may enable GPU acceleration.");
                    }
                    catch (ModelGpuUnavailableException failure)
                    {
                        string details = failure.Message;
                        string? alternative = custom ? backend : backend != ManagedLlamaRuntime.Vulkan && hasVulkan ? ManagedLlamaRuntime.Vulkan : null;
                        if (alternative != null && failure.CanTryOtherBackend)
                        {
                            try { return await StartManaged(alternative, details); }
                            catch (ModelGpuUnavailableException retry) { details = retry.Message; }
                        }
                        return await CpuFallback(details);
                    }
                }
                var served = await Launch();
                try
                {
                    var saved=Store.Read<List<AiEndpointProfile>>("ai-connections.json") ?? [];
                    Store.Write("ai-connections.json",saved.Where(x=>x.Id!=served.Profile.Id).Append(served.Profile).ToList());
                }
                catch { modelServing.Stop(served);throw; }
                aiSessionKeys[served.Profile.Id]="";ProfilesChanged();Render();
                var probe=served.Profile.Checks.Last();activity.Severity=probe.State=="Passed"?InfoBarSeverity.Success:InfoBarSeverity.Warning;
                activity.Message=probe.State=="Passed"?$"{m.Task} ready · {served.Profile.Endpoint}. Connection added; use it in Compare models or Agent lab.":$"Server started, but {m.Task.ToLowerInvariant()} needs attention: {probe.Detail}";
                startupDetail.Text=activity.Message;selectedStatus.Text="Connection: "+served.Profile.Name;running.SelectedItem=served;
                if (probe.State == "Passed") { startupChatProfile = served.Profile.Id; startupChat.Visibility = Visibility.Visible; startupDetail.Text = "Model ready · " + card.Title + ". Use in Compare to try it against another model."; }
            }
            catch(Exception e){startupStages.Set(startupStage);startupStages.Label(Math.Min(3,startupStage),(new[]{"Inspect","Load","Check","Ready"})[Math.Min(3,startupStage)]+(e is OperationCanceledException?" stopped":" failed"));activity.IsOpen=true;activity.Severity=e is OperationCanceledException?InfoBarSeverity.Warning:InfoBarSeverity.Error;activity.Message=e is OperationCanceledException?"Model launch cancelled.":"Could not start model: "+e.Message;startupDetail.Text=activity.Message;}
            finally{startupModel=null;startupCancel.IsEnabled=false;startupClock.Stop();startupProgress.Visibility=Visibility.Collapsed;aiOperation=null;device.IsEnabled=true;foreach(var choice in contextButtons)choice.Button.IsEnabled=true;scanProgress.Visibility=Visibility.Collapsed;if(cancelScan!=null)cancelScan.Visibility=Visibility.Collapsed;Render();Selection();}
        },true);
        var library=new Grid { ColumnSpacing=12,RowSpacing=12 };
        library.RowDefinitions.Add(new(){Height=new GridLength(1,GridUnitType.Star)});library.RowDefinitions.Add(new(){Height=new GridLength(0)});
        library.ColumnDefinitions.Add(new(){Width=new GridLength(1,GridUnitType.Star)});library.ColumnDefinitions.Add(new(){Width=new GridLength(370)});
        var searchRow=new Grid {ColumnSpacing=8};searchRow.ColumnDefinitions.Add(new(){Width=new GridLength(1,GridUnitType.Star)});searchRow.ColumnDefinitions.Add(new(){Width=GridLength.Auto});searchRow.Children.Add(search);Grid.SetColumn(resourceKind,1);searchRow.Children.Add(resourceKind);searchRow.ColumnDefinitions.Add(new(){Width=GridLength.Auto});var sortDrawer=DrawerButton("Sort",sort);Grid.SetColumn(sortDrawer,2);searchRow.Children.Add(sortDrawer);
        // In a short window the empty library scrolls instead of clipping Scope and its actions.
        var noMatchesScroll=VerticalScroll(noMatches);noMatches.RegisterPropertyChangedCallback(UIElement.VisibilityProperty,(_,_)=>noMatchesScroll.Visibility=noMatches.Visibility);noMatchesScroll.Visibility=noMatches.Visibility;
        var browseBody=new Grid();browseBody.Children.Add(resourceTable);browseBody.Children.Add(noMatchesScroll);browseBody.Children.Add(scanSkeleton);
        var browse=new Grid{RowSpacing=10};browse.RowDefinitions.Add(new(){Height=GridLength.Auto});browse.RowDefinitions.Add(new(){Height=new GridLength(1,GridUnitType.Star)});browse.RowDefinitions.Add(new(){Height=GridLength.Auto});browse.Children.Add(Stack(searchRow,collectionStatus));Grid.SetRow(browseBody,1);browse.Children.Add(browseBody);Grid.SetRow(startupHud,2);browse.Children.Add(startupHud);
        var backToLibrary=Button("Back to library",(_,_)=>list.SelectedIndex=-1);
        var backIcon=Fluent.Icon(Fluent.Motif.Back);backIcon.Width=backIcon.Height=16;
        backToLibrary.Content=Row(backIcon,new TextBlock{Text="Back to library",VerticalAlignment=VerticalAlignment.Center});Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(backToLibrary,"Back to library");
        device.Width=180;
        applyRecommendation=Button("Use recommended settings",(_,_)=>
        {
            var model=(list.SelectedItem as ModelResourceEntry)?.File?.Model;if(model==null || aiOperation!=null)return;
            var budget = ModelMemory.EstimateGpuContext(memoryProfiles.GetValueOrDefault(model.Path), SelectedGpuBudget());
            if (budget.Tokens == 0 || adapters.Length == 0) device.SelectedIndex = 1;
            else if (device.SelectedIndex == 1) device.SelectedIndex = 0;
            SetContext(0);
        });
        fitPanel.Children.Add(applyRecommendation);
        fitPanel.Children.Add(new Expander {Header="How this estimate works",Content=fitBasis,HorizontalAlignment=HorizontalAlignment.Stretch});
        device.SelectionChanged+=(_,_)=>{UpdateFit();UpdateRuntime((list.SelectedItem as ModelResourceEntry)?.File?.Model);};
        connectionEdit=Button("Edit saved connection",(_,_)=>{if((list.SelectedItem as ModelResourceEntry)?.Connection is {} profile){selectManagedAiConnection?.Invoke(profile.Id);Navigate("AI connections");}});
        fileOptions=Stack(device,contextChoice,start,fitPanel,selectedRuntime,selectedStatus,launchDetail,new Expander { Header="Model files & compatibility",Content=Stack(exactName,modelPath),HorizontalAlignment=HorizontalAlignment.Stretch },Button("Runtime setup",(_,_)=>OpenRuntimeSetup((list.SelectedItem as ModelResourceEntry)?.File?.Model)));
        var detailsChat = Button("Use in Compare", (_, _) => { if (aiOperation == null && (list.SelectedItem as ModelResourceEntry)?.ChatProfileId is {} id) OpenModelInCompare(id); }, true);
        detailsChat.Visibility = Visibility.Collapsed;
        list.SelectionChanged += (_, _) => detailsChat.Visibility = (list.SelectedItem as ModelResourceEntry)?.ChatProfileId != null ? Visibility.Visible : Visibility.Collapsed;
        var detailContents=Stack(backToLibrary,modelTitle,modelFacts,detailsChat,connectionEdit,selectedPurpose,fileOptions);
        var detail=Card(detailContents);
        var hint=Card(selectionHint);
        var detailBody=new Grid();detailBody.Children.Add(hint);detailBody.Children.Add(detail);
        var detailScroll=new ScrollViewer { Content=detailBody,VerticalScrollBarVisibility=ScrollBarVisibility.Auto };
        library.Children.Add(browse);Grid.SetColumn(detailScroll,1);library.Children.Add(detailScroll);
        void Adaptive()
        {
            bool narrow=library.ActualWidth<900; bool chosen=list.SelectedItem is ModelResourceEntry;
            library.ColumnDefinitions[1].Width=narrow?new GridLength(0):new GridLength(370);
            Grid.SetColumn(detailScroll,narrow?0:1);
            browse.Visibility=narrow&&chosen?Visibility.Collapsed:Visibility.Visible;
            detailScroll.Visibility=narrow&&!chosen?Visibility.Collapsed:Visibility.Visible;
            backToLibrary.Visibility=narrow?Visibility.Visible:Visibility.Collapsed;
            caption.Visibility=narrow?Visibility.Collapsed:Visibility.Visible;
            detail.Visibility=chosen?Visibility.Visible:Visibility.Collapsed;hint.Visibility=chosen?Visibility.Collapsed:Visibility.Visible;
        }
        adaptive=Adaptive;
        library.SizeChanged+=(_,_)=>Adaptive();
        list.SelectionChanged+=(_,_)=>Selection();search.TextChanged+=(_,_)=>Render();sort.SelectionChanged+=(_,_)=>Render();resourceKind.SelectionChanged+=(_,_)=>Render();
        running.SelectionChanged+=(_,_)=> { if(running.SelectedItem is ServedModel s) { serverSummary.Text=$"{s.Model.Task} · {s.Profile.Name}\n{s.Profile.Endpoint} · {(!s.Owner.IsRunning ? "Stopped unexpectedly" : "Running locally")}\n"+string.Join(" · ",s.Profile.Checks.Select(x=>$"{x.Capability}: {x.State}")); serverDetail.Text=$"{s.Model.Name}\n{s.Profile.Endpoint}\nExact model ID: {s.Profile.Model}\nRequested context: {s.Options?.ContextTokens??4096:N0} tokens\nReported context: {(s.Profile.ObservedContext is { } context ? $"{context.Tokens:N0} tokens" : "Unknown")}\nPID: {s.Owner.Process.Id}\nRuntime: {s.Runtime}\nRuntime log: {s.Log}\n"+string.Join("\n",s.Profile.Checks.Select(x=>$"{x.Capability}: {x.State} · {x.Detail}")); } };
        var stop=Button("Stop selected model",async(_,_)=> { if(aiOperation!=null)return;if(running.SelectedItem is not ServedModel s)return;try{modelServing.Stop(s);ResetStoppedProfile(s);Render();Selection();activity.IsOpen=true;serverDetail.Text="Server stopped. The connection remains saved; its capability checks were cleared.";activity.Message="Model stopped. Its saved connection is kept for next time.";}catch(Exception e){await Notice("Stop server",e.Message);} });
        stop.IsEnabled=false;
        running.SelectionChanged+=(_,_)=>stop.IsEnabled=running.SelectedItem is ServedModel && aiOperation==null;
        // A running language model is used in Compare models; its saved connection is edited under Connections.
        var connectionSettings=Button("Connection settings",(_,_)=>
        {
            if(aiOperation!=null || running.SelectedItem is not ServedModel s)return;
            selectManagedAiConnection?.Invoke(s.Profile.Id);
            Navigate("AI connections");
        });
        connectionSettings.IsEnabled=false;
        running.SelectionChanged+=(_,_)=>connectionSettings.IsEnabled=running.SelectedItem is ServedModel;
        servingActions.Children.Add(Button("Browse your models",(_,_)=>views.SelectedIndex=0,true));
        servingActions.Children.Add(Button("Manage connections",(_,_)=>Navigate("AI connections")));
        var runningChat = Button("Use in Compare", (_, _) => { if (aiOperation == null && running.SelectedItem is ServedModel s) OpenModelInCompare(s.Profile.Id); }, true); runningChat.Visibility = Visibility.Collapsed;
        running.SelectionChanged += (_, _) => runningChat.Visibility = running.SelectedItem is ServedModel s && s.Owner.IsRunning && s.Profile.Checks.Any(c => c.Capability == AiCapability.Chat && c.State == "Passed") ? Visibility.Visible : Visibility.Collapsed;
        servingControls=Stack(running,serverSummary,Text("Use in Compare opens Compare models with this model as the candidate. Nothing is sent until you start the comparison.",13),ScrollTools(Row(runningChat,connectionSettings,stop,Button("Refresh status",(_,_)=>{Render();Selection();}))),new Expander {Header="Diagnostics · model ID, process and logs",Content=serverDetail,HorizontalAlignment=HorizontalAlignment.Stretch});
        var sessionPage=new ScrollViewer { Content=Stack(Heading("Running in AI Gym",20),Muted("Models started here stay private to this computer and stop when you close the app. Models served by other apps are managed under Connections.",14),servingEmpty,servingControls),VerticalScrollBarVisibility=ScrollBarVisibility.Auto };
        var add=Button("Add model folder",async(_,_)=> {try{var picker=new FolderPicker(AppWindow.Id);var folder=await picker.PickSingleFolderAsync();if(folder==null)return;if(settings.Locations.Count>=30)throw new ArgumentException("Keep at most 30 custom folders.");var path=Path.GetFullPath(folder.Path);settings=settings with { Locations=settings.Locations.Append(new(Path.GetFileName(path.TrimEnd(Path.DirectorySeparatorChar)),path,true)).DistinctBy(x=>x.Path,StringComparer.OrdinalIgnoreCase).ToList() };Save();ShowLocations();await Scan();}catch(Exception e){await Notice("Model folder",e.Message);} },true);
        var remove=Button("Stop scanning this folder",async(_,_)=> {if((locations.SelectedItem as ListViewItem)?.Tag is not ModelLocation location)return;try{settings=settings with {Locations=settings.Locations.Where(x=>x!=location).ToList()};Save();ShowLocations();await Scan();activity.Message="Folder excluded. Files, running models and saved connections are unchanged.";}catch(Exception e){await Notice("Model folder",e.Message);} });
        remove.IsEnabled=false;locations.SelectionChanged+=(_,_)=>remove.IsEnabled=locations.SelectedItem is ListViewItem;
        Button? prepareQuantized=null,chooseQuantized=null;
        prepareQuantized=Button("Set up quantized runtime",async(_,_)=>
        {
            if(aiOperation!=null)return;
            if(!readable){await Notice("Model settings","Repair model-library.json before preparing a runtime.");return;}
            if(modelServing.Running.Any(x=>ModelAdapters.IsQuantized(x.Model) && x.Owner.IsRunning)){await Notice("Quantized runtime","Stop running quantized models before updating their runtime.");return;}
            if(!File.Exists(python.Text)){await PickRuntime(true);if(!File.Exists(python.Text))return;}
            using var ct=new CancellationTokenSource();aiOperation=ct;runtimeBusy?.Invoke(true);setupStages.Set(1);setupProgress.Visibility=Visibility.Visible;setupProgress.IsIndeterminate=new Windows.UI.ViewManagement.UISettings().AnimationsEnabled&&!preferences.ReducedMotion;prepareQuantized!.IsEnabled=false;chooseQuantized!.IsEnabled=false;activity.IsOpen=true;activity.Severity=InfoBarSeverity.Informational;scanProgress.Visibility=Visibility.Visible;cancelScan!.Visibility=Visibility.Visible;
            try
            {
                quantizedPython.Text=await QuantizedRuntime.Prepare(python.Text,Path.Combine(AppContext.BaseDirectory,"model-runtime"),ct.Token,message=>{quantizedStatus.Text=message;activity.Message=message;});
                setupStages.Set(3);Save(2);ShowLocations();Selection();activity.Severity=InfoBarSeverity.Success;activity.Message="Quantized runtime ready. Choose a GPTQ or AWQ model in Library, then Start & connect.";
            }
            catch(Exception error){activity.Severity=InfoBarSeverity.Error;activity.Message=error is OperationCanceledException?"Runtime setup cancelled. Your base Python and model files were not changed; retry setup when ready.":error.Message;quantizedStatus.Text=activity.Message;}
            finally{setupProgress.Visibility=Visibility.Collapsed;runtimeBusy?.Invoke(false);aiOperation=null;prepareQuantized.IsEnabled=true;chooseQuantized.IsEnabled=true;scanProgress.Visibility=Visibility.Collapsed;cancelScan.Visibility=Visibility.Collapsed;Selection();}
        },true);
        chooseQuantized=Button("Choose existing runtime",async(_,_)=>
        {
            if(aiOperation!=null)return;
            try{var picker=new FileOpenPicker(AppWindow.Id);picker.FileTypeFilter.Add(".exe");var file=await picker.PickSingleFileAsync();if(file==null)return;quantizedPython.Text=file.Path;Save(2);ShowLocations();Selection();}
            catch(Exception error){await Notice("Quantized runtime",error.Message);}
        });
        quantizedSetup=new Expander {Header="Quantized models · GPTQ & AWQ",HorizontalAlignment=HorizontalAlignment.Stretch,Content=Stack(Display(Text("One setup for both formats",20)),Text("Downloads Python packages into an isolated AI Gym runtime using your selected Python as its base. Your existing Python installation and model files stay unchanged. Internet is needed for setup; serving uses local model files.",14),Text("Validated setup: Python 3.10–3.13, Transformers 5.5.0 and CUDA-enabled PyTorch 2.8+. Uses GPT-QModel 7.0.0 with its Windows-safe PyTorch backend. Keep the base Python environment installed.",12),quantizedPython,Stack(prepareQuantized,chooseQuantized),quantizedStatus,Text("Supported: 4-bit GPTQ/GPTQ-v2 and AWQ GEMM, group sizes 32/64/128 or -1. CPU and GPU are explicit choices. Other packed formats, mixed quantization and adapter-only folders need their own adapters.",12))};
        var runtimeList=new ListView{SelectionMode=ListViewSelectionMode.Single,Height=132};var runtimeInspector=new ContentControl();
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(runtimeList,"Serving runtimes");
        var folderTools=Button("Model locations",(_,_)=>openModelLocations?.Invoke());
        ((StackPanel)quantizedSetup.Content).Children.Remove(quantizedStatus);
        setupCancel=Button("Cancel setup",(_,_)=>aiOperation?.Cancel());setupCancel.IsEnabled=false;
        var setupHud=CardFrame(Stack(setupStages.View,setupProgress,quantizedStatus,setupCancel));setupHud.Padding=new Thickness(12);
        runtimeBusy=busy=>{runtimeList.IsEnabled=folderTools.IsEnabled=!busy;setupCancel.IsEnabled=busy;};
        var llamaStatus = Text("", 14);
        var llamaDownload = Text("", 12);
        var llamaProgress = Text("", 12);
        var llamaBackend = BrandControl(new ComboBox
        {
            Header = "Managed build",
            ItemsSource = ManagedLlamaRuntime.Backends.Select(ManagedLlamaRuntime.Name).ToArray(),
            SelectedIndex = Array.IndexOf(ManagedLlamaRuntime.Backends.ToArray(), settings.ManagedCuda ??
                (SelectedGpu()?.Nvidia == true ? ManagedLlamaRuntime.Cuda13 : hasVulkan && adapters.Length > 0 ? ManagedLlamaRuntime.Vulkan : ManagedLlamaRuntime.Cpu)),
            HorizontalAlignment = HorizontalAlignment.Stretch
        });
        string SelectedBackend() => ManagedLlamaRuntime.Backends[Math.Max(0, llamaBackend.SelectedIndex)];
        var customPath = Text("", 12);
        var chooseCustom = Button("Choose llama-server.exe", async (_, _) => await PickRuntime(false));
        var cancelLlama = Button("Cancel runtime download", (_, _) => aiOperation?.Cancel());
        cancelLlama.Visibility = Visibility.Collapsed;
        var installLlama = Button("Set up llama.cpp", async (_, _) =>
        {
            if (aiOperation != null) return;
            if (!readable) { await Notice("Model settings", "Repair model-library.json before setting up the runtime."); return; }
            string backend = SelectedBackend();
            using var ct = new CancellationTokenSource();
            aiOperation = ct;
            runtimeBusy?.Invoke(true);
            cancelLlama.Visibility = Visibility.Visible;
            Selection();
            try
            {
                await ManagedLlamaRuntime.Install(backend, message => DispatcherQueue.TryEnqueue(() =>
                {
                    if (aiOperation == ct) llamaProgress.Text = message;
                }), ct.Token);
                settings = settings with { UseManagedLlama = true, ManagedCuda = backend == ManagedLlamaRuntime.Cpu ? settings.ManagedCuda : backend };
                Save(0);
                if (backend == ManagedLlamaRuntime.Cpu) device.SelectedIndex = 1;
                else if (device.SelectedIndex == 1) device.SelectedIndex = 0;
                llamaProgress.Text = $"{ManagedLlamaRuntime.Name(backend)} is ready. Return to Library to start your model.";
                activity.Severity = InfoBarSeverity.Success;
                activity.Message = llamaProgress.Text;
                activity.IsOpen = true;
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { llamaProgress.Text = "Runtime setup cancelled. You can retry from here."; }
            catch (Exception error) { llamaProgress.Text = "Runtime setup failed. " + error.Message; }
            finally
            {
                aiOperation = null;
                cancelLlama.Visibility = Visibility.Collapsed;
                runtimeBusy?.Invoke(false);
                ShowLocations();
                Selection();
            }
        }, true);
        void UpdateLlamaSetup()
        {
            string backend = SelectedBackend();
            string label = ManagedLlamaRuntime.Name(backend);
            bool installed = ManagedLlamaRuntime.Installed(backend) != null;
            llamaStatus.Text = LlamaSummary();
            customPath.Text = llama.Text.Length == 0 ? "No custom path saved." : llama.Text;
            installLlama.Content = installed ? $"Use {label}" : $"Download and use {label}";
            llamaDownload.Text = installed ? $"{label} is available locally." :
                $"{ManagedLlamaRuntime.DownloadSize(backend) / 1048576d:N0} MiB from llama.cpp’s official release. AI Gym verifies the download before using it.";
        }
        llamaBackend.SelectionChanged += (_, _) => UpdateLlamaSetup();
        var llamaPanel = Stack(Text("GGUF serving runtime", 19), llamaStatus,
            Text("Start a GGUF model to get a runtime recommendation for your GPU. Vulkan can run on AMD, Intel and NVIDIA with a compatible driver. Windows packages include a CPU build.", 12),
            llamaBackend, llamaDownload, installLlama, llamaProgress, cancelLlama,
            Button("Back to Library", (_, _) => views.SelectedIndex = 0),
            new Expander { Header = "Custom llama.cpp", Content = Stack(customPath, chooseCustom), HorizontalAlignment = HorizontalAlignment.Stretch });
        var pythonPath = Text("",12);
        pythonPath.SetBinding(TextBlock.TextProperty,new Microsoft.UI.Xaml.Data.Binding{Source=python,Path=new PropertyPath("Text")});
        var pythonPanel = Stack(Text("Transformers serving runtime",19), Text("Start a Python model to check your environment or install the runtime for your selected compute device.",12),
            pythonPath, Button("Choose Python runtime",async(_,_)=>await PickRuntime(true)));
        var basePath=new TextBox{Header="Base Python environment",IsReadOnly=true};basePath.SetBinding(TextBox.TextProperty,new Microsoft.UI.Xaml.Data.Binding{Source=python,Path=new PropertyPath("Text")});
        var changeBase=Button("Choose base Python",async(_,_)=>{if(aiOperation!=null)return;await PickRuntime(true);});
        var updateRuntimeBusy=runtimeBusy;runtimeBusy=busy=>{updateRuntimeBusy?.Invoke(busy);changeBase.IsEnabled=llamaBackend.IsEnabled=installLlama.IsEnabled=chooseCustom.IsEnabled=!busy;if(busy)quantizedSetup.IsExpanded=false;};
        var quantizedDetails=Stack(FormGrid(basePath,changeBase),quantizedSetup,setupHud);quantizedDetails.Visibility=Visibility.Collapsed;
        var setupScope=Stack(Display(Text("Setup scope",19)),Text("Downloads runtime packages into an isolated app-owned environment. Model weights are not downloaded, and the selected base Python environment is retained.",13),Text("Prerequisites",16),Text("Python 3.10–3.13\nCUDA-enabled PyTorch 2.8+\nTransformers 5.5.0\nGPT-QModel 7.0.0",13),Text("Compatibility is checked during setup and when the selected model starts. A saved path is not proof of readiness.",12),Text("When setup finishes",16),Text("Return to Library and choose Start & connect. Setup does not launch a model.",12));
        var runtimePages=new FrameworkElement[]{llamaPanel,pythonPanel,setupScope};var runtimeFrame=new Grid();foreach(var page in runtimePages)runtimeFrame.Children.Add(page);runtimeInspector.Content=runtimeFrame;

        bool refreshingRuntime=false;refreshRuntimeInventory=()=>{int selected=(runtimeList.SelectedItem as TableRow)?.Source is int index?index:0;refreshingRuntime=true;try{UpdateLlamaSetup();runtimeList.ItemsSource=new[]{new TableRow(0,"GGUF · llama.cpp",settings.UsesManagedLlama ? ManagedLlamaRuntime.Tag : llama.Text,LlamaSummary()),new TableRow(1,"Transformers · PyTorch",python.Text,File.Exists(python.Text)?"Path selected":"Choose environment"),new TableRow(2,"Quantized · GPTQ / AWQ",quantizedPython.Text,File.Exists(quantizedPython.Text)?"Path selected":"Setup available")};runtimeList.SelectedIndex=selected;}finally{refreshingRuntime=false;}};
        runtimeList.SelectionChanged+=(_,_)=>{int selected=(runtimeList.SelectedItem as TableRow)?.Source is int index?index:0;for(int i=0;i<runtimePages.Length;i++)runtimePages[i].Visibility=i==selected?Visibility.Visible:Visibility.Collapsed;quantizedDetails.Visibility=selected==2?Visibility.Visible:Visibility.Collapsed;if(selected==2&&!refreshingRuntime)quantizedSetup.IsExpanded=true;};
        selectRuntime=index=>runtimeList.SelectedIndex=index;
        var locationPage=InspectorLayout(Vertical(Stack(Text("Serving runtimes",17),ColumnTable(runtimeList,("Runtime","Values[0]",1.3),("Selected local path","Values[1]",2),("Status","Values[2]",1))),VerticalScroll(quantizedDetails)),VerticalScroll(runtimeInspector),"Selected runtime",focus=>focusRuntimeInspector=focus);refreshRuntimeInventory();
        registerDownloadedModel=async(job,reveal)=>
        {
            if(!registeredDownloads.TryGetValue(job.Id,out var models))
            {
                var inventory=await Task.Run(()=>ModelDiscovery.Scan([new("Downloaded · "+job.Repository,job.Folder)],CancellationToken.None));
                models=inventory.Models.Select(DownloadIdentity).ToArray();
                if(models.Length==0)models=[new(job.Name,job.Folder,"Downloaded · "+job.Repository,job.Format,"Inventory only",job.Total,"Files verified. This bundle is not recognized by a local serving adapter; inspect the model card and files.")];
                registeredDownloads[job.Id]=models;
                foreach(var m in models.Where(m=>m.Launchable))memoryProfiles[m.Path]=await Task.Run(()=>ModelMemory.Read(m,CancellationToken.None));
            }
            discovered=models.Concat(discovered).DistinctBy(m=>m.Path+"|"+m.AdapterPath,StringComparer.OrdinalIgnoreCase).ToArray();if(discovered.Length>0&&activity.Severity==InfoBarSeverity.Informational)activity.IsOpen=false;Render();Selection();
            if(reveal){Navigate("Models");views.SelectedIndex=0;search.Text="";resourceKind.SelectedIndex=0;Render();list.SelectedItem=(list.ItemsSource as IEnumerable<ModelResourceEntry>)?.FirstOrDefault(e=>e.File!=null&&models.Any(m=>m.Path==e.File.Model.Path));if(list.SelectedItem!=null)list.ScrollIntoView(list.SelectedItem);}
        };
        var acquisition=BuildModelAcquisition();
        var pages=new FrameworkElement[]{library,sessionPage,locationPage,acquisition.Discover,acquisition.Downloads}.Select(page=>new ContentControl{Content=page,HorizontalContentAlignment=HorizontalAlignment.Stretch,VerticalContentAlignment=VerticalAlignment.Stretch}).ToArray();var host=new Grid();foreach(var p in pages)host.Children.Add(p);
        var locationSummary=Text("",12);var managedLocations=Text("",12);
        var closeLocations=Button("Close",(_,_)=>{});
        var locationPanel=CardFrame(Vertical(Toolbar(Display(Text("Model locations",23)),closeLocations),VerticalScroll(Stack(DownloadStorage(),new Expander{Header="Managed model folders",Content=managedLocations,HorizontalAlignment=HorizontalAlignment.Stretch},Display(Text("Folders included in Library",20)),Text("Existing folders are indexed in place. Adding a folder does not copy its models.",12),ScrollTools(Row(add,remove)),locations,common,new Expander{Header="Common folders · availability",Content=folders,HorizontalAlignment=HorizontalAlignment.Stretch},locationSummary,Button("Scan library",async(_,_)=>{await Scan();locationSummary.Text=lastScan.HasValue?"Last scan · "+lastScan.Value.ToLocalTime().ToString("g"):"Not scanned yet";}),new Expander{Header="Scan details",Content=scanNotes,HorizontalAlignment=HorizontalAlignment.Stretch}))));
        var locationOverlay=new Grid{Visibility=Visibility.Collapsed};var shade=new Border{Background=new SolidColorBrush(Windows.UI.Color.FromArgb(75,0,0,0))};locationOverlay.Children.Add(shade);locationOverlay.Children.Add(locationPanel);locationPanel.HorizontalAlignment=HorizontalAlignment.Right;
        void LocationSurface(){locationPanel.Background=new SolidColorBrush(new Windows.UI.ViewManagement.AccessibilitySettings().HighContrast?new Windows.UI.ViewManagement.UISettings().UIElementColor(Windows.UI.ViewManagement.UIElementType.Window):root.ActualTheme==ElementTheme.Dark?Windows.UI.Color.FromArgb(255,21,51,50):Microsoft.UI.Colors.White);}
        root.ActualThemeChanged+=(_,_)=>LocationSurface();LocationSurface();
        void LocationWidth(){locationPanel.Width=host.ActualWidth<900?Math.Max(0,host.ActualWidth):Math.Min(560,host.ActualWidth);}
        host.SizeChanged+=(_,_)=>LocationWidth();host.Children.Add(locationOverlay);
        void CloseLocations(){locationOverlay.Visibility=Visibility.Collapsed;foreach(var page in pages)page.IsEnabled=true;folderTools.Focus(FocusState.Programmatic);}
        closeLocations.Click+=(_,_)=>CloseLocations();locationOverlay.KeyDown+=(_,e)=>{if(e.Key==Windows.System.VirtualKey.Escape){e.Handled=true;CloseLocations();}};
        openModelLocations=()=>{managedLocations.Text=string.Join("\n\n",(modelDownloads?.Snapshot()??[]).Where(j=>j.State=="Ready in library").Select(j=>j.Repository+" · Managed download\n"+j.Folder+"\n"+(Directory.Exists(j.Folder)?"Included · folder found":"Unavailable")));if(managedLocations.Text.Length==0)managedLocations.Text="Verified downloads are included automatically. No managed models yet.";ShowLocations();LocationSurface();refreshDownloadStorage?.Invoke();locationSummary.Text="Managed downloads · "+(modelDownloads?.Snapshot().Count(j=>j.State=="Ready in library")??0)+" verified bundles\n"+(lastScan.HasValue?"Last scan · "+lastScan.Value.ToLocalTime().ToString("g"):"Not scanned yet");LocationWidth();foreach(var page in pages)page.IsEnabled=false;locationOverlay.Visibility=Visibility.Visible;Fluent.Appear(locationPanel,12);closeLocations.Focus(FocusState.Programmatic);};
        foreach(var label in new[]{"Library","Running","Setup","Discover","Downloads"})views.Items.Add(new ViewOption{Header=label});
        void Show(){if(libraryLayout!=null)libraryLayout.RowSpacing=views.SelectedIndex is 3 or 4?0:10;if(libraryTop!=null)libraryTop.Visibility=views.SelectedIndex is 3 or 4?Visibility.Collapsed:Visibility.Visible;for(int i=0;i<pages.Length;i++){pages[i].Visibility=views.SelectedIndex==i?Visibility.Visible:Visibility.Collapsed;pages[i].IsEnabled=true;}locationOverlay.Visibility=Visibility.Collapsed;activity.Visibility=views.SelectedIndex is 3 or 4?Visibility.Collapsed:Visibility.Visible;}
        views.SelectionChanged+=(_,_)=>{Show();if(views.SelectedIndex>=0&&views.SelectedIndex<pages.Length)Fluent.Appear(pages[views.SelectedIndex],8);};Show();ShowLocations();Render();Selection();
        selectModelView=index=>views.SelectedIndex=index;
        common.Checked+=async(_,_)=>{try{Save();}catch(Exception e){await Notice("Model locations",e.Message);}};
        common.Unchecked+=async(_,_)=>{try{Save();}catch(Exception e){await Notice("Model locations",e.Message);}};
        refreshModelLibrary=()=>{Render();Selection();};
        // The title bar search lists every scanned chat model and saved connection; choosing one selects it in Library.
        modelSearchItems=()=>
        {
            var files=discovered.Where(x=>x.Task=="Chat").Select(m=>new ModelResourceEntry(new ModelLibraryCard(m,""),null));
            var saved=(Store.Read<List<AiEndpointProfile>>("ai-connections.json")??[]).Where(p=>p.ManagedCapability is null or AiCapability.Chat).Select(p=>new ModelResourceEntry(null,p));
            return files.Concat(saved).Select(e=>((e.File!=null?"Model · "+e.Title+" · "+e.File.Model.Format:"Connection · "+e.Title),(Action)(()=>
            {
                Navigate("Models");selectModelView?.Invoke(0);views.SelectedIndex=0;
                search.Text="";resourceKind.SelectedIndex=0;Render();
                if((list.ItemsSource as IEnumerable<ModelResourceEntry>)?.FirstOrDefault(x=>x.Key==e.Key) is {} match){list.SelectedItem=match;list.ScrollIntoView(match);}
            }))).ToArray();
        };
        cancelScan=Button("Cancel operation",(_,_)=>{scan?.Cancel();aiOperation?.Cancel();});cancelScan.Visibility=Visibility.Collapsed;
        var headerActions=ScrollTools(Row(Button("Scan library",async(_,_)=>await Scan()),folderTools,Button("Find models",(_,_)=>views.SelectedIndex=3),cancelScan));
        var header=new Grid {ColumnSpacing=12};header.ColumnDefinitions.Add(new(){Width=new GridLength(1,GridUnitType.Star)});header.ColumnDefinitions.Add(new(){Width=GridLength.Auto});header.Children.Add(title);Grid.SetColumn(headerActions,1);header.Children.Add(headerActions);
        var gpuName=Text("GPU · waiting for first reading",14);summary.Opacity=.86;
        gpuName.FontWeight=Microsoft.UI.Text.FontWeights.SemiBold;
        var gpuStats=Text("",13);
        var gpuMemory=BrandControl(new ProgressBar {Minimum=0,Maximum=100,Height=4,Visibility=Visibility.Collapsed});
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(gpuMemory,"Dedicated GPU memory used");
        var gpuDetails=Text("",12);
        var gpuProcesses=Text("",13);
        // Until the first driver reading arrives, a skeleton stands in for the figures and the memory bar.
        var gpuSkeleton=Fluent.Skeleton(.45);gpuStats.Visibility=Visibility.Collapsed;
        void ShowGpu()
        {
            UpdateFit();
            UpdateRuntime((list.SelectedItem as ModelResourceEntry)?.File?.Model);
            gpuSkeleton.Visibility=Visibility.Collapsed;gpuStats.Visibility=Visibility.Visible;
            var adapter = SelectedGpu();
            if (adapter == null)
            {
                gpuName.Text = "CPU available";
                gpuStats.Text = "Windows did not report a hardware GPU.";
                gpuMemory.Visibility = Visibility.Collapsed;
                gpuProcesses.Text = "No GPU detected.";
                gpuDetails.Text = "Use CPU to serve GGUF models with system RAM.";
                return;
            }
            var sample = SelectedGpuBudget();
            gpuName.Text = adapter.Name;
            if (sample?.Adapters.FirstOrDefault() is not { } gpu)
            {
                gpuStats.Text = adapter.DedicatedBytes >= 1UL << 30
                    ? $"{adapter.DedicatedBytes / (double)(1UL << 30):0.0} GiB dedicated memory"
                    : "Shared graphics memory";
                gpuStats.Text += " · Live memory budget unavailable";
                gpuMemory.Visibility = Visibility.Collapsed;
                gpuProcesses.Text = "Per-process readings are unavailable for this GPU.";
                gpuDetails.Text = "AI Gym checks the driver and model fit at launch. Shared graphics memory depends on available system RAM.";
                return;
            }
            string Memory(double? value)=>value.HasValue?$"{value.Value/1024:0.0} GiB":"Unavailable";
            gpuStats.Text = gpu.UsedMiB.HasValue
                ? $"GPU {(gpu.Load.HasValue ? $"{gpu.Load:0}%" : "—")} · VRAM {Memory(gpu.UsedMiB)} used / {Memory(gpu.TotalMiB)} total · {Memory(gpu.FreeMiB)} free"
                : $"Vulkan memory budget · {Memory(gpu.FreeMiB)} available / {Memory(gpu.TotalMiB)} total";
            bool memoryAvailable=gpu.UsedMiB.HasValue && gpu.TotalMiB>0;
            gpuMemory.Visibility=memoryAvailable?Visibility.Visible:Visibility.Collapsed;
            if(memoryAvailable)gpuMemory.Value=Math.Clamp(gpu.UsedMiB!.Value/gpu.TotalMiB!.Value*100,0,100);
            var processes=sample.Processes.Where(x=>x.GpuId==gpu.Id).ToArray();
            gpuProcesses.Text = gpu.UsedMiB == null ? "Vulkan reports a memory budget for the selected device." :
                sample.ProcessError ?? (processes.Length==0?"No compute processes reported.":string.Join("\n",processes.Select(x=>$"{x.Name} · PID {x.Pid} · {(x.MemoryMiB.HasValue?Memory(x.MemoryMiB):"VRAM unavailable")}")));
            gpuDetails.Text=$"Updated {sample.At.ToLocalTime():T} · Refreshes while Models is open.\nMemory available at launch can vary with system load and driver allocations.";
        }
        var gpuDetailsButton=Button("GPU details",(_,_)=>{});
        var gpuFlyoutBody=Stack(Display(Text("Selected graphics adapter",20)),gpuProcesses,gpuDetails);
        gpuFlyoutBody.Width=360;
        gpuDetailsButton.Flyout=Fluent.Acrylic(new Flyout {Content=new ScrollViewer {Content=gpuFlyoutBody,MaxHeight=360,HorizontalScrollBarVisibility=ScrollBarVisibility.Disabled,VerticalScrollBarVisibility=ScrollBarVisibility.Auto}});
        var gpuHeader=new Grid {ColumnSpacing=12};
        gpuHeader.ColumnDefinitions.Add(new(){Width=new GridLength(1,GridUnitType.Star)});gpuHeader.ColumnDefinitions.Add(new(){Width=GridLength.Auto});
        gpuHeader.Children.Add(gpuName);Grid.SetColumn(gpuDetailsButton,1);gpuHeader.Children.Add(gpuDetailsButton);
        var gpuPanel=Card(Stack(gpuHeader,gpuSkeleton,gpuStats,gpuMemory));
        gpuPanel.Padding=new Thickness(14,10,14,10);
        var context=Stack(summary,gpuPanel,scanProgress,activity);
        var top=Stack(header,caption,views,context);
        libraryTop=context;Show();
        var layout=Vertical(top,host);libraryLayout=layout;Show();
        var gpuTimer=new DispatcherTimer {Interval=TimeSpan.FromSeconds(5)};
        CancellationTokenSource? gpuRead=null;bool gpuClosed=false;
        async Task RefreshGpu()
        {
            if(gpuClosed || currentRoute!="Models and connections" || layout.Visibility!=Visibility.Visible || gpuRead!=null)return;
            using var ct=new CancellationTokenSource();gpuRead=ct;
            try
            {
                var adapter = SelectedGpu();
                var sample = adapter?.Nvidia == true ? await GpuTelemetry.Read(ct.Token) : null;
                var vulkan = adapter != null && RecommendedBuild(adapter, sample) == ManagedLlamaRuntime.Vulkan &&
                    ManagedLlamaRuntime.Installed(ManagedLlamaRuntime.Vulkan) is { } runtime
                    ? await GpuTelemetry.ReadVulkan(runtime, adapter, ct.Token) : null;
                if(gpuClosed || ct.IsCancellationRequested)return;
                gpuSample = sample;
                vulkanSample = vulkan;
                ShowGpu();
            }
            catch(OperationCanceledException) { }
            finally {gpuRead=null;}
        }
        device.SelectionChanged += async (_, _) => { ShowGpu(); await RefreshGpu(); };
        gpuTimer.Tick+=async(_,_)=>await RefreshGpu();
        layout.RegisterPropertyChangedCallback(UIElement.VisibilityProperty,async(_,_)=>
        {
            if(layout.Visibility==Visibility.Visible && !gpuClosed){gpuTimer.Start();await RefreshGpu();}
            else {gpuTimer.Stop();gpuRead?.Cancel();}
        });
        layout.Loaded+=async(_,_)=>{if(layout.Visibility==Visibility.Visible){gpuTimer.Start();await RefreshGpu();}};
        Closed+=(_,_)=>{gpuClosed=true;gpuTimer.Stop();gpuRead?.Cancel();};
        layout.Loaded+=async(_,_)=>{if(scanned)return;scanned=true;await Scan();};
        root.Unloaded+=(_,_)=>{scan?.Cancel();modelServing.Dispose();};
        return layout;
    }
}




