#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif
import Foundation

enum ANSI {
    #if os(Windows)
    static let isTTY: Bool = WindowsPlatform.consoleReady && isatty(STDOUT_FILENO) != 0
    #else
    static let isTTY: Bool = isatty(STDOUT_FILENO) != 0
    #endif
    static let useColor: Bool = isTTY && ProcessInfo.processInfo.environment["NO_COLOR"] == nil

    static let dim = "2"
    static let bold = "1"
    static let cyan = "36"
    static let green = "32"
    static let yellow = "33"
    static let red = "31"
    static let magenta = "35"

    static func style(_ code: String, _ text: String) -> String {
        guard useColor else { return text }
        return "\u{001B}[\(code)m\(text)\u{001B}[0m"
    }
}

enum TerminalIO {
    static func writeOut(_ text: String) {
        if let data = text.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
        }
    }

    static func writeErr(_ text: String) {
        if let data = text.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }

    static func promptLine(_ prompt: String) -> String? {
        writeOut(prompt)
        return Swift.readLine(strippingNewline: true)
    }

    static func readConfirmationLine(_ prompt: String) -> String? {
        if isatty(STDIN_FILENO) != 0 {
            writeOut(prompt)
            return Swift.readLine(strippingNewline: true)
        }

        #if os(Windows)
        // No /dev/tty on Windows: a piped stdin cannot answer a confirmation prompt.
        return nil
        #else
        // If stdin was piped, try reading directly from /dev/tty
        guard let tty = fopen("/dev/tty", "r+") else {
            return nil
        }
        defer { fclose(tty) }

        fputs(prompt, tty)
        fflush(tty)

        var buffer = [CChar](repeating: 0, count: 1024)
        guard fgets(&buffer, Int32(buffer.count), tty) != nil else {
            return nil
        }
        return String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
        #endif
    }

    static func readAllPipedStdin() -> String? {
        guard isatty(STDIN_FILENO) == 0 else { return nil }
        #if os(Windows)
        return WindowsPlatform.readPipedStdin()
        #else
        // In Xcode's debug console, stdin is not a TTY but shouldn't block waiting for EOF
        // if launched interactively without arguments and no redirected file/pipe.
        var st = stat()
        if fstat(STDIN_FILENO, &st) == 0 {
            let mode = st.st_mode & S_IFMT
            if mode != S_IFIFO && mode != S_IFREG {
                return nil
            }
            if mode == S_IFREG && st.st_size == 0 {
                return nil
            }
        }
        // Only read piped stdin if data is actually available or it's a regular file/pipe with input.
        var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        if poll(&pfd, 1, 10) <= 0 {
            return nil
        }
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return nil
        }
        return text.isEmpty ? nil : text
        #endif
    }
}

func expandPath(_ raw: String) -> URL {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let expanded: String
    if raw == "~" {
        expanded = home
    } else if raw.hasPrefix("~/") {
        expanded = home + String(raw.dropFirst())
    } else {
        expanded = (raw as NSString).expandingTildeInPath
    }
    return URL(fileURLWithPath: expanded).standardizedFileURL
}

func formatStats(timings: [String: Any]?) -> String {
    guard let timings else { return "" }
    var parts: [String] = []
    if let predN = timings["predicted_n"] as? Int,
       let predTps = timings["predicted_per_second"] as? Double {
        parts.append(String(format: "%d tok @ %.1f tok/s", predN, predTps))
    }
    if let promptN = timings["prompt_n"] as? Int, promptN > 0 {
        if let promptTps = timings["prompt_per_second"] as? Double {
            parts.append(String(format: "prompt %d tok @ %.0f tok/s", promptN, promptTps))
        } else {
            parts.append("prompt \(promptN) tok")
        }
    }
    guard !parts.isEmpty else { return "" }
    return ANSI.style(ANSI.dim, "  [\(parts.joined(separator: " | "))]")
}
