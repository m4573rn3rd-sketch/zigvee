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
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Zigvee 100% Swift Web Suite Backend (Portal, Webmail, Chat, Tickets, Timeclock, Cloud Drive, Fail2Ban Security)

/// Cross-platform (macOS + Linux + Windows), 100% Swift backend powering the Zigvee Web Suite
/// on top of `BuiltInWebServer` and SQLite (`zigvee.db`).
final class WebSuiteAPI: @unchecked Sendable {
    static let sessionCookieName = "zigvee_suite_session"
    static let sessionTTLSeconds: Double = 30 * 24 * 3600
    static let presenceTimeoutSeconds: Int64 = 30
    static let defaultDriveQuotaBytes: Int64 = 500 * 1024 * 1024
    static let maxAttachmentBytes: Int = 25 * 1024 * 1024

    static let ticketStatuses: Set<String> = ["open", "in_progress", "resolved", "closed"]
    static let ticketPriorities: Set<String> = ["low", "medium", "high", "urgent"]
    static let ticketCategories: Set<String> = ["general", "email", "network", "server", "account", "security"]

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    let databaseURL: URL
    let mailDomain: String
    let attachmentsDir: URL
    let driveDir: URL
    let driveQuotaBytes: Int64

    private let lock = NSLock()
    private var db: OpaquePointer?

    // MARK: - SQLite Value & Row Helpers

    enum SQLVal {
        case null
        case int(Int64)
        case double(Double)
        case text(String)
    }

    struct SQLRow {
        let values: [String: Any]

        func int64(_ key: String, default def: Int64 = 0) -> Int64 {
            if let v = values[key] as? Int64 { return v }
            if let v = values[key] as? Int { return Int64(v) }
            if let v = values[key] as? Double { return Int64(v) }
            if let v = values[key] as? String, let parsed = Int64(v) { return parsed }
            return def
        }

        func optionalInt64(_ key: String) -> Int64? {
            guard let raw = values[key], !(raw is NSNull) else { return nil }
            if let v = raw as? Int64 { return v }
            if let v = raw as? Int { return Int64(v) }
            if let v = raw as? String { return Int64(v) }
            return nil
        }

        func int(_ key: String, default def: Int = 0) -> Int {
            Int(int64(key, default: Int64(def)))
        }

        func string(_ key: String, default def: String = "") -> String {
            if let v = values[key] as? String { return v }
            if let v = values[key] as? Int64 { return String(v) }
            if let v = values[key] as? Double { return String(v) }
            return def
        }

        func bool(_ key: String) -> Bool {
            int64(key) != 0
        }
    }

    struct SessionUser {
        let userId: Int64
        let username: String
        let role: String
        var isAdmin: Bool { role.lowercased() == "admin" || username.lowercased() == "sysadmin" }
    }

    struct MultipartFile {
        let fieldName: String
        let filename: String
        let contentType: String
        let data: Data
    }

    // MARK: - Init & Schema

    init(databaseURL: URL) throws {
        self.databaseURL = databaseURL
        let env = ProcessInfo.processInfo.environment
        let dom = (env["ZIGVEE_MAIL_DOMAIN"] ?? "zigvee.com").trimmingCharacters(in: .whitespacesAndNewlines)
        self.mailDomain = dom.isEmpty ? "zigvee.com" : dom

        let baseDir = databaseURL.deletingLastPathComponent()
        if let raw = env["ZIGVEE_ATTACHMENTS_DIR"], !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.attachmentsDir = URL(fileURLWithPath: raw)
        } else {
            self.attachmentsDir = baseDir.appendingPathComponent("attachments", isDirectory: true)
        }
        if let raw = env["ZIGVEE_DRIVE_DIR"], !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.driveDir = URL(fileURLWithPath: raw)
        } else {
            self.driveDir = baseDir.appendingPathComponent("drive", isDirectory: true)
        }
        if let rawQ = env["ZIGVEE_DRIVE_QUOTA_BYTES"], let q = Int64(rawQ), q > 0 {
            self.driveQuotaBytes = q
        } else {
            self.driveQuotaBytes = Self.defaultDriveQuotaBytes
        }

        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed (\(rc))"
            if let handle { sqlite3_close(handle) }
            throw NSError(domain: "WebSuiteAPI", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }
        self.db = opened
        try initializeSchema()
    }

    deinit {
        close()
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        if let handle = db {
            sqlite3_close(handle)
            db = nil
        }
    }

    private func initializeSchema() throws {
        lock.lock()
        defer { lock.unlock() }
        try execLocked("PRAGMA journal_mode=WAL;")
        try execLocked("PRAGMA busy_timeout=5000;")
        try execLocked("PRAGMA foreign_keys=ON;")

        try execLocked("""
        CREATE TABLE IF NOT EXISTS users (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            username TEXT NOT NULL UNIQUE COLLATE NOCASE,
            password_hash TEXT NOT NULL,
            role TEXT NOT NULL DEFAULT 'user',
            status TEXT NOT NULL DEFAULT 'approved',
            is_online INTEGER NOT NULL DEFAULT 0,
            last_seen_at INTEGER NOT NULL DEFAULT 0,
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
        );
        """)
        ensureColumnLocked(table: "users", column: "role", definition: "TEXT NOT NULL DEFAULT 'user'")
        ensureColumnLocked(table: "users", column: "status", definition: "TEXT NOT NULL DEFAULT 'approved'")
        ensureColumnLocked(table: "users", column: "is_online", definition: "INTEGER NOT NULL DEFAULT 0")
        ensureColumnLocked(table: "users", column: "last_seen_at", definition: "INTEGER NOT NULL DEFAULT 0")

        try execLocked("""
        CREATE TABLE IF NOT EXISTS suite_sessions (
            token TEXT PRIMARY KEY,
            user_id INTEGER NOT NULL,
            username TEXT NOT NULL,
            expires_at REAL NOT NULL,
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
        );
        """)

        try execLocked("""
        CREATE TABLE IF NOT EXISTS emails (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            user_id INTEGER NOT NULL,
            folder TEXT NOT NULL DEFAULT 'inbox',
            prev_folder TEXT NOT NULL DEFAULT '',
            sender TEXT NOT NULL,
            recipient TEXT NOT NULL,
            cc TEXT NOT NULL DEFAULT '',
            subject TEXT NOT NULL DEFAULT '',
            body_text TEXT NOT NULL DEFAULT '',
            body_html TEXT NOT NULL DEFAULT '',
            raw_headers TEXT NOT NULL DEFAULT '',
            raw_rfc822 TEXT NOT NULL DEFAULT '',
            message_id TEXT DEFAULT '',
            is_read INTEGER NOT NULL DEFAULT 0,
            is_starred INTEGER NOT NULL DEFAULT 0,
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
        );
        """)
        ensureColumnLocked(table: "emails", column: "raw_rfc822", definition: "TEXT NOT NULL DEFAULT ''")
        try execLocked("""
        CREATE TABLE IF NOT EXISTS imap_mailboxes (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            user_id INTEGER NOT NULL,
            name TEXT NOT NULL,
            subscribed INTEGER NOT NULL DEFAULT 1,
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            UNIQUE(user_id, name COLLATE NOCASE),
            FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
        );
        """)
        try execLocked("""
        CREATE TABLE IF NOT EXISTS attachments (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            email_id INTEGER NOT NULL,
            filename TEXT NOT NULL,
            content_type TEXT NOT NULL DEFAULT 'application/octet-stream',
            content_id TEXT NOT NULL DEFAULT '',
            size_bytes INTEGER NOT NULL DEFAULT 0,
            stored_name TEXT NOT NULL,
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            FOREIGN KEY (email_id) REFERENCES emails(id) ON DELETE CASCADE
        );
        """)
        ensureColumnLocked(table: "attachments", column: "content_id", definition: "TEXT NOT NULL DEFAULT ''")
        try execLocked("""
        CREATE TABLE IF NOT EXISTS fail2ban_events (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            jail TEXT NOT NULL,
            action TEXT NOT NULL,
            ip TEXT NOT NULL,
            failures INTEGER NOT NULL DEFAULT 0,
            bantime INTEGER NOT NULL DEFAULT 0,
            details TEXT NOT NULL DEFAULT '',
            location TEXT NOT NULL DEFAULT '',
            isp TEXT NOT NULL DEFAULT '',
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
        );
        """)
        try execLocked("""
        CREATE TABLE IF NOT EXISTS geoip_cache (
            ip TEXT PRIMARY KEY,
            location TEXT NOT NULL DEFAULT '',
            country_code TEXT NOT NULL DEFAULT '',
            isp TEXT NOT NULL DEFAULT '',
            looked_up_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
        );
        """)
        try execLocked("""
        CREATE TABLE IF NOT EXISTS teams (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL UNIQUE COLLATE NOCASE,
            description TEXT NOT NULL DEFAULT '',
            created_by INTEGER NOT NULL,
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            FOREIGN KEY (created_by) REFERENCES users(id) ON DELETE CASCADE
        );
        """)
        try execLocked("""
        CREATE TABLE IF NOT EXISTS channels (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            team_id INTEGER,
            name TEXT NOT NULL,
            kind TEXT NOT NULL DEFAULT 'channel',
            dm_key TEXT UNIQUE,
            created_by INTEGER NOT NULL,
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            FOREIGN KEY (team_id) REFERENCES teams(id) ON DELETE CASCADE,
            FOREIGN KEY (created_by) REFERENCES users(id) ON DELETE CASCADE
        );
        """)
        try execLocked("""
        CREATE TABLE IF NOT EXISTS channel_members (
            channel_id INTEGER NOT NULL,
            user_id INTEGER NOT NULL,
            added_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            PRIMARY KEY (channel_id, user_id),
            FOREIGN KEY (channel_id) REFERENCES channels(id) ON DELETE CASCADE,
            FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
        );
        """)
        try execLocked("""
        CREATE TABLE IF NOT EXISTS chat_messages (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            channel_id INTEGER NOT NULL,
            user_id INTEGER NOT NULL,
            body TEXT NOT NULL,
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            FOREIGN KEY (channel_id) REFERENCES channels(id) ON DELETE CASCADE,
            FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
        );
        """)
        try execLocked("""
        CREATE TABLE IF NOT EXISTS tickets (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            title TEXT NOT NULL,
            description TEXT NOT NULL DEFAULT '',
            status TEXT NOT NULL DEFAULT 'open',
            priority TEXT NOT NULL DEFAULT 'medium',
            category TEXT NOT NULL DEFAULT 'general',
            created_by INTEGER NOT NULL,
            assigned_to INTEGER,
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            FOREIGN KEY (created_by) REFERENCES users(id) ON DELETE CASCADE,
            FOREIGN KEY (assigned_to) REFERENCES users(id) ON DELETE SET NULL
        );
        """)
        try execLocked("""
        CREATE TABLE IF NOT EXISTS ticket_comments (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            ticket_id INTEGER NOT NULL,
            user_id INTEGER NOT NULL,
            body TEXT NOT NULL,
            is_internal INTEGER NOT NULL DEFAULT 0,
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            FOREIGN KEY (ticket_id) REFERENCES tickets(id) ON DELETE CASCADE,
            FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
        );
        """)
        try execLocked("""
        CREATE TABLE IF NOT EXISTS time_entries (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            user_id INTEGER NOT NULL,
            clock_in_at INTEGER NOT NULL,
            clock_out_at INTEGER,
            duration_seconds INTEGER NOT NULL DEFAULT 0,
            note TEXT NOT NULL DEFAULT '',
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
        );
        """)
        try execLocked("""
        CREATE TABLE IF NOT EXISTS drive_folders (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            owner_id INTEGER NOT NULL,
            parent_id INTEGER,
            name TEXT NOT NULL,
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            FOREIGN KEY (owner_id) REFERENCES users(id) ON DELETE CASCADE,
            FOREIGN KEY (parent_id) REFERENCES drive_folders(id) ON DELETE CASCADE
        );
        """)
        try execLocked("""
        CREATE TABLE IF NOT EXISTS drive_files (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            owner_id INTEGER NOT NULL,
            folder_id INTEGER,
            filename TEXT NOT NULL,
            content_type TEXT NOT NULL DEFAULT 'application/octet-stream',
            size_bytes INTEGER NOT NULL DEFAULT 0,
            stored_name TEXT NOT NULL,
            is_shared INTEGER NOT NULL DEFAULT 0,
            share_token TEXT UNIQUE,
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            FOREIGN KEY (owner_id) REFERENCES users(id) ON DELETE CASCADE,
            FOREIGN KEY (folder_id) REFERENCES drive_folders(id) ON DELETE CASCADE
        );
        """)

        try execLocked("""
        CREATE TABLE IF NOT EXISTS email_delivery_logs (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            email_id INTEGER,
            user_id INTEGER NOT NULL,
            sender TEXT NOT NULL,
            recipient TEXT NOT NULL,
            subject TEXT NOT NULL DEFAULT '',
            status TEXT NOT NULL,
            detail TEXT NOT NULL DEFAULT '',
            created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
            FOREIGN KEY (email_id) REFERENCES emails(id) ON DELETE SET NULL,
            FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
        );
        """)

        let indexes = [
            "CREATE INDEX IF NOT EXISTS idx_time_entries_user_clock_in ON time_entries(user_id, clock_in_at DESC);",
            "CREATE INDEX IF NOT EXISTS idx_time_entries_open ON time_entries(user_id, clock_out_at);",
            "CREATE INDEX IF NOT EXISTS idx_drive_folders_owner_parent ON drive_folders(owner_id, parent_id, name);",
            "CREATE INDEX IF NOT EXISTS idx_drive_files_owner_folder ON drive_files(owner_id, folder_id, created_at DESC);",
            "CREATE INDEX IF NOT EXISTS idx_drive_files_shared ON drive_files(is_shared, updated_at DESC);",
            "CREATE INDEX IF NOT EXISTS idx_chat_msg_chan ON chat_messages(channel_id, id ASC);",
            "CREATE INDEX IF NOT EXISTS idx_tickets_status_updated ON tickets(status, updated_at DESC);",
            "CREATE INDEX IF NOT EXISTS idx_tickets_created_by ON tickets(created_by, updated_at DESC);",
            "CREATE INDEX IF NOT EXISTS idx_ticket_comments_ticket ON ticket_comments(ticket_id, id ASC);",
            "CREATE INDEX IF NOT EXISTS idx_emails_user_folder ON emails(user_id, folder, created_at DESC);",
            "CREATE INDEX IF NOT EXISTS idx_emails_user_starred ON emails(user_id, is_starred, created_at DESC);",
            "CREATE INDEX IF NOT EXISTS idx_email_delivery_logs_user_created ON email_delivery_logs(user_id, created_at DESC);",
            "CREATE INDEX IF NOT EXISTS idx_attachments_email ON attachments(email_id);",
            "CREATE INDEX IF NOT EXISTS idx_f2b_created ON fail2ban_events(created_at DESC);"
        ]
        for idx in indexes { try execLocked(idx) }
        try initializeDAVSchemaLocked()
    }

    private func ensureColumnLocked(table: String, column: String, definition: String) {
        guard let db else { return }
        var stmt: OpaquePointer?
        var existing: Set<String> = []
        if sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(stmt, 1) {
                    existing.insert(String(cString: cStr).lowercased())
                }
            }
        }
        if !existing.contains(column.lowercased()) {
            try? execLocked("ALTER TABLE \(table) ADD COLUMN \(column) \(definition);")
        }
    }

    func execLocked(_ sql: String) throws {
        guard let db else {
            throw NSError(domain: "WebSuiteAPI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Database closed."])
        }
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errPtr)
        if rc != SQLITE_OK {
            let msg = errPtr.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            if let errPtr { sqlite3_free(errPtr) }
            throw NSError(domain: "WebSuiteAPI", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private func bindValues(_ stmt: OpaquePointer, _ params: [SQLVal]) {
        for (i, val) in params.enumerated() {
            let idx = Int32(i + 1)
            switch val {
            case .null:
                sqlite3_bind_null(stmt, idx)
            case .int(let v):
                sqlite3_bind_int64(stmt, idx, v)
            case .double(let v):
                sqlite3_bind_double(stmt, idx, v)
            case .text(let s):
                sqlite3_bind_text(stmt, idx, s, -1, Self.transient)
            }
        }
    }

    func queryRows(_ sql: String, _ params: [SQLVal] = []) -> [SQLRow] {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindValues(stmt, params)
        let colCount = sqlite3_column_count(stmt)
        var colNames: [String] = []
        colNames.reserveCapacity(Int(colCount))
        for c in 0..<colCount {
            colNames.append(sqlite3_column_name(stmt, c).map { String(cString: $0) } ?? "col\(c)")
        }
        var rows: [SQLRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            var dict: [String: Any] = [:]
            for c in 0..<colCount {
                let name = colNames[Int(c)]
                switch sqlite3_column_type(stmt, c) {
                case SQLITE_INTEGER:
                    dict[name] = sqlite3_column_int64(stmt, c)
                case SQLITE_FLOAT:
                    dict[name] = sqlite3_column_double(stmt, c)
                case SQLITE_TEXT:
                    dict[name] = sqlite3_column_text(stmt, c).map { String(cString: $0) } ?? ""
                default:
                    dict[name] = NSNull()
                }
            }
            rows.append(SQLRow(values: dict))
        }
        return rows
    }

    func queryRow(_ sql: String, _ params: [SQLVal] = []) -> SQLRow? {
        queryRows(sql, params).first
    }

    @discardableResult
    func runSQL(_ sql: String, _ params: [SQLVal] = []) throws -> (lastRowId: Int64, changes: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else {
            throw NSError(domain: "WebSuiteAPI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Database closed."])
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw NSError(domain: "WebSuiteAPI", code: Int(sqlite3_errcode(db)), userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        defer { sqlite3_finalize(stmt) }
        bindValues(stmt, params)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            let code = Int(sqlite3_errcode(db))
            let msg = String(cString: sqlite3_errmsg(db))
            throw NSError(domain: "WebSuiteAPI", code: code, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return (sqlite3_last_insert_rowid(db), Int(sqlite3_changes(db)))
    }

    // MARK: - Main Request Dispatcher (Called by BuiltInWebServer)

    /// Returns `true` if the Web Suite handled the request, `false` to fall through to `BuiltInWebServer`.
    func handle(request req: BuiltInWebServer.ParsedHTTPRequest, fd: Int32, server: BuiltInWebServer) -> Bool {
        let rawTarget = req.target
        let pathOnly = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"
        let method = req.method
        let headOnly = (method == "HEAD")

        // 0. Native CalDAV / CardDAV / .well-known discovery
        if handleDAVRequest(req, fd: fd, server: server, pathOnly: pathOnly) {
            return true
        }

        // 1. Health & portal shortcuts
        if pathOnly == "/health" && (method == "GET" || headOnly) {
            server.sendJSON(fd: fd, status: 200, reason: "OK", object: ["status": "ok"], extraHeaders: ["Cache-Control": "no-store"])
            return true
        }
        if pathOnly == "/portal" && (method == "GET" || headOnly) {
            sendRedirect(fd: fd, server: server, location: "/portal.html")
            return true
        }
        if pathOnly == "/favicon.ico" && (method == "GET" || headOnly) {
            if case .file(let icoURL) = server.resolveRequestPath("/img/favicon.ico"),
               let data = try? Data(contentsOf: icoURL) {
                server.sendResponse(fd: fd, status: 200, reason: "OK", contentType: "image/x-icon", extraHeaders: ["Cache-Control": "public, max-age=86400"], body: data, headOnly: headOnly)
                return true
            }
            return false
        }

        // 2. Public Cloud Drive Share Download: GET /share/<token>
        if pathOnly.hasPrefix("/share/") && (method == "GET" || headOnly) {
            let token = String(pathOnly.dropFirst("/share/".count))
            handlePublicShare(fd: fd, server: server, token: token, headOnly: headOnly)
            return true
        }

        // 3. Auth-guarded /users/* pages
        if pathOnly == "/users" || pathOnly == "/users/" || pathOnly.hasPrefix("/users/") {
            if method != "GET" && !headOnly { return false }
            handleUsersPage(fd: fd, req: req, server: server, pathOnly: pathOnly, headOnly: headOnly)
            return true
        }

        // 4. Suite REST API routes under /api/* (preserving existing /api/auth/*, /api/data/*, /api/collections)
        guard pathOnly.hasPrefix("/api/") else { return false }
        if pathOnly.hasPrefix("/api/auth/") || pathOnly == "/api/data" || pathOnly.hasPrefix("/api/data/") || pathOnly == "/api/collections" {
            return false
        }

        return dispatchAPI(fd: fd, req: req, server: server, pathOnly: pathOnly)
    }

    // MARK: - Page Guards & Public Share

    private func handleUsersPage(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, pathOnly: String, headOnly: Bool) {
        guard let session = currentSession(req) else {
            sendRedirect(fd: fd, server: server, location: "/portal.html")
            return
        }
        if pathOnly == "/users" || pathOnly == "/users/" || pathOnly == "/users/home.html" {
            if session.isAdmin {
                sendRedirect(fd: fd, server: server, location: "/users/sysadmin.html")
                return
            }
            serveStaticUserFile(fd: fd, server: server, target: "/users/home.html", headOnly: headOnly)
            return
        }
        if pathOnly == "/users/sysadmin.html" || pathOnly == "/users/security.html" {
            guard session.isAdmin else {
                server.sendJSON(fd: fd, status: 403, reason: "Forbidden", object: ["ok": false, "error": "Admin access required."], extraHeaders: ["Cache-Control": "no-store"])
                return
            }
            serveStaticUserFile(fd: fd, server: server, target: pathOnly, headOnly: headOnly)
            return
        }
        serveStaticUserFile(fd: fd, server: server, target: pathOnly, headOnly: headOnly)
    }

    private func serveStaticUserFile(fd: Int32, server: BuiltInWebServer, target: String, headOnly: Bool) {
        switch server.resolveRequestPath(target) {
        case .file(let url):
            if let data = try? Data(contentsOf: url) {
                server.sendResponse(fd: fd, status: 200, reason: "OK", contentType: BuiltInWebServer.mimeType(for: url), extraHeaders: ["Cache-Control": "no-store"], body: data, headOnly: headOnly)
            } else {
                server.sendJSON(fd: fd, status: 500, reason: "Internal Server Error", object: ["ok": false, "error": "Unable to read page."], extraHeaders: [:])
            }
        case .forbidden:
            server.sendJSON(fd: fd, status: 403, reason: "Forbidden", object: ["ok": false, "error": "Forbidden."], extraHeaders: [:])
        case .notFound:
            server.sendJSON(fd: fd, status: 404, reason: "Not Found", object: ["ok": false, "error": "Page not found."], extraHeaders: [:])
        }
    }

    private func handlePublicShare(fd: Int32, server: BuiltInWebServer, token: String, headOnly: Bool) {
        let cleanTok = (token.removingPercentEncoding ?? token).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTok.isEmpty, !cleanTok.contains("/") else {
            server.sendJSON(fd: fd, status: 404, reason: "Not Found", object: ["ok": false, "error": "Share link not found."], extraHeaders: [:])
            return
        }
        guard let row = queryRow("SELECT * FROM drive_files WHERE share_token = ? AND is_shared = 1", [.text(cleanTok)]) else {
            server.sendJSON(fd: fd, status: 404, reason: "Not Found", object: ["ok": false, "error": "Shared file not found or link revoked."], extraHeaders: [:])
            return
        }
        let fileURL = driveDir.appendingPathComponent(row.string("stored_name"))
        guard let data = try? Data(contentsOf: fileURL) else {
            server.sendJSON(fd: fd, status: 404, reason: "Not Found", object: ["ok": false, "error": "File is missing from storage."], extraHeaders: [:])
            return
        }
        let ctype = row.string("content_type", default: "application/octet-stream")
        let safeName = row.string("filename", default: "download.bin").replacingOccurrences(of: "\"", with: "")
        server.sendResponse(
            fd: fd,
            status: 200,
            reason: "OK",
            contentType: ctype.isEmpty ? "application/octet-stream" : ctype,
            extraHeaders: [
                "Content-Disposition": "attachment; filename=\"\(safeName)\"",
                "Cache-Control": "no-store"
            ],
            body: data,
            headOnly: headOnly
        )
    }

    // MARK: - API Route Table

    private func dispatchAPI(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, pathOnly: String) -> Bool {
        let method = req.method
        let segs = pathOnly.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard segs.count >= 2 && segs[0] == "api" else { return false }

        switch segs[1] {
        // Auth & Session
        case "register":
            if method == "POST" { apiRegister(fd: fd, req: req, server: server); return true }
        case "login":
            if method == "POST" { apiLogin(fd: fd, req: req, server: server); return true }
        case "logout":
            if method == "POST" { apiLogout(fd: fd, req: req, server: server); return true }
        case "me":
            if method == "GET" { apiMe(fd: fd, req: req, server: server); return true }

        // Admin (Users, Teams, Channels)
        case "admin":
            return dispatchAdmin(fd: fd, req: req, server: server, segs: segs)

        // Realtime Chat & Presence
        case "chat":
            return dispatchChat(fd: fd, req: req, server: server, segs: segs)

        // Fail2Ban Security Dashboard
        case "security":
            if segs.count == 3 && segs[2] == "fail2ban" && method == "GET" {
                apiFail2Ban(fd: fd, req: req, server: server)
                return true
            }

        // Webmail & Attachments
        case "emails":
            return dispatchEmails(fd: fd, req: req, server: server, segs: segs)
        case "attachments":
            if segs.count == 3, let attId = Int64(segs[2]) {
                if method == "GET" { apiDownloadAttachment(fd: fd, req: req, server: server, attId: attId); return true }
                if method == "DELETE" { apiDeleteAttachment(fd: fd, req: req, server: server, attId: attId); return true }
            }

        // Support Tickets
        case "tickets":
            return dispatchTickets(fd: fd, req: req, server: server, segs: segs)

        // Time Clock
        case "timeclock":
            return dispatchTimeclock(fd: fd, req: req, server: server, segs: segs)

        // Cloud Drive
        case "drive":
            return dispatchDrive(fd: fd, req: req, server: server, segs: segs)

        // Calendar & Reminders (CalDAV-backed)
        case "calendar":
            return dispatchCalendarAPI(fd: fd, req: req, server: server, segs: segs)

        // Contacts (CardDAV-backed)
        case "contacts":
            return dispatchContactsAPI(fd: fd, req: req, server: server, segs: segs)

        // Apple One-Tap Configuration Profile (.mobileconfig)
        case "apple":
            if segs.count == 3 && segs[2] == "mobileconfig" && (method == "GET" || method == "HEAD") {
                apiAppleMobileConfig(fd: fd, req: req, server: server)
                return true
            }

        default:
            return false
        }

        sendErr(fd: fd, server: server, status: 405, reason: "Method Not Allowed", message: "Method \(method) not allowed on \(pathOnly).")
        return true
    }

    // MARK: - Auth & Session Endpoints

    private func apiRegister(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        let data = parseJSONOrForm(req)
        let username = ((data["username"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let password = (data["password"] as? String) ?? ""

        guard Self.matchesRegex(username, pattern: "^[a-zA-Z0-9._-]{3,32}$") else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Username must be 3-32 characters (letters, numbers, ., _, -).")
            return
        }
        guard password.count >= 6 else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Password must be at least 6 characters.")
            return
        }

        let isAdmin = username.lowercased() == "sysadmin"
        let initialStatus = isAdmin ? "approved" : "pending"
        let role = isAdmin ? "admin" : "user"
        let hash = ZigveeCrypto.hashPassword(password)

        let userId: Int64
        do {
            let res = try runSQL(
                "INSERT INTO users (username, password_hash, role, status, created_at) VALUES (?, ?, ?, ?, CURRENT_TIMESTAMP)",
                [.text(username), .text(hash), .text(role), .text(initialStatus)]
            )
            userId = res.lastRowId
        } catch {
            sendErr(fd: fd, server: server, status: 409, reason: "Conflict", message: "That username is already taken.")
            return
        }

        if initialStatus != "approved" {
            sendOK(fd: fd, server: server, status: 201, reason: "Created", payload: [
                "ok": true,
                "pending": true,
                "username": username,
                "message": "Account created! Please wait for sysadmin approval before signing in."
            ])
            return
        }

        let token = createSession(userId: userId, username: username)
        touchUserOnline(userId: userId)
        let target = isAdmin ? "/users/sysadmin.html" : "/users/home.html"
        sendOK(fd: fd, server: server, status: 201, reason: "Created", payload: [
            "ok": true,
            "username": username,
            "redirect": target
        ], extraHeaders: ["Set-Cookie": makeSessionCookie(token: token)])
    }

    private func apiLogin(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        let data = parseJSONOrForm(req)
        let username = ((data["username"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let password = (data["password"] as? String) ?? ""

        guard !username.isEmpty && !password.isEmpty else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Please enter your username and password.")
            return
        }

        guard let row = queryRow("SELECT id, username, password_hash, role, status FROM users WHERE username = ? COLLATE NOCASE", [.text(username)]),
              ZigveeCrypto.verifyPassword(password, storedHash: row.string("password_hash")) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Invalid username or password.")
            return
        }

        let status = row.string("status", default: "approved")
        if status == "pending" {
            sendErr(fd: fd, server: server, status: 403, reason: "Forbidden", message: "Your account is pending sysadmin approval.")
            return
        }
        if status == "denied" {
            sendErr(fd: fd, server: server, status: 403, reason: "Forbidden", message: "Your account request was denied by sysadmin.")
            return
        }

        let uid = row.int64("id")
        let uname = row.string("username")
        let isAdmin = row.string("role").lowercased() == "admin" || uname.lowercased() == "sysadmin"
        let token = createSession(userId: uid, username: uname)
        touchUserOnline(userId: uid)
        let target = isAdmin ? "/users/sysadmin.html" : "/users/home.html"
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "ok": true,
            "username": uname,
            "redirect": target
        ], extraHeaders: ["Set-Cookie": makeSessionCookie(token: token)])
    }

    private func apiLogout(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        if let token = extractSessionToken(req) {
            if let sess = lookupSession(token: token) {
                setUserOffline(userId: sess.userId)
            }
            _ = try? runSQL("DELETE FROM suite_sessions WHERE token = ?", [.text(token)])
        }
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "ok": true,
            "redirect": "/portal.html"
        ], extraHeaders: ["Set-Cookie": clearSessionCookie()])
    }

    private func apiMe(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            server.sendJSON(fd: fd, status: 401, reason: "Unauthorized", object: ["authenticated": false], extraHeaders: ["Cache-Control": "no-store"])
            return
        }
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "authenticated": true,
            "username": sess.username,
            "email": "\(sess.username)@\(mailDomain)",
            "is_admin": sess.isAdmin
        ])
    }

    // MARK: - Admin Endpoints (Users, Teams, Channels)

    private func dispatchAdmin(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, segs: [String]) -> Bool {
        let method = req.method
        guard segs.count >= 3 else { return false }

        switch segs[2] {
        case "users":
            if segs.count == 3 && method == "GET" { apiAdminListUsers(fd: fd, req: req, server: server); return true }
            if segs.count == 4, let targetId = Int64(segs[3]), method == "DELETE" {
                apiAdminDeleteUser(fd: fd, req: req, server: server, targetId: targetId); return true
            }
            if segs.count == 5, let targetId = Int64(segs[3]), method == "POST" {
                apiAdminDecideUser(fd: fd, req: req, server: server, targetId: targetId, decision: segs[4]); return true
            }
        case "teams":
            if segs.count == 3 && method == "GET" { apiAdminListTeams(fd: fd, req: req, server: server); return true }
            if segs.count == 3 && method == "POST" { apiAdminCreateTeam(fd: fd, req: req, server: server); return true }
            if segs.count == 4, let teamId = Int64(segs[3]), method == "DELETE" {
                apiAdminDeleteTeam(fd: fd, req: req, server: server, teamId: teamId); return true
            }
            if segs.count == 5, let teamId = Int64(segs[3]), segs[4] == "channels", method == "POST" {
                apiAdminCreateChannel(fd: fd, req: req, server: server, teamId: teamId); return true
            }
        case "channels":
            if segs.count == 4, let chanId = Int64(segs[3]), method == "DELETE" {
                apiAdminDeleteChannel(fd: fd, req: req, server: server, channelId: chanId); return true
            }
            if segs.count == 5, let chanId = Int64(segs[3]), segs[4] == "members", method == "POST" {
                apiAdminAddChannelMember(fd: fd, req: req, server: server, channelId: chanId); return true
            }
            if segs.count == 6, let chanId = Int64(segs[3]), segs[4] == "members", let targetUid = Int64(segs[5]), method == "DELETE" {
                apiAdminRemoveChannelMember(fd: fd, req: req, server: server, channelId: chanId, targetUid: targetUid); return true
            }
        default:
            return false
        }
        return false
    }

    private func requireAdmin(_ req: BuiltInWebServer.ParsedHTTPRequest, fd: Int32, server: BuiltInWebServer) -> SessionUser? {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized")
            return nil
        }
        guard sess.isAdmin else {
            sendErr(fd: fd, server: server, status: 403, reason: "Forbidden", message: "Admin access required.")
            return nil
        }
        return sess
    }

    private func apiAdminListUsers(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard requireAdmin(req, fd: fd, server: server) != nil else { return }
        let rows = queryRows("""
            SELECT id, username, role, status, created_at
            FROM users
            ORDER BY CASE status WHEN 'pending' THEN 0 WHEN 'approved' THEN 1 ELSE 2 END, id DESC
            """)
        var counts: [String: Int] = ["pending": 0, "approved": 0, "denied": 0, "total": rows.count]
        var users: [[String: Any]] = []
        for r in rows {
            let st = r.string("status", default: "approved")
            counts[st] = (counts[st] ?? 0) + 1
            let uname = r.string("username")
            let isAdmin = r.string("role").lowercased() == "admin" || uname.lowercased() == "sysadmin"
            users.append([
                "id": r.int64("id"),
                "username": uname,
                "email": "\(uname)@\(mailDomain)",
                "status": st,
                "is_admin": isAdmin,
                "created_at": r.string("created_at")
            ])
        }
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true, "counts": counts, "users": users])
    }

    private func apiAdminDecideUser(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, targetId: Int64, decision: String) {
        guard let sess = requireAdmin(req, fd: fd, server: server) else { return }
        let dec = decision.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard dec == "approve" || dec == "deny" else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Invalid action.")
            return
        }
        guard let row = queryRow("SELECT id, username, role, status FROM users WHERE id = ?", [.int(targetId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "User not found.")
            return
        }
        let uname = row.string("username")
        let targetIsAdmin = row.string("role").lowercased() == "admin" || uname.lowercased() == "sysadmin"
        guard !targetIsAdmin && targetId != sess.userId else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Cannot modify admin status.")
            return
        }
        let newStatus = (dec == "approve") ? "approved" : "denied"
        _ = try? runSQL("UPDATE users SET status = ? WHERE id = ?", [.text(newStatus), .int(targetId)])
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "ok": true, "id": targetId, "username": uname, "status": newStatus
        ])
    }

    private func apiAdminDeleteUser(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, targetId: Int64) {
        guard let sess = requireAdmin(req, fd: fd, server: server) else { return }
        guard let row = queryRow("SELECT id, username, role FROM users WHERE id = ?", [.int(targetId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "User not found.")
            return
        }
        let uname = row.string("username")
        let targetIsAdmin = row.string("role").lowercased() == "admin" || uname.lowercased() == "sysadmin"
        guard !targetIsAdmin && targetId != sess.userId else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Cannot delete an admin account.")
            return
        }
        let attRows = queryRows("SELECT a.stored_name FROM attachments a JOIN emails e ON e.id = a.email_id WHERE e.user_id = ?", [.int(targetId)])
        let driveRows = queryRows("SELECT stored_name FROM drive_files WHERE owner_id = ?", [.int(targetId)])
        _ = try? runSQL("DELETE FROM users WHERE id = ?", [.int(targetId)])
        unlinkFiles(in: attachmentsDir, names: attRows.map { $0.string("stored_name") })
        unlinkFiles(in: driveDir, names: driveRows.map { $0.string("stored_name") })
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true, "deleted": true])
    }

    private func apiAdminListTeams(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard requireAdmin(req, fd: fd, server: server) != nil else { return }
        let nowTs = Int64(Date().timeIntervalSince1970)
        let teamRows = queryRows("SELECT id, name, description, created_at FROM teams ORDER BY name ASC")
        let chanRows = queryRows("SELECT id, team_id, name, created_at FROM channels WHERE kind = 'channel' ORDER BY id ASC")
        let memberRows = queryRows("""
            SELECT cm.channel_id, u.id AS user_id, u.username, u.is_online, u.last_seen_at
            FROM channel_members cm
            JOIN users u ON u.id = cm.user_id
            WHERE u.status = 'approved'
            ORDER BY u.username ASC
            """)
        let approvedRows = queryRows("SELECT id, username, is_online, last_seen_at FROM users WHERE status = 'approved' ORDER BY username ASC")

        var membersByChan: [Int64: [[String: Any]]] = [:]
        for m in memberRows {
            let cid = m.int64("channel_id")
            membersByChan[cid, default: []].append([
                "id": m.int64("user_id"),
                "username": m.string("username"),
                "online": computeOnline(m.bool("is_online"), m.int64("last_seen_at"), nowTs: nowTs)
            ])
        }

        var chansByTeam: [Int64: [[String: Any]]] = [:]
        for c in chanRows {
            let tid = c.int64("team_id")
            let cid = c.int64("id")
            chansByTeam[tid, default: []].append([
                "id": cid,
                "name": c.string("name"),
                "members": membersByChan[cid] ?? [],
                "created_at": c.string("created_at")
            ])
        }

        let teams: [[String: Any]] = teamRows.map { t in
            let tid = t.int64("id")
            return [
                "id": tid,
                "name": t.string("name"),
                "description": t.string("description"),
                "channels": chansByTeam[tid] ?? [],
                "created_at": t.string("created_at")
            ]
        }
        let approvedUsers: [[String: Any]] = approvedRows.map { u in
            let uname = u.string("username")
            return [
                "id": u.int64("id"),
                "username": uname,
                "email": "\(uname)@\(mailDomain)",
                "online": computeOnline(u.bool("is_online"), u.int64("last_seen_at"), nowTs: nowTs)
            ]
        }
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "ok": true, "teams": teams, "approved_users": approvedUsers
        ])
    }

    private func apiAdminCreateTeam(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = requireAdmin(req, fd: fd, server: server) else { return }
        let data = parseJSONOrForm(req)
        let name = ((data["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let description = String(((data["description"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        guard name.count >= 2 && name.count <= 40 else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Team name must be 2 to 40 characters.")
            return
        }
        do {
            let tRes = try runSQL("INSERT INTO teams (name, description, created_by) VALUES (?, ?, ?)", [.text(name), .text(description), .int(sess.userId)])
            let teamId = tRes.lastRowId
            let cRes = try runSQL("INSERT INTO channels (team_id, name, kind, created_by) VALUES (?, 'general', 'channel', ?)", [.int(teamId), .int(sess.userId)])
            _ = try? runSQL("INSERT OR IGNORE INTO channel_members (channel_id, user_id) VALUES (?, ?)", [.int(cRes.lastRowId), .int(sess.userId)])
            sendOK(fd: fd, server: server, status: 201, reason: "Created", payload: [
                "ok": true,
                "team": [
                    "id": teamId,
                    "name": name,
                    "description": description,
                    "default_channel_id": cRes.lastRowId
                ]
            ])
        } catch {
            sendErr(fd: fd, server: server, status: 409, reason: "Conflict", message: "A team with that name already exists.")
        }
    }

    private func apiAdminDeleteTeam(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, teamId: Int64) {
        guard requireAdmin(req, fd: fd, server: server) != nil else { return }
        let res = (try? runSQL("DELETE FROM teams WHERE id = ?", [.int(teamId)]))?.changes ?? 0
        guard res > 0 else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Team not found.")
            return
        }
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true, "deleted": true])
    }

    private func apiAdminCreateChannel(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, teamId: Int64) {
        guard let sess = requireAdmin(req, fd: fd, server: server) else { return }
        guard queryRow("SELECT id FROM teams WHERE id = ?", [.int(teamId)]) != nil else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Team not found.")
            return
        }
        let data = parseJSONOrForm(req)
        let slug = Self.slugifyChannel((data["name"] as? String) ?? "")
        guard Self.matchesRegex(slug, pattern: "^[a-z0-9][a-z0-9_-]{0,31}$") else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Channel name must be 1-32 lowercase letters, numbers, - or _.")
            return
        }
        if queryRow("SELECT id FROM channels WHERE team_id = ? AND lower(name) = lower(?) AND kind = 'channel'", [.int(teamId), .text(slug)]) != nil {
            sendErr(fd: fd, server: server, status: 409, reason: "Conflict", message: "That channel already exists in this team.")
            return
        }
        do {
            let res = try runSQL("INSERT INTO channels (team_id, name, kind, created_by) VALUES (?, ?, 'channel', ?)", [.int(teamId), .text(slug), .int(sess.userId)])
            _ = try? runSQL("INSERT OR IGNORE INTO channel_members (channel_id, user_id) VALUES (?, ?)", [.int(res.lastRowId), .int(sess.userId)])
            sendOK(fd: fd, server: server, status: 201, reason: "Created", payload: [
                "ok": true,
                "channel": ["id": res.lastRowId, "team_id": teamId, "name": slug]
            ])
        } catch {
            sendErr(fd: fd, server: server, status: 500, reason: "Internal Server Error", message: error.localizedDescription)
        }
    }

    private func apiAdminDeleteChannel(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, channelId: Int64) {
        guard requireAdmin(req, fd: fd, server: server) != nil else { return }
        let changes = (try? runSQL("DELETE FROM channels WHERE id = ? AND kind = 'channel'", [.int(channelId)]))?.changes ?? 0
        guard changes > 0 else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Channel not found.")
            return
        }
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true, "deleted": true])
    }

    private func apiAdminAddChannelMember(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, channelId: Int64) {
        guard requireAdmin(req, fd: fd, server: server) != nil else { return }
        let data = parseJSONOrForm(req)
        guard let targetUid = Self.extractInt64(data["user_id"]) else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Invalid user_id.")
            return
        }
        guard queryRow("SELECT id FROM channels WHERE id = ? AND kind = 'channel'", [.int(channelId)]) != nil else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Channel not found.")
            return
        }
        guard let u = queryRow("SELECT id, username FROM users WHERE id = ? AND status = 'approved'", [.int(targetUid)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Approved user not found.")
            return
        }
        _ = try? runSQL("INSERT OR IGNORE INTO channel_members (channel_id, user_id) VALUES (?, ?)", [.int(channelId), .int(targetUid)])
        sendOK(fd: fd, server: server, status: 201, reason: "Created", payload: [
            "ok": true,
            "channel_id": channelId,
            "user_id": u.int64("id"),
            "username": u.string("username")
        ])
    }

    private func apiAdminRemoveChannelMember(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, channelId: Int64, targetUid: Int64) {
        guard requireAdmin(req, fd: fd, server: server) != nil else { return }
        _ = try? runSQL("DELETE FROM channel_members WHERE channel_id = ? AND user_id = ?", [.int(channelId), .int(targetUid)])
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true])
    }

    // MARK: - Realtime Chat & Presence Endpoints

    private func dispatchChat(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, segs: [String]) -> Bool {
        guard segs.count == 3 else { return false }
        let method = req.method
        switch (segs[2], method) {
        case ("heartbeat", "POST"): apiChatHeartbeat(fd: fd, req: req, server: server); return true
        case ("offline", "POST"): apiChatOffline(fd: fd, req: req, server: server); return true
        case ("bootstrap", "GET"): apiChatBootstrap(fd: fd, req: req, server: server); return true
        case ("dm", "POST"): apiChatOpenDM(fd: fd, req: req, server: server); return true
        case ("messages", "GET"): apiChatListMessages(fd: fd, req: req, server: server); return true
        case ("messages", "POST"): apiChatSendMessage(fd: fd, req: req, server: server); return true
        case ("stream", "GET"): apiChatStream(fd: fd, req: req, server: server); return true
        default: return false
        }
    }

    private func apiChatHeartbeat(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        touchUserOnline(userId: sess.userId)
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true, "online": true])
    }

    private func apiChatOffline(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        if let sess = currentSession(req) {
            setUserOffline(userId: sess.userId)
        }
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true, "online": false])
    }

    private func apiChatBootstrap(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        touchUserOnline(userId: sess.userId)
        let nowTs = Int64(Date().timeIntervalSince1970)

        let chanRows: [SQLRow]
        if sess.isAdmin {
            chanRows = queryRows("""
                SELECT c.id, c.name, c.team_id, t.name AS team_name, t.description AS team_desc
                FROM channels c
                JOIN teams t ON t.id = c.team_id
                WHERE c.kind = 'channel'
                ORDER BY t.name ASC, c.id ASC
                """)
        } else {
            chanRows = queryRows("""
                SELECT c.id, c.name, c.team_id, t.name AS team_name, t.description AS team_desc
                FROM channels c
                JOIN teams t ON t.id = c.team_id
                JOIN channel_members cm ON cm.channel_id = c.id
                WHERE c.kind = 'channel' AND cm.user_id = ?
                ORDER BY t.name ASC, c.id ASC
                """, [.int(sess.userId)])
        }

        var teamOrder: [Int64] = []
        var teamsMap: [Int64: [String: Any]] = [:]
        var teamChans: [Int64: [[String: Any]]] = [:]
        for c in chanRows {
            let tid = c.int64("team_id")
            if teamsMap[tid] == nil {
                teamOrder.append(tid)
                teamsMap[tid] = [
                    "id": tid,
                    "name": c.string("team_name"),
                    "description": c.string("team_desc")
                ]
            }
            teamChans[tid, default: []].append([
                "id": c.int64("id"),
                "name": c.string("name"),
                "kind": "channel",
                "team_id": tid
            ])
        }
        let teams: [[String: Any]] = teamOrder.compactMap { tid in
            guard var t = teamsMap[tid] else { return nil }
            t["channels"] = teamChans[tid] ?? []
            return t
        }

        let dmRows = queryRows("""
            SELECT c.id, u.id AS peer_id, u.username AS peer_username, u.is_online, u.last_seen_at,
                   (SELECT MAX(id) FROM chat_messages m WHERE m.channel_id = c.id) AS last_msg_id
            FROM channels c
            JOIN channel_members cm_me ON cm_me.channel_id = c.id AND cm_me.user_id = ?
            JOIN channel_members cm_other ON cm_other.channel_id = c.id AND cm_other.user_id != ?
            JOIN users u ON u.id = cm_other.user_id
            WHERE c.kind = 'dm' AND u.status = 'approved'
            ORDER BY COALESCE(last_msg_id, 0) DESC, u.username ASC
            """, [.int(sess.userId), .int(sess.userId)])

        let dms: [[String: Any]] = dmRows.map { r in
            [
                "id": r.int64("id"),
                "kind": "dm",
                "peer_id": r.int64("peer_id"),
                "peer_username": r.string("peer_username"),
                "online": computeOnline(r.bool("is_online"), r.int64("last_seen_at"), nowTs: nowTs)
            ]
        }

        let userRows = queryRows("SELECT id, username, is_online, last_seen_at FROM users WHERE status = 'approved' ORDER BY username ASC")
        let users: [[String: Any]] = userRows.map { u in
            let uname = u.string("username")
            return [
                "id": u.int64("id"),
                "username": uname,
                "email": "\(uname)@\(mailDomain)",
                "online": computeOnline(u.bool("is_online"), u.int64("last_seen_at"), nowTs: nowTs),
                "is_me": u.int64("id") == sess.userId
            ]
        }

        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "ok": true,
            "me": [
                "id": sess.userId,
                "username": sess.username,
                "email": "\(sess.username)@\(mailDomain)",
                "is_admin": sess.isAdmin,
                "online": true
            ],
            "teams": teams,
            "dms": dms,
            "users": users
        ])
    }

    private func apiChatOpenDM(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        let data = parseJSONOrForm(req)
        guard let peerId = Self.extractInt64(data["user_id"]) else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Invalid user_id."); return
        }
        guard peerId != sess.userId else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Cannot start a DM with yourself."); return
        }
        guard let peer = queryRow("SELECT id, username, is_online, last_seen_at FROM users WHERE id = ? AND status = 'approved'", [.int(peerId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "User not found."); return
        }
        let lo = min(sess.userId, peerId)
        let hi = max(sess.userId, peerId)
        let dmKey = "dm:\(lo):\(hi)"

        let chanId: Int64
        if let existing = queryRow("SELECT id FROM channels WHERE dm_key = ?", [.text(dmKey)]) {
            chanId = existing.int64("id")
        } else {
            let res = try? runSQL("INSERT INTO channels (team_id, name, kind, dm_key, created_by) VALUES (NULL, ?, 'dm', ?, ?)", [.text(dmKey), .text(dmKey), .int(sess.userId)])
            chanId = res?.lastRowId ?? (queryRow("SELECT id FROM channels WHERE dm_key = ?", [.text(dmKey)])?.int64("id") ?? 0)
        }
        _ = try? runSQL("INSERT OR IGNORE INTO channel_members (channel_id, user_id) VALUES (?, ?)", [.int(chanId), .int(sess.userId)])
        _ = try? runSQL("INSERT OR IGNORE INTO channel_members (channel_id, user_id) VALUES (?, ?)", [.int(chanId), .int(peerId)])

        let nowTs = Int64(Date().timeIntervalSince1970)
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "ok": true,
            "channel": [
                "id": chanId,
                "kind": "dm",
                "peer_id": peer.int64("id"),
                "peer_username": peer.string("username"),
                "online": computeOnline(peer.bool("is_online"), peer.int64("last_seen_at"), nowTs: nowTs)
            ]
        ])
    }

    private func userCanAccessChannel(userId: Int64, isAdmin: Bool, channelId: Int64) -> Bool {
        guard let c = queryRow("SELECT id, kind FROM channels WHERE id = ?", [.int(channelId)]) else { return false }
        if isAdmin && c.string("kind") == "channel" { return true }
        return queryRow("SELECT 1 FROM channel_members WHERE channel_id = ? AND user_id = ?", [.int(channelId), .int(userId)]) != nil
    }

    private func apiChatListMessages(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        let qp = parseQueryParams(req.target)
        guard let channelId = Int64(qp["channel_id"] ?? "") else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Invalid channel_id."); return
        }
        let afterId = Int64(qp["after_id"] ?? "") ?? 0
        guard userCanAccessChannel(userId: sess.userId, isAdmin: sess.isAdmin, channelId: channelId) else {
            sendErr(fd: fd, server: server, status: 403, reason: "Forbidden", message: "You do not have access to this channel."); return
        }

        let rows: [SQLRow]
        if afterId > 0 {
            rows = queryRows("""
                SELECT m.id, m.channel_id, m.user_id, u.username, m.body, m.created_at
                FROM chat_messages m JOIN users u ON u.id = m.user_id
                WHERE m.channel_id = ? AND m.id > ?
                ORDER BY m.id ASC LIMIT 200
                """, [.int(channelId), .int(afterId)])
        } else {
            let desc = queryRows("""
                SELECT m.id, m.channel_id, m.user_id, u.username, m.body, m.created_at
                FROM chat_messages m JOIN users u ON u.id = m.user_id
                WHERE m.channel_id = ?
                ORDER BY m.id DESC LIMIT 100
                """, [.int(channelId)])
            rows = Array(desc.reversed())
        }

        let memRows = queryRows("""
            SELECT u.id, u.username, u.is_online, u.last_seen_at
            FROM channel_members cm JOIN users u ON u.id = cm.user_id
            WHERE cm.channel_id = ? AND u.status = 'approved'
            ORDER BY u.username ASC
            """, [.int(channelId)])
        let nowTs = Int64(Date().timeIntervalSince1970)

        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "ok": true,
            "channel_id": channelId,
            "members": memRows.map { m in
                ["id": m.int64("id"), "username": m.string("username"), "online": computeOnline(m.bool("is_online"), m.int64("last_seen_at"), nowTs: nowTs)] as [String: Any]
            },
            "messages": rows.map { r in
                [
                    "id": r.int64("id"),
                    "channel_id": r.int64("channel_id"),
                    "user_id": r.int64("user_id"),
                    "username": r.string("username"),
                    "body": r.string("body"),
                    "created_at": r.string("created_at")
                ] as [String: Any]
            }
        ])
    }

    private func apiChatSendMessage(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        let data = parseJSONOrForm(req)
        guard let channelId = Self.extractInt64(data["channel_id"]) else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Invalid channel_id."); return
        }
        let body = ((data["body"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty && body.count <= 4000 else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Message must be 1 to 4000 characters."); return
        }
        guard userCanAccessChannel(userId: sess.userId, isAdmin: sess.isAdmin, channelId: channelId) else {
            sendErr(fd: fd, server: server, status: 403, reason: "Forbidden", message: "You do not have access to this channel."); return
        }

        touchUserOnline(userId: sess.userId)
        guard let res = try? runSQL("INSERT INTO chat_messages (channel_id, user_id, body) VALUES (?, ?, ?)", [.int(channelId), .int(sess.userId), .text(body)]),
              let r = queryRow("""
                  SELECT m.id, m.channel_id, m.user_id, u.username, m.body, m.created_at
                  FROM chat_messages m JOIN users u ON u.id = m.user_id WHERE m.id = ?
                  """, [.int(res.lastRowId)]) else {
            sendErr(fd: fd, server: server, status: 500, reason: "Internal Server Error", message: "Failed to save message."); return
        }

        sendOK(fd: fd, server: server, status: 201, reason: "Created", payload: [
            "ok": true,
            "message": [
                "id": r.int64("id"),
                "channel_id": r.int64("channel_id"),
                "user_id": r.int64("user_id"),
                "username": r.string("username"),
                "body": r.string("body"),
                "created_at": r.string("created_at")
            ]
        ])
    }

    private func apiChatStream(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        let qp = parseQueryParams(req.target)
        var lastId = Int64(qp["last_id"] ?? "") ?? 0
        if lastId == 0 {
            lastId = queryRow("SELECT COALESCE(MAX(id), 0) AS mx FROM chat_messages")?.int64("mx") ?? 0
        }

        let headers = [
            "HTTP/1.1 200 OK",
            "Content-Type: text/event-stream",
            "Cache-Control: no-cache",
            "X-Accel-Buffering: no",
            "Connection: close",
            "",
            ": connected\n\n"
        ].joined(separator: "\r\n")
        guard server.sendAll(fd: fd, data: Data(headers.utf8)) else { return }

        let deadline = Date().timeIntervalSince1970 + 50.0
        var lastPresenceJSON = ""
        var ticks = 0

        while server.isRunning && Date().timeIntervalSince1970 < deadline {
            if ticks % 15 == 0 {
                touchUserOnline(userId: sess.userId)
            }
            let msgRows: [SQLRow]
            if sess.isAdmin {
                msgRows = queryRows("""
                    SELECT m.id, m.channel_id, m.user_id, u.username, m.body, m.created_at
                    FROM chat_messages m
                    JOIN users u ON u.id = m.user_id
                    JOIN channels c ON c.id = m.channel_id
                    WHERE m.id > ?
                      AND (c.kind = 'channel' OR EXISTS (
                          SELECT 1 FROM channel_members cm WHERE cm.channel_id = c.id AND cm.user_id = ?
                      ))
                    ORDER BY m.id ASC LIMIT 50
                    """, [.int(lastId), .int(sess.userId)])
            } else {
                msgRows = queryRows("""
                    SELECT m.id, m.channel_id, m.user_id, u.username, m.body, m.created_at
                    FROM chat_messages m
                    JOIN users u ON u.id = m.user_id
                    JOIN channel_members cm ON cm.channel_id = m.channel_id AND cm.user_id = ?
                    WHERE m.id > ?
                    ORDER BY m.id ASC LIMIT 50
                    """, [.int(sess.userId), .int(lastId)])
            }

            for r in msgRows {
                lastId = r.int64("id")
                let payload: [String: Any] = [
                    "id": lastId,
                    "channel_id": r.int64("channel_id"),
                    "user_id": r.int64("user_id"),
                    "username": r.string("username"),
                    "body": r.string("body"),
                    "created_at": r.string("created_at")
                ]
                if let jd = try? JSONSerialization.data(withJSONObject: payload), let js = String(data: jd, encoding: .utf8) {
                    if !server.sendAll(fd: fd, data: Data("id: \(lastId)\nevent: message\ndata: \(js)\n\n".utf8)) { return }
                }
            }

            if ticks % 4 == 0 {
                let nowTs = Int64(Date().timeIntervalSince1970)
                let pRows = queryRows("SELECT id, username, is_online, last_seen_at FROM users WHERE status = 'approved' ORDER BY id ASC")
                let pList: [[String: Any]] = pRows.map { u in
                    ["id": u.int64("id"), "username": u.string("username"), "online": computeOnline(u.bool("is_online"), u.int64("last_seen_at"), nowTs: nowTs)]
                }
                if let jd = try? JSONSerialization.data(withJSONObject: pList, options: [.sortedKeys]), let js = String(data: jd, encoding: .utf8) {
                    if js != lastPresenceJSON {
                        lastPresenceJSON = js
                        if !server.sendAll(fd: fd, data: Data("event: presence\ndata: \(js)\n\n".utf8)) { return }
                    }
                }
            }

            if ticks % 15 == 14 {
                if !server.sendAll(fd: fd, data: Data(": ping\n\n".utf8)) { return }
            }

            ticks += 1
            usleep(1_000_000)
        }
    }

    // MARK: - Security / Fail2Ban Dashboard Endpoint

    private func apiFail2Ban(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard requireAdmin(req, fd: fd, server: server) != nil else { return }
        let qp = parseQueryParams(req.target)
        let jail = (qp["jail"] ?? "all").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let action = (qp["action"] ?? "all").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let query = (qp["q"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = max(1, min(500, Int(qp["limit"] ?? "100") ?? 100))

        var clauses: [String] = []
        var params: [SQLVal] = []
        if !jail.isEmpty && jail != "all" {
            clauses.append("lower(e.jail) = ?")
            params.append(.text(jail))
        }
        if action == "ban" || action == "unban" {
            clauses.append("lower(e.action) = ?")
            params.append(.text(action))
        }
        if !query.isEmpty {
            let like = "%\(query)%"
            clauses.append("(e.ip LIKE ? OR e.jail LIKE ? OR e.details LIKE ? OR e.location LIKE ? OR e.isp LIKE ? OR COALESCE(g.location, '') LIKE ? OR COALESCE(g.isp, '') LIKE ?)")
            for _ in 0..<7 { params.append(.text(like)) }
        }
        let whereSQL = clauses.isEmpty ? "" : ("WHERE " + clauses.joined(separator: " AND "))
        var evParams = params
        evParams.append(.int(Int64(limit)))

        let rows = queryRows("""
            SELECT e.id, e.jail, e.action, e.ip, e.failures, e.bantime, e.details, e.created_at,
                   CASE WHEN e.location != '' THEN e.location ELSE COALESCE(g.location, '') END AS location,
                   CASE WHEN e.isp != '' THEN e.isp ELSE COALESCE(g.isp, '') END AS isp,
                   COALESCE(g.country_code, '') AS country_code
            FROM fail2ban_events e
            LEFT JOIN geoip_cache g ON g.ip = e.ip
            \(whereSQL)
            ORDER BY e.id DESC
            LIMIT ?
            """, evParams)

        let totalBans = queryRow("SELECT COUNT(*) AS c FROM fail2ban_events WHERE action = 'ban'")?.int64("c") ?? 0
        let totalUnbans = queryRow("SELECT COUNT(*) AS c FROM fail2ban_events WHERE action = 'unban'")?.int64("c") ?? 0
        let uniqueIps = queryRow("SELECT COUNT(DISTINCT ip) AS c FROM fail2ban_events WHERE action = 'ban'")?.int64("c") ?? 0

        let byJailRows = queryRows("SELECT jail, COUNT(*) AS cnt FROM fail2ban_events WHERE action = 'ban' GROUP BY jail ORDER BY cnt DESC")
        var byJail: [String: Int64] = [:]
        for r in byJailRows { byJail[r.string("jail")] = r.int64("cnt") }

        let activeRows = queryRows("""
            SELECT f.jail, f.ip
            FROM fail2ban_events f
            INNER JOIN (SELECT jail, ip, MAX(id) AS max_id FROM fail2ban_events GROUP BY jail, ip) latest
            ON f.id = latest.max_id
            WHERE f.action = 'ban'
            """)

        let topRows = queryRows("""
            SELECT e.ip, COUNT(*) AS bans, MAX(e.created_at) AS last_seen,
                   MAX(CASE WHEN e.location != '' THEN e.location ELSE COALESCE(g.location, '') END) AS location
            FROM fail2ban_events e
            LEFT JOIN geoip_cache g ON g.ip = e.ip
            WHERE e.action = 'ban'
            GROUP BY e.ip
            ORDER BY bans DESC, last_seen DESC
            LIMIT 10
            """)

        let countryRows = queryRows("""
            SELECT e.ip, COUNT(*) AS bans, MAX(e.created_at) AS last_seen,
                   MAX(CASE WHEN e.location != '' THEN e.location ELSE COALESCE(g.location, '') END) AS location,
                   MAX(COALESCE(g.country_code, '')) AS country_code
            FROM fail2ban_events e
            LEFT JOIN geoip_cache g ON g.ip = e.ip
            WHERE e.action = 'ban'
            GROUP BY e.ip
            """)

        struct CountryAgg {
            var code: String
            var name: String
            var bans: Int64
            var uniqueIps: Int64
            var lastSeen: String
            var sampleLocation: String
        }
        var cMap: [String: CountryAgg] = [:]
        for r in countryRows {
            let loc = r.string("location")
            let cc = Self.extractCountryCode(rawCC: r.string("country_code"), location: loc)
            guard !cc.isEmpty else { continue }
            let bans = r.int64("bans")
            let ls = r.string("last_seen")
            if var cur = cMap[cc] {
                cur.bans += bans
                cur.uniqueIps += 1
                if ls > cur.lastSeen {
                    cur.lastSeen = ls
                    if !loc.isEmpty { cur.sampleLocation = loc }
                }
                cMap[cc] = cur
            } else {
                cMap[cc] = CountryAgg(code: cc, name: Self.extractCountryName(location: loc, cc: cc), bans: bans, uniqueIps: 1, lastSeen: ls, sampleLocation: loc)
            }
        }
        let byCountry: [[String: Any]] = cMap.values
            .sorted { ($0.bans, $0.uniqueIps, $1.code) > ($1.bans, $1.uniqueIps, $0.code) }
            .map {
                [
                    "country_code": $0.code,
                    "country": $0.name,
                    "bans": $0.bans,
                    "unique_ips": $0.uniqueIps,
                    "last_seen": $0.lastSeen,
                    "sample_location": $0.sampleLocation
                ]
            }

        var jailSet: Set<String> = ["sshd", "postfix", "dovecot"]
        for r in queryRows("SELECT DISTINCT lower(jail) AS jail FROM fail2ban_events ORDER BY jail ASC") {
            let j = r.string("jail")
            if !j.isEmpty { jailSet.insert(j) }
        }

        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "ok": true,
            "jails": jailSet.sorted(),
            "summary": [
                "total_bans": totalBans,
                "total_unbans": totalUnbans,
                "unique_ips": uniqueIps,
                "active_bans": activeRows.count,
                "by_jail": byJail,
                "by_country": byCountry,
                "top_ips": topRows.map { r in
                    ["ip": r.string("ip"), "bans": r.int64("bans"), "last_seen": r.string("last_seen"), "location": r.string("location")] as [String: Any]
                }
            ],
            "events": rows.map { r in
                let loc = r.string("location")
                return [
                    "id": r.int64("id"),
                    "jail": r.string("jail"),
                    "action": r.string("action"),
                    "ip": r.string("ip"),
                    "location": loc,
                    "country_code": Self.extractCountryCode(rawCC: r.string("country_code"), location: loc),
                    "isp": r.string("isp"),
                    "failures": r.int64("failures"),
                    "bantime": r.int64("bantime"),
                    "details": r.string("details"),
                    "created_at": r.string("created_at")
                ] as [String: Any]
            }
        ])
    }

    // MARK: - Webmail & Attachments Endpoints

    private func dispatchEmails(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, segs: [String]) -> Bool {
        let method = req.method
        if segs.count == 2 && method == "GET" { apiListEmails(fd: fd, req: req, server: server); return true }
        if segs.count == 3 {
            if segs[2] == "folders" {
                if method == "GET" { apiListMailFolders(fd: fd, req: req, server: server); return true }
                if method == "POST" { apiCreateMailFolder(fd: fd, req: req, server: server); return true }
            }
            if segs[2] == "delivery-logs" && method == "GET" { apiListEmailDeliveryLogs(fd: fd, req: req, server: server); return true }
            if segs[2] == "empty-trash" && method == "POST" { apiEmptyTrash(fd: fd, req: req, server: server); return true }
            if segs[2] == "draft" && method == "POST" { apiSaveDraft(fd: fd, req: req, server: server, draftId: nil); return true }
            if segs[2] == "send" && method == "POST" { apiSendEmail(fd: fd, req: req, server: server); return true }
            if let eid = Int64(segs[2]) {
                if method == "GET" { apiGetEmail(fd: fd, req: req, server: server, emailId: eid); return true }
                if method == "PATCH" { apiUpdateEmail(fd: fd, req: req, server: server, emailId: eid); return true }
                if method == "DELETE" { apiDeleteEmail(fd: fd, req: req, server: server, emailId: eid); return true }
            }
        }
        if segs.count == 4 && segs[2] == "folders", let fid = Int64(segs[3]) {
            if method == "PATCH" { apiRenameMailFolder(fd: fd, req: req, server: server, folderId: fid); return true }
            if method == "DELETE" { apiDeleteMailFolder(fd: fd, req: req, server: server, folderId: fid); return true }
        }
        if segs.count == 4 && segs[2] == "draft", let did = Int64(segs[3]), method == "PUT" {
            apiSaveDraft(fd: fd, req: req, server: server, draftId: did)
            return true
        }
        return false
    }

    private func normalizeWebmailFolderName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n/"))
        let collapsed = trimmed.replacingOccurrences(of: "\\", with: "/")
        return String(collapsed.prefix(64))
    }

    private func isReservedMailFolderKey(_ key: String) -> Bool {
        let k = key.lowercased()
        let reserved: Set<String> = [
            "inbox", "sent", "sent messages", "sent items",
            "drafts", "draft", "trash", "deleted", "deleted messages", "deleted items",
            "starred", "notes"
        ]
        return reserved.contains(k) || k.hasPrefix("notes/")
    }

    private func listCustomEmailFolders(userId: Int64) -> [[String: Any]] {
        let mbRows = queryRows("SELECT id, name FROM imap_mailboxes WHERE user_id = ? ORDER BY name COLLATE NOCASE ASC", [.int(userId)])
        let countRows = queryRows("""
            SELECT folder, COUNT(*) AS total, SUM(CASE WHEN is_read = 0 THEN 1 ELSE 0 END) AS unread
            FROM emails WHERE user_id = ? GROUP BY folder
            """, [.int(userId)])
        var totalsByKey: [String: (total: Int, unread: Int)] = [:]
        for r in countRows {
            totalsByKey[r.string("folder").lowercased()] = (r.int("total"), r.int("unread"))
        }
        var out: [[String: Any]] = []
        var seen = Set<String>()
        for r in mbRows {
            let name = r.string("name").trimmingCharacters(in: CharacterSet(charactersIn: " /"))
            let key = name.lowercased()
            if name.isEmpty || isReservedMailFolderKey(key) || seen.contains(key) { continue }
            seen.insert(key)
            let stats = totalsByKey[key] ?? (0, 0)
            out.append([
                "id": r.int64("id"),
                "name": name,
                "key": key,
                "total": stats.total,
                "unread": stats.unread
            ])
        }
        return out
    }

    private func isAllowedUserFolder(userId: Int64, folderKey: String) -> Bool {
        if ["inbox", "sent", "drafts", "trash", "junk", "archive"].contains(folderKey) { return true }
        if isReservedMailFolderKey(folderKey) { return false }
        return queryRow("SELECT id FROM imap_mailboxes WHERE user_id = ? AND lower(name) = ? LIMIT 1", [.int(userId), .text(folderKey)]) != nil
    }

    private func apiListEmailDeliveryLogs(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        let rows = queryRows("""
            SELECT id, email_id, sender, recipient, subject, status, detail, created_at
            FROM email_delivery_logs
            WHERE user_id = ?
            ORDER BY id DESC
            LIMIT 100
            """, [.int(sess.userId)])
        let logs: [[String: Any]] = rows.map { r in
            [
                "id": r.int64("id"),
                "email_id": r.optionalInt64("email_id").map { $0 as Any } ?? NSNull(),
                "sender": r.string("sender"),
                "recipient": r.string("recipient"),
                "subject": r.string("subject"),
                "status": r.string("status"),
                "detail": r.string("detail"),
                "created_at": r.string("created_at")
            ]
        }
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true, "logs": logs])
    }

    private func apiListMailFolders(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "ok": true,
            "folders": listCustomEmailFolders(userId: sess.userId)
        ])
    }

    private func apiCreateMailFolder(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        let data = parseJSONOrForm(req)
        let name = normalizeWebmailFolderName((data["name"] as? String) ?? "")
        guard !name.isEmpty else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Folder name cannot be empty."); return
        }
        let key = name.lowercased()
        guard !isReservedMailFolderKey(key) else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "That folder name is reserved."); return
        }
        do {
            let res = try runSQL("INSERT INTO imap_mailboxes (user_id, name, subscribed) VALUES (?, ?, 1)", [.int(sess.userId), .text(name)])
            sendOK(fd: fd, server: server, status: 201, reason: "Created", payload: [
                "ok": true,
                "folder": ["id": res.lastRowId, "name": name, "key": key, "total": 0, "unread": 0],
                "folders": listCustomEmailFolders(userId: sess.userId)
            ])
        } catch {
            sendErr(fd: fd, server: server, status: 409, reason: "Conflict", message: "A folder with that name already exists.")
        }
    }

    private func apiRenameMailFolder(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, folderId: Int64) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        guard let existing = queryRow("SELECT id, name FROM imap_mailboxes WHERE id = ? AND user_id = ?", [.int(folderId), .int(sess.userId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Folder not found."); return
        }
        let data = parseJSONOrForm(req)
        let newName = normalizeWebmailFolderName((data["name"] as? String) ?? "")
        guard !newName.isEmpty else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Folder name cannot be empty."); return
        }
        let newKey = newName.lowercased()
        guard !isReservedMailFolderKey(newKey) else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "That folder name is reserved."); return
        }
        let oldKey = existing.string("name").trimmingCharacters(in: CharacterSet(charactersIn: " /")).lowercased()
        do {
            _ = try runSQL("UPDATE imap_mailboxes SET name = ? WHERE id = ? AND user_id = ?", [.text(newName), .int(folderId), .int(sess.userId)])
            if oldKey != newKey {
                _ = try? runSQL("UPDATE emails SET folder = ?, updated_at = CURRENT_TIMESTAMP WHERE user_id = ? AND folder = ?", [.text(newKey), .int(sess.userId), .text(oldKey)])
            }
            sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
                "ok": true,
                "folder": ["id": folderId, "name": newName, "key": newKey],
                "folders": listCustomEmailFolders(userId: sess.userId)
            ])
        } catch {
            sendErr(fd: fd, server: server, status: 409, reason: "Conflict", message: "A folder with that name already exists.")
        }
    }

    private func apiDeleteMailFolder(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, folderId: Int64) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        guard let existing = queryRow("SELECT id, name FROM imap_mailboxes WHERE id = ? AND user_id = ?", [.int(folderId), .int(sess.userId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Folder not found."); return
        }
        let oldKey = existing.string("name").trimmingCharacters(in: CharacterSet(charactersIn: " /")).lowercased()
        _ = try? runSQL("UPDATE emails SET prev_folder = 'inbox', folder = 'trash', updated_at = CURRENT_TIMESTAMP WHERE user_id = ? AND folder = ?", [.int(sess.userId), .text(oldKey)])
        _ = try? runSQL("DELETE FROM imap_mailboxes WHERE id = ? AND user_id = ?", [.int(folderId), .int(sess.userId)])
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "ok": true,
            "deleted": true,
            "folders": listCustomEmailFolders(userId: sess.userId),
            "counts": getFolderCounts(userId: sess.userId)
        ])
    }

    private func apiListEmails(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        let qp = parseQueryParams(req.target)
        var folder = (qp["folder"] ?? "inbox").trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n/")).lowercased()
        if folder != "starred" && !isAllowedUserFolder(userId: sess.userId, folderKey: folder) {
            folder = "inbox"
        }
        let query = (qp["q"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        var params: [SQLVal] = [.int(sess.userId)]
        var whereSQL: String
        if folder == "starred" {
            whereSQL = "e.user_id = ? AND e.is_starred = 1 AND e.folder != 'trash' AND e.folder != 'notes' AND e.folder NOT LIKE 'notes/%'"
        } else {
            whereSQL = "e.user_id = ? AND e.folder = ?"
            params.append(.text(folder))
        }
        if !query.isEmpty {
            let like = "%\(query)%"
            whereSQL += " AND (e.subject LIKE ? OR e.sender LIKE ? OR e.recipient LIKE ? OR e.cc LIKE ? OR e.body_text LIKE ?)"
            for _ in 0..<5 { params.append(.text(like)) }
        }

        let rows = queryRows("""
            SELECT e.id, e.folder, e.prev_folder, e.sender, e.recipient, e.cc, e.subject,
                   e.body_text, e.is_read, e.is_starred, e.created_at,
                   (SELECT COUNT(*) FROM attachments a WHERE a.email_id = e.id) AS attachment_count
            FROM emails e
            WHERE \(whereSQL)
            ORDER BY e.updated_at DESC, e.id DESC
            LIMIT 200
            """, params)

        let counts = getFolderCounts(userId: sess.userId)
        let emails: [[String: Any]] = rows.map { r in
            let body = r.string("body_text").trimmingCharacters(in: .whitespacesAndNewlines)
            let snippet = String(body.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").prefix(110))
            let subj = r.string("subject")
            return [
                "id": r.int64("id"),
                "folder": r.string("folder"),
                "prev_folder": r.string("prev_folder"),
                "sender": r.string("sender"),
                "recipient": r.string("recipient"),
                "cc": r.string("cc"),
                "subject": subj.isEmpty ? "(no subject)" : subj,
                "snippet": snippet,
                "is_read": r.bool("is_read"),
                "is_starred": r.bool("is_starred"),
                "attachment_count": r.int("attachment_count"),
                "created_at": r.string("created_at")
            ]
        }

        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "ok": true,
            "folder": folder,
            "query": query,
            "email": "\(sess.username)@\(mailDomain)",
            "unread_count": counts["inbox_unread"] ?? 0,
            "counts": counts,
            "folders": listCustomEmailFolders(userId: sess.userId),
            "emails": emails
        ])
    }

    private func apiGetEmail(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, emailId: Int64) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        guard let row = queryRow("SELECT * FROM emails WHERE id = ? AND user_id = ?", [.int(emailId), .int(sess.userId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Email not found."); return
        }
        var isRead = row.bool("is_read")
        if !isRead && row.string("folder") == "inbox" {
            _ = try? runSQL("UPDATE emails SET is_read = 1 WHERE id = ?", [.int(emailId)])
            isRead = true
        }
        let subj = row.string("subject")
        let resolvedHTML = resolveInlineCIDImages(emailId: emailId, html: row.string("body_html"))
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "ok": true,
            "email": [
                "id": row.int64("id"),
                "folder": row.string("folder"),
                "prev_folder": row.string("prev_folder"),
                "sender": row.string("sender"),
                "recipient": row.string("recipient"),
                "cc": row.string("cc"),
                "subject": subj.isEmpty ? "(no subject)" : subj,
                "body_text": row.string("body_text"),
                "body_html": resolvedHTML,
                "created_at": row.string("created_at"),
                "is_read": isRead,
                "is_starred": row.bool("is_starred"),
                "attachments": listAttachments(emailId: emailId)
            ],
            "counts": getFolderCounts(userId: sess.userId)
        ])
    }

    /// Rewrites `cid:...` image references in HTML emails to inline `data:<mime>;base64,...` URIs
    /// so sandboxed Webmail iframes render embedded images natively without relaxing iframe security.
    private func resolveInlineCIDImages(emailId: Int64, html: String) -> String {
        guard !html.isEmpty, html.lowercased().contains("cid:") else { return html }
        let attRows = queryRows(
            "SELECT id, filename, content_type, content_id, stored_name, size_bytes FROM attachments WHERE email_id = ? ORDER BY id ASC",
            [.int(emailId)]
        )
        guard !attRows.isEmpty else { return html }

        guard let re = try? NSRegularExpression(pattern: #"cid:([^"'\s<>)]+)"#, options: [.caseInsensitive]) else {
            return html
        }
        let ns = html as NSString
        let matches = re.matches(in: html, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return html }

        var uniqueCIDs: [String] = []
        for m in matches {
            let ref = ns.substring(with: m.range(at: 1))
            if !uniqueCIDs.contains(where: { $0.lowercased() == ref.lowercased() }) {
                uniqueCIDs.append(ref)
            }
        }

        var usedAttIds = Set<Int64>()
        var replacements: [(cidRef: String, dataURI: String)] = []

        func dataURI(for att: SQLRow) -> String? {
            let stored = att.string("stored_name")
            guard !stored.isEmpty else { return nil }
            let sz = att.int64("size_bytes")
            guard sz <= 4 * 1024 * 1024 else { return nil }
            guard let data = try? Data(contentsOf: attachmentsDir.appendingPathComponent(stored)), !data.isEmpty else { return nil }
            let rawCT = att.string("content_type").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let fname = att.string("filename")
            let mime = (rawCT.isEmpty || rawCT == "application/octet-stream") ? Self.guessMimeType(for: fname) : rawCT
            guard mime.hasPrefix("image/") else { return nil }
            return "data:\(mime);base64,\(data.base64EncodedString())"
        }

        for ref in uniqueCIDs {
            let refLower = ref.lowercased()
            let refBase = (refLower.split(separator: "@").first.map(String.init) ?? refLower)
            var matched: SQLRow? = attRows.first(where: {
                let cid = $0.string("content_id").trimmingCharacters(in: CharacterSet(charactersIn: "<> \t\r\n")).lowercased()
                return !cid.isEmpty && cid == refLower
            })
            if matched == nil {
                matched = attRows.first(where: {
                    let fn = $0.string("filename").lowercased()
                    return !fn.isEmpty && (fn == refLower || fn == refBase)
                })
            }
            if matched == nil {
                // Fallback for legacy emails imported before `content_id` was recorded: map in order to unused image attachments.
                matched = attRows.first(where: {
                    let aid = $0.int64("id")
                    guard !usedAttIds.contains(aid) else { return false }
                    let cid = $0.string("content_id").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard cid.isEmpty else { return false }
                    let rawCT = $0.string("content_type").lowercased()
                    let guessed = Self.guessMimeType(for: $0.string("filename")).lowercased()
                    return rawCT.hasPrefix("image/") || guessed.hasPrefix("image/")
                })
            }
            if let att = matched, let uri = dataURI(for: att) {
                usedAttIds.insert(att.int64("id"))
                replacements.append((ref, uri))
            }
        }

        var out = html
        for (ref, uri) in replacements {
            out = out.replacingOccurrences(of: "cid:\(ref)", with: uri, options: [.caseInsensitive])
        }
        return out
    }

    private func apiDownloadAttachment(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, attId: Int64) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        guard let row = queryRow("""
            SELECT a.filename, a.content_type, a.stored_name
            FROM attachments a JOIN emails e ON e.id = a.email_id
            WHERE a.id = ? AND e.user_id = ?
            """, [.int(attId), .int(sess.userId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Attachment not found."); return
        }
        let fileURL = attachmentsDir.appendingPathComponent(row.string("stored_name"))
        guard let data = try? Data(contentsOf: fileURL) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Attachment file missing."); return
        }
        let safeName = row.string("filename", default: "attachment.bin").replacingOccurrences(of: "\"", with: "")
        let rawCT = row.string("content_type", default: "application/octet-stream")
        let effCT = (rawCT.isEmpty || rawCT == "application/octet-stream") ? Self.guessMimeType(for: safeName) : rawCT
        let qp = parseQueryParams(req.target)
        let disp = qp["inline"] == "1" ? "inline" : "attachment"
        server.sendResponse(
            fd: fd,
            status: 200,
            reason: "OK",
            contentType: effCT,
            extraHeaders: ["Content-Disposition": "\(disp); filename=\"\(safeName)\"", "Cache-Control": "no-store"],
            body: data,
            headOnly: false
        )
    }

    private func apiDeleteAttachment(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, attId: Int64) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        guard let row = queryRow("""
            SELECT a.id, a.stored_name, e.folder
            FROM attachments a JOIN emails e ON e.id = a.email_id
            WHERE a.id = ? AND e.user_id = ?
            """, [.int(attId), .int(sess.userId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Attachment not found."); return
        }
        guard row.string("folder") == "drafts" else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Only draft attachments can be removed."); return
        }
        _ = try? runSQL("DELETE FROM attachments WHERE id = ?", [.int(attId)])
        unlinkFiles(in: attachmentsDir, names: [row.string("stored_name")])
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true])
    }

    private func apiUpdateEmail(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, emailId: Int64) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        guard let row = queryRow("SELECT id, folder, prev_folder FROM emails WHERE id = ? AND user_id = ?", [.int(emailId), .int(sess.userId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Email not found."); return
        }
        let data = parseJSONOrForm(req)
        var updates: [String] = []
        var params: [SQLVal] = []

        if let isRead = Self.extractBool(data["is_read"]) {
            updates.append("is_read = ?")
            params.append(.int(isRead ? 1 : 0))
        }
        if let isStarred = Self.extractBool(data["is_starred"]) {
            updates.append("is_starred = ?")
            params.append(.int(isStarred ? 1 : 0))
        }
        let actionStr = ((data["action"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let targetRaw = (data["folder"] as? String) ?? (actionStr == "restore" ? "restore" : nil)
        if let targetRaw {
            let target = targetRaw.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n/")).lowercased()
            let curFolder = row.string("folder")
            if target == "trash" && curFolder != "trash" {
                updates.append("prev_folder = ?")
                updates.append("folder = 'trash'")
                params.append(.text(curFolder))
            } else if target == "restore" && curFolder == "trash" {
                let prev = row.string("prev_folder")
                let dest = isAllowedUserFolder(userId: sess.userId, folderKey: prev) && prev != "trash" ? prev : "inbox"
                updates.append("folder = ?")
                updates.append("prev_folder = ''")
                params.append(.text(dest))
            } else if isAllowedUserFolder(userId: sess.userId, folderKey: target) {
                updates.append("folder = ?")
                params.append(.text(target))
            }
        }
        if !updates.isEmpty {
            updates.append("updated_at = CURRENT_TIMESTAMP")
            params.append(.int(emailId))
            _ = try? runSQL("UPDATE emails SET \(updates.joined(separator: ", ")) WHERE id = ?", params)
        }
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true, "counts": getFolderCounts(userId: sess.userId)])
    }

    private func apiDeleteEmail(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, emailId: Int64) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        guard let row = queryRow("SELECT id, folder FROM emails WHERE id = ? AND user_id = ?", [.int(emailId), .int(sess.userId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Email not found."); return
        }
        let qp = parseQueryParams(req.target)
        let permanent = qp["permanent"] == "1" || row.string("folder") == "trash"
        if permanent {
            let attRows = queryRows("SELECT stored_name FROM attachments WHERE email_id = ?", [.int(emailId)])
            _ = try? runSQL("DELETE FROM emails WHERE id = ?", [.int(emailId)])
            unlinkFiles(in: attachmentsDir, names: attRows.map { $0.string("stored_name") })
            sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true, "deleted": true, "counts": getFolderCounts(userId: sess.userId)])
        } else {
            _ = try? runSQL("UPDATE emails SET prev_folder = folder, folder = 'trash', updated_at = CURRENT_TIMESTAMP WHERE id = ?", [.int(emailId)])
            sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true, "trashed": true, "counts": getFolderCounts(userId: sess.userId)])
        }
    }

    private func apiEmptyTrash(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        let attRows = queryRows("""
            SELECT a.stored_name FROM attachments a
            JOIN emails e ON e.id = a.email_id
            WHERE e.user_id = ? AND e.folder = 'trash'
            """, [.int(sess.userId)])
        let removed = (try? runSQL("DELETE FROM emails WHERE user_id = ? AND folder = 'trash'", [.int(sess.userId)]))?.changes ?? 0
        unlinkFiles(in: attachmentsDir, names: attRows.map { $0.string("stored_name") })
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true, "removed": removed, "counts": getFolderCounts(userId: sess.userId)])
    }

    private func apiSaveDraft(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, draftId: Int64?) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        let (fields, files) = parseFieldsAndFiles(req)
        let recipient = (fields["to"] ?? fields["recipient"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cc = (fields["cc"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let subject = (fields["subject"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let bodyHtml = Self.sanitizeEmailHTML(fields["body_html"] ?? "")
        var bodyText = fields["body_text"] ?? fields["body"] ?? ""
        if bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !bodyHtml.isEmpty {
            bodyText = Self.stripHTMLToText(bodyHtml)
        }
        let fromAddr = "\(sess.username)@\(mailDomain)"

        let finalDraftId: Int64
        if let did = draftId {
            guard queryRow("SELECT id FROM emails WHERE id = ? AND user_id = ? AND folder = 'drafts'", [.int(did), .int(sess.userId)]) != nil else {
                sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Draft not found."); return
            }
            _ = try? runSQL("""
                UPDATE emails
                SET recipient = ?, cc = ?, subject = ?, body_text = ?, body_html = ?, updated_at = CURRENT_TIMESTAMP
                WHERE id = ?
                """, [.text(recipient), .text(cc), .text(subject), .text(bodyText), .text(bodyHtml), .int(did)])
            finalDraftId = did
        } else {
            guard let res = try? runSQL("""
                INSERT INTO emails (user_id, folder, sender, recipient, cc, subject, body_text, body_html, is_read)
                VALUES (?, 'drafts', ?, ?, ?, ?, ?, ?, 1)
                """, [.int(sess.userId), .text(fromAddr), .text(recipient), .text(cc), .text(subject), .text(bodyText), .text(bodyHtml)]) else {
                sendErr(fd: fd, server: server, status: 500, reason: "Internal Server Error", message: "Failed to save draft."); return
            }
            finalDraftId = res.lastRowId
        }

        if !files.isEmpty {
            _ = saveUploadedAttachments(emailId: finalDraftId, files: files)
        }
        sendOK(fd: fd, server: server, status: draftId == nil ? 201 : 200, reason: draftId == nil ? "Created" : "OK", payload: [
            "ok": true,
            "id": finalDraftId,
            "attachments": listAttachments(emailId: finalDraftId),
            "counts": getFolderCounts(userId: sess.userId)
        ])
    }

    private func apiSendEmail(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        let (fields, files) = parseFieldsAndFiles(req)
        let toRaw = (fields["to"] ?? fields["recipient"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let ccRaw = (fields["cc"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let subject = (fields["subject"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let bodyHtml = Self.sanitizeEmailHTML(fields["body_html"] ?? "")
        var bodyText = fields["body_text"] ?? fields["body"] ?? ""
        if bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !bodyHtml.isEmpty {
            bodyText = Self.stripHTMLToText(bodyHtml)
        }
        let draftId = Int64((fields["draft_id"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines))

        guard let toAddrs = Self.parseAddressList(toRaw), !toAddrs.isEmpty else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Please enter at least one valid recipient email address."); return
        }
        guard let ccAddrs = Self.parseAddressList(ccRaw) else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "One or more CC email addresses are invalid."); return
        }

        let fromAddr = "\(sess.username)@\(mailDomain)"
        let messageId = "<\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())@\(mailDomain)>"

        // Collect existing attachments from draft (if sending a draft) + newly uploaded files
        struct AttachedBlob { let filename: String; let contentType: String; let data: Data }
        var allBlobs: [AttachedBlob] = []

        if let did = draftId {
            let dRows = queryRows("""
                SELECT a.filename, a.content_type, a.stored_name
                FROM attachments a JOIN emails e ON e.id = a.email_id
                WHERE e.id = ? AND e.user_id = ? AND e.folder = 'drafts'
                """, [.int(did), .int(sess.userId)])
            for dr in dRows {
                if let blob = try? Data(contentsOf: attachmentsDir.appendingPathComponent(dr.string("stored_name"))) {
                    allBlobs.append(AttachedBlob(filename: dr.string("filename"), contentType: dr.string("content_type"), data: blob))
                }
            }
        }
        for f in files {
            allBlobs.append(AttachedBlob(filename: Self.sanitizeFilename(f.filename), contentType: f.contentType, data: f.data))
        }

        // 1. Store Sent copy for sender
        let sentId: Int64
        if let did = draftId,
           queryRow("SELECT id FROM emails WHERE id = ? AND user_id = ? AND folder = 'drafts'", [.int(did), .int(sess.userId)]) != nil {
            _ = try? runSQL("""
                UPDATE emails
                SET folder = 'sent', sender = ?, recipient = ?, cc = ?, subject = ?, body_text = ?, body_html = ?, message_id = ?, is_read = 1, updated_at = CURRENT_TIMESTAMP
                WHERE id = ?
                """, [.text(fromAddr), .text(toAddrs.joined(separator: ", ")), .text(ccAddrs.joined(separator: ", ")), .text(subject), .text(bodyText), .text(bodyHtml), .text(messageId), .int(did)])
            if !files.isEmpty {
                _ = saveUploadedAttachments(emailId: did, files: files)
            }
            sentId = did
        } else {
            guard let res = try? runSQL("""
                INSERT INTO emails (user_id, folder, sender, recipient, cc, subject, body_text, body_html, message_id, is_read)
                VALUES (?, 'sent', ?, ?, ?, ?, ?, ?, ?, 1)
                """, [.int(sess.userId), .text(fromAddr), .text(toAddrs.joined(separator: ", ")), .text(ccAddrs.joined(separator: ", ")), .text(subject), .text(bodyText), .text(bodyHtml), .text(messageId)]) else {
                sendErr(fd: fd, server: server, status: 500, reason: "Internal Server Error", message: "Failed to save sent email."); return
            }
            sentId = res.lastRowId
            if !files.isEmpty {
                _ = saveUploadedAttachments(emailId: sentId, files: files)
            }
        }

        // 2. Deliver locally to any matching @<mailDomain> recipients in SQLite, log deliveries, and relay external recipients via native Swift SMTP
        let allRecipients = toAddrs + ccAddrs
        var deliveredUserIds: Set<Int64> = []
        var externalRecipients: [String] = []
        var localFailures: [(recipient: String, detail: String)] = []
        let domainSuffix = "@\(mailDomain.lowercased())"
        for addr in allRecipients {
            let lower = addr.lowercased()
            if !lower.hasSuffix(domainSuffix) {
                externalRecipients.append(addr)
                continue
            }
            let localPart = String(lower.dropLast(domainSuffix.count))
            guard let recipUser = queryRow("SELECT id FROM users WHERE username = ? COLLATE NOCASE AND status = 'approved'", [.text(localPart)]) else {
                let reason = "550 5.1.1 User unknown in local recipient table: \(addr)"
                recordEmailDelivery(emailId: sentId, userId: sess.userId, sender: fromAddr, recipient: addr, subject: subject, status: "bounced", detail: reason)
                localFailures.append((addr, reason))
                continue
            }
            let rUid = recipUser.int64("id")
            if deliveredUserIds.contains(rUid) { continue }
            deliveredUserIds.insert(rUid)

            if let inRes = try? runSQL("""
                INSERT INTO emails (user_id, folder, sender, recipient, cc, subject, body_text, body_html, message_id, is_read)
                VALUES (?, 'inbox', ?, ?, ?, ?, ?, ?, ?, 0)
                """, [.int(rUid), .text(fromAddr), .text(toAddrs.joined(separator: ", ")), .text(ccAddrs.joined(separator: ", ")), .text(subject), .text(bodyText), .text(bodyHtml), .text(messageId)]) {
                let inboxId = inRes.lastRowId
                for blob in allBlobs {
                    _ = saveRawAttachment(emailId: inboxId, filename: blob.filename, contentType: blob.contentType, data: blob.data)
                }
                recordEmailDelivery(emailId: sentId, userId: sess.userId, sender: fromAddr, recipient: addr, subject: subject, status: "local", detail: "Delivered locally to SQLite inbox (email #\(inboxId))")
            }
        }

        if !localFailures.isEmpty {
            deliverBounceNotification(userId: sess.userId, senderAddress: fromAddr, originalSubject: subject, originalMessageId: messageId, failures: localFailures)
        }

        if !externalRecipients.isEmpty && ProcessInfo.processInfo.environment["ZIGVEE_SMTP_OUTBOUND"] != "0" {
            let mimeAtts = allBlobs.map { ParsedEmailAttachment(filename: $0.filename, contentType: $0.contentType, data: $0.data) }
            let rawMsg = ZigveeMIME.buildRFC5322(
                from: fromAddr,
                to: toAddrs.joined(separator: ", "),
                cc: ccAddrs.joined(separator: ", "),
                subject: subject,
                messageId: messageId,
                bodyText: bodyText,
                bodyHTML: bodyHtml,
                attachments: mimeAtts
            )
            let relayHost = ProcessInfo.processInfo.environment["ZIGVEE_SMTP_RELAY"]
            let relayPort = UInt16(ProcessInfo.processInfo.environment["ZIGVEE_SMTP_RELAY_PORT"] ?? "25") ?? 25
            let extRecips = externalRecipients
            let dom = mailDomain
            let uid = sess.userId
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let results = ZigveeSMTPClient.deliverExternal(
                    from: fromAddr,
                    recipients: extRecips,
                    rawMessage: rawMsg,
                    mailDomain: dom,
                    relayHost: relayHost,
                    relayPort: relayPort
                )
                self?.processExternalDeliveryResults(
                    emailId: sentId,
                    userId: uid,
                    sender: fromAddr,
                    subject: subject,
                    messageId: messageId,
                    results: results
                )
            }
        }

        sendOK(fd: fd, server: server, status: 201, reason: "Created", payload: [
            "ok": true,
            "id": sentId,
            "counts": getFolderCounts(userId: sess.userId)
        ])
    }

    // MARK: - Outbound Email Delivery Logging & Bounce-Back Inbox Notifications

    func recordEmailDelivery(
        emailId: Int64?,
        userId: Int64,
        sender: String,
        recipient: String,
        subject: String,
        status: String,
        detail: String
    ) {
        let emailVal: SQLVal = emailId.map { .int($0) } ?? .null
        _ = try? runSQL("""
            INSERT INTO email_delivery_logs (email_id, user_id, sender, recipient, subject, status, detail)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """, [emailVal, .int(userId), .text(sender), .text(recipient), .text(subject), .text(status), .text(String(detail.prefix(1000)))])
    }

    func processExternalDeliveryResults(
        emailId: Int64?,
        userId: Int64,
        sender: String,
        subject: String,
        messageId: String,
        results: [ZigveeSMTPClient.DeliveryResult]
    ) {
        var failures: [(recipient: String, detail: String)] = []
        for res in results {
            let status = res.delivered ? "delivered" : "bounced"
            recordEmailDelivery(
                emailId: emailId,
                userId: userId,
                sender: sender,
                recipient: res.recipient,
                subject: subject,
                status: status,
                detail: res.detail
            )
            if !res.delivered {
                failures.append((res.recipient, res.detail))
            }
        }
        if !failures.isEmpty {
            deliverBounceNotification(
                userId: userId,
                senderAddress: sender,
                originalSubject: subject,
                originalMessageId: messageId,
                failures: failures
            )
        }
    }

    func deliverBounceNotification(
        userId: Int64,
        senderAddress: String,
        originalSubject: String,
        originalMessageId: String,
        failures: [(recipient: String, detail: String)]
    ) {
        guard !failures.isEmpty else { return }
        let daemon = "MAILER-DAEMON@\(mailDomain)"
        let cleanSubj = originalSubject.trimmingCharacters(in: .whitespacesAndNewlines)
        let bounceSubject = cleanSubj.isEmpty
            ? "Undelivered Mail Returned to Sender"
            : "Undelivered Mail Returned to Sender: \(cleanSubj)"
        let bounceMsgId = "<bounce-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())@\(mailDomain)>"
        var lines: [String] = [
            "This is the Zigvee mail system at host \(mailDomain).",
            "",
            "I'm sorry to have to inform you that your message could not be delivered to one or more recipients.",
            ""
        ]
        if !cleanSubj.isEmpty {
            lines.append("Original Subject: \(cleanSubj)")
        }
        if !originalMessageId.isEmpty {
            lines.append("Original Message-ID: \(originalMessageId)")
        }
        lines.append("")
        lines.append("Failed recipient(s):")
        for f in failures {
            lines.append("  <\(f.recipient)>: \(f.detail)")
        }
        let bodyText = lines.joined(separator: "\n")
        _ = try? runSQL("""
            INSERT INTO emails (user_id, folder, prev_folder, sender, recipient, cc, subject, body_text, body_html, raw_headers, message_id, is_read, is_starred)
            VALUES (?, 'inbox', '', ?, ?, '', ?, ?, '', '', ?, 0, 0)
            """, [.int(userId), .text(daemon), .text(senderAddress), .text(bounceSubject), .text(bodyText), .text(bounceMsgId)])
    }

    func listEmailDeliveryLogs(userId: Int64, limit: Int = 100) -> [[String: Any]] {
        let clamped = max(1, min(500, limit))
        let rows = queryRows("""
            SELECT id, email_id, user_id, sender, recipient, subject, status, detail, created_at
            FROM email_delivery_logs
            WHERE user_id = ?
            ORDER BY id DESC
            LIMIT ?
            """, [.int(userId), .int(Int64(clamped))])
        return rows.map { r in
            [
                "id": r.int64("id"),
                "email_id": r.optionalInt64("email_id").map { $0 as Any } ?? NSNull(),
                "user_id": r.int64("user_id"),
                "sender": r.string("sender"),
                "recipient": r.string("recipient"),
                "subject": r.string("subject"),
                "status": r.string("status"),
                "detail": r.string("detail"),
                "created_at": r.string("created_at")
            ]
        }
    }

    // MARK: - Support Tickets Endpoints

    private func dispatchTickets(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, segs: [String]) -> Bool {
        let method = req.method
        if segs.count == 2 {
            if method == "GET" { apiListTickets(fd: fd, req: req, server: server); return true }
            if method == "POST" { apiCreateTicket(fd: fd, req: req, server: server); return true }
        }
        if segs.count == 3, let tid = Int64(segs[2]) {
            if method == "GET" { apiGetTicket(fd: fd, req: req, server: server, ticketId: tid); return true }
            if method == "PATCH" { apiUpdateTicket(fd: fd, req: req, server: server, ticketId: tid); return true }
            if method == "DELETE" { apiDeleteTicket(fd: fd, req: req, server: server, ticketId: tid); return true }
        }
        if segs.count == 4, let tid = Int64(segs[2]), segs[3] == "comments", method == "POST" {
            apiAddTicketComment(fd: fd, req: req, server: server, ticketId: tid); return true
        }
        return false
    }

    private func apiListTickets(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        let qp = parseQueryParams(req.target)
        let status = (qp["status"] ?? "all").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let priority = (qp["priority"] ?? "all").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let query = (qp["q"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        var clauses: [String] = []
        var params: [SQLVal] = []
        if !sess.isAdmin {
            clauses.append("(t.created_by = ? OR t.assigned_to = ?)")
            params.append(.int(sess.userId))
            params.append(.int(sess.userId))
        }
        if Self.ticketStatuses.contains(status) {
            clauses.append("t.status = ?")
            params.append(.text(status))
        }
        if Self.ticketPriorities.contains(priority) {
            clauses.append("t.priority = ?")
            params.append(.text(priority))
        }
        if !query.isEmpty {
            let like = "%\(query)%"
            clauses.append("(t.title LIKE ? OR t.description LIKE ? OR creator.username LIKE ? OR COALESCE(assignee.username, '') LIKE ? OR CAST(t.id AS TEXT) = ?)")
            for _ in 0..<4 { params.append(.text(like)) }
            params.append(.text(query))
        }
        let whereSQL = clauses.isEmpty ? "" : ("WHERE " + clauses.joined(separator: " AND "))

        let rows = queryRows("""
            SELECT t.id, t.title, t.description, t.status, t.priority, t.category,
                   t.created_by, creator.username AS created_by_username,
                   t.assigned_to, COALESCE(assignee.username, '') AS assigned_to_username,
                   t.created_at, t.updated_at,
                   (SELECT COUNT(*) FROM ticket_comments c
                    WHERE c.ticket_id = t.id AND (? = 1 OR c.is_internal = 0)) AS comment_count
            FROM tickets t
            JOIN users creator ON creator.id = t.created_by
            LEFT JOIN users assignee ON assignee.id = t.assigned_to
            \(whereSQL)
            ORDER BY CASE t.status WHEN 'open' THEN 0 WHEN 'in_progress' THEN 1 WHEN 'resolved' THEN 2 ELSE 3 END,
                     t.updated_at DESC, t.id DESC
            LIMIT 200
            """, [.int(sess.isAdmin ? 1 : 0)] + params)

        var assignable: [[String: Any]] = []
        if sess.isAdmin {
            let uRows = queryRows("SELECT id, username FROM users WHERE status = 'approved' ORDER BY username ASC")
            assignable = uRows.map { ["id": $0.int64("id"), "username": $0.string("username")] }
        }

        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "ok": true,
            "is_admin": sess.isAdmin,
            "counts": ticketCounts(userId: sess.userId, isAdmin: sess.isAdmin),
            "tickets": rows.map { serializeTicketRow($0) },
            "assignable_users": assignable
        ])
    }

    private func apiCreateTicket(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        let data = parseJSONOrForm(req)
        let title = ((data["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let description = String(((data["description"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(8000))
        var priority = ((data["priority"] as? String) ?? "medium").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var category = ((data["category"] as? String) ?? "general").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !Self.ticketPriorities.contains(priority) { priority = "medium" }
        if !Self.ticketCategories.contains(category) { category = "general" }
        guard title.count >= 3 && title.count <= 160 else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Ticket title must be 3 to 160 characters."); return
        }

        var assignedTo: SQLVal = .null
        if sess.isAdmin, let aUid = Self.extractInt64(data["assigned_to"]) {
            if queryRow("SELECT id FROM users WHERE id = ? AND status = 'approved'", [.int(aUid)]) != nil {
                assignedTo = .int(aUid)
            }
        }

        guard let res = try? runSQL("""
            INSERT INTO tickets (title, description, status, priority, category, created_by, assigned_to)
            VALUES (?, ?, 'open', ?, ?, ?, ?)
            """, [.text(title), .text(description), .text(priority), .text(category), .int(sess.userId), assignedTo]),
              let row = fetchTicketRow(ticketId: res.lastRowId, isAdmin: sess.isAdmin) else {
            sendErr(fd: fd, server: server, status: 500, reason: "Internal Server Error", message: "Failed to create ticket."); return
        }

        sendOK(fd: fd, server: server, status: 201, reason: "Created", payload: [
            "ok": true,
            "ticket": serializeTicketRow(row),
            "counts": ticketCounts(userId: sess.userId, isAdmin: sess.isAdmin)
        ])
    }

    private func apiGetTicket(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, ticketId: Int64) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        guard let row = fetchTicketRow(ticketId: ticketId, isAdmin: sess.isAdmin) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Ticket not found."); return
        }
        if !sess.isAdmin && row.int64("created_by") != sess.userId && row.optionalInt64("assigned_to") != sess.userId {
            sendErr(fd: fd, server: server, status: 403, reason: "Forbidden", message: "You do not have access to this ticket."); return
        }
        let cRows = queryRows("""
            SELECT c.id, c.ticket_id, c.user_id, u.username, c.body, c.is_internal, c.created_at
            FROM ticket_comments c JOIN users u ON u.id = c.user_id
            WHERE c.ticket_id = ? AND (? = 1 OR c.is_internal = 0)
            ORDER BY c.id ASC
            """, [.int(ticketId), .int(sess.isAdmin ? 1 : 0)])

        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "ok": true,
            "is_admin": sess.isAdmin,
            "ticket": serializeTicketRow(row),
            "comments": cRows.map { c in
                [
                    "id": c.int64("id"),
                    "ticket_id": c.int64("ticket_id"),
                    "user_id": c.int64("user_id"),
                    "username": c.string("username"),
                    "body": c.string("body"),
                    "is_internal": c.bool("is_internal"),
                    "created_at": c.string("created_at")
                ] as [String: Any]
            }
        ])
    }

    private func apiUpdateTicket(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, ticketId: Int64) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        guard let row = queryRow("SELECT * FROM tickets WHERE id = ?", [.int(ticketId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Ticket not found."); return
        }
        let isOwner = (row.int64("created_by") == sess.userId)
        guard sess.isAdmin || isOwner else {
            sendErr(fd: fd, server: server, status: 403, reason: "Forbidden", message: "You do not have permission to update this ticket."); return
        }

        let data = parseJSONOrForm(req)
        var updates: [String] = []
        var params: [SQLVal] = []

        if let stRaw = data["status"] as? String {
            let st = stRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard Self.ticketStatuses.contains(st) else {
                sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Invalid status."); return
            }
            if !sess.isAdmin && !["open", "closed"].contains(st) {
                sendErr(fd: fd, server: server, status: 403, reason: "Forbidden", message: "Only sysadmin can set that status."); return
            }
            updates.append("status = ?")
            params.append(.text(st))
        }
        if let prRaw = data["priority"] as? String {
            let pr = prRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard Self.ticketPriorities.contains(pr) else {
                sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Invalid priority."); return
            }
            updates.append("priority = ?")
            params.append(.text(pr))
        }
        if let catRaw = data["category"] as? String {
            let cat = catRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard Self.ticketCategories.contains(cat) else {
                sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Invalid category."); return
            }
            updates.append("category = ?")
            params.append(.text(cat))
        }
        if let titleRaw = data["title"] as? String {
            let title = titleRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard title.count >= 3 && title.count <= 160 else {
                sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Title must be 3 to 160 characters."); return
            }
            updates.append("title = ?")
            params.append(.text(title))
        }
        if let descRaw = data["description"] as? String {
            updates.append("description = ?")
            params.append(.text(String(descRaw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(8000))))
        }
        if sess.isAdmin && data.keys.contains("assigned_to") {
            let raw = data["assigned_to"]
            if raw == nil || raw is NSNull || (raw as? String)?.isEmpty == true {
                updates.append("assigned_to = NULL")
            } else if let aUid = Self.extractInt64(raw) {
                guard queryRow("SELECT id FROM users WHERE id = ? AND status = 'approved'", [.int(aUid)]) != nil else {
                    sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Assignee not found."); return
                }
                updates.append("assigned_to = ?")
                params.append(.int(aUid))
            }
        }

        if !updates.isEmpty {
            updates.append("updated_at = CURRENT_TIMESTAMP")
            params.append(.int(ticketId))
            _ = try? runSQL("UPDATE tickets SET \(updates.joined(separator: ", ")) WHERE id = ?", params)
        }
        guard let updated = fetchTicketRow(ticketId: ticketId, isAdmin: sess.isAdmin) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Ticket not found."); return
        }
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "ok": true,
            "ticket": serializeTicketRow(updated),
            "counts": ticketCounts(userId: sess.userId, isAdmin: sess.isAdmin)
        ])
    }

    private func apiAddTicketComment(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, ticketId: Int64) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        guard let row = queryRow("SELECT id, created_by, assigned_to FROM tickets WHERE id = ?", [.int(ticketId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Ticket not found."); return
        }
        if !sess.isAdmin && row.int64("created_by") != sess.userId && row.optionalInt64("assigned_to") != sess.userId {
            sendErr(fd: fd, server: server, status: 403, reason: "Forbidden", message: "You do not have access to this ticket."); return
        }
        let data = parseJSONOrForm(req)
        let body = ((data["body"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty && body.count <= 4000 else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Comment must be 1 to 4000 characters."); return
        }
        let isInternal = sess.isAdmin && (Self.extractBool(data["is_internal"]) ?? false)
        guard let res = try? runSQL("INSERT INTO ticket_comments (ticket_id, user_id, body, is_internal) VALUES (?, ?, ?, ?)", [.int(ticketId), .int(sess.userId), .text(body), .int(isInternal ? 1 : 0)]) else {
            sendErr(fd: fd, server: server, status: 500, reason: "Internal Server Error", message: "Failed to add comment."); return
        }
        _ = try? runSQL("UPDATE tickets SET updated_at = CURRENT_TIMESTAMP WHERE id = ?", [.int(ticketId)])
        let cRow = queryRow("SELECT c.*, u.username FROM ticket_comments c JOIN users u ON u.id = c.user_id WHERE c.id = ?", [.int(res.lastRowId)])
        sendOK(fd: fd, server: server, status: 201, reason: "Created", payload: [
            "ok": true,
            "comment": [
                "id": res.lastRowId,
                "ticket_id": ticketId,
                "user_id": sess.userId,
                "username": sess.username,
                "body": body,
                "is_internal": isInternal,
                "created_at": cRow?.string("created_at") ?? ""
            ]
        ])
    }

    private func apiDeleteTicket(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, ticketId: Int64) {
        guard requireAdmin(req, fd: fd, server: server) != nil else { return }
        let changes = (try? runSQL("DELETE FROM tickets WHERE id = ?", [.int(ticketId)]))?.changes ?? 0
        guard changes > 0 else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Ticket not found."); return
        }
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "ok": true,
            "deleted": true,
            "counts": ticketCounts(userId: 0, isAdmin: true)
        ])
    }

    // MARK: - Time Clock Endpoints

    private func dispatchTimeclock(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, segs: [String]) -> Bool {
        let method = req.method
        if segs.count == 2 && method == "GET" { apiGetTimeclock(fd: fd, req: req, server: server); return true }
        if segs.count == 3 {
            if segs[2] == "clock-in" && method == "POST" { apiTimeclockClockIn(fd: fd, req: req, server: server); return true }
            if segs[2] == "clock-out" && method == "POST" { apiTimeclockClockOut(fd: fd, req: req, server: server); return true }
            if segs[2] == "export.csv" && method == "GET" { apiExportTimeclockCSV(fd: fd, req: req, server: server); return true }
            if let eid = Int64(segs[2]) {
                if method == "PATCH" { apiUpdateTimeEntry(fd: fd, req: req, server: server, entryId: eid); return true }
                if method == "DELETE" { apiDeleteTimeEntry(fd: fd, req: req, server: server, entryId: eid); return true }
            }
        }
        if segs.count == 5 && segs[2] == "admin" && segs[3] == "force-clock-out", let targetUid = Int64(segs[4]), method == "POST" {
            apiAdminForceClockOut(fd: fd, req: req, server: server, targetUid: targetUid); return true
        }
        return false
    }

    private func apiGetTimeclock(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        let qp = parseQueryParams(req.target)
        let scope = (qp["scope"] ?? "mine").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filterUid: Int64? = sess.isAdmin ? Int64(qp["user_id"] ?? "") : nil
        let limit = max(1, min(500, Int(qp["limit"] ?? "100") ?? 100))
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: buildTimeclockPayload(userId: sess.userId, isAdmin: sess.isAdmin, filterUid: filterUid, scope: scope, limit: limit))
    }

    private func apiTimeclockClockIn(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        if queryRow("SELECT id FROM time_entries WHERE user_id = ? AND clock_out_at IS NULL LIMIT 1", [.int(sess.userId)]) != nil {
            sendErr(fd: fd, server: server, status: 409, reason: "Conflict", message: "You are already clocked in."); return
        }
        let data = parseJSONOrForm(req)
        let note = String(((data["note"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        let nowTs = Int64(Date().timeIntervalSince1970)
        _ = try? runSQL("INSERT INTO time_entries (user_id, clock_in_at, clock_out_at, duration_seconds, note) VALUES (?, ?, NULL, 0, ?)", [.int(sess.userId), .int(nowTs), .text(note)])
        sendOK(fd: fd, server: server, status: 201, reason: "Created", payload: buildTimeclockPayload(userId: sess.userId, isAdmin: sess.isAdmin))
    }

    private func apiTimeclockClockOut(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        guard let openRow = queryRow("SELECT id, clock_in_at, note FROM time_entries WHERE user_id = ? AND clock_out_at IS NULL ORDER BY clock_in_at DESC, id DESC LIMIT 1", [.int(sess.userId)]) else {
            sendErr(fd: fd, server: server, status: 409, reason: "Conflict", message: "You are not currently clocked in."); return
        }
        let data = parseJSONOrForm(req)
        let nowTs = Int64(Date().timeIntervalSince1970)
        let cin = openRow.int64("clock_in_at")
        let dur = max(0, nowTs - cin)
        let note: String
        if let rawNote = data["note"] as? String {
            note = String(rawNote.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        } else {
            note = openRow.string("note")
        }
        _ = try? runSQL("UPDATE time_entries SET clock_out_at = ?, duration_seconds = ?, note = ? WHERE id = ?", [.int(nowTs), .int(dur), .text(note), .int(openRow.int64("id"))])
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: buildTimeclockPayload(userId: sess.userId, isAdmin: sess.isAdmin))
    }

    private func apiUpdateTimeEntry(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, entryId: Int64) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        guard let row = queryRow("SELECT * FROM time_entries WHERE id = ?", [.int(entryId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Time entry not found."); return
        }
        guard sess.isAdmin || row.int64("user_id") == sess.userId else {
            sendErr(fd: fd, server: server, status: 403, reason: "Forbidden", message: "You cannot edit this time entry."); return
        }
        let data = parseJSONOrForm(req)
        let note = String(((data["note"] as? String) ?? row.string("note")).trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        _ = try? runSQL("UPDATE time_entries SET note = ? WHERE id = ?", [.text(note), .int(entryId)])
        let nowTs = Int64(Date().timeIntervalSince1970)
        guard let updated = queryRow("SELECT t.*, u.username FROM time_entries t JOIN users u ON u.id = t.user_id WHERE t.id = ?", [.int(entryId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Time entry not found."); return
        }
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true, "entry": serializeTimeEntry(updated, nowTs: nowTs)])
    }

    private func apiDeleteTimeEntry(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, entryId: Int64) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        guard let row = queryRow("SELECT id, user_id FROM time_entries WHERE id = ?", [.int(entryId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Time entry not found."); return
        }
        guard sess.isAdmin || row.int64("user_id") == sess.userId else {
            sendErr(fd: fd, server: server, status: 403, reason: "Forbidden", message: "You cannot delete this time entry."); return
        }
        _ = try? runSQL("DELETE FROM time_entries WHERE id = ?", [.int(entryId)])
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true, "deleted": true])
    }

    private func apiAdminForceClockOut(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, targetUid: Int64) {
        guard let sess = requireAdmin(req, fd: fd, server: server) else { return }
        guard let openRow = queryRow("SELECT id, clock_in_at FROM time_entries WHERE user_id = ? AND clock_out_at IS NULL ORDER BY clock_in_at DESC, id DESC LIMIT 1", [.int(targetUid)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "User is not currently clocked in."); return
        }
        let nowTs = Int64(Date().timeIntervalSince1970)
        let dur = max(0, nowTs - openRow.int64("clock_in_at"))
        _ = try? runSQL("UPDATE time_entries SET clock_out_at = ?, duration_seconds = ? WHERE id = ?", [.int(nowTs), .int(dur), .int(openRow.int64("id"))])
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: buildTimeclockPayload(userId: sess.userId, isAdmin: true, scope: "all"))
    }

    private func apiExportTimeclockCSV(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        let qp = parseQueryParams(req.target)
        let scope = (qp["scope"] ?? "mine").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filterUid: Int64? = sess.isAdmin ? Int64(qp["user_id"] ?? "") : nil

        let rows: [SQLRow]
        if sess.isAdmin, let fuid = filterUid {
            rows = queryRows("SELECT t.*, u.username FROM time_entries t JOIN users u ON u.id = t.user_id WHERE t.user_id = ? ORDER BY t.clock_in_at DESC", [.int(fuid)])
        } else if sess.isAdmin && scope == "all" {
            rows = queryRows("SELECT t.*, u.username FROM time_entries t JOIN users u ON u.id = t.user_id ORDER BY t.clock_in_at DESC")
        } else {
            rows = queryRows("SELECT t.*, u.username FROM time_entries t JOIN users u ON u.id = t.user_id WHERE t.user_id = ? ORDER BY t.clock_in_at DESC", [.int(sess.userId)])
        }

        let nowTs = Int64(Date().timeIntervalSince1970)
        var lines = ["id,username,clock_in_utc,clock_out_utc,duration_seconds,duration_hms,status,note"]
        for r in rows {
            let cin = r.int64("clock_in_at")
            let cout = r.optionalInt64("clock_out_at")
            let isOpen = (cout == nil)
            let dur = isOpen ? max(0, nowTs - cin) : (r.int64("duration_seconds") > 0 ? r.int64("duration_seconds") : max(0, (cout ?? cin) - cin))
            let fields = [
                String(r.int64("id")),
                Self.csvEscape(r.string("username")),
                Self.fmtUtcTs(cin),
                cout.map { Self.fmtUtcTs($0) } ?? "",
                String(dur),
                Self.fmtHMS(dur),
                isOpen ? "open" : "closed",
                Self.csvEscape(r.string("note"))
            ]
            lines.append(fields.joined(separator: ","))
        }
        let csv = lines.joined(separator: "\r\n") + "\r\n"
        server.sendResponse(
            fd: fd,
            status: 200,
            reason: "OK",
            contentType: "text/csv; charset=utf-8",
            extraHeaders: ["Content-Disposition": "attachment; filename=\"zigvee-timesheet.csv\"", "Cache-Control": "no-store"],
            body: Data(csv.utf8),
            headOnly: false
        )
    }

    // MARK: - Cloud Drive Endpoints

    private func dispatchDrive(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, segs: [String]) -> Bool {
        let method = req.method
        if segs.count == 2 && method == "GET" { apiDriveList(fd: fd, req: req, server: server); return true }
        if segs.count == 3 {
            if segs[2] == "folders" && method == "POST" { apiDriveCreateFolder(fd: fd, req: req, server: server); return true }
            if segs[2] == "upload" && method == "POST" { apiDriveUpload(fd: fd, req: req, server: server); return true }
        }
        if segs.count == 4 && segs[2] == "folders", let fid = Int64(segs[3]) {
            if method == "PATCH" { apiDriveUpdateFolder(fd: fd, req: req, server: server, folderId: fid); return true }
            if method == "DELETE" { apiDriveDeleteFolder(fd: fd, req: req, server: server, folderId: fid); return true }
        }
        if segs.count == 4 && segs[2] == "files", let fileId = Int64(segs[3]) {
            if method == "PATCH" { apiDriveUpdateFile(fd: fd, req: req, server: server, fileId: fileId); return true }
            if method == "DELETE" { apiDriveDeleteFile(fd: fd, req: req, server: server, fileId: fileId); return true }
        }
        if segs.count == 5 && segs[2] == "files", let fileId = Int64(segs[3]) {
            if segs[4] == "download" && method == "GET" { apiDriveDownloadFile(fd: fd, req: req, server: server, fileId: fileId); return true }
            if segs[4] == "share" && method == "POST" { apiDriveShareFile(fd: fd, req: req, server: server, fileId: fileId); return true }
        }
        return false
    }

    private func apiDriveList(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        let qp = parseQueryParams(req.target)
        let view = (qp["view"] ?? "my").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let query = (qp["q"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        if view == "shared" {
            let rows: [SQLRow]
            if !query.isEmpty {
                let like = "%\(query)%"
                rows = queryRows("""
                    SELECT f.*, u.username AS owner_username
                    FROM drive_files f JOIN users u ON u.id = f.owner_id
                    WHERE f.is_shared = 1 AND (f.filename LIKE ? OR u.username LIKE ?)
                    ORDER BY f.updated_at DESC, f.id DESC LIMIT 300
                    """, [.text(like), .text(like)])
            } else {
                rows = queryRows("""
                    SELECT f.*, u.username AS owner_username
                    FROM drive_files f JOIN users u ON u.id = f.owner_id
                    WHERE f.is_shared = 1
                    ORDER BY f.updated_at DESC, f.id DESC LIMIT 300
                    """)
            }
            sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
                "ok": true,
                "view": "shared",
                "folder_id": NSNull(),
                "breadcrumbs": [],
                "folders": [],
                "files": rows.map { serializeDriveFile($0) },
                "all_folders": [],
                "usage": getDriveUsage(userId: sess.userId)
            ])
            return
        }

        let rawFid = (qp["folder_id"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var folderId: Int64? = nil
        if !rawFid.isEmpty && rawFid.lowercased() != "null" && rawFid.lowercased() != "root" {
            guard let parsed = Int64(rawFid) else {
                sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Invalid folder_id."); return
            }
            guard queryRow("SELECT id FROM drive_folders WHERE id = ? AND owner_id = ?", [.int(parsed), .int(sess.userId)]) != nil else {
                sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Folder not found."); return
            }
            folderId = parsed
        }

        let folderRows: [SQLRow]
        let fileRows: [SQLRow]
        if !query.isEmpty {
            let like = "%\(query)%"
            folderRows = queryRows("SELECT * FROM drive_folders WHERE owner_id = ? AND name LIKE ? ORDER BY lower(name) ASC", [.int(sess.userId), .text(like)])
            fileRows = queryRows("""
                SELECT f.*, u.username AS owner_username
                FROM drive_files f JOIN users u ON u.id = f.owner_id
                WHERE f.owner_id = ? AND f.filename LIKE ?
                ORDER BY f.updated_at DESC, f.id DESC LIMIT 300
                """, [.int(sess.userId), .text(like)])
        } else if let fid = folderId {
            folderRows = queryRows("SELECT * FROM drive_folders WHERE owner_id = ? AND parent_id = ? ORDER BY lower(name) ASC", [.int(sess.userId), .int(fid)])
            fileRows = queryRows("""
                SELECT f.*, u.username AS owner_username
                FROM drive_files f JOIN users u ON u.id = f.owner_id
                WHERE f.owner_id = ? AND f.folder_id = ?
                ORDER BY f.updated_at DESC, f.id DESC LIMIT 300
                """, [.int(sess.userId), .int(fid)])
        } else {
            folderRows = queryRows("SELECT * FROM drive_folders WHERE owner_id = ? AND parent_id IS NULL ORDER BY lower(name) ASC", [.int(sess.userId)])
            fileRows = queryRows("""
                SELECT f.*, u.username AS owner_username
                FROM drive_files f JOIN users u ON u.id = f.owner_id
                WHERE f.owner_id = ? AND f.folder_id IS NULL
                ORDER BY f.updated_at DESC, f.id DESC LIMIT 300
                """, [.int(sess.userId)])
        }

        let allFoldersRows = queryRows("SELECT * FROM drive_folders WHERE owner_id = ? ORDER BY lower(name) ASC", [.int(sess.userId)])

        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "ok": true,
            "view": "my",
            "folder_id": folderId.map { $0 as Any } ?? NSNull(),
            "breadcrumbs": buildFolderBreadcrumbs(userId: sess.userId, folderId: folderId),
            "folders": folderRows.map { serializeDriveFolder($0) },
            "files": fileRows.map { serializeDriveFile($0) },
            "all_folders": allFoldersRows.map { serializeDriveFolder($0) },
            "usage": getDriveUsage(userId: sess.userId)
        ])
    }

    private func apiDriveCreateFolder(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        let data = parseJSONOrForm(req)
        let name = Self.sanitizeFolderName((data["name"] as? String) ?? "")
        guard !name.isEmpty else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Folder name cannot be empty."); return
        }
        var parentVal: SQLVal = .null
        if let pid = Self.extractInt64(data["parent_id"]) {
            guard queryRow("SELECT id FROM drive_folders WHERE id = ? AND owner_id = ?", [.int(pid), .int(sess.userId)]) != nil else {
                sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Parent folder not found."); return
            }
            parentVal = .int(pid)
        }
        let dup: SQLRow?
        if case .int(let pid) = parentVal {
            dup = queryRow("SELECT id FROM drive_folders WHERE owner_id = ? AND parent_id = ? AND lower(name) = lower(?)", [.int(sess.userId), .int(pid), .text(name)])
        } else {
            dup = queryRow("SELECT id FROM drive_folders WHERE owner_id = ? AND parent_id IS NULL AND lower(name) = lower(?)", [.int(sess.userId), .text(name)])
        }
        if dup != nil {
            sendErr(fd: fd, server: server, status: 409, reason: "Conflict", message: "A folder with that name already exists here."); return
        }
        guard let res = try? runSQL("INSERT INTO drive_folders (owner_id, parent_id, name) VALUES (?, ?, ?)", [.int(sess.userId), parentVal, .text(name)]),
              let row = queryRow("SELECT * FROM drive_folders WHERE id = ?", [.int(res.lastRowId)]) else {
            sendErr(fd: fd, server: server, status: 500, reason: "Internal Server Error", message: "Failed to create folder."); return
        }
        sendOK(fd: fd, server: server, status: 201, reason: "Created", payload: [
            "ok": true,
            "folder": serializeDriveFolder(row),
            "usage": getDriveUsage(userId: sess.userId)
        ])
    }

    private func apiDriveUpdateFolder(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, folderId: Int64) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        guard let row = queryRow("SELECT * FROM drive_folders WHERE id = ? AND owner_id = ?", [.int(folderId), .int(sess.userId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Folder not found."); return
        }
        let data = parseJSONOrForm(req)
        var newName = row.string("name")
        if let rawName = data["name"] as? String {
            let cleaned = Self.sanitizeFolderName(rawName)
            guard !cleaned.isEmpty else {
                sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Folder name cannot be empty."); return
            }
            newName = cleaned
        }
        var newParent: SQLVal = row.optionalInt64("parent_id").map { .int($0) } ?? .null
        if data.keys.contains("parent_id") {
            let raw = data["parent_id"]
            if raw == nil || raw is NSNull || (raw as? String)?.isEmpty == true {
                newParent = .null
            } else if let cand = Self.extractInt64(raw) {
                let subtree = Set(collectSubfolderIds(userId: sess.userId, rootFolderId: folderId))
                guard !subtree.contains(cand) else {
                    sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Cannot move a folder into itself."); return
                }
                guard queryRow("SELECT id FROM drive_folders WHERE id = ? AND owner_id = ?", [.int(cand), .int(sess.userId)]) != nil else {
                    sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Destination folder not found."); return
                }
                newParent = .int(cand)
            }
        }
        _ = try? runSQL("UPDATE drive_folders SET name = ?, parent_id = ? WHERE id = ?", [.text(newName), newParent, .int(folderId)])
        guard let updated = queryRow("SELECT * FROM drive_folders WHERE id = ?", [.int(folderId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Folder not found."); return
        }
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true, "folder": serializeDriveFolder(updated)])
    }

    private func apiDriveDeleteFolder(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, folderId: Int64) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        guard queryRow("SELECT id FROM drive_folders WHERE id = ? AND owner_id = ?", [.int(folderId), .int(sess.userId)]) != nil else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Folder not found."); return
        }
        let ids = collectSubfolderIds(userId: sess.userId, rootFolderId: folderId)
        let placeholders = ids.map { _ in "?" }.joined(separator: ",")
        let storedRows = queryRows("SELECT stored_name FROM drive_files WHERE owner_id = ? AND folder_id IN (\(placeholders))", [.int(sess.userId)] + ids.map { .int($0) })
        _ = try? runSQL("DELETE FROM drive_folders WHERE id = ? AND owner_id = ?", [.int(folderId), .int(sess.userId)])
        unlinkFiles(in: driveDir, names: storedRows.map { $0.string("stored_name") })
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "ok": true, "deleted": true, "usage": getDriveUsage(userId: sess.userId)
        ])
    }

    private func apiDriveUpload(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        let (fields, files) = parseFieldsAndFiles(req)
        guard !files.isEmpty else {
            sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Please select at least one file to upload."); return
        }
        let rawFid = (fields["folder_id"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var folderVal: SQLVal = .null
        if !rawFid.isEmpty && rawFid.lowercased() != "null" && rawFid.lowercased() != "root" {
            guard let fid = Int64(rawFid) else {
                sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Invalid folder_id."); return
            }
            guard queryRow("SELECT id FROM drive_folders WHERE id = ? AND owner_id = ?", [.int(fid), .int(sess.userId)]) != nil else {
                sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Destination folder not found."); return
            }
            folderVal = .int(fid)
        }

        let batchBytes = files.reduce(Int64(0)) { $0 + Int64($1.data.count) }
        let usage = getDriveUsage(userId: sess.userId)
        let used = (usage["used_bytes"] as? Int64) ?? 0
        let quota = (usage["quota_bytes"] as? Int64) ?? driveQuotaBytes
        if used + batchBytes > quota {
            sendErr(fd: fd, server: server, status: 413, reason: "Payload Too Large", message: "Upload exceeds your storage quota."); return
        }

        try? FileManager.default.createDirectory(at: driveDir, withIntermediateDirectories: true)
        var savedIds: [Int64] = []
        for f in files {
            let fname = Self.sanitizeFilename(f.filename)
            let ctype = f.contentType.isEmpty ? Self.guessMimeType(for: fname) : f.contentType
            let storedName = "\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()).bin"
            do {
                try f.data.write(to: driveDir.appendingPathComponent(storedName), options: .atomic)
                let res = try runSQL("""
                    INSERT INTO drive_files (owner_id, folder_id, filename, content_type, size_bytes, stored_name, is_shared, share_token)
                    VALUES (?, ?, ?, ?, ?, ?, 0, NULL)
                    """, [.int(sess.userId), folderVal, .text(fname), .text(ctype), .int(Int64(f.data.count)), .text(storedName)])
                savedIds.append(res.lastRowId)
            } catch {
                sendErr(fd: fd, server: server, status: 500, reason: "Internal Server Error", message: "Failed to save uploaded file."); return
            }
        }

        let placeholders = savedIds.map { _ in "?" }.joined(separator: ",")
        let rows = queryRows("""
            SELECT f.*, u.username AS owner_username
            FROM drive_files f JOIN users u ON u.id = f.owner_id
            WHERE f.id IN (\(placeholders))
            ORDER BY f.id ASC
            """, savedIds.map { .int($0) })

        sendOK(fd: fd, server: server, status: 201, reason: "Created", payload: [
            "ok": true,
            "files": rows.map { serializeDriveFile($0) },
            "usage": getDriveUsage(userId: sess.userId)
        ])
    }

    private func apiDriveDownloadFile(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, fileId: Int64) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        guard let row = queryRow("SELECT * FROM drive_files WHERE id = ?", [.int(fileId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "File not found."); return
        }
        if row.int64("owner_id") != sess.userId && !row.bool("is_shared") {
            sendErr(fd: fd, server: server, status: 403, reason: "Forbidden", message: "You do not have access to this file."); return
        }
        let fileURL = driveDir.appendingPathComponent(row.string("stored_name"))
        guard let data = try? Data(contentsOf: fileURL) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "File is missing from storage."); return
        }
        let qp = parseQueryParams(req.target)
        let wantInline = qp["inline"] == "1" || qp["inline"]?.lowercased() == "true"
        let fname = row.string("filename", default: "file.bin")
        let ctype = row.string("content_type", default: "application/octet-stream")
        let (previewKind, safeMime) = Self.getDrivePreviewInfo(filename: fname, contentType: ctype)
        let safeName = fname.replacingOccurrences(of: "\"", with: "")

        if wantInline && !previewKind.isEmpty {
            server.sendResponse(
                fd: fd, status: 200, reason: "OK",
                contentType: safeMime,
                extraHeaders: ["Content-Disposition": "inline; filename=\"\(safeName)\"", "Cache-Control": "no-store"],
                body: data, headOnly: false
            )
        } else {
            server.sendResponse(
                fd: fd, status: 200, reason: "OK",
                contentType: ctype.isEmpty ? "application/octet-stream" : ctype,
                extraHeaders: ["Content-Disposition": "attachment; filename=\"\(safeName)\"", "Cache-Control": "no-store"],
                body: data, headOnly: false
            )
        }
    }

    private func apiDriveUpdateFile(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, fileId: Int64) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        guard let row = queryRow("SELECT * FROM drive_files WHERE id = ?", [.int(fileId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "File not found."); return
        }
        guard row.int64("owner_id") == sess.userId else {
            sendErr(fd: fd, server: server, status: 403, reason: "Forbidden", message: "You do not own this file."); return
        }
        let data = parseJSONOrForm(req)
        var newName = row.string("filename")
        if let rawName = data["filename"] as? String {
            let cleaned = Self.sanitizeFilename(rawName)
            guard !cleaned.isEmpty else {
                sendErr(fd: fd, server: server, status: 400, reason: "Bad Request", message: "Filename cannot be empty."); return
            }
            newName = cleaned
        }
        var newFolderVal: SQLVal = row.optionalInt64("folder_id").map { .int($0) } ?? .null
        if data.keys.contains("folder_id") {
            let raw = data["folder_id"]
            if raw == nil || raw is NSNull || (raw as? String)?.isEmpty == true {
                newFolderVal = .null
            } else if let cand = Self.extractInt64(raw) {
                guard queryRow("SELECT id FROM drive_folders WHERE id = ? AND owner_id = ?", [.int(cand), .int(sess.userId)]) != nil else {
                    sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "Destination folder not found."); return
                }
                newFolderVal = .int(cand)
            }
        }
        _ = try? runSQL("UPDATE drive_files SET filename = ?, folder_id = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?", [.text(newName), newFolderVal, .int(fileId)])
        guard let updated = queryRow("SELECT f.*, u.username AS owner_username FROM drive_files f JOIN users u ON u.id = f.owner_id WHERE f.id = ?", [.int(fileId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "File not found."); return
        }
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: ["ok": true, "file": serializeDriveFile(updated)])
    }

    private func apiDriveShareFile(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, fileId: Int64) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        guard let row = queryRow("SELECT * FROM drive_files WHERE id = ?", [.int(fileId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "File not found."); return
        }
        guard row.int64("owner_id") == sess.userId else {
            sendErr(fd: fd, server: server, status: 403, reason: "Forbidden", message: "You do not own this file."); return
        }
        let data = parseJSONOrForm(req)
        let wantShared: Bool
        if let explicit = Self.extractBool(data["shared"]) {
            wantShared = explicit
        } else {
            wantShared = !row.bool("is_shared")
        }
        if wantShared {
            let existingTok = row.string("share_token")
            let tok = existingTok.isEmpty ? Self.urlSafeToken(byteCount: 18) : existingTok
            _ = try? runSQL("UPDATE drive_files SET is_shared = 1, share_token = ?, updated_at = CURRENT_TIMESTAMP WHERE id = ?", [.text(tok), .int(fileId)])
        } else {
            _ = try? runSQL("UPDATE drive_files SET is_shared = 0, share_token = NULL, updated_at = CURRENT_TIMESTAMP WHERE id = ?", [.int(fileId)])
        }
        guard let updated = queryRow("SELECT f.*, u.username AS owner_username FROM drive_files f JOIN users u ON u.id = f.owner_id WHERE f.id = ?", [.int(fileId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "File not found."); return
        }
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "ok": true, "file": serializeDriveFile(updated), "usage": getDriveUsage(userId: sess.userId)
        ])
    }

    private func apiDriveDeleteFile(fd: Int32, req: BuiltInWebServer.ParsedHTTPRequest, server: BuiltInWebServer, fileId: Int64) {
        guard let sess = currentSession(req) else {
            sendErr(fd: fd, server: server, status: 401, reason: "Unauthorized", message: "Unauthorized"); return
        }
        guard let row = queryRow("SELECT * FROM drive_files WHERE id = ?", [.int(fileId)]) else {
            sendErr(fd: fd, server: server, status: 404, reason: "Not Found", message: "File not found."); return
        }
        if row.int64("owner_id") != sess.userId && !(sess.isAdmin && row.bool("is_shared")) {
            sendErr(fd: fd, server: server, status: 403, reason: "Forbidden", message: "You do not have permission to delete this file."); return
        }
        let storedName = row.string("stored_name")
        _ = try? runSQL("DELETE FROM drive_files WHERE id = ?", [.int(fileId)])
        unlinkFiles(in: driveDir, names: [storedName])
        sendOK(fd: fd, server: server, status: 200, reason: "OK", payload: [
            "ok": true, "deleted": true, "usage": getDriveUsage(userId: sess.userId)
        ])
    }

    // MARK: - Domain Serializers & Helpers

    private func fetchTicketRow(ticketId: Int64, isAdmin: Bool) -> SQLRow? {
        queryRow("""
            SELECT t.id, t.title, t.description, t.status, t.priority, t.category,
                   t.created_by, creator.username AS created_by_username,
                   t.assigned_to, COALESCE(assignee.username, '') AS assigned_to_username,
                   t.created_at, t.updated_at,
                   (SELECT COUNT(*) FROM ticket_comments c
                    WHERE c.ticket_id = t.id AND (? = 1 OR c.is_internal = 0)) AS comment_count
            FROM tickets t
            JOIN users creator ON creator.id = t.created_by
            LEFT JOIN users assignee ON assignee.id = t.assigned_to
            WHERE t.id = ?
            """, [.int(isAdmin ? 1 : 0), .int(ticketId)])
    }

    private func serializeTicketRow(_ r: SQLRow) -> [String: Any] {
        [
            "id": r.int64("id"),
            "title": r.string("title"),
            "description": r.string("description"),
            "status": r.string("status"),
            "priority": r.string("priority"),
            "category": r.string("category"),
            "created_by": r.int64("created_by"),
            "created_by_username": r.string("created_by_username"),
            "assigned_to": r.optionalInt64("assigned_to").map { $0 as Any } ?? NSNull(),
            "assigned_to_username": r.string("assigned_to_username"),
            "comment_count": r.int("comment_count"),
            "created_at": r.string("created_at"),
            "updated_at": r.string("updated_at")
        ]
    }

    private func ticketCounts(userId: Int64, isAdmin: Bool) -> [String: Int] {
        let rows: [SQLRow]
        if isAdmin {
            rows = queryRows("SELECT status, COUNT(*) AS cnt FROM tickets GROUP BY status")
        } else {
            rows = queryRows("SELECT status, COUNT(*) AS cnt FROM tickets WHERE created_by = ? OR assigned_to = ? GROUP BY status", [.int(userId), .int(userId)])
        }
        var counts: [String: Int] = ["open": 0, "in_progress": 0, "resolved": 0, "closed": 0, "total": 0]
        for r in rows {
            let st = r.string("status")
            let cnt = r.int("cnt")
            if counts[st] != nil { counts[st] = cnt }
            counts["total"] = (counts["total"] ?? 0) + cnt
        }
        return counts
    }

    private func serializeTimeEntry(_ row: SQLRow, nowTs: Int64) -> [String: Any] {
        let cin = row.int64("clock_in_at")
        let cout = row.optionalInt64("clock_out_at")
        let isOpen = (cout == nil)
        let dur = isOpen ? max(0, nowTs - cin) : (row.int64("duration_seconds") > 0 ? row.int64("duration_seconds") : max(0, (cout ?? cin) - cin))
        return [
            "id": row.int64("id"),
            "user_id": row.int64("user_id"),
            "username": row.string("username"),
            "clock_in_at": cin,
            "clock_out_at": cout.map { $0 as Any } ?? NSNull(),
            "clock_in_utc": Self.fmtUtcTs(cin),
            "clock_out_utc": cout.map { Self.fmtUtcTs($0) } ?? "",
            "duration_seconds": dur,
            "is_open": isOpen,
            "note": row.string("note")
        ]
    }

    private func computeTimeSummary(userId: Int64, nowTs: Int64) -> [String: Any] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let nowDate = Date(timeIntervalSince1970: TimeInterval(nowTs))
        let dayStart = Int64(cal.startOfDay(for: nowDate).timeIntervalSince1970)
        // Monday-based week start (matching Python datetime.weekday())
        let weekday = cal.component(.weekday, from: nowDate) // Sun=1, Mon=2..Sat=7
        let daysSinceMonday = (weekday + 5) % 7
        let weekStart = dayStart - Int64(daysSinceMonday) * 86_400

        let rows = queryRows("SELECT id, clock_in_at, clock_out_at, duration_seconds FROM time_entries WHERE user_id = ?", [.int(userId)])
        var todaySec: Int64 = 0
        var weekSec: Int64 = 0
        var totalSec: Int64 = 0
        var isClockedIn = false

        for r in rows {
            let cin = r.int64("clock_in_at")
            let cout = r.optionalInt64("clock_out_at")
            let endTs: Int64
            let dur: Int64
            if let c = cout {
                endTs = max(cin, c)
                dur = r.int64("duration_seconds") > 0 ? r.int64("duration_seconds") : (endTs - cin)
            } else {
                isClockedIn = true
                endTs = max(cin, nowTs)
                dur = endTs - cin
            }
            totalSec += max(0, dur)
            if endTs > dayStart { todaySec += max(0, endTs - max(cin, dayStart)) }
            if endTs > weekStart { weekSec += max(0, endTs - max(cin, weekStart)) }
        }
        return [
            "is_clocked_in": isClockedIn,
            "today_seconds": todaySec,
            "week_seconds": weekSec,
            "total_seconds": totalSec,
            "total_shifts": rows.count
        ]
    }

    private func buildTimeclockPayload(userId: Int64, isAdmin: Bool, filterUid: Int64? = nil, scope: String = "mine", limit: Int = 100) -> [String: Any] {
        let nowTs = Int64(Date().timeIntervalSince1970)
        let activeRow = queryRow("""
            SELECT t.id, t.user_id, u.username, t.clock_in_at, t.clock_out_at, t.duration_seconds, t.note
            FROM time_entries t JOIN users u ON u.id = t.user_id
            WHERE t.user_id = ? AND t.clock_out_at IS NULL
            ORDER BY t.clock_in_at DESC, t.id DESC LIMIT 1
            """, [.int(userId)])

        let entryRows: [SQLRow]
        if isAdmin, let fuid = filterUid {
            entryRows = queryRows("SELECT t.*, u.username FROM time_entries t JOIN users u ON u.id = t.user_id WHERE t.user_id = ? ORDER BY t.clock_in_at DESC, t.id DESC LIMIT ?", [.int(fuid), .int(Int64(limit))])
        } else if isAdmin && scope == "all" {
            entryRows = queryRows("SELECT t.*, u.username FROM time_entries t JOIN users u ON u.id = t.user_id ORDER BY t.clock_in_at DESC, t.id DESC LIMIT ?", [.int(Int64(limit))])
        } else {
            entryRows = queryRows("SELECT t.*, u.username FROM time_entries t JOIN users u ON u.id = t.user_id WHERE t.user_id = ? ORDER BY t.clock_in_at DESC, t.id DESC LIMIT ?", [.int(userId), .int(Int64(limit))])
        }

        var teamStatus: [[String: Any]] = []
        if isAdmin {
            let approved = queryRows("SELECT id, username FROM users WHERE status = 'approved' ORDER BY lower(username) ASC")
            for u in approved {
                let uid = u.int64("id")
                let uSum = computeTimeSummary(userId: uid, nowTs: nowTs)
                let openR = queryRow("SELECT id, clock_in_at, note FROM time_entries WHERE user_id = ? AND clock_out_at IS NULL ORDER BY clock_in_at DESC, id DESC LIMIT 1", [.int(uid)])
                teamStatus.append([
                    "user_id": uid,
                    "username": u.string("username"),
                    "is_clocked_in": openR != nil,
                    "active_entry_id": openR.map { $0.int64("id") as Any } ?? NSNull(),
                    "active_clock_in_at": openR.map { $0.int64("clock_in_at") as Any } ?? NSNull(),
                    "active_note": openR?.string("note") ?? "",
                    "today_seconds": uSum["today_seconds"] ?? 0,
                    "week_seconds": uSum["week_seconds"] ?? 0,
                    "total_shifts": uSum["total_shifts"] ?? 0
                ])
            }
        }

        return [
            "ok": true,
            "is_admin": isAdmin,
            "now": nowTs,
            "active_entry": activeRow.map { serializeTimeEntry($0, nowTs: nowTs) } ?? NSNull(),
            "summary": computeTimeSummary(userId: userId, nowTs: nowTs),
            "entries": entryRows.map { serializeTimeEntry($0, nowTs: nowTs) },
            "team_status": teamStatus
        ]
    }

    private func getFolderCounts(userId: Int64) -> [String: Int] {
        let rows = queryRows("""
            SELECT folder, COUNT(*) AS total, SUM(CASE WHEN is_read = 0 THEN 1 ELSE 0 END) AS unread
            FROM emails WHERE user_id = ? GROUP BY folder
            """, [.int(userId)])
        var counts: [String: Int] = ["inbox": 0, "inbox_unread": 0, "sent": 0, "drafts": 0, "trash": 0, "starred": 0]
        for r in rows {
            let f = r.string("folder")
            if counts[f] != nil { counts[f] = r.int("total") }
            if f == "inbox" { counts["inbox_unread"] = r.int("unread") }
        }
        counts["starred"] = queryRow("SELECT COUNT(*) AS cnt FROM emails WHERE user_id = ? AND is_starred = 1 AND folder != 'trash' AND folder != 'notes' AND folder NOT LIKE 'notes/%'", [.int(userId)])?.int("cnt") ?? 0
        return counts
    }

    private func listAttachments(emailId: Int64) -> [[String: Any]] {
        let rows = queryRows("SELECT id, filename, content_type, size_bytes FROM attachments WHERE email_id = ? ORDER BY id ASC", [.int(emailId)])
        return rows.map { r in
            let id = r.int64("id")
            return [
                "id": id,
                "filename": r.string("filename"),
                "content_type": r.string("content_type"),
                "size_bytes": r.int64("size_bytes"),
                "url": "/api/attachments/\(id)"
            ]
        }
    }

    @discardableResult
    private func saveUploadedAttachments(emailId: Int64, files: [MultipartFile]) -> Int {
        var count = 0
        for f in files {
            if saveRawAttachment(emailId: emailId, filename: f.filename, contentType: f.contentType, data: f.data) {
                count += 1
            }
        }
        return count
    }

    @discardableResult
    private func saveRawAttachment(emailId: Int64, filename: String, contentType: String, data: Data) -> Bool {
        try? FileManager.default.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)
        let safe = Self.sanitizeFilename(filename)
        let ctype = contentType.isEmpty ? Self.guessMimeType(for: safe) : contentType
        let stored = "\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()).bin"
        do {
            try data.write(to: attachmentsDir.appendingPathComponent(stored), options: .atomic)
            _ = try runSQL("INSERT INTO attachments (email_id, filename, content_type, size_bytes, stored_name) VALUES (?, ?, ?, ?, ?)", [.int(emailId), .text(safe), .text(ctype), .int(Int64(data.count)), .text(stored)])
            return true
        } catch {
            return false
        }
    }

    private func getDriveUsage(userId: Int64) -> [String: Any] {
        let r = queryRow("""
            SELECT COUNT(*) AS file_count,
                   COALESCE(SUM(size_bytes), 0) AS used_bytes,
                   COALESCE(SUM(CASE WHEN is_shared = 1 THEN 1 ELSE 0 END), 0) AS shared_count
            FROM drive_files WHERE owner_id = ?
            """, [.int(userId)])
        let folderCount = queryRow("SELECT COUNT(*) AS c FROM drive_folders WHERE owner_id = ?", [.int(userId)])?.int64("c") ?? 0
        return [
            "used_bytes": r?.int64("used_bytes") ?? 0,
            "quota_bytes": driveQuotaBytes,
            "file_count": r?.int64("file_count") ?? 0,
            "folder_count": folderCount,
            "shared_count": r?.int64("shared_count") ?? 0
        ]
    }

    private func buildFolderBreadcrumbs(userId: Int64, folderId: Int64?) -> [[String: Any]] {
        var crumbs: [[String: Any]] = []
        var seen: Set<Int64> = []
        var cur = folderId
        while let cid = cur, !seen.contains(cid) {
            seen.insert(cid)
            guard let row = queryRow("SELECT id, parent_id, name FROM drive_folders WHERE id = ? AND owner_id = ?", [.int(cid), .int(userId)]) else { break }
            crumbs.append(["id": row.int64("id"), "name": row.string("name")])
            cur = row.optionalInt64("parent_id")
        }
        return crumbs.reversed()
    }

    private func collectSubfolderIds(userId: Int64, rootFolderId: Int64) -> [Int64] {
        var found: [Int64] = []
        var queue: [Int64] = [rootFolderId]
        var seen: Set<Int64> = []
        while !queue.isEmpty {
            let fid = queue.removeFirst()
            if seen.contains(fid) { continue }
            seen.insert(fid)
            found.append(fid)
            let children = queryRows("SELECT id FROM drive_folders WHERE owner_id = ? AND parent_id = ?", [.int(userId), .int(fid)])
            for ch in children { queue.append(ch.int64("id")) }
        }
        return found
    }

    private func serializeDriveFolder(_ row: SQLRow) -> [String: Any] {
        [
            "id": row.int64("id"),
            "owner_id": row.int64("owner_id"),
            "parent_id": row.optionalInt64("parent_id").map { $0 as Any } ?? NSNull(),
            "name": row.string("name"),
            "created_at": row.string("created_at")
        ]
    }

    private func serializeDriveFile(_ row: SQLRow) -> [String: Any] {
        let id = row.int64("id")
        let token = row.string("share_token")
        let isShared = row.bool("is_shared")
        let ctype = row.string("content_type", default: "application/octet-stream")
        let fname = row.string("filename")
        let (previewKind, _) = Self.getDrivePreviewInfo(filename: fname, contentType: ctype)
        let dlUrl = "/api/drive/files/\(id)/download"
        return [
            "id": id,
            "owner_id": row.int64("owner_id"),
            "owner_username": row.string("owner_username"),
            "folder_id": row.optionalInt64("folder_id").map { $0 as Any } ?? NSNull(),
            "filename": fname,
            "content_type": ctype,
            "size_bytes": row.int64("size_bytes"),
            "is_shared": isShared,
            "share_token": isShared ? token : "",
            "share_url": (isShared && !token.isEmpty) ? "/share/\(token)" : "",
            "download_url": dlUrl,
            "preview_kind": previewKind,
            "preview_url": previewKind.isEmpty ? "" : "\(dlUrl)?inline=1",
            "created_at": row.string("created_at"),
            "updated_at": row.string("updated_at")
        ]
    }

    // MARK: - Sessions & Presence Helpers

    private func createSession(userId: Int64, username: String) -> String {
        let token = ZigveeCrypto.toHex(ZigveeCrypto.randomBytes(count: 32))
        let now = Date().timeIntervalSince1970
        let expires = now + Self.sessionTTLSeconds
        _ = try? runSQL("DELETE FROM suite_sessions WHERE expires_at < ?", [.double(now)])
        _ = try? runSQL("INSERT INTO suite_sessions (token, user_id, username, expires_at) VALUES (?, ?, ?, ?)", [.text(token), .int(userId), .text(username), .double(expires)])
        return token
    }

    private func extractSessionToken(_ req: BuiltInWebServer.ParsedHTTPRequest) -> String? {
        guard let cookieHeader = req.headers["cookie"] else { return nil }
        for pair in cookieHeader.split(separator: ";") {
            let trimmed = pair.trimmingCharacters(in: .whitespaces)
            if let eq = trimmed.firstIndex(of: "=") {
                let k = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
                if k == Self.sessionCookieName {
                    let v = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                    return v.isEmpty ? nil : v
                }
            }
        }
        return nil
    }

    private func lookupSession(token: String) -> SessionUser? {
        let now = Date().timeIntervalSince1970
        guard let row = queryRow("""
            SELECT s.user_id, u.username, u.role, u.status, s.expires_at
            FROM suite_sessions s JOIN users u ON u.id = s.user_id
            WHERE s.token = ? LIMIT 1
            """, [.text(token)]) else { return nil }
        if (row.values["expires_at"] as? Double ?? 0) < now || row.string("status", default: "approved") != "approved" {
            _ = try? runSQL("DELETE FROM suite_sessions WHERE token = ?", [.text(token)])
            return nil
        }
        return SessionUser(userId: row.int64("user_id"), username: row.string("username"), role: row.string("role", default: "user"))
    }

    func currentSession(_ req: BuiltInWebServer.ParsedHTTPRequest) -> SessionUser? {
        guard let token = extractSessionToken(req) else { return nil }
        return lookupSession(token: token)
    }

    private func makeSessionCookie(token: String) -> String {
        "\(Self.sessionCookieName)=\(token); Path=/; HttpOnly; SameSite=Lax; Max-Age=\(Int(Self.sessionTTLSeconds))"
    }

    private func clearSessionCookie() -> String {
        "\(Self.sessionCookieName)=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0"
    }

    private func touchUserOnline(userId: Int64) {
        let nowTs = Int64(Date().timeIntervalSince1970)
        _ = try? runSQL("UPDATE users SET is_online = 1, last_seen_at = ? WHERE id = ?", [.int(nowTs), .int(userId)])
    }

    private func setUserOffline(userId: Int64) {
        _ = try? runSQL("UPDATE users SET is_online = 0 WHERE id = ?", [.int(userId)])
    }

    private func computeOnline(_ isOnline: Bool, _ lastSeenAt: Int64, nowTs: Int64) -> Bool {
        isOnline && (nowTs - lastSeenAt) <= Self.presenceTimeoutSeconds
    }

    private func unlinkFiles(in dir: URL, names: [String]) {
        for n in names where !n.isEmpty {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(n))
        }
    }

    // MARK: - HTTP Parsing & Response Helpers

    func sendOK(fd: Int32, server: BuiltInWebServer, status: Int, reason: String, payload: [String: Any], extraHeaders: [String: String] = [:]) {
        var hdrs = extraHeaders
        hdrs["Cache-Control"] = "no-store"
        server.sendJSON(fd: fd, status: status, reason: reason, object: payload, extraHeaders: hdrs)
    }

    func sendErr(fd: Int32, server: BuiltInWebServer, status: Int, reason: String, message: String) {
        server.sendJSON(fd: fd, status: status, reason: reason, object: ["ok": false, "error": message], extraHeaders: ["Cache-Control": "no-store"])
    }

    private func sendRedirect(fd: Int32, server: BuiltInWebServer, location: String) {
        server.sendResponse(fd: fd, status: 302, reason: "Found", contentType: "text/html; charset=utf-8", extraHeaders: ["Location": location, "Cache-Control": "no-store"], body: Data(), headOnly: false)
    }

    func parseQueryParams(_ rawTarget: String) -> [String: String] {
        guard let qIdx = rawTarget.firstIndex(of: "?") else { return [:] }
        let query = rawTarget[rawTarget.index(after: qIdx)...]
        var out: [String: String] = [:]
        for part in query.split(separator: "&") {
            let kv = part.split(separator: "=", maxSplits: 1)
            if kv.count == 2 {
                let k = String(kv[0]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[0])
                let v = String(kv[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[1])
                out[k] = v
            }
        }
        return out
    }

    func parseJSONOrForm(_ req: BuiltInWebServer.ParsedHTTPRequest) -> [String: Any] {
        if let json = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any] {
            return json
        }
        let ct = (req.headers["content-type"] ?? "").lowercased()
        if ct.contains("multipart/form-data") {
            let (fields, _) = Self.parseMultipartFormData(body: req.body, contentType: req.headers["content-type"] ?? "")
            var out: [String: Any] = [:]
            for (k, v) in fields { out[k] = v }
            return out
        }
        if let raw = String(data: req.body, encoding: .utf8), !raw.isEmpty {
            var out: [String: Any] = [:]
            for part in raw.split(separator: "&") {
                let kv = part.split(separator: "=", maxSplits: 1)
                if kv.count == 2 {
                    let k = String(kv[0]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[0])
                    let v = String(kv[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[1])
                    out[k] = v
                }
            }
            return out
        }
        return [:]
    }

    private func parseFieldsAndFiles(_ req: BuiltInWebServer.ParsedHTTPRequest) -> ([String: String], [MultipartFile]) {
        let ct = req.headers["content-type"] ?? ""
        if ct.lowercased().contains("multipart/form-data") {
            return Self.parseMultipartFormData(body: req.body, contentType: ct)
        }
        let dict = parseJSONOrForm(req)
        var fields: [String: String] = [:]
        for (k, v) in dict {
            if let s = v as? String { fields[k] = s }
            else if let i = v as? Int { fields[k] = String(i) }
            else if let i64 = v as? Int64 { fields[k] = String(i64) }
            else if let n = v as? NSNumber { fields[k] = n.stringValue }
        }
        return (fields, [])
    }

    /// Pure-Swift RFC 7578 `multipart/form-data` parser for attachments & Cloud Drive uploads.
    static func parseMultipartFormData(body: Data, contentType: String) -> ([String: String], [MultipartFile]) {
        var boundary: String? = nil
        for part in contentType.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("boundary=") {
                var val = String(trimmed.dropFirst("boundary=".count)).trimmingCharacters(in: .whitespaces)
                if val.hasPrefix("\"") && val.hasSuffix("\"") && val.count >= 2 {
                    val = String(val.dropFirst().dropLast())
                }
                boundary = val
                break
            }
        }
        guard let boundary, !boundary.isEmpty else { return ([:], []) }

        let delimiter = Data("--\(boundary)".utf8)
        let headerSep = Data([13, 10, 13, 10])
        var fields: [String: String] = [:]
        var files: [MultipartFile] = []

        var searchStart = body.startIndex
        var ranges: [Range<Data.Index>] = []
        while searchStart < body.endIndex, let found = body.range(of: delimiter, options: [], in: searchStart..<body.endIndex) {
            ranges.append(found)
            searchStart = found.upperBound
        }
        guard ranges.count >= 2 else { return ([:], []) }

        for i in 0..<(ranges.count - 1) {
            var partStart = ranges[i].upperBound
            let partEndRaw = ranges[i + 1].lowerBound
            // Skip leading \r\n after boundary
            if partStart + 2 <= partEndRaw, body[partStart] == 13, body[partStart + 1] == 10 {
                partStart += 2
            } else if partStart + 2 <= partEndRaw, body[partStart] == 45, body[partStart + 1] == 45 {
                break // closing --
            }
            // Strip trailing \r\n before next boundary
            var partEnd = partEndRaw
            if partEnd >= partStart + 2, body[partEnd - 2] == 13, body[partEnd - 1] == 10 {
                partEnd -= 2
            }
            guard partStart < partEnd else { continue }
            guard let sep = body.range(of: headerSep, options: [], in: partStart..<partEnd) else { continue }

            let headerData = body.subdata(in: partStart..<sep.lowerBound)
            let contentData = body.subdata(in: sep.upperBound..<partEnd)
            guard let headerStr = String(data: headerData, encoding: .utf8) else { continue }

            var disposition = ""
            var partContentType = "application/octet-stream"
            for line in headerStr.components(separatedBy: "\r\n") {
                let low = line.lowercased()
                if low.hasPrefix("content-disposition:") {
                    disposition = String(line.dropFirst("content-disposition:".count)).trimmingCharacters(in: .whitespaces)
                } else if low.hasPrefix("content-type:") {
                    partContentType = String(line.dropFirst("content-type:".count)).trimmingCharacters(in: .whitespaces)
                }
            }

            let name = extractHeaderParam(disposition, key: "name") ?? ""
            if let filename = extractHeaderParam(disposition, key: "filename") {
                if !filename.isEmpty {
                    files.append(MultipartFile(fieldName: name, filename: filename, contentType: partContentType, data: contentData))
                }
            } else if !name.isEmpty {
                fields[name] = String(data: contentData, encoding: .utf8) ?? ""
            }
        }
        return (fields, files)
    }

    private static func extractHeaderParam(_ header: String, key: String) -> String? {
        for piece in header.split(separator: ";") {
            let trimmed = piece.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("\(key.lowercased())=") {
                var val = String(trimmed.dropFirst(key.count + 1)).trimmingCharacters(in: .whitespaces)
                if val.hasPrefix("\"") && val.hasSuffix("\"") && val.count >= 2 {
                    val = String(val.dropFirst().dropLast())
                }
                return val
            }
        }
        return nil
    }

    // MARK: - Pure-Swift Sanitizers, Formatters & Validators

    static func matchesRegex(_ text: String, pattern: String) -> Bool {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return re.firstMatch(in: text, options: [], range: range) != nil
    }

    static func slugifyChannel(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while s.hasPrefix("#") { s.removeFirst() }
        if let re = try? NSRegularExpression(pattern: "[^a-z0-9_-]+") {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..<s.endIndex, in: s), withTemplate: "-")
        }
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return String(s.prefix(32)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    static func sanitizeFolderName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = String(trimmed.unicodeScalars.filter { sc in
            sc != "/" && sc != "\\" && sc.value >= 0x20 && sc.value != 0x7f
        })
        return String(filtered.prefix(80))
    }

    static func sanitizeFilename(_ raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\\", with: "/")
        let base = (normalized.split(separator: "/").last.map(String.init) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = String(base.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7f })
        return cleaned.isEmpty ? "attachment.bin" : (cleaned.count > 180 ? String(cleaned.prefix(160)) + String(cleaned.suffix(20)) : cleaned)
    }

    static func parseAddressList(_ raw: String) -> [String]? {
        let parts = raw.split(whereSeparator: { $0 == "," || $0 == ";" }).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        for p in parts {
            guard matchesRegex(p, pattern: "^[^@\\s\\r\\n,]+@[^@\\s\\r\\n,]+\\.[^@\\s\\r\\n,]+$") else { return nil }
        }
        return parts
    }

    static func sanitizeEmailHTML(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var out = trimmed
        for tag in ["script", "style", "iframe", "object", "embed", "svg"] {
            if let re = try? NSRegularExpression(pattern: "<\(tag)[^>]*>[\\s\\S]*?</\(tag)>", options: [.caseInsensitive]) {
                out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..<out.endIndex, in: out), withTemplate: "")
            }
        }
        // Strip inline event handlers (on*=...) and javascript: URLs
        if let re = try? NSRegularExpression(pattern: "\\son[a-z]+\\s*=\\s*(\"[^\"]*\"|'[^']*'|[^\\s>]+)", options: [.caseInsensitive]) {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..<out.endIndex, in: out), withTemplate: "")
        }
        if let re = try? NSRegularExpression(pattern: "javascript\\s*:", options: [.caseInsensitive]) {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..<out.endIndex, in: out), withTemplate: "")
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func stripHTMLToText(_ raw: String) -> String {
        var out = raw
        if let re = try? NSRegularExpression(pattern: "<(script|style)[^>]*>[\\s\\S]*?</\\1>", options: [.caseInsensitive]) {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..<out.endIndex, in: out), withTemplate: "")
        }
        if let re = try? NSRegularExpression(pattern: "<br\\s*/?>", options: [.caseInsensitive]) {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..<out.endIndex, in: out), withTemplate: "\n")
        }
        if let re = try? NSRegularExpression(pattern: "</(p|div|li|tr|h[1-6]|blockquote)>", options: [.caseInsensitive]) {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..<out.endIndex, in: out), withTemplate: "\n")
        }
        if let re = try? NSRegularExpression(pattern: "<[^>]+>") {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..<out.endIndex, in: out), withTemplate: "")
        }
        out = out
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func getDrivePreviewInfo(filename: String, contentType: String) -> (String, String) {
        let ext = "." + URL(fileURLWithPath: filename).pathExtension.lowercased()
        let ct = (contentType.split(separator: ";").first.map(String.init) ?? "").trimmingCharacters(in: .whitespaces).lowercased()

        // Never render active HTML/SVG inline (XSS prevention)
        if [".html", ".htm", ".xhtml", ".svg", ".svgz"].contains(ext) || ["text/html", "application/xhtml+xml", "image/svg+xml"].contains(ct) {
            return ("", "")
        }
        let imgExts: [String: String] = [
            ".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg",
            ".gif": "image/gif", ".webp": "image/webp", ".bmp": "image/bmp", ".ico": "image/x-icon"
        ]
        if let m = imgExts[ext] { return ("image", m) }
        if Set(imgExts.values).contains(ct) { return ("image", ct) }
        if ext == ".pdf" || ct == "application/pdf" { return ("pdf", "application/pdf") }

        let textExts: Set<String> = [".txt", ".md", ".csv", ".json", ".log", ".swift", ".py", ".js", ".css", ".sql", ".yml", ".yaml", ".ini", ".conf", ".sh"]
        let textMimes: Set<String> = ["text/plain", "text/csv", "text/markdown", "application/json"]
        if textExts.contains(ext) || textMimes.contains(ct) { return ("text", "text/plain; charset=utf-8") }
        return ("", "")
    }

    static func guessMimeType(for filename: String) -> String {
        BuiltInWebServer.mimeType(for: URL(fileURLWithPath: filename))
    }

    static func extractCountryCode(rawCC: String, location: String) -> String {
        let cc = rawCC.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if cc.count == 2 && cc.allSatisfy({ $0.isASCII && $0.isLetter }) { return cc }
        let trimmed = location.trimmingCharacters(in: .whitespacesAndNewlines)
        if let re = try? NSRegularExpression(pattern: "\\(([A-Z]{2})\\)\\s*$"),
           let m = re.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)),
           let r = Range(m.range(at: 1), in: trimmed) {
            return String(trimmed[r])
        }
        return ""
    }

    static func extractCountryName(location: String, cc: String) -> String {
        var cleaned = location.trimmingCharacters(in: .whitespacesAndNewlines)
        if let re = try? NSRegularExpression(pattern: "\\s*\\([A-Z]{2}\\)\\s*$") {
            cleaned = re.stringByReplacingMatches(in: cleaned, range: NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned), withTemplate: "")
        }
        let parts = cleaned.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let last = parts.last { return last }
        return cc.isEmpty ? "Unknown" : cc
    }

    static func fmtUtcTs(_ ts: Int64) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
    }

    static func fmtHMS(_ seconds: Int64) -> String {
        let s = max(0, seconds)
        let hrs = s / 3600
        let mins = (s % 3600) / 60
        let secs = s % 60
        return String(format: "%02lld:%02lld:%02lld", hrs, mins, secs)
    }

    static func csvEscape(_ raw: String) -> String {
        if raw.contains(",") || raw.contains("\"") || raw.contains("\n") || raw.contains("\r") {
            return "\"" + raw.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return raw
    }

    static func urlSafeToken(byteCount: Int) -> String {
        let data = Data(ZigveeCrypto.randomBytes(count: byteCount))
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func extractInt64(_ raw: Any?) -> Int64? {
        if let v = raw as? Int64 { return v }
        if let v = raw as? Int { return Int64(v) }
        if let v = raw as? NSNumber { return v.int64Value }
        if let s = raw as? String { return Int64(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    static func extractBool(_ raw: Any?) -> Bool? {
        if let b = raw as? Bool { return b }
        if let n = raw as? NSNumber { return n.boolValue }
        if let s = raw as? String {
            let low = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if ["1", "true", "yes"].contains(low) { return true }
            if ["0", "false", "no"].contains(low) { return false }
        }
        return nil
    }

    // MARK: - Fail2Ban CLI Event Logger, Cached GeoIP Resolver & Log Importer

    /// Parses Fail2Ban durations like "1800", "30m", "1h", "1d" into integer seconds.
    static func parseFail2BanDuration(_ raw: String) -> Int {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty else { return 0 }
        if let exact = Int(s) { return max(0, exact) }
        let suffix = s.last
        let numStr = String(s.dropLast())
        guard let num = Int(numStr) else { return 0 }
        switch suffix {
        case "s": return max(0, num)
        case "m": return max(0, num * 60)
        case "h": return max(0, num * 3600)
        case "d": return max(0, num * 86_400)
        case "w": return max(0, num * 604_800)
        default: return 0
        }
    }

    static func isPrivateOrReservedIP(_ rawIP: String) -> Bool {
        let ip = rawIP.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !ip.isEmpty else { return true }
        if ip == "::1" || ip == "::" || ip.hasPrefix("fc") || ip.hasPrefix("fd") || ip.hasPrefix("fe80:") || ip.hasPrefix("ff") {
            return true
        }
        let v4Str = ip.hasPrefix("::ffff:") ? String(ip.dropFirst("::ffff:".count)) : ip
        let parts = v4Str.split(separator: ".").compactMap { Int($0) }
        if parts.count == 4 && v4Str.split(separator: ".").count == 4 {
            let (a, b) = (parts[0], parts[1])
            if a == 0 || a == 10 || a == 127 || a >= 224 { return true }
            if a == 169 && b == 254 { return true }
            if a == 172 && (16...31).contains(b) { return true }
            if a == 192 && b == 168 { return true }
            if a == 100 && (64...127).contains(b) { return true }
            return false
        }
        return false
    }

    static func fetchGeoIPOnline(ip: String) -> (location: String, countryCode: String, isp: String) {
        let cleanIP = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanIP.isEmpty else { return ("Unknown", "", "") }
        if isPrivateOrReservedIP(cleanIP) {
            return ("Private / Reserved", "", "")
        }
        if ProcessInfo.processInfo.environment["ZIGVEE_GEOIP_LOOKUP"] == "0" {
            return ("", "", "")
        }

        func syncGETJSON(_ urlString: String) -> [String: Any]? {
            guard let url = URL(string: urlString) else { return nil }
            var req = URLRequest(url: url, timeoutInterval: 4.0)
            req.setValue("zigvee-geoip/1.0", forHTTPHeaderField: "User-Agent")
            let sem = DispatchSemaphore(value: 0)
            final class Box: @unchecked Sendable { var data: Data? }
            let box = Box()
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 4.0
            cfg.timeoutIntervalForResource = 5.0
            let session = URLSession(configuration: cfg)
            defer { session.invalidateAndCancel() }
            session.dataTask(with: req) { d, _, _ in
                box.data = d
                sem.signal()
            }.resume()
            _ = sem.wait(timeout: .now() + 5.0)
            guard let d = box.data else { return nil }
            return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
        }

        let encoded = cleanIP.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleanIP
        // 1. Primary: ipwho.is (HTTPS, no key required)
        if let data = syncGETJSON("https://ipwho.is/\(encoded)"),
           Self.extractBool(data["success"]) == true {
            let parts = [data["city"], data["region"], data["country"]]
                .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let cc = ((data["country_code"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            var loc = parts.isEmpty ? (cc.isEmpty ? "Unknown" : cc) : parts.joined(separator: ", ")
            if !cc.isEmpty && !loc.contains("(\(cc))") { loc = "\(loc) (\(cc))" }
            let conn = (data["connection"] as? [String: Any]) ?? [:]
            let isp = (((conn["isp"] as? String) ?? (conn["org"] as? String)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return (String(loc.prefix(160)), String(cc.prefix(8)), String(isp.prefix(120)))
        }

        // 2. Fallback: ip-api.com
        if let data = syncGETJSON("http://ip-api.com/json/\(encoded)?fields=status,country,countryCode,regionName,city,isp"),
           (data["status"] as? String)?.lowercased() == "success" {
            let parts = [data["city"], data["regionName"], data["country"]]
                .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let cc = ((data["countryCode"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            var loc = parts.isEmpty ? (cc.isEmpty ? "Unknown" : cc) : parts.joined(separator: ", ")
            if !cc.isEmpty && !loc.contains("(\(cc))") { loc = "\(loc) (\(cc))" }
            let isp = ((data["isp"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return (String(loc.prefix(160)), String(cc.prefix(8)), String(isp.prefix(120)))
        }

        return ("", "", "")
    }

    func resolveGeoIP(ip: String, allowNetwork: Bool = true) -> (location: String, countryCode: String, isp: String) {
        if let row = queryRow("SELECT location, country_code, isp FROM geoip_cache WHERE ip = ?", [.text(ip)]) {
            let loc = row.string("location")
            if !loc.isEmpty {
                return (loc, row.string("country_code"), row.string("isp"))
            }
        }
        guard allowNetwork else { return ("", "", "") }
        let res = Self.fetchGeoIPOnline(ip: ip)
        if !res.location.isEmpty {
            _ = try? runSQL("""
                INSERT INTO geoip_cache (ip, location, country_code, isp, looked_up_at)
                VALUES (?, ?, ?, ?, CURRENT_TIMESTAMP)
                ON CONFLICT(ip) DO UPDATE SET
                    location = excluded.location,
                    country_code = excluded.country_code,
                    isp = excluded.isp,
                    looked_up_at = CURRENT_TIMESTAMP
                """, [.text(ip), .text(res.location), .text(res.countryCode), .text(res.isp)])
        }
        return res
    }

    func logFail2BanEvent(
        jail: String,
        action: String,
        ip: String,
        failures: Int = 0,
        bantime: Int = 0,
        details: String = "",
        createdAt: String? = nil,
        location: String = "",
        isp: String = "",
        allowNetwork: Bool = true
    ) throws {
        let cleanJail = jail.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAction = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanIP = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanJail.isEmpty, !cleanAction.isEmpty, !cleanIP.isEmpty else {
            throw NSError(domain: "WebSuiteAPI", code: 400, userInfo: [NSLocalizedDescriptionKey: "Required: --jail, --action, --ip"])
        }
        let cleanDetails = String(details.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        var finalLoc = String(location.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
        var finalISP = String(isp.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))

        if !finalLoc.isEmpty {
            let cc = Self.extractCountryCode(rawCC: "", location: finalLoc)
            _ = try? runSQL("""
                INSERT INTO geoip_cache (ip, location, country_code, isp, looked_up_at)
                VALUES (?, ?, ?, ?, CURRENT_TIMESTAMP)
                ON CONFLICT(ip) DO UPDATE SET
                    location = excluded.location,
                    country_code = CASE WHEN excluded.country_code != '' THEN excluded.country_code ELSE geoip_cache.country_code END,
                    isp = CASE WHEN excluded.isp != '' THEN excluded.isp ELSE geoip_cache.isp END,
                    looked_up_at = CURRENT_TIMESTAMP
                """, [.text(cleanIP), .text(finalLoc), .text(cc), .text(finalISP)])
        } else {
            let resolved = resolveGeoIP(ip: cleanIP, allowNetwork: allowNetwork)
            finalLoc = resolved.location
            if finalISP.isEmpty { finalISP = resolved.isp }
        }

        if let ts = createdAt, !ts.isEmpty {
            if queryRow("SELECT 1 FROM fail2ban_events WHERE jail = ? AND action = ? AND ip = ? AND created_at = ?", [.text(cleanJail), .text(cleanAction), .text(cleanIP), .text(ts)]) != nil {
                if !finalLoc.isEmpty {
                    _ = try? runSQL("UPDATE fail2ban_events SET location = ?, isp = ? WHERE ip = ? AND (location = '' OR location IS NULL)", [.text(finalLoc), .text(finalISP), .text(cleanIP)])
                }
                return
            }
            _ = try runSQL("""
                INSERT INTO fail2ban_events (jail, action, ip, failures, bantime, details, location, isp, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [.text(cleanJail), .text(cleanAction), .text(cleanIP), .int(Int64(failures)), .int(Int64(bantime)), .text(cleanDetails), .text(finalLoc), .text(finalISP), .text(ts)])
        } else {
            _ = try runSQL("""
                INSERT INTO fail2ban_events (jail, action, ip, failures, bantime, details, location, isp)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, [.text(cleanJail), .text(cleanAction), .text(cleanIP), .int(Int64(failures)), .int(Int64(bantime)), .text(cleanDetails), .text(finalLoc), .text(finalISP)])
        }
    }

    func importFail2BanLog(lines: [String], allowNetwork: Bool = true) -> Int {
        guard let re = try? NSRegularExpression(pattern: #"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}),\d+\s+fail2ban\.actions\s+\[\d+\]:\s+NOTICE\s+\[([^\]]+)\]\s+(Restore Ban|Ban|Unban)\s+(\S+)"#) else {
            return 0
        }
        var count = 0
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let m = re.firstMatch(in: line, range: NSRange(line.startIndex..<line.endIndex, in: line)),
                  m.numberOfRanges >= 5,
                  let r1 = Range(m.range(at: 1), in: line),
                  let r2 = Range(m.range(at: 2), in: line),
                  let r3 = Range(m.range(at: 3), in: line),
                  let r4 = Range(m.range(at: 4), in: line) else { continue }
            let ts = String(line[r1])
            let jail = String(line[r2])
            let rawAction = String(line[r3])
            let ip = String(line[r4])
            let act = rawAction.lowercased() == "unban" ? "unban" : "ban"
            let note = rawAction == "Restore Ban" ? "Restored ban" : ""
            if (try? logFail2BanEvent(jail: jail, action: act, ip: ip, details: note, createdAt: ts, allowNetwork: allowNetwork)) != nil {
                count += 1
            }
        }
        return count
    }

    func backfillFail2BanGeoIP() -> Int {
        let rows = queryRows("SELECT DISTINCT ip FROM fail2ban_events WHERE location = '' OR location IS NULL")
        var updated = 0
        for r in rows {
            let ip = r.string("ip")
            guard !ip.isEmpty else { continue }
            let res = resolveGeoIP(ip: ip, allowNetwork: true)
            if !res.location.isEmpty {
                let ch = (try? runSQL("UPDATE fail2ban_events SET location = ?, isp = ? WHERE ip = ? AND (location = '' OR location IS NULL)", [.text(res.location), .text(res.isp), .text(ip)]))?.changes ?? 0
                updated += ch
            }
        }
        return updated
    }
}
