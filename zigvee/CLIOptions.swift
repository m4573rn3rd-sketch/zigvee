import Foundation

enum AppMetadata {
    static let appName = "Zigvee"
    static let version = "1.1.0"
    static let companyName = "Zigvee LLC"
    static let developerName = "Brandon McClain"
    static let developerEmail = "bmcclain@zigvee.com"
    static let websiteURL = "https://zigvee.com"
    static let repositoryURL = "https://github.com/m4573rn3rd-sketch/zigvee"
    static let copyright = "Copyright © 2027 Zigvee LLC — Brandon McClain (bmcclain@zigvee.com) — zigvee.com"

    static var versionLine: String {
        "\(appName) \(version) — \(companyName) / \(developerName) <\(developerEmail)> (\(websiteURL))"
    }
}

struct CLIOptions: Equatable {
    var promptParts: [String] = []
    var model: String?
    var modelsDir: URL = expandPath("~/Downloads/source/llm_modles")
    var url: URL?
    var systemPrompt: String = "You are a helpful, concise, and accurate local AI assistant."
    var ctxSize: Int = 4096
    var temperature: Double = 0.7
    var maxTokens: Int = 2048
    var noTools: Bool = false
    var autoApprove: Bool = false
    var noThink: Bool = false
    var hideThinking: Bool = false
    var showStats: Bool = true
    var listModels: Bool = false
    var verbose: Bool = false
    var showHelp: Bool = false
    var showVersion: Bool = false
    var serveMCP: Bool = false
    var mcpHost: String = "0.0.0.0"
    var mcpPort: UInt16 = 8090
    var mcpAPIKey: String = ""
    var mcpUpstreamURL: URL? = nil
    var mcpInheritFD: Int32? = nil
    var hotStorageDir: URL? = nil
    var patchApplyPath: URL? = nil
    var runSanityCheck: Bool = false
    var showJEPAStatus: Bool = false
    var jepaCriticCandidate: String? = nil
    var jepaContextText: String? = nil
    var jepaTrainPath: URL? = nil
    var jepaLearn: Bool = false
    var hotUnloadName: String? = nil
    var noHotModules: Bool = false
    var imageModelPath: URL? = nil
    var imageModelsDir: URL? = nil
    var musicEngineDir: URL? = nil
    var musicModelsDir: URL? = nil
    var generateImagePrompt: String? = nil
    var generateMusicPrompt: String? = nil
    var generateVideoPrompt: String? = nil
    var mcpClientURL: URL? = nil
    var outputPath: URL? = nil
    var lyricsText: String? = nil
    var instrumental: Bool = false
    var mediaDuration: Int? = nil
    var audioFormat: String? = nil
    var inputImagePath: URL? = nil
    var inputAudioPath: URL? = nil
    var mediaWidth: Int? = nil
    var mediaHeight: Int? = nil
    var mediaSteps: Int? = nil
    var serveWeb: Bool = false
    var webHost: String = "0.0.0.0"
    var webPort: UInt16 = 8080
    var webRoot: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    var webDBPath: URL? = nil
    var apiUser: String? = nil
    var apiPassword: String? = nil
    var serveMail: Bool = false
    var mailDomain: String? = nil
    var smtpPort: UInt16 = 25
    var submissionPort: UInt16 = 587
    var imapsPort: UInt16 = 993
    var imapPort: UInt16 = 0
    var mailTLSCert: String? = nil
    var mailTLSKey: String? = nil
    var dkimKey: String? = nil
    var dkimSelector: String = "mail"
    var fail2banEvent: Bool = false
    var fail2banImportPath: String? = nil
    var fail2banBackfillGeoIP: Bool = false
    var fail2banJail: String = ""
    var fail2banAction: String = ""
    var fail2banIP: String = ""
    var fail2banFailures: Int = 0
    var fail2banBantime: String = "0"
    var fail2banDetails: String = ""
    var fail2banLocation: String = ""
    var fail2banISP: String = ""
    var gui: Bool = false
    var guiPort: UInt16 = 0
    var guiRoot: URL? = nil
    var guiNoOpen: Bool = false
    var inspectModelPath: URL? = nil
    var optimizeModelPath: URL? = nil
    var quantizeFormat: String = "q8_0"
    var pruneRatio: Float = 0.0
    var benchmarkModelPath: URL? = nil
    var showBenchmarkHistory: Bool = false
    var ragIndexPath: URL? = nil
    var ragSearchQuery: String? = nil
    var showDBStats: Bool = false
    var jsonOutput: Bool = false
    var autoloop: Bool = false
    var autoloopOvernight: Bool = false
    var autoloopForever: Bool = false
    var autoloopHours: Double = 3.0
    var autoloopMaxIterations: Int = 40
    var autoloopBranch: String = "autoloop/local-ai-improvements"
    var showAutoloopReport: Bool = false
    var wikiLoop: Bool = false
    var wikiDir: URL = expandPath("~/Downloads/source/zigvee.wiki")
    var wikiBranch: String = "docs/local-ai-wiki-loop"

    static let defaultModelName = "Qwen3.5-4B-Q4_K_M.gguf"

    /// `zigvee -cam -facedection -gui`, with one or two dashes, and with "detection" spelled either way.
    static func wantsCamera(_ args: [String]) -> Bool {
        guard let first = args.first?.lowercased() else { return false }
        let camera = ["-cam", "--cam", "-facedection", "--facedection", "-facedetection", "--facedetection"]
        return camera.contains(first) || (["-gui", "--gui"].contains(first) && args.dropFirst().contains { camera.contains($0.lowercased()) })
    }

    static func parse(_ args: [String]) throws -> CLIOptions {
        var opts = CLIOptions()
        var i = 1
        func requireValue(_ flag: String) throws -> String {
            i += 1
            guard i < args.count else {
                throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Missing value for \(flag)"])
            }
            return args[i]
        }

        while i < args.count {
            let arg = args[i]
            switch arg {
            case "-h", "--help":
                opts.showHelp = true
            case "-V", "--version":
                opts.showVersion = true
            case "-m", "--model":
                opts.model = try requireValue(arg)
            case "--models-dir":
                opts.modelsDir = expandPath(try requireValue(arg))
            case "--url":
                let raw = try requireValue(arg)
                guard let parsed = URL(string: raw), parsed.scheme != nil, parsed.host != nil else {
                    throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid URL: \(raw)"])
                }
                opts.url = parsed
            case "-s", "--system":
                opts.systemPrompt = try requireValue(arg)
            case "-c", "--ctx-size":
                let val = try requireValue(arg)
                guard let n = Int(val), n > 0 else {
                    throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid --ctx-size: \(val)"])
                }
                opts.ctxSize = n
            case "-t", "--temp":
                let val = try requireValue(arg)
                guard let d = Double(val), d >= 0.0, d <= 2.0 else {
                    throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid --temp: \(val)"])
                }
                opts.temperature = d
            case "--max-tokens":
                let val = try requireValue(arg)
                guard let n = Int(val), n > 0 else {
                    throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid --max-tokens: \(val)"])
                }
                opts.maxTokens = n
            case "--no-tools":
                opts.noTools = true
            case "-y", "--yes":
                opts.autoApprove = true
            case "--no-think":
                opts.noThink = true
            case "--hide-thinking":
                opts.hideThinking = true
            case "--stats":
                opts.showStats = true
            case "--no-stats":
                opts.showStats = false
            case "--list-models":
                opts.listModels = true
            case "-v", "--verbose":
                opts.verbose = true
            case "--serve-mcp":
                opts.serveMCP = true
            case "--mcp-host":
                opts.mcpHost = try requireValue(arg)
            case "--mcp-port":
                let val = try requireValue(arg)
                guard let p = UInt16(val), p > 0 else {
                    throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid --mcp-port: \(val)"])
                }
                opts.mcpPort = p
            case "--mcp-api-key":
                opts.mcpAPIKey = try requireValue(arg)
            case "--mcp-upstream":
                let raw = try requireValue(arg)
                guard let parsed = URL(string: raw), parsed.scheme != nil, parsed.host != nil else {
                    throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid --mcp-upstream URL: \(raw)"])
                }
                opts.mcpUpstreamURL = parsed
            case "--mcp-inherit-fd":
                let val = try requireValue(arg)
                guard let fd = Int32(val), fd >= 0 else {
                    throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid --mcp-inherit-fd: \(val)"])
                }
                opts.mcpInheritFD = fd
            case "--hot-modules-dir":
                opts.hotStorageDir = expandPath(try requireValue(arg))
            case "--patch-apply":
                opts.patchApplyPath = expandPath(try requireValue(arg))
            case "--sanity-check":
                opts.runSanityCheck = true
            case "--jepa-status":
                opts.showJEPAStatus = true
            case "--jepa-critic":
                opts.jepaCriticCandidate = try requireValue(arg)
            case "--jepa-context":
                opts.jepaContextText = try requireValue(arg)
            case "--jepa-train":
                opts.jepaTrainPath = expandPath(try requireValue(arg))
            case "--jepa-learn":
                opts.jepaLearn = true
            case "--hot-unload":
                opts.hotUnloadName = try requireValue(arg)
            case "--no-hot-modules":
                opts.noHotModules = true
            case "--image-model":
                opts.imageModelPath = expandPath(try requireValue(arg))
            case "--image-models-dir":
                opts.imageModelsDir = expandPath(try requireValue(arg))
            case "--music-engine-dir":
                opts.musicEngineDir = expandPath(try requireValue(arg))
            case "--music-models-dir":
                opts.musicModelsDir = expandPath(try requireValue(arg))
            case "--generate-image":
                opts.generateImagePrompt = try requireValue(arg)
            case "--generate-music":
                opts.generateMusicPrompt = try requireValue(arg)
            case "--generate-video":
                opts.generateVideoPrompt = try requireValue(arg)
            case "--mcp-url":
                let raw = try requireValue(arg)
                guard let parsed = URL(string: raw), parsed.scheme != nil, parsed.host != nil else {
                    throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid --mcp-url: \(raw)"])
                }
                opts.mcpClientURL = parsed
            case "-o", "--out":
                opts.outputPath = expandPath(try requireValue(arg))
            case "--lyrics":
                opts.lyricsText = try requireValue(arg)
            case "--lyrics-file":
                let p = expandPath(try requireValue(arg))
                opts.lyricsText = try String(contentsOf: p, encoding: .utf8)
            case "--instrumental":
                opts.instrumental = true
            case "--duration":
                let val = try requireValue(arg)
                guard let n = Int(val), n > 0 else {
                    throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid --duration: \(val)"])
                }
                opts.mediaDuration = n
            case "--audio-format":
                opts.audioFormat = try requireValue(arg).lowercased()
            case "--image":
                opts.inputImagePath = expandPath(try requireValue(arg))
            case "--audio":
                opts.inputAudioPath = expandPath(try requireValue(arg))
            case "--width":
                let val = try requireValue(arg)
                guard let n = Int(val), n > 0 else {
                    throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid --width: \(val)"])
                }
                opts.mediaWidth = n
            case "--height":
                let val = try requireValue(arg)
                guard let n = Int(val), n > 0 else {
                    throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid --height: \(val)"])
                }
                opts.mediaHeight = n
            case "--steps":
                let val = try requireValue(arg)
                guard let n = Int(val), n > 0 else {
                    throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid --steps: \(val)"])
                }
                opts.mediaSteps = n
            case "--serve-web":
                opts.serveWeb = true
            case "--web-host":
                opts.webHost = try requireValue(arg)
            case "--web-port":
                let val = try requireValue(arg)
                guard let p = UInt16(val), p > 0 else {
                    throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid --web-port: \(val)"])
                }
                opts.webPort = p
            case "--web-root":
                opts.webRoot = expandPath(try requireValue(arg))
            case "--web-db":
                opts.webDBPath = expandPath(try requireValue(arg))
            case "--api-user":
                opts.apiUser = try requireValue(arg)
            case "--api-password":
                opts.apiPassword = try requireValue(arg)
            case "--serve-mail":
                opts.serveMail = true
            case "--mail-domain":
                opts.mailDomain = try requireValue(arg)
            case "--smtp-port":
                let val = try requireValue(arg)
                guard let p = UInt16(val) else { throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid --smtp-port: \(val)"]) }
                opts.smtpPort = p
            case "--submission-port":
                let val = try requireValue(arg)
                guard let p = UInt16(val) else { throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid --submission-port: \(val)"]) }
                opts.submissionPort = p
            case "--imaps-port":
                let val = try requireValue(arg)
                guard let p = UInt16(val) else { throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid --imaps-port: \(val)"]) }
                opts.imapsPort = p
            case "--imap-port":
                let val = try requireValue(arg)
                guard let p = UInt16(val) else { throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid --imap-port: \(val)"]) }
                opts.imapPort = p
            case "--mail-tls-cert":
                opts.mailTLSCert = expandPath(try requireValue(arg)).path
            case "--mail-tls-key":
                opts.mailTLSKey = expandPath(try requireValue(arg)).path
            case "--dkim-key":
                opts.dkimKey = expandPath(try requireValue(arg)).path
            case "--dkim-selector":
                opts.dkimSelector = try requireValue(arg)
            case "--fail2ban-event":
                opts.fail2banEvent = true
            case "--fail2ban-import":
                opts.fail2banImportPath = try requireValue(arg)
            case "--fail2ban-backfill-geoip":
                opts.fail2banBackfillGeoIP = true
            case "--jail":
                opts.fail2banJail = try requireValue(arg)
            case "--action":
                opts.fail2banAction = try requireValue(arg)
            case "--ip":
                opts.fail2banIP = try requireValue(arg)
            case "--failures":
                opts.fail2banFailures = Int(try requireValue(arg)) ?? 0
            case "--bantime":
                opts.fail2banBantime = try requireValue(arg)
            case "--details":
                opts.fail2banDetails = try requireValue(arg)
            case "--location":
                opts.fail2banLocation = try requireValue(arg)
            case "--isp":
                opts.fail2banISP = try requireValue(arg)
            case "--gui":
                opts.gui = true
            case "--gui-port":
                let val = try requireValue(arg)
                guard let p = UInt16(val) else {
                    throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid --gui-port: \(val)"])
                }
                opts.guiPort = p
            case "--gui-root":
                opts.guiRoot = expandPath(try requireValue(arg))
            case "--gui-no-open":
                opts.guiNoOpen = true
            case "--inspect-model":
                opts.inspectModelPath = expandPath(try requireValue(arg))
            case "--optimize-model":
                opts.optimizeModelPath = expandPath(try requireValue(arg))
            case "--quantize":
                opts.quantizeFormat = try requireValue(arg).lowercased()
            case "--prune":
                let val = try requireValue(arg)
                guard let f = Float(val), f >= 0.0, f <= 0.5 else {
                    throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid --prune ratio (must be 0.0 to 0.5): \(val)"])
                }
                opts.pruneRatio = f
            case "--benchmark-model":
                opts.benchmarkModelPath = expandPath(try requireValue(arg))
            case "--benchmark-history":
                opts.showBenchmarkHistory = true
            case "--rag-index":
                opts.ragIndexPath = expandPath(try requireValue(arg))
            case "--rag-search":
                opts.ragSearchQuery = try requireValue(arg)
            case "--db-stats":
                opts.showDBStats = true
            case "--json":
                opts.jsonOutput = true
            case "--autoloop":
                opts.autoloop = true
            case "--overnight":
                opts.autoloopOvernight = true
            case "--forever":
                opts.autoloopForever = true
            case "--hours":
                let val = try requireValue(arg)
                guard let h = Double(val), h >= 0 else {
                    throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid --hours: \(val)"])
                }
                if h == 0 {
                    opts.autoloopForever = true
                } else {
                    opts.autoloopHours = h
                }
            case "--max-iterations":
                let val = try requireValue(arg)
                guard let n = Int(val), n > 0 else {
                    throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid --max-iterations: \(val)"])
                }
                opts.autoloopMaxIterations = n
            case "--autoloop-branch":
                opts.autoloopBranch = try requireValue(arg)
            case "--autoloop-report":
                opts.showAutoloopReport = true
            case "--wiki-loop":
                opts.wikiLoop = true
            case "--wiki-dir":
                opts.wikiDir = expandPath(try requireValue(arg))
            case "--wiki-branch":
                opts.wikiBranch = try requireValue(arg)
            case "--":
                opts.promptParts.append(contentsOf: args[(i + 1)...])
                return opts
            default:
                if arg.hasPrefix("-") {
                    throw NSError(domain: "CLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "Unknown option: \(arg) (use --help)"])
                }
                opts.promptParts.append(arg)
            }
            i += 1
        }
        return opts
    }

    static func usageText() -> String {
        """
        Usage: zigvee [options] [prompt...]

        Chat with local GGUF models in the terminal using llama.cpp (Metal), with tool calling.

        Options:
          -m, --model <path|name>   GGUF model path or name (default: \(defaultModelName))
          --models-dir <dir>        Models directory (default: ~/Downloads/source/llm_modles)
          --url <http://...>        Connect to a running llama-server / Ollama (add -m <model> for Ollama)
          -s, --system <text>       System prompt
          -c, --ctx-size <n>        Context window size (default: 4096)
          -t, --temp <0.0-2.0>      Sampling temperature (default: 0.7)
          --max-tokens <n>          Max tokens per response (default: 2048)
          --no-tools                Disable local tool-calling (pure text chat)
          -y, --yes                 Auto-approve all tool calls without prompts
          --no-think                Disable model thinking/reasoning mode
          --hide-thinking           Allow thinking internally but hide trace
          --no-stats                Hide token/sec stats
          --list-models             List available .gguf models and exit
          --serve-mcp               Run built-in Streamable-HTTP MCP server
          --mcp-host <ip>           MCP server bind address (default: 0.0.0.0)
          --mcp-port <port>         MCP server port (default: 8090)
          --mcp-api-key <key>       Optional Bearer token for MCP server auth
          --mcp-upstream <url>      Optional upstream OpenAI/Ollama base URL
          --hot-modules-dir <dir>   Directory for Level 1/2/3 hot-swappable modules & patch backups
          --mcp-inherit-fd <fd>     Adopt an already-bound listening socket FD for zero-downtime execv handoff
          --patch-apply <path>      Apply a Level 3 runtime patch bundle (patch.json or dir) with sanity_check()
          --sanity-check            Run system_information:sanity_check() (SQLite, FTS5, modules, patches)
          --jepa-status             Show JEPA World Model architecture, EMA steps & collapse diagnostics
          --jepa-critic <text>      Score a candidate claim against --jepa-context & zigvee.db memory in embedding space
          --jepa-context <text>     Context/state input for --jepa-critic
          --jepa-train <file.json>  Train JEPA Context Encoder + Predictor (stop-gradient EMA Target Encoder) from JSON pairs
          --jepa-learn              Train JEPA on recorded tool/AutoLoop episodes (kept only if held-out episodes improve)
          --hot-unload <name>       Remove a saved hot module without loading it
          --no-hot-modules          Start without loading saved hot modules (safe mode)
          --image-model <path>      Optional diffusion model (.gguf/.safetensors) for MCP image generation
          --image-models-dir <dir>  Optional directory containing image diffusion models
          --music-engine-dir <dir>  Optional directory containing music engine (ace-lm / ace-synth)
          --music-models-dir <dir>  Optional directory containing GGUF music models
          --generate-image <prompt> Generate an AI picture (.png) locally or via --mcp-url
          --generate-music <prompt> Generate an AI song (.mp3/.wav) locally or via --mcp-url
          --generate-video <prompt> Generate an H.264 video (.mp4) locally or via --mcp-url
          --mcp-url <http://...>    Remote Zigvee MCP server URL for --generate-{image,music,video}
          -o, --out <path>          Output file path for generated media
          --lyrics <text>           Song lyrics for --generate-music (or use --lyrics-file <path>)
          --instrumental            Generate instrumental music without vocals
          --duration <sec>          Duration in seconds for --generate-music or --generate-video
          --audio-format <mp3|wav>  Audio format for --generate-music
          --image <path>            Input image (.png/.jpg) for --generate-video
          --audio <path>            Input soundtrack (.mp3/.wav) for --generate-video
          --width <px> / --height <px> / --steps <n>  Dimensions and diffusion steps
          --serve-web               Run built-in Swift static web server (.html, .css, .js, .svg)
          --web-host <ip>           Web server bind address (default: 0.0.0.0)
          --web-port <port>         Web server port (default: 8080)
          --web-root <dir>          Root directory to serve static web files from (default: current dir)
          --web-db <path>           SQLite database file for /api/* REST endpoints (or ZIGVEE_WEB_DB)
          --api-user <user>         Seed/update API username in SQLite (or ZIGVEE_API_USER)
          --api-password <pass>     Seed/update API password in SQLite (or ZIGVEE_API_PASSWORD)
          --serve-mail              Run built-in 100% Swift Mail Server (SMTP 25, Submission 587, IMAPS 993) backed by zigvee.db
          --mail-domain <domain>    Primary mail domain (default: zigvee.com or ZIGVEE_MAIL_DOMAIN)
          --smtp-port <port>        Inbound SMTP port (default: 25; 0 disables)
          --submission-port <port>  Authenticated Submission port (default: 587; 0 disables)
          --imaps-port <port>       Implicit TLS IMAP4rev1 port (default: 993; 0 disables)
          --imap-port <port>        Plain/STARTTLS IMAP4rev1 port (default: 0; set 143 to enable)
          --mail-tls-cert <pem>     TLS certificate chain PEM for STARTTLS/IMAPS (or ZIGVEE_MAIL_TLS_CERT)
          --mail-tls-key <pem>      TLS private key PEM for STARTTLS/IMAPS (or ZIGVEE_MAIL_TLS_KEY)
          --dkim-key <pem>          RSA private key PEM for DKIM signing (or ZIGVEE_DKIM_KEY)
          --dkim-selector <sel>     DKIM DNS selector (default: mail or ZIGVEE_DKIM_SELECTOR)
          --fail2ban-event          Record a Fail2Ban ban/unban event + GeoIP into zigvee.db (--jail, --action, --ip)
          --fail2ban-import <log>   Import Fail2Ban log events into zigvee.db (use '-' for stdin)
          --fail2ban-backfill-geoip Resolve missing GeoIP locations in zigvee.db fail2ban_events
          --gui                     Open the Zigvee desktop app window (Windows; served from ./desktop)
          -cam -facedection -gui    Open the camera window with face and emotion detection (Linux)
          --gui-port <port>         Desktop app local port (default: auto)
          --gui-root <dir>          Directory containing the desktop app files (default: ./desktop next to zigvee)
          --gui-no-open             Start the desktop app server without opening a window
          --inspect-model <path>    Inspect GGUF header, RAM fit, and auto-tuned settings
          --optimize-model <path>   Quantize/prune a GGUF model (use with --quantize / --prune / -o)
          --quantize <fmt>          Target format for --optimize-model (f16, q8_0, q5_k_m, q4_k_m, q3_k_m)
          --prune <0.0-0.5>         Magnitude weight pruning ratio for --optimize-model (default: 0.0)
          --benchmark-model <path>  Benchmark local GGUF tok/s & TTFT and save to zigvee.db
          --benchmark-history       List saved model benchmarks from zigvee.db
          --rag-index <path>        Index folder/file + memory + chats into zigvee.db FTS5 RAG
          --rag-search <query>      Run BM25 full-text RAG search across zigvee.db
          --db-stats                Show zigvee.db size, FTS5 status, and row counts per table
          --json                    Output machine-readable JSON for --inspect-model, --rag-search, --db-stats, --autoloop-report
          --autoloop                Run 100% Swift local-AI improvement, episodic memory & regression loop
          --overnight               Include full FTS5 RAG index, model benchmark matrix & feature brainstormer
          --forever                 Loop continuously forever (with autonomous warning-fixing, feature & test discovery; pause/resume from MCP Web Console)
          --hours <n>               Time budget in hours for --autoloop (default: 3.0; 0 = forever)
          --max-iterations <n>      Max task iterations for --autoloop (default: 40)
          --autoloop-branch <name>  Isolated git branch for --autoloop (default: autoloop/local-ai-improvements)
          --autoloop-report         Show tracked autoloop features, benchmarks & local token savings from zigvee.db
          --wiki-loop               Run 100% Swift local-AI codebase-to-wiki documentation loop
          --wiki-dir <dir>          Wiki git repository path (default: ~/Downloads/source/zigvee.wiki)
          --wiki-branch <name>      Isolated wiki branch (default: docs/local-ai-wiki-loop)

        Interactive Chat, AIML Packs & Neural Model Builder (100% Swift):
          -chat [--gguf <file>]     Interactive AIML chat (supports status, set humor/honesty/..., osdrop)
          -chat -llm [--model FILE] [--gpu N] [--ctx N]  Generative GGUF LLM chat via embedded llama.cpp
          -aiml -pack   [--dir DIR] [--out FILE] [--name NAME]   Pack ./aiml/*.aiml into a GGUF knowledge pack
          -aiml -unpack --gguf FILE [--out DIR]                  Extract AIML files back out of a GGUF pack
          -aiml -info   --gguf FILE                              Inspect AIML GGUF metadata & verify SHA-256
          -aiml -wtest  [--out FILE]                             Self-test weighted F16/F32 GGUF writer
          -model -create [--out FILE] [--embd N] [--layers N] [--heads N] [--kv-heads N] [--ff N] [--ctx N] [--seed N] [--f16]
          -model -train  [--data FILE | --aiml-src DIR | --builtin] [--out FILE] [--steps N] [--lr F] [--seq N] [--batch N]
          -model -chat   [--gguf FILE] [--temp F] [--gpu N]      Chat REPL for your own trained neural GGUF
          -model -run    [--gguf FILE] [--prompt TEXT] [--n N]   One-shot greedy generation smoke test
          -model -info   --gguf FILE                             Inspect GGUF architecture & tensor metadata
          -model -gradcheck                                      Numerical gradient check for TinyLlama backward pass
          -v, --verbose             Show raw llama-server logs
          -V, --version             Show version and developer info
          -h, --help                Show this help
        """
    }
}

enum ModelStore {
    static func listGGUFModels(in dir: URL) -> [URL] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) else {
            return []
        }
        return urls
            .filter { url in
                // Vision projectors and the later parts of a split model cannot be loaded on their own.
                let name = url.lastPathComponent.lowercased()
                let isPart = name.range(of: #"-\d{5}-of-\d{5}\.gguf$"#, options: .regularExpression) != nil
                return name.hasSuffix(".gguf") && !name.contains("mmproj") && (!isPart || name.contains("-00001-of-"))
            }
            .sorted { $0.lastPathComponent.compare($1.lastPathComponent, options: [.numeric, .caseInsensitive]) == .orderedAscending }
    }

    static func resolveModelPath(modelArg: String?, modelsDir: URL) throws -> URL {
        let fm = FileManager.default
        if let arg = modelArg {
            let direct = expandPath(arg)
            if fm.fileExists(atPath: direct.path) {
                return direct.resolvingSymlinksInPath()
            }
            let inDir = modelsDir.appendingPathComponent(arg)
            if fm.fileExists(atPath: inDir.path) {
                return inDir.resolvingSymlinksInPath()
            }
            let matches = listGGUFModels(in: modelsDir).filter {
                $0.lastPathComponent.localizedCaseInsensitiveContains(arg)
            }
            if matches.count == 1 {
                return matches[0].resolvingSymlinksInPath()
            }
            if matches.count > 1 {
                let names = matches.map(\.lastPathComponent).joined(separator: ", ")
                throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Ambiguous model '\(arg)'. Matches: \(names)"])
            }
            let names = listGGUFModels(in: modelsDir).prefix(10).map(\.lastPathComponent).joined(separator: ", ")
            throw NSError(domain: "CLI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Model not found: \(arg)" + (names.isEmpty ? "" : ". Available: \(names)")])
        }

        let defaultURL = modelsDir.appendingPathComponent(CLIOptions.defaultModelName)
        if fm.fileExists(atPath: defaultURL.path) {
            return defaultURL.resolvingSymlinksInPath()
        }
        if let first = listGGUFModels(in: modelsDir).first {
            return first.resolvingSymlinksInPath()
        }
        throw NSError(
            domain: "CLI",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "No .gguf models found in \(modelsDir.path). Pass --model /path/to/model.gguf."]
        )
    }
}

enum ConversationStore {
    static func buildSystemMessage(
        base: String,
        toolsEnabled: Bool,
        memoryStore: MemoryStore? = nil,
        youDecide: Bool? = nil
    ) -> [String: Any] {
        var content = toolsEnabled ? (base + LocalTools.systemAddendum) : base
        if let youDecide { content += ChatAssist.rules(youDecide: youDecide) }
        if let memoryBlock = memoryStore?.systemPromptBlock() {
            content += memoryBlock
        }
        return [
            "role": "system",
            "content": content
        ]
    }

    static func save(_ messages: [[String: Any]], filename: String?, cwd: URL? = nil) throws -> URL {
        var outURL: URL
        if let filename, !filename.isEmpty {
            if let cwd, !filename.hasPrefix("/"), !filename.hasPrefix("~") {
                outURL = cwd.appendingPathComponent(filename)
            } else {
                outURL = expandPath(filename)
            }
        } else {
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyyMMdd-HHmmss"
            let baseDir = cwd ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            outURL = baseDir.appendingPathComponent("chat-\(fmt.string(from: Date())).md")
        }

        if outURL.pathExtension.isEmpty {
            outURL.appendPathExtension("md")
        }

        var sections: [String] = []
        for msg in messages {
            let role = ((msg["role"] as? String) ?? "unknown").capitalized
            var body = (msg["content"] as? String) ?? ""
            if let tcs = msg["tool_calls"] as? [[String: Any]], !tcs.isEmpty {
                let desc = tcs.compactMap { tc -> String? in
                    guard let fn = tc["function"] as? [String: Any],
                          let name = fn["name"] as? String else { return nil }
                    let args = (fn["arguments"] as? String) ?? ""
                    return "- `\(name)(\(args))`"
                }.joined(separator: "\n")
                body = (body.isEmpty ? "" : body + "\n\n") + "**Tool calls:**\n\(desc)"
            }
            sections.append("## \(role)\n\n\(body)\n")
        }
        try sections.joined(separator: "\n").write(to: outURL, atomically: true, encoding: .utf8)
        return outURL
    }
}

enum TurnRunner {
    typealias ConfirmHandler = (String, [String: Any], Bool, inout Set<String>) -> LocalTools.ConfirmationDecision
    typealias ExecuteHandler = (String, [String: Any]) -> (result: String, summary: String)

    static func runTurnWithTools(
        client: ChatBackend,
        messages: inout [[String: Any]],
        printPrefix: Bool,
        autoApproveAll: Bool,
        approvedTools: inout Set<String>,
        onTaskChange: ((Task<Void, Never>?) -> Void)? = nil,
        confirmHandler: ConfirmHandler = LocalTools.confirm,
        executeHandler: ExecuteHandler = LocalTools.execute
    ) async throws -> (timings: [String: Any]?, interrupted: Bool) {
        var lastTimings: [String: Any]?

        for _ in 0..<LocalTools.maxToolRounds {
            var streamResult: StreamTurnResult?
            var streamError: Error?

            let snapshot = messages
            let task = Task {
                do {
                    streamResult = try await client.streamOnce(messages: snapshot, printPrefix: printPrefix)
                } catch {
                    streamError = error
                }
            }
            onTaskChange?(task)
            await task.value
            onTaskChange?(nil)

            if let err = streamError {
                throw err
            }
            guard let res = streamResult else {
                return (lastTimings, true)
            }
            if let t = res.timings {
                lastTimings = t
            }
            if res.interrupted {
                if !res.content.isEmpty {
                    messages.append(["role": "assistant", "content": res.content])
                }
                return (lastTimings, true)
            }

            if res.toolCalls.isEmpty {
                if !res.content.isEmpty {
                    messages.append(["role": "assistant", "content": res.content])
                }
                return (lastTimings, false)
            }

            var assistantMsg: [String: Any] = [
                "role": "assistant",
                "tool_calls": res.toolCalls.map { $0.toJSON() }
            ]
            assistantMsg["content"] = res.content.isEmpty ? NSNull() : res.content
            messages.append(assistantMsg)

            var quitLoop = false
            for tc in res.toolCalls {
                let parsedArgs: [String: Any]
                if let data = tc.arguments.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) {
                    if let dict = obj as? [String: Any] {
                        parsedArgs = dict
                    } else {
                        parsedArgs = ["value": obj]
                    }
                } else if tc.arguments.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    parsedArgs = [:]
                } else {
                    let errJSON = LocalTools.jsonString(["error": "Invalid JSON arguments for \(tc.name)"])
                    TerminalIO.writeOut(ANSI.style(ANSI.red, "  [tool error: malformed arguments for \(tc.name)]\n"))
                    messages.append(["role": "tool", "tool_call_id": tc.id, "content": errJSON])
                    continue
                }

                let decision = confirmHandler(tc.name, parsedArgs, autoApproveAll, &approvedTools)

                switch decision {
                case .quit:
                    messages.append([
                        "role": "tool",
                        "tool_call_id": tc.id,
                        "content": LocalTools.jsonString(["error": "User cancelled tool execution."])
                    ])
                    quitLoop = true
                case .deny:
                    TerminalIO.writeOut(ANSI.style(ANSI.yellow, "  [denied]\n"))
                    messages.append([
                        "role": "tool",
                        "tool_call_id": tc.id,
                        "content": LocalTools.jsonString([
                            "error": "User denied execution of this tool. Do not retry this tool call; reply directly to the user."
                        ])
                    ])
                case .allow:
                    let (resultStr, summary) = executeHandler(tc.name, parsedArgs)
                    TerminalIO.writeOut(ANSI.style(ANSI.dim, "  -> \(summary)\n"))
                    messages.append([
                        "role": "tool",
                        "tool_call_id": tc.id,
                        "content": resultStr
                    ])
                }

                if quitLoop { break }
            }

            if quitLoop {
                TerminalIO.writeOut(ANSI.style(ANSI.yellow, "[tool loop stopped]\n"))
                return (lastTimings, true)
            }
        }

        TerminalIO.writeOut(ANSI.style(ANSI.yellow, "[reached max tool rounds (\(LocalTools.maxToolRounds))]\n"))
        return (lastTimings, false)
    }
}
