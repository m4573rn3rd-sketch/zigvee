# Zigvee Platform Build Matrix

Tracks **what is built, at which commit, and on which machine** across macOS, Windows, Linux ARM64, and Linux x86_64/AMD64—since platforms may be built and tested in different orders.

> **Rule for Developers & AI Assistants:** Whenever you build & upload a new binary package for any platform, update **both** this file (`BUILDS.md`) and [`website/builds.json`](website/builds.json) (which drives the live Build Matrix table on `https://zigvee.com/download.html`). The Linux `x86_64` row in `builds.json` is also refreshed automatically by `.github/workflows/ci-and-deploy.yml` on every push to `main`.

| Platform | Arch | App / Package | Version | Commit | Built On | Date | Included Highlights |
|---|---|---|---|---|---|---|---|
| **macOS (Apple Silicon)** | `arm64` | `Zigvee-1.0.0-macos-arm64.dmg` (`Zigvee.app`) | `1.0.0` | `53c26a7` | MacBook (Apple A18 Pro) | 2026-12-22 | Native SwiftUI + Metal, Picture/Video/Music Studios, vocal gender & slider fixes |
| **Windows 10 / 11** | `x86_64` | `Zigvee-1.0.0-Setup.exe` & `zigvee-1.0.0-windows-x64.zip` | `1.0.0` | `5aeff36` | Windows 11 x64 Laptop | 2026-12-23 | Native launcher `ZigveeApp.exe`, Studios, local Vulkan music engine, SQLite 3.55.0 |
| **Linux ARM64** | `aarch64` | `zigvee-1.0.0-linux-arm64.zip` (`ZigveeApp` + `zigvee`) | `1.0.0` | `1b34397` | Raspberry Pi 5 (Debian 12) | 2026-12-24 | 100% Swift native GTK3/WebKit2GTK `ZigveeApp` (no browser), MCP REST API + Live Task Queue + Music/Video/Image generation, `libllama.so` |
| **Linux x86_64 / AMD64** | `x86_64` | `zigvee-1.0.0-linux-x86_64.zip` (`zigvee`) | `1.0.0` | `main` (auto CI) | GitHub Actions (`zigvee.com`) | Auto | Auto-built on every push to `main`: CLI, MCP REST API + landing page, SQLite Web Server |

### How to Tell If a Platform Build Needs Rebuilding
Compare the **Commit** column above against `git rev-parse --short main` (and check [`CHANGELOG.md`](CHANGELOG.md)):
- If a platform's commit is older than `main`, check `git log <platform-commit>..main --oneline` to see which commits are not yet packaged in that platform's binary.
