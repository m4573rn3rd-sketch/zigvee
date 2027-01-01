#if canImport(SQLite3)
import SQLite3
#elseif canImport(CSQLite)
import CSQLite
#endif
import Foundation

private let ZIGVEE_SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

enum ZigveeDatabaseError: LocalizedError {
    case openFailed(String)
    case execFailed(String)
    case prepareFailed(String)
    case stepFailed(String)

    var errorDescription: String? {
        switch self {
        case .openFailed(let msg): return "SQLite open failed: \(msg)"
        case .execFailed(let msg): return "SQLite exec failed: \(msg)"
        case .prepareFailed(let msg): return "SQLite prepare failed: \(msg)"
        case .stepFailed(let msg): return "SQLite step failed: \(msg)"
        }
    }
}

/// Thread-safe, cross-platform (macOS, Windows, Linux) SQLite WAL database for `zigvee.db`.
/// Stores settings, API keys, MCP servers, Markdown memory notes, folders, conversations,
/// studio media metadata, singer profiles, token usage, tool logs, and MCP task history.
final class ZigveeDatabase: @unchecked Sendable {
    let databaseURL: URL
    private let lock = NSRecursiveLock()
    private var db: OpaquePointer?

    private static let sharedLock = NSLock()
    private static var sharedCache: [String: ZigveeDatabase] = [:]

    static var defaultDatabaseURL: URL {
        if let env = ProcessInfo.processInfo.environment["ZIGVEE_DB_PATH"],
           !env.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return expandPath(env)
        }
        return expandPath("~/Documents/Zigvee/zigvee.db")
    }

    static func shared(at url: URL = defaultDatabaseURL) throws -> ZigveeDatabase {
        let std = url.standardizedFileURL
        sharedLock.lock()
        defer { sharedLock.unlock() }
        if let existing = sharedCache[std.path] {
            return existing
        }
        let created = try ZigveeDatabase(url: std)
        sharedCache[std.path] = created
        return created
    }

    init(url: URL) throws {
        self.databaseURL = url.standardizedFileURL
        try createParentDirectory()
        try openDatabase()
        applyPosixPermissions()
        try setPRAGMAs()
        try createSchemaTables()
        try execRaw("PRAGMA user_version = 1;")
        // Forward-compatible column addition if opening an existing v1 db without folders.icon
        try? execRaw("ALTER TABLE folders ADD COLUMN icon TEXT NOT NULL DEFAULT '';")
    }

    deinit {
        close()
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        if let handle = db {
            _ = sqlite3_wal_checkpoint_v2(handle, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
            sqlite3_close(handle)
            db = nil
        }
    }

    private func createParentDirectory() throws {
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
    }

    private func openDatabase() throws {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let msg = handle.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "code \(rc)"
            if let handle { sqlite3_close(handle) }
            throw ZigveeDatabaseError.openFailed("\(databaseURL.path): \(msg)")
        }
        self.db = opened
    }

    private func applyPosixPermissions() {
        #if !os(Windows)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: databaseURL.path)
        #endif
    }

    private func setPRAGMAs() throws {
        try execRaw("""
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        PRAGMA foreign_keys = ON;
        PRAGMA busy_timeout = 5000;
        """)
    }

    private func createSchemaTables() throws {
        try execRaw("""
        CREATE TABLE IF NOT EXISTS kv_store (
            namespace TEXT NOT NULL,
            key TEXT NOT NULL,
            value_json TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            PRIMARY KEY(namespace, key)
        );

        CREATE TABLE IF NOT EXISTS api_keys (
            provider TEXT PRIMARY KEY,
            api_key TEXT NOT NULL,
            selected_model TEXT NOT NULL DEFAULT '',
            updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS mcp_servers (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            url TEXT NOT NULL,
            api_key TEXT NOT NULL DEFAULT '',
            model_name TEXT NOT NULL DEFAULT '',
            enabled INTEGER NOT NULL DEFAULT 1,
            updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS memory_notes (
            topic TEXT PRIMARY KEY,
            content TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS folders (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            color TEXT NOT NULL DEFAULT '',
            icon TEXT NOT NULL DEFAULT '',
            sort_order INTEGER NOT NULL DEFAULT 0,
            updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS conversations (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            folder_id TEXT NOT NULL DEFAULT '',
            provider TEXT NOT NULL DEFAULT '',
            model TEXT NOT NULL DEFAULT '',
            pinned INTEGER NOT NULL DEFAULT 0,
            tags_json TEXT NOT NULL DEFAULT '[]',
            payload_json TEXT NOT NULL,
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_conversations_updated ON conversations(updated_at DESC);

        CREATE TABLE IF NOT EXISTS media_items (
            id TEXT PRIMARY KEY,
            kind TEXT NOT NULL,
            title TEXT NOT NULL,
            prompt TEXT NOT NULL DEFAULT '',
            model TEXT NOT NULL DEFAULT '',
            file_path TEXT NOT NULL DEFAULT '',
            metadata_json TEXT NOT NULL DEFAULT '{}',
            favorite INTEGER NOT NULL DEFAULT 0,
            created_at TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_media_kind_created ON media_items(kind, created_at DESC);

        CREATE TABLE IF NOT EXISTS singer_profiles (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            payload_json TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS token_usage (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            provider TEXT NOT NULL,
            model TEXT NOT NULL,
            prompt_tokens INTEGER NOT NULL,
            completion_tokens INTEGER NOT NULL,
            created_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS tool_log (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            tool_name TEXT NOT NULL,
            status TEXT NOT NULL,
            summary TEXT NOT NULL,
            payload_json TEXT NOT NULL DEFAULT '{}',
            created_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS mcp_tasks (
            id TEXT PRIMARY KEY,
            kind TEXT NOT NULL,
            label TEXT NOT NULL,
            prompt TEXT NOT NULL DEFAULT '',
            status TEXT NOT NULL,
            stage TEXT NOT NULL DEFAULT '',
            error TEXT NOT NULL DEFAULT '',
            created_at TEXT NOT NULL,
            started_at TEXT NOT NULL DEFAULT '',
            finished_at TEXT NOT NULL DEFAULT ''
        );

        CREATE TABLE IF NOT EXISTS model_benchmarks (
            id TEXT PRIMARY KEY,
            model_name TEXT NOT NULL,
            model_path TEXT NOT NULL,
            quant_type TEXT NOT NULL DEFAULT '',
            file_size_bytes INTEGER NOT NULL DEFAULT 0,
            ctx_size INTEGER NOT NULL DEFAULT 4096,
            prompt_tokens INTEGER NOT NULL DEFAULT 0,
            generated_tokens INTEGER NOT NULL DEFAULT 0,
            prompt_tps REAL NOT NULL DEFAULT 0,
            gen_tps REAL NOT NULL DEFAULT 0,
            ttft_ms REAL NOT NULL DEFAULT 0,
            elapsed_seconds REAL NOT NULL DEFAULT 0,
            host_platform TEXT NOT NULL DEFAULT '',
            created_at TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_model_benchmarks_created ON model_benchmarks(created_at DESC);

        CREATE TABLE IF NOT EXISTS rag_documents (
            id TEXT PRIMARY KEY,
            source_type TEXT NOT NULL,
            source_id TEXT NOT NULL,
            title TEXT NOT NULL,
            path TEXT NOT NULL DEFAULT '',
            content_hash TEXT NOT NULL DEFAULT '',
            chunk_count INTEGER NOT NULL DEFAULT 0,
            updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS rag_chunks (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            doc_id TEXT NOT NULL,
            source_type TEXT NOT NULL,
            source_id TEXT NOT NULL,
            title TEXT NOT NULL,
            path TEXT NOT NULL DEFAULT '',
            chunk_index INTEGER NOT NULL DEFAULT 0,
            content TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_rag_chunks_doc ON rag_chunks(doc_id);

        CREATE TABLE IF NOT EXISTS rag_vectors (
            chunk_id INTEGER PRIMARY KEY,
            vector BLOB NOT NULL
        );

        CREATE TABLE IF NOT EXISTS autoloop_features (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            category TEXT NOT NULL,
            status TEXT NOT NULL,
            commit_sha TEXT NOT NULL DEFAULT '',
            target_file TEXT NOT NULL DEFAULT '',
            description TEXT NOT NULL DEFAULT '',
            rationale TEXT NOT NULL DEFAULT '',
            created_at TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS autoloop_errors (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            task_id TEXT NOT NULL,
            task_title TEXT NOT NULL,
            target_file TEXT NOT NULL DEFAULT '',
            attempt INTEGER NOT NULL DEFAULT 1,
            stage TEXT NOT NULL,
            model TEXT NOT NULL DEFAULT '',
            error_summary TEXT NOT NULL,
            error_detail TEXT NOT NULL DEFAULT '',
            candidate_snippet TEXT NOT NULL DEFAULT '',
            created_at TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_autoloop_errors_created ON autoloop_errors(created_at DESC);
        CREATE INDEX IF NOT EXISTS idx_autoloop_errors_task ON autoloop_errors(task_id, stage);

        CREATE TABLE IF NOT EXISTS schema_migrations (
            id TEXT PRIMARY KEY,
            release_id TEXT NOT NULL DEFAULT '',
            up_sql TEXT NOT NULL DEFAULT '',
            down_sql TEXT NOT NULL DEFAULT '',
            applied_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS hot_modules (
            name TEXT PRIMARY KEY,
            current_version TEXT NOT NULL DEFAULT '',
            current_path TEXT NOT NULL DEFAULT '',
            current_sha256 TEXT NOT NULL DEFAULT '',
            old_version TEXT NOT NULL DEFAULT '',
            old_path TEXT NOT NULL DEFAULT '',
            state_json TEXT NOT NULL DEFAULT '{}',
            updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS hot_upgrades (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            release_id TEXT NOT NULL,
            from_version TEXT NOT NULL,
            to_version TEXT NOT NULL,
            status TEXT NOT NULL,
            summary TEXT NOT NULL DEFAULT '',
            phases_json TEXT NOT NULL DEFAULT '[]',
            created_at TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_hot_upgrades_created ON hot_upgrades(created_at DESC);

        CREATE TABLE IF NOT EXISTS hot_patches (
            patch_id TEXT PRIMARY KEY,
            version TEXT NOT NULL,
            status TEXT NOT NULL,
            description TEXT NOT NULL DEFAULT '',
            backup_path TEXT NOT NULL DEFAULT '',
            files_json TEXT NOT NULL DEFAULT '[]',
            applied_at TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS jepa_models (
            model_id TEXT PRIMARY KEY,
            latent_dim INTEGER NOT NULL DEFAULT 64,
            ema_decay REAL NOT NULL DEFAULT 0.99,
            training_steps INTEGER NOT NULL DEFAULT 0,
            avg_energy REAL NOT NULL DEFAULT 0,
            weights_json TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS jepa_memories (
            id TEXT PRIMARY KEY,
            state_text TEXT NOT NULL,
            action_text TEXT NOT NULL DEFAULT '',
            outcome_text TEXT NOT NULL DEFAULT '',
            reward REAL NOT NULL DEFAULT 0,
            tags TEXT NOT NULL DEFAULT '',
            state_vec_json TEXT NOT NULL,
            outcome_vec_json TEXT NOT NULL DEFAULT '[]',
            created_at TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_jepa_memories_created ON jepa_memories(created_at DESC);

        CREATE TABLE IF NOT EXISTS jepa_evals (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            kind TEXT NOT NULL,
            context_preview TEXT NOT NULL DEFAULT '',
            candidate_preview TEXT NOT NULL DEFAULT '',
            prediction_energy REAL NOT NULL DEFAULT 0,
            grounding_energy REAL NOT NULL DEFAULT 0,
            total_cost REAL NOT NULL DEFAULT 0,
            verdict TEXT NOT NULL DEFAULT '',
            created_at TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_jepa_evals_created ON jepa_evals(created_at DESC);

        CREATE TABLE IF NOT EXISTS mcp_users (
            username TEXT PRIMARY KEY,
            password_hash TEXT NOT NULL,
            updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS mcp_sessions (
            token TEXT PRIMARY KEY,
            username TEXT NOT NULL,
            expires_at TEXT NOT NULL,
            created_at TEXT NOT NULL
        );
        """)
        // Enable SQLite FTS5 virtual table for instant BM25 full-text RAG search (graceful if unavailable)
        try? execRaw("""
        CREATE VIRTUAL TABLE IF NOT EXISTS rag_fts USING fts5(
            doc_id UNINDEXED,
            source_type UNINDEXED,
            source_id UNINDEXED,
            title,
            path UNINDEXED,
            content,
            tokenize='porter unicode61'
        );
        """)
    }

    private func execRaw(_ sql: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let text = errMsg.map { String(cString: $0) } ?? "code \(rc)"
            if let errMsg { sqlite3_free(errMsg) }
            throw ZigveeDatabaseError.execFailed(text)
        }
    }

    private func lastError(_ handle: OpaquePointer?) -> String {
        handle.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "unknown sqlite error"
    }

    private func colString(_ stmt: OpaquePointer?, _ index: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: ptr)
    }

    private func isoNow(_ date: Date = Date()) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    // MARK: - Key-Value Store (settings, workspace, storage paths, JSON blobs)

    func setKV(namespace: String, key: String, json: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = "INSERT OR REPLACE INTO kv_store (namespace, key, value_json, updated_at) VALUES (?, ?, ?, ?)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, namespace, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, key, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, json, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, isoNow(), -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func getKV(namespace: String, key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return nil }
        let sql = "SELECT value_json FROM kv_store WHERE namespace = ? AND key = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, namespace, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, key, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return colString(stmt, 0)
    }

    func deleteKV(namespace: String, key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = "DELETE FROM kv_store WHERE namespace = ? AND key = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, namespace, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, key, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func listKV(namespace: String) -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [:] }
        let sql = "SELECT key, value_json FROM kv_store WHERE namespace = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, namespace, -1, ZIGVEE_SQLITE_TRANSIENT)
        var out: [String: String] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            out[colString(stmt, 0)] = colString(stmt, 1)
        }
        return out
    }

    // MARK: - API Keys

    func upsertAPIKey(provider: String, apiKey: String, selectedModel: String = "") throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = "INSERT OR REPLACE INTO api_keys (provider, api_key, selected_model, updated_at) VALUES (?, ?, ?, ?)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, provider, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, apiKey, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, selectedModel, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, isoNow(), -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func getAPIKey(provider: String) -> (apiKey: String, selectedModel: String)? {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return nil }
        let sql = "SELECT api_key, selected_model FROM api_keys WHERE provider = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, provider, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return (colString(stmt, 0), colString(stmt, 1))
    }

    func listAPIKeys() -> [String: (apiKey: String, selectedModel: String)] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [:] }
        let sql = "SELECT provider, api_key, selected_model FROM api_keys"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(stmt) }
        var out: [String: (apiKey: String, selectedModel: String)] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            out[colString(stmt, 0)] = (colString(stmt, 1), colString(stmt, 2))
        }
        return out
    }

    func deleteAPIKey(provider: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = "DELETE FROM api_keys WHERE provider = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, provider, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    // MARK: - MCP Servers

    func upsertMCPServer(id: String, name: String, url: String, apiKey: String, modelName: String, enabled: Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = "INSERT OR REPLACE INTO mcp_servers (id, name, url, api_key, model_name, enabled, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, name, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, url, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, apiKey, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, modelName, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 6, enabled ? 1 : 0)
        sqlite3_bind_text(stmt, 7, isoNow(), -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func listMCPServers() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [] }
        let sql = "SELECT id, name, url, api_key, model_name, enabled, updated_at FROM mcp_servers ORDER BY name ASC"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append([
                "id": colString(stmt, 0),
                "name": colString(stmt, 1),
                "url": colString(stmt, 2),
                "apiKey": colString(stmt, 3),
                "modelName": colString(stmt, 4),
                "isEnabled": sqlite3_column_int(stmt, 5) != 0,
                "updatedAt": colString(stmt, 6)
            ])
        }
        return out
    }

    func deleteMCPServer(id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = "DELETE FROM mcp_servers WHERE id = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func replaceMCPServers(_ servers: [[String: Any]]) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        try execRaw("BEGIN IMMEDIATE;")
        do {
            try execRaw("DELETE FROM mcp_servers;")
            let sql = "INSERT INTO mcp_servers (id, name, url, api_key, model_name, enabled, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw ZigveeDatabaseError.prepareFailed(lastError(handle))
            }
            defer { sqlite3_finalize(stmt) }
            let now = isoNow()
            for s in servers {
                let id = (s["id"] as? String) ?? UUID().uuidString
                let name = (s["name"] as? String) ?? "MCP Server"
                let url = (s["url"] as? String) ?? ""
                let apiKey = (s["apiKey"] as? String) ?? ""
                let modelName = (s["modelName"] as? String) ?? ""
                let enabled = (s["isEnabled"] as? Bool) ?? true
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, id, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, name, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, url, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 4, apiKey, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 5, modelName, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_int(stmt, 6, enabled ? 1 : 0)
                sqlite3_bind_text(stmt, 7, now, -1, ZIGVEE_SQLITE_TRANSIENT)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw ZigveeDatabaseError.stepFailed(lastError(handle))
                }
            }
            try execRaw("COMMIT;")
        } catch {
            try? execRaw("ROLLBACK;")
            throw error
        }
    }

    // MARK: - Markdown Memory Notes (inside zigvee.db)

    func upsertMemoryNote(topic: String, content: String, updatedAt: Date = Date()) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = "INSERT OR REPLACE INTO memory_notes (topic, content, updated_at) VALUES (?, ?, ?)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, topic, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, content, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, isoNow(updatedAt), -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func getMemoryNote(topic: String) -> (content: String, updatedAt: String)? {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return nil }
        let sql = "SELECT content, updated_at FROM memory_notes WHERE topic = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, topic, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return (colString(stmt, 0), colString(stmt, 1))
    }

    func listMemoryNotes() -> [(topic: String, content: String, updatedAt: String)] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [] }
        let sql = "SELECT topic, content, updated_at FROM memory_notes ORDER BY CASE WHEN topic = 'MEMORY.md' THEN 0 ELSE 1 END, lower(topic) ASC"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [(String, String, String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append((colString(stmt, 0), colString(stmt, 1), colString(stmt, 2)))
        }
        return out
    }

    func deleteMemoryNote(topic: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = "DELETE FROM memory_notes WHERE topic = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, topic, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    // MARK: - Folders

    func replaceFolders(_ folders: [[String: Any]]) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        try execRaw("BEGIN IMMEDIATE;")
        do {
            try execRaw("DELETE FROM folders;")
            let sql = "INSERT INTO folders (id, name, color, icon, sort_order, updated_at) VALUES (?, ?, ?, ?, ?, ?)"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw ZigveeDatabaseError.prepareFailed(lastError(handle))
            }
            defer { sqlite3_finalize(stmt) }
            let now = isoNow()
            for (idx, f) in folders.enumerated() {
                let id = (f["id"] as? String) ?? UUID().uuidString
                let name = (f["name"] as? String) ?? "Folder"
                let color = (f["colorHex"] as? String) ?? (f["color"] as? String) ?? ""
                let icon = (f["icon"] as? String) ?? ""
                let order = (f["sortOrder"] as? Int) ?? idx
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, id, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, name, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, color, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 4, icon, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_int(stmt, 5, Int32(order))
                sqlite3_bind_text(stmt, 6, now, -1, ZIGVEE_SQLITE_TRANSIENT)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw ZigveeDatabaseError.stepFailed(lastError(handle))
                }
            }
            try execRaw("COMMIT;")
        } catch {
            try? execRaw("ROLLBACK;")
            throw error
        }
    }

    func listFolders() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [] }
        let sql = "SELECT id, name, color, icon, sort_order FROM folders ORDER BY sort_order ASC, lower(name) ASC"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            var row: [String: Any] = [
                "id": colString(stmt, 0),
                "name": colString(stmt, 1),
                "sortOrder": Int(sqlite3_column_int(stmt, 4))
            ]
            let color = colString(stmt, 2)
            if !color.isEmpty {
                row["color"] = color
                row["colorHex"] = color
            }
            let icon = colString(stmt, 3)
            if !icon.isEmpty {
                row["icon"] = icon
            }
            out.append(row)
        }
        return out
    }

    // MARK: - Conversations

    func upsertConversation(
        id: String,
        title: String,
        folderId: String = "",
        provider: String = "",
        model: String = "",
        pinned: Bool = false,
        tagsJSON: String = "[]",
        payloadJSON: String,
        createdAt: String? = nil,
        updatedAt: String? = nil
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = """
        INSERT OR REPLACE INTO conversations
        (id, title, folder_id, provider, model, pinned, tags_json, payload_json, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        let now = isoNow()
        sqlite3_bind_text(stmt, 1, id, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, title, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, folderId, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, provider, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, model, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 6, pinned ? 1 : 0)
        sqlite3_bind_text(stmt, 7, tagsJSON, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 8, payloadJSON, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 9, createdAt ?? now, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 10, updatedAt ?? now, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func getConversationPayload(id: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return nil }
        let sql = "SELECT payload_json FROM conversations WHERE id = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return colString(stmt, 0)
    }

    func listConversationPayloads() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [] }
        let sql = "SELECT payload_json FROM conversations ORDER BY pinned DESC, updated_at DESC"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(colString(stmt, 0))
        }
        return out
    }

    func deleteConversation(id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = "DELETE FROM conversations WHERE id = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func searchConversations(query: String, limit: Int = 50) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [] }

        // Replace special characters in the query
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "!", with: "!!")
            .replacingOccurrences(of: "%", with: "!%")
            .replacingOccurrences(of: "_", with: "!_")

        let q = "%\(words)%"
        let sql = """
        SELECT payload_json FROM conversations
        WHERE title LIKE ? ESCAPE '!'
           OR tags_json LIKE ? ESCAPE '!'
           OR payload_json LIKE ? ESCAPE '!'
        ORDER BY updated_at DESC
        LIMIT ?
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, q, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, q, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, q, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 4, Int32(max(1, limit)))
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(colString(stmt, 0))
        }
        return out
    }

    // MARK: - Media Library Items (Picture, Video, Music Studios)

    func upsertMediaItem(
        id: String,
        kind: String,
        title: String,
        prompt: String = "",
        model: String = "",
        filePath: String = "",
        metadataJSON: String = "{}",
        favorite: Bool = false,
        createdAt: String? = nil
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = """
        INSERT OR REPLACE INTO media_items
        (id, kind, title, prompt, model, file_path, metadata_json, favorite, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, kind, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, title, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, prompt, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, model, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 6, filePath, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 7, metadataJSON, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 8, favorite ? 1 : 0)
        sqlite3_bind_text(stmt, 9, createdAt ?? isoNow(), -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func listMediaItems(kind: String? = nil) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [] }
        let sql = kind != nil
            ? "SELECT id, kind, title, prompt, model, file_path, metadata_json, favorite, created_at FROM media_items WHERE kind = ? ORDER BY created_at DESC"
            : "SELECT id, kind, title, prompt, model, file_path, metadata_json, favorite, created_at FROM media_items ORDER BY created_at DESC"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        if let kind {
            sqlite3_bind_text(stmt, 1, kind, -1, ZIGVEE_SQLITE_TRANSIENT)
        }
        var out: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append([
                "id": colString(stmt, 0),
                "kind": colString(stmt, 1),
                "title": colString(stmt, 2),
                "prompt": colString(stmt, 3),
                "model": colString(stmt, 4),
                "filePath": colString(stmt, 5),
                "metadataJSON": colString(stmt, 6),
                "favorite": sqlite3_column_int(stmt, 7) != 0,
                "createdAt": colString(stmt, 8)
            ])
        }
        return out
    }

    func deleteMediaItem(id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = "DELETE FROM media_items WHERE id = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func replaceMediaItems(_ items: [(id: String, kind: String, title: String, prompt: String, model: String, filePath: String, metadataJSON: String, favorite: Bool, createdAt: String)], forKind: String? = nil) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        try execRaw("BEGIN IMMEDIATE;")
        do {
            if let forKind {
                var delStmt: OpaquePointer?
                guard sqlite3_prepare_v2(handle, "DELETE FROM media_items WHERE kind = ?", -1, &delStmt, nil) == SQLITE_OK else {
                    throw ZigveeDatabaseError.prepareFailed(lastError(handle))
                }
                defer { sqlite3_finalize(delStmt) }
                sqlite3_bind_text(delStmt, 1, forKind, -1, ZIGVEE_SQLITE_TRANSIENT)
                guard sqlite3_step(delStmt) == SQLITE_DONE else {
                    throw ZigveeDatabaseError.stepFailed(lastError(handle))
                }
            } else {
                try execRaw("DELETE FROM media_items;")
            }
            let sql = """
            INSERT OR REPLACE INTO media_items
            (id, kind, title, prompt, model, file_path, metadata_json, favorite, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw ZigveeDatabaseError.prepareFailed(lastError(handle))
            }
            defer { sqlite3_finalize(stmt) }
            for item in items {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, item.id, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, item.kind, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, item.title, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 4, item.prompt, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 5, item.model, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 6, item.filePath, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 7, item.metadataJSON, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_int(stmt, 8, item.favorite ? 1 : 0)
                sqlite3_bind_text(stmt, 9, item.createdAt, -1, ZIGVEE_SQLITE_TRANSIENT)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw ZigveeDatabaseError.stepFailed(lastError(handle))
                }
            }
            try execRaw("COMMIT;")
        } catch {
            try? execRaw("ROLLBACK;")
            throw error
        }
    }

    // MARK: - Singer Profiles, Token Usage & Tool Logs

    func replaceSingerProfiles(_ profiles: [(id: String, name: String, payloadJSON: String)]) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        try execRaw("BEGIN IMMEDIATE;")
        do {
            try execRaw("DELETE FROM singer_profiles;")
            let sql = "INSERT INTO singer_profiles (id, name, payload_json, updated_at) VALUES (?, ?, ?, ?)"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw ZigveeDatabaseError.prepareFailed(lastError(handle))
            }
            defer { sqlite3_finalize(stmt) }
            let now = isoNow()
            for p in profiles {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, p.id, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, p.name, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, p.payloadJSON, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 4, now, -1, ZIGVEE_SQLITE_TRANSIENT)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw ZigveeDatabaseError.stepFailed(lastError(handle))
                }
            }
            try execRaw("COMMIT;")
        } catch {
            try? execRaw("ROLLBACK;")
            throw error
        }
    }

    func listSingerProfilePayloads() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [] }
        let sql = "SELECT payload_json FROM singer_profiles ORDER BY rowid ASC"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(colString(stmt, 0))
        }
        return out
    }

    func insertTokenUsage(provider: String, model: String = "", promptTokens: Int, completionTokens: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = "INSERT INTO token_usage (provider, model, prompt_tokens, completion_tokens, created_at) VALUES (?, ?, ?, ?, ?)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, provider, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, model, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 3, Int64(promptTokens))
        sqlite3_bind_int64(stmt, 4, Int64(completionTokens))
        sqlite3_bind_text(stmt, 5, isoNow(), -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func insertToolLog(toolName: String, status: String, summary: String, payloadJSON: String = "{}") throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = "INSERT INTO tool_log (tool_name, status, summary, payload_json, created_at) VALUES (?, ?, ?, ?, ?)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, toolName, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, status, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, summary, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, payloadJSON, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, isoNow(), -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    // MARK: - MCP Task Queue Persistence

    func upsertMCPTask(
        id: String,
        kind: String,
        label: String,
        prompt: String,
        status: String,
        stage: String,
        error: String = "",
        createdAt: String,
        startedAt: String = "",
        finishedAt: String = ""
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = """
        INSERT OR REPLACE INTO mcp_tasks
        (id, kind, label, prompt, status, stage, error, created_at, started_at, finished_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, kind, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, label, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, prompt, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, status, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 6, stage, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 7, error, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 8, createdAt, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 9, startedAt, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 10, finishedAt, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func listRecentMCPTasks(limit: Int = 30) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [] }
        let sql = "SELECT id, kind, label, prompt, status, stage, error, created_at, started_at, finished_at FROM mcp_tasks ORDER BY created_at DESC LIMIT ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
        var out: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            var row: [String: Any] = [
                "id": colString(stmt, 0),
                "kind": colString(stmt, 1),
                "label": colString(stmt, 2),
                "prompt": colString(stmt, 3),
                "status": colString(stmt, 4),
                "stage": colString(stmt, 5),
                "created_at": colString(stmt, 7)
            ]
            let err = colString(stmt, 6)
            if !err.isEmpty { row["error"] = err }
            let st = colString(stmt, 8)
            if !st.isEmpty { row["started_at"] = st }
            let fin = colString(stmt, 9)
            if !fin.isEmpty { row["finished_at"] = fin }
            out.append(row)
        }
        return out
    }

    // MARK: - Model Optimizer Benchmarks

    func insertModelBenchmark(_ record: ModelBenchmarkRecord) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = """
        INSERT OR REPLACE INTO model_benchmarks
        (id, model_name, model_path, quant_type, file_size_bytes, ctx_size, prompt_tokens, generated_tokens,
         prompt_tps, gen_tps, ttft_ms, elapsed_seconds, host_platform, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, record.id, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, record.modelName, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, record.modelPath, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, record.quantType, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 5, record.fileSizeBytes)
        sqlite3_bind_int(stmt, 6, Int32(record.ctxSize))
        sqlite3_bind_int(stmt, 7, Int32(record.promptTokens))
        sqlite3_bind_int(stmt, 8, Int32(record.generatedTokens))
        sqlite3_bind_double(stmt, 9, record.promptTokPerSec)
        sqlite3_bind_double(stmt, 10, record.genTokPerSec)
        sqlite3_bind_double(stmt, 11, record.ttftMs)
        sqlite3_bind_double(stmt, 12, record.elapsedSeconds)
        sqlite3_bind_text(stmt, 13, record.hostPlatform, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 14, record.createdAt, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func listModelBenchmarks(limit: Int = 50) -> [ModelBenchmarkRecord] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [] }
        let sql = """
        SELECT id, model_name, model_path, quant_type, file_size_bytes, ctx_size, prompt_tokens, generated_tokens,
               prompt_tps, gen_tps, ttft_ms, elapsed_seconds, host_platform, created_at
        FROM model_benchmarks ORDER BY created_at DESC LIMIT ?
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
        var out: [ModelBenchmarkRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(ModelBenchmarkRecord(
                id: colString(stmt, 0),
                modelName: colString(stmt, 1),
                modelPath: colString(stmt, 2),
                quantType: colString(stmt, 3),
                fileSizeBytes: sqlite3_column_int64(stmt, 4),
                ctxSize: Int(sqlite3_column_int(stmt, 5)),
                promptTokens: Int(sqlite3_column_int(stmt, 6)),
                generatedTokens: Int(sqlite3_column_int(stmt, 7)),
                promptTokPerSec: sqlite3_column_double(stmt, 8),
                genTokPerSec: sqlite3_column_double(stmt, 9),
                ttftMs: sqlite3_column_double(stmt, 10),
                elapsedSeconds: sqlite3_column_double(stmt, 11),
                hostPlatform: colString(stmt, 12),
                createdAt: colString(stmt, 13)
            ))
        }
        return out
    }

    // MARK: - SQLite FTS5 + Local RAG Index

    func upsertRAGDocument(
        docId: String,
        sourceType: String,
        sourceId: String,
        title: String,
        path: String,
        contentHash: String,
        chunks: [String]
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let now = isoNow()
        try execRaw("BEGIN IMMEDIATE;")
        do {
            // Remove previous chunks for this docId
            for delSQL in ["DELETE FROM rag_vectors WHERE chunk_id IN (SELECT id FROM rag_chunks WHERE doc_id = ?)", "DELETE FROM rag_chunks WHERE doc_id = ?", "DELETE FROM rag_fts WHERE doc_id = ?"] {
                var delStmt: OpaquePointer?
                if sqlite3_prepare_v2(handle, delSQL, -1, &delStmt, nil) == SQLITE_OK {
                    defer { sqlite3_finalize(delStmt) }
                    sqlite3_bind_text(delStmt, 1, docId, -1, ZIGVEE_SQLITE_TRANSIENT)
                    _ = sqlite3_step(delStmt)
                }
            }

            // Upsert document record
            let docSQL = """
            INSERT OR REPLACE INTO rag_documents (id, source_type, source_id, title, path, content_hash, chunk_count, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """
            var docStmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, docSQL, -1, &docStmt, nil) == SQLITE_OK else {
                throw ZigveeDatabaseError.prepareFailed(lastError(handle))
            }
            defer { sqlite3_finalize(docStmt) }
            sqlite3_bind_text(docStmt, 1, docId, -1, ZIGVEE_SQLITE_TRANSIENT)
            sqlite3_bind_text(docStmt, 2, sourceType, -1, ZIGVEE_SQLITE_TRANSIENT)
            sqlite3_bind_text(docStmt, 3, sourceId, -1, ZIGVEE_SQLITE_TRANSIENT)
            sqlite3_bind_text(docStmt, 4, title, -1, ZIGVEE_SQLITE_TRANSIENT)
            sqlite3_bind_text(docStmt, 5, path, -1, ZIGVEE_SQLITE_TRANSIENT)
            sqlite3_bind_text(docStmt, 6, contentHash, -1, ZIGVEE_SQLITE_TRANSIENT)
            sqlite3_bind_int(docStmt, 7, Int32(chunks.count))
            sqlite3_bind_text(docStmt, 8, now, -1, ZIGVEE_SQLITE_TRANSIENT)
            guard sqlite3_step(docStmt) == SQLITE_DONE else {
                throw ZigveeDatabaseError.stepFailed(lastError(handle))
            }

            // Insert chunks into rag_chunks and rag_fts
            let chunkSQL = "INSERT INTO rag_chunks (doc_id, source_type, source_id, title, path, chunk_index, content, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)"
            var chunkStmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, chunkSQL, -1, &chunkStmt, nil) == SQLITE_OK else {
                throw ZigveeDatabaseError.prepareFailed(lastError(handle))
            }
            defer { sqlite3_finalize(chunkStmt) }

            var ftsStmt: OpaquePointer?
            let hasFTS = sqlite3_prepare_v2(handle, "INSERT INTO rag_fts (doc_id, source_type, source_id, title, path, content) VALUES (?, ?, ?, ?, ?, ?)", -1, &ftsStmt, nil) == SQLITE_OK
            defer { if let ftsStmt { sqlite3_finalize(ftsStmt) } }

            for (idx, chunk) in chunks.enumerated() {
                sqlite3_reset(chunkStmt)
                sqlite3_clear_bindings(chunkStmt)
                sqlite3_bind_text(chunkStmt, 1, docId, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(chunkStmt, 2, sourceType, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(chunkStmt, 3, sourceId, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(chunkStmt, 4, title, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(chunkStmt, 5, path, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_int(chunkStmt, 6, Int32(idx))
                sqlite3_bind_text(chunkStmt, 7, chunk, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(chunkStmt, 8, now, -1, ZIGVEE_SQLITE_TRANSIENT)
                guard sqlite3_step(chunkStmt) == SQLITE_DONE else {
                    throw ZigveeDatabaseError.stepFailed(lastError(handle))
                }

                if hasFTS, let ftsStmt {
                    sqlite3_reset(ftsStmt)
                    sqlite3_clear_bindings(ftsStmt)
                    sqlite3_bind_text(ftsStmt, 1, docId, -1, ZIGVEE_SQLITE_TRANSIENT)
                    sqlite3_bind_text(ftsStmt, 2, sourceType, -1, ZIGVEE_SQLITE_TRANSIENT)
                    sqlite3_bind_text(ftsStmt, 3, sourceId, -1, ZIGVEE_SQLITE_TRANSIENT)
                    sqlite3_bind_text(ftsStmt, 4, title, -1, ZIGVEE_SQLITE_TRANSIENT)
                    sqlite3_bind_text(ftsStmt, 5, path, -1, ZIGVEE_SQLITE_TRANSIENT)
                    sqlite3_bind_text(ftsStmt, 6, chunk, -1, ZIGVEE_SQLITE_TRANSIENT)
                    _ = sqlite3_step(ftsStmt)
                }
            }
            try execRaw("COMMIT;")
        } catch {
            try? execRaw("ROLLBACK;")
            throw error
        }
    }

    func deleteRAGDocument(docId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        try execRaw("BEGIN IMMEDIATE;")
        do {
            for sql in [
                "DELETE FROM rag_vectors WHERE chunk_id IN (SELECT id FROM rag_chunks WHERE doc_id = ?)",
                "DELETE FROM rag_documents WHERE id = ?",
                "DELETE FROM rag_chunks WHERE doc_id = ?",
                "DELETE FROM rag_fts WHERE doc_id = ?"
            ] {
                var stmt: OpaquePointer?
                if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK {
                    defer { sqlite3_finalize(stmt) }
                    sqlite3_bind_text(stmt, 1, docId, -1, ZIGVEE_SQLITE_TRANSIENT)
                    _ = sqlite3_step(stmt)
                }
            }
            try execRaw("COMMIT;")
        } catch {
            try? execRaw("ROLLBACK;")
            throw error
        }
    }

    func ragDocuments(sourceType: String) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard let handle = db, sqlite3_prepare_v2(handle, "SELECT title, path, chunk_count, updated_at FROM rag_documents WHERE source_type = ? ORDER BY title COLLATE NOCASE", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sourceType, -1, ZIGVEE_SQLITE_TRANSIENT)
        var out: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(["title": colString(stmt, 0), "path": colString(stmt, 1), "passages": Int(sqlite3_column_int64(stmt, 2)), "updatedAt": colString(stmt, 3)])
        }
        return out
    }

    /// Passages that have no meaning vector yet.
    func chunksWithoutVectors(sourceType: String, limit: Int) -> [(id: Int64, content: String)] {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard let handle = db, sqlite3_prepare_v2(handle, "SELECT id, content FROM rag_chunks WHERE source_type = ? AND id NOT IN (SELECT chunk_id FROM rag_vectors) ORDER BY id LIMIT ?", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sourceType, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 2, Int64(limit))
        var out: [(id: Int64, content: String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW { out.append((sqlite3_column_int64(stmt, 0), colString(stmt, 1))) }
        return out
    }

    @discardableResult
    func setRAGVector(chunkID: Int64, vector: [Float]) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        // The passage may have been removed while its vector was being made.
        guard let handle = db, sqlite3_prepare_v2(handle, "INSERT OR REPLACE INTO rag_vectors (chunk_id, vector) SELECT id, ?2 FROM rag_chunks WHERE id = ?1", -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, chunkID)
        return vector.withUnsafeBytes { bytes in
            sqlite3_bind_blob(stmt, 2, bytes.baseAddress, Int32(bytes.count), ZIGVEE_SQLITE_TRANSIENT)
            return sqlite3_step(stmt) == SQLITE_DONE
        }
    }

    func ragVectors(sourceType: String) -> [(row: [String: Any], vector: [Float])] {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard let handle = db, sqlite3_prepare_v2(handle, "SELECT c.doc_id, c.source_type, c.source_id, c.title, c.path, c.content, v.vector FROM rag_vectors v JOIN rag_chunks c ON c.id = v.chunk_id WHERE c.source_type = ?", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sourceType, -1, ZIGVEE_SQLITE_TRANSIENT)
        var out: [(row: [String: Any], vector: [Float])] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let blob = sqlite3_column_blob(stmt, 6) else { continue }
            var vector = [Float](repeating: 0, count: Int(sqlite3_column_bytes(stmt, 6)) / MemoryLayout<Float>.stride)
            vector.withUnsafeMutableBytes { $0.copyMemory(from: UnsafeRawBufferPointer(start: blob, count: $0.count)) }
            out.append((["docId": colString(stmt, 0), "sourceType": colString(stmt, 1), "sourceId": colString(stmt, 2), "title": colString(stmt, 3), "path": colString(stmt, 4), "content": colString(stmt, 5)], vector))
        }
        return out
    }

    func ragStats() -> (documents: Int, chunks: Int, fts5Available: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return (0, 0, false) }
        func count(_ sql: String) -> Int {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
            return Int(sqlite3_column_int64(stmt, 0))
        }
        var ftsCheck: OpaquePointer?
        let hasFTS = sqlite3_prepare_v2(handle, "SELECT count(*) FROM rag_fts", -1, &ftsCheck, nil) == SQLITE_OK
        if let ftsCheck { sqlite3_finalize(ftsCheck) }
        return (count("SELECT count(*) FROM rag_documents"), count("SELECT count(*) FROM rag_chunks"), hasFTS)
    }

    func searchRAGFTS(ftsQuery: String, fallbackTerms: [String], sourceType: String? = nil, limit: Int = 8) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [] }
        var out: [[String: Any]] = []

        // 1. Primary path: SQLite FTS5 BM25 ranked search with highlighted snippet
        if !ftsQuery.isEmpty {
            let sql: String
            if sourceType != nil {
                sql = """
                SELECT doc_id, source_type, source_id, title, path,
                       snippet(rag_fts, 5, '«', '»', '…', 28) AS snip,
                       content, bm25(rag_fts) AS rank
                FROM rag_fts
                WHERE rag_fts MATCH ? AND source_type = ?
                ORDER BY rank ASC
                LIMIT ?
                """
            } else {
                sql = """
                SELECT doc_id, source_type, source_id, title, path,
                       snippet(rag_fts, 5, '«', '»', '…', 28) AS snip,
                       content, bm25(rag_fts) AS rank
                FROM rag_fts
                WHERE rag_fts MATCH ?
                ORDER BY rank ASC
                LIMIT ?
                """
            }
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, ftsQuery, -1, ZIGVEE_SQLITE_TRANSIENT)
                if let sourceType {
                    sqlite3_bind_text(stmt, 2, sourceType, -1, ZIGVEE_SQLITE_TRANSIENT)
                    sqlite3_bind_int(stmt, 3, Int32(max(1, limit)))
                } else {
                    sqlite3_bind_int(stmt, 2, Int32(max(1, limit)))
                }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    out.append([
                        "docId": colString(stmt, 0),
                        "sourceType": colString(stmt, 1),
                        "sourceId": colString(stmt, 2),
                        "title": colString(stmt, 3),
                        "path": colString(stmt, 4),
                        "snippet": colString(stmt, 5),
                        "content": colString(stmt, 6),
                        "score": -sqlite3_column_double(stmt, 7),
                        "engine": "fts5"
                    ])
                }
                if !out.isEmpty { return out }
            }
        }

        // 2. Fallback LIKE search (if FTS5 wasn't compiled in or query had special symbols)
        guard let firstTerm = fallbackTerms.first, !firstTerm.isEmpty else { return [] }
        let pattern = "%\(firstTerm)%"
        let likeSQL = sourceType != nil
            ? "SELECT doc_id, source_type, source_id, title, path, content FROM rag_chunks WHERE (content LIKE ? COLLATE NOCASE OR title LIKE ? COLLATE NOCASE) AND source_type = ? ORDER BY updated_at DESC LIMIT ?"
            : "SELECT doc_id, source_type, source_id, title, path, content FROM rag_chunks WHERE (content LIKE ? COLLATE NOCASE OR title LIKE ? COLLATE NOCASE) ORDER BY updated_at DESC LIMIT ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, likeSQL, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, pattern, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, pattern, -1, ZIGVEE_SQLITE_TRANSIENT)
        if let sourceType {
            sqlite3_bind_text(stmt, 3, sourceType, -1, ZIGVEE_SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 4, Int32(max(1, limit)))
        } else {
            sqlite3_bind_int(stmt, 3, Int32(max(1, limit)))
        }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let content = colString(stmt, 5)
            out.append([
                "docId": colString(stmt, 0),
                "sourceType": colString(stmt, 1),
                "sourceId": colString(stmt, 2),
                "title": colString(stmt, 3),
                "path": colString(stmt, 4),
                "snippet": String(content.prefix(240)),
                "content": content,
                "score": 1.0,
                "engine": "like"
            ])
        }
        return out
    }

    /// Returns row counts across every table in `zigvee.db` for diagnostics (`--db-stats`).
    func tableCounts() -> [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [:] }
        let tables = [
            "kv_store", "api_keys", "mcp_servers", "memory_notes", "folders",
            "conversations", "media_items", "singer_profiles", "token_usage",
            "tool_log", "mcp_tasks", "model_benchmarks", "rag_documents",
            "rag_chunks", "autoloop_features", "autoloop_errors",
            "schema_migrations", "hot_modules", "hot_upgrades", "hot_patches",
            "jepa_models", "jepa_memories", "jepa_evals",
            "mcp_users", "mcp_sessions"
        ]
        var counts: [String: Int] = [:]
        for table in tables {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, "SELECT count(*) FROM \(table)", -1, &stmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(stmt) }
                if sqlite3_step(stmt) == SQLITE_ROW {
                    counts[table] = Int(sqlite3_column_int64(stmt, 0))
                }
            }
        }
        return counts
    }

    // MARK: - AutoLoop Feature Tracker & Local Token Savings

    func hasModelBenchmark(modelPath: String, ctxSize: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return false }
        let sql = "SELECT 1 FROM model_benchmarks WHERE model_path = ? AND ctx_size = ? LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, modelPath, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 2, Int32(ctxSize))
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    func upsertAutoLoopFeature(
        id: String,
        title: String,
        category: String,
        status: String,
        commitSHA: String = "",
        targetFile: String = "",
        description: String = "",
        rationale: String = ""
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let now = isoNow()
        var existingCreated = now
        var checkStmt: OpaquePointer?
        if sqlite3_prepare_v2(handle, "SELECT created_at FROM autoloop_features WHERE id = ?", -1, &checkStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(checkStmt) }
            sqlite3_bind_text(checkStmt, 1, id, -1, ZIGVEE_SQLITE_TRANSIENT)
            if sqlite3_step(checkStmt) == SQLITE_ROW {
                let c = colString(checkStmt, 0)
                if !c.isEmpty { existingCreated = c }
            }
        }
        let sql = """
        INSERT OR REPLACE INTO autoloop_features
        (id, title, category, status, commit_sha, target_file, description, rationale, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, String(title.prefix(160)), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, category, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, status, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, commitSHA, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 6, String(targetFile.prefix(200)), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 7, String(description.prefix(600)), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 8, String(rationale.prefix(400)), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 9, existingCreated, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 10, now, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func listAutoLoopFeatures(limit: Int = 100, status: String? = nil) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [] }
        let cleanStatus = status?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sql: String
        if !cleanStatus.isEmpty {
            sql = """
            SELECT id, title, category, status, commit_sha, target_file, description, rationale, created_at, updated_at
            FROM autoloop_features WHERE status = ? ORDER BY created_at ASC LIMIT ?
            """
        } else {
            sql = """
            SELECT id, title, category, status, commit_sha, target_file, description, rationale, created_at, updated_at
            FROM autoloop_features ORDER BY updated_at DESC LIMIT ?
            """
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        if !cleanStatus.isEmpty {
            sqlite3_bind_text(stmt, 1, cleanStatus, -1, ZIGVEE_SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 2, Int32(max(1, limit)))
        } else {
            sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
        }
        var out: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append([
                "id": colString(stmt, 0),
                "title": colString(stmt, 1),
                "category": colString(stmt, 2),
                "status": colString(stmt, 3),
                "commitSHA": colString(stmt, 4),
                "targetFile": colString(stmt, 5),
                "description": colString(stmt, 6),
                "rationale": colString(stmt, 7),
                "createdAt": colString(stmt, 8),
                "updatedAt": colString(stmt, 9)
            ])
        }
        return out
    }

    func updateAutoLoopFeatureStatus(id: String, status: String, commitSHA: String? = nil, rationale: String? = nil) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = """
        UPDATE autoloop_features
        SET status = ?,
            commit_sha = COALESCE(?, commit_sha),
            rationale = COALESCE(?, rationale),
            updated_at = ?
        WHERE id = ?
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, status, -1, ZIGVEE_SQLITE_TRANSIENT)
        if let sha = commitSHA {
            sqlite3_bind_text(stmt, 2, sha, -1, ZIGVEE_SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 2)
        }
        if let rat = rationale {
            sqlite3_bind_text(stmt, 3, String(rat.prefix(400)), -1, ZIGVEE_SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 3)
        }
        sqlite3_bind_text(stmt, 4, isoNow(), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, id, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func deleteAutoLoopFeature(id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "DELETE FROM autoloop_features WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func autoLoopFeatureStatusCounts() -> [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [:] }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT status, count(*) FROM autoloop_features GROUP BY status", -1, &stmt, nil) == SQLITE_OK else {
            return [:]
        }
        defer { sqlite3_finalize(stmt) }
        var out: [String: Int] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            out[colString(stmt, 0)] = Int(sqlite3_column_int64(stmt, 1))
        }
        return out
    }

    /// Logs every AutoLoop failure (generate, parse, apply, hygiene, swift_test, idempotency, xcode_test) into `zigvee.db`
    /// so patterns can be audited later to improve prompts, lessons, and guardrails.
    func insertAutoLoopError(
        taskID: String,
        taskTitle: String,
        targetFile: String = "",
        attempt: Int = 1,
        stage: String,
        model: String = "",
        errorSummary: String,
        errorDetail: String = "",
        candidateSnippet: String = ""
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = """
        INSERT INTO autoloop_errors
        (task_id, task_title, target_file, attempt, stage, model, error_summary, error_detail, candidate_snippet, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, String(taskID.prefix(120)), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, String(taskTitle.prefix(200)), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, String(targetFile.prefix(200)), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 4, Int32(max(1, attempt)))
        sqlite3_bind_text(stmt, 5, String(stage.prefix(40)), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 6, String(model.prefix(120)), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 7, String(errorSummary.prefix(800)), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 8, String(errorDetail.prefix(2400)), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 9, String(candidateSnippet.prefix(1800)), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 10, isoNow(), -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func listAutoLoopErrors(limit: Int = 50, taskID: String? = nil) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [] }
        let sql: String
        if taskID != nil {
            sql = """
            SELECT id, task_id, task_title, target_file, attempt, stage, model, error_summary, error_detail, candidate_snippet, created_at
            FROM autoloop_errors WHERE task_id = ? ORDER BY id DESC LIMIT ?
            """
        } else {
            sql = """
            SELECT id, task_id, task_title, target_file, attempt, stage, model, error_summary, error_detail, candidate_snippet, created_at
            FROM autoloop_errors ORDER BY id DESC LIMIT ?
            """
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        if let tid = taskID {
            sqlite3_bind_text(stmt, 1, tid, -1, ZIGVEE_SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 2, Int32(max(1, limit)))
        } else {
            sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
        }
        var out: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append([
                "id": Int(sqlite3_column_int64(stmt, 0)),
                "taskID": colString(stmt, 1),
                "taskTitle": colString(stmt, 2),
                "targetFile": colString(stmt, 3),
                "attempt": Int(sqlite3_column_int(stmt, 4)),
                "stage": colString(stmt, 5),
                "model": colString(stmt, 6),
                "errorSummary": colString(stmt, 7),
                "errorDetail": colString(stmt, 8),
                "candidateSnippet": colString(stmt, 9),
                "createdAt": colString(stmt, 10)
            ])
        }
        return out
    }

    func autoLoopErrorCountsByStage() -> [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [:] }
        let sql = "SELECT stage, count(*) FROM autoloop_errors GROUP BY stage ORDER BY count(*) DESC"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(stmt) }
        var out: [String: Int] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            out[colString(stmt, 0)] = Int(sqlite3_column_int64(stmt, 1))
        }
        return out
    }

    func autoLoopErrorCount(taskID: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return 0 }
        let sql = "SELECT count(*) FROM autoloop_errors WHERE task_id = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, taskID, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// Sums all `local*` rows in `token_usage` and estimates cloud API dollar savings ($3/1M in, $15/1M out).
    func localTokenSavingsSummary() -> (requests: Int, promptTokens: Int, completionTokens: Int, totalTokens: Int, estimatedUSDSaved: Double) {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return (0, 0, 0, 0, 0) }
        let sql = """
        SELECT count(*), COALESCE(SUM(prompt_tokens), 0), COALESCE(SUM(completion_tokens), 0)
        FROM token_usage WHERE provider LIKE 'local%'
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return (0, 0, 0, 0, 0) }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return (0, 0, 0, 0, 0) }
        let reqs = Int(sqlite3_column_int64(stmt, 0))
        let pTok = Int(sqlite3_column_int64(stmt, 1))
        let cTok = Int(sqlite3_column_int64(stmt, 2))
        let estUSD = (Double(pTok) / 1_000_000.0) * 3.0 + (Double(cTok) / 1_000_000.0) * 15.0
        return (reqs, pTok, cTok, pTok + cTok, estUSD)
    }

    // MARK: - Hot Code Swap, Transactional Schema Migrations & Patch Audit

    func schemaUserVersion() -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int(stmt, 0))
    }

    func integrityCheck() -> String {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return "closed" }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA integrity_check;", -1, &stmt, nil) == SQLITE_OK else {
            return "prepare_failed"
        }
        defer { sqlite3_finalize(stmt) }
        var results: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            results.append(colString(stmt, 0))
        }
        return results.isEmpty ? "empty" : results.joined(separator: "; ")
    }

    func checkpointWAL() {
        lock.lock()
        defer { lock.unlock() }
        if let handle = db {
            _ = sqlite3_wal_checkpoint_v2(handle, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
        }
    }

    func listSchemaMigrations(limit: Int = 50) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [] }
        let sql = "SELECT id, release_id, applied_at FROM schema_migrations ORDER BY applied_at DESC LIMIT ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
        var out: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append([
                "id": colString(stmt, 0),
                "release_id": colString(stmt, 1),
                "applied_at": colString(stmt, 2)
            ])
        }
        return out
    }

    func applySQLMigrationsTransactionally(
        releaseID: String,
        migrations: [(id: String, upSQL: String, downSQL: String)]
    ) throws -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        var applied: [String] = []
        try execRaw("BEGIN IMMEDIATE;")
        do {
            for mig in migrations {
                var checkStmt: OpaquePointer?
                guard sqlite3_prepare_v2(handle, "SELECT 1 FROM schema_migrations WHERE id = ?", -1, &checkStmt, nil) == SQLITE_OK else {
                    throw ZigveeDatabaseError.prepareFailed(lastError(handle))
                }
                sqlite3_bind_text(checkStmt, 1, mig.id, -1, ZIGVEE_SQLITE_TRANSIENT)
                let alreadyApplied = (sqlite3_step(checkStmt) == SQLITE_ROW)
                sqlite3_finalize(checkStmt)
                if alreadyApplied { continue }

                try execRaw(mig.upSQL)

                var insStmt: OpaquePointer?
                let insSQL = "INSERT INTO schema_migrations (id, release_id, up_sql, down_sql, applied_at) VALUES (?, ?, ?, ?, ?)"
                guard sqlite3_prepare_v2(handle, insSQL, -1, &insStmt, nil) == SQLITE_OK else {
                    throw ZigveeDatabaseError.prepareFailed(lastError(handle))
                }
                defer { sqlite3_finalize(insStmt) }
                sqlite3_bind_text(insStmt, 1, mig.id, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(insStmt, 2, releaseID, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(insStmt, 3, mig.upSQL, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(insStmt, 4, mig.downSQL, -1, ZIGVEE_SQLITE_TRANSIENT)
                sqlite3_bind_text(insStmt, 5, isoNow(), -1, ZIGVEE_SQLITE_TRANSIENT)
                guard sqlite3_step(insStmt) == SQLITE_DONE else {
                    throw ZigveeDatabaseError.stepFailed(lastError(handle))
                }
                applied.append(mig.id)
            }
            if !applied.isEmpty {
                let nextVer = max(1, schemaUserVersion()) + applied.count
                try execRaw("PRAGMA user_version = \(nextVer);")
            }
            try execRaw("COMMIT;")
        } catch {
            try? execRaw("ROLLBACK;")
            throw error
        }
        return applied
    }

    func upsertHotModule(
        name: String,
        currentVersion: String,
        currentPath: String,
        currentSHA256: String,
        oldVersion: String,
        oldPath: String,
        stateJSON: String
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = """
        INSERT OR REPLACE INTO hot_modules
        (name, current_version, current_path, current_sha256, old_version, old_path, state_json, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, name, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, currentVersion, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, currentPath, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, currentSHA256, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, oldVersion, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 6, oldPath, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 7, stateJSON, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 8, isoNow(), -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    struct HotModuleRow {
        let name: String
        let version: String
        let path: String
        let sha256: String
        let stateJSON: String
    }

    /// Saved hot modules, or nil when they could not be read (callers must not treat that as "none").
    func listHotModules() -> [HotModuleRow]? {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return nil }
        var stmt: OpaquePointer?
        let sql = "SELECT name, current_version, current_path, current_sha256, state_json FROM hot_modules ORDER BY name"
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        var rows: [HotModuleRow] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return rows }
            guard rc == SQLITE_ROW else { return nil }
            rows.append(HotModuleRow(name: colString(stmt, 0), version: colString(stmt, 1), path: colString(stmt, 2),
                                     sha256: colString(stmt, 3), stateJSON: colString(stmt, 4)))
        }
    }

    func deleteHotModule(name: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "DELETE FROM hot_modules WHERE name = ?", -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, name, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw ZigveeDatabaseError.stepFailed(lastError(handle)) }
    }

    func getHotModuleState(name: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT state_json FROM hot_modules WHERE name = ?", -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, name, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return colString(stmt, 0)
    }

    func insertHotUpgradeRecord(
        releaseID: String,
        fromVersion: String,
        toVersion: String,
        status: String,
        summary: String,
        phasesJSON: String
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = """
        INSERT INTO hot_upgrades (release_id, from_version, to_version, status, summary, phases_json, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, releaseID, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, fromVersion, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, toVersion, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, status, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, summary, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 6, phasesJSON, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 7, isoNow(), -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func listHotUpgrades(limit: Int = 25) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [] }
        let sql = "SELECT id, release_id, from_version, to_version, status, summary, phases_json, created_at FROM hot_upgrades ORDER BY id DESC LIMIT ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
        var out: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append([
                "id": Int(sqlite3_column_int64(stmt, 0)),
                "release_id": colString(stmt, 1),
                "from_version": colString(stmt, 2),
                "to_version": colString(stmt, 3),
                "status": colString(stmt, 4),
                "summary": colString(stmt, 5),
                "phases_json": colString(stmt, 6),
                "created_at": colString(stmt, 7)
            ])
        }
        return out
    }

    func upsertHotPatchRecord(
        patchID: String,
        version: String,
        status: String,
        description: String,
        backupPath: String,
        filesJSON: String
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let now = isoNow()
        let sql = """
        INSERT OR REPLACE INTO hot_patches
        (patch_id, version, status, description, backup_path, files_json, applied_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, patchID, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, version, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, status, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, description, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, backupPath, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 6, filesJSON, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 7, now, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 8, now, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func updateHotPatchStatus(patchID: String, status: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = "UPDATE hot_patches SET status = ?, updated_at = ? WHERE patch_id = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, status, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, isoNow(), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, patchID, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func listHotPatches(limit: Int = 25) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [] }
        let sql = "SELECT patch_id, version, status, description, backup_path, files_json, applied_at, updated_at FROM hot_patches ORDER BY updated_at DESC LIMIT ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
        var out: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append([
                "patch_id": colString(stmt, 0),
                "version": colString(stmt, 1),
                "status": colString(stmt, 2),
                "description": colString(stmt, 3),
                "backup_path": colString(stmt, 4),
                "files_json": colString(stmt, 5),
                "applied_at": colString(stmt, 6),
                "updated_at": colString(stmt, 7)
            ])
        }
        return out
    }

    // MARK: - JEPA World Model, Episodic Latent Memory & Critic Telemetry

    func saveJEPAModel(
        modelID: String = "default",
        latentDim: Int,
        emaDecay: Double,
        trainingSteps: Int,
        avgEnergy: Double,
        weightsJSON: String
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = """
        INSERT OR REPLACE INTO jepa_models
        (model_id, latent_dim, ema_decay, training_steps, avg_energy, weights_json, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, modelID, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 2, Int32(latentDim))
        sqlite3_bind_double(stmt, 3, emaDecay)
        sqlite3_bind_int(stmt, 4, Int32(trainingSteps))
        sqlite3_bind_double(stmt, 5, avgEnergy)
        sqlite3_bind_text(stmt, 6, weightsJSON, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 7, isoNow(), -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func loadJEPAModel(modelID: String = "default") -> (latentDim: Int, emaDecay: Double, trainingSteps: Int, avgEnergy: Double, weightsJSON: String, updatedAt: String)? {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return nil }
        let sql = "SELECT latent_dim, ema_decay, training_steps, avg_energy, weights_json, updated_at FROM jepa_models WHERE model_id = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, modelID, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return (
            latentDim: Int(sqlite3_column_int(stmt, 0)),
            emaDecay: sqlite3_column_double(stmt, 1),
            trainingSteps: Int(sqlite3_column_int(stmt, 2)),
            avgEnergy: sqlite3_column_double(stmt, 3),
            weightsJSON: colString(stmt, 4),
            updatedAt: colString(stmt, 5)
        )
    }

    func jepaTrainingSteps(modelID: String = "default") -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT training_steps FROM jepa_models WHERE model_id = ?", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, modelID, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// Replaces only the stored vectors, keeping text and `created_at`.
    func updateJEPAMemoryVectors(id: String, stateVecJSON: String, outcomeVecJSON: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return }
        var stmt: OpaquePointer?
        let sql = "UPDATE jepa_memories SET state_vec_json = ?, outcome_vec_json = ? WHERE id = ?"
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, stateVecJSON, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, outcomeVecJSON, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, id, -1, ZIGVEE_SQLITE_TRANSIENT)
        _ = sqlite3_step(stmt)
    }

    /// Caps automatically recorded episodes and critic evals. Memories saved by hand (no `autoTag`) are never pruned.
    func pruneJEPAHistory(autoTag: String, keep: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return }
        var stmt: OpaquePointer?
        let sql = """
        DELETE FROM jepa_memories WHERE (tags = ?1 OR tags LIKE ?1 || ',%') AND id NOT IN (
            SELECT id FROM jepa_memories WHERE (tags = ?1 OR tags LIKE ?1 || ',%') ORDER BY created_at DESC LIMIT ?2)
        """
        if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, autoTag, -1, ZIGVEE_SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 2, Int32(keep))
            _ = sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        var evals: OpaquePointer?
        if sqlite3_prepare_v2(handle, "DELETE FROM jepa_evals WHERE id <= (SELECT max(id) FROM jepa_evals) - ?", -1, &evals, nil) == SQLITE_OK {
            sqlite3_bind_int(evals, 1, Int32(keep))
            _ = sqlite3_step(evals)
        }
        sqlite3_finalize(evals)
    }

    func upsertJEPAMemory(
        id: String,
        stateText: String,
        actionText: String,
        outcomeText: String,
        reward: Double,
        tags: String,
        stateVecJSON: String,
        outcomeVecJSON: String
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = """
        INSERT OR REPLACE INTO jepa_memories
        (id, state_text, action_text, outcome_text, reward, tags, state_vec_json, outcome_vec_json, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, String(stateText.prefix(20000)), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, String(actionText.prefix(1000)), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, String(outcomeText.prefix(2000)), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 5, reward)
        sqlite3_bind_text(stmt, 6, String(tags.prefix(300)), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 7, stateVecJSON, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 8, outcomeVecJSON, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 9, isoNow(), -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func listJEPAMemories(limit: Int = 200) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [] }
        let sql = """
        SELECT id, state_text, action_text, outcome_text, reward, tags, state_vec_json, outcome_vec_json, created_at
        FROM jepa_memories ORDER BY created_at DESC LIMIT ?
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
        var out: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append([
                "id": colString(stmt, 0),
                "state": colString(stmt, 1),
                "action": colString(stmt, 2),
                "outcome": colString(stmt, 3),
                "reward": sqlite3_column_double(stmt, 4),
                "tags": colString(stmt, 5),
                "state_vec_json": colString(stmt, 6),
                "outcome_vec_json": colString(stmt, 7),
                "created_at": colString(stmt, 8)
            ])
        }
        return out
    }

    func insertJEPAEval(
        kind: String,
        contextPreview: String,
        candidatePreview: String,
        predictionEnergy: Double,
        groundingEnergy: Double,
        totalCost: Double,
        verdict: String
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = """
        INSERT INTO jepa_evals
        (kind, context_preview, candidate_preview, prediction_energy, grounding_energy, total_cost, verdict, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, kind, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, String(contextPreview.prefix(240)), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, String(candidatePreview.prefix(240)), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 4, predictionEnergy)
        sqlite3_bind_double(stmt, 5, groundingEnergy)
        sqlite3_bind_double(stmt, 6, totalCost)
        sqlite3_bind_text(stmt, 7, verdict, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 8, isoNow(), -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func listJEPAEvals(limit: Int = 25) -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return [] }
        let sql = """
        SELECT id, kind, context_preview, candidate_preview, prediction_energy, grounding_energy, total_cost, verdict, created_at
        FROM jepa_evals ORDER BY id DESC LIMIT ?
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
        var out: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append([
                "id": Int(sqlite3_column_int64(stmt, 0)),
                "kind": colString(stmt, 1),
                "context_preview": colString(stmt, 2),
                "candidate_preview": colString(stmt, 3),
                "prediction_energy": sqlite3_column_double(stmt, 4),
                "grounding_energy": sqlite3_column_double(stmt, 5),
                "total_cost": sqlite3_column_double(stmt, 6),
                "verdict": colString(stmt, 7),
                "created_at": colString(stmt, 8)
            ])
        }
        return out
    }

    // MARK: - MCP Server Web Login Users & Sessions (PBKDF2-HMAC-SHA256)

    func upsertMCPUser(username: String, password: String) throws {
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty, !password.isEmpty else {
            throw ZigveeDatabaseError.execFailed("Username and password must not be empty.")
        }
        let hash = ZigveeCrypto.hashPassword(password)
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = "INSERT OR REPLACE INTO mcp_users (username, password_hash, updated_at) VALUES (?, ?, ?)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, cleanUser, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, hash, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, isoNow(), -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
    }

    func verifyMCPUser(username: String, password: String) -> String? {
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty, !password.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT password_hash FROM mcp_users WHERE username = ?", -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, cleanUser, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let storedHash = colString(stmt, 0)
        return ZigveeCrypto.verifyPassword(password, storedHash: storedHash) ? cleanUser : nil
    }

    func createMCPSession(username: String, ttlSeconds: TimeInterval = 30 * 86400) throws -> String {
        let token = ZigveeCrypto.toHex(ZigveeCrypto.randomBytes(count: 32))
        let now = Date()
        let expires = now.addingTimeInterval(ttlSeconds)
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { throw ZigveeDatabaseError.openFailed("Database is closed") }
        let sql = "INSERT INTO mcp_sessions (token, username, expires_at, created_at) VALUES (?, ?, ?, ?)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ZigveeDatabaseError.prepareFailed(lastError(handle))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, token, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, username, -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, isoNow(expires), -1, ZIGVEE_SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, isoNow(now), -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw ZigveeDatabaseError.stepFailed(lastError(handle))
        }
        return token
    }

    func validateMCPSession(token: String) -> String? {
        let clean = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT username, expires_at FROM mcp_sessions WHERE token = ?", -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, clean, -1, ZIGVEE_SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let user = colString(stmt, 0)
        let expStr = colString(stmt, 1)
        if let expDate = ISO8601DateFormatter().date(from: expStr), expDate < Date() {
            return nil
        }
        return user
    }

    func deleteMCPSession(token: String) {
        let clean = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let handle = db else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "DELETE FROM mcp_sessions WHERE token = ?", -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, clean, -1, ZIGVEE_SQLITE_TRANSIENT)
        _ = sqlite3_step(stmt)
    }
}

extension ZigveeDatabase {
    static func validateAPIKey(provider: String, apiKey: String) -> Bool {
        // Check if the provider and apiKey are not empty
        return !provider.isEmpty && !apiKey.isEmpty
    }
}

extension ZigveeDatabase {
    static func sanitizeString(_ input: String) -> String {
        let allowedCharacterSet = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        return input.components(separatedBy: allowedCharacterSet.inverted).joined()
    }
}

extension ZigveeDatabase {
    func topTablesByRowCount(limit: Int = 5) -> [(table: String, count: Int)] {
        let tableCounts = self.tableCounts()
        let sortedTables = tableCounts.sorted { (a, b) in
            if a.value == b.value {
                return a.key < b.key
            }
            return a.value > b.value
        }
        let limitedTables = sortedTables.prefix(max(1, limit))
        return limitedTables.map { (table: $0.key, count: $0.value) }
    }
}
