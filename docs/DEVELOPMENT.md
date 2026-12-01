# Development notes

## Layout

| Path | Contents |
| --- | --- |
| `windows/src/AiGym` | The Windows app: WinUI 3, .NET 10, unpackaged, self-contained Windows App SDK. **The reference for every other client.** |
| `windows/scripts` | `Publish.ps1`, the llama.cpp and Python bootstrap bundlers, the release payload check and `Verify-AiPlatform.py`. |
| `windows/tests` | Console check suites (no model, GPU or network needed). |
| `windows/packaging/AiGym.iss` | Inno Setup script used by `Publish.ps1 -Installer`. |
| `macos` | Swift package: `AiGymCore` (Foundation only, also builds on Linux), the SwiftUI app `AiGym`, `AiGymChecks`, and `scripts/build-app.sh`. |
| `linux` | Python package `aigym` (GTK 4 + libadwaita), check suites in `linux/tests`, `install.sh` and the dev container. |
| `shared/CONTRACTS.md` | The file formats and process protocols every client follows. |
| `shared/brand` | Scope's 20 poses and app mark, `scope.json` (which pose marks which moment) and `palettes.json`. All three apps ship these files. |
| `shared/runtime` | The Python helpers every client runs: `Train-LocalAdapter.py`, `Serve-Transformers.py`, `Check-PythonRuntime.py`, `PythonCompute.py`, `Setup-QuantizedRuntime.py`, `ModelAdapters.json` and `Verify-LocalTraining.py`. |
| `shared/fixtures` | Golden cases generated from the Windows code by `shared/tools/FixtureGen`. |
| `shared/tools` | `FixtureGen`, `check_brand.py` and `fake_openai_server.py` (a deterministic local model server for checks). |
| `site` | The one-page website published to ai-gym.site. |

## Parity

Windows sets the behaviour; macOS and Linux follow it. A change that touches files, hashes or a workflow goes:

1. Change Windows first.
2. Update `shared/CONTRACTS.md`.
3. Regenerate the fixtures (`dotnet run --project shared/tools/FixtureGen -- shared/fixtures/datasets`).
4. Run every suite below.

`shared/brand/scope.json` names each Scope moment, such as `training.state.Interrupted` or `home.welcome`. Windows hard-codes its pose list in `MainWindow.Brand.cs`, and `check_brand.py` keeps the two in step. New UI that shows Scope adds a moment there and uses it in all three apps.

| Area | Windows | macOS | Linux |
| --- | --- | --- | --- |
| Datasets: import, split, review, export | ✓ | ✓ fixtures | ✓ fixtures |
| Training: check setup, run, stop, resume, history, loss chart | ✓ | ✓ CPU | ✓ CPU, CUDA |
| Serve a trained adapter, then compare | ✓ | ✓ | ✓ |
| Compare models, evidence and lease | ✓ | ✓ | ✓ |
| Agent lab, five tools, review gate | ✓ | ✓ | ✓ |
| Connections, loopback rules, checks | ✓ | ✓ Keychain | ✓ Secret Service |
| Model scan, start and stop (`llama-server`, Transformers) | ✓ | ✓ your runtimes | ✓ your runtimes |
| Managed llama.cpp and Python installs, GPU detection | ✓ | — | — |
| Hugging Face search and downloads | ✓ | — | — |
| Packed GPTQ/AWQ serving | ✓ | — | — |
| Five palettes, Auto/Light/Dark, reduced motion | ✓ | ✓ | ✓ |
| Installer | Inno Setup | `.app` zip, ad-hoc signed | per-user `install.sh` |

## Profile folder

The profile folder is chosen in this order:

1. `AIGYM_DATA_HOME`, if set.
2. `data/` next to the app, if `portable.flag` exists there.
3. The platform folder:
   - Windows: `%LOCALAPPDATA%\AiGym`
   - macOS: `~/Library/Application Support/AiGym`
   - Linux: `~/.local/share/AiGym`

Use an isolated `AIGYM_DATA_HOME` while developing so your own profile is never touched. The files are listed in `shared/CONTRACTS.md`.

`linux/tests/seed_demo.py` fills a throwaway profile with a dataset, two connections, a comparison, an experiment and a paused run. The demo comparison uses `fake_openai_server.py`; the paused run is synthetic evidence, not a real training job. All three apps can open the result, which is how the screenshots were made.

## Checks

```powershell
# Windows
dotnet run --project windows\tests\AiGym.DatasetChecks -- $env:TEMP
dotnet run --project windows\tests\AiGym.LabChecks     -- $env:TEMP
dotnet run --project windows\tests\AiGym.ModelChecks   -- $env:TEMP
python windows\scripts\Verify-AiPlatform.py                  # product copy has no machine-specific assumptions
python shared\runtime\Verify-LocalTraining.py $env:TEMP\lt   # real CPU LoRA run on a tiny synthetic model (needs torch/transformers/peft)
python shared\tools\check_brand.py                           # palettes and Scope poses match Windows
```

```sh
# Linux: in the dev container, or directly with GTK 4 and libadwaita installed
docker build -t aigym-linux -f linux/Containerfile linux
docker run --rm -v "$PWD:/src" -w /src aigym-linux sh linux/check.sh /src/linux/.shots   # checks + a PNG of every page

# macOS core: on a Mac, or on Linux in the Swift container
docker build -t aigym-swift -f macos/Containerfile macos
docker run --rm -v "$PWD:/src" -w /src/macos aigym-swift swift run AiGymChecks /src
```

- **Linux**: 54 dataset checks and 35 workflow checks.
- **macOS core**: 89 checks, the same scenarios.

Both run against the Windows fixtures and against `fake_openai_server.py`. CI (`.github/workflows/build.yml`) runs all three platforms and fails if the fixtures drift from the Windows code.

A passing build or check suite shows the mechanics work; it says nothing about model quality.

## Still to verify

**Windows 1.8.8.** The installer and portable ZIP are built in `windows/artifacts` and not yet published. The portable ZIP was checked against its manifest and used with isolated profiles. Open items:

| Area | Remaining work |
| --- | --- |
| Installer | Clean install and in-place upgrade from the previous release, checking launch and profile retention. Then publish. |
| NVIDIA managed Python | First-run provisioning from an isolated profile for both managed CUDA recipes, continuing into model launch and training. Python serving, training, resume and adapter chat already passed on an RTX 5090 with an existing CUDA environment. |
| AMD | Vulkan GGUF serving, plus first-run managed ROCm continuing into Transformers chat, LoRA training, resume and adapter chat. No AMD hardware has been available. |
| Intel XPU | Provisioning, chat, training, resume and adapter chat on a driver whose embedding probe passes. With driver 32.0.101.8860 the probe stalled; the CPU fallback worked. Vulkan GGUF works. |
| Packed GPTQ/AWQ | Fresh managed setup and real packed-model chat on CPU and NVIDIA CUDA. |

**macOS.**
- `AiGymCore` is verified on Linux.
- The SwiftUI app has not been compiled or run yet. The CI `macos` job builds it; the first Mac build should be watched closely.
- Still to do: code signing and notarization, and qualifying Metal/MPS training.

**Linux.**
- Every page is rendered headlessly in CI.
- Real `llama-server` and Transformers serving, and a real training run, still need a desktop session with models.
- Still to choose: a distribution package (Flatpak or .deb).
