#if canImport(SQLite3)
import SQLite3
#elseif canImport(CSQLite)
import CSQLite
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif
import Dispatch
import Foundation

// MARK: - 100% Native Swift Mail Server (SMTP Inbound + Submission + Outbound MX Relay + DKIM + IMAP4rev1)
// Zero Postfix, zero Dovecot, zero OpenDKIM daemon, zero Python — backed directly by zigvee.db.

// MARK: - Dynamic OpenSSL Runtime Loader (Zero Compile-Time libssl-dev Dependency)

final class DynamicOpenSSL: @unchecked Sendable {
    static let shared = DynamicOpenSSL()

    private typealias MethodFn = @convention(c) () -> OpaquePointer?
    private typealias CtxNewFn = @convention(c) (OpaquePointer?) -> OpaquePointer?
    private typealias CtxFreeFn = @convention(c) (OpaquePointer?) -> Void
    private typealias CtxUseCertFn = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> Int32
    private typealias CtxUseKeyFn = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, Int32) -> Int32
    private typealias SslNewFn = @convention(c) (OpaquePointer?) -> OpaquePointer?
    private typealias SslFreeFn = @convention(c) (OpaquePointer?) -> Void
    private typealias SslSetFdFn = @convention(c) (OpaquePointer?, Int32) -> Int32
    private typealias SslHandshakeFn = @convention(c) (OpaquePointer?) -> Int32
    private typealias SslReadFn = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?, Int32) -> Int32
    private typealias SslWriteFn = @convention(c) (OpaquePointer?, UnsafeRawPointer?, Int32) -> Int32
    private typealias SslCtrlFn = @convention(c) (OpaquePointer?, Int32, Int, UnsafeMutableRawPointer?) -> Int

    private var handle: UnsafeMutableRawPointer?
    private var tlsServerMethod: MethodFn?
    private var tlsClientMethod: MethodFn?
    private var ctxNew: CtxNewFn?
    private var ctxFree: CtxFreeFn?
    private var ctxUseCertChain: CtxUseCertFn?
    private var ctxUsePrivKey: CtxUseKeyFn?
    private var sslNew: SslNewFn?
    private var sslFree: SslFreeFn?
    private var sslSetFd: SslSetFdFn?
    private var sslAccept: SslHandshakeFn?
    private var sslConnect: SslHandshakeFn?
    private var sslRead: SslReadFn?
    private var sslWrite: SslWriteFn?
    private var sslShutdown: SslHandshakeFn?
    private var sslCtrl: SslCtrlFn?

    let isAvailable: Bool

    private init() {
        #if os(Windows)
        self.isAvailable = false
        #else
        let candidates = [
            "libssl.so.3",
            "libssl.so.1.1",
            "libssl.so",
            "/lib/x86_64-linux-gnu/libssl.so.3",
            "/lib/x86_64-linux-gnu/libssl.so.1.1",
            "/usr/lib/aarch64-linux-gnu/libssl.so.3",
            "/usr/lib/aarch64-linux-gnu/libssl.so.1.1",
            "/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib",
            "/usr/local/opt/openssl@3/lib/libssl.3.dylib",
            "libssl.3.dylib",
            "libssl.dylib"
        ]
        var opened: UnsafeMutableRawPointer? = nil
        for path in candidates {
            if let h = dlopen(path, RTLD_NOW | RTLD_LOCAL) {
                opened = h
                break
            }
        }
        guard let h = opened else {
            self.isAvailable = false
            return
        }
        self.handle = h
        func sym<T>(_ name: String, as type: T.Type) -> T? {
            guard let ptr = dlsym(h, name) else { return nil }
            return unsafeBitCast(ptr, to: type)
        }
        self.tlsServerMethod = sym("TLS_server_method", as: MethodFn.self)
        self.tlsClientMethod = sym("TLS_client_method", as: MethodFn.self)
        self.ctxNew = sym("SSL_CTX_new", as: CtxNewFn.self)
        self.ctxFree = sym("SSL_CTX_free", as: CtxFreeFn.self)
        self.ctxUseCertChain = sym("SSL_CTX_use_certificate_chain_file", as: CtxUseCertFn.self)
        self.ctxUsePrivKey = sym("SSL_CTX_use_PrivateKey_file", as: CtxUseKeyFn.self)
        self.sslNew = sym("SSL_new", as: SslNewFn.self)
        self.sslFree = sym("SSL_free", as: SslFreeFn.self)
        self.sslSetFd = sym("SSL_set_fd", as: SslSetFdFn.self)
        self.sslAccept = sym("SSL_accept", as: SslHandshakeFn.self)
        self.sslConnect = sym("SSL_connect", as: SslHandshakeFn.self)
        self.sslRead = sym("SSL_read", as: SslReadFn.self)
        self.sslWrite = sym("SSL_write", as: SslWriteFn.self)
        self.sslShutdown = sym("SSL_shutdown", as: SslHandshakeFn.self)
        self.sslCtrl = sym("SSL_ctrl", as: SslCtrlFn.self)

        self.isAvailable = (tlsServerMethod != nil && tlsClientMethod != nil && ctxNew != nil && sslNew != nil && sslRead != nil && sslWrite != nil)
        #endif
    }

    func makeServerContext(certPath: String, keyPath: String) -> OpaquePointer? {
        guard isAvailable,
              let method = tlsServerMethod?(),
              let ctx = ctxNew?(method) else { return nil }
        let okCert = certPath.withCString { ctxUseCertChain?(ctx, $0) ?? 0 }
        // SSL_FILETYPE_PEM = 1
        let okKey = keyPath.withCString { ctxUsePrivKey?(ctx, $0, 1) ?? 0 }
        guard okCert == 1 && okKey == 1 else {
            ctxFree?(ctx)
            return nil
        }
        return ctx
    }

    func makeClientContext() -> OpaquePointer? {
        guard isAvailable, let method = tlsClientMethod?() else { return nil }
        return ctxNew?(method)
    }

    func freeContext(_ ctx: OpaquePointer) {
        ctxFree?(ctx)
    }

    func acceptTLS(fd: Int32, ctx: OpaquePointer) -> OpaquePointer? {
        guard let ssl = sslNew?(ctx) else { return nil }
        guard sslSetFd?(ssl, fd) == 1, sslAccept?(ssl) == 1 else {
            sslFree?(ssl)
            return nil
        }
        return ssl
    }

    func connectTLS(fd: Int32, ctx: OpaquePointer, sniHost: String) -> OpaquePointer? {
        guard let ssl = sslNew?(ctx) else { return nil }
        // SSL_CTRL_SET_TLSEXT_HOSTNAME = 55, TLSEXT_NAMETYPE_host_name = 0
        if !sniHost.isEmpty {
            sniHost.withCString { cstr in
                _ = sslCtrl?(ssl, 55, 0, UnsafeMutableRawPointer(mutating: cstr))
            }
        }
        guard sslSetFd?(ssl, fd) == 1, sslConnect?(ssl) == 1 else {
            sslFree?(ssl)
            return nil
        }
        return ssl
    }

    func read(ssl: OpaquePointer, into buffer: UnsafeMutableRawPointer, count: Int32) -> Int32 {
        sslRead?(ssl, buffer, count) ?? -1
    }

    func write(ssl: OpaquePointer, from buffer: UnsafeRawPointer, count: Int32) -> Int32 {
        sslWrite?(ssl, buffer, count) ?? -1
    }

    func close(ssl: OpaquePointer) {
        _ = sslShutdown?(ssl)
        sslFree?(ssl)
    }
}

/// Buffered line & byte socket stream supporting seamless in-place `STARTTLS` and implicit TLS.
final class MailSocketStream {
    let fd: Int32
    private var ssl: OpaquePointer? = nil
    private var ownedClientCtx: OpaquePointer? = nil
    private var buffer = Data()
    private(set) var isTLS: Bool = false

    init(fd: Int32) {
        self.fd = fd
    }

    deinit {
        closeStream()
    }

    func closeStream() {
        if let s = ssl {
            DynamicOpenSSL.shared.close(ssl: s)
            ssl = nil
        }
        if let ctx = ownedClientCtx {
            DynamicOpenSSL.shared.freeContext(ctx)
            ownedClientCtx = nil
        }
        isTLS = false
    }

    func upgradeToServerTLS(ctx: OpaquePointer) -> Bool {
        buffer.removeAll(keepingCapacity: false)
        guard let s = DynamicOpenSSL.shared.acceptTLS(fd: fd, ctx: ctx) else { return false }
        self.ssl = s
        self.isTLS = true
        return true
    }

    func upgradeToClientTLS(sniHost: String) -> Bool {
        buffer.removeAll(keepingCapacity: false)
        guard let ctx = DynamicOpenSSL.shared.makeClientContext() else { return false }
        guard let s = DynamicOpenSSL.shared.connectTLS(fd: fd, ctx: ctx, sniHost: sniHost) else {
            DynamicOpenSSL.shared.freeContext(ctx)
            return false
        }
        self.ownedClientCtx = ctx
        self.ssl = s
        self.isTLS = true
        return true
    }

    private func recvChunk() -> Int {
        var tmp = [UInt8](repeating: 0, count: 8192)
        let n: Int
        if let s = ssl {
            let r: Int32 = tmp.withUnsafeMutableBytes { raw -> Int32 in
                guard let base = raw.baseAddress else { return -1 }
                return DynamicOpenSSL.shared.read(ssl: s, into: base, count: Int32(raw.count))
            }
            n = Int(r)
        } else {
            n = recv(fd, &tmp, tmp.count, 0)
        }
        if n > 0 {
            buffer.append(tmp, count: n)
        }
        return n
    }

    func readLine(maxLength: Int = 65_536) -> String? {
        while true {
            if let nlIdx = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: buffer.startIndex..<nlIdx)
                buffer.removeSubrange(buffer.startIndex...nlIdx)
                var str = String(decoding: lineData, as: UTF8.self)
                if str.hasSuffix("\r") { str.removeLast() }
                return str
            }
            if buffer.count >= maxLength {
                let lineData = buffer.prefix(maxLength)
                buffer.removeFirst(lineData.count)
                return String(decoding: lineData, as: UTF8.self)
            }
            let n = recvChunk()
            if n <= 0 {
                if !buffer.isEmpty {
                    let rem = String(decoding: buffer, as: UTF8.self)
                    buffer.removeAll()
                    return rem
                }
                return nil
            }
        }
    }

    func readExact(count: Int) -> Data? {
        guard count >= 0 else { return nil }
        while buffer.count < count {
            let n = recvChunk()
            if n <= 0 { return nil }
        }
        let out = buffer.prefix(count)
        buffer.removeFirst(count)
        return Data(out)
    }

    /// Waits up to `timeoutMs` milliseconds for incoming bytes on the socket (used by RFC 2177 IMAP IDLE).
    func waitForReadable(timeoutMs: Int32) -> Bool {
        if !buffer.isEmpty { return true }
        #if os(Windows)
        usleep(useconds_t(max(1, timeoutMs) * 1000))
        return true
        #else
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let rc = poll(&pfd, 1, timeoutMs)
        return rc > 0
        #endif
    }

    @discardableResult
    func write(_ text: String) -> Bool {
        writeData(Data(text.utf8))
    }

    @discardableResult
    func writeData(_ data: Data) -> Bool {
        data.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return true }
            var offset = 0
            while offset < data.count {
                let sent: Int
                if let s = ssl {
                    sent = Int(DynamicOpenSSL.shared.write(ssl: s, from: base.advanced(by: offset), count: Int32(data.count - offset)))
                } else {
                    #if canImport(Darwin)
                    sent = Darwin.send(fd, base.advanced(by: offset), data.count - offset, 0)
                    #elseif os(Windows)
                    sent = send(fd, base.advanced(by: offset), data.count - offset, 0)
                    #else
                    sent = Glibc.send(fd, base.advanced(by: offset), data.count - offset, Int32(MSG_NOSIGNAL))
                    #endif
                }
                if sent <= 0 {
                    if !isTLS && errno == EINTR { continue }
                    return false
                }
                offset += sent
            }
            return true
        }
    }
}

// MARK: - Pure-Swift RFC 5322 / MIME Parser & Builder

struct ParsedEmailAttachment: Sendable {
    let filename: String
    let contentType: String
    let data: Data
    let contentId: String

    init(filename: String, contentType: String, data: Data, contentId: String = "") {
        self.filename = filename
        self.contentType = contentType
        self.data = data
        self.contentId = contentId
    }
}

struct ParsedMIMEEmail: Sendable {
    let from: String
    let to: String
    let cc: String
    let subject: String
    let messageId: String
    let rawHeaders: String
    let bodyText: String
    let bodyHTML: String
    let attachments: [ParsedEmailAttachment]
}

enum ZigveeMIME {
    static func parse(rawData: Data, fallbackFrom: String = "", fallbackTo: String = "") -> ParsedMIMEEmail {
        let normalized = normalizeLineEndings(rawData)
        let sep = Data([13, 10, 13, 10]) // \r\n\r\n
        let headerData: Data
        let bodyData: Data
        if let r = normalized.range(of: sep) {
            headerData = normalized.subdata(in: normalized.startIndex..<r.lowerBound)
            bodyData = normalized.subdata(in: r.upperBound..<normalized.endIndex)
        } else {
            headerData = Data()
            bodyData = normalized
        }

        let headerStr = String(decoding: headerData, as: UTF8.self)
        let headers = parseHeaders(headerStr)
        let fromVal = decodeRFC2047(headerValue("from", in: headers) ?? fallbackFrom)
        let toVal = decodeRFC2047(headerValue("to", in: headers) ?? fallbackTo)
        let ccVal = decodeRFC2047(headerValue("cc", in: headers) ?? "")
        let subjVal = decodeRFC2047(headerValue("subject", in: headers) ?? "(no subject)")
        let msgId = (headerValue("message-id", in: headers) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        var textParts: [String] = []
        var htmlParts: [String] = []
        var attachments: [ParsedEmailAttachment] = []

        extractParts(
            headers: headers,
            bodyData: bodyData,
            textParts: &textParts,
            htmlParts: &htmlParts,
            attachments: &attachments,
            depth: 0
        )

        let bodyHTML = htmlParts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        var bodyText = textParts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if bodyText.isEmpty && !bodyHTML.isEmpty {
            bodyText = WebSuiteAPI.stripHTMLToText(bodyHTML)
        }

        let rawHdr = headers.map { "\($0.name): \($0.value)" }.joined(separator: "\n")
        return ParsedMIMEEmail(
            from: fromVal.isEmpty ? "(unknown)" : fromVal,
            to: toVal,
            cc: ccVal,
            subject: subjVal.isEmpty ? "(no subject)" : subjVal,
            messageId: msgId,
            rawHeaders: rawHdr,
            bodyText: bodyText,
            bodyHTML: bodyHTML,
            attachments: attachments
        )
    }

    struct HeaderPair { let name: String; let value: String }

    static func parseHeaders(_ raw: String) -> [HeaderPair] {
        var unfolded: [String] = []
        for line in raw.components(separatedBy: "\r\n") {
            if (line.hasPrefix(" ") || line.hasPrefix("\t")), !unfolded.isEmpty {
                unfolded[unfolded.count - 1] += " " + line.trimmingCharacters(in: .whitespaces)
            } else if !line.isEmpty {
                unfolded.append(line)
            }
        }
        var out: [HeaderPair] = []
        for line in unfolded {
            if let colon = line.firstIndex(of: ":") {
                let k = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
                let v = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                out.append(HeaderPair(name: k, value: v))
            }
        }
        return out
    }

    static func headerValue(_ key: String, in headers: [HeaderPair]) -> String? {
        let low = key.lowercased()
        return headers.first(where: { $0.name.lowercased() == low })?.value
    }

    private static func extractParts(
        headers: [HeaderPair],
        bodyData: Data,
        textParts: inout [String],
        htmlParts: inout [String],
        attachments: inout [ParsedEmailAttachment],
        depth: Int
    ) {
        guard depth < 12 else { return }
        let ctRaw = headerValue("content-type", in: headers) ?? "text/plain; charset=utf-8"
        let ctMain = (ctRaw.split(separator: ";").first.map(String.init) ?? "text/plain").trimmingCharacters(in: .whitespaces).lowercased()

        if ctMain.hasPrefix("multipart/"), let boundary = extractParam(ctRaw, key: "boundary"), !boundary.isEmpty {
            let delim = Data("--\(boundary)".utf8)
            let sep = Data([13, 10, 13, 10])
            var search = bodyData.startIndex
            var ranges: [Range<Data.Index>] = []
            while search < bodyData.endIndex, let r = bodyData.range(of: delim, options: [], in: search..<bodyData.endIndex) {
                ranges.append(r)
                search = r.upperBound
            }
            guard ranges.count >= 2 else { return }
            for i in 0..<(ranges.count - 1) {
                var start = ranges[i].upperBound
                var end = ranges[i + 1].lowerBound
                if start + 2 <= end, bodyData[start] == 45, bodyData[start + 1] == 45 { break }
                if start + 2 <= end, bodyData[start] == 13, bodyData[start + 1] == 10 { start += 2 }
                if end >= start + 2, bodyData[end - 2] == 13, bodyData[end - 1] == 10 { end -= 2 }
                guard start < end else { continue }
                if let hSep = bodyData.range(of: sep, options: [], in: start..<end) {
                    let pHdr = parseHeaders(String(decoding: bodyData.subdata(in: start..<hSep.lowerBound), as: UTF8.self))
                    let pBody = bodyData.subdata(in: hSep.upperBound..<end)
                    extractParts(headers: pHdr, bodyData: pBody, textParts: &textParts, htmlParts: &htmlParts, attachments: &attachments, depth: depth + 1)
                }
            }
            return
        }

        let cte = (headerValue("content-transfer-encoding", in: headers) ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        let decodedData = decodeTransferEncoding(bodyData, encoding: cte)
        let dispRaw = headerValue("content-disposition", in: headers) ?? ""
        let dispMain = (dispRaw.split(separator: ";").first.map(String.init) ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        let filenameRaw = extractParam(dispRaw, key: "filename") ?? extractParam(ctRaw, key: "name")
        let cidRaw = (headerValue("content-id", in: headers) ?? "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "<> \t\r\n"))

        let isTextBody = (ctMain == "text/html" || ctMain == "text/plain" || ctMain.isEmpty) && dispMain != "attachment" && cidRaw.isEmpty && (filenameRaw == nil || filenameRaw!.isEmpty)
        if !isTextBody && (dispMain == "attachment" || dispMain == "inline" || !cidRaw.isEmpty || (filenameRaw != nil && !filenameRaw!.isEmpty) || ctMain.hasPrefix("image/")) {
            let fallbackName = !cidRaw.isEmpty ? cidRaw : "attachment.bin"
            let fname = WebSuiteAPI.sanitizeFilename(decodeRFC2047(filenameRaw ?? fallbackName))
            let effectiveCT: String
            if ctMain.isEmpty || ctMain == "application/octet-stream" {
                effectiveCT = WebSuiteAPI.guessMimeType(for: fname)
            } else {
                effectiveCT = ctMain
            }
            attachments.append(ParsedEmailAttachment(filename: fname, contentType: effectiveCT, data: decodedData, contentId: cidRaw))
            return
        }

        let str = String(decoding: decodedData, as: UTF8.self)
        if ctMain == "text/html" {
            htmlParts.append(str)
        } else if ctMain.hasPrefix("text/") || ctMain.isEmpty {
            textParts.append(str)
        }
    }

    static func decodeTransferEncoding(_ data: Data, encoding: String) -> Data {
        switch encoding {
        case "base64":
            let cleaned = String(decoding: data, as: UTF8.self)
                .components(separatedBy: .whitespacesAndNewlines)
                .joined()
            return Data(base64Encoded: cleaned, options: [.ignoreUnknownCharacters]) ?? data
        case "quoted-printable":
            return decodeQuotedPrintable(String(decoding: data, as: UTF8.self))
        default:
            return data
        }
    }

    static func decodeQuotedPrintable(_ raw: String) -> Data {
        let unfolded = raw
            .replacingOccurrences(of: "=\r\n", with: "")
            .replacingOccurrences(of: "=\n", with: "")
        let bytes = Array(unfolded.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x3D, i + 2 < bytes.count,
               let hi = hexVal(bytes[i + 1]), let lo = hexVal(bytes[i + 2]) {
                out.append((hi << 4) | lo)
                i += 3
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return Data(out)
    }

    private static func hexVal(_ b: UInt8) -> UInt8? {
        switch b {
        case 48...57: return b - 48
        case 65...70: return b - 55
        case 97...102: return b - 87
        default: return nil
        }
    }

    static func decodeRFC2047(_ raw: String) -> String {
        guard raw.contains("=?") else { return raw }
        guard let re = try? NSRegularExpression(pattern: #"=\?([^?]+)\?([BbQq])\?([^?]+)\?="#) else { return raw }
        var out = raw
        let matches = re.matches(in: raw, range: NSRange(raw.startIndex..<raw.endIndex, in: raw)).reversed()
        for m in matches {
            guard m.numberOfRanges >= 4,
                  let fullR = Range(m.range(at: 0), in: out),
                  let encR = Range(m.range(at: 2), in: out),
                  let payR = Range(m.range(at: 3), in: out) else { continue }
            let enc = out[encR].uppercased()
            let pay = String(out[payR])
            let decoded: String
            if enc == "B", let d = Data(base64Encoded: pay) {
                decoded = String(decoding: d, as: UTF8.self)
            } else if enc == "Q" {
                let d = decodeQuotedPrintable(pay.replacingOccurrences(of: "_", with: " "))
                decoded = String(decoding: d, as: UTF8.self)
            } else {
                decoded = pay
            }
            out.replaceSubrange(fullR, with: decoded)
        }
        return out
    }

    static func extractParam(_ header: String, key: String) -> String? {
        for piece in header.split(separator: ";") {
            let t = piece.trimmingCharacters(in: .whitespaces)
            if t.lowercased().hasPrefix("\(key.lowercased())=") {
                var val = String(t.dropFirst(key.count + 1)).trimmingCharacters(in: .whitespaces)
                if val.hasPrefix("\"") && val.hasSuffix("\"") && val.count >= 2 {
                    val = String(val.dropFirst().dropLast())
                }
                return val
            }
        }
        return nil
    }

    static func normalizeLineEndings(_ data: Data) -> Data {
        var out = Data()
        out.reserveCapacity(data.count + 64)
        var prev: UInt8 = 0
        for b in data {
            if b == 0x0A && prev != 0x0D {
                out.append(0x0D)
            }
            out.append(b)
            prev = b
        }
        return out
    }

    static func rfc2822Date(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss +0000"
        return f.string(from: date)
    }

    /// Builds a complete RFC 5322 + MIME message (for outbound SMTP relay and IMAP FETCH BODY[]).
    static func buildRFC5322(
        from: String,
        to: String,
        cc: String = "",
        subject: String,
        messageId: String,
        date: String? = nil,
        bodyText: String,
        bodyHTML: String = "",
        attachments: [ParsedEmailAttachment] = []
    ) -> Data {
        let dateHdr = date ?? rfc2822Date()
        var headers: [String] = [
            "From: \(from)",
            "To: \(to)"
        ]
        if !cc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            headers.append("Cc: \(cc)")
        }
        headers.append("Subject: \(subject)")
        headers.append("Date: \(dateHdr)")
        headers.append("Message-ID: \(messageId)")
        headers.append("MIME-Version: 1.0")

        let cleanText = bodyText.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
        let cleanHTML = bodyHTML.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")

        if attachments.isEmpty && cleanHTML.isEmpty {
            headers.append("Content-Type: text/plain; charset=utf-8")
            headers.append("Content-Transfer-Encoding: 8bit")
            return Data((headers.joined(separator: "\r\n") + "\r\n\r\n" + cleanText + "\r\n").utf8)
        }

        if attachments.isEmpty {
            let bAlt = "zigvee-alt-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))"
            headers.append("Content-Type: multipart/alternative; boundary=\"\(bAlt)\"")
            let body = [
                "--\(bAlt)",
                "Content-Type: text/plain; charset=utf-8",
                "Content-Transfer-Encoding: 8bit",
                "",
                cleanText,
                "--\(bAlt)",
                "Content-Type: text/html; charset=utf-8",
                "Content-Transfer-Encoding: 8bit",
                "",
                cleanHTML,
                "--\(bAlt)--",
                ""
            ].joined(separator: "\r\n")
            return Data((headers.joined(separator: "\r\n") + "\r\n\r\n" + body).utf8)
        }

        let inlineAtts = attachments.filter { !$0.contentId.isEmpty }
        let regularAtts = attachments.filter { $0.contentId.isEmpty }

        if !cleanHTML.isEmpty && !inlineAtts.isEmpty && regularAtts.isEmpty {
            let bRel = "zigvee-rel-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))"
            let bAlt = "zigvee-alt-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))"
            headers.append("Content-Type: multipart/related; boundary=\"\(bRel)\"")
            var relParts: [String] = [[
                "--\(bRel)",
                "Content-Type: multipart/alternative; boundary=\"\(bAlt)\"",
                "",
                "--\(bAlt)",
                "Content-Type: text/plain; charset=utf-8",
                "Content-Transfer-Encoding: 8bit",
                "",
                cleanText,
                "--\(bAlt)",
                "Content-Type: text/html; charset=utf-8",
                "Content-Transfer-Encoding: 8bit",
                "",
                cleanHTML,
                "--\(bAlt)--"
            ].joined(separator: "\r\n")]
            for att in inlineAtts {
                let safeName = att.filename.replacingOccurrences(of: "\"", with: "")
                let b64 = att.data.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
                relParts.append([
                    "--\(bRel)",
                    "Content-Type: \(att.contentType); name=\"\(safeName)\"",
                    "Content-ID: <\(att.contentId)>",
                    "Content-Disposition: inline; filename=\"\(safeName)\"",
                    "Content-Transfer-Encoding: base64",
                    "",
                    b64
                ].joined(separator: "\r\n"))
            }
            relParts.append("--\(bRel)--\r\n")
            return Data((headers.joined(separator: "\r\n") + "\r\n\r\n" + relParts.joined(separator: "\r\n")).utf8)
        }

        let bMix = "zigvee-mix-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))"
        headers.append("Content-Type: multipart/mixed; boundary=\"\(bMix)\"")
        var parts: [String] = []
        if cleanHTML.isEmpty {
            parts.append([
                "--\(bMix)",
                "Content-Type: text/plain; charset=utf-8",
                "Content-Transfer-Encoding: 8bit",
                "",
                cleanText
            ].joined(separator: "\r\n"))
        } else {
            let bAlt = "zigvee-alt-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))"
            parts.append([
                "--\(bMix)",
                "Content-Type: multipart/alternative; boundary=\"\(bAlt)\"",
                "",
                "--\(bAlt)",
                "Content-Type: text/plain; charset=utf-8",
                "Content-Transfer-Encoding: 8bit",
                "",
                cleanText,
                "--\(bAlt)",
                "Content-Type: text/html; charset=utf-8",
                "Content-Transfer-Encoding: 8bit",
                "",
                cleanHTML,
                "--\(bAlt)--"
            ].joined(separator: "\r\n"))
        }

        for att in attachments {
            let safeName = att.filename.replacingOccurrences(of: "\"", with: "")
            let b64 = att.data.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
            var attLines = [
                "--\(bMix)",
                "Content-Type: \(att.contentType); name=\"\(safeName)\""
            ]
            if !att.contentId.isEmpty {
                attLines.append("Content-ID: <\(att.contentId)>")
                attLines.append("Content-Disposition: inline; filename=\"\(safeName)\"")
            } else {
                attLines.append("Content-Disposition: attachment; filename=\"\(safeName)\"")
            }
            attLines.append("Content-Transfer-Encoding: base64")
            attLines.append("")
            attLines.append(b64)
            parts.append(attLines.joined(separator: "\r\n"))
        }
        parts.append("--\(bMix)--\r\n")
        return Data((headers.joined(separator: "\r\n") + "\r\n\r\n" + parts.joined(separator: "\r\n")).utf8)
    }
}

// MARK: - Native Swift DKIM RSA-SHA256 Signer (Zero OpenDKIM Daemon Required)

enum ZigveeDKIM {
    /// Prepends a valid RFC 6376 `DKIM-Signature` header (relaxed/relaxed, rsa-sha256) if `privateKeyPath` exists.
    static func signMessage(_ rawMessage: Data, domain: String, selector: String, privateKeyPath: String) -> Data {
        guard !privateKeyPath.isEmpty, FileManager.default.fileExists(atPath: privateKeyPath) else {
            return rawMessage
        }
        let normalized = ZigveeMIME.normalizeLineEndings(rawMessage)
        let sep = Data([13, 10, 13, 10])
        guard let r = normalized.range(of: sep) else { return rawMessage }
        let headerStr = String(decoding: normalized.subdata(in: normalized.startIndex..<r.lowerBound), as: UTF8.self)
        let bodyStr = String(decoding: normalized.subdata(in: r.upperBound..<normalized.endIndex), as: UTF8.self)

        // Relaxed body canonicalization
        let canonBody = canonicalizeBodyRelaxed(bodyStr)
        let bhBytes = ZigveeCrypto.sha256(Array(canonBody.utf8))
        let bhB64 = Data(bhBytes).base64EncodedString()

        let headers = ZigveeMIME.parseHeaders(headerStr)
        let signOrder = ["from", "to", "cc", "subject", "date", "message-id", "mime-version", "content-type"]
        var signedNames: [String] = []
        var canonHeaderLines: [String] = []
        for target in signOrder {
            if let pair = headers.first(where: { $0.name.lowercased() == target }) {
                signedNames.append(target)
                let val = pair.value.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
                canonHeaderLines.append("\(target):\(val)")
            }
        }
        guard !signedNames.isEmpty else { return rawMessage }

        let ts = Int(Date().timeIntervalSince1970)
        let dkimHeaderNoSig = "v=1; a=rsa-sha256; c=relaxed/relaxed; d=\(domain); s=\(selector); t=\(ts); h=\(signedNames.joined(separator: ":")); bh=\(bhB64); b="
        let signingInput = canonHeaderLines.joined(separator: "\r\n") + "\r\n" + "dkim-signature:\(dkimHeaderNoSig)"

        guard let sigB64 = rsaSHA256Sign(data: Data(signingInput.utf8), privateKeyPath: privateKeyPath) else {
            return rawMessage
        }
        let fullHeader = "DKIM-Signature: \(dkimHeaderNoSig)\(sigB64)\r\n"
        var signed = Data(fullHeader.utf8)
        signed.append(normalized)
        return signed
    }

    static func canonicalizeBodyRelaxed(_ body: String) -> String {
        var lines = body.components(separatedBy: "\r\n").map { line -> String in
            var s = line
            while s.hasSuffix(" ") || s.hasSuffix("\t") { s.removeLast() }
            var out = ""
            var inWS = false
            for ch in s {
                if ch == " " || ch == "\t" {
                    if !inWS { out.append(" "); inWS = true }
                } else {
                    out.append(ch); inWS = false
                }
            }
            return out
        }
        while let last = lines.last, last.isEmpty { lines.removeLast() }
        if lines.isEmpty { return "\r\n" }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    private static func rsaSHA256Sign(data: Data, privateKeyPath: String) -> String? {
        #if os(Windows)
        return nil
        #else
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["openssl", "dgst", "-sha256", "-sign", privateKeyPath]
        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            inPipe.fileHandleForWriting.write(data)
            try? inPipe.fileHandleForWriting.close()
            let sig = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0, !sig.isEmpty else { return nil }
            return sig.base64EncodedString()
        } catch {
            return nil
        }
        #endif
    }
}

// MARK: - 100% Swift Outbound SMTP Client (Direct MX Relay + STARTTLS + DKIM)

enum ZigveeSMTPClient {
    struct DeliveryResult: Sendable {
        let recipient: String
        let delivered: Bool
        let detail: String
    }

    static func resolveMXHosts(for domain: String) -> [String] {
        #if os(Windows)
        return [domain]
        #else
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["dig", "+short", "MX", domain]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        var records: [(pref: Int, host: String)] = []
        if (try? proc.run()) != nil {
            let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            proc.waitUntilExit()
            for line in out.components(separatedBy: .newlines) {
                let parts = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                if parts.count >= 2, let pref = Int(parts[0]) {
                    var host = parts[1]
                    while host.hasSuffix(".") { host.removeLast() }
                    if !host.isEmpty { records.append((pref, host)) }
                }
            }
        }
        if !records.isEmpty {
            return records.sorted { $0.pref < $1.pref }.map(\.host)
        }
        return [domain]
        #endif
    }

    static func deliverExternal(
        from: String,
        recipients: [String],
        rawMessage: Data,
        mailDomain: String,
        dkimKeyPath: String? = nil,
        dkimSelector: String = "mail",
        relayHost: String? = nil,
        relayPort: UInt16 = 25
    ) -> [DeliveryResult] {
        let env = ProcessInfo.processInfo.environment
        let keyPath = dkimKeyPath ?? env["ZIGVEE_DKIM_KEY"] ?? ""
        let sel = env["ZIGVEE_DKIM_SELECTOR"] ?? dkimSelector
        let signed = ZigveeDKIM.signMessage(rawMessage, domain: mailDomain, selector: sel, privateKeyPath: keyPath)

        // Group recipients by domain
        var byDomain: [String: [String]] = [:]
        for r in recipients {
            guard let at = r.lastIndex(of: "@") else { continue }
            let dom = String(r[r.index(after: at)...]).lowercased()
            byDomain[dom, default: []].append(r)
        }

        var results: [DeliveryResult] = []
        for (domain, domRecips) in byDomain {
            let hosts: [(String, UInt16)]
            if let relay = relayHost, !relay.isEmpty {
                hosts = [(relay, relayPort)]
            } else {
                hosts = resolveMXHosts(for: domain).map { ($0, 25) }
            }

            var lastErr = "No MX hosts reachable for \(domain)"
            var ok = false
            for (host, port) in hosts {
                switch sendToHost(host: host, port: port, ehloDomain: mailDomain, from: from, recipients: domRecips, message: signed) {
                case .success(let info):
                    for r in domRecips { results.append(DeliveryResult(recipient: r, delivered: true, detail: info)) }
                    ok = true
                case .failure(let err):
                    lastErr = "\(host):\(port) — \(err.localizedDescription)"
                }
                if ok { break }
            }
            if !ok {
                for r in domRecips { results.append(DeliveryResult(recipient: r, delivered: false, detail: lastErr)) }
            }
        }
        return results
    }

    static func sendToHost(
        host: String,
        port: UInt16,
        ehloDomain: String,
        from: String,
        recipients: [String],
        message: Data
    ) -> Result<String, Error> {
        guard let fd = connectTCP(host: host, port: port, timeoutSec: 15) else {
            return .failure(NSError(domain: "ZigveeSMTPClient", code: 1, userInfo: [NSLocalizedDescriptionKey: "TCP connect failed"]))
        }
        defer { close(fd) }
        let stream = MailSocketStream(fd: fd)

        func readReply() -> (code: Int, lines: [String])? {
            var lines: [String] = []
            while let line = stream.readLine() {
                lines.append(line)
                if line.count >= 4 {
                    let sepChar = line[line.index(line.startIndex, offsetBy: 3)]
                    if sepChar == " " {
                        return (Int(line.prefix(3)) ?? 0, lines)
                    }
                } else {
                    return (Int(line.prefix(3)) ?? 0, lines)
                }
            }
            return nil
        }

        func cmd(_ line: String) -> (code: Int, lines: [String])? {
            guard stream.write("\(line)\r\n") else { return nil }
            return readReply()
        }

        guard let greet = readReply(), greet.code == 220 else {
            return .failure(NSError(domain: "ZigveeSMTPClient", code: 2, userInfo: [NSLocalizedDescriptionKey: "Bad SMTP greeting"]))
        }
        guard var ehlo = cmd("EHLO \(ehloDomain)"), ehlo.code == 250 else {
            return .failure(NSError(domain: "ZigveeSMTPClient", code: 3, userInfo: [NSLocalizedDescriptionKey: "EHLO rejected"]))
        }

        // Opportunistic STARTTLS upgrade (required by major providers like Gmail/Outlook)
        let supportsStartTLS = ehlo.lines.contains { $0.uppercased().contains("STARTTLS") }
        if supportsStartTLS && DynamicOpenSSL.shared.isAvailable {
            if let st = cmd("STARTTLS"), st.code == 220, stream.upgradeToClientTLS(sniHost: host) {
                if let ehlo2 = cmd("EHLO \(ehloDomain)"), ehlo2.code == 250 {
                    ehlo = ehlo2
                }
            }
        }

        let mf = cmd("MAIL FROM:<\(from)>")
        guard let mf, mf.code == 250 else {
            let msg = mf?.lines.joined(separator: " ") ?? "MAIL FROM rejected"
            return .failure(NSError(domain: "ZigveeSMTPClient", code: 4, userInfo: [NSLocalizedDescriptionKey: msg]))
        }
        for rcpt in recipients {
            let rt = cmd("RCPT TO:<\(rcpt)>")
            guard let rt, (250...251).contains(rt.code) else {
                let msg = rt?.lines.joined(separator: " ") ?? "RCPT TO <\(rcpt)> rejected"
                return .failure(NSError(domain: "ZigveeSMTPClient", code: 5, userInfo: [NSLocalizedDescriptionKey: msg]))
            }
        }
        let dt = cmd("DATA")
        guard let dt, dt.code == 354 else {
            let msg = dt?.lines.joined(separator: " ") ?? "DATA rejected"
            return .failure(NSError(domain: "ZigveeSMTPClient", code: 6, userInfo: [NSLocalizedDescriptionKey: msg]))
        }

        // RFC 5321 dot-stuffing
        let norm = ZigveeMIME.normalizeLineEndings(message)
        let str = String(decoding: norm, as: UTF8.self)
        let stuffed = str.components(separatedBy: "\r\n").map { $0.hasPrefix(".") ? ".\($0)" : $0 }.joined(separator: "\r\n")
        let payload = stuffed.hasSuffix("\r\n") ? "\(stuffed).\r\n" : "\(stuffed)\r\n.\r\n"
        guard stream.write(payload) else {
            return .failure(NSError(domain: "ZigveeSMTPClient", code: 7, userInfo: [NSLocalizedDescriptionKey: "Failed writing DATA payload"]))
        }
        let done = readReply()
        guard let done, done.code == 250 else {
            let msg = done?.lines.joined(separator: " ") ?? "Message body rejected"
            return .failure(NSError(domain: "ZigveeSMTPClient", code: 7, userInfo: [NSLocalizedDescriptionKey: msg]))
        }
        _ = cmd("QUIT")
        return .success("Delivered via \(host):\(port) (TLS=\(stream.isTLS)): \(done.lines.last ?? "250 Ok")")
    }

    private static func connectTCP(host: String, port: UInt16, timeoutSec: Int) -> Int32? {
        #if os(Windows)
        return nil
        #else
        var hints = addrinfo()
        #if canImport(Darwin)
        hints.ai_socktype = SOCK_STREAM
        #else
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        #endif
        hints.ai_family = AF_INET // prefer IPv4 for reliable PTR matching
        var res: UnsafeMutablePointer<addrinfo>? = nil
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let first = res else { return nil }
        defer { freeaddrinfo(res) }

        var cur: UnsafeMutablePointer<addrinfo>? = first
        while let info = cur {
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                var tv = timeval(tv_sec: timeoutSec, tv_usec: 0)
                _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                if connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 {
                    return fd
                }
                close(fd)
            }
            cur = info.pointee.ai_next
        }
        return nil
        #endif
    }
}

// MARK: - Mail Server Configuration & Main Server (SMTP 25 + Submission 587 + IMAPS 993 + IMAP 143)

struct BuiltInMailServerConfig: Equatable {
    var host: String = "0.0.0.0"
    var mailDomain: String = "zigvee.com"
    var databaseURL: URL = ZigveeDatabase.defaultDatabaseURL
    /// Inbound MX SMTP port (0 = disabled). Default 25.
    var smtpPort: UInt16 = 25
    /// Authenticated SMTP Submission port (0 = disabled). Default 587.
    var submissionPort: UInt16 = 587
    /// Implicit TLS IMAP4rev1 port (0 = disabled). Default 993.
    var imapsPort: UInt16 = 993
    /// Optional plaintext/STARTTLS IMAP port (0 = disabled). Default 0 (set 143 if desired).
    var imapPort: UInt16 = 0
    var tlsCertPath: String? = nil
    var tlsKeyPath: String? = nil
    var dkimKeyPath: String? = nil
    var dkimSelector: String = "mail"
    var maxMessageBytes: Int = 26 * 1024 * 1024
    /// Optional relay override for testing or smart-host setups.
    var outboundRelayHost: String? = nil
    var outboundRelayPort: UInt16 = 25
}

final class BuiltInMailServer: @unchecked Sendable {
    let config: BuiltInMailServerConfig
    let databaseURL: URL
    let attachmentsDir: URL

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private let stateLock = NSLock()
    private let dbLock = NSLock()
    private var db: OpaquePointer?
    private var tlsCtx: OpaquePointer?

    private var smtpFD: Int32 = -1
    private var submissionFD: Int32 = -1
    private var imapsFD: Int32 = -1
    private var imapFD: Int32 = -1

    private var running = false
    private(set) var boundSMTPPort: UInt16 = 0
    private(set) var boundSubmissionPort: UInt16 = 0
    private(set) var boundIMAPSPort: UInt16 = 0
    private(set) var boundIMAPPort: UInt16 = 0

    private let acceptQueue = DispatchQueue(label: "com.zigvee.mail.accept", qos: .userInitiated, attributes: .concurrent)
    private let clientQueue = DispatchQueue(label: "com.zigvee.mail.client", qos: .userInitiated, attributes: .concurrent)

    var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    var tlsEnabled: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return tlsCtx != nil
    }

    init(config: BuiltInMailServerConfig) {
        self.config = config
        self.databaseURL = config.databaseURL
        let env = ProcessInfo.processInfo.environment
        if let raw = env["ZIGVEE_ATTACHMENTS_DIR"], !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.attachmentsDir = URL(fileURLWithPath: raw)
        } else {
            self.attachmentsDir = config.databaseURL.deletingLastPathComponent().appendingPathComponent("attachments", isDirectory: true)
        }
    }

    deinit {
        stop()
    }

    func start() throws {
        stateLock.lock()
        if running {
            stateLock.unlock()
            return
        }

        // Ensure WebSuite schema exists on databaseURL
        let suite = try WebSuiteAPI(databaseURL: databaseURL)
        suite.close()

        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            if let handle { sqlite3_close(handle) }
            stateLock.unlock()
            throw NSError(domain: "BuiltInMailServer", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "Failed to open SQLite DB at \(databaseURL.path)"])
        }
        sqlite3_exec(opened, "PRAGMA journal_mode=WAL; PRAGMA busy_timeout=5000; PRAGMA foreign_keys=ON;", nil, nil, nil)
        self.db = opened

        // Initialize TLS context if cert + key exist
        let env = ProcessInfo.processInfo.environment
        let certPath = config.tlsCertPath ?? env["ZIGVEE_MAIL_TLS_CERT"] ?? "/etc/letsencrypt/live/\(config.mailDomain)/fullchain.pem"
        let keyPath = config.tlsKeyPath ?? env["ZIGVEE_MAIL_TLS_KEY"] ?? "/etc/letsencrypt/live/\(config.mailDomain)/privkey.pem"
        if FileManager.default.fileExists(atPath: certPath), FileManager.default.fileExists(atPath: keyPath) {
            self.tlsCtx = DynamicOpenSSL.shared.makeServerContext(certPath: certPath, keyPath: keyPath)
        }

        #if !os(Windows)
        signal(SIGPIPE, SIG_IGN)
        #endif

        do {
            if config.smtpPort > 0 {
                let (fd, bound) = try openListener(port: config.smtpPort)
                self.smtpFD = fd; self.boundSMTPPort = bound
            }
            if config.submissionPort > 0 {
                let (fd, bound) = try openListener(port: config.submissionPort)
                self.submissionFD = fd; self.boundSubmissionPort = bound
            }
            if config.imapsPort > 0 && self.tlsCtx != nil {
                let (fd, bound) = try openListener(port: config.imapsPort)
                self.imapsFD = fd; self.boundIMAPSPort = bound
            }
            if config.imapPort > 0 {
                let (fd, bound) = try openListener(port: config.imapPort)
                self.imapFD = fd; self.boundIMAPPort = bound
            }
        } catch {
            stateLock.unlock()
            stop()
            throw error
        }

        self.running = true
        let sFD = smtpFD, subFD = submissionFD, isFD = imapsFD, iFD = imapFD
        stateLock.unlock()

        if sFD >= 0 { acceptQueue.async { [weak self] in self?.acceptLoop(serverFD: sFD, mode: .smtpInbound) } }
        if subFD >= 0 { acceptQueue.async { [weak self] in self?.acceptLoop(serverFD: subFD, mode: .smtpSubmission) } }
        if isFD >= 0 { acceptQueue.async { [weak self] in self?.acceptLoop(serverFD: isFD, mode: .imaps) } }
        if iFD >= 0 { acceptQueue.async { [weak self] in self?.acceptLoop(serverFD: iFD, mode: .imapPlain) } }
    }

    func stop() {
        stateLock.lock()
        let fds = [smtpFD, submissionFD, imapsFD, imapFD]
        smtpFD = -1; submissionFD = -1; imapsFD = -1; imapFD = -1
        boundSMTPPort = 0; boundSubmissionPort = 0; boundIMAPSPort = 0; boundIMAPPort = 0
        running = false
        let ctx = tlsCtx; tlsCtx = nil
        stateLock.unlock()

        for fd in fds where fd >= 0 {
            shutdown(fd, Int32(SHUT_RDWR))
            close(fd)
        }
        if let ctx { DynamicOpenSSL.shared.freeContext(ctx) }

        dbLock.lock()
        if let handle = db { sqlite3_close(handle); db = nil }
        dbLock.unlock()
    }

    private enum ListenerMode {
        case smtpInbound
        case smtpSubmission
        case imaps
        case imapPlain
    }

    private func openListener(port: UInt16) throws -> (Int32, UInt16) {
        #if os(Windows)
        let fd = zvTCPSocket()
        #else
        #if canImport(Darwin)
        let sockType = SOCK_STREAM
        #else
        let sockType = Int32(SOCK_STREAM.rawValue)
        #endif
        let fd = socket(AF_INET, sockType, 0)
        #endif
        guard fd >= 0 else {
            throw NSError(domain: "BuiltInMailServer", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "socket() failed on port \(port)"])
        }
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        let h = config.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if h.isEmpty || h == "0.0.0.0" || h == "*" {
            addr.sin_addr = in_addr(s_addr: INADDR_ANY)
        } else {
            addr.sin_addr = in_addr(s_addr: inet_addr(h))
        }

        let brc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if canImport(Darwin)
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #elseif canImport(Glibc)
                Glibc.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #elseif os(Windows)
                zvBind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #endif
            }
        }
        guard brc == 0 else {
            let err = errno; close(fd)
            throw NSError(domain: "BuiltInMailServer", code: Int(err), userInfo: [NSLocalizedDescriptionKey: "Failed to bind \(h):\(port) (errno \(err))"])
        }
        guard listen(fd, 64) == 0 else {
            let err = errno; close(fd)
            throw NSError(domain: "BuiltInMailServer", code: Int(err), userInfo: [NSLocalizedDescriptionKey: "Failed to listen on port \(port) (errno \(err))"])
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        return (fd, UInt16(bigEndian: bound.sin_port))
    }

    private func acceptLoop(serverFD: Int32, mode: ListenerMode) {
        while isRunning {
            var clientAddr = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(serverFD, $0, &len) }
            }
            if cfd < 0 {
                if !isRunning { break }
                if errno == EINTR { continue }
                usleep(10_000)
                continue
            }
            clientQueue.async { [weak self] in
                self?.handleConnection(fd: cfd, mode: mode)
            }
        }
    }

    private func handleConnection(fd: Int32, mode: ListenerMode) {
        defer { close(fd) }
        var tv = timeval(tv_sec: 120, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let stream = MailSocketStream(fd: fd)
        defer { stream.closeStream() }

        switch mode {
        case .smtpInbound:
            handleSMTPSession(stream: stream, isSubmission: false)
        case .smtpSubmission:
            handleSMTPSession(stream: stream, isSubmission: true)
        case .imaps:
            guard let ctx = currentTLSContext(), stream.upgradeToServerTLS(ctx: ctx) else { return }
            handleIMAPSession(stream: stream)
        case .imapPlain:
            handleIMAPSession(stream: stream)
        }
    }

    private func currentTLSContext() -> OpaquePointer? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return tlsCtx
    }

    // MARK: - RFC 5321 SMTP & Submission Session Handler

    private func handleSMTPSession(stream: MailSocketStream, isSubmission: Bool) {
        let domain = config.mailDomain
        stream.write("220 \(domain) ESMTP Zigvee Mail v\(AppMetadata.version)\r\n")

        var authedUser: (id: Int64, username: String)? = nil
        var mailFrom: String? = nil
        var rcptTo: [String] = []
        var sawHelo = false

        while isRunning, let rawLine = stream.readLine() {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
            if line.isEmpty { continue }
            let upper = line.uppercased()

            if upper.hasPrefix("EHLO") || upper.hasPrefix("HELO") {
                sawHelo = true
                mailFrom = nil; rcptTo = []
                if upper.hasPrefix("EHLO") {
                    var caps = [
                        "250-\(domain) Hello",
                        "250-SIZE \(config.maxMessageBytes)",
                        "250-8BITMIME",
                        "250-SMTPUTF8"
                    ]
                    if !stream.isTLS && currentTLSContext() != nil {
                        caps.append("250-STARTTLS")
                    }
                    if isSubmission || stream.isTLS {
                        caps.append("250 AUTH PLAIN LOGIN")
                    } else {
                        caps.append("250 PIPELINING")
                    }
                    stream.write(caps.joined(separator: "\r\n") + "\r\n")
                } else {
                    stream.write("250 \(domain) Hello\r\n")
                }
            } else if upper == "STARTTLS" {
                guard let ctx = currentTLSContext(), !stream.isTLS else {
                    stream.write("454 TLS not available\r\n"); continue
                }
                stream.write("220 Ready to start TLS\r\n")
                guard stream.upgradeToServerTLS(ctx: ctx) else { return }
                sawHelo = false; authedUser = nil; mailFrom = nil; rcptTo = []
            } else if upper.hasPrefix("AUTH ") {
                let rest = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                let parts = rest.split(separator: " ", maxSplits: 1).map(String.init)
                let mech = parts.first?.uppercased() ?? ""
                if mech == "PLAIN" {
                    let b64: String
                    if parts.count >= 2 {
                        b64 = parts[1]
                    } else {
                        stream.write("334 \r\n")
                        guard let next = stream.readLine() else { return }
                        b64 = next.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    if let decoded = Data(base64Encoded: b64) {
                        let fields = decoded.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
                        let user = fields.count >= 3 ? fields[1] : (fields.first ?? "")
                        let pass = fields.count >= 3 ? fields[2] : (fields.count >= 2 ? fields[1] : "")
                        if let u = authenticateUser(rawUsername: user, password: pass) {
                            authedUser = u
                            stream.write("235 2.7.0 Authentication successful\r\n")
                        } else {
                            stream.write("535 5.7.8 Authentication credentials invalid\r\n")
                        }
                    } else {
                        stream.write("501 Invalid base64\r\n")
                    }
                } else if mech == "LOGIN" {
                    stream.write("334 VXNlcm5hbWU6\r\n")
                    guard let uLine = stream.readLine(),
                          let uData = Data(base64Encoded: uLine.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                        stream.write("501 Invalid username\r\n"); continue
                    }
                    stream.write("334 UGFzc3dvcmQ6\r\n")
                    guard let pLine = stream.readLine(),
                          let pData = Data(base64Encoded: pLine.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                        stream.write("501 Invalid password\r\n"); continue
                    }
                    let user = String(decoding: uData, as: UTF8.self)
                    let pass = String(decoding: pData, as: UTF8.self)
                    if let u = authenticateUser(rawUsername: user, password: pass) {
                        authedUser = u
                        stream.write("235 2.7.0 Authentication successful\r\n")
                    } else {
                        stream.write("535 5.7.8 Authentication credentials invalid\r\n")
                    }
                } else {
                    stream.write("504 Unrecognized authentication type\r\n")
                }
            } else if upper.hasPrefix("MAIL FROM:") {
                guard sawHelo else { stream.write("503 Send EHLO/HELO first\r\n"); continue }
                if isSubmission && authedUser == nil {
                    stream.write("530 5.7.0 Authentication required\r\n"); continue
                }
                let addr = extractSMTPAddress(String(line.dropFirst(10)))
                mailFrom = addr
                rcptTo = []
                stream.write("250 2.1.0 Ok\r\n")
            } else if upper.hasPrefix("RCPT TO:") {
                guard mailFrom != nil else { stream.write("503 Need MAIL command\r\n"); continue }
                let addr = extractSMTPAddress(String(line.dropFirst(8)))
                guard addr.contains("@") else { stream.write("501 Invalid recipient address\r\n"); continue }
                let isLocal = isLocalAddress(addr)
                if isLocal {
                    guard findApprovedUser(forEmail: addr) != nil else {
                        stream.write("550 5.1.1 User unknown in local recipient table\r\n"); continue
                    }
                    rcptTo.append(addr)
                    stream.write("250 2.1.5 Ok\r\n")
                } else {
                    // Never allow unauthenticated open relay!
                    guard authedUser != nil else {
                        stream.write("554 5.7.1 Relay access denied\r\n"); continue
                    }
                    rcptTo.append(addr)
                    stream.write("250 2.1.5 Ok\r\n")
                }
            } else if upper == "DATA" {
                guard let sender = mailFrom, !rcptTo.isEmpty else {
                    stream.write("503 Need MAIL and RCPT first\r\n"); continue
                }
                stream.write("354 End data with <CR><LF>.<CR><LF>\r\n")
                var msgLines: [String] = []
                var totalBytes = 0
                var tooLarge = false
                while let dLine = stream.readLine() {
                    if dLine == "." { break }
                    let unstuffed = dLine.hasPrefix("..") ? String(dLine.dropFirst()) : dLine
                    totalBytes += unstuffed.utf8.count + 2
                    if totalBytes <= config.maxMessageBytes {
                        msgLines.append(unstuffed)
                    } else {
                        tooLarge = true
                    }
                }
                if tooLarge {
                    stream.write("552 5.3.4 Message size exceeds fixed limit\r\n")
                    mailFrom = nil; rcptTo = []
                    continue
                }
                let rawData = Data((msgLines.joined(separator: "\r\n") + "\r\n").utf8)
                let ok = processReceivedSMTPMessage(
                    envelopeSender: sender,
                    recipients: rcptTo,
                    rawData: rawData,
                    authedUser: authedUser
                )
                if ok {
                    stream.write("250 2.0.0 Ok: queued/delivered\r\n")
                } else {
                    stream.write("451 4.3.0 Temporary local delivery error\r\n")
                }
                mailFrom = nil; rcptTo = []
            } else if upper == "RSET" {
                mailFrom = nil; rcptTo = []
                stream.write("250 2.0.0 Ok\r\n")
            } else if upper == "NOOP" {
                stream.write("250 2.0.0 Ok\r\n")
            } else if upper == "VRFY" || upper.hasPrefix("VRFY ") {
                stream.write("252 2.5.2 Cannot VRFY user\r\n")
            } else if upper == "QUIT" {
                stream.write("221 2.0.0 Bye\r\n")
                return
            } else {
                stream.write("502 5.5.2 Command not recognized\r\n")
            }
        }
    }

    private func processReceivedSMTPMessage(
        envelopeSender: String,
        recipients: [String],
        rawData: Data,
        authedUser: (id: Int64, username: String)?
    ) -> Bool {
        let parsed = ZigveeMIME.parse(rawData: rawData, fallbackFrom: envelopeSender, fallbackTo: recipients.joined(separator: ", "))
        var localRecipients: [String] = []
        var externalRecipients: [String] = []
        for r in recipients {
            if isLocalAddress(r) { localRecipients.append(r) }
            else { externalRecipients.append(r) }
        }

        // 1. Local SQLite delivery into recipients' inboxes (preserving verbatim RFC 5322 for IMAP inline images & multipart/related!)
        let verbatimRaw = String(decoding: ZigveeMIME.normalizeLineEndings(rawData), as: UTF8.self)
        var deliveredUsers: Set<Int64> = []
        for rcpt in localRecipients {
            guard let uid = findApprovedUser(forEmail: rcpt), !deliveredUsers.contains(uid) else { continue }
            deliveredUsers.insert(uid)
            _ = storeEmailInSQLite(
                userId: uid,
                folder: "inbox",
                parsed: parsed,
                isRead: false,
                rawRFC822: verbatimRaw
            )
        }

        // 2. If submitted by an authenticated user, store Sent copy, log deliveries & relay external recipients
        if let auth = authedUser {
            let sentId = storeEmailInSQLite(userId: auth.id, folder: "sent", parsed: parsed, isRead: true, rawRFC822: verbatimRaw)
            let fromAddr = "\(auth.username)@\(config.mailDomain)"
            if !localRecipients.isEmpty, let suite = try? WebSuiteAPI(databaseURL: databaseURL) {
                defer { suite.close() }
                for rcpt in localRecipients {
                    suite.recordEmailDelivery(
                        emailId: sentId,
                        userId: auth.id,
                        sender: fromAddr,
                        recipient: rcpt,
                        subject: parsed.subject,
                        status: "local",
                        detail: "Delivered locally via SMTP submission"
                    )
                }
            }
            if !externalRecipients.isEmpty {
                let results = ZigveeSMTPClient.deliverExternal(
                    from: fromAddr,
                    recipients: externalRecipients,
                    rawMessage: rawData,
                    mailDomain: config.mailDomain,
                    dkimKeyPath: config.dkimKeyPath,
                    dkimSelector: config.dkimSelector,
                    relayHost: config.outboundRelayHost,
                    relayPort: config.outboundRelayPort
                )
                if let suite = try? WebSuiteAPI(databaseURL: databaseURL) {
                    defer { suite.close() }
                    suite.processExternalDeliveryResults(
                        emailId: sentId,
                        userId: auth.id,
                        sender: fromAddr,
                        subject: parsed.subject,
                        messageId: parsed.messageId,
                        results: results
                    )
                }
                return results.contains(where: { $0.delivered }) || !localRecipients.isEmpty
            }
        }
        return !deliveredUsers.isEmpty || authedUser != nil
    }

    // MARK: - RFC 3501 IMAP4rev1 Session Handler (Backed Directly by zigvee.db — Zero Dovecot!)

    private struct IMAPEmailRow {
        let id: Int64
        let folder: String
        let sender: String
        let recipient: String
        let cc: String
        let subject: String
        let bodyText: String
        let bodyHTML: String
        let rawHeaders: String
        let rawRFC822: String
        let messageId: String
        let isRead: Bool
        let isStarred: Bool
        let createdAt: String
    }

    private func imapCapabilityString(stream: MailSocketStream) -> String {
        "IMAP4rev1 LITERAL+ UIDPLUS MOVE IDLE SPECIAL-USE ID NAMESPACE AUTH=PLAIN" + ((!stream.isTLS && currentTLSContext() != nil) ? " STARTTLS" : "")
    }

    private func handleIMAPSession(stream: MailSocketStream) {
        stream.write("* OK [CAPABILITY \(imapCapabilityString(stream: stream))] Zigvee Swift IMAP4rev1 ready\r\n")

        var authedUser: (id: Int64, username: String)? = nil
        var selectedFolder: String? = nil
        var deletedUIDs: Set<Int64> = []

        while isRunning, let rawLine = stream.readLine() {
            let trimmed = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
            if trimmed.isEmpty { continue }
            let parts = trimmed.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true).map(String.init)
            guard parts.count >= 2 else {
                stream.write("* BAD Malformed command\r\n"); continue
            }
            let tag = parts[0]
            let cmd = parts[1].uppercased()
            let args = parts.count >= 3 ? parts[2] : ""

            switch cmd {
            case "CAPABILITY":
                let caps = imapCapabilityString(stream: stream)
                stream.write("* CAPABILITY \(caps)\r\n\(tag) OK CAPABILITY completed\r\n")

            case "NOOP", "CHECK":
                if let user = authedUser, let folder = selectedFolder {
                    let count = fetchEmails(userId: user.id, folder: folder).count
                    stream.write("* \(count) EXISTS\r\n")
                }
                stream.write("\(tag) OK \(cmd) completed\r\n")

            case "IDLE":
                guard let user = authedUser else { stream.write("\(tag) NO Not authenticated\r\n"); continue }
                guard stream.write("+ idling\r\n") else { return }
                let idleFolder = selectedFolder ?? "inbox"
                var lastStats = fetchMailboxStats(userId: user.id, folder: idleFolder)
                let idleDeadline = Date().addingTimeInterval(29 * 60)
                var clientClosed = false
                while isRunning && Date() < idleDeadline {
                    if stream.waitForReadable(timeoutMs: 500) {
                        guard let line = stream.readLine() else {
                            clientClosed = true
                            break
                        }
                        if line.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "DONE" {
                            break
                        }
                    } else if selectedFolder != nil {
                        let cur = fetchMailboxStats(userId: user.id, folder: idleFolder)
                        if cur.count != lastStats.count || cur.maxId != lastStats.maxId {
                            lastStats = cur
                            if !stream.write("* \(cur.count) EXISTS\r\n") {
                                clientClosed = true
                                break
                            }
                        }
                    }
                }
                if clientClosed { return }
                stream.write("\(tag) OK IDLE terminated\r\n")

            case "LOGOUT":
                stream.write("* BYE Zigvee IMAP logging out\r\n\(tag) OK LOGOUT completed\r\n")
                return

            case "STARTTLS":
                guard let ctx = currentTLSContext(), !stream.isTLS else {
                    stream.write("\(tag) NO TLS not available\r\n"); continue
                }
                stream.write("\(tag) OK Begin TLS negotiation\r\n")
                guard stream.upgradeToServerTLS(ctx: ctx) else { return }

            case "LOGIN":
                let tokens = parseIMAPTokens(args)
                guard tokens.count >= 2 else {
                    stream.write("\(tag) BAD LOGIN requires username and password\r\n"); continue
                }
                if let u = authenticateUser(rawUsername: tokens[0], password: tokens[1]) {
                    authedUser = u
                    stream.write("\(tag) OK [CAPABILITY \(imapCapabilityString(stream: stream))] LOGIN completed\r\n")
                } else {
                    stream.write("\(tag) NO LOGIN failed\r\n")
                }

            case "AUTHENTICATE":
                let mech = args.split(separator: " ").first.map(String.init)?.uppercased() ?? ""
                guard mech == "PLAIN" else {
                    stream.write("\(tag) NO Unsupported authentication mechanism\r\n"); continue
                }
                let inlineB64 = args.split(separator: " ", maxSplits: 1).dropFirst().first.map(String.init)
                let b64: String
                if let il = inlineB64, !il.isEmpty {
                    b64 = il
                } else {
                    stream.write("+ \r\n")
                    guard let next = stream.readLine() else { return }
                    b64 = next.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if let decoded = Data(base64Encoded: b64) {
                    let fields = decoded.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
                    let user = fields.count >= 3 ? fields[1] : (fields.first ?? "")
                    let pass = fields.count >= 3 ? fields[2] : (fields.count >= 2 ? fields[1] : "")
                    if let u = authenticateUser(rawUsername: user, password: pass) {
                        authedUser = u
                        stream.write("\(tag) OK [CAPABILITY \(imapCapabilityString(stream: stream))] AUTHENTICATE completed\r\n")
                    } else {
                        stream.write("\(tag) NO Authentication failed\r\n")
                    }
                } else {
                    stream.write("\(tag) BAD Invalid base64\r\n")
                }

            case "ID":
                stream.write("* ID (\"name\" \"Zigvee Mail\" \"version\" \"\(AppMetadata.version)\")\r\n\(tag) OK ID completed\r\n")

            case "NAMESPACE":
                stream.write("* NAMESPACE ((\"\" \"/\")) NIL NIL\r\n\(tag) OK NAMESPACE completed\r\n")

            case "LIST", "LSUB":
                guard let user = authedUser else { stream.write("\(tag) NO Not authenticated\r\n"); continue }
                let tokens = parseIMAPTokens(args)
                let reference = tokens.first ?? ""
                let pattern = tokens.count >= 2 ? tokens[1] : "*"
                if pattern.isEmpty {
                    stream.write("* \(cmd) (\\Noselect) \"/\" \"\"\r\n")
                } else {
                    let boxes = listUserMailboxes(userId: user.id, subscribedOnly: cmd == "LSUB")
                    for b in boxes {
                        if imapMailboxMatches(name: b.name, reference: reference, pattern: pattern) {
                            stream.write("* \(cmd) (\(b.attrs)) \"/\" \(imapQuote(b.name))\r\n")
                        }
                    }
                }
                stream.write("\(tag) OK \(cmd) completed\r\n")

            case "CREATE":
                guard let user = authedUser else { stream.write("\(tag) NO Not authenticated\r\n"); continue }
                let rawName = parseIMAPTokens(args).first ?? ""
                let cleanName = normalizeIMAPMailboxName(rawName)
                guard !cleanName.isEmpty else {
                    stream.write("\(tag) BAD CREATE requires mailbox name\r\n"); continue
                }
                if cleanName.lowercased() == "inbox" {
                    stream.write("\(tag) NO [ALREADYEXISTS] INBOX already exists\r\n"); continue
                }
                if createUserMailbox(userId: user.id, name: cleanName) {
                    stream.write("\(tag) OK CREATE completed\r\n")
                } else {
                    stream.write("\(tag) NO [ALREADYEXISTS] Mailbox already exists\r\n")
                }

            case "DELETE":
                guard let user = authedUser else { stream.write("\(tag) NO Not authenticated\r\n"); continue }
                let rawName = parseIMAPTokens(args).first ?? ""
                let cleanName = normalizeIMAPMailboxName(rawName)
                guard !cleanName.isEmpty else {
                    stream.write("\(tag) BAD DELETE requires mailbox name\r\n"); continue
                }
                if cleanName.lowercased() == "inbox" {
                    stream.write("\(tag) NO Cannot delete INBOX\r\n"); continue
                }
                deleteUserMailbox(userId: user.id, name: cleanName)
                stream.write("\(tag) OK DELETE completed\r\n")

            case "RENAME":
                guard let user = authedUser else { stream.write("\(tag) NO Not authenticated\r\n"); continue }
                let tokens = parseIMAPTokens(args)
                guard tokens.count >= 2 else {
                    stream.write("\(tag) BAD RENAME requires old and new mailbox names\r\n"); continue
                }
                let oldName = normalizeIMAPMailboxName(tokens[0])
                let newName = normalizeIMAPMailboxName(tokens[1])
                guard !oldName.isEmpty, !newName.isEmpty else {
                    stream.write("\(tag) BAD Invalid mailbox name\r\n"); continue
                }
                if oldName.lowercased() == "inbox" {
                    stream.write("\(tag) NO Cannot rename INBOX\r\n"); continue
                }
                renameUserMailbox(userId: user.id, oldName: oldName, newName: newName)
                stream.write("\(tag) OK RENAME completed\r\n")

            case "SUBSCRIBE", "UNSUBSCRIBE":
                guard let user = authedUser else { stream.write("\(tag) NO Not authenticated\r\n"); continue }
                let rawName = parseIMAPTokens(args).first ?? ""
                let cleanName = normalizeIMAPMailboxName(rawName)
                guard !cleanName.isEmpty else {
                    stream.write("\(tag) BAD \(cmd) requires mailbox name\r\n"); continue
                }
                setMailboxSubscription(userId: user.id, name: cleanName, subscribed: cmd == "SUBSCRIBE")
                stream.write("\(tag) OK \(cmd) completed\r\n")

            case "STATUS":
                guard let user = authedUser else { stream.write("\(tag) NO Not authenticated\r\n"); continue }
                let tokens = parseIMAPTokens(args)
                let boxName = tokens.first ?? "INBOX"
                let folder = mapIMAPFolder(boxName)
                let rows = fetchEmails(userId: user.id, folder: folder)
                let unseen = rows.filter { !$0.isRead }.count
                let uidNext = (rows.map(\.id).max() ?? 0) + 1
                var items: [String] = []
                let upArgs = args.uppercased()
                if upArgs.contains("MESSAGES") { items.append("MESSAGES \(rows.count)") }
                if upArgs.contains("RECENT") { items.append("RECENT 0") }
                if upArgs.contains("UIDNEXT") { items.append("UIDNEXT \(uidNext)") }
                if upArgs.contains("UIDVALIDITY") { items.append("UIDVALIDITY 1") }
                if upArgs.contains("UNSEEN") { items.append("UNSEEN \(unseen)") }
                stream.write("* STATUS \(imapQuote(boxName)) (\(items.joined(separator: " ")))\r\n\(tag) OK STATUS completed\r\n")

            case "SELECT", "EXAMINE":
                guard let user = authedUser else { stream.write("\(tag) NO Not authenticated\r\n"); continue }
                let tokens = parseIMAPTokens(args)
                let boxName = tokens.first ?? "INBOX"
                let folder = mapIMAPFolder(boxName)
                selectedFolder = folder
                deletedUIDs.removeAll()
                let rows = fetchEmails(userId: user.id, folder: folder)
                let uidNext = (rows.map(\.id).max() ?? 0) + 1
                let modeTag = (cmd == "EXAMINE") ? "READ-ONLY" : "READ-WRITE"
                var resp = "* \(rows.count) EXISTS\r\n"
                resp += "* 0 RECENT\r\n"
                resp += "* OK [UIDVALIDITY 1] UIDs valid\r\n"
                resp += "* OK [UIDNEXT \(uidNext)] Predicted next UID\r\n"
                resp += "* FLAGS (\\Seen \\Flagged \\Deleted \\Draft \\Answered)\r\n"
                resp += "* OK [PERMANENTFLAGS (\\Seen \\Flagged \\Deleted \\Draft \\Answered \\*)] Limited\r\n"
                resp += "\(tag) OK [\(modeTag)] \(cmd) completed\r\n"
                stream.write(resp)

            case "CLOSE":
                if let user = authedUser, let folder = selectedFolder {
                    expungeDeleted(userId: user.id, folder: folder, uids: deletedUIDs)
                }
                selectedFolder = nil
                deletedUIDs.removeAll()
                stream.write("\(tag) OK CLOSE completed\r\n")

            case "EXPUNGE":
                guard let user = authedUser, let folder = selectedFolder else {
                    stream.write("\(tag) NO Select a mailbox first\r\n"); continue
                }
                performIMAPExpunge(stream: stream, userId: user.id, folder: folder, deletedUIDs: &deletedUIDs, uidFilter: nil)
                stream.write("\(tag) OK EXPUNGE completed\r\n")

            case "UID":
                guard let user = authedUser, let folder = selectedFolder else {
                    stream.write("\(tag) NO Select a mailbox first\r\n"); continue
                }
                let subParts = args.split(separator: " ", maxSplits: 1).map(String.init)
                let subCmd = subParts.first?.uppercased() ?? ""
                let subArgs = subParts.count >= 2 ? subParts[1] : ""
                handleIMAPDataCommand(
                    stream: stream, tag: tag, cmd: subCmd, args: subArgs,
                    isUID: true, userId: user.id, folder: folder, deletedUIDs: &deletedUIDs
                )

            case "FETCH", "SEARCH", "STORE", "COPY", "MOVE":
                guard let user = authedUser, let folder = selectedFolder else {
                    stream.write("\(tag) NO Select a mailbox first\r\n"); continue
                }
                handleIMAPDataCommand(
                    stream: stream, tag: tag, cmd: cmd, args: args,
                    isUID: false, userId: user.id, folder: folder, deletedUIDs: &deletedUIDs
                )

            case "APPEND":
                guard let user = authedUser else { stream.write("\(tag) NO Not authenticated\r\n"); continue }
                handleIMAPAppend(stream: stream, tag: tag, args: args, userId: user.id)

            default:
                stream.write("\(tag) BAD Unsupported command \(cmd)\r\n")
            }
        }
    }

    private func handleIMAPDataCommand(
        stream: MailSocketStream,
        tag: String,
        cmd: String,
        args: String,
        isUID: Bool,
        userId: Int64,
        folder: String,
        deletedUIDs: inout Set<Int64>
    ) {
        let rows = fetchEmails(userId: userId, folder: folder)

        switch cmd {
        case "EXPUNGE":
            guard isUID else {
                stream.write("\(tag) BAD Use EXPUNGE without sequence argument\r\n"); return
            }
            let uidSpec = args.trimmingCharacters(in: .whitespacesAndNewlines)
            performIMAPExpunge(stream: stream, userId: userId, folder: folder, deletedUIDs: &deletedUIDs, uidFilter: uidSpec.isEmpty ? nil : uidSpec)
            stream.write("\(tag) OK UID EXPUNGE completed\r\n")

        case "SEARCH":
            let matched = evaluateIMAPSearch(args: args, rows: rows, isUID: isUID, deletedUIDs: deletedUIDs)
            let list = matched.map(String.init).joined(separator: " ")
            stream.write("* SEARCH\(list.isEmpty ? "" : " \(list)")\r\n\(tag) OK SEARCH completed\r\n")

        case "FETCH":
            let fParts = args.split(separator: " ", maxSplits: 1).map(String.init)
            guard fParts.count >= 2 else { stream.write("\(tag) BAD FETCH syntax\r\n"); return }
            let seqSet = fParts[0]
            let fetchItems = parseIMAPFetchItems(fParts[1])
            let targets = selectSequence(rows: rows, spec: seqSet, isUID: isUID)
            for (seqNum, row) in targets {
                let rawRFC = buildRawMessage(for: row)
                let rawStr = String(decoding: rawRFC, as: UTF8.self)
                var markedSeen = false
                var hasUID = false
                var partsData: [Data] = []

                for item in fetchItems {
                    let up = item.uppercased()
                    if up == "UID" {
                        if !hasUID {
                            partsData.append(Data("UID \(row.id)".utf8))
                            hasUID = true
                        }
                    } else if up == "FLAGS" {
                        let flags = formatIMAPFlags(row: row, deletedUIDs: deletedUIDs)
                        partsData.append(Data("FLAGS (\(flags))".utf8))
                    } else if up == "INTERNALDATE" {
                        partsData.append(Data("INTERNALDATE \"\(imapDate(row.createdAt))\"".utf8))
                    } else if up == "RFC822.SIZE" {
                        partsData.append(Data("RFC822.SIZE \(rawRFC.count)".utf8))
                    } else if up == "ENVELOPE" {
                        partsData.append(Data("ENVELOPE \(buildIMAPEnvelope(row: row))".utf8))
                    } else if up == "BODYSTRUCTURE" || up == "BODY" {
                        let bs = buildIMAPBodyStructure(rawStr: rawStr, byteCount: rawRFC.count)
                        partsData.append(Data("\(up) \(bs)".utf8))
                    } else if up == "RFC822.HEADER" {
                        let hdrData = Data(extractRawHeaderBlock(from: rawStr).utf8)
                        var d = Data("RFC822.HEADER {\(hdrData.count)}\r\n".utf8)
                        d.append(hdrData)
                        partsData.append(d)
                    } else if up == "RFC822.TEXT" {
                        let bodyData = Data(extractRawBodyBlock(from: rawStr).utf8)
                        var d = Data("RFC822.TEXT {\(bodyData.count)}\r\n".utf8)
                        d.append(bodyData)
                        partsData.append(d)
                        markedSeen = true
                    } else if up == "RFC822" {
                        var d = Data("RFC822 {\(rawRFC.count)}\r\n".utf8)
                        d.append(rawRFC)
                        partsData.append(d)
                        markedSeen = true
                    } else if up.hasPrefix("BODY.PEEK[") || up.hasPrefix("BODY[") {
                        let isPeek = up.hasPrefix("BODY.PEEK[")
                        if let openBracket = item.firstIndex(of: "["),
                           let closeBracket = item.lastIndex(of: "]"),
                           openBracket < closeBracket {
                            let section = String(item[item.index(after: openBracket)..<closeBracket])
                            let suffix = String(item[item.index(after: closeBracket)...])
                            var payload = extractIMAPBodySection(section: section, rawRFC: rawRFC, rawStr: rawStr)
                            var partialTag = ""
                            if suffix.hasPrefix("<"), let dot = suffix.firstIndex(of: "."), let closeAngle = suffix.firstIndex(of: ">"), dot < closeAngle {
                                let origin = Int(suffix[suffix.index(after: suffix.startIndex)..<dot]) ?? 0
                                let length = Int(suffix[suffix.index(after: dot)..<closeAngle]) ?? payload.count
                                if origin >= payload.count {
                                    payload = Data()
                                } else {
                                    let end = min(payload.count, origin + max(0, length))
                                    payload = payload.subdata(in: origin..<end)
                                }
                                partialTag = "<\(origin)>"
                            }
                            let label = "BODY[\(section)]\(partialTag)"
                            var d = Data("\(label) {\(payload.count)}\r\n".utf8)
                            d.append(payload)
                            partsData.append(d)
                            if !isPeek { markedSeen = true }
                        }
                    }
                }

                if isUID && !hasUID {
                    partsData.insert(Data("UID \(row.id)".utf8), at: 0)
                }
                if partsData.isEmpty {
                    let flags = formatIMAPFlags(row: row, deletedUIDs: deletedUIDs)
                    partsData.append(Data("UID \(row.id)".utf8))
                    partsData.append(Data("FLAGS (\(flags))".utf8))
                }
                if markedSeen && !row.isRead {
                    updateEmailFlag(emailId: row.id, column: "is_read", value: true)
                }

                var resp = Data("* \(seqNum) FETCH (".utf8)
                for (i, part) in partsData.enumerated() {
                    if i > 0 { resp.append(0x20) }
                    resp.append(part)
                }
                resp.append(Data(")\r\n".utf8))
                stream.writeData(resp)
            }
            stream.write("\(tag) OK FETCH completed\r\n")

        case "STORE":
            let sParts = args.split(separator: " ", maxSplits: 2).map(String.init)
            guard sParts.count >= 3 else { stream.write("\(tag) BAD STORE syntax\r\n"); return }
            let seqSet = sParts[0]
            let op = sParts[1].uppercased()
            let flagSpec = sParts[2].uppercased()
            let targets = selectSequence(rows: rows, spec: seqSet, isUID: isUID)
            for (seqNum, row) in targets {
                var isRead = row.isRead
                var isStarred = row.isStarred
                if op.hasPrefix("+") {
                    if flagSpec.contains("\\SEEN") { isRead = true; updateEmailFlag(emailId: row.id, column: "is_read", value: true) }
                    if flagSpec.contains("\\FLAGGED") { isStarred = true; updateEmailFlag(emailId: row.id, column: "is_starred", value: true) }
                    if flagSpec.contains("\\DELETED") { deletedUIDs.insert(row.id) }
                } else if op.hasPrefix("-") {
                    if flagSpec.contains("\\SEEN") { isRead = false; updateEmailFlag(emailId: row.id, column: "is_read", value: false) }
                    if flagSpec.contains("\\FLAGGED") { isStarred = false; updateEmailFlag(emailId: row.id, column: "is_starred", value: false) }
                    if flagSpec.contains("\\DELETED") { deletedUIDs.remove(row.id) }
                } else {
                    isRead = flagSpec.contains("\\SEEN")
                    isStarred = flagSpec.contains("\\FLAGGED")
                    updateEmailFlag(emailId: row.id, column: "is_read", value: isRead)
                    updateEmailFlag(emailId: row.id, column: "is_starred", value: isStarred)
                    if flagSpec.contains("\\DELETED") { deletedUIDs.insert(row.id) } else { deletedUIDs.remove(row.id) }
                }
                if !op.contains("SILENT") {
                    var fl: [String] = []
                    if isRead { fl.append("\\Seen") }
                    if isStarred { fl.append("\\Flagged") }
                    if deletedUIDs.contains(row.id) { fl.append("\\Deleted") }
                    stream.write("* \(seqNum) FETCH (UID \(row.id) FLAGS (\(fl.joined(separator: " "))))\r\n")
                }
            }
            stream.write("\(tag) OK STORE completed\r\n")

        case "COPY":
            let cParts = args.split(separator: " ", maxSplits: 1).map(String.init)
            guard cParts.count >= 2 else { stream.write("\(tag) BAD COPY syntax\r\n"); return }
            let rawDest = parseIMAPTokens(cParts[1]).first ?? "INBOX"
            let destFolder = mapIMAPFolder(rawDest)
            ensureCustomMailboxIfNeeded(userId: userId, rawName: rawDest, mappedFolder: destFolder)
            let targets = selectSequence(rows: rows, spec: cParts[0], isUID: isUID)
            var srcUIDs: [String] = []
            var dstUIDs: [String] = []
            for (_, row) in targets {
                if let newId = copyEmail(emailId: row.id, userId: userId, destFolder: destFolder) {
                    srcUIDs.append("\(row.id)")
                    dstUIDs.append("\(newId)")
                }
            }
            if !srcUIDs.isEmpty {
                stream.write("\(tag) OK [COPYUID 1 \(srcUIDs.joined(separator: ",")) \(dstUIDs.joined(separator: ","))] COPY completed\r\n")
            } else {
                stream.write("\(tag) OK COPY completed\r\n")
            }

        case "MOVE":
            let mParts = args.split(separator: " ", maxSplits: 1).map(String.init)
            guard mParts.count >= 2 else { stream.write("\(tag) BAD MOVE syntax\r\n"); return }
            let rawDest = parseIMAPTokens(mParts[1]).first ?? "INBOX"
            let destFolder = mapIMAPFolder(rawDest)
            ensureCustomMailboxIfNeeded(userId: userId, rawName: rawDest, mappedFolder: destFolder)
            let targets = selectSequence(rows: rows, spec: mParts[0], isUID: isUID)
            if destFolder == folder {
                stream.write("\(tag) OK MOVE completed\r\n")
                return
            }
            var srcUIDs: [String] = []
            var dstUIDs: [String] = []
            var movedItems: [(Int, Int64)] = []
            for (seqNum, row) in targets {
                if let newId = copyEmail(emailId: row.id, userId: userId, destFolder: destFolder) {
                    srcUIDs.append("\(row.id)")
                    dstUIDs.append("\(newId)")
                    movedItems.append((seqNum, row.id))
                }
            }
            if !movedItems.isEmpty {
                let movedUIDSet = Set(movedItems.map { $0.1 })
                expungeDeleted(userId: userId, folder: folder, uids: movedUIDSet)
                stream.write("* OK [COPYUID 1 \(srcUIDs.joined(separator: ",")) \(dstUIDs.joined(separator: ","))] Moved\r\n")
                for (seqNum, uid) in movedItems.reversed() {
                    deletedUIDs.remove(uid)
                    stream.write("* \(seqNum) EXPUNGE\r\n")
                }
            }
            stream.write("\(tag) OK MOVE completed\r\n")

        default:
            stream.write("\(tag) BAD Unsupported command \(cmd)\r\n")
        }
    }

    private func handleIMAPAppend(stream: MailSocketStream, tag: String, args: String, userId: Int64) {
        let tokens = parseIMAPTokens(args)
        let rawBox = tokens.first ?? "Sent"
        let destFolder = mapIMAPFolder(rawBox)
        guard let openBrace = args.lastIndex(of: "{"),
              let closeBrace = args.lastIndex(of: "}"),
              openBrace < closeBrace else {
            stream.write("\(tag) BAD APPEND missing literal size\r\n"); return
        }
        var sizeStr = String(args[args.index(after: openBrace)..<closeBrace])
        let isNonSync = sizeStr.hasSuffix("+")
        if isNonSync { sizeStr.removeLast() }
        guard let byteCount = Int(sizeStr), byteCount >= 0, byteCount <= config.maxMessageBytes else {
            stream.write("\(tag) NO Invalid APPEND size\r\n"); return
        }
        if !isNonSync {
            stream.write("+ Ready for literal data\r\n")
        }
        guard let literal = stream.readExact(count: byteCount) else {
            stream.write("\(tag) BAD Truncated APPEND data\r\n"); return
        }
        _ = stream.readLine() // consume trailing CRLF
        ensureCustomMailboxIfNeeded(userId: userId, rawName: rawBox, mappedFolder: destFolder)
        let parsed = ZigveeMIME.parse(rawData: literal)
        let metaPrefix = String(args[..<openBrace]).uppercased()
        let isRead = metaPrefix.contains("\\SEEN") || destFolder == "sent"
        let isStarred = metaPrefix.contains("\\FLAGGED")
        let rawRFC822 = String(decoding: literal, as: UTF8.self)
        if let newId = storeEmailInSQLite(
            userId: userId,
            folder: destFolder,
            parsed: parsed,
            isRead: isRead,
            isStarred: isStarred,
            rawRFC822: rawRFC822
        ) {
            stream.write("\(tag) OK [APPENDUID 1 \(newId)] APPEND completed\r\n")
        } else {
            stream.write("\(tag) NO APPEND failed\r\n")
        }
    }

    private func performIMAPExpunge(
        stream: MailSocketStream,
        userId: Int64,
        folder: String,
        deletedUIDs: inout Set<Int64>,
        uidFilter: String?
    ) {
        guard !deletedUIDs.isEmpty else { return }
        let rows = fetchEmails(userId: userId, folder: folder)
        let allowedUIDs: Set<Int64>? = uidFilter.map { Set(selectSequence(rows: rows, spec: $0, isUID: true).map { $0.1.id }) }
        var toExpunge: [(Int, Int64)] = []
        for (idx, row) in rows.enumerated() {
            if deletedUIDs.contains(row.id) && (allowedUIDs == nil || allowedUIDs!.contains(row.id)) {
                toExpunge.append((idx + 1, row.id))
            }
        }
        guard !toExpunge.isEmpty else { return }
        let uidSet = Set(toExpunge.map { $0.1 })
        expungeDeleted(userId: userId, folder: folder, uids: uidSet)
        for (seqNum, uid) in toExpunge.reversed() {
            deletedUIDs.remove(uid)
            stream.write("* \(seqNum) EXPUNGE\r\n")
        }
    }

    // MARK: - SQLite Mail Operations

    private func authenticateUser(rawUsername: String, password: String) -> (id: Int64, username: String)? {
        let clean = (rawUsername.split(separator: "@").first.map(String.init) ?? rawUsername)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !password.isEmpty else { return nil }
        dbLock.lock()
        let found: (Int64, String, String, String)? = {
            guard let db else { return nil }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT id, username, password_hash, status FROM users WHERE username = ? COLLATE NOCASE LIMIT 1", -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, clean, -1, Self.transient)
            if sqlite3_step(stmt) == SQLITE_ROW {
                let id = sqlite3_column_int64(stmt, 0)
                let uname = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? clean
                let hash = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
                let st = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? "approved"
                return (id, uname, hash, st)
            }
            return nil
        }()
        dbLock.unlock()
        guard let f = found, f.3 == "approved", ZigveeCrypto.verifyPassword(password, storedHash: f.2) else { return nil }
        return (f.0, f.1)
    }

    private func findApprovedUser(forEmail address: String) -> Int64? {
        let addr = address.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t\r\n"))
        let localPart = (addr.split(separator: "@").first.map(String.init) ?? addr)
            .split(separator: "+").first.map(String.init)?.lowercased() ?? ""
        guard !localPart.isEmpty else { return nil }
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id FROM users WHERE lower(username) = ? AND status = 'approved' LIMIT 1", -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, localPart, -1, Self.transient)
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : nil
    }

    private func storeEmailInSQLite(
        userId: Int64,
        folder: String,
        parsed: ParsedMIMEEmail,
        isRead: Bool,
        isStarred: Bool = false,
        rawRFC822: String = ""
    ) -> Int64? {
        dbLock.lock()
        guard let db else { dbLock.unlock(); return nil }
        let sql = """
        INSERT INTO emails (user_id, folder, prev_folder, sender, recipient, cc, subject, body_text, body_html, raw_headers, raw_rfc822, message_id, is_read, is_starred)
        VALUES (?, ?, '', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        var stmt: OpaquePointer?
        var emailId: Int64? = nil
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            sqlite3_bind_int64(stmt, 1, userId)
            sqlite3_bind_text(stmt, 2, folder, -1, Self.transient)
            sqlite3_bind_text(stmt, 3, parsed.from, -1, Self.transient)
            sqlite3_bind_text(stmt, 4, parsed.to, -1, Self.transient)
            sqlite3_bind_text(stmt, 5, parsed.cc, -1, Self.transient)
            sqlite3_bind_text(stmt, 6, parsed.subject, -1, Self.transient)
            sqlite3_bind_text(stmt, 7, parsed.bodyText, -1, Self.transient)
            sqlite3_bind_text(stmt, 8, parsed.bodyHTML, -1, Self.transient)
            sqlite3_bind_text(stmt, 9, parsed.rawHeaders, -1, Self.transient)
            sqlite3_bind_text(stmt, 10, rawRFC822, -1, Self.transient)
            sqlite3_bind_text(stmt, 11, parsed.messageId, -1, Self.transient)
            sqlite3_bind_int(stmt, 12, isRead ? 1 : 0)
            sqlite3_bind_int(stmt, 13, isStarred ? 1 : 0)
            if sqlite3_step(stmt) == SQLITE_DONE {
                emailId = sqlite3_last_insert_rowid(db)
            }
            sqlite3_finalize(stmt)
        }
        dbLock.unlock()

        if let eid = emailId, !parsed.attachments.isEmpty {
            try? FileManager.default.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)
            for att in parsed.attachments {
                let stored = "\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()).bin"
                if (try? att.data.write(to: attachmentsDir.appendingPathComponent(stored), options: .atomic)) != nil {
                    dbLock.lock()
                    if let handle = self.db {
                        var aStmt: OpaquePointer?
                        if sqlite3_prepare_v2(handle, "INSERT INTO attachments (email_id, filename, content_type, content_id, size_bytes, stored_name) VALUES (?, ?, ?, ?, ?, ?)", -1, &aStmt, nil) == SQLITE_OK, let aStmt {
                            sqlite3_bind_int64(aStmt, 1, eid)
                            sqlite3_bind_text(aStmt, 2, att.filename, -1, Self.transient)
                            sqlite3_bind_text(aStmt, 3, att.contentType, -1, Self.transient)
                            sqlite3_bind_text(aStmt, 4, att.contentId, -1, Self.transient)
                            sqlite3_bind_int64(aStmt, 5, Int64(att.data.count))
                            sqlite3_bind_text(aStmt, 6, stored, -1, Self.transient)
                            _ = sqlite3_step(aStmt)
                            sqlite3_finalize(aStmt)
                        }
                    }
                    dbLock.unlock()
                }
            }
        }
        return emailId
    }

    private func fetchMailboxStats(userId: Int64, folder: String) -> (count: Int, maxId: Int64) {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db else { return (0, 0) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*), COALESCE(MAX(id), 0) FROM emails WHERE user_id = ? AND folder = ?", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return (0, 0)
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, userId)
        sqlite3_bind_text(stmt, 2, folder, -1, Self.transient)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return (Int(sqlite3_column_int(stmt, 0)), sqlite3_column_int64(stmt, 1))
        }
        return (0, 0)
    }

    private func fetchEmails(userId: Int64, folder: String) -> [IMAPEmailRow] {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db else { return [] }
        var stmt: OpaquePointer?
        let sql = """
        SELECT id, folder, sender, recipient, cc, subject, body_text, body_html, raw_headers, raw_rfc822, message_id, is_read, is_starred, created_at
        FROM emails WHERE user_id = ? AND folder = ? ORDER BY id ASC
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, userId)
        sqlite3_bind_text(stmt, 2, folder, -1, Self.transient)
        var out: [IMAPEmailRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            func col(_ i: Int32) -> String { sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" }
            out.append(IMAPEmailRow(
                id: sqlite3_column_int64(stmt, 0),
                folder: col(1), sender: col(2), recipient: col(3), cc: col(4),
                subject: col(5), bodyText: col(6), bodyHTML: col(7),
                rawHeaders: col(8), rawRFC822: col(9), messageId: col(10),
                isRead: sqlite3_column_int(stmt, 11) != 0,
                isStarred: sqlite3_column_int(stmt, 12) != 0,
                createdAt: col(13)
            ))
        }
        return out
    }

    private func fetchAttachments(emailId: Int64) -> [ParsedEmailAttachment] {
        dbLock.lock()
        var meta: [(String, String, String, String)] = []
        if let db {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT filename, content_type, stored_name, content_id FROM attachments WHERE email_id = ? ORDER BY id ASC", -1, &stmt, nil) == SQLITE_OK, let stmt {
                sqlite3_bind_int64(stmt, 1, emailId)
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let fn = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "attachment.bin"
                    let ct = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "application/octet-stream"
                    let sn = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
                    let cid = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
                    meta.append((fn, ct, sn, cid))
                }
                sqlite3_finalize(stmt)
            }
        }
        dbLock.unlock()

        return meta.compactMap { (fn, ct, sn, cid) in
            guard !sn.isEmpty, let d = try? Data(contentsOf: attachmentsDir.appendingPathComponent(sn)) else { return nil }
            let effCT = (ct.isEmpty || ct == "application/octet-stream") ? WebSuiteAPI.guessMimeType(for: fn) : ct
            return ParsedEmailAttachment(filename: fn, contentType: effCT, data: d, contentId: cid)
        }
    }

    private func updateEmailFlag(emailId: Int64, column: String, value: Bool) {
        guard column == "is_read" || column == "is_starred" else { return }
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "UPDATE emails SET \(column) = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?", -1, &stmt, nil) == SQLITE_OK, let stmt {
            sqlite3_bind_int(stmt, 1, value ? 1 : 0)
            sqlite3_bind_int64(stmt, 2, emailId)
            _ = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
    }

    private func expungeDeleted(userId: Int64, folder: String, uids: Set<Int64>) {
        guard !uids.isEmpty else { return }
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db else { return }
        for uid in uids {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM emails WHERE id = ? AND user_id = ? AND folder = ?", -1, &stmt, nil) == SQLITE_OK, let stmt {
                sqlite3_bind_int64(stmt, 1, uid)
                sqlite3_bind_int64(stmt, 2, userId)
                sqlite3_bind_text(stmt, 3, folder, -1, Self.transient)
                _ = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }
    }

    private func copyEmail(emailId: Int64, userId: Int64, destFolder: String) -> Int64? {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db else { return nil }
        let sql = """
        INSERT INTO emails (user_id, folder, prev_folder, sender, recipient, cc, subject, body_text, body_html, raw_headers, raw_rfc822, message_id, is_read, is_starred)
        SELECT user_id, ?, '', sender, recipient, cc, subject, body_text, body_html, raw_headers, raw_rfc822, message_id, is_read, is_starred
        FROM emails WHERE id = ? AND user_id = ?
        """
        var stmt: OpaquePointer?
        var newId: Int64? = nil
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            sqlite3_bind_text(stmt, 1, destFolder, -1, Self.transient)
            sqlite3_bind_int64(stmt, 2, emailId)
            sqlite3_bind_int64(stmt, 3, userId)
            if sqlite3_step(stmt) == SQLITE_DONE {
                newId = sqlite3_last_insert_rowid(db)
            }
            sqlite3_finalize(stmt)
        }
        return newId
    }

    // MARK: - IMAP Mailbox Table Helpers

    private func normalizeIMAPMailboxName(_ raw: String) -> String {
        raw.trimmingCharacters(in: CharacterSet(charactersIn: "\" /"))
    }

    private func ensureCustomMailboxIfNeeded(userId: Int64, rawName: String, mappedFolder: String) {
        let standard: Set<String> = ["inbox", "sent", "drafts", "trash"]
        guard !standard.contains(mappedFolder) else { return }
        let clean = normalizeIMAPMailboxName(rawName)
        guard !clean.isEmpty else { return }
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO imap_mailboxes (user_id, name, subscribed) VALUES (?, ?, 1)", -1, &stmt, nil) == SQLITE_OK, let stmt {
            sqlite3_bind_int64(stmt, 1, userId)
            sqlite3_bind_text(stmt, 2, clean, -1, Self.transient)
            _ = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }
    }

    private func createUserMailbox(userId: Int64, name: String) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db else { return false }
        var stmt: OpaquePointer?
        var created = false
        if sqlite3_prepare_v2(db, "INSERT INTO imap_mailboxes (user_id, name, subscribed) VALUES (?, ?, 1)", -1, &stmt, nil) == SQLITE_OK, let stmt {
            sqlite3_bind_int64(stmt, 1, userId)
            sqlite3_bind_text(stmt, 2, name, -1, Self.transient)
            created = (sqlite3_step(stmt) == SQLITE_DONE)
            sqlite3_finalize(stmt)
        }
        return created
    }

    private func deleteUserMailbox(userId: Int64, name: String) {
        let mapped = mapIMAPFolder(name)
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db else { return }
        var stmt1: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM imap_mailboxes WHERE user_id = ? AND name = ? COLLATE NOCASE", -1, &stmt1, nil) == SQLITE_OK, let stmt1 {
            sqlite3_bind_int64(stmt1, 1, userId)
            sqlite3_bind_text(stmt1, 2, name, -1, Self.transient)
            _ = sqlite3_step(stmt1)
            sqlite3_finalize(stmt1)
        }
        var stmt2: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM emails WHERE user_id = ? AND folder = ?", -1, &stmt2, nil) == SQLITE_OK, let stmt2 {
            sqlite3_bind_int64(stmt2, 1, userId)
            sqlite3_bind_text(stmt2, 2, mapped, -1, Self.transient)
            _ = sqlite3_step(stmt2)
            sqlite3_finalize(stmt2)
        }
    }

    private func renameUserMailbox(userId: Int64, oldName: String, newName: String) {
        let oldFolder = mapIMAPFolder(oldName)
        let newFolder = mapIMAPFolder(newName)
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db else { return }
        var stmt1: OpaquePointer?
        if sqlite3_prepare_v2(db, "UPDATE imap_mailboxes SET name = ? WHERE user_id = ? AND name = ? COLLATE NOCASE", -1, &stmt1, nil) == SQLITE_OK, let stmt1 {
            sqlite3_bind_text(stmt1, 1, newName, -1, Self.transient)
            sqlite3_bind_int64(stmt1, 2, userId)
            sqlite3_bind_text(stmt1, 3, oldName, -1, Self.transient)
            _ = sqlite3_step(stmt1)
            let changed = sqlite3_changes(db)
            sqlite3_finalize(stmt1)
            if changed == 0 {
                var ins: OpaquePointer?
                if sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO imap_mailboxes (user_id, name, subscribed) VALUES (?, ?, 1)", -1, &ins, nil) == SQLITE_OK, let ins {
                    sqlite3_bind_int64(ins, 1, userId)
                    sqlite3_bind_text(ins, 2, newName, -1, Self.transient)
                    _ = sqlite3_step(ins)
                    sqlite3_finalize(ins)
                }
            }
        }
        var stmt2: OpaquePointer?
        if sqlite3_prepare_v2(db, "UPDATE emails SET folder = ?, updated_at = CURRENT_TIMESTAMP WHERE user_id = ? AND folder = ?", -1, &stmt2, nil) == SQLITE_OK, let stmt2 {
            sqlite3_bind_text(stmt2, 1, newFolder, -1, Self.transient)
            sqlite3_bind_int64(stmt2, 2, userId)
            sqlite3_bind_text(stmt2, 3, oldFolder, -1, Self.transient)
            _ = sqlite3_step(stmt2)
            sqlite3_finalize(stmt2)
        }
    }

    private func setMailboxSubscription(userId: Int64, name: String, subscribed: Bool) {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db else { return }
        var upd: OpaquePointer?
        var changed: Int32 = 0
        if sqlite3_prepare_v2(db, "UPDATE imap_mailboxes SET subscribed = ? WHERE user_id = ? AND name = ? COLLATE NOCASE", -1, &upd, nil) == SQLITE_OK, let upd {
            sqlite3_bind_int(upd, 1, subscribed ? 1 : 0)
            sqlite3_bind_int64(upd, 2, userId)
            sqlite3_bind_text(upd, 3, name, -1, Self.transient)
            _ = sqlite3_step(upd)
            changed = sqlite3_changes(db)
            sqlite3_finalize(upd)
        }
        if changed == 0 {
            var ins: OpaquePointer?
            if sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO imap_mailboxes (user_id, name, subscribed) VALUES (?, ?, ?)", -1, &ins, nil) == SQLITE_OK, let ins {
                sqlite3_bind_int64(ins, 1, userId)
                sqlite3_bind_text(ins, 2, name, -1, Self.transient)
                sqlite3_bind_int(ins, 3, subscribed ? 1 : 0)
                _ = sqlite3_step(ins)
                sqlite3_finalize(ins)
            }
        }
    }

    private func listUserMailboxes(userId: Int64, subscribedOnly: Bool) -> [(name: String, attrs: String)] {
        var customRows: [(name: String, subscribed: Bool)] = []
        dbLock.lock()
        if let db {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT name, subscribed FROM imap_mailboxes WHERE user_id = ? ORDER BY name COLLATE NOCASE ASC", -1, &stmt, nil) == SQLITE_OK, let stmt {
                sqlite3_bind_int64(stmt, 1, userId)
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let n = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                    let sub = sqlite3_column_int(stmt, 1) != 0
                    if !n.isEmpty { customRows.append((n, sub)) }
                }
                sqlite3_finalize(stmt)
            }
        }
        dbLock.unlock()

        var subOverride: [String: Bool] = [:]
        for r in customRows { subOverride[r.name.lowercased()] = r.subscribed }

        var entries: [(name: String, specialAttr: String?)] = [
            ("INBOX", nil),
            ("Sent", "\\Sent"),
            ("Drafts", "\\Drafts"),
            ("Trash", "\\Trash"),
            ("Junk", "\\Junk"),
            ("Archive", "\\Archive"),
            ("Notes", nil)
        ]
        var seen = Set(entries.map { $0.name.lowercased() })
        for r in customRows {
            let key = r.name.lowercased()
            if !seen.contains(key) {
                if !subscribedOnly || r.subscribed {
                    entries.append((r.name, nil))
                    seen.insert(key)
                }
            }
        }
        if subscribedOnly {
            entries = entries.filter { subOverride[$0.name.lowercased()] ?? true }
        }

        let allLower = entries.map { $0.name.lowercased() }
        return entries.map { entry in
            let prefix = entry.name.lowercased() + "/"
            let hasChildren = allLower.contains(where: { $0.hasPrefix(prefix) })
            var attrs = [hasChildren ? "\\HasChildren" : "\\HasNoChildren"]
            if let sp = entry.specialAttr { attrs.append(sp) }
            return (entry.name, attrs.joined(separator: " "))
        }
    }

    private func imapMailboxMatches(name: String, reference: String, pattern: String) -> Bool {
        let combined: String
        if reference.isEmpty {
            combined = pattern
        } else if reference.hasSuffix("/") || pattern.hasPrefix("/") {
            combined = reference + pattern
        } else {
            combined = reference + "/" + pattern
        }
        let target = Array(name.lowercased())
        let pat = Array(combined.lowercased())
        func match(_ ti: Int, _ pi: Int) -> Bool {
            if pi == pat.count { return ti == target.count }
            let pc = pat[pi]
            if pc == "*" {
                for k in ti...target.count {
                    if match(k, pi + 1) { return true }
                }
                return false
            } else if pc == "%" {
                var k = ti
                while true {
                    if match(k, pi + 1) { return true }
                    if k == target.count || target[k] == "/" { break }
                    k += 1
                }
                return false
            } else {
                guard ti < target.count && target[ti] == pc else { return false }
                return match(ti + 1, pi + 1)
            }
        }
        return match(0, 0)
    }

    // MARK: - Formatting, FETCH Section & SEARCH Helpers

    private func buildRawMessage(for row: IMAPEmailRow) -> Data {
        if !row.rawRFC822.isEmpty {
            return Data(row.rawRFC822.utf8)
        }
        let atts = fetchAttachments(emailId: row.id)
        let mid = row.messageId.isEmpty ? "<zigvee-\(row.id)@\(config.mailDomain)>" : row.messageId
        return ZigveeMIME.buildRFC5322(
            from: row.sender,
            to: row.recipient,
            cc: row.cc,
            subject: row.subject,
            messageId: mid,
            bodyText: row.bodyText,
            bodyHTML: row.bodyHTML,
            attachments: atts
        )
    }

    private func splitRawHeaderAndBody(_ rawStr: String) -> (headers: String, body: String) {
        if let r = rawStr.range(of: "\r\n\r\n") {
            return (String(rawStr[..<r.lowerBound]), String(rawStr[r.upperBound...]))
        }
        if let r = rawStr.range(of: "\n\n") {
            return (String(rawStr[..<r.lowerBound]), String(rawStr[r.upperBound...]))
        }
        return (rawStr, "")
    }

    private func extractRawHeaderBlock(from rawStr: String) -> String {
        let (hdr, _) = splitRawHeaderAndBody(rawStr)
        let norm = hdr.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
        return norm + "\r\n\r\n"
    }

    private func extractRawBodyBlock(from rawStr: String) -> String {
        splitRawHeaderAndBody(rawStr).body
    }

    private func extractHeaderFields(from rawStr: String, requestedFields: [String], exclude: Bool) -> String {
        let wanted = Set(requestedFields.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        let (hdr, _) = splitRawHeaderAndBody(rawStr)
        let lines = hdr.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [(name: String, lines: [String])] = []
        for line in lines {
            if let first = line.first, (first == " " || first == "\t"), !blocks.isEmpty {
                blocks[blocks.count - 1].lines.append(line)
            } else if let colon = line.firstIndex(of: ":") {
                let fname = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                blocks.append((fname, [line]))
            }
        }
        var kept: [String] = []
        for b in blocks {
            let matches = wanted.contains(b.name)
            if (!exclude && matches) || (exclude && !matches) {
                kept.append(b.lines.joined(separator: "\r\n"))
            }
        }
        return kept.isEmpty ? "\r\n" : kept.joined(separator: "\r\n") + "\r\n\r\n"
    }

    private func extractIMAPBodySection(section: String, rawRFC: Data, rawStr: String) -> Data {
        let trimmed = section.trimmingCharacters(in: .whitespaces)
        let up = trimmed.uppercased()
        if trimmed.isEmpty {
            return rawRFC
        }
        if up == "HEADER" || up.hasSuffix(".MIME") || up.hasSuffix(".HEADER") {
            return Data(extractRawHeaderBlock(from: rawStr).utf8)
        }
        if up == "TEXT" || up == "1" || up.hasSuffix(".TEXT") {
            return Data(extractRawBodyBlock(from: rawStr).utf8)
        }
        if up.hasPrefix("HEADER.FIELDS.NOT") {
            if let lp = trimmed.firstIndex(of: "("), let rp = trimmed.lastIndex(of: ")"), lp < rp {
                let inner = String(trimmed[trimmed.index(after: lp)..<rp])
                let fields = parseIMAPTokens(inner)
                return Data(extractHeaderFields(from: rawStr, requestedFields: fields, exclude: true).utf8)
            }
            return Data(extractRawHeaderBlock(from: rawStr).utf8)
        }
        if up.hasPrefix("HEADER.FIELDS") {
            if let lp = trimmed.firstIndex(of: "("), let rp = trimmed.lastIndex(of: ")"), lp < rp {
                let inner = String(trimmed[trimmed.index(after: lp)..<rp])
                let fields = parseIMAPTokens(inner)
                return Data(extractHeaderFields(from: rawStr, requestedFields: fields, exclude: false).utf8)
            }
            return Data(extractRawHeaderBlock(from: rawStr).utf8)
        }
        return rawRFC
    }

    private func parseIMAPFetchItems(_ rawSpec: String) -> [String] {
        var s = rawSpec.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("(") && s.hasSuffix(")") {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var items: [String] = []
        var cur = ""
        var bracketDepth = 0
        var parenDepth = 0
        for ch in s {
            if ch == "[" { bracketDepth += 1; cur.append(ch) }
            else if ch == "]" { bracketDepth = max(0, bracketDepth - 1); cur.append(ch) }
            else if ch == "(" { parenDepth += 1; cur.append(ch) }
            else if ch == ")" { parenDepth = max(0, parenDepth - 1); cur.append(ch) }
            else if ch == " " && bracketDepth == 0 && parenDepth == 0 {
                if !cur.isEmpty { items.append(cur); cur = "" }
            } else {
                cur.append(ch)
            }
        }
        if !cur.isEmpty { items.append(cur) }

        var expanded: [String] = []
        for it in items {
            switch it.uppercased() {
            case "ALL": expanded.append(contentsOf: ["FLAGS", "INTERNALDATE", "RFC822.SIZE", "ENVELOPE"])
            case "FAST": expanded.append(contentsOf: ["FLAGS", "INTERNALDATE", "RFC822.SIZE"])
            case "FULL": expanded.append(contentsOf: ["FLAGS", "INTERNALDATE", "RFC822.SIZE", "ENVELOPE", "BODY"])
            default: expanded.append(it)
            }
        }
        return expanded
    }

    private func buildIMAPBodyStructure(rawStr: String, byteCount: Int) -> String {
        let (hdr, body) = splitRawHeaderAndBody(rawStr)
        let lowerHdr = hdr.lowercased()
        let lines = max(1, body.components(separatedBy: "\n").count)
        let subtype = lowerHdr.contains("text/html") ? "HTML" : "PLAIN"
        return "(\"TEXT\" \"\(subtype)\" (\"CHARSET\" \"UTF-8\") NIL NIL \"8BIT\" \(byteCount) \(lines))"
    }

    private func evaluateIMAPSearch(args: String, rows: [IMAPEmailRow], isUID: Bool, deletedUIDs: Set<Int64>) -> [Int64] {
        let tokens = parseIMAPTokens(args)
        var matched: [Int64] = []

        for (idx, row) in rows.enumerated() {
            var ok = true
            var i = 0
            var negateNext = false
            var cachedRawStr: String? = nil

            func getRawStr() -> String {
                if let c = cachedRawStr { return c }
                let s = String(decoding: buildRawMessage(for: row), as: UTF8.self)
                cachedRawStr = s
                return s
            }

            while i < tokens.count && ok {
                let tok = tokens[i].uppercased()
                if tok == "CHARSET" {
                    i += 2
                    continue
                }
                if tok == "NOT" {
                    negateNext = !negateNext
                    i += 1
                    continue
                }
                var cond = true
                switch tok {
                case "ALL":
                    cond = true; i += 1
                case "SEEN":
                    cond = row.isRead; i += 1
                case "UNSEEN":
                    cond = !row.isRead; i += 1
                case "FLAGGED":
                    cond = row.isStarred; i += 1
                case "UNFLAGGED":
                    cond = !row.isStarred; i += 1
                case "DELETED":
                    cond = deletedUIDs.contains(row.id); i += 1
                case "UNDELETED":
                    cond = !deletedUIDs.contains(row.id); i += 1
                case "HEADER":
                    if i + 2 < tokens.count {
                        let field = tokens[i + 1]
                        let needle = tokens[i + 2]
                        let extracted = extractHeaderFields(from: getRawStr(), requestedFields: [field], exclude: false)
                        cond = extracted.localizedCaseInsensitiveContains(needle)
                        i += 3
                    } else {
                        i += 1
                    }
                case "SUBJECT":
                    if i + 1 < tokens.count {
                        cond = row.subject.localizedCaseInsensitiveContains(tokens[i + 1])
                        i += 2
                    } else { i += 1 }
                case "FROM":
                    if i + 1 < tokens.count {
                        cond = row.sender.localizedCaseInsensitiveContains(tokens[i + 1])
                        i += 2
                    } else { i += 1 }
                case "TO":
                    if i + 1 < tokens.count {
                        cond = row.recipient.localizedCaseInsensitiveContains(tokens[i + 1])
                        i += 2
                    } else { i += 1 }
                case "TEXT", "BODY":
                    if i + 1 < tokens.count {
                        cond = getRawStr().localizedCaseInsensitiveContains(tokens[i + 1])
                        i += 2
                    } else { i += 1 }
                case "UID":
                    if i + 1 < tokens.count {
                        let allowed = Set(selectSequence(rows: rows, spec: tokens[i + 1], isUID: true).map { $0.1.id })
                        cond = allowed.contains(row.id)
                        i += 2
                    } else { i += 1 }
                default:
                    i += 1
                }
                if negateNext { cond = !cond; negateNext = false }
                if !cond { ok = false }
            }

            if ok {
                matched.append(isUID ? row.id : Int64(idx + 1))
            }
        }
        return matched
    }

    private func isLocalAddress(_ addr: String) -> Bool {
        guard let at = addr.lastIndex(of: "@") else { return false }
        let dom = String(addr[addr.index(after: at)...]).trimmingCharacters(in: CharacterSet(charactersIn: "> \t\r\n")).lowercased()
        return dom == config.mailDomain.lowercased()
    }

    private func extractSMTPAddress(_ raw: String) -> String {
        if let lt = raw.firstIndex(of: "<"), let gt = raw.firstIndex(of: ">"), lt < gt {
            return String(raw[raw.index(after: lt)..<gt]).trimmingCharacters(in: .whitespaces)
        }
        return raw.split(separator: " ").first.map(String.init)?.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t\r\n")) ?? ""
    }

    private func mapIMAPFolder(_ name: String) -> String {
        let cleaned = name.trimmingCharacters(in: CharacterSet(charactersIn: "\" /")).lowercased()
        switch cleaned {
        case "", "inbox": return "inbox"
        case "sent", "sent messages", "sent items": return "sent"
        case "drafts", "draft": return "drafts"
        case "trash", "deleted", "deleted messages", "deleted items": return "trash"
        case "junk", "spam", "junk email", "junk e-mail": return "junk"
        case "archive", "archived", "all mail": return "archive"
        default: return cleaned
        }
    }

    private func parseIMAPTokens(_ raw: String) -> [String] {
        var out: [String] = []
        var cur = ""
        var inQuotes = false
        var sawQuote = false
        var escaped = false
        for ch in raw {
            if escaped { cur.append(ch); escaped = false; continue }
            if ch == "\\" && inQuotes { escaped = true; continue }
            if ch == "\"" { inQuotes.toggle(); sawQuote = true; continue }
            if ch == " " && !inQuotes {
                if !cur.isEmpty || sawQuote { out.append(cur); cur = ""; sawQuote = false }
            } else {
                cur.append(ch)
            }
        }
        if !cur.isEmpty || sawQuote { out.append(cur) }
        return out
    }

    private func selectSequence(rows: [IMAPEmailRow], spec: String, isUID: Bool) -> [(Int, IMAPEmailRow)] {
        let maxNum: Int64 = isUID ? (rows.map(\.id).max() ?? 0) : Int64(rows.count)
        var ranges: [ClosedRange<Int64>] = []
        for part in spec.split(separator: ",") {
            let p = String(part)
            if let colon = p.firstIndex(of: ":") {
                let loStr = String(p[..<colon])
                let hiStr = String(p[p.index(after: colon)...])
                let lo = (loStr == "*") ? maxNum : (Int64(loStr) ?? 1)
                let hi = (hiStr == "*") ? maxNum : (Int64(hiStr) ?? maxNum)
                ranges.append(min(lo, hi)...max(lo, hi))
            } else {
                let v = (p == "*") ? maxNum : (Int64(p) ?? 0)
                if v > 0 { ranges.append(v...v) }
            }
        }
        var out: [(Int, IMAPEmailRow)] = []
        for (idx, row) in rows.enumerated() {
            let key = isUID ? row.id : Int64(idx + 1)
            if ranges.contains(where: { $0.contains(key) }) {
                out.append((idx + 1, row))
            }
        }
        return out
    }

    private func formatIMAPFlags(row: IMAPEmailRow, deletedUIDs: Set<Int64>) -> String {
        var flags: [String] = []
        if row.isRead { flags.append("\\Seen") }
        if row.isStarred { flags.append("\\Flagged") }
        if deletedUIDs.contains(row.id) { flags.append("\\Deleted") }
        return flags.joined(separator: " ")
    }

    private func imapDate(_ sqliteDate: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let dt = f.date(from: sqliteDate) ?? Date()
        let out = DateFormatter()
        out.locale = Locale(identifier: "en_US_POSIX")
        out.timeZone = TimeZone(secondsFromGMT: 0)
        out.dateFormat = "dd-MMM-yyyy HH:mm:ss +0000"
        return out.string(from: dt)
    }

    private func imapQuote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: " ") + "\""
    }

    private func buildIMAPEnvelope(row: IMAPEmailRow) -> String {
        func addrList(_ raw: String) -> String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return "NIL" }
            let parts = trimmed.split(separator: "@", maxSplits: 1).map(String.init)
            let local = parts.first ?? trimmed
            let host = parts.count > 1 ? parts[1] : config.mailDomain
            return "((NIL NIL \(imapQuote(local)) \(imapQuote(host))))"
        }
        let dateStr = imapQuote(imapDate(row.createdAt))
        let subj = imapQuote(row.subject)
        let from = addrList(row.sender)
        let to = addrList(row.recipient)
        let cc = row.cc.isEmpty ? "NIL" : addrList(row.cc)
        let mid = imapQuote(row.messageId.isEmpty ? "<zigvee-\(row.id)@\(config.mailDomain)>" : row.messageId)
        return "(\(dateStr) \(subj) \(from) \(from) \(from) \(to) \(cc) NIL NIL \(mid))"
    }
}
