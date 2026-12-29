#if canImport(SQLite3)
import SQLite3
#elseif canImport(CSQLite)
import CSQLite
#endif
import Foundation

// MARK: - Pure-Swift Cross-Platform SHA-256, HMAC-SHA256 & PBKDF2 (macOS + Linux, zero external crypto deps)

enum ZigveeCrypto {
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
    ]

    static func sha256(_ data: [UInt8]) -> [UInt8] {
        var msg = data
        let bitLen = UInt64(data.count) &* 8
        msg.append(0x80)
        while (msg.count % 64) != 56 {
            msg.append(0x00)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            msg.append(UInt8((bitLen >> shift) & 0xff))
        }

        var h0: UInt32 = 0x6a09e667
        var h1: UInt32 = 0xbb67ae85
        var h2: UInt32 = 0x3c6ef372
        var h3: UInt32 = 0xa54ff53a
        var h4: UInt32 = 0x510e527f
        var h5: UInt32 = 0x9b05688c
        var h6: UInt32 = 0x1f83d9ab
        var h7: UInt32 = 0x5be0cd19

        @inline(__always) func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 {
            (x >> n) | (x << (32 - n))
        }

        var w = [UInt32](repeating: 0, count: 64)
        var offset = 0
        while offset < msg.count {
            for i in 0..<16 {
                let j = offset + i * 4
                w[i] = (UInt32(msg[j]) << 24) | (UInt32(msg[j + 1]) << 16) | (UInt32(msg[j + 2]) << 8) | UInt32(msg[j + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }

            var a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7
            for i in 0..<64 {
                let S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = h &+ S1 &+ ch &+ k[i] &+ w[i]
                let S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = S0 &+ maj
                h = g; g = f; f = e; e = d &+ temp1
                d = c; c = b; b = a; a = temp1 &+ temp2
            }

            h0 = h0 &+ a; h1 = h1 &+ b; h2 = h2 &+ c; h3 = h3 &+ d
            h4 = h4 &+ e; h5 = h5 &+ f; h6 = h6 &+ g; h7 = h7 &+ h
            offset += 64
        }

        var out = [UInt8](repeating: 0, count: 32)
        let hs = [h0, h1, h2, h3, h4, h5, h6, h7]
        for (idx, val) in hs.enumerated() {
            out[idx * 4] = UInt8((val >> 24) & 0xff)
            out[idx * 4 + 1] = UInt8((val >> 16) & 0xff)
            out[idx * 4 + 2] = UInt8((val >> 8) & 0xff)
            out[idx * 4 + 3] = UInt8(val & 0xff)
        }
        return out
    }

    static func hmacSHA256(key: [UInt8], message: [UInt8]) -> [UInt8] {
        var k = key.count > 64 ? sha256(key) : key
        if k.count < 64 {
            k.append(contentsOf: repeatElement(UInt8(0), count: 64 - k.count))
        }
        let oPad = k.map { $0 ^ 0x5c }
        let iPad = k.map { $0 ^ 0x36 }
        return sha256(oPad + sha256(iPad + message))
    }

    static func pbkdf2SHA256(password: String, salt: [UInt8], iterations: Int = 10_000) -> [UInt8] {
        let passBytes = Array(password.utf8)
        var u = hmacSHA256(key: passBytes, message: salt + [0, 0, 0, 1])
        var result = u
        if iterations > 1 {
            for _ in 1..<iterations {
                u = hmacSHA256(key: passBytes, message: u)
                for i in 0..<result.count {
                    result[i] ^= u[i]
                }
            }
        }
        return result
    }

    static func randomBytes(count: Int) -> [UInt8] {
        var rng = SystemRandomNumberGenerator()
        return (0..<count).map { _ in UInt8.random(in: 0...255, using: &rng) }
    }

    static func toHex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func fromHex(_ hex: String) -> [UInt8]? {
        let chars = Array(hex)
        guard chars.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(chars.count / 2)
        for i in stride(from: 0, to: chars.count, by: 2) {
            guard let b = UInt8(String(chars[i..<(i + 2)]), radix: 16) else { return nil }
            out.append(b)
        }
        return out
    }

    static func hashPassword(_ password: String) -> String {
        #if DEBUG
        let iterations = 1_000
        #else
        let iterations = 10_000
        #endif
        let salt = randomBytes(count: 16)
        let dk = pbkdf2SHA256(password: password, salt: salt, iterations: iterations)
        return "pbkdf2_sha256$\(iterations)$\(toHex(salt))$\(toHex(dk))"
    }

    static func verifyPassword(_ password: String, storedHash: String) -> Bool {
        let parts = storedHash.split(separator: "$", omittingEmptySubsequences: false)
        // Native Zigvee format: pbkdf2_sha256$<iterations>$<hex_salt>$<hex_dk>
        if parts.count == 4,
           parts[0] == "pbkdf2_sha256",
           let iterations = Int(parts[1]), iterations > 0,
           let salt = fromHex(String(parts[2])),
           let expected = fromHex(String(parts[3])) {
            let actual = pbkdf2SHA256(password: password, salt: salt, iterations: iterations)
            return constantTimeEqual(actual, expected)
        }
        // Compatibility with Werkzeug pbkdf2:sha256[:iterations]$<utf8_salt>$<hex_dk>
        if parts.count == 3, parts[0].hasPrefix("pbkdf2:sha256") {
            let methodParts = parts[0].split(separator: ":")
            let iterations: Int
            if methodParts.count >= 3, let parsed = Int(methodParts[2]), parsed > 0 {
                iterations = parsed
            } else {
                iterations = 600_000
            }
            let salt = Array(String(parts[1]).utf8)
            guard let expected = fromHex(String(parts[2])) else { return false }
            let actual = pbkdf2SHA256(password: password, salt: salt, iterations: iterations)
            return constantTimeEqual(actual, expected)
        }
        return false
    }

    private static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }
}

// MARK: - SQLite Record & Store

struct SQLiteRecord: Equatable, Sendable {
    let id: Int64
    let collection: String
    let dataJSON: String
    let createdBy: String
    let createdAt: String
    let updatedAt: String

    func toDictionary() -> [String: Any] {
        let parsedData: Any
        if let d = dataJSON.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: d) {
            parsedData = obj
        } else {
            parsedData = dataJSON
        }
        return [
            "id": id,
            "collection": collection,
            "data": parsedData,
            "created_by": createdBy,
            "created_at": createdAt,
            "updated_at": updatedAt
        ]
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Cross-platform (macOS + Linux) thread-safe SQLite store powering Zigvee's web server API.
final class SQLiteStore: @unchecked Sendable {
    let databaseURL: URL
    private let lock = NSLock()
    private var db: OpaquePointer?

    init(databaseURL: URL) throws {
        self.databaseURL = databaseURL
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed (\(rc))"
            if let handle { sqlite3_close(handle) }
            throw NSError(domain: "SQLiteStore", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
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

    private func execLocked(_ sql: String) throws {
        guard let db else {
            throw NSError(domain: "SQLiteStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Database is closed."])
        }
        var errPtr: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errPtr)
        if rc != SQLITE_OK {
            let msg = errPtr.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            if let errPtr { sqlite3_free(errPtr) }
            throw NSError(domain: "SQLiteStore", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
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
            username TEXT UNIQUE NOT NULL COLLATE NOCASE,
            password_hash TEXT NOT NULL,
            role TEXT NOT NULL DEFAULT 'admin',
            status TEXT NOT NULL DEFAULT 'approved',
            is_online INTEGER NOT NULL DEFAULT 0,
            last_seen_at INTEGER NOT NULL DEFAULT 0,
            created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
        );
        """)
        ensureColumnLocked(table: "users", column: "role", definition: "TEXT NOT NULL DEFAULT 'admin'")
        ensureColumnLocked(table: "users", column: "status", definition: "TEXT NOT NULL DEFAULT 'approved'")
        ensureColumnLocked(table: "users", column: "is_online", definition: "INTEGER NOT NULL DEFAULT 0")
        ensureColumnLocked(table: "users", column: "last_seen_at", definition: "INTEGER NOT NULL DEFAULT 0")
        try execLocked("""
        CREATE TABLE IF NOT EXISTS records (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            collection TEXT NOT NULL,
            data_json TEXT NOT NULL,
            created_by TEXT NOT NULL,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );
        """)
        try execLocked("CREATE INDEX IF NOT EXISTS idx_records_collection ON records(collection, id DESC);")
        try execLocked("""
        CREATE TABLE IF NOT EXISTS sessions (
            token TEXT PRIMARY KEY,
            username TEXT NOT NULL,
            expires_at REAL NOT NULL
        );
        """)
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

    private static func isoNow() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date())
    }

    // MARK: - Users & Auth

    func upsertUser(username: String, password: String, role: String = "admin") throws {
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty, !password.isEmpty else {
            throw NSError(domain: "SQLiteStore", code: 400, userInfo: [NSLocalizedDescriptionKey: "Username and password cannot be empty."])
        }
        let hash = ZigveeCrypto.hashPassword(password)
        let now = Self.isoNow()

        lock.lock()
        defer { lock.unlock() }
        guard let db else { throw NSError(domain: "SQLiteStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Database closed."]) }

        let sql = """
        INSERT INTO users (username, password_hash, role, status, created_at)
        VALUES (?, ?, ?, 'approved', ?)
        ON CONFLICT(username) DO UPDATE SET password_hash = excluded.password_hash, role = excluded.role, status = 'approved';
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw NSError(domain: "SQLiteStore", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, cleanUser, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, hash, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 3, role, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 4, now, -1, sqliteTransient)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw NSError(domain: "SQLiteStore", code: 3, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
    }

    func authenticate(username: String, password: String) -> String? {
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty, !password.isEmpty else { return nil }

        lock.lock()
        let storedHash: String? = {
            guard let db else { return nil }
            let sql = "SELECT password_hash FROM users WHERE username = ? LIMIT 1;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, cleanUser, -1, sqliteTransient)
            if sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) {
                return String(cString: cStr)
            }
            return nil
        }()
        lock.unlock()

        guard let storedHash else { return nil }
        return ZigveeCrypto.verifyPassword(password, storedHash: storedHash) ? cleanUser : nil
    }

    func createSession(username: String, ttlSeconds: TimeInterval = 86_400) throws -> String {
        let token = ZigveeCrypto.toHex(ZigveeCrypto.randomBytes(count: 32))
        let expiresAt = Date().timeIntervalSince1970 + ttlSeconds

        lock.lock()
        defer { lock.unlock() }
        guard let db else { throw NSError(domain: "SQLiteStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Database closed."]) }

        // Prune expired sessions opportunistically
        try? execLocked("DELETE FROM sessions WHERE expires_at < \(Date().timeIntervalSince1970);")

        let sql = "INSERT INTO sessions (token, username, expires_at) VALUES (?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw NSError(domain: "SQLiteStore", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, token, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, username, -1, sqliteTransient)
        sqlite3_bind_double(stmt, 3, expiresAt)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw NSError(domain: "SQLiteStore", code: 3, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        return token
    }

    func validateSession(token: String) -> String? {
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else { return nil }

        lock.lock()
        defer { lock.unlock() }
        guard let db else { return nil }

        let sql = "SELECT username, expires_at FROM sessions WHERE token = ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, cleanToken, -1, sqliteTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW, let cUser = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        let exp = sqlite3_column_double(stmt, 1)
        if exp < Date().timeIntervalSince1970 {
            return nil
        }
        return String(cString: cUser)
    }

    // MARK: - Records CRUD

    func insertRecord(collection: String, dataJSON: String, createdBy: String) throws -> SQLiteRecord {
        let now = Self.isoNow()
        lock.lock()
        defer { lock.unlock() }
        guard let db else { throw NSError(domain: "SQLiteStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Database closed."]) }

        let sql = "INSERT INTO records (collection, data_json, created_by, created_at, updated_at) VALUES (?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw NSError(domain: "SQLiteStore", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, collection, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, dataJSON, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 3, createdBy, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 4, now, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 5, now, -1, sqliteTransient)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw NSError(domain: "SQLiteStore", code: 3, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        let rowID = sqlite3_last_insert_rowid(db)
        return SQLiteRecord(
            id: rowID,
            collection: collection,
            dataJSON: dataJSON,
            createdBy: createdBy,
            createdAt: now,
            updatedAt: now
        )
    }

    func listRecords(collection: String? = nil, limit: Int = 100, offset: Int = 0) throws -> [SQLiteRecord] {
        let clampedLimit = max(1, min(1000, limit))
        let clampedOffset = max(0, offset)

        lock.lock()
        defer { lock.unlock() }
        guard let db else { throw NSError(domain: "SQLiteStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Database closed."]) }

        let sql: String
        if collection != nil {
            sql = "SELECT id, collection, data_json, created_by, created_at, updated_at FROM records WHERE collection = ? ORDER BY id DESC LIMIT ? OFFSET ?;"
        } else {
            sql = "SELECT id, collection, data_json, created_by, created_at, updated_at FROM records ORDER BY id DESC LIMIT ? OFFSET ?;"
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw NSError(domain: "SQLiteStore", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        defer { sqlite3_finalize(stmt) }

        if let collection {
            sqlite3_bind_text(stmt, 1, collection, -1, sqliteTransient)
            sqlite3_bind_int(stmt, 2, Int32(clampedLimit))
            sqlite3_bind_int(stmt, 3, Int32(clampedOffset))
        } else {
            sqlite3_bind_int(stmt, 1, Int32(clampedLimit))
            sqlite3_bind_int(stmt, 2, Int32(clampedOffset))
        }

        var out: [SQLiteRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(readRecordRow(stmt))
        }
        return out
    }

    func getRecord(id: Int64, collection: String? = nil) throws -> SQLiteRecord? {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { throw NSError(domain: "SQLiteStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Database closed."]) }

        let sql = collection != nil
            ? "SELECT id, collection, data_json, created_by, created_at, updated_at FROM records WHERE id = ? AND collection = ? LIMIT 1;"
            : "SELECT id, collection, data_json, created_by, created_at, updated_at FROM records WHERE id = ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw NSError(domain: "SQLiteStore", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        if let collection {
            sqlite3_bind_text(stmt, 2, collection, -1, sqliteTransient)
        }
        if sqlite3_step(stmt) == SQLITE_ROW {
            return readRecordRow(stmt)
        }
        return nil
    }

    func updateRecord(id: Int64, collection: String? = nil, dataJSON: String) throws -> SQLiteRecord? {
        let now = Self.isoNow()
        lock.lock()
        defer { lock.unlock() }
        guard let db else { throw NSError(domain: "SQLiteStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Database closed."]) }

        let sql = collection != nil
            ? "UPDATE records SET data_json = ?, updated_at = ? WHERE id = ? AND collection = ?;"
            : "UPDATE records SET data_json = ?, updated_at = ? WHERE id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw NSError(domain: "SQLiteStore", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, dataJSON, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, now, -1, sqliteTransient)
        sqlite3_bind_int64(stmt, 3, id)
        if let collection {
            sqlite3_bind_text(stmt, 4, collection, -1, sqliteTransient)
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw NSError(domain: "SQLiteStore", code: 3, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        guard sqlite3_changes(db) > 0 else { return nil }

        // Read back updated record
        let sel = "SELECT id, collection, data_json, created_by, created_at, updated_at FROM records WHERE id = ? LIMIT 1;"
        var selStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sel, -1, &selStmt, nil) == SQLITE_OK, let selStmt else { return nil }
        defer { sqlite3_finalize(selStmt) }
        sqlite3_bind_int64(selStmt, 1, id)
        if sqlite3_step(selStmt) == SQLITE_ROW {
            return readRecordRow(selStmt)
        }
        return nil
    }

    func deleteRecord(id: Int64, collection: String? = nil) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { throw NSError(domain: "SQLiteStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Database closed."]) }

        let sql = collection != nil
            ? "DELETE FROM records WHERE id = ? AND collection = ?;"
            : "DELETE FROM records WHERE id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw NSError(domain: "SQLiteStore", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, id)
        if let collection {
            sqlite3_bind_text(stmt, 2, collection, -1, sqliteTransient)
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw NSError(domain: "SQLiteStore", code: 3, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        return sqlite3_changes(db) > 0
    }

    func listCollections() throws -> [(name: String, count: Int)] {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { throw NSError(domain: "SQLiteStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Database closed."]) }

        let sql = "SELECT collection, COUNT(*) FROM records GROUP BY collection ORDER BY collection ASC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw NSError(domain: "SQLiteStore", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        defer { sqlite3_finalize(stmt) }
        var out: [(String, Int)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let name = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let count = Int(sqlite3_column_int64(stmt, 1))
            out.append((name, count))
        }
        return out
    }

    private func readRecordRow(_ stmt: OpaquePointer) -> SQLiteRecord {
        let id = sqlite3_column_int64(stmt, 0)
        let col = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
        let dataJSON = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "{}"
        let createdBy = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
        let createdAt = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? ""
        let updatedAt = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? ""
        return SQLiteRecord(
            id: id,
            collection: col,
            dataJSON: dataJSON,
            createdBy: createdBy,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }
}

extension SQLiteStore {
    static func sanitizeSQL(_ sql: String) -> String {
        // Replace potentially harmful characters with their escaped versions
        let escapedSQL = sql.replacingOccurrences(of: "'", with: "''")
        return escapedSQL
    }
}
