# Zigvee

Native **Swift macOS GUI app (`Zigvee.app`) + cross-platform Swift CLI, MCP Server & Static Web Server (`zigvee`)** powered directly in-process by `llama.cpp` (`Frameworks/llama.xcframework`) on Apple Silicon Metal (and Linux `x86_64` / `arm64` via SwiftPM) — no background `llama-server` required — with Cloud APIs, Antigravity (`agy`) CLI, AI image generation, confirmation-gated local tools, and persistent **Markdown (`.md`) memory**.

> **Website & Prebuilt Downloads:** [zigvee.com](https://zigvee.com) · [Download macOS `.dmg` & Linux `.zip`](https://zigvee.com/download.html) · [Zigvee GitHub Wiki](https://github.com/m4573rn3rd-sketch/zigvee/wiki)

## Screenshots & Animated GIFs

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
- **100% Swift Picture Studio (`⇧⌘I`), Video Studio (`⇧⌘V`) & Music Studio (`⇧⌘M`)**:
  - **Picture Studio (`⇧⌘I`)** — Toggle the toolbar **Picture** button to generate images inline in chat with live progress & ETA, or open **Tools → Media → Picture Studio… (`⇧⌘I`)** supporting **Google Nano Banana 3 / 2 / Pro**, **Local Metal Diffusion (`sd-cli`)**, and **Remote MCP Image Generation**.
  - **Video Studio (`⇧⌘V`)** — Open **Tools → Media → Video Studio… (`⇧⌘V`)** or click **Video** in the toolbar to render hardware-accelerated H.264 `.mp4` storyboards & image-to-video clips locally on Apple Silicon Metal (combining **Picture Studio** frames & **Music Studio** soundtracks), or generate cloud video via **Google Veo 3.1 / 3.0 / 2.0**, **OpenAI Sora 2 / 2 Pro**, and **External MCP Video Servers**.
  - **Music Studio (`⇧⌘M`)** — Open **Tools → Media → Music Studio… (`⇧⌘M`)** or click **Music** in the toolbar to compose vocal & instrumental tracks with selectable models (**ACE-Step v1.5 Turbo / Base / SFT**, **Stable Audio Open Small**, **MusicGen Small**, **DiffRhythm DiT** locally on Apple Silicon Metal via `mlx-swift`, plus **Google Lyria 4 / 3.5 / 3 Pro / 3 Clip** via Gemini API and **External MCP Music Servers**), customizable song length, genre presets, singer profiles, lyrics editor, fade-in/out, cover art embedding, native `.m4a` / `.wav` export, and built-in playback.
- **True Multi-Window (`⌘N`) & Native Sub-Conversation Windows** — Open simultaneous independent Zigvee windows sharing a single Metal engine (`SharedLocalMetalPool`). Double-click any assistant response to launch a resizable, minimizable, maximizable **Sub-Conversation** window that continues running in the background if closed.
- **Nested Color-Coded Folders, `#tag` Grouping & Persistent `.md` Memory (`⌘M`)** — Organize threads inside collapsible color-coded folders, tag threads with `+ Tag`, save dated notes in `~/Documents/Zigvee/memory/MEMORY.md` (with automatic first-launch migration from `~/Documents/LocalAI`), and customize every storage folder in **Settings (`⌘,`)**.
- **100% Swift `.gguf` Trainer (`⇧⌘T`), Attachments (`⌘U`), Voice (`⌘L`) & 80 Automated Tests** — `74` macOS XCTests (`zigveeTests`) + `6` Linux SwiftPM tests (`ZigveeCoreTests`).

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

# On Linux (SwiftPM build + 6 Linux tests):
swift test && swift build -c release
```

## CLI Usage

```sh
# Interactive chat (in-process Metal)
zigvee

# Start the built-in 100% Swift Static Web Server + SQLite JSON API (optional --web-db, --api-user, --api-password or env vars)
zigvee --serve-web --web-port 8080 --web-root ./website --web-db ./zigvee.db

# Start the built-in 100% Swift MCP Server
zigvee --serve-mcp --mcp-port 8090 --ctx-size 4096
```

## Developer

Brandon McClain (<m4573rn3rd@gmail.com>) — [github.com/m4573rn3rd-sketch/zigvee](https://github.com/m4573rn3rd-sketch/zigvee) · [zigvee.com](https://zigvee.com)
