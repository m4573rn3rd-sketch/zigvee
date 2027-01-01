# Zigvee Platform Build Matrix

Tracks **what is built, at which commit, and on which machine** across macOS, Windows, Linux ARM64, and Linux x86_64/AMD64—since platforms may be built and tested in different orders.

> **Rule for Developers & AI Assistants:** Whenever you build & upload a new binary package for any platform, update **both** this file (`BUILDS.md`) and [`website/builds.json`](website/builds.json) (which drives the live Build Matrix table on `https://zigvee.com/download.html`). The Linux `x86_64` row in `builds.json` is also refreshed automatically by `.github/workflows/ci-and-deploy.yml` on every push to `main`.

| Platform | Arch | App / Package | Version | Commit | Built On | Date | Included Highlights |
|---|---|---|---|---|---|---|---|
| **macOS (Apple Silicon)** | `arm64` | `Zigvee-1.1.0-macos-arm64.dmg` (`Zigvee.app`) | `1.1.0` | `8bbc89a` | MacBook (Apple Silicon) | 2027-01-01 | Native SwiftUI + Metal, Chat with Papers & Web Search, Word/PDF, Studios, AutoLoop & Runtime windows, Mail/DAV/Web Suite |
| **Windows 10 / 11** | `x86_64` | `Zigvee-1.0.0-Setup.exe` & `zigvee-1.0.0-windows-x64.zip` | `1.0.0` | `5aeff36` | Windows 11 x64 Laptop | 2026-12-23 | Native launcher `ZigveeApp.exe`, Studios, local Vulkan music engine, SQLite 3.55.0 |
| **Linux ARM64** | `aarch64` | `zigvee-1.0.0-linux-arm64.zip` (`ZigveeApp` + `zigvee`) | `1.0.0` | `9a0d2d9` | Raspberry Pi 5 (Debian 12) | 2026-12-24 | 100% Swift native GTK3/WebKit2GTK `ZigveeApp` (no browser), MCP REST API + Live Task Queue + Music/Video/Image generation, `libllama.so` |
| **Ubuntu / Linux x86_64** | `x86_64` | `zigvee_1.1.0_amd64.deb` & `zigvee-1.1.0-linux-x86_64.zip` (`ZigveeApp` + `zigvee`) | `1.1.0` | `8bbc89a` | Ubuntu Linux x86_64 (IdeaPad) | 2027-01-01 | 100% Swift native GTK3/WebKit2GTK `ZigveeApp` + `zigvee` CLI/MCP/Mail/DAV/Web Server, `.deb` installer & portable `.zip` |

### How to Tell If a Platform Build Needs Rebuilding
Compare the **Commit** column above against `git rev-parse --short main` (and check [`CHANGELOG.md`](CHANGELOG.md)):
- If a platform's commit is older than `main`, check `git log <platform-commit>..main --oneline` to see which commits are not yet packaged in that platform's binary.
