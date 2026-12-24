# CLAUDE.md — Instructions for Claude

**Primary instructions live in [`AGENTS.md`](AGENTS.md)** — read [`AGENTS.md`](AGENTS.md) and [`CHANGELOG.md`](CHANGELOG.md) before making changes.

For Windows build setup, `/desktop-api` routes, and PC architecture notes, also read [`GEMINI.md`](GEMINI.md).

### Quick Checklist Before Finishing Any Task
1. Append a bullet under `## [Unreleased]` in **`CHANGELOG.md`** prefixed with `[All]`, `[macOS]`, `[Windows]`, `[Linux]`, or `[Web/API]`.
2. If you cut a new platform binary/installer, update **`BUILDS.md`** and **`website/builds.json`** with the commit SHA, date, and SHA-256.
2. Keep changes cross-platform (`#if os(Windows)` / `#if os(Linux)` / `#if os(macOS)` / `#if canImport(FoundationNetworking)`).
3. Never commit secrets, passwords, API keys, or personal chat transcripts.
4. Use Zigvee branding only (say **MCP** in the UI; never put `"ACE"` in Music Studio titles).
5. Run tests for the platform you are on (`swift test` / `.\windows\build.ps1 -Test` / `xcodebuild test`) and commit on a feature branch before merging (`--no-ff`) to `main`.
