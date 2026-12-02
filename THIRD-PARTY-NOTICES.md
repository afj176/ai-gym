# Third-party notices

The website uses Inter, JetBrains Mono and Space Grotesk under the SIL Open Font License 1.1, loaded from Google Fonts. Each app uses its platform's system fonts for native controls. Windows releases still carry licenses/LICENSE-Manrope.txt (windows/licenses/LICENSE-Manrope.txt in source) for Manrope, the font the earlier website used.

The Windows app uses Microsoft .NET and the Windows App SDK. Their license and third-party notices remain in the release payload. The Windows packages include the llama.cpp CPU serving runtime under the MIT license, included alongside the binary in `model-runtime/llama.cpp/`. Managed Vulkan and NVIDIA CUDA builds come from the official llama.cpp releases on demand. Model weights retain their own licenses and are configured separately.

The Windows Python bootstrap contains Astral uv under the MIT option of its dual license and CPython from Astral python-build-standalone. The uv license is beside the executable. The CPython archive carries the Python Software Foundation license and bundled notices. Installed Python packages retain their own license metadata.

The Windows app reads Parquet files with its own reader, and unpacks their zstd-compressed pages with ZstdSharp.Port (MIT), managed code restored from NuGet at build time.

The Hugging Face logo shown beside model search and downloads is a trademark of Hugging Face, Inc., used only to identify that service.

The macOS client uses Apple's system frameworks (SwiftUI, Swift Charts, AppKit, Security) and bundles no third-party code. The Linux client uses the system's GTK 4, libadwaita and PyGObject (LGPL), which are installed separately and not bundled. On both, llama.cpp and Python packages are installed by you and keep their own licenses.
