#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class ManagedLlamaServer {
    static let stateFileURL = expandPath("~/.zigvee_server.json")

    let modelPath: URL
    let ctxSize: Int
    let gpuLayers: Int
    let cacheType: String
    let reasoningMode: String
    let verbose: Bool
    let host = "127.0.0.1"
    let port: UInt16

    private var process: Process?
    private var logFileURL: URL?
    private var logFileHandle: FileHandle?

    var baseURL: URL {
        URL(string: "http://\(host):\(port)")!
    }

    init(
        modelPath: URL,
        ctxSize: Int = 4096,
        gpuLayers: Int = 99,
        cacheType: String = "q8_0",
        reasoningMode: String = "auto",
        verbose: Bool = false
    ) throws {
        self.modelPath = modelPath
        self.ctxSize = ctxSize
        self.gpuLayers = gpuLayers
        self.cacheType = cacheType
        self.reasoningMode = reasoningMode
        self.verbose = verbose
        self.port = try Self.findFreePort()
    }

    deinit {
        stop()
    }

    /// Checks if another local-ai instance already has a healthy llama-server running the same model.
    static func findReusableServer(
        for modelPath: URL,
        stateFileURL: URL = stateFileURL,
        session: URLSession = .shared
    ) async -> URL? {
        guard let data = try? Data(contentsOf: stateFileURL),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let savedModel = info["model"] as? String,
              let savedPort = info["port"] as? Int,
              savedModel == modelPath.path,
              let url = URL(string: "http://127.0.0.1:\(savedPort)") else {
            return nil
        }

        var req = URLRequest(url: url.appendingPathComponent("health"))
        req.timeoutInterval = 1.0
        do {
            let (_, resp) = try await session.data(for: req)
            if (resp as? HTTPURLResponse)?.statusCode == 200 {
                return url
            }
        } catch {
            return nil
        }
        return nil
    }

    func start(timeout: TimeInterval = 90.0) async throws {
        let serverBinary = try Self.findServerBinary()
        let proc = Process()
        proc.executableURL = serverBinary
        proc.arguments = [
            "-m", modelPath.path,
            "--host", host,
            "--port", String(port),
            "-ngl", String(gpuLayers),
            "-np", "1",
            "-b", "512",
            "-ub", "256",
            "--flash-attn", "on",
            "--cache-type-k", cacheType,
            "--cache-type-v", cacheType,
            "-c", String(ctxSize),
            "--reasoning", reasoningMode,
            "--no-webui"
        ]

        if !verbose {
            proc.standardOutput = FileHandle.nullDevice
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("local-ai-server-\(UUID().uuidString).log")
            _ = FileManager.default.createFile(atPath: tempURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: tempURL)
            proc.standardError = handle
            self.logFileURL = tempURL
            self.logFileHandle = handle
        }

        try proc.run()
        self.process = proc

        let spinner = ["|", "/", "-", "\\"]
        var idx = 0
        let deadline = Date().addingTimeInterval(timeout)
        let showSpinner = isatty(STDERR_FILENO) != 0 && !verbose

        while Date() < deadline {
            if !proc.isRunning {
                if showSpinner { TerminalIO.writeErr("\r\u{001B}[K") }
                let errLog = readRecentLogs()
                stop()
                throw NSError(
                    domain: "ManagedLlamaServer",
                    code: Int(proc.terminationStatus),
                    userInfo: [
                        NSLocalizedDescriptionKey: "llama-server exited early (code \(proc.terminationStatus)):\n\(errLog)"
                    ]
                )
            }

            if await isHealthy() {
                if showSpinner { TerminalIO.writeErr("\r\u{001B}[K") }
                writeStateFile(pid: proc.processIdentifier)
                return
            }

            if showSpinner {
                TerminalIO.writeErr("\r" + ANSI.style(ANSI.dim, "Loading \(modelPath.lastPathComponent) on Metal \(spinner[idx % spinner.count])"))
                idx += 1
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }

        stop()
        throw NSError(
            domain: "ManagedLlamaServer",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for llama-server to load \(modelPath.lastPathComponent)."]
        )
    }

    func stop() {
        if let proc = process {
            process = nil
            clearStateFileIfOwned(pid: proc.processIdentifier)
            if proc.isRunning {
                proc.terminate()
                let deadline = Date().addingTimeInterval(3.0)
                while proc.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                #if !os(Windows)
                // (On Windows `terminate()` is already a hard TerminateProcess.)
                if proc.isRunning {
                    kill(proc.processIdentifier, SIGKILL)
                    proc.waitUntilExit()
                }
                #endif
            }
        }
        try? logFileHandle?.close()
        logFileHandle = nil
        if let url = logFileURL {
            try? FileManager.default.removeItem(at: url)
            logFileURL = nil
        }
    }

    private func writeStateFile(pid: Int32) {
        let info: [String: Any] = [
            "pid": Int(pid),
            "port": Int(port),
            "model": modelPath.path
        ]
        if let data = try? JSONSerialization.data(withJSONObject: info, options: []) {
            try? data.write(to: Self.stateFileURL, options: .atomic)
        }
    }

    private func clearStateFileIfOwned(pid: Int32) {
        guard let data = try? Data(contentsOf: Self.stateFileURL),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let savedPid = info["pid"] as? Int,
              savedPid == Int(pid) else {
            return
        }
        try? FileManager.default.removeItem(at: Self.stateFileURL)
    }

    private func readRecentLogs() -> String {
        try? logFileHandle?.synchronize()
        guard let url = logFileURL,
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return ""
        }
        let recent = text.suffix(1200)
        if recent.count < text.count {
            return String(recent.drop(while: { $0 != "\n" })).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            return String(recent).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func isHealthy() async -> Bool {
        var req = URLRequest(url: baseURL.appendingPathComponent("health"))
        req.timeoutInterval = 1.0
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    private static func findServerBinary() throws -> URL {
        let fm = FileManager.default
        var candidates: [String] = []

        #if os(Windows)
        let envPath = ProcessInfo.processInfo.environment
        if let pathEnv = envPath["PATH"] ?? envPath["Path"] {
            for dir in pathEnv.split(separator: ";") {
                candidates.append("\(dir)\\llama-server.exe")
            }
        }
        candidates.append("\(NSHomeDirectory())\\.local\\bin\\llama-server.exe")
        #else
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append("\(dir)/llama-server")
            }
        }
        candidates.append(contentsOf: [
            "\(NSHomeDirectory())/.local/bin/llama-server",
            "/opt/homebrew/bin/llama-server",
            "/usr/local/bin/llama-server"
        ])
        #endif

        for candidate in candidates {
            if fm.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        throw NSError(
            domain: "ManagedLlamaServer",
            code: 127,
            userInfo: [NSLocalizedDescriptionKey: "Could not find 'llama-server' on PATH or in ~/.local/bin. Install llama.cpp (on a Mac: brew install llama.cpp), then try again."]
        )
    }

    private static func findFreePort() throws -> UInt16 {
        #if os(Windows)
        let sock = zvTCPSocket()
        #else
        #if canImport(Darwin)
        let sockType = SOCK_STREAM
        #else
        let sockType = Int32(SOCK_STREAM.rawValue)
        #endif
        let sock = socket(AF_INET, sockType, 0)
        #endif
        guard sock >= 0 else {
            throw NSError(domain: "ManagedLlamaServer", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Failed to create socket"])
        }
        defer { close(sock) }

        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(bigEndian: 0)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if canImport(Darwin)
                Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #elseif canImport(Glibc)
                Glibc.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #elseif os(Windows)
                zvBind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #endif
            }
        }
        guard bindResult == 0 else {
            throw NSError(domain: "ManagedLlamaServer", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Failed to bind ephemeral port"])
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(sock, $0, &len)
            }
        }
        guard nameResult == 0 else {
            throw NSError(domain: "ManagedLlamaServer", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Failed to read bound port"])
        }
        return UInt16(bigEndian: boundAddr.sin_port)
    }
}
