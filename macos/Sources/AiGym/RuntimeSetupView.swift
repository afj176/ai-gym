import AiGymCore
import SwiftUI

/// Models → Setup → serving runtimes (MainWindow.ModelLibrary.cs and MainWindow.PythonRuntime.cs): the managed llama.cpp
/// build, the managed Python environment for Transformers models and training, and the packed GPTQ/AWQ runtime.
struct RuntimeSetupView: View {
    @EnvironmentObject var model: AppModel
    @Binding var settings: JSON
    @Binding var notice: Notice?
    @State private var backend = ManagedLlama.backends[0]
    @State private var llamaProgress = ""
    @State private var pythonProgress = ""
    @State private var quantizedStatus = ""
    @State private var busy: Cancellation?
    @State private var refresh = 0

    init(settings: Binding<JSON>, notice: Binding<Notice?>) { _settings = settings; _notice = notice }

    var llamaPath: String { settings["LlamaServer"]?.string ?? "" }
    var pythonPath: String { settings["Python"]?.string ?? "" }
    var quantizedPath: String { settings["QuantizedPython"]?.string ?? "" }

    /// LlamaSummary on Windows.
    var llamaSummary: String {
        _ = refresh
        if ManagedLlama.usesManaged(settings) {
            return "Managed llama.cpp \(ManagedLlama.tag) · " + (ManagedLlama.resolve(settings, gpu: true).isEmpty ? "GPU setup on first launch" : "GPU runtime installed") + " · "
                + (ManagedLlama.resolve(settings, gpu: false).isEmpty ? "CPU setup available" : "CPU ready")
        }
        return "Custom llama.cpp · " + (FileManager.default.isExecutableFile(atPath: llamaPath) ? "runtime selected" : "setup needed")
    }

    var body: some View {
        VStack(spacing: 14) {
            Card {
                HStack { Heading("GGUF serving runtime"); Spacer(); Pose(moment: "runtime.setup", width: 117) }
                Text(llamaSummary)
                Muted("Start a GGUF model to get a runtime recommendation for your Mac. Apple silicon runs llama.cpp on the GPU with Metal; Intel Macs use the CPU build.", small: true)
                Picker("Managed build", selection: $backend) { ForEach(ManagedLlama.backends, id: \.self) { Text(ManagedLlama.name($0)).tag($0) } }.frame(width: 320)
                let installed = ManagedLlama.installed(backend) != nil
                Muted(installed ? "\(ManagedLlama.name(backend)) is available locally."
                      : String(format: "%.0f MiB from llama.cpp’s official release. AI Gym verifies the download before using it.", Double(ManagedLlama.downloadSize(backend)) / 1_048_576), small: true)
                HStack {
                    Button(installed ? "Use \(ManagedLlama.name(backend))" : "Download and use \(ManagedLlama.name(backend))") { installLlama() }
                        .buttonStyle(.borderedProminent).disabled(busy != nil)
                    if busy != nil { Button("Cancel runtime download") { busy?.cancel() } }
                }
                if !llamaProgress.isEmpty { Muted(llamaProgress, small: true) }
                DisclosureGroup("Custom llama.cpp") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(llamaPath.isEmpty ? "No custom path saved." : llamaPath).font(.system(size: 12)).textSelection(.enabled)
                        HStack {
                            Button("Choose llama-server") { chooseLlama() }.disabled(busy != nil)
                            if !llamaPath.isEmpty { Button("Use the managed build") { save(settings.setting("UseManagedLlama", true)) } }
                        }
                    }
                }
            }
            Card {
                Heading("Transformers serving runtime")
                Muted("Start a Python model to check your environment or install the runtime for your selected compute device. The same runtime can be used in Training lab.", small: true)
                Text(pythonPath.isEmpty ? "No Python environment selected." : pythonPath).font(.system(size: 12)).textSelection(.enabled)
                HStack {
                    Button("Install Python runtime") { installPython() }.buttonStyle(.borderedProminent).disabled(busy != nil)
                    Button("Choose Python runtime") { if let url = chooseFile("Choose a Python interpreter", extensions: []) { save(settings.setting("Python", .string(url.path))) } }
                        .disabled(busy != nil)
                }
                if !pythonProgress.isEmpty { Muted(pythonProgress, small: true) }
                Muted("AI Gym installs Python 3.12, PyTorch, Transformers and PEFT into an isolated environment in its own folder. Your other Python installations are not changed.", small: true)
            }
            Card {
                Heading("Quantized models · GPTQ & AWQ")
                Text("One setup for both formats").font(.headline)
                Muted(QuantizedRuntime.macRequirement, small: true)
                Text(quantizedPath.isEmpty ? (QuantizedRuntime.isPrepared ? QuantizedRuntime.managedPython : "No quantized runtime selected.") : quantizedPath)
                    .font(.system(size: 12)).textSelection(.enabled)
                HStack {
                    Button("Set up quantized runtime") { prepareQuantized() }.disabled(busy != nil)
                    Button("Choose existing runtime") {
                        if let url = chooseFile("Choose the Python of a GPT-QModel 7.0.0 environment", extensions: []) { save(settings.setting("QuantizedPython", .string(url.path))) }
                    }
                    .disabled(busy != nil)
                }
                if !quantizedStatus.isEmpty { Muted(quantizedStatus, small: true) }
                Muted("Supported: 4-bit GPTQ/GPTQ-v2 and AWQ GEMM, group sizes 32/64/128 or -1. Other packed formats, mixed quantization and adapter-only folders need their own adapters.", small: true)
            }
        }
        .onAppear {
            if let saved = settings["ManagedCuda"]?.string, ManagedLlama.backends.contains(saved) { backend = saved }
            else { backend = GraphicsAdapters.recommend(GraphicsAdapters.detect().first) ?? ManagedLlama.cpu }
        }
    }

    func save(_ next: JSON) {
        do { try Models.saveLibrarySettings(next); settings = next; refresh += 1; model.changed() }
        catch { notice = Notice(text: describe(error), tone: .error) }
    }

    func installLlama() {
        let choice = backend, cancel = Cancellation()
        busy = cancel
        llamaProgress = "Preparing \(ManagedLlama.name(choice))…"
        runInBackground({ try ManagedLlama.install(choice, progress: { text in Task { @MainActor in llamaProgress = text } }, cancel: cancel) }, done: {
            busy = nil
            var next = settings.setting("UseManagedLlama", true)
            if choice != ManagedLlama.cpu { next = next.setting("ManagedCuda", .string(choice)) }
            save(next)
            llamaProgress = "\(ManagedLlama.name(choice)) is ready. Return to Library to start your model."
            notice = Notice(text: llamaProgress, tone: .success)
        }, failed: { error in
            busy = nil
            llamaProgress = cancel.isCancelled ? "Runtime setup cancelled. You can retry from here." : "Runtime setup failed. " + describe(error)
        })
    }

    func chooseLlama() {
        guard let url = chooseFile("Choose llama-server from your llama.cpp build", extensions: []) else { return }
        guard url.lastPathComponent == "llama-server" else { notice = Notice(text: "Choose llama-server from your llama.cpp build.", tone: .error); return }
        save(settings.setting("LlamaServer", .string(url.path)).setting("UseManagedLlama", false))
    }

    func installPython() {
        let cancel = Cancellation()
        busy = cancel
        pythonProgress = "Preparing the Python runtime…"
        runInBackground({ () -> PythonComputePlan in
            let recipe = try ManagedPython.recipe(ManagedPython.cpu)
            return try ManagedPython.install(recipe, gpu: nil, soleDevice: false, training: false, packed: false,
                                             progress: { text in Task { @MainActor in pythonProgress = text } }, cancel: cancel)
        }, done: { plan in
            busy = nil
            save(settings.setting("Python", .string(plan.python)))
            pythonProgress = "Python runtime ready on \(plan.deviceName). Transformers models and Training lab can use it."
        }, failed: { error in
            busy = nil
            pythonProgress = cancel.isCancelled ? "Runtime setup cancelled. Retry setup when ready." : describe(error)
        })
    }

    func prepareQuantized() {
        if model.serving.running.contains(where: { ModelMemory.isQuantized($0.model) }) {
            notice = Notice(text: "Stop running quantized models before updating their runtime.", tone: .warn); return
        }
        let base = pythonPath
        runInBackground({ try QuantizedRuntime.prepare(base, cancel: nil, progress: { _ in }) }, done: { python in
            save(settings.setting("QuantizedPython", .string(python)))
            quantizedStatus = "Quantized runtime ready. Choose a GPTQ or AWQ model in Library, then Start & connect."
        }, failed: { error in quantizedStatus = describe(error) })
    }
}
