<div align="center">

<img src="shared/brand/scope/20-welcome.png" alt="Scope, the AI Gym mascot, waving" width="240">

# AI Gym

**Practice makes possibility.** A native app for Windows, macOS and Linux for practicing with local AI:
shape a dataset, train a LoRA adapter, compare held-out answers, and keep the evidence.

[Website](https://ai-gym.site) · [Windows](#windows) · [macOS](#macos) · [Linux](#linux) · [Build from source](#build-from-source)

</div>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/home-dark.png">
  <img src="docs/images/home-light.png" alt="AI Gym Home: Scope suggests picking up a paused training run, above the workflow with a saved dataset, a training run and a comparison">
</picture>

## What it does

- **Datasets** – bring conversations from anywhere and read them before you train on them:
  - **Your own files**: JSONL, JSON, CSV, TSV and Parquet. AI Gym recognises the common shapes (messages,
    ShareGPT, Alpaca, prompt and response columns, one row per turn, threads by parent ID) and you correct
    the mapping before anything is saved.
  - **Hugging Face and Kaggle**: search public datasets, review the licence, splits and first rows, then
    download one split pinned to its commit. Gated Hugging Face datasets open with your read token.
  - **Check before saving**: exact duplicates removed, emails and phone numbers counted or masked, a size
    you choose (10,000 by default, up to 1,000,000) spread evenly across entities with a seed, held-out copies
    of training conversations removed, and token lengths counted with your base model's own tokenizer.
  - **A split you can trust**: a deterministic 80/20 train / held-out split that keeps each entity's
    examples on one side, or your own held-out file (such as a dataset's test split).
  - **Enrich with AI**: a local model rewrites user messages in new words; you review every rewrite, and
    the held-out side never changes.
  - After you approve the review, export a training bundle (`train.jsonl`, `evaluation.jsonl` and a SHA-256
    manifest).
- **Training lab** – choose a short test or a longer LoRA run, let Preflight check your Python, device,
  base model and bundle, then train on the CPU or a GPU (NVIDIA CUDA, AMD ROCm, Intel XPU, or Apple's GPU
  on a Mac). Follow training and held-out loss on a chart you can zoom and export, stop at a checkpoint,
  resume from run history, and serve the finished adapter for a comparison.
- **Compare models** – send the same held-out prompts to two saved model connections and keep both
  answers, exact matches and measured client latency in an evidence file.
- **Models & connections** – find models on Hugging Face and download them (resumable and verified), or
  scan your own folders for GGUF and Transformers models. **Start & connect** detects your GPU and offers to
  install the right llama.cpp build and an isolated Python for you. Packed GPTQ/AWQ models are supported
  too. Connections to OpenAI-compatible servers you already run are checked and saved.
- **Agent lab** – let a local chat model plan a small experiment from eight fixed tools; every step waits
  for your approval before it runs. In Autopilot it can find, review and add a Hugging Face dataset while
  you watch the Datasets screens do it.
- **Appearance** – five palettes with Auto, Light and Dark, high-contrast support and a reduced-motion
  setting. Press Ctrl+K (⌘K on a Mac) to jump to any page, model, connection or dataset.

Each platform gets a native app — WinUI 3 on Windows, SwiftUI on macOS, GTK 4 and libadwaita on Linux —
with the same pages, the same workflows and the same profile files, so a dataset, bundle, comparison or
experiment made on one computer opens on another. Scope, the friendly oscilloscope, shows up at the same
moments everywhere: waving on Home, sorting samples in Datasets, resting when a run is paused, peeking over
the loss chart, and celebrating a finished adapter.

## Screenshots

| Add a dataset from Hugging Face | Check, with the test split as the held-out side |
| --- | --- |
| <img src="docs/images/hub-dataset.png" alt="Datasets on Windows: a Hugging Face dataset reviewed before download, with its licence, commit, splits and first rows"> | <img src="docs/images/dataset-check.png" alt="The Check step on Windows: no_robots' train split for training and its test split chosen as the held-out file, with duplicates, size and token length"> |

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
| **macOS** | `AiGym-macOS.dmg` or `AiGym-macOS.zip` | macOS 14 Sonoma or later, Apple silicon or Intel |
| **Linux** | `AiGym-linux.tar.gz` | Python 3.10+, PyGObject, GTK 4 and libadwaita (Ubuntu 24.04, Fedora 40 or newer) |

### Windows

Run the installer (per user, no admin rights) or extract the ZIP anywhere and run `AiGym.exe`. Builds are not
code-signed yet, so SmartScreen may warn on first run: choose **More info → Run anyway**.

.NET and the Windows App SDK are bundled. **Start & connect** detects your GPU and offers to install the right
official llama.cpp build (CUDA, Vulkan or CPU) and, for Transformers models and training, an isolated Python
for CPU, NVIDIA CUDA, Intel XPU or AMD ROCm, then checks the GPU before continuing. Custom `llama-server.exe`
and Python paths are under **Models → Setup**.

### macOS

Open the disk image (or unzip), drag **AI Gym** to Applications, and on first launch Control-click it and
choose **Open** (it is not notarized yet). **Start & connect** installs llama.cpp (with Metal) and, on
Apple silicon, a Python for Transformers models and training, or uses ones you already have. Training runs
on the CPU or Apple's GPU (MPS). Intel Macs run llama.cpp on the CPU and need an existing Python, because
PyTorch no longer ships builds for them. Remembered API keys and the Hugging Face token go to your Keychain.

To build it yourself on a Mac with Xcode 15.3 or later:

```sh
git clone https://github.com/afj176/ai-gym && cd ai-gym
macos/scripts/build-app.sh            # → macos/build/AI Gym.app (universal, ad-hoc signed), a .zip and a .dmg
```

### Linux

Install the GTK pieces from your distribution, then extract the release and run its installer
(per user: `~/.local/bin/aigym` and an app-menu entry, no root):

```sh
sudo apt install python3-gi gir1.2-gtk-4.0 gir1.2-adw-1 librsvg2-common   # Fedora: sudo dnf install python3-gobject gtk4 libadwaita
tar -xzf AiGym-linux.tar.gz && cd AiGym-*-linux && ./install.sh
```

From a checkout, `./linux/install.sh` does the same, or run it in place with `cd linux && python3 -m aigym`.
**Start & connect** detects your GPU and offers to install the right llama.cpp build (CUDA, Vulkan or CPU)
and an isolated Python for CPU, NVIDIA CUDA, AMD ROCm or Intel XPU, or uses a `llama-server` and Python you
already have. `install.sh --uninstall` removes the app and keeps your profile. Remembered API keys and the
Hugging Face token go to your desktop keyring.

## Where data lives

| Platform | Profile folder |
| --- | --- |
| Windows | `%LOCALAPPDATA%\AiGym` |
| macOS | `~/Library/Application Support/AiGym` |
| Linux | `$XDG_DATA_HOME/AiGym` (usually `~/.local/share/AiGym`) |

Set `AIGYM_DATA_HOME` to use another folder. If a file named `portable.flag` sits next to the app, the
`data` folder beside it is used instead. API keys and the Hugging Face token you choose to remember are protected: Windows
encrypts them with DPAPI for your account, macOS keeps them in the Keychain and Linux in the desktop keyring.
A settings file that cannot be read is kept as it is, never overwritten.

## Build from source

[docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) covers the layout, the shared file formats and every check suite.

```powershell
# Windows (.NET 10 SDK; Inno Setup 6 only for the installer)
dotnet build windows\src\AiGym\AiGym.csproj -c Debug -p:Platform=x64
.\windows\scripts\Publish.ps1 -Version 1.8.8 -Installer -InnoCompiler "C:\Program Files (x86)\Inno Setup 6\ISCC.exe"
```

```sh
# macOS (Xcode 15.3+): universal AI Gym.app, a zip and a disk image in macos/build/
macos/scripts/build-app.sh 1.8.8

# Linux: run in place, or build the release tarball in linux/build/
cd linux && python3 -m aigym
linux/package.sh 1.8.8
```

## Privacy

Datasets, runs and evidence stay in your profile folder. Model connections must use loopback addresses
(`localhost` or `127.0.0.1`). AI Gym goes online only when you ask it to: searching or downloading models
and datasets from Hugging Face or Kaggle, or installing a pinned llama.cpp build from GitHub or a Python
environment from the official PyTorch, AMD and PyPI package indexes. Every download is checked against its
expected size and hash. A Hugging Face read token, if you save one, is sent only to Hugging Face. A
dataset's own loading scripts are never run. No telemetry.

## License

[MIT](LICENSE). Fonts and bundled runtimes keep their own licenses; see
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
