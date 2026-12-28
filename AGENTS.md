# Zigvee — AI Assistant Instructions (All Platforms & Tools)

> **Read this first** whenever opening this repository in **Claude**, **Gemini / Antigravity**, **Codex**, **Cursor**, **Copilot**, or any other AI coding assistant.

---

## 1. Mandatory Changelog & Versioning Workflow

1. **Before starting work:** Read [`CHANGELOG.md`](CHANGELOG.md) (especially `## [Unreleased]` and the latest release) and [`BUILDS.md`](BUILDS.md) so you know what was recently changed and **which commit is currently built for each platform** (macOS ARM64, Windows x64, Linux ARM64, Linux x86_64/AMD64).
2. **After every feature, fix, or behavior change:** Append a concise bullet under `## [Unreleased]` in [`CHANGELOG.md`](CHANGELOG.md) under the appropriate subsection (`Added`, `Changed`, or `Fixed`), prefixed with a platform tag:
   - `[All]` — shared core / cross-platform
   - `[macOS]` — `ZigveeGUI/`, `Zigvee.xcodeproj`, Apple Silicon Metal/MLX
   - `[Windows]` — `windows/`, `desktop/`, `WindowsCompat.swift`, `Sources/CSQLiteWindows/`
   - `[Linux]` — Linux SwiftPM, `linux/app/`, `linux/mcp-server/`, CI/CD runner
   - `[Web/API]` — `WebServer.swift`, `SQLiteStore.swift`, `website/`
3. **After cutting a new binary package for any platform:** Update that platform's row (commit SHA, date, machine, SHA-256, highlights) in **both** [`BUILDS.md`](BUILDS.md) and [`website/builds.json`](website/builds.json) so the live Build Matrix on `https://zigvee.com/download.html` stays accurate even when platforms are built in different orders.
3. **When rolling a new version (`MAJOR.MINOR.PATCH`):**
   - Update all four version locations in sync:
     1. `zigvee/CLIOptions.swift` (`AppMetadata.version`) — also read automatically by `windows/build.ps1`
     2. `Zigvee.xcodeproj/project.pbxproj` (`MARKETING_VERSION`)
     3. `.github/workflows/ci-and-deploy.yml` (release zip/dmg/exe filenames)
     4. `website/download.html` (release badge, filenames, sizes, fallback SHA-256)
   - Move `## [Unreleased]` in `CHANGELOG.md` into `## [X.Y.Z] - YYYY-MM-DD`, open a fresh `## [Unreleased]` section above it, and create an annotated git tag (`git tag -a vX.Y.Z -m "Zigvee vX.Y.Z"`).

---

## 2. Standing Project Rules (Non-Negotiable)

- **Repository & Branding:** Work exclusively in the **`zigvee`** repository (`https://github.com/m4573rn3rd-sketch/zigvee`) and wiki (`zigvee.wiki`). Never use legacy project/host names in app UI, code, tests, or public docs — use **Zigvee** for branding and **MCP** for remote compute/tool servers.
- **License & Copyright:** MIT License — `Copyright © 2026 Zigvee LLC — Brandon McClain (m3573rn3rd@gmail.com) — zigvee.com`. Keep this repo strictly public-facing with zero personal/private host references or credentials.
- **Music Studio Naming:** Do **not** put `"ACE"` in the Music Studio window title or catalog display names.
- **Zero Secrets in Git:** Never commit passwords, API keys, SSH credentials, `.env` files, or personal chat transcripts into this public repository.
- **Git Branching:** Do work on a feature/fix branch (e.g., `feat/...`, `fix/...`, `docs/...`) and merge into `main` with `--no-ff` so history stays clear across machines.
- **Website Downloads:** Only publish **prebuilt binaries** to `https://zigvee.com/downloads/` (`.dmg`, `-Setup.exe`, `-windows-x64.zip`, `-linux-x86_64.zip`) — never bundle source code in user downloads.
- **Cross-Platform Guarding:** Keep OS-specific code behind `#if os(Windows)`, `#if os(Linux)`, `#if os(macOS)`, `#if canImport(FoundationNetworking)`, and `#if canImport(llama)` so macOS, Windows, and Linux all build cleanly. Remember Linux CI runs **Swift 6.1** (avoid variable shadowing before closure capture and avoid `URLSession` auth-challenge cancellation quirks on Linux).

---

## 3. Build & Test Commands

### macOS (Apple Silicon)
```bash
swift test
xcodebuild -project Zigvee.xcodeproj -scheme zigvee -destination 'platform=macOS,arch=arm64' build
xcodebuild -project Zigvee.xcodeproj -scheme ZigveeGUI -destination 'platform=macOS,arch=arm64' test
```

### Windows (x64 PowerShell)
See [`GEMINI.md`](GEMINI.md) for detailed Windows setup & architecture notes.
```powershell
.\windows\build.ps1 -Test -Run   # runs 17 SwiftPM tests, Release build, packages dist\, opens GUI
.\windows\build.ps1 -Zip         # builds binary-only dist\zigvee-X.Y.Z-windows-x64.zip
.\windows\build.ps1 -Installer   # builds dist\Zigvee-X.Y.Z-Setup.exe (Inno Setup 6)
```

### Linux (x86_64 / ARM64)
```bash
swift test
swift build -c release
```
Pushing to `main` automatically runs `.github/workflows/ci-and-deploy.yml` on the self-hosted Linux runner (`zigvee.com`), running `swift test`, building the Release binary, updating `SHA256SUMS.txt`, and deploying `website/`.

The same push also runs `.github/workflows/pi-arm64.yml` on a self-hosted Raspberry Pi, which builds and tests Linux ARM64 but deploys nothing. The repository is public: never give that workflow a `pull_request` trigger.

---

## 4. Key Files & Docs

| Path | Purpose |
|---|---|
| `CHANGELOG.md` | Cross-machine / cross-AI change log (always keep `## [Unreleased]` updated) |
| `GEMINI.md` | Detailed Windows port notes, `/desktop-api` routes, local music engine, and Linux MCP notes |
| `zigvee/` | Cross-platform Swift CLI, MCP server, SQLite Web server, and `--gui` backend |
| `ZigveeGUI/` | Native macOS SwiftUI + Metal app (Chat, Picture Studio, Video Studio, Music Studio) |
| `desktop/` | Offline HTML/CSS/JS desktop GUI served by `zigvee --gui` (Windows / cross-platform) |
| `windows/` | Windows launcher (`launcher.c`), Inno Setup script, build & music-engine PowerShell scripts |
| `linux/mcp-server/` | Companion Linux Python MCP server for Ollama + local music generation |
| `website/` | Public website & password-protected `/api-docs.html` deployed to `https://zigvee.com` |
