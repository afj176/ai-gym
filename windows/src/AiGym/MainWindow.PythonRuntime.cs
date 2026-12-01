using Microsoft.UI.Xaml.Controls;

namespace AiGym;

public sealed partial class MainWindow
{
    async Task<PythonComputePlan> PreparePythonCompute(bool useGpu, GraphicsAdapter? gpu, bool soleBackendDevice,
        string customPython, bool training, bool packed, Action<string> progress, CancellationToken ct)
    {
        string? backend = useGpu ? ManagedPythonRuntime.Backend(gpu) : ManagedPythonRuntime.Cpu;
        if (backend == null)
            return await UseCpu("Windows did not report a GPU with a supported PyTorch backend for this selection.");
        if (packed && backend is ManagedPythonRuntime.Xpu or ManagedPythonRuntime.Rocm)
            return await UseCpu("This packed GPTQ/AWQ runtime supports CPU and NVIDIA CUDA on Windows. Unquantized Transformers checkpoints can use Intel XPU or AMD ROCm.");

        bool choseCpu = !useGpu;
        try { return await Prepare(backend); }
        catch (Exception error) when (!choseCpu && error is not OperationCanceledException)
        { return await UseCpu(error.Message); }

        async Task<PythonComputePlan> UseCpu(string reason)
        {
            bool approved = training
                ? await ModelLaunchChoice("Check this training run on CPU?",
                    "CPU training uses system RAM and may take longer.\n\n" + reason, "Check on CPU") == ContentDialogResult.Primary
                : await OfferModelCpuRetry(reason);
            if (!approved) throw new OperationCanceledException();
            ct.ThrowIfCancellationRequested();
            return await Prepare(ManagedPythonRuntime.Cpu);
        }

        async Task<PythonComputePlan> Prepare(string selected)
        {
            bool cpu = selected == ManagedPythonRuntime.Cpu;
            string? name = cpu ? null : gpu?.Name;
            Version? driver = null;
            if (selected == ManagedPythonRuntime.Cuda && name != null)
            {
                var sample = await GpuTelemetry.Read(ct, includeProcesses: false, timeoutSeconds: 6);
                driver = GpuTelemetry.ForDevice(sample, name)?.Adapters[0].Driver;
            }
            else if (selected == ManagedPythonRuntime.Xpu && gpu != null)
                driver = GraphicsAdapters.WindowsDriverVersion(gpu);
            var recipe = ManagedPythonRuntime.For(selected, driver, gpu);
            string? customError = null;
            if (!string.IsNullOrWhiteSpace(customPython) && Path.IsPathFullyQualified(customPython) && File.Exists(customPython))
            {
                progress($"Checking the selected Python environment for {name ?? "CPU"}…");
                try { return await ManagedPythonRuntime.Probe(customPython, selected, name, soleBackendDevice, training, packed, ct); }
                catch (Exception error) when (error is not OperationCanceledException) { customError = error.Message; }
            }

            if (ManagedPythonRuntime.Installed(recipe, packed) is { } installed)
            {
                progress($"Checking the installed {recipe.Display} Python runtime…");
                return await ManagedPythonRuntime.Probe(installed, selected, name, soleBackendDevice, training, packed, ct);
            }
            if (selected == ManagedPythonRuntime.Rocm && !OperatingSystem.IsWindowsVersionAtLeast(10, 0, 26200))
                throw new InvalidOperationException("Managed AMD ROCm 10.2 requires Windows 11 25H2 and a compatible AMD driver. You can select an existing compatible Python environment or use CPU.");
            if (selected == ManagedPythonRuntime.Xpu && driver != null && driver < new Version(32, 0, 101, 8801))
                throw new InvalidOperationException($"Your Intel driver is {driver}. The managed XPU runtime requires 32.0.101.8801 or newer for supported Intel hardware.");

            var task = training ? "check the training run" : "start the selected model";
            var description = $"Install an isolated Python environment for {recipe.Display}" +
                (name == null ? "." : $" on {name}.") +
                (cpu ? " AI Gym downloads PyTorch and text-model dependencies." :
                    " AI Gym downloads PyTorch and its GPU libraries. This can require several GB.") +
                (packed ? " The packed-model dependencies are installed in a separate environment." : "") +
                $" When setup passes, AI Gym will {task}.";
            if (recipe.Backend == ManagedPythonRuntime.Rocm && recipe.Id.EndsWith("-all", StringComparison.Ordinal))
                description += " The GPU name doesn’t identify a single ROCm architecture, so this setup uses AMD’s larger multi-architecture build.";
            if (customError != null) description += "\n\nSelected Python check: " + customError;
            var choice = await ModelLaunchChoice("Install Python runtime?", description,
                training ? "Install & check" : "Install & start", cpu ? "" : "Use CPU");
            ct.ThrowIfCancellationRequested();
            if (choice == ContentDialogResult.Secondary)
            {
                choseCpu = true;
                return await Prepare(ManagedPythonRuntime.Cpu);
            }
            if (choice != ContentDialogResult.Primary) throw new OperationCanceledException();
            return await ManagedPythonRuntime.Install(recipe, name, soleBackendDevice, training, packed, progress, ct);
        }
    }
}
