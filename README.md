# Zigvee

Native **Swift macOS GUI app (`Zigvee.app`) + cross-platform Swift CLI, MCP Server & Static Web Server (`zigvee`)** powered directly in-process by `llama.cpp` (`Frameworks/llama.xcframework`) on Apple Silicon Metal (and Linux `x86_64` / `arm64` and **Windows `x64`** via SwiftPM, with a **Windows desktop app** via `zigvee --gui`) — no background `llama-server` required — with Cloud APIs, Antigravity (`agy`) CLI, AI image generation, confirmation-gated local tools, and persistent **Markdown (`.md`) memory**.

> **Website & Prebuilt Downloads:** [zigvee.com](https://zigvee.com) · [Download macOS, Windows, Linux ARM64 & Linux x86_64](https://zigvee.com/download.html) · [Build Matrix](BUILDS.md) · [Changelog](CHANGELOG.md) · [Zigvee GitHub Wiki](https://github.com/m4573rn3rd-sketch/zigvee/wiki)

## Screenshots & Animated GIFs

### Native Linux ARM64 App (`ZigveeApp` — GTK3 / WebKit2GTK, Dark & Light Mode)
![ZigveeApp Native Linux ARM64 Desktop — Dark Mode](docs/screenshots/zigvee-linux-arm64-app-dark.png)
![ZigveeApp Native Linux ARM64 Desktop — Light Mode](docs/screenshots/zigvee-linux-arm64-app-light.png)

### Built-In MCP Server Landing Page & REST API Console
![Zigvee MCP Server Landing Page & API Console](docs/screenshots/zigvee-mcp-landing.png)

### Full App Walkthrough (Animated GIF)
![Zigvee.app Animated Walkthrough — Dark & Light Modes, Media Mode, Media Manager, Settings & Memory](docs/screenshots/zigvee-walkthrough.gif)

### 3-Pane Workspace — Dark & Light Mode (`⇧⌘D`) (Animated GIF)
![Zigvee.app Dark and Light Mode 3-Pane Workspace](docs/screenshots/zigvee-themes.gif)

### Media Generation Mode & Media Manager Studio (`⇧⌘I`) (Animated GIF)
![Zigvee.app Media Generation Mode and Media Manager](docs/screenshots/zigvee-media-workflow.gif)

### Native macOS App (`Zigvee.app` — Dark Mode, 3-Pane Workspace)
![Zigvee.app Dark Mode 3-Pane Workspace](docs/screenshots/zigvee-chat.gif)

### Native macOS App (`Zigvee.app` — Light Mode)
![Zigvee.app Light Mode](docs/screenshots/zigvee-chat-light.gif)

### Settings — Appearance, Storage Locations, Voice, External APIs, MCP & Model Downloader (`⌘,`)
![Zigvee Settings, Storage Locations, Voice & External APIs](docs/screenshots/zigvee-settings.gif)

### Persistent Markdown (`.md`) Memory Manager (`⌘M`)
![Zigvee Markdown Memory Manager](docs/screenshots/zigvee-memory.gif)

## Features

- **In-Process Apple Silicon Metal + Cloud APIs + Antigravity (`agy` CLI) + 100% Swift MCP & Web Servers** — Runs `.gguf` models (`Qwen3.5-4B`, `Phi-4-mini`, `Gemma 3n E2B/E4B`, `Llama 3`) locally on Metal with safe single-model switching and automatic context-window trimming, switches seamlessly to **Google Gemini**, **OpenAI ChatGPT**, **Anthropic Claude**, or **Antigravity CLI (`agy`)**, hosts/connects to a **100% Swift MCP Server (`--serve-mcp`)**, and serves `.html`/`.css`/`.js`/`.svg` websites via **`zigvee --serve-web`**.
- **Unified Cross-Platform SQLite Database (`zigvee.db`)** — Stores chats, folders, tags, API keys, MCP servers, Markdown memory, media studio indexes, token usage & local savings, benchmarks, and MCP task history across macOS, Windows, Linux, CLI, and MCP Server with automatic legacy migration.
- **AI Model Optimizer, SQLite FTS5 Local RAG (`⇧⌘O`) & Local Autoloop (`--autoloop`)** — Streaming GGUF inspector, Hardware Fit auto-tuning, pure-Swift F16/Q8_0 quantization + pruning, `zigvee.db` speed benchmarks, BM25 full-text RAG search, and a 100% Swift overnight local-AI self-improvement loop with Episodic Swift Memory.
- **100% Swift Picture Studio (`⇧⌘I`), Video Studio (`⇧⌘V`) & Music Studio (`⇧⌘M`)**:
  - **Picture Studio (`⇧⌘I`)** — Toggle the toolbar **Picture** button to generate images inline in chat with live progress & ETA, or open **Tools → Media → Picture Studio… (`⇧⌘I`)** supporting **Google Nano Banana 3 / 2 / Pro**, **Local Metal Diffusion (`sd-cli`)**, and **Remote MCP Image Generation**.
  - **Video Studio (`⇧⌘V`)** — Open **Tools → Media → Video Studio… (`⇧⌘V`)** or click **Video** in the toolbar to render hardware-accelerated H.264 `.mp4` storyboards & image-to-video clips locally on Apple Silicon Metal (combining **Picture Studio** frames & **Music Studio** soundtracks), or generate cloud video via **Google Veo 3.1 / 3.0 / 2.0**, **OpenAI Sora 2 / 2 Pro**, and **External MCP Video Servers**.
  - **Music Studio (`⇧⌘M`)** — Open **Tools → Media → Music Studio… (`⇧⌘M`)** or click **Music** in the toolbar to compose vocal & instrumental tracks with selectable models (**ACE-Step v1.5 Turbo / Base / SFT**, **Stable Audio Open Small**, **MusicGen Small**, **DiffRhythm DiT** locally on Apple Silicon Metal via `mlx-swift`, plus **Google Lyria 4 / 3.5 / 3 Pro / 3 Clip** via Gemini API and **External MCP Music Servers**), customizable song length, genre presets, singer profiles, lyrics editor, fade-in/out, cover art embedding, native `.m4a` / `.wav` export, and built-in playback.
- **True Multi-Window (`⌘N`) & Native Sub-Conversation Windows** — Open simultaneous independent Zigvee windows sharing a single Metal engine (`SharedLocalMetalPool`). Double-click any assistant response to launch a resizable, minimizable, maximizable **Sub-Conversation** window that continues running in the background if closed.
- **Nested Color-Coded Folders, `#tag` Grouping & Persistent `.md` Memory (`⌘M`)** — Organize threads inside collapsible color-coded folders, tag threads with `+ Tag`, save dated notes in `~/Documents/Zigvee/memory/MEMORY.md` (with automatic first-launch migration from `~/Documents/LocalAI`), and customize every storage folder in **Settings (`⌘,`)**.
- **100% Swift `.gguf` Trainer (`⇧⌘T`), Attachments (`⌘U`), Voice (`⌘L`) & 91 Automated Tests** — `74` macOS XCTests (`zigveeTests`) + `17` cross-platform SwiftPM tests (`ZigveeCoreTests`, run on Linux and Windows).
- **Windows Desktop App (`zigvee --gui`)** — The same `zigvee` binary opens a 3-pane Zigvee window on Windows `x64` (Conversations · streaming chat with Thinking & tokens/sec · Model Controls), with folders, `#tags`, picture / PDF / text attachments, local tools with an approval prompt, sub-conversations, voice, the Markdown Memory manager, a model manager, a `.gguf` trainer, history import/export, and dark/light themes. Pick a provider per chat — a local OpenAI-compatible server such as **Ollama** or `llama-server`, **Google Gemini**, **OpenAI ChatGPT**, **Anthropic Claude**, an **External MCP server**, the **Antigravity `agy` CLI**, or the **Claude CLI** (`claude`) — and open the **Music / Picture / Video Studios** (cloud and MCP engines, plus storyboard videos rendered on the PC). See [Windows (x64)](#windows-x64--build-run--desktop-app).

## Open, Run & Test in Xcode

Open `Zigvee.xcodeproj` in Xcode (`open ~/Code/zigvee/Zigvee.xcodeproj`) and choose a scheme:

- **`ZigveeGUI` + `⌘R`** — launches `Zigvee.app`
- **`zigvee` + `⌘R`** — builds & runs the Swift CLI (`zigvee`)
- **`zigvee (LLDB)` + `⌘R`** — runs the CLI inside Xcode's debug console
- **`⌘U` (any scheme)** — runs all **74 macOS XCTests**

## Build & Install from Terminal

```sh
cd ~/Code/zigvee

# Run all 74 macOS tests
xcodebuild test -project Zigvee.xcodeproj -scheme zigvee -destination 'platform=macOS,arch=arm64'

# Build & install Zigvee.app (GUI)
xcodebuild -project Zigvee.xcodeproj -scheme ZigveeGUI -configuration Release -destination 'platform=macOS,arch=arm64' -derivedDataPath build build
rm -rf ~/Applications/Zigvee.app && cp -R build/Build/Products/Release/Zigvee.app ~/Applications/Zigvee.app

# Build & install zigvee (CLI + MCP Server + Web Server)
xcodebuild -project Zigvee.xcodeproj -scheme zigvee -configuration Release -destination 'platform=macOS,arch=arm64' -derivedDataPath build build
install -m 755 build/Build/Products/Release/zigvee ~/.local/bin/zigvee
rm -rf build

# On Linux (SwiftPM build + 17 tests):
swift test && swift build -c release
```

## Windows (x64) — Build, Run & Desktop App

**One-time setup**

1. Install Swift: `winget install --id Swift.Toolchain -e`
2. Install Visual Studio (Community or Build Tools; tested with Visual Studio 2026) with **MSVC x64/x86 build tools** and a **Windows 11 SDK**.
3. Install a model server to chat with, e.g. [Ollama](https://ollama.com) (`ollama pull qwen2.5`).

**Install the app** — run `Zigvee-1.0.0-Setup.exe`. It installs for your user only (no administrator prompt), adds **Zigvee** to the Start menu and, if you tick it, the desktop. Remove it from **Settings → Apps**; your chats, settings and models are kept. The installer is not code-signed yet, so Windows SmartScreen may ask you to choose **More info → Run anyway**.

**Build, test, package and open the app** (PowerShell, from the repo root):

```powershell
.\windows\build.ps1 -Test -Run   # 17 tests, release build, package to dist\Zigvee-windows-x64, open the Zigvee window
.\windows\build.ps1 -Zip         # also create dist\zigvee-1.0.0-windows-x64.zip (binary-only)
.\windows\build.ps1 -Installer   # also create dist\Zigvee-1.0.0-Setup.exe (needs: winget install JRSoftware.InnoSetup)
.\windows\build-music-engine.ps1  # once, before build.ps1: builds the local music engine (needs: winget install KhronosGroup.VulkanSDK)

# Or step by step:
. .\windows\dev-env.ps1                     # loads the MSVC environment Swift needs
swift test  --build-system native
swift build --build-system native -c release
.build\x86_64-unknown-windows-msvc\release\zigvee.exe --gui
```

`dist\Zigvee-windows-x64\` is self-contained (`ZigveeApp.exe`, `zigvee.exe`, `desktop\` UI files, Swift runtime DLLs) — double-click **`ZigveeApp.exe`** to open the app; closing the window quits it.

**Using it**

```powershell
zigvee --gui                                              # Zigvee desktop window (Settings → model server URL, default http://127.0.0.1:11434)
zigvee --url http://127.0.0.1:11434 -m qwen2.5 "Hello"    # terminal chat through Ollama / llama-server
zigvee --serve-web --web-port 8080 --web-root .\website   # web server + SQLite JSON API
zigvee --serve-mcp --mcp-port 8090 --mcp-upstream http://127.0.0.1:11434
```

| Works on Windows | Not on Windows yet |
|---|---|
| CLI chat via `--url`, local tools (`run_command` uses PowerShell), Markdown memory | In-process `llama.cpp` (use Ollama / `llama-server` instead) |
| MCP server, web server, SQLite JSON API (SQLite is compiled in) | Stable Audio, MusicGen and DiffRhythm music engines and Metal / MLX video engines (Apple Silicon only) |
| Desktop app: chats, folders with icons, `#tags`, pins, message search, sub-conversations, multiple windows, session restore, themes | `.m4a` export and cover art embedded in the audio file (WAV export; covers stay in the library) |
| Local tools in the chat (commands, files, memory, pictures) with Allow once / Always allow / Deny and a tool log | |
| Attachments: pictures (auto-resized), PDF text, text and code files; voice input and read-aloud | |
| **Get models**: search Hugging Face, pick a size, download into Ollama and chat; save or delete `.gguf` files, run `llama-server`; `.gguf` trainer, token ledger, import / export (`.json`, `.md`, compatible with the Mac app) | |
| Model providers in the desktop app: local server (Ollama / `llama-server`), Google Gemini, OpenAI ChatGPT, Anthropic Claude, External MCP servers, Antigravity `agy` CLI, Claude CLI (`claude`, uses its own sign-in) | |
| **Local songs with vocals** in Music Studio (ACE-Step 1.5 through acestep.cpp, on the graphics card; download it under **Get models → Music**, about 5.7 GB) | |
| Music / Picture / Video Studios with cloud and MCP engines (Google Lyria, Nano Banana, Veo, OpenAI Sora, MCP servers), singer profiles, cover art, fades, favorites; local storyboard videos; local pictures when `sd-cli.exe` and an image model are installed | |

Pick the provider and model at the top of the chat; add API keys and MCP servers under **Settings → External APIs / MCP Servers**. Keys are stored in `%LOCALAPPDATA%\Zigvee` and never leave the backend process. The Studios open from the **Music / Pictures / Video** buttons above the chat list and save into `Documents\Zigvee\desktop\media`. Every save folder can be changed under **Settings → Storage**, and **Help** (`F1`) lists all shortcuts. Voice input uses Microsoft Edge's online speech recognition.

Chats and settings are stored in `Documents\Zigvee\desktop`, memory in `Documents\Zigvee\memory`. Build troubleshooting (for example `'stdlib.h' file not found`) and porting notes are in [`GEMINI.md`](GEMINI.md).

## CLI Usage

```sh
# Interactive chat (in-process Apple Silicon Metal or remote --url / Ollama)
zigvee
zigvee --list-models --json

# Unified SQLite database diagnostics (`zigvee.db`)
zigvee --db-stats
zigvee --db-stats --json

# AI Model Optimizer Suite (GGUF inspection, quantization, pruning & benchmarks)
zigvee --inspect-model ~/Downloads/source/llm_modles/Qwen2.5-Coder-7B-Instruct-Q4_K_M.gguf --json
zigvee --optimize-model model.gguf --quantize q8_0 --prune 0.1 -o model-opt.gguf
zigvee --benchmark-model ~/Downloads/source/llm_modles/Qwen3.5-4B-Q4_K_M.gguf
zigvee --benchmark-history --json

# SQLite FTS5 Local RAG Search across memory, chats & local folders
zigvee --rag-index ~/Code/zigvee --json
zigvee --rag-search "SQLite WAL FTS5" --json

# Media Generation (local or via remote Zigvee MCP Server)
zigvee --generate-image "cyberpunk skyline" --mcp-url http://127.0.0.1:8090 -o pic.png
zigvee --generate-music "upbeat synthwave" --duration 60 --audio-format mp3 --mcp-url http://127.0.0.1:8090 -o song.mp3
zigvee --generate-video "neon city flythrough" --duration 10 --mcp-url http://127.0.0.1:8090 -o video.mp4

# 100% Swift Autonomous Local AI Improvement Loop (isolated branch, $0 paid tokens)
zigvee --autoloop --hours 4 --max-iterations 80
zigvee --autoloop --overnight --forever --mcp-url http://127.0.0.1:8090

# 3-Level Hot Code Swapping, Stateful Upgrades & System Patching (100% Swift)
zigvee --sanity-check --json
zigvee --patch-apply /path/to/patch_bundle --json
# MCP Server Hot-Swap REST API:
#   GET  /api/v1/hot/status     | GET  /api/v1/hot/modules   | GET  /api/v1/hot/sanity
#   POST /api/v1/hot/load       | POST /api/v1/hot/invoke    | POST /api/v1/hot/purge
#   POST /api/v1/hot/upgrade    | POST /api/v1/hot/patch     | POST /api/v1/hot/rollback
#   GET  /coder  (Fullscreen pop-out Live Autonomous Coder console)

# JEPA (Joint-Embedding Predictive Architecture) World Model & Instant-Integration REST APIs
zigvee --jepa-status --json
zigvee --jepa-critic "Zigvee uses SQLite WAL and FTS5" --jepa-context "Zigvee stores state in zigvee.db using SQLite WAL" --json
zigvee --jepa-train pairs.json --json
# MCP Server JEPA REST APIs:
#   GET  /api/v1/jepa/status        | POST /api/v1/jepa/encode   | POST /api/v1/jepa/predict
#   POST /api/v1/jepa/train         | POST /api/v1/jepa/critic   | POST /api/v1/jepa/plan
#   GET/POST /api/v1/jepa/memory    | POST /api/v1/jepa/memory/search
zigvee --autoloop --overnight --forever --mcp-url http://127.0.0.1:8090 --model qwen2.5-coder:7b-instruct-q5_K_M
zigvee --autoloop-report --json

# Built-in 100% Swift MCP Server (includes Live Autonomous Coder Console, Pause/Resume & SQLite Task Queue at /)
zigvee --serve-mcp --mcp-port 8090 --mcp-upstream http://127.0.0.1:11434

# Built-in 100% Swift Static Web Server + SQLite JSON API
zigvee --serve-web --web-port 8080 --web-root ./website --web-db ./zigvee.db

# Open the desktop app window (Windows / Linux)
zigvee --gui
```

### MCP Server Live Console & REST Endpoints (`--serve-mcp`)

| Method | Endpoint | Description |
|---|---|---|
| `GET` | `/` (or `/ui`, `/docs`) | Interactive MCP Web Console with clickable **Live Autonomous Coder Stream**, **Pause / Resume** buttons, **Live SQLite Task Queue** with Started/Duration & cumulative time tracking, Tool Runner, Chat Tester, and Memory API |
| `GET` | `/coder` (or `/live`) | Dedicated fullscreen pop-out Live Autonomous Coder window with 1s live streaming code terminal, ticking stopwatch, and Pause / Resume / Fullscreen controls |
| `GET` | `/api/v1/status` | Host telemetry, loaded models, capabilities, endpoints, and live task snapshot |
| `GET` | `/api/v1/tasks` | SQLite-backed (`zigvee.db` → `mcp_tasks`) live queue of active, queued & recent AutoLoop, LLM, and media jobs |
| `GET` | `/api/v1/autoloop/live` | Real-time streaming code buffer, active task/cycle state, pause flag, token savings & error telemetry |
| `POST` | `/api/v1/autoloop/pause` | Pause `--autoloop` cleanly via `zigvee.db` without losing progress |
| `POST` | `/api/v1/autoloop/resume` | Resume a paused `--autoloop` run immediately |
| `POST` | `/v1/chat/completions` | OpenAI-compatible chat completions (supports live SSE streaming via local Metal or upstream Ollama) |
| `POST` | `/v1/images/generations`, `/v1/audio/generations`, `/v1/videos/generations` | Remote MCP Picture, Music, and Video generation endpoints |

## Developer

Copyright © 2026 **Zigvee LLC** — Brandon McClain (<m3573rn3rd@gmail.com>) — [zigvee.com](https://zigvee.com) · [github.com/m4573rn3rd-sketch/zigvee](https://github.com/m4573rn3rd-sketch/zigvee)
