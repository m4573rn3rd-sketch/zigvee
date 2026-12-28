// WindowsCompat.swift — Windows-only shims so Zigvee's POSIX-style core (sockets, TTY, sleep)
// compiles on Windows with minimal `#if os(Windows)` branches elsewhere.
//
// This whole file is compiled ONLY on Windows; macOS and Linux builds are unaffected.
//
// Design: Winsock `SOCKET` handles are carried as `Int32` "file descriptors" (the same type the
// macOS/Linux code already uses). Kernel handle values on Windows always fit in 32 bits, and
// `INVALID_SOCKET` maps to `-1`, so the existing `fd >= 0` / `fd < 0` checks keep working.
#if os(Windows)
import Foundation
import WinSDK

typealias socklen_t = Int32
typealias sa_family_t = ADDRESS_FAMILY

let INADDR_ANY: UInt32 = 0
let INADDR_NONE: UInt32 = 0xFFFF_FFFF
let SHUT_RDWR: Int32 = 2 // SD_BOTH
let STDIN_FILENO: Int32 = 0
let STDOUT_FILENO: Int32 = 1
let STDERR_FILENO: Int32 = 2

extension in_addr {
    /// Mirrors the POSIX `in_addr(s_addr:)` memberwise initializer (network byte order).
    init(s_addr: UInt32) {
        self.init()
        self.S_un.S_addr = s_addr
    }
}

enum WindowsPlatform {
    /// Winsock must be initialized once per process before any socket call.
    static let winsockReady: Bool = {
        var data = WSADATA()
        return WSAStartup(0x0202, &data) == 0
    }()

    /// Switches the console to UTF-8 and enables ANSI escape sequences (colors, `\r\u{1B}[K`).
    static let consoleReady: Bool = {
        SetConsoleOutputCP(65001)
        SetConsoleCP(65001)
        for std in [STD_OUTPUT_HANDLE, STD_ERROR_HANDLE] {
            guard let handle = GetStdHandle(std), handle != INVALID_HANDLE_VALUE else { continue }
            var mode: DWORD = 0
            if GetConsoleMode(handle, &mode) {
                _ = SetConsoleMode(handle, mode | DWORD(ENABLE_VIRTUAL_TERMINAL_PROCESSING))
            }
        }
        return true
    }()

    @inline(__always)
    static func handle(_ fd: Int32) -> SOCKET {
        SOCKET(UInt64(bitPattern: Int64(fd)))
    }

    @inline(__always)
    static func fd(_ socket: SOCKET) -> Int32 {
        socket == INVALID_SOCKET ? -1 : Int32(truncatingIfNeeded: socket)
    }

    /// Returns piped/redirected stdin text, or nil when stdin is a console or has no data.
    static func readPipedStdin() -> String? {
        guard let handle = GetStdHandle(STD_INPUT_HANDLE), handle != INVALID_HANDLE_VALUE else { return nil }
        let type = GetFileType(handle)
        if type == DWORD(FILE_TYPE_DISK) {
            // Redirected file: always readable to EOF.
        } else if type == DWORD(FILE_TYPE_PIPE) {
            // Only read when data is already waiting, so a GUI-launched process with an idle pipe never blocks.
            var available: DWORD = 0
            var hasData = false
            for _ in 0..<5 {
                if !PeekNamedPipe(handle, nil, 0, nil, &available, nil) { break }
                if available > 0 { hasData = true; break }
                Sleep(10)
            }
            if !hasData { return nil }
        } else {
            return nil
        }
        let data = FileHandle.standardInput.readDataToEndOfFile()
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    /// `powershell.exe` for the `run_command` tool (falls back to `cmd.exe`).
    static func shell(for command: String) -> (executable: URL, arguments: [String]) {
        let root = ProcessInfo.processInfo.environment["SystemRoot"] ?? "C:\\Windows"
        let powershell = root + "\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"
        if FileManager.default.fileExists(atPath: powershell) {
            return (URL(fileURLWithPath: powershell), ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", command])
        }
        return (URL(fileURLWithPath: root + "\\System32\\cmd.exe"), ["/d", "/c", command])
    }
}

// MARK: - POSIX-named socket wrappers (Int32 descriptors)

/// Creates an IPv4 TCP socket (initializing Winsock on first use). Returns -1 on failure.
func zvTCPSocket() -> Int32 {
    guard WindowsPlatform.winsockReady else { return -1 }
    return WindowsPlatform.fd(WinSDK.socket(AF_INET, SOCK_STREAM, Int32(IPPROTO_TCP.rawValue)))
}

func zvBind(_ fd: Int32, _ addr: UnsafePointer<sockaddr>?, _ len: socklen_t) -> Int32 {
    WinSDK.bind(WindowsPlatform.handle(fd), addr, len)
}

func connect(_ fd: Int32, _ addr: UnsafePointer<sockaddr>?, _ len: socklen_t) -> Int32 {
    WinSDK.connect(WindowsPlatform.handle(fd), addr, len)
}

func listen(_ fd: Int32, _ backlog: Int32) -> Int32 {
    WinSDK.listen(WindowsPlatform.handle(fd), backlog)
}

func accept(_ fd: Int32, _ addr: UnsafeMutablePointer<sockaddr>?, _ len: UnsafeMutablePointer<socklen_t>?) -> Int32 {
    WindowsPlatform.fd(WinSDK.accept(WindowsPlatform.handle(fd), addr, len))
}

func getpeername(_ fd: Int32, _ addr: UnsafeMutablePointer<sockaddr>?, _ len: UnsafeMutablePointer<socklen_t>?) -> Int32 {
    WinSDK.getpeername(WindowsPlatform.handle(fd), addr, len)
}

@discardableResult
func getsockname(_ fd: Int32, _ addr: UnsafeMutablePointer<sockaddr>?, _ len: UnsafeMutablePointer<socklen_t>?) -> Int32 {
    WinSDK.getsockname(WindowsPlatform.handle(fd), addr, len)
}

func recv(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int, _ flags: Int32) -> Int {
    guard let buffer else { return -1 }
    let n = WinSDK.recv(
        WindowsPlatform.handle(fd),
        buffer.assumingMemoryBound(to: CChar.self),
        Int32(min(count, Int(Int32.max))),
        flags
    )
    return Int(n)
}

func send(_ fd: Int32, _ buffer: UnsafeRawPointer?, _ count: Int, _ flags: Int32) -> Int {
    guard let buffer else { return -1 }
    let n = WinSDK.send(
        WindowsPlatform.handle(fd),
        buffer.assumingMemoryBound(to: CChar.self),
        Int32(min(count, Int(Int32.max))),
        flags
    )
    return Int(n)
}

/// `setsockopt` taking an Int32 descriptor. POSIX passes `timeval` for SO_RCVTIMEO / SO_SNDTIMEO,
/// while Winsock expects a DWORD of milliseconds — converted here.
@discardableResult
func setsockopt(_ fd: Int32, _ level: Int32, _ name: Int32, _ value: UnsafeRawPointer?, _ len: socklen_t) -> Int32 {
    guard let value else { return -1 }
    let handle = WindowsPlatform.handle(fd)
    if (name == SO_RCVTIMEO || name == SO_SNDTIMEO) && Int(len) == MemoryLayout<timeval>.size {
        let tv = value.assumingMemoryBound(to: timeval.self).pointee
        var millis = DWORD(max(0, Int(tv.tv_sec) * 1000 + Int(tv.tv_usec) / 1000))
        return withUnsafeBytes(of: &millis) { raw in
            WinSDK.setsockopt(handle, level, name, raw.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(raw.count))
        }
    }
    return WinSDK.setsockopt(handle, level, name, value.assumingMemoryBound(to: CChar.self), len)
}

@discardableResult
func shutdown(_ fd: Int32, _ how: Int32) -> Int32 {
    WinSDK.shutdown(WindowsPlatform.handle(fd), how)
}

/// NOTE: on Windows every `close(fd)` in Zigvee's core closes a *socket* (Winsock `closesocket`).
@discardableResult
func close(_ fd: Int32) -> Int32 {
    closesocket(WindowsPlatform.handle(fd))
}

/// Dotted-quad IPv4 parser returning network byte order (INADDR_NONE on failure).
func inet_addr(_ text: String) -> UInt32 {
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 4 else { return INADDR_NONE }
    var bytes: [UInt8] = []
    for part in parts {
        guard let value = UInt8(part) else { return INADDR_NONE }
        bytes.append(value)
    }
    // Stored in memory as a.b.c.d, i.e. little-endian load of the 4 bytes == network order value.
    return UInt32(bytes[0]) | (UInt32(bytes[1]) << 8) | (UInt32(bytes[2]) << 16) | (UInt32(bytes[3]) << 24)
}

// MARK: - Misc libc

func isatty(_ fd: Int32) -> Int32 {
    _isatty(fd)
}

func usleep(_ microseconds: UInt32) {
    Sleep(DWORD(max(1, microseconds / 1000)))
}
#endif
