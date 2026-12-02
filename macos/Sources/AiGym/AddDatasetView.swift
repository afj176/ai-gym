import AiGymCore
import SwiftUI

/// Add a dataset from your own files, Hugging Face or Kaggle: find the data, turn its rows into conversations, then check and save.
/// AddDatasetSession (AiGymCore) holds every rule and text; this view only draws it and runs its jobs off the main thread.
/// Shown in place of the dataset detail on the Datasets page, as Windows does (MainWindow.GymAddDataset.cs).
struct AddDatasetView: View {
    @Environment(\.gym) var gym
    @Binding var session: AddDatasetSession
    @Binding var notice: Notice?
    /// The view's width, so the check step can use two columns as Windows' TwoPane does (one when narrower than 760).
    @State private var width: CGFloat = 0
    @State private var dropTargeted = false
    let saved: (Dataset) -> Void
    let closed: () -> Void

    var body: some View {
        content
            .background(GeometryReader { geo in Color.clear.onAppear { width = geo.size.width }.onChange(of: geo.size.width) { _, value in width = value } })
    }

    var content: some View {
        VStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Eyebrow("Add a dataset")
                Heading("Turn your own files into conversations", size: 22)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if session.stage == .mapping {
                sourcePicker
                switch session.source {
                case .files:
                    filesCard
                    if let item = session.current {
                        previewCard(item)
                        mappingCard(item)
                        resultCard()
                    }
                    HStack(spacing: 10) {
                        Button("Check and save") { runCheck(session.startCheck()) }.buttonStyle(.borderedProminent).disabled(!session.ready)
                        Button("Cancel") { closed() }
                        Muted(session.mapReason, small: true)
                    }
                case .hub:
                    hubSearchCard
                    if let opened = session.hub.opened { hubReviewCard(opened) }
                    HStack { Button("Cancel") { closed() }; Spacer() }
                case .kaggle:
                    kaggleSearchCard
                    if let opened = session.kaggle.opened { kaggleDetailCard(opened) }
                    HStack { Button("Cancel") { closed() }; Spacer() }
                }
            } else {
                if width >= 760 {
                    // Left: Check and Length in tokens; right: How many to keep, Split and Save, at 6 to 5.
                    HStack(alignment: .top, spacing: 16) {
                        VStack(spacing: 16) { checkCard; tokenCard }.frame(width: (width - 16) * 6 / 11)
                        VStack(spacing: 16) { sizeCard; splitCard; saveCard }.frame(maxWidth: .infinity)
                    }
                    .disabled(session.saving)
                } else {
                    Group {
                        checkCard
                        tokenCard
                        sizeCard
                        splitCard
                        saveCard
                    }
                    .disabled(session.saving)
                }
            }
        }
    }

    // MARK: Source

    var sourcePicker: some View {
        HStack(spacing: 8) {
            ForEach(Array(AddDatasetSession.sources.enumerated()), id: \.offset) { _, choice in
                Button { session.choose(choice.source) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(choice.title).font(.system(size: 14, weight: .bold))
                        Muted(choice.detail, small: true)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(session.source == choice.source ? gym.tint : gym.raised))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(session.source == choice.source ? gym.accent : gym.border))
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Step 1

    var filesCard: some View {
        Card {
            Eyebrow("Step 1")
            Heading("Your files")
            Muted("Add several files to combine them into one dataset; each is mapped on its own.")
            if session.items.isEmpty {
                dropZone
                knownShapes
            } else {
                ForEach(session.items) { item in
                    Button { session.select(item.id) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.table.file).font(.system(size: 14, weight: .bold)).lineLimit(1).truncationMode(.middle)
                            Muted(AddDatasetSession.fileSummary(item), small: true)
                            HStack(spacing: 6) {
                                ForEach(Array(AddDatasetSession.pills(item).enumerated()), id: \.offset) { _, pill in Pill(pill.text, color: toneColor(pill.tone)) }
                            }
                        }
                        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(session.selectedID == item.id ? gym.tint : Color.clear))
                    }
                    .buttonStyle(.plain)
                }
                HStack(spacing: 8) {
                    Button("Add files") { addFiles() }.disabled(session.loading)
                    Button("Remove file") { session.removeSelected() }.disabled(session.current == nil)
                }
            }
            if session.loading { Muted("Reading files…", small: true) }
            Muted(AddDatasetSession.privacy, small: true)
        }
    }

    /// "Drop files here": dropped files are added as Choose files adds them; other file types are warned about.
    var dropZone: some View {
        VStack(spacing: 10) {
            Text(DatasetDrop.title).font(.system(size: 18, weight: .bold))
            Muted(DatasetDrop.hint).multilineTextAlignment(.center)
            Button("Choose files") { addFiles() }.buttonStyle(.borderedProminent).disabled(session.loading)
        }
        .padding(20).frame(maxWidth: .infinity, minHeight: 180)
        .background(RoundedRectangle(cornerRadius: 14).fill(gym.tint.opacity(dropTargeted ? 0.9 : 0.55)))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(gym.accent, style: StrokeStyle(lineWidth: 2, dash: [8, 6])))
        .dropDestination(for: URL.self) { urls, _ in
            let accepted = DatasetDrop.accepted(urls.filter(\.isFileURL))
            if accepted.isEmpty { notice = Notice(text: DatasetDrop.unsupported, tone: .warn) } else { openSources(accepted, session: $session, notice: $notice) }
            return true
        } isTargeted: { dropTargeted = $0 }
    }

    var knownShapes: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Shapes AI Gym recognises").font(.system(size: 14, weight: .semibold))
            Muted("Detected from the columns or keys. Anything else is mapped by hand.", small: true)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 8)], spacing: 8) {
                ForEach(Array(Self.known.enumerated()), id: \.offset) { _, shape in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(shape.0).font(.system(size: 13, weight: .semibold))
                        Text(shape.1).font(.system(.caption, design: .monospaced)).foregroundStyle(gym.muted).lineLimit(2)
                    }
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(gym.raised))
                }
            }
        }
    }

    static let known: [(String, String)] = [
        ("Messages", "{\"messages\":[{\"role\":\"user\",…},{\"role\":\"assistant\",…}]}"),
        ("ShareGPT", "{\"conversations\":[{\"from\":\"human\",…},{\"from\":\"gpt\",…}]}"),
        ("Alpaca", "{\"instruction\":…,\"input\":…,\"output\":…}"),
        ("Prompt and response columns", "question, answer · prompt, completion"),
        ("One row per turn", "ticket_id, sent_at, speaker, text"),
        ("Threads by parent ID", "message_id, parent_id, role, text"),
    ]

    // MARK: Hugging Face

    var hubSearchCard: some View {
        Card {
            Eyebrow("Step 1")
            Heading("Find a dataset on Hugging Face")
            Muted(HubPanel.about)
            HStack(spacing: 8) {
                TextField("Search datasets, or paste owner/name", text: $session.hub.query).frame(minWidth: 320).onSubmit { hubSearch() }
                Button("Search") { hubSearch() }.buttonStyle(.borderedProminent).disabled(session.hub.searching)
            }
            HStack(spacing: 14) {
                Picker("Task", selection: $session.hub.task) {
                    ForEach(Array(HubPanel.tasks.enumerated()), id: \.offset) { Text($0.element.label).tag($0.offset) }
                }
                .frame(width: 240)
                Picker("Licence", selection: $session.hub.license) {
                    ForEach(Array(HubPanel.licenses.enumerated()), id: \.offset) { Text($0.element.label).tag($0.offset) }
                }
                .frame(width: 220)
                Toggle("Hide gated", isOn: $session.hub.hideGated)
            }
            Muted(session.hub.status, small: true)
            if !session.hub.results.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(session.hub.results.enumerated()), id: \.offset) { _, dataset in
                            Button { hubOpen(dataset) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(dataset.id).font(.system(size: 14, weight: .bold)).lineLimit(1).truncationMode(.middle)
                                    Muted(HubPanel.resultDetail(dataset), small: true)
                                    pills(HubPanel.resultPills(dataset))
                                }
                                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 8).fill(session.hub.opened?.id == dataset.id ? gym.tint : Color.clear))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
        }
    }

    @ViewBuilder
    func hubReviewCard(_ opened: HubDataset) -> some View {
        Card {
            Heading(opened.id)
            if let page = HubDatasetClient.page(opened.id) { Link("Open on Hugging Face", destination: page).font(.system(size: 13)) }
            if session.hub.reviewing { Muted("Reading the dataset's details…") }
            if let error = session.hub.reviewError {
                Text(error).font(.system(size: 13)).foregroundStyle(gym.danger).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            if session.hub.review != nil {
                pills(session.hub.factPills)
                ForEach(Array(session.hub.factNotes.enumerated()), id: \.offset) { _, note in Muted(note, small: true) }
                Picker("Subset and split", selection: Binding(get: { session.hub.splitIndex }, set: { hubPreview(session.hub.chooseSplit($0)) })) {
                    ForEach(Array(session.hub.splitTitles.enumerated()), id: \.offset) { Text($0.element).tag($0.offset) }
                }
                .frame(width: 460).disabled(session.hub.reading)
                let grid = session.hub.previewGrid
                table(grid.columns, grid.types, grid.rows)
                Muted(session.hub.previewNote, small: true)
                HStack(spacing: 12) {
                    Button("Download and map columns") { hubRead() }.buttonStyle(.borderedProminent).disabled(!session.hub.canRead)
                    if session.hub.reading {
                        ProgressView(value: session.hub.progress).frame(width: 220)
                        Button("Stop") { session.hub.stop() }
                    }
                    Muted(session.hub.note, small: true)
                }
            }
        }
    }

    // MARK: Kaggle

    var kaggleSearchCard: some View {
        Card {
            Eyebrow("Step 1")
            Heading("Find a dataset on Kaggle")
            Muted(KagglePanel.about)
            HStack(spacing: 8) {
                TextField("Search datasets, or paste owner/name", text: $session.kaggle.query).frame(minWidth: 320).onSubmit { kaggleSearch() }
                Button("Search") { kaggleSearch() }.buttonStyle(.borderedProminent).disabled(session.kaggle.searching)
            }
            Muted(session.kaggle.status, small: true)
            if !session.kaggle.results.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(session.kaggle.results.enumerated()), id: \.offset) { _, dataset in
                            Button { kaggleOpen(dataset) } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(KagglePanel.title(dataset)).font(.system(size: 14, weight: .bold)).lineLimit(1).truncationMode(.tail)
                                    Muted(KagglePanel.resultDetail(dataset), small: true)
                                    pills(KagglePanel.resultPills(dataset))
                                }
                                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 8).fill(session.kaggle.opened?.ref == dataset.ref ? gym.tint : Color.clear))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
        }
    }

    @ViewBuilder
    func kaggleDetailCard(_ opened: KaggleDataset) -> some View {
        Card {
            Heading(KagglePanel.title(opened))
            if let page = KaggleClient.page(opened.ref) { Link("Open on Kaggle", destination: page).font(.system(size: 13)) }
            if session.kaggle.viewing { Muted("Reading the dataset's files…") }
            if let error = session.kaggle.viewError {
                Text(error).font(.system(size: 13)).foregroundStyle(gym.danger).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            if session.kaggle.dataset != nil {
                Muted(session.kaggle.factLine, small: true)
                pills(session.kaggle.factPills)
                ForEach(Array(session.kaggle.factNotes.enumerated()), id: \.offset) { _, note in Muted(note, small: true) }
                Text("Choose the file to import").font(.system(size: 13.5, weight: .semibold))
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(session.kaggle.files.enumerated()), id: \.offset) { i, file in
                            Button { session.kaggle.chooseFile(i) } label: {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(file.name).font(.system(size: 13.5)).lineLimit(1).truncationMode(.middle)
                                    Muted(KagglePanel.fileDetail(file), small: true)
                                }
                                .padding(.horizontal, 8).padding(.vertical, 5).frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 8).fill(session.kaggle.fileIndex == i ? gym.tint : Color.clear))
                            }
                            .buttonStyle(.plain).disabled(!KagglePanel.choosable(file) || session.kaggle.downloading)
                        }
                    }
                }
                .frame(maxHeight: 240)
                Muted(KagglePanel.noPreview, small: true)
            }
            HStack(spacing: 12) {
                if session.kaggle.dataset != nil {
                    Button("Download and preview") { kaggleDownload() }.buttonStyle(.borderedProminent).disabled(!session.kaggle.canDownload)
                }
                if session.kaggle.downloading {
                    ProgressView(value: session.kaggle.progress).frame(width: 220)
                    Button("Stop") { session.kaggle.stop() }
                }
                Muted(session.kaggle.note, small: true)
            }
        }
    }

    func pills(_ list: [(text: String, tone: AddDatasetSession.Tone)]) -> some View {
        HStack(spacing: 6) {
            ForEach(Array(list.enumerated()), id: \.offset) { _, pill in Pill(pill.text, color: toneColor(pill.tone)) }
        }
    }

    /// Column names with a note under each, then the rows, side by side and scrolled sideways, as the file preview draws them.
    func table(_ names: [String], _ notes: [String], _ rows: [[String]]) -> some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 18) {
                ForEach(Array(names.enumerated()), id: \.offset) { c, name in
                    VStack(alignment: .leading, spacing: 6) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                            Text(c < notes.count ? notes[c] : "").font(.system(size: 11)).foregroundStyle(gym.muted).lineLimit(1)
                        }
                        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                            Text(c < row.count ? row[c] : "").font(.system(size: 12.5)).lineLimit(1).truncationMode(.tail)
                        }
                    }
                    .frame(maxWidth: 320, alignment: .leading)
                }
            }
            .padding(.bottom, 6)
        }
    }

    // MARK: Preview

    @ViewBuilder
    func previewCard(_ item: AddDatasetSession.Item) -> some View {
        let columns = AddDatasetSession.previewColumns(item)
        let rows = AddDatasetSession.previewRows(item)
        Card {
            Heading(item.table.file)
            Text(AddDatasetSession.whyText(item)).font(.system(size: 13.5)).frame(maxWidth: .infinity, alignment: .leading)
                .padding(12).background(RoundedRectangle(cornerRadius: 10).fill(gym.tint))
            if AddDatasetSession.isDelimited(item) {
                HStack(spacing: 14) {
                    Picker("Delimiter", selection: Binding(get: { session.delimiterIndex(item) }, set: { reread(session.startReread(item.id, delimiter: $0)) })) {
                        ForEach(Array(AddDatasetSession.delimiters.enumerated()), id: \.offset) { Text($0.element.label).tag($0.offset) }
                    }
                    .frame(width: 220)
                    Toggle("First row is the header", isOn: Binding(get: { session.header(item) }, set: { reread(session.startReread(item.id, header: $0)) }))
                    if session.rereading { ProgressView().controlSize(.small) }
                }
            }
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 18) {
                    ForEach(Array(columns.enumerated()), id: \.offset) { c, column in
                        VStack(alignment: .leading, spacing: 6) {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(column.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                                Text(column.note).font(.system(size: 11)).foregroundStyle(gym.muted).lineLimit(1)
                            }
                            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                                Text(row[c]).font(.system(size: 12.5)).lineLimit(1).truncationMode(.tail)
                            }
                        }
                        .frame(maxWidth: 320, alignment: .leading)
                    }
                }
                .padding(.bottom, 6)
            }
            Muted(AddDatasetSession.previewNote(item), small: true)
            if let issues = AddDatasetSession.issuesText(item) {
                Text(issues).font(.system(size: 12)).foregroundStyle(gym.warning).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
        }
    }

    // MARK: Step 2

    @ViewBuilder
    func mappingCard(_ item: AddDatasetSession.Item) -> some View {
        let map = item.mapping
        Card {
            Eyebrow("Step 2")
            Heading("Turn rows into conversations")
            Muted("AI Gym fills this in from the columns it recognises. Change anything that is wrong.")
            VStack(alignment: .leading, spacing: 10) {
                Picker("Shape of the data", selection: Binding(get: { map.shape }, set: { convert(session.chooseShape($0)) })) {
                    ForEach(Array(SourceShapes.all.enumerated()), id: \.offset) { _, shape in Text("\(shape.title) · \(shape.hint)").tag(shape.id) }
                }
                ForEach(session.columnFields, id: \.title) { field in
                    Picker(field.title, selection: Binding<String?>(get: { map[keyPath: field.key] }, set: { convert(session.setColumn(field, $0)) })) {
                        Text(field.optional ? "None" : "Choose a column").tag(nil as String?)
                        ForEach(Array(item.table.columns.enumerated()), id: \.offset) { _, name in Text(name).tag(name as String?) }
                    }
                }
                if let note = session.threadsNote { Muted(note, small: true) }
            }
            if !session.roles.isEmpty {
                Text("Who is who").font(.system(size: 13, weight: .semibold))
                ForEach(session.roles, id: \.name) { role in
                    Picker(role.name, selection: Binding(get: { role.role }, set: { convert(session.setRole(role.name, $0)) })) {
                        ForEach(AddDatasetSession.roleChoices, id: \.self) { Text($0).tag($0) }
                    }
                    .frame(width: 360)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Picker("Entity · decides the train / held-out split", selection: Binding<String?>(get: { map.entityColumn }, set: { convert(session.setEntity($0)) })) {
                    Text(session.entityNone).tag(nil as String?)
                    ForEach(Array(item.table.columns.enumerated()), id: \.offset) { _, name in Text(name).tag(name as String?) }
                }
                Muted(session.entityNote, small: true)
            }
            TextField("System prompt · optional, added to conversations that have no system message",
                      text: Binding(get: { map.systemPrompt }, set: { value in convert(session.edit { $0.systemPrompt = value }) }))
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Join back-to-back turns from the same speaker into one message",
                       isOn: Binding(get: { map.joinTurns }, set: { value in convert(session.edit { $0.joinTurns = value }) }))
                Toggle("Drop turns after the last assistant reply, so every conversation ends on the assistant",
                       isOn: Binding(get: { map.trimTrailing }, set: { value in convert(session.edit { $0.trimTrailing = value }) }))
                Toggle("Split conversations longer than 64 messages after an assistant reply",
                       isOn: Binding(get: { map.splitLong }, set: { value in convert(session.edit { $0.splitLong = value }) }))
            }
            ForEach(Array(session.rules.enumerated()), id: \.offset) { _, rule in
                ruleEditor(rule.kind, title: rule.title, hint: rule.hint, columns: item.table.columns)
            }
        }
    }

    @ViewBuilder
    func ruleEditor(_ kind: AddDatasetSession.RuleKind, title: String, hint: String, columns: [String]) -> some View {
        let rule = session.rule(kind)
        let op = rule?.op ?? "="
        let value = rule?.value ?? ""
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Picker(title, selection: Binding<String?>(get: { rule?.column }, set: { convert(session.setRule(kind, column: $0, op: op, value: value)) })) {
                    Text("None").tag(nil as String?)
                    ForEach(Array(columns.enumerated()), id: \.offset) { _, name in Text(name).tag(name as String?) }
                }
                .frame(width: 380)
                Picker("Comparison", selection: Binding(get: { op }, set: { convert(session.setRule(kind, column: rule?.column, op: $0, value: value)) })) {
                    ForEach(AddDatasetSession.ruleOps, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden().frame(width: 110).disabled(rule == nil)
                TextField("Value", text: Binding(get: { value }, set: { convert(session.setRule(kind, column: rule?.column, op: op, value: $0)) }))
                    .frame(width: 140).disabled(rule == nil || op == "empty" || op == "not empty")
            }
            Muted(hint, small: true)
        }
    }

    @ViewBuilder
    func resultCard() -> some View {
        let result = session.result
        Card {
            HStack(alignment: .top) {
                Heading(result.title)
                if result.failed { Pose(moment: "datasets.issues", width: 96) }
            }
            ForEach(Array(result.lines.enumerated()), id: \.offset) { _, line in
                if result.failed {
                    Text(line).font(.system(size: 13)).foregroundStyle(gym.danger).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                } else {
                    Muted(line)
                }
            }
            HStack(spacing: 8) {
                Button("Previous") { session.previous() }.disabled(!session.canGoBack)
                Text(session.counter).font(.system(size: 13))
                Button("Next") { session.next() }.disabled(!session.canGoForward)
                if let example = session.example { Muted("Entity · \(example.entity)", small: true) }
            }
            if let example = session.example {
                ForEach(Array(example.messages.enumerated()), id: \.offset) { _, message in
                    VStack(alignment: .leading, spacing: 4) {
                        Eyebrow(AddDatasetSession.label(message))
                        Text(message.content).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(10).background(RoundedRectangle(cornerRadius: 10).fill(gym.raised))
                }
            }
        }
    }

    // MARK: Step 3

    var checkCard: some View {
        Card {
            Eyebrow("Step 3")
            Heading("Check")
            Muted("The same rules as a JSONL import, applied to every file together.")
            if session.report == nil { Muted("Checking…", small: true) }
            ForEach(Array(session.checkRows.enumerated()), id: \.offset) { _, row in
                HStack {
                    Text(row.label).font(.system(size: 13.5, weight: row.strong ? Font.Weight.semibold : Font.Weight.regular)).foregroundStyle(row.strong ? gym.ink : gym.muted)
                    Spacer()
                    Text(row.value).font(.system(size: 13.5, weight: row.strong ? Font.Weight.semibold : Font.Weight.regular))
                }
            }
            Toggle("Emails and phone numbers: replace with [EMAIL] and [PHONE] (off: keep as written)",
                   isOn: Binding(get: { session.maskPersonal }, set: { session.maskPersonal = $0; runCheck(session.recheck()) }))
            Muted(session.personalText, small: true)
        }
    }

    /// Length in tokens: counted with Training lab's base model and Python, as training counts them.
    var tokenCard: some View {
        Card {
            Heading("Length in tokens")
            HStack(spacing: 12) {
                Picker("Training length", selection: Binding(get: { session.tokenLengthIndex }, set: { runCheck(session.chooseTokenLength($0)) })) {
                    ForEach(Array(AddDatasetSession.tokenLengthTitles.enumerated()), id: \.offset) { Text($0.element).tag($0.offset) }
                }
                .frame(width: 240)
                Button("Count tokens") { countTokens() }.disabled(!session.canCountTokens)
                if session.countingTokens { ProgressView().controlSize(.small) }
            }
            if let bars = session.tokenBars {
                GeometryReader { geo in
                    let peak = CGFloat(max(1, bars.map(\.count).max() ?? 1))
                    HStack(alignment: .bottom, spacing: 3) {
                        ForEach(Array(bars.enumerated()), id: \.offset) { _, bar in
                            RoundedRectangle(cornerRadius: 2).fill(bar.over ? gym.heldOut : gym.accent)
                                .frame(height: bar.count == 0 ? 0 : max(2, geo.size.height * CGFloat(bar.count) / peak))
                        }
                    }
                    .frame(maxHeight: .infinity, alignment: .bottom)
                }
                .frame(height: 72)
                .accessibilityElement()
                .accessibilityLabel(session.tokenBarsLabel)
            }
            Muted(session.tokenStats, small: true)
            if session.tokens != nil {
                Toggle(AddDatasetSession.leaveLongTitle, isOn: Binding(get: { session.leaveLong }, set: { runCheck(session.setLeaveLong($0)) }))
            }
        }
    }

    var sizeCard: some View {
        Card {
            Heading("How many to keep")
            HStack(spacing: 6) {
                ForEach(Array(AddDatasetSession.presets.enumerated()), id: \.offset) { _, preset in
                    if session.keep == preset.size {
                        Button(preset.label) { runCheck(session.choosePreset(preset.size)) }.buttonStyle(.borderedProminent)
                    } else {
                        Button(preset.label) { runCheck(session.choosePreset(preset.size)) }.buttonStyle(.bordered)
                    }
                }
            }
            HStack(spacing: 14) {
                Stepper("Conversations to keep: \(AddDatasetSession.n(session.exact))",
                        value: Binding<Int>(get: { session.exact }, set: { runCheck(session.setExact($0)) }), in: 2...Datasets.maxExamples, step: 500)
                TextField("Exact number", value: Binding<Int>(get: { session.exact }, set: { runCheck(session.setExact($0)) }), format: IntegerFormatStyle<Int>())
                    .frame(width: 110)
                TextField("Seed", text: $session.seed).frame(width: 110).onSubmit { runCheck(session.recheck()) }
            }
            Muted(session.sizeNote, small: true)
            if let warning = session.sizeWarning {
                Text(warning).font(.system(size: 12.5)).foregroundStyle(gym.warning).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    var splitCard: some View {
        Card {
            Heading("Split")
            // The held-out side: a fifth of the entities, or a file of the user's own.
            HStack(spacing: 8) {
                ForEach(Array(AddDatasetSession.splitChoices.enumerated()), id: \.offset) { _, choice in
                    Button { runCheck(session.chooseOwnSplit(choice.own)) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(choice.title).font(.system(size: 14, weight: .bold))
                            Muted(choice.detail, small: true)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 10).fill(session.ownSplit == choice.own ? gym.tint : gym.raised))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(session.ownSplit == choice.own ? gym.accent : gym.border))
                    }
                    .buttonStyle(.plain)
                }
            }
            if session.showsHeldOutPicker {
                Picker("Held-out file", selection: Binding(get: { session.heldOutIndex ?? 0 }, set: { runCheck(session.chooseHeldOutFile($0)) })) {
                    ForEach(Array(session.items.enumerated()), id: \.offset) { Text($0.element.table.file).tag($0.offset) }
                }
                .frame(width: 360)
            }
            if let hint = session.splitHint { Muted(hint, small: true) }
            if let report = session.report, report.examples.count > 0 {
                GeometryReader { geo in
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 6).fill(gym.accent).frame(width: max(20, (geo.size.width - 4) * CGFloat(report.training) / CGFloat(report.examples.count)))
                        RoundedRectangle(cornerRadius: 6).fill(gym.heldOut)
                    }
                }
                .frame(height: 10)
                Muted("\(AddDatasetSession.n(report.training)) training · \(AddDatasetSession.n(report.heldOut)) held out", small: true)
            }
            Muted(session.splitNote, small: true)
        }
    }

    var saveCard: some View {
        Card {
            TextField("Dataset name", text: $session.name)
            HStack(spacing: 10) {
                Button("Save and review examples") { save() }.buttonStyle(.borderedProminent).disabled(!session.canSave)
                Button("Back to mapping") { session.back() }
                Muted(session.saveReason, small: true)
                if session.blocker != nil { Pose(moment: "datasets.issues", width: 96) }
            }
            Muted("The dataset opens for the usual review. A record of its files, mapping and seed is kept beside it, so the same dataset can be built again.", small: true)
        }
    }

    // MARK: Behaviour

    func toneColor(_ tone: AddDatasetSession.Tone) -> Color? {
        switch tone { case .accent: return gym.accent; case .neutral: return nil; case .warn: return gym.warning; case .danger: return gym.danger }
    }

    func addFiles() {
        let urls = chooseFiles("Add files to this dataset", extensions: AddDatasetSession.fileTypes)
        if !urls.isEmpty { openSources(urls, session: $session, notice: $notice) }
    }

    func convert(_ job: AddDatasetSession.ConvertJob?) {
        guard let job else { return }
        runInBackground({ job.perform() }, done: { result in session.finish(job, result) }, failed: { _ in })
    }

    func runCheck(_ job: AddDatasetSession.CheckJob?) {
        guard let job else { return }
        runInBackground({ job.perform() }, done: { report in session.finish(job, report) }, failed: { _ in })
    }

    func countTokens() {
        runInBackground({ DatasetTokens.trainingChoice() }, done: { choice in
            guard let job = session.countTokens(python: choice.python, baseModel: choice.baseModel) else { return }
            runInBackground({ job.perform() }, done: { result in runCheck(session.finish(job, result)) }, failed: { _ in })
        }, failed: { _ in })
    }

    func hubSearch() {
        guard let job = session.hub.search() else { return }
        runInBackground({ job.perform() }, done: { result in session.hub.finish(job, result) }, failed: { _ in })
    }

    func hubOpen(_ dataset: HubDataset) {
        let job = session.hub.open(dataset)
        runInBackground({ job.perform() }, done: { result in hubPreview(session.hub.finish(job, result)) }, failed: { _ in })
    }

    func hubPreview(_ job: SourceJob<Result<HubPreview, Error>>?) {
        guard let job else { return }
        runInBackground({ job.perform() }, done: { result in session.hub.finish(job, result) }, failed: { _ in })
    }

    func hubRead() {
        guard let job = session.hub.read() else { return }
        let binding = $session
        runInBackground({ job.perform(progress: { fraction in Task { @MainActor in binding.wrappedValue.hub.progressed(job, fraction) } }) },
                        done: { result in if let text = session.finishHub(job, result) { notice = Notice(text: text, tone: .warn) } }, failed: { _ in })
    }

    func kaggleSearch() {
        guard let job = session.kaggle.search() else { return }
        runInBackground({ job.perform() }, done: { result in session.kaggle.finish(job, result) }, failed: { _ in })
    }

    func kaggleOpen(_ dataset: KaggleDataset) {
        let job = session.kaggle.open(dataset)
        runInBackground({ job.perform() }, done: { result in session.kaggle.finish(job, result) }, failed: { _ in })
    }

    func kaggleDownload() {
        guard let job = session.kaggle.download() else { return }
        let binding = $session
        runInBackground({ job.perform(progress: { fraction in Task { @MainActor in binding.wrappedValue.kaggle.progressed(job, fraction) } }) },
                        done: { result in if let text = session.finishKaggle(job, result) { notice = Notice(text: text, tone: .warn) } }, failed: { _ in })
    }

    func reread(_ job: AddDatasetSession.RereadJob?) {
        guard let job else { return }
        runInBackground({ job.perform() }, done: { result in
            if let text = session.finish(job, result) {
                if case .success = result { notice = Notice(text: text, tone: .warn) } else { notice = Notice(text: text, tone: .error) }
            }
        }, failed: { _ in })
    }

    func save() {
        guard let job = session.startSave() else { return }
        runInBackground({ job.perform() }, done: { result in
            let current = session.isCurrent(job)
            guard let data = session.finish(job, result) else { return }
            if current { session = AddDatasetSession() }
            saved(data)
        }, failed: { _ in })
    }
}

/// Reads the chosen files off the main thread and adds them to the session. Files that cannot be read are named in the notice.
func openSources(_ urls: [URL], session: Binding<AddDatasetSession>, notice: Binding<Notice?>) {
    guard let job = session.wrappedValue.startLoad(urls) else { return }
    runInBackground({ job.perform() }, done: { result in
        if let note = session.wrappedValue.finish(job, result) { notice.wrappedValue = Notice(text: note.text, tone: note.tone == .danger ? .error : .warn) }
    }, failed: { error in
        notice.wrappedValue = Notice(text: describe(error), tone: .error)
    })
}
