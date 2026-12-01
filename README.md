<div align="center">

<img src="shared/brand/scope/20-welcome.png" alt="Scope, the AI Gym mascot, waving" width="240">

# AI Gym

**Practice makes possibility.** A native workspace for practising with local AI on Windows, macOS and Linux:
shape a dataset, train a LoRA adapter, compare held-out answers, and keep the evidence.

[Website](https://ai-gym.site) ·
[Download for Windows](https://github.com/afj176/ai-gym/releases/latest) ·
[macOS preview](#macos-preview) ·
[Linux preview](#linux-preview)

</div>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/home-dark.png">
  <img src="docs/images/home-light.png" alt="AI Gym Home: Scope suggests picking up a paused training run, above the workflow with a saved dataset, a training run and a comparison">
</picture>

## What it does

- **Datasets** – import JSONL conversations, page through every example, and see a deterministic
  80/20 train / held-out split that keeps each entity's examples on one side. After you approve the
  review, export a training bundle (`train.jsonl`, `evaluation.jsonl` and a SHA-256 manifest).
- **Training lab** – choose a short test or a longer LoRA run, check your Python runtime, base model and
  dataset bundle, then start training. Follow training and held-out loss, stop at a checkpoint, resume
  from run history, and compare the finished adapter against a baseline.
- **Compare models** – send the same held-out prompts to two saved model connections and keep both
  answers, exact matches and measured client latency in an evidence file.
- **Models & connections** – scan folders for GGUF and Transformers models, start them with llama.cpp's
  `llama-server` or Python, and save loopback connections to OpenAI-compatible servers you already run.
- **Agent lab** – let a local chat model plan a small experiment from a fixed set of tools; every
  step waits for your approval before it runs.
- **Appearance** – five palettes with Auto, Light and Dark, plus a reduced-motion setting.

Scope, the friendly oscilloscope, shows up at the same moments in every client: waving on Home, sorting
samples in Datasets, resting when a run is paused, peeking over the loss chart, and celebrating a finished
adapter.

## Screenshots

| Datasets | Training lab |
| --- | --- |
| <img src="docs/images/datasets.png" alt="Datasets page with the train and held-out split and an example conversation"> | <img src="docs/images/training.png" alt="Training lab with a run paused at a checkpoint and its loss chart"> |

<img src="docs/images/compare.png" alt="Compare models: the base model and the adapter answer the same held-out prompt side by side">

<img src="docs/images/linux-training.png" alt="AI Gym on Linux: the same Training lab with Scope in the run header and over the loss chart">

## Platforms

| | Status | Native UI | Runtimes |
| --- | --- | --- | --- |
| **Windows** | Release | WinUI 3 (.NET 10) | Managed llama.cpp (CPU, CUDA, Vulkan) and Python (CPU, CUDA, ROCm, XPU), GPU detection, Hugging Face downloads |
| **macOS** | Preview | SwiftUI (macOS 14+) | Your own `llama-server` and Python; training on CPU |
| **Linux** | Preview | GTK 4 + libadwaita | Your own `llama-server` and Python (CPU or CUDA) |

All three read and write the same profile files, so datasets, bundles, comparisons and Agent lab
experiments move between them. The Windows app is the reference; [shared/CONTRACTS.md](shared/CONTRACTS.md)
records the formats, and the golden cases in `shared/fixtures` are generated from the Windows code.

### Windows

Download from the [latest release](https://github.com/afj176/ai-gym/releases/latest):

| | File | Notes |
| --- | --- | --- |
| Installer | `AiGym-Setup-x64.exe` (~91 MB) | Per-user install under `%LOCALAPPDATA%\Programs\AiGym`, no admin rights. Windows 11. |
| Portable | `AiGym-win-x64.zip` (~105 MB) | Extract anywhere and run `AiGym.exe`; keep the folder together. Windows 10 2004 (build 19041) or later. |

Builds are not code-signed yet, so Windows SmartScreen may warn on first run: choose
**More info → Run anyway**. SHA-256 files are attached to each release.

.NET and the Windows App SDK are bundled; model weights are not. **Start & connect** detects the GPU
and offers to install the right official llama.cpp build (CUDA for supported NVIDIA drivers, Vulkan for
other GPUs, CPU always available), verifies the download and checks the GPU before launching. For
Transformers models, **Start & connect** and Training lab's **Check setup** can prepare an isolated Python
environment for CPU, NVIDIA CUDA, Intel XPU or AMD ROCm, check the GPU with PyTorch and continue the
original action. Custom `llama-server.exe` and Python paths are under **Models → Setup**.

### macOS preview

Build it on a Mac with Xcode 15.3 or later (macOS 14+):

```sh
git clone https://github.com/afj176/ai-gym && cd ai-gym
macos/scripts/build-app.sh            # → macos/build/AI Gym.app (universal, ad-hoc signed)
open "macos/build/AI Gym.app"
```

For models, install llama.cpp (`brew install llama.cpp`) and/or a Python environment with `torch`,
`transformers` and `peft`. Apple GPUs (Metal/MPS) are not qualified for training yet; training runs on the
CPU, and llama.cpp uses Metal for serving.

### Linux preview

Needs Python 3.10+, PyGObject, GTK 4 and libadwaita. On Ubuntu 24.04:

```sh
sudo apt install python3-gi gir1.2-gtk-4.0 gir1.2-adw-1 librsvg2-common
git clone https://github.com/afj176/ai-gym && cd ai-gym
./linux/install.sh                    # per-user: ~/.local/bin/aigym and an app-menu entry
```

Or run it from the checkout with `cd linux && python3 -m aigym`. Install `llama-server` from llama.cpp
and/or a Python environment with `torch`, `transformers` and `peft` for your models. `./linux/install.sh
--uninstall` removes the app and keeps your profile.

## Where data lives

| Platform | Profile folder |
| --- | --- |
| Windows | `%LOCALAPPDATA%\AiGym` |
| macOS | `~/Library/Application Support/AiGym` |
| Linux | `$XDG_DATA_HOME/AiGym` (usually `~/.local/share/AiGym`) |

Set `AIGYM_DATA_HOME` to use another folder. If a file named `portable.flag` sits next to the app, the
`data` folder beside it is used instead. API keys you choose to remember stay out of the profile files:
Windows encrypts them with DPAPI for your account, macOS keeps them in the Keychain and Linux in the
desktop keyring.

## Build from source

See [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) for the layout, every check suite and what is still to verify.

```powershell
# Windows: run a Debug build
dotnet build windows\src\AiGym\AiGym.csproj -c Debug -p:Platform=x64
.\windows\src\AiGym\bin\x64\Debug\net10.0-windows10.0.19041.0\win-x64\AiGym.exe

# Windows: self-contained release folder + ZIP in windows\artifacts\ (add the installer with -Installer)
.\windows\scripts\Publish.ps1 -Version 1.8.8 -Installer -InnoCompiler "C:\Program Files (x86)\Inno Setup 6\ISCC.exe"
```

## Privacy

Datasets, runs and evidence stay in your profile folder. Model connections must use loopback addresses
(`localhost` or `127.0.0.1`). AI Gym goes online only when you ask it to: searching or downloading models
from Hugging Face, installing a llama.cpp build from GitHub, or installing a Python environment from the
official PyTorch, AMD and PyPI package indexes (the last three on Windows). No telemetry.

## License

[MIT](LICENSE). Manrope is used under the SIL Open Font License 1.1; see
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
