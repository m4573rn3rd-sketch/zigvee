# Changelog

All notable changes to **Zigvee** are documented in this file.

This project follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

> **Multi-machine rule (macOS / Windows / Linux):** Whenever you add a feature or fix a bug on any machine, add a bullet under `## [Unreleased]` prefixed with the platform tag (`[All]`, `[macOS]`, `[Windows]`, `[Linux]`, or `[Web/API]`). When cutting a new version, move `[Unreleased]` into a dated `## [X.Y.Z] - YYYY-MM-DD` section and open a fresh `## [Unreleased]` block above it.

---

## [Unreleased]

### Added
- **[All]** Added a **100% Swift Local AI Self-Improvement & Overnight AutoLoop** (`zigvee/AutoLoop.swift`) built directly into the `zigvee` CLI (`--autoloop`, `--overnight`, `--forever`, `--hours`, `--max-iterations`, `--autoloop-branch`, `--autoloop-report`, and remote MCP Server offloading via `--mcp-url`) with real-time SSE token streaming, Pause/Resume control from the MCP Web Console, smart task retirement (no repeating stuck tasks), autonomous compiler-warning/bug hunting + new feature & edge-case test discovery, isolated branch guardrails, episodic Swift memory in `zigvee.db` (`autoloop-swift-lessons.md`), feature/proposal tracking (`autoloop_features`), structured failure telemetry (`autoloop_errors`), 2nd-run test idempotency verification, local token savings ledger (`localTokenSavingsSummary()`), multi-model benchmark matrix, and automated SwiftPM + macOS Xcode regression gates.
- **[All]** Upgraded `BuiltInMCPServer` (`zigvee/MCPServer.swift`) with a **Live Autonomous Coder Console** on `/` (real-time streaming code output, **Pause / Resume** buttons via `POST /api/v1/autoloop/{pause,resume}` & `GET /api/v1/autoloop/live`), live SSE streaming for upstream Ollama `/v1/chat/completions`, and SQLite-backed `GET /api/v1/tasks` (`zigvee.db` → `mcp_tasks`, `"source": "sqlite"`) with a `900s` upstream timeout.
- **[All]** Added `LocalRAG.formatMarkdownHits(_:)` (`zigvee/LocalRAG.swift`), `GGUFInspector.formatByteCount(_:)` (`zigvee/ModelOptimizer.swift`), `--db-stats` (with `--json` support showing database size, all 16 table row counts, FTS5 RAG stats, and local token savings) and `--json` output modes for `zigvee --inspect-model`, `zigvee --benchmark-history`, `zigvee --list-models`, `zigvee --rag-index`, and `zigvee --rag-search` (`zigvee/Zigvee.swift`), `LocalRAG.formatCitationSummary(_:)` (`zigvee/LocalRAG.swift`), `Qwen2.5-Coder-7B-Instruct (Q4_K_M)` in `ZigveeGUI/ModelDownloader.swift`, full CLI & MCP API documentation in `README.md`, and 18 new local-AI regression tests (`Tests/ZigveeLinuxTests/LocalAILoopTests.swift`).
- **[macOS]** Added six new **Music Studio** presets (**Cyberpunk Rock**, **Indie Folk**, **Ambient Space**, **Lo-Fi Chillhop**, **Orchestral Trailer**, and **Synthwave Outrun**) in `ZigveeGUI/MusicStudio.swift`.
- **[All]** Added the **AI Model Optimizer Suite** (`zigvee/ModelOptimizer.swift`) across CLI (`--inspect-model`, `--optimize-model --quantize <f16|q8_0|q4_k_m|q5_k_m|q3_k_m> --prune <0-0.5>`, `--benchmark-model`, `--benchmark-history`), macOS `Zigvee.app` (`LLM → Model Optimizer & Local RAG…` / `⇧⌘O`), and Windows/Linux Desktop (`Optimize & RAG` modal + `/desktop-api/optimizer/*`): streaming GGUF v2/v3 header inspector, Hardware Fit & Auto-Tuning recommendations, pure-Swift F16 & GGML Q8_0 quantization + magnitude weight pruning, `llama-quantize` bridge for K-quants, `zigvee.db` benchmark history (`model_benchmarks`), and Trainer pruning + quantized GGUF export (`F32`/`F16`/`Q8_0`).
- **[All]** Added **SQLite FTS5 + Local RAG Search across `zigvee.db`** (`zigvee/LocalRAG.swift`, `rag_documents`/`rag_chunks`/`rag_fts` BM25 virtual table with `SQLITE_ENABLE_FTS5` enabled on Windows as well): indexes Markdown memory notes, past conversations, and local folders, exposed via CLI (`--rag-index`, `--rag-search`), agent tool (`search_knowledge`), macOS `Model Optimizer & Local RAG` window, and Windows/Linux Desktop API (`/desktop-api/rag/{stats,index,search}`).
- **[All]** Unified all app persistence into a single cross-platform SQLite WAL database (`zigvee.db` via `ZigveeDatabase.swift`, with `0600` POSIX permissions and automatic one-time migration from legacy JSON and Markdown files): settings, conversations & folders, API keys, MCP servers, Markdown memory notes (`MemoryStore`), Picture/Music/Video Studio library indexes, singer profiles, token usage ledgers, tool logs, workspace state, and MCP server task queue history across macOS, Windows, Linux, CLI, and MCP Server.
- **[macOS]** Added `Qwen 2.5 Coder 7B Instruct (Q3_K_M)` to `ModelDownloader.swift` for local 8 GB Apple Silicon code assistance.
- **[All]** Added a live MCP Server Task Queue (`GET /api/v1/tasks`, live stage tracking for image/music/video jobs, and an auto-refreshing 3s Task Queue panel on the MCP landing page).
- **[All]** Added built-in MCP server music generation (`POST /v1/audio/generations`, MCP `generate_music`, REST `/api/v1/tools/generate_music` via `ace-lm`/`ace-synth` + `ffmpeg` `.mp3`/`.wav`), video generation (`POST /v1/videos/generations`, MCP `generate_video`, REST `/api/v1/tools/generate_video` via `ffmpeg` H.264/AAC `.mp4` with optional image & soundtrack muxing), and CLI commands `--generate-image`, `--generate-music`, and `--generate-video` (supporting both local execution and `--mcp-url`).
- **[Linux]** Compiled native Linux desktop app (`linux/app/zigvee_app.c` → `ZigveeApp` using GTK3 + WebKit2GTK with native window/menu bar and zero external browser dependency), build script (`linux/app/build-app.sh`), prebuilt ARM64 desktop+CLI release (`zigvee-1.0.0-linux-arm64.zip`), and live Linux ARM64 & MCP landing page screenshots (`docs/screenshots/` & `website/assets/`).
- **[Web/API]** Split Linux downloads on `https://zigvee.com/download.html` into **Linux ARM64 / aarch64** and **Linux x86_64 / AMD64**, and added a live cross-platform **Build Matrix** (`BUILDS.md` + `website/builds.json`, auto-stamped for Linux x86_64 by CI/CD) so every platform's built commit, date, and included features are tracked independently.
- **[All]** Built-in Zigvee MCP Server REST API (`/api/v1/status`, `/api/v1/models`, `/api/v1/tools`, `POST /api/v1/tools/{name}`, `GET/POST /api/v1/memory`, `/api/v1/openapi.json`, plus `memory_write` MCP tool) and a self-contained HTML landing page & live API console on `GET /` (`/ui`, `/docs`).
- **[All]** Added shared cross-AI repository instructions (`AGENTS.md`, `CLAUDE.md`, `.github/copilot-instructions.md`, and top pointer in `GEMINI.md`) so every AI assistant automatically follows the `CHANGELOG.md` and versioning workflow across machines.

### Changed
- **[Linux]** Ported the native Linux desktop application (`linux/app/`) from C (`zigvee_app.c`) to **100% Swift** (`Package.swift` + `Sources/ZigveeApp/main.swift` + `CGTKWebKit` system module) and updated `zigvee-1.0.0-linux-arm64.zip`.
- **[All]** Updated MIT License and copyright notices across the app, CLI, website, and installers to `Copyright © 2026 Zigvee LLC — Brandon McClain (m3573rn3rd@gmail.com) — zigvee.com`.

### Fixed
- **[macOS]** Eliminated Swift 6 async and `Sendable` closure capture warnings in `ZigveeGUI/VideoStudio.swift` (`Thread.sleep` → `try await Task.sleep` + `[weak self]` capture) and `ZigveeGUI/MusicStudio.swift`.
- **[All]** Eliminated Swift 6 `Sendable` capture warnings in `ModelBenchmarker.runLocalBenchmark` (`zigvee/ModelOptimizer.swift`) via `BenchmarkMetricsBox`, and fixed `AutoLoop.swift` target compatibility in macOS `zigveeTests`.
- **[All]** Enabled tiled VAE decoding (`--vae-chunk 256 --vae-overlap 32`) in `BuiltInMCPServer` for songs over 60 seconds to prevent peak RAM spikes on 8 GB ARM/Linux hosts, and increased the CLI remote MCP media timeout to 2 hours (`7200s`).

---

## [1.0.0] - 2026-12-24

### Added
- **[Windows]** Full Windows 10/11 (x64) port: `zigvee.exe` CLI, `ZigveeApp.exe` native desktop window launcher (`windows/launcher.c`), offline HTML/CSS/JS desktop GUI (`desktop/`), cross-platform desktop backend (`DesktopApp`, `DesktopProviders`, `DesktopStudio`, `DesktopTools`, `DesktopModels`, `DesktopMusic`, `DesktopTrainer`), Winsock compatibility layer (`WindowsCompat.swift`), bundled SQLite 3.55.0 amalgamation (`Sources/CSQLiteWindows/`), local ACE-Step 1.5 GGML/Vulkan music engine build script, Inno Setup installer (`Zigvee-1.0.0-Setup.exe`), portable `.zip` (`zigvee-1.0.0-windows-x64.zip`), and 11 new cross-platform SwiftPM tests (`17` total).
- **[Linux]** Companion Python MCP server (`linux/mcp-server/`) unifying Ollama chat + local music generation over one endpoint with systemd unit and cancellation support.
- **[Web/API]** Built-in SQLite persistence (`SQLiteStore.swift`) with salted PBKDF2-HMAC-SHA256 authentication, Bearer session tokens (`/api/auth/login`), authenticated JSON collection CRUD (`/api/data/<collection>[/<id>]`), password-protected `/api-docs` & `/api-docs.html`, `.exe`/`.msi` download MIME types, and Windows downloads on `https://zigvee.com/download.html`.
- **[macOS]** Unified Creative Studios in `Zigvee.app`:
  - **Picture Studio (`⇧⌘I`)** — inline & gallery image generation (including Google Nano Banana 3, local diffusion, and MCP), double-click image viewer, and progress/ETA indicators.
  - **Video Studio (`⇧⌘V`)** — local Apple Silicon Metal H.264 `.mp4` storyboard & image-to-video renderer (with Picture Studio frames + Music Studio soundtracks), plus Google Veo 3.1/3.0/2.0, OpenAI Sora 2/2 Pro, and MCP backends.
  - **Music Studio (`⇧⌘M`)** — 100% Swift multi-model music studio supporting ACE-Step v1.5 (Turbo / Base / SFT), Stable Audio Open Small, MusicGen Small, and DiffRhythm (DiT) with configurable song duration, lyrics, and singer profiles.
- **[All]** Initial Zigvee rebrand and core platform: in-process `llama.cpp` Apple Silicon Metal engine, Ollama / OpenAI / Anthropic / Google Gemini / Antigravity (`agy`) / Claude CLI / external MCP integrations, sub-conversations, custom tab colors & folder-nested sidebar, `#tags`, persistent Markdown memory, local GGUF trainer, built-in Swift MCP & Web servers, and self-hosted Linux GitHub Actions CI/CD pipeline.

### Fixed
- **[Linux]** Fixed Swift 6.1 closure capture ordering in `DesktopModels.swift` and switched `/api-docs.html` 401 unit test to raw POSIX socket to avoid `FoundationNetworking` auth-challenge cancellation; added `Expect: 100-continue` support to `WebServer.swift`.
- **[macOS]** Fixed Music Studio Song Length slider min/max mismatch and Female vocal selection overriding conflicting male vocal tokens in generated captions.
- **[macOS]** Fixed `agy` effort level and models parser, bundle identifier (`com.zigvee.app`), and HTTPS links across docs and website.
- **[All]** Drained stdout and stderr concurrently in `Tools.swift` `run_command` to prevent pipe buffer deadlocks on large outputs.
