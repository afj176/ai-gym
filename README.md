<div align="center">

<img src="shared/brand/scope/20-welcome.png" alt="Scope, the AI Gym mascot, waving" width="240">

# AI Gym

**Practice makes possibility.** A native app for Windows, macOS and Linux for practising with local AI:
shape a dataset, train a LoRA adapter, compare held-out answers, and keep the evidence.

[Website](https://ai-gym.site) · [Windows](#windows) · [macOS](#macos) · [Linux](#linux) · [Build from source](#build-from-source)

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

Each platform gets a native app — WinUI 3 on Windows, SwiftUI on macOS, GTK 4 and libadwaita on Linux —
with the same pages, the same workflows and the same profile files, so a dataset, bundle, comparison or
experiment made on one computer opens on another. Scope, the friendly oscilloscope, shows up at the same
moments everywhere: waving on Home, sorting samples in Datasets, resting when a run is paused, peeking over
the loss chart, and celebrating a finished adapter.

## Screenshots

| Training lab on Linux | Datasets on Linux |
| --- | --- |
| <img src="docs/images/linux-training.png" alt="Training lab on Linux with a run paused at a checkpoint and its loss chart"> | <img src="docs/images/linux-datasets.png" alt="Datasets on Linux with the train and held-out split and an example conversation"> |

| Compare models on Windows | The same run on Windows |
| --- | --- |
| <img src="docs/images/compare.png" alt="Compare models on Windows: the base model and the adapter answer the same held-out prompt side by side"> | <img src="docs/images/training.png" alt="Training lab on Windows showing the same paused run"> |

## Install

Every [release](https://github.com/afj176/ai-gym/releases/latest) carries a package for each platform and a
`SHA256SUMS.txt`. Bring your own models (GGUF or Transformers); weights are never bundled.

| | Download | Requires |
| --- | --- | --- |
| **Windows** | `AiGym-Setup-x64.exe` installer or `AiGym-win-x64.zip` portable | Windows 10 2004 or later, x64 (installer: Windows 11) |
| **macOS** | `AiGym-macOS.zip` | macOS 14 Sonoma or later, Apple silicon or Intel |
| **Linux** | `AiGym-linux.tar.gz` | Python 3.10+, PyGObject, GTK 4 and libadwaita (Ubuntu 24.04, Fedora 40 or newer) |

### Windows

Run the installer (per user, no admin rights) or extract the ZIP anywhere and run `AiGym.exe`. Builds are not
code-signed yet, so SmartScreen may warn on first run: choose **More info → Run anyway**.

.NET and the Windows App SDK are bundled. **Start & connect** detects your GPU and offers to install the right
official llama.cpp build (CUDA, Vulkan or CPU) and, for Transformers models and training, an isolated Python
for CPU, NVIDIA CUDA, Intel XPU or AMD ROCm, then checks the GPU before continuing. Custom `llama-server.exe`
and Python paths are under **Models → Setup**.

### macOS

Unzip, move **AI Gym** to Applications, and on first launch Control-click it and choose **Open** (it is not
notarized yet). Install llama.cpp for GGUF models (`brew install llama.cpp`, which uses Metal) and a Python
with `torch`, `transformers` and `peft` for Transformers models and training. Training runs on the CPU;
Apple GPU (MPS) training is not qualified yet. Remembered API keys go to your Keychain.

To build it yourself on a Mac with Xcode 15.3 or later:

```sh
git clone https://github.com/afj176/ai-gym && cd ai-gym
macos/scripts/build-app.sh            # → macos/build/AI Gym.app (universal, ad-hoc signed)
```

### Linux

Install the GTK pieces from your distribution, then extract the release and run its installer
(per user: `~/.local/bin/aigym` and an app-menu entry, no root):

```sh
sudo apt install python3-gi gir1.2-gtk-4.0 gir1.2-adw-1 librsvg2-common   # Fedora: sudo dnf install python3-gobject gtk4 libadwaita
tar -xzf AiGym-linux.tar.gz && cd AiGym-*-linux && ./install.sh
```

From a checkout, `./linux/install.sh` does the same, or run it in place with `cd linux && python3 -m aigym`.
Install `llama-server` from llama.cpp and a Python with `torch`, `transformers` and `peft` for your models
(CPU or CUDA). `install.sh --uninstall` removes the app and keeps your profile. Remembered API keys go to
your desktop keyring.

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

[docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) covers the layout, the shared file formats and every check suite.

```powershell
# Windows (.NET 10 SDK; Inno Setup 6 only for the installer)
dotnet build windows\src\AiGym\AiGym.csproj -c Debug -p:Platform=x64
.\windows\scripts\Publish.ps1 -Version 1.8.8 -Installer -InnoCompiler "C:\Program Files (x86)\Inno Setup 6\ISCC.exe"
```

```sh
# macOS (Xcode 15.3+): universal AI Gym.app and a zip in macos/build/
macos/scripts/build-app.sh 1.8.8

# Linux: run in place, or build the release tarball in linux/build/
cd linux && python3 -m aigym
linux/package.sh 1.8.8
```

## Privacy

Datasets, runs and evidence stay in your profile folder. Model connections must use loopback addresses
(`localhost` or `127.0.0.1`). AI Gym goes online only when you ask it to: searching or downloading models
from Hugging Face, or, on Windows, installing a llama.cpp build from GitHub or a Python environment from the
official PyTorch, AMD and PyPI package indexes. No telemetry.

## License

[MIT](LICENSE). Manrope is used under the SIL Open Font License 1.1; see
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
