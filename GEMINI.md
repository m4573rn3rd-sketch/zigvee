# Zigvee on Windows — Build Notes for Gemini

> **Shared AI Rules:** Always follow [`AGENTS.md`](AGENTS.md) and log every feature or fix under `## [Unreleased]` in [`CHANGELOG.md`](CHANGELOG.md) with a platform tag (`[All]`, `[macOS]`, `[Windows]`, `[Linux]`, `[Web/API]`).
>
> Working notes for the Windows (PC) port of Zigvee. Written 2026-12-22 on a Windows 11 x64 laptop,
> starting from the `zigvee-source.zip` snapshot (commit `53c26a7`). Keep this file updated as the
> Windows build evolves. The original brief is `..\..\CLAUDE_HANDOFF.md` (two folders up).

## Status at a glance

| Area | Windows state |
|---|---|
| `zigvee.exe` CLI, MCP server, web server, SQLite JSON API | **Builds and runs.** 17/17 SwiftPM tests pass. |
| Desktop GUI | **Working**: `zigvee --gui` opens a Zigvee app window (chat, conversations, Markdown memory, settings). |
| Model providers in the GUI | **Ported (round 2):** Local OpenAI-compatible server (tested with **Ollama**), Google Gemini, OpenAI ChatGPT, Anthropic Claude, External MCP servers, Antigravity `agy` CLI, Claude CLI (`claude`, round 3). Local + MCP + `agy` + Claude CLI were run for real; the three cloud APIs are ports of the Mac request shapes and **have not been called with a real key yet**. |
| Folders, `#tags`, pin, sort, image attachments | **Ported (round 2).** Same tag rules as the Mac `ChatHistoryStore`. |
| Music / Picture / Video Studios | **Ported** with cloud + MCP engines (Lyria, Nano Banana, Veo, Sora, MCP servers), storyboard video rendered in the window, and local pictures through `sd-cli.exe` (code only: sd-cli is not installed here). Singer profiles, cover art, favorites, rename, search and fade export: round 4. The Mac's local Metal/MLX engines are Apple-only and are not offered on PC. Verified end to end against a fake MCP server; **no real Lyria / Nano Banana / Veo / Sora call has been made** (no keys on this PC). |
| In-process `llama.cpp` (`NativeLlamaEngine`) | **Not linked on Windows.** `canImport(llama)` is false, so the stub is used. |
| Voice, GGUF trainer, sub-conversations, new windows, cross-model context, token ledger, history + import/export, PDF/text attachments, model manager, storage folders, built-in MCP host, workspace restore, Help | **Ported (round 4).** |
| Local tool calling (`run_command`, files, memory, `generate_image`) | **In the GUI (round 4)** with an approval dialog, and in the terminal chat. |
| Local ACE-Step 1.5 songs | **On PC** through acestep.cpp (GGML, Vulkan), not MLX. See "Local music engine". |
| Other local music engines (Stable Audio, MusicGen, DiffRhythm) and Metal video | **Cannot run on PC**: MLX / Metal, Apple Silicon only. |
| macOS / Linux builds | Source changes are `#if os(Windows)`-guarded, but **not re-tested on Mac or Linux** — see "Before merging on the Mac". |

No git was used on this PC (by request): there are no commits or branches here, only edited files.

## One-time setup on a Windows PC

1. **Swift toolchain**: `winget install --id Swift.Toolchain -e` (installed: Swift 6.4.4, target `x86_64-unknown-windows-msvc`).
2. **Visual Studio C++ tools + Windows SDK** (Swift needs MSVC's linker and headers). Visual Studio
   Community 2026 was already present without the C++ workload; these two components were added:
   - `Microsoft.VisualStudio.Component.VC.Tools.x86.x64`
   - `Microsoft.VisualStudio.Component.Windows11SDK.26100`
3. **A model server** for chatting: Ollama (`ollama serve`, `ollama pull <model>`) or `llama-server.exe`.

## Build, test, run

All commands from the repo root in PowerShell:

```powershell
.\windows\build.ps1 -Test -Run     # test, release build, package into dist\, open the app window
.\windows\build.ps1 -Zip           # also write dist\zigvee-1.0.0-windows-x64.zip (binary-only)
.\windows\build.ps1 -Installer     # also write dist\Zigvee-1.0.0-Setup.exe (Inno Setup 6: winget install JRSoftware.InnoSetup)

# Or by hand:
. .\windows\dev-env.ps1                              # MSVC + Swift environment for this shell
swift build --build-system native                    # debug build
swift test  --build-system native                    # 17 tests
.build\x86_64-unknown-windows-msvc\debug\zigvee.exe --gui
```

Packaged output (`dist\Zigvee-windows-x64\`, about 70 MB, needs no Swift install):
`ZigveeApp.exe` (what users open), `zigvee.exe`, `Zigvee.cmd` (starts `ZigveeApp.exe`), `desktop\` (GUI files), Swift runtime `*.dll`.

Close the Zigvee window before re-running `build.ps1`: it deletes and recreates `dist\`, and a
running `zigvee.exe` keeps that folder locked.

### Two build gotchas (both handled by the scripts)

1. **`'stdlib.h' file not found` / `could not build C module 'SwiftShims'`.** Swift 6.4.4's clang does
   not auto-detect Visual Studio 2026 (v18). Fix: load the MSVC environment first. `windows\dev-env.ps1`
   runs `vcvars64.bat` and copies its variables into the PowerShell session.
2. **Same error even inside that environment** with plain `swift build`. SwiftPM's new default build
   system does not pass the MSVC environment to the compiler. Fix: `--build-system native`. SwiftPM
   prints a deprecation warning for that flag; when it is removed, this needs another answer (a
   toolchain that detects VS 2026, or explicit `-Xcc`/`-Xswiftc` include and library paths).

Harmless noise: `warning: unable to create symbolic link at .build\debug`.
`--static-swift-stdlib` is accepted but has no effect on Windows; the runtime DLLs must ship beside the exe.

## What changed in the source

### New files

| File | Purpose |
|---|---|
| `zigvee/WindowsCompat.swift` | Windows-only (`#if os(Windows)`) shims: Winsock wrappers with POSIX names and `Int32` descriptors (`listen`, `accept`, `recv`, `send`, `setsockopt`, `shutdown`, `close`, `connect`, `getsockname`), `zvTCPSocket()` / `zvBind()`, `inet_addr`, `in_addr(s_addr:)`, `isatty`, `usleep`, console UTF-8 + ANSI setup, piped-stdin reader, PowerShell selection for `run_command`. |
| `zigvee/DesktopApp.swift` | Cross-platform desktop GUI backend: `DesktopApp` (`/desktop-api/*` routes, settings, conversations, memory, SSE chat relay) and `DesktopLauncher` (finds `desktop/`, starts the server on 127.0.0.1, opens the app window, exits when the window closes). |
| `zigvee/DesktopProviders.swift` | Round 2. Port of `ZigveeGUI/ExternalAPIClient.swift` + `MCPClient.swift` + `AgyCLIClient`: provider list, `api_keys.json` / `mcp_servers.json` stores (same JSON shape as the Mac), live model discovery, payload builders (`DesktopChatPayloads`), `SSETranslator` (Gemini and Claude streams → OpenAI-style chunks, so the browser has one parser), MCP JSON-RPC (`initialize`, `tools/list`, `tools/call`), `planChat` routing and the `agy --output-format stream-json` bridge. Round 3 adds `DesktopClaudeCLI` (`claude --print --output-format stream-json --verbose --include-partial-messages`, prompt on stdin, `--resume <session id>`) and the shared `streamCLIAgent` runner both CLIs use. Round 4 adds tool calling: `functionDeclarations` / `input_schema` / `tools` payloads and tool-call deltas normalized to OpenAI `delta.tool_calls` (a Gemini `thoughtSignature` travels as `thought_signature` and is echoed back). |
| `zigvee/DesktopStudio.swift` | Round 2. Music / Picture / Video Studio backend: `StudioCatalog` (engines, presets, prompt builders ported from `MusicEngines.swift`, `MediaManager.swift`, `VideoStudio.swift`), background jobs with progress + cancel, media library (`media/<kind>/` + `library.json`). |
| `zigvee/DesktopTools.swift` | Round 4. `tools/execute` (session key required), storage folders, token ledger, tool log, workspace state, singer profiles, message search, studio uploads and library edits, remote MCP tool calls. |
| `zigvee/DesktopModels.swift` | Round 4. Model manager: Ollama tags / pull / delete / create, downloads through a `.part` file, `llama-server.exe` start/stop, `sd-cli.exe` pictures, built-in MCP host. |
| `zigvee/DesktopMusic.swift` | Local songs: model parts, engine request file, log-based progress, unloading Ollama models first, cancel. |
| `windows/build-music-engine.ps1` | Builds acestep.cpp at a pinned commit into `.build\music-engine`; `build.ps1` ships that folder. |
| `zigvee/DesktopTrainer.swift` | Round 4. Plain-Swift port of `ZigveeGUI/GGUFTrainer.swift` (no Accelerate, no llama.xcframework): SIMD + `concurrentPerform` matrix products and its own GGUF v3 writer / reader. |
| `desktop/features.js` | Round 4. Everything around the chat (approvals, sub-chat, voice, ledger, history, models, trainer, studio extras, help). |
| `desktop/documents.js` | Round 4. Attachment readers: text, PDF text extraction, picture downscaling. |
| `desktop/storyboard.js` | Round 4. Canvas + MediaRecorder storyboard renderer, WAV export with fades. |
| `Tests/ZigveeLinuxTests/DesktopFeatureTests.swift` | Round 4. 8 tests: local music requests and progress, model files over 2 GB, Hugging Face file list, trainer gradients vs finite differences, GGUF round trip, tool payloads/streams, large `run_command` output, the new routes. |
| `desktop/index.html`, `styles.css`, `app.js`, `logo.svg` | The GUI itself (script order: documents, storyboard, features, app). Plain HTML/CSS/JS, no build step, no CDN, works offline. |
| `Sources/CSQLiteWindows/` | Official SQLite amalgamation 3.55.0 (`sqlite3.c`, `include/sqlite3.h`), built as the `CSQLite` C target on Windows so no SQLite DLL is needed. Download SHA3-256 verified against sqlite.org. |
| `windows/dev-env.ps1`, `windows/build.ps1` | Developer environment and build/test/package script. |
| `windows/launcher.c` | `ZigveeApp.exe`, built by `build.ps1` with `cl.exe`. Runs `zigvee.exe --gui` without a console, brings the open window forward on a second click, and tags Edge's window with the app ID `Zigvee.Desktop` so it has its own taskbar button and can be pinned. |
| `windows/installer.iss` | Inno Setup 6 script: per-user install to `%LOCALAPPDATA%\Programs\Zigvee`, Start menu entry, optional desktop shortcut, uninstaller. Never touches user data. |
| `windows/zigvee.ico`, `desktop/icon.png`, `windows/make-icon.py` | Windows icon, made from the Mac `AppIcon` artwork. 16–24 px frames are cropped to the chip so they stay readable. |
| `GEMINI.md` | This file. |

### Edited files

| File | Change |
|---|---|
| `Package.swift` | New `#elseif os(Windows)` branch: `CSQLite` C target + link `ws2_32`; does not reference `Frameworks/llama.xcframework`. Linux and macOS branches untouched. |
| `zigvee/WebServer.swift` | Windows socket branches. New `routeHandler` hook (runs before built-in routes). `ParsedHTTPRequest`, `sendJSON`, `sendResponse`, `sendAll` are no longer `private`; `sendAll` now returns `Bool` (false when the client has gone). `maxBodyBytes` is a config value (10 MB default, 128 MB for the GUI), and a body shorter than its `Content-Length` is now refused instead of being handled as if complete. `.exe` / `.msi` MIME types and forced download. |
| `zigvee/MCPServer.swift` | Windows socket branches. `disk_usage` tool lists volumes through `FileManager` instead of `/bin/df`. `sd-cli.exe` lookup uses `;`-separated `PATH`. |
| `zigvee/LlamaServer.swift` | Windows socket branch in `findFreePort`; no `kill(SIGKILL)` on Windows; looks for `llama-server.exe` on `PATH`. |
| `zigvee/TerminalUI.swift` | Console setup on Windows; no `/dev/tty`; piped stdin read through Win32 (`PeekNamedPipe`) instead of `fstat`/`poll`. |
| `zigvee/Tools.swift` | `run_command` runs through `powershell.exe -NoProfile -NonInteractive -Command` on Windows; tool description text is per-OS. Round 4: both pipes are drained while the command runs; before, more output than the pipe buffer blocked the command until the 120 s timeout. |
| `zigvee/Zigvee.swift` | Windows `SignalController` built on `SetConsoleCtrlHandler` (Windows has no `DispatchSourceSignal`/`SIGHUP`). `/memory open` uses Explorer. `--gui` dispatch. `exitProcess` is no longer `private`. |
| `zigvee/CLIOptions.swift` | New options `--gui`, `--gui-port`, `--gui-root`, `--gui-no-open`. |
| `zigvee/ChatClient.swift` | New optional `modelName`, sent as `"model"` when set, so `zigvee --url http://127.0.0.1:11434 -m <model>` works with Ollama (it rejected requests without a model). |
| `zigvee/NativeLlamaEngine.swift` | Import block only (`WinSDK`). |
| `Tests/ZigveeLinuxTests/LinuxCoreTests.swift` | Raw-socket helper compiles on Windows; new tests `testDesktopAppSettingsConversationsAndLocalOnlyGuard`, `testDesktopProvidersTagsFoldersAndTranslators`, `testDesktopMCPServerChatAndStudiosEndToEnd` (the last one runs a fake MCP host in-process). |
| `Zigvee.xcodeproj/project.pbxproj` | `DesktopApp`, `DesktopProviders`, `DesktopStudio`, `DesktopTools`, `DesktopModels`, `DesktopTrainer` and `DesktopMusic` `.swift` added to the `zigvee` CLI target (hand-edited, IDs `A100D001…7` / `A200D001…7`). |
| `README.md` | Windows section and updated test counts. |

Design choice for sockets: Winsock `SOCKET` handles are carried as `Int32`, the type the macOS/Linux
code already uses, so `fd >= 0` checks and most call sites did not need to change. Only `socket()`
and `bind()` needed explicit Windows branches, because their Winsock overloads were ambiguous.

## How the Windows GUI works

```
Zigvee window (Edge/Chrome --app)  ──HTTP──►  zigvee.exe --gui  ──HTTP──►  Ollama / llama-server / cloud
     desktop/*.html,css,js                    127.0.0.1:<auto port>          OpenAI-compatible /v1/*
```

- `zigvee --gui` serves `desktop/` and `/desktop-api/*` on `127.0.0.1` only, then opens Microsoft Edge
  (or Chrome) in `--app=` mode with its own profile in `%LOCALAPPDATA%\Zigvee\window-profile`.
  Closing the window ends `zigvee.exe`. If no Chromium browser is found it opens the default browser.
- When double-clicked, `zigvee.exe` hides its own console window; from a terminal it leaves it alone.
- **One windowed copy at a time**: `--gui` holds the mutex `Local\ZigveeDesktopApp`. A second Edge start with the same
  profile hands its window to the first and exits, which used to leave that window without a server. `ZigveeApp.exe`
  and the installer check the same name. `--gui-no-open` is exempt.
- The icon and version details are linked into `zigvee.exe` only by `build.ps1` (`-Xlinker zigvee.res`); a plain
  `swift build` has the default icon. The version comes from `AppMetadata.version`.
- `desktop/` is found next to the exe, then up to four parent folders, then the current folder
  (or pass `--gui-root`).
- **Security**: every `/desktop-api` request must carry `X-Zigvee-Desktop: 1` and a loopback `Host`;
  a foreign `Origin` is rejected. This stops other web pages from driving the local API. The saved
  API key is never returned to the browser (`hasApiKey` only).
- **Tools need one more secret**: a random key made at each launch, passed only in the window address (`#key=…`) and
  moved to `sessionStorage`. `tools/execute` refuses calls without it, so another program on the PC cannot use the port
  to run commands. The page also has a Content-Security-Policy that allows only its own scripts.
- **Tool loop** (in `app.js`, `runTurn`): stream → approval dialog → `tools/execute` → stream again, at most 10 rounds.
  Repeated identical calls, two memory-only rounds or two all-failed rounds force a plain-text answer. Models that answer
  "does not support tools" are asked again without them, and the reply says so. Not offered to `agy` / Claude CLI,
  which have their own tools.

### `/desktop-api` routes

| Route | Purpose |
|---|---|
| `GET state`, `PUT settings` | App info and settings (`baseURL`, `apiKey`, `model`, `systemPrompt`, `temperature`, `topP`, `maxTokens`, `theme`, `includeMemory`, `showThinking`). |
| `GET models?provider=<id>` | Models for `local`, `gemini`, `openai`, `claude`, `mcp:<id>`, `agy` or `claudecli` (live list when a key is saved, suggested list otherwise). |
| `GET providers`, `PUT providers/<gemini\|openai\|claude>`, `POST select-model` | Provider list (keys reported only as `hasKey`), save/remove an API key, remember the picked provider + model. |
| `POST mcp-servers`, `PUT/DELETE mcp-servers/<id>`, `POST mcp-servers/<id>/test` | External MCP servers; Test runs `initialize` + `tools/list` + `/v1/models`. |
| `GET/PUT folders` | Folder list (`folders.json`). Tags, folder and pin are fields on each conversation. |
| `GET studio/catalog`, `POST studio/generate`, `GET studio/jobs/<id>`, `POST studio/cancel/<id>` | Studio engines/presets and background generation jobs. |
| `GET studio/library`, `GET studio/file/<id>`, `DELETE studio/library/<id>`, `POST studio/reveal` | Generated media. The UI loads files as blobs because `<audio>`/`<img>` cannot send the guard header. |
| `POST tools/execute`, `GET tools`, `GET/POST/DELETE tool-log` | Run one approved tool (needs `X-Zigvee-Key`), tool info, log (250 entries). |
| `GET/POST/DELETE usage`, `GET/PUT workspace`, `GET search?q=`, `GET/PUT singers` | Token ledger, restored window state, message-text search, singer profiles. |
| `GET storage`, `POST storage/<key>` | Save folders; `{"action":"pick"\|"reveal"}`. |
| `POST studio/upload?kind=&ext=&title=&fields=`, `PUT studio/library/<id>` | Raw-body upload into the library; title, favorite, cover. |
| `GET mcp-servers/<id>/tools`, `POST mcp-servers/<id>/call` | Remote MCP tools. |
| `GET model-manager/search?q=`, `GET model-manager/repo?id=` | Hugging Face GGUF search and the single-file models in one repository, with sizes and the Ollama tag. |
| `GET model-manager`, `GET model-manager/transfers`, `POST model-manager/{pull,download,cancel,clear,delete,register,serve,stop-serving,mcp-host}` | Model manager. |
| `GET trainer/status?since=`, `GET trainer/dataset?source=`, `POST trainer/{start,stop,jsonl}` | GGUF trainer. |
| `GET conversations`, `GET/PUT/DELETE conversations/<id>` | One JSON file per chat (`tags`, `folderId`, `pinned`, `provider`, `model`, `messages[].images`). |
| `GET memory`, `GET/PUT/DELETE memory/<topic>`, `POST memory-append`, `POST open-memory-folder` | Markdown memory through the existing `MemoryStore`. |
| `POST chat` | Adds the system prompt (+ memory block), routes by `provider`, and always answers with OpenAI-style SSE. A failed write to the browser cancels generation upstream / terminates `agy` (this is how Stop works). |

### Local music engine

- `ace-lm` (plans the song, writes missing lyrics, emits 5 audio codes per second) then `ace-synth` (codes → 48 kHz WAV),
  run one after the other in a temp folder. Only one model part is on the graphics card at a time.
- Built with run-time backends: `ggml-vulkan.dll` plus one CPU DLL per processor generation, so the same folder works
  on any graphics card or none. The upstream project's own Windows binaries are not used.
- Models come from `Serveurperso/ACE-Step-1.5-GGUF`: planner, generator, text reader and decoder, one of each.
- Ollama models on this PC are unloaded first (`keep_alive: 0`); on an 8 GB card they leave no room otherwise.
- Swift's `URLResourceValues.fileSize` crashes on Windows for files over 2 GB. Use `DesktopApp.fileSize` instead.
- Checked on this laptop (RTX PRO 2000, 8 GB): a 30 s song with vocals in 38 s using at most 3.8 GB of graphics memory, a 20 s instrumental in 21 s, and cancel.
- The studio entry is called "Zigvee Local Music": a test keeps "ACE" out of the Music Studio catalog.

### Linux MCP server (`linux/mcp-server/`)

- A small Python server that gives a Linux machine's Ollama models (`/v1/models`, `/v1/chat/completions`) and the same music
  engine (`/v1/audio/generations`, MCP tools `list_models`, `ask_model`, `generate_music`) one address and one key.
- Zigvee waits up to 30 minutes for a song from an MCP server. Cancel closes the connection, and the server then stops the engine.
- Measured on a Quadro K2200 (4 GB): 30 s of music in 96 s, 60 s in 167 s, 120 s in 313 s, 180 s in 515 s. Connect, model choice, chat, song and cancel were run from the GUI.

### Where user data lives on Windows

| Data | Path |
|---|---|
| Settings and chats | `%USERPROFILE%\Documents\Zigvee\desktop\` (`settings.json`, `conversations\*.json`); override with `ZIGVEE_DESKTOP_DIR` |
| Markdown memory | `%USERPROFILE%\Documents\Zigvee\memory\` (shared with the CLI; override with `LOCAL_AI_MEMORY_DIR`) |
| App window browser profile | `%LOCALAPPDATA%\Zigvee\window-profile\`; override with `ZIGVEE_WINDOW_PROFILE_DIR` |
| External API keys, MCP servers | `%LOCALAPPDATA%\Zigvee\api_keys.json`, `mcp_servers.json` (kept out of Documents, which is often cloud-synced; `~/.config/zigvee` on Linux; follows `ZIGVEE_DESKTOP_DIR` when set) |
| Studio media | `Documents\Zigvee\desktop\media\{music,image,video}\` + `media\library.json` |
| Folders | `Documents\Zigvee\desktop\folders.json` |
| Ledger, tool log, window state, singers | `Documents\Zigvee\desktop\token_usage.json`, `tool_history.json`, `workspace_state.json`, `singer_profiles.json` |
| Downloaded / trained models | `%LOCALAPPDATA%\Zigvee\models\`, `image-models\`, `music-models\` (all folders can be changed in Settings → Storage) |
| `agy` working folder | `Documents\Zigvee\desktop\agy-workspace\` |
| Claude CLI working folder | `Documents\Zigvee\desktop\claude-workspace\` |

`settings.json` (local server key), `api_keys.json` and `mcp_servers.json` hold keys in plain text.
They are outside the repository; never copy them into the repo or a release zip.

### GUI features and shortcuts

3-pane layout matching the Mac app: Conversations (search incl. `#tag`, folder filter, sort, tag chips,
pin, rename, delete) · chat (provider + model pickers, pin / folder / `#tags` bar, image attachments by
button, paste or drop, streaming Markdown, collapsible Thinking, tokens/sec, Copy, Stop) · Model Controls
(active model, `agy` mode/effort, temperature, top-p, max tokens, system prompt, memory toggle).
Music / Picture / Video Studio dialog (engine, prompt form, progress + cancel, library with play / Save
As / reuse / delete). Memory manager, Folders and Settings dialogs (local server, External APIs,
MCP Servers). Dark and light themes.

Round-2 behaviour worth knowing:

- `agy` defaults to **Plan (read-only)** mode on PC, so it answers with a plan; Auto / Accept Edits are
  in Model Controls. Only the newest user turn is sent; `agy` keeps history itself (`agyConversationId`
  is stored on the chat).
- **Claude CLI** (provider id `claudecli`, shown only when `claude` is found in `~/.local/bin` or on `PATH`):
  uses the CLI's own sign-in, so no API key is needed. Models are the aliases `default`, `fable`, `opus`,
  `sonnet`, `haiku` (or a custom ID). Permission modes offered: `manual` (default; in print mode nothing can
  approve a tool, so it is effectively chat-only), `plan`, `acceptEdits`, `auto`. `bypassPermissions` is
  deliberately not offered and is rejected by settings validation. Only the newest user turn is sent; the
  session id is stored on the chat as `claudeSessionId` and resumed. Zigvee's system prompt, memory block
  and image attachments are **not** sent on this path, while the CLI still loads the user's own Claude
  settings / CLAUDE.md (about 30k prompt tokens on this laptop for a one-word reply). `CLAUDECODE` env vars
  are stripped from the child process.
- Cloud model lists come from the provider once a key is saved. The Claude fallback list on PC is
  `claude-sonnet-5-5`, `claude-opus-5-5`, `claude-haiku-5-5`, `claude-fable-5-2` (the Mac file still
  suggests older IDs — align one side when merging).
- OpenAI `o1/o3/o4/gpt-5*` models get `max_completion_tokens` and no sampling params.
- Lyria / Nano Banana keys go in the `x-goog-api-key` header (the Mac code puts them in `?key=`).
- Raw PCM audio (`audio/L16`) is wrapped in a WAV header; other audio keeps its container. There is
  no M4A transcode or cover-art embedding on PC.

Round-4 behaviour worth knowing:

- Trained models are toys, as on the Mac. "Add to Ollama" runs `ollama create`; Ollama loads the files.
- Voice input is Edge speech recognition (audio goes to Microsoft). Read-aloud uses the installed Windows / Edge voices.
- Storyboards record in real time and need the window open. Edge writes H.264 + AAC `.mp4`.
- PDF text comes from the file's own text layer (Flate streams, object streams, ToUnicode maps); scans and protected files are refused with a message.
- Exports use the Mac `SavedChatSession` JSON shape; imports accept it, Markdown, and message lists, and always create new chats.
- Sub-conversations open in a dialog (the Mac uses a window), and one reply streams at a time per window. `Ctrl+Shift+N` opens another window.
- **Get models** (sidebar, Model Controls, or "Download more models…" in the model picker) searches Hugging Face. Download goes into Ollama as `hf.co/<repo>:<quant>`; without Ollama it saves the `.gguf`. Gated repositories are listed but cannot be downloaded. Checked for real with a 105 MB model: search, download, Use, chat, delete.
- Claude CLI only sees its `claude-workspace` folder plus **Folders Claude can open** in Model Controls (`claudeCliFolders`, passed as `--add-dir`). `manual` mode reads there; editing needs Accept Edits or Auto.
- "Write lyrics with the chat model" is new on PC; the Mac source has no lyric assistant.

`F1` lists every shortcut. The main ones: `Ctrl+N` new chat · `Ctrl+M` memory · `Ctrl+,` settings · `Ctrl+Shift+D` theme · `Ctrl+\` controls ·
`Enter` send · `Shift+Enter` newline · `Esc` stop.

## Verified on this laptop (2026-12-22)

- `swift test --build-system native`: 17 tests, 0 failures.
- Round 4, the real UI driven in headless Edge: a `qwen2.5:14b` chat that asked for `write_file` (allowed, file written)
  and `run_command` (denied, not run); sub-conversation + recap; export → import; draft and chat restored after a reload;
  PDF / text / picture attachments; storyboard `.mp4` with soundtrack checked with ffprobe; fade export; the trainer, and
  its GGUF loaded and run by Ollama; a Hugging Face download, a failed download, an Ollama pull; the built-in MCP host
  called through the MCP tools dialog.
- Installer round: silent install, Start menu launch, no console window, second click restores a minimized window, two
  fast clicks open one window, reopening straight after closing, setup refuses while Zigvee is open, install over an
  existing copy, uninstall removes the program and keeps user data. Not verified: the setup wizard clicked through by
  hand, a different PC, pinning to the taskbar, and the no-Edge/no-Chrome fallback message.
- **Not verified in round 4:** the microphone and audible speech (headless has neither), the folder picker dialog,
  `llama-server.exe` and `sd-cli.exe` (not installed here), Gemini / OpenAI / Claude tool calls against the real services,
  importing a file exported by the real Mac app.
- Round 2, real UI driven in headless Edge with a JS error hook (0 errors): Ollama chat; tag / pin /
  folder / tag-filter / `#search`; provider switching; Claude without a key shows the "add key"
  message; live `agy models` list; reopening a chat restores its provider and model; all three Studio
  tabs and Settings render; a Lyria job without a key fails with the "add key" message.
- Round 2, one real `agy` prompt through `/desktop-api/chat` (streamed text, thinking steps, usage,
  conversation id).
- Round 3, Claude CLI 2.1.355: provider and model list, one real prompt streamed through
  `/desktop-api/chat`, and a second prompt that resumed the same session and recalled the first reply.
  Not clicked through in the window; tool-using modes (`plan` / `acceptEdits` / `auto`) not exercised.
- Round 2, fake MCP server (in the test suite): add + test server, model discovery, streamed chat,
  Music Studio and Picture Studio jobs, file download, delete.
- **Not verified in round 2:** any real Gemini / OpenAI / Anthropic chat, and any real Lyria /
  Nano Banana / Veo / Sora generation (no API keys on this PC); the MCP video engine; image
  attachments against a vision model.
- `zigvee.exe --version`, `--help`, `--serve-web` routes and `--serve-mcp` routes (through the tests).
- `zigvee --url http://127.0.0.1:11434 -m llava:7b "…"` returned a reply in the terminal.
- GUI: headless Edge render of the empty state and a saved chat; an end-to-end run where the real UI
  sent a prompt, streamed the reply from Ollama, showed tokens/sec and saved the chat; the packaged
  exe ran with only `C:\Windows\System32` on `PATH`; closing the window ended the backend.

Not verified: clicking through every control by hand, a machine without the VC++ runtime, Chrome
instead of Edge, Linux `--gui`, and anything on macOS.

## Before merging on the Mac

1. **Build in Xcode.** `Zigvee.swift` now calls `DesktopLauncher`, so the `zigvee` target needs
   the seven `Desktop*.swift` files. They were added to
   `project.pbxproj` by hand and have not been opened in Xcode.
   If Xcode complains, remove the references and re-add the files to the `zigvee` target.
   `WindowsCompat.swift` is not in the Xcode project and does not need to be (it compiles to nothing off Windows).
2. **Run the 74 macOS XCTests and `swift test` on Linux.** The shared edits are small, but
   `WebServer.sendAll` changed its return type and `ChatClient.init` gained a parameter (both defaulted
   / discardable, so existing callers should compile unchanged).
3. **Linux CI** builds the new test too; it uses only `URLSession` and local files.
4. `--gui` also works in principle on macOS and Linux (it opens Chrome/Edge app mode or the default
   browser). The Mac app remains the real GUI there.
5. `.gitignore` already ignores `dist/` and `.build/`. `Sources/CSQLiteWindows/sqlite3.c` is 9.8 MB
   and is meant to be committed.
6. Website download: `dist\zigvee-1.0.0-windows-x64.zip` is binary-only (exe, DLLs, `desktop\`
   UI files, launcher). `website/download.html` has not been updated with a Windows entry.

## Suggested next steps

1. **Try the microphone, read-aloud and folder picker by hand** (see "Not verified in round 4").
2. **Local GPU inference without Ollama**: bundle `llama-server.exe` (CUDA/Vulkan build) and start it
   through the existing `ManagedLlamaServer`, or link `llama.dll` so `NativeLlamaEngine` works on Windows.
3. **Test the cloud paths with real keys** (Gemini / OpenAI / Claude chat, Lyria, Nano Banana, Veo,
   Sora), including tool calls, and fix any model-ID or response-shape drift.
4. **Packaging**: code signing (SmartScreen warns about the unsigned installer), a Windows entry on
   `website/download.html`, and a WebView2 host instead of Edge `--app` if a fully native window is wanted.
5. **Build system**: drop `--build-system native` once the toolchain finds VS 2026 on its own.

## Standing rules (from the handoff brief)

Zigvee branding only (never the legacy `local_ai` name in new work). In the app UI say **MCP** for
remote tool/compute servers; do not put "ACE" in the Music Studio window title. No secrets, API keys
or chat transcripts in the repository. Website downloads are prebuilt binaries only, never source.
