#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif
import Foundation

// MARK: - Erlang/OTP-Inspired 3-Level Hot Code Swapping & Zero-Downtime Upgrades
//
// Level 1: Module-Level Hot Code Swapping (HotModuleManager)
//   - BEAM two-version model: Current & Old per module backed by dlopen/dlsym/dlclose.
//   - Active calls finish on Old while new calls immediately route to Current.
//   - Strict two-version purge invariant: loading a 3rd version requires purging Old first
//     (or passing auto_purge_old: true when Old has 0 in-flight calls).
//   - Optional live Swift source compilation (`swiftc -emit-library`) & OTP `code_change/3` hook.
//
// Level 2: Application-Level Stateful Upgrades (AppReleaseHandler — .appup / .relup)
//   - Structured upgrade manifest (`AppUpgradeManifest`) that suspends/drains mutating work,
//     applies transactional SQLite schema migrations & JSON state transforms (`code_change`),
//     hot-swaps modules, optionally triggers zero-downtime binary handoff via `execv` with
//     an inherited listening TCP socket FD (`--mcp-inherit-fd`), and resumes cleanly.
//
// Level 3: System/Runtime Patching (SystemPatchManager — otp_patch_apply & sanity_check)
//   - Verifies `runtime_dependencies` (SemVer range, OS, CPU arch) and SHA-256 checksums,
//     snapshots overwritten files for rollback, applies patch atomically, and runs
//     `sanityCheck()` (SQLite integrity, FTS5, loaded modules, file checksums).

enum HotSwapError: LocalizedError {
    case invalidArgument(String)
    case moduleNotFound(String)
    case purgeRequired(module: String, oldVersion: String, inFlight: Int)
    case oldModuleBusy(module: String, oldVersion: String, inFlight: Int)
    case dlopenFailed(String)
    case symbolMissing(String)
    case compileFailed(String)
    case upgradeFailed(String)
    case dependencyMismatch(String)
    case checksumMismatch(file: String, expected: String, actual: String)
    case pathTraversal(String)
    case sanityCheckFailed([String])
    case unsupportedPlatform(String)

    var errorDescription: String? {
        switch self {
        case .invalidArgument(let m): return m
        case .moduleNotFound(let n): return "Hot module '\(n)' is not loaded."
        case .purgeRequired(let m, let oldV, let n):
            return "BEAM 2-version limit: module '\(m)' already holds Current and Old (\(oldV), \(n) in-flight). Purge Old first (POST /api/v1/hot/purge) before loading a third version."
        case .oldModuleBusy(let m, let oldV, let n):
            return "Cannot purge Old version \(oldV) of '\(m)': \(n) active call(s) still executing (pass force: true to detach)."
        case .dlopenFailed(let m): return "Failed to load dynamic module: \(m)"
        case .symbolMissing(let m): return "Dynamic module missing required C-ABI symbol: \(m)"
        case .compileFailed(let m): return "Swift module compilation failed: \(m)"
        case .upgradeFailed(let m): return "Application upgrade failed: \(m)"
        case .dependencyMismatch(let m): return "Runtime dependency check failed: \(m)"
        case .checksumMismatch(let f, let exp, let act):
            return "SHA-256 mismatch for \(f): expected \(exp), got \(act)."
        case .pathTraversal(let p): return "Unsafe target path rejected: \(p)"
        case .sanityCheckFailed(let errs): return "Sanity check failed: \(errs.joined(separator: "; "))"
        case .unsupportedPlatform(let m): return m
        }
    }
}

// MARK: - SemVer & Runtime Metadata Helpers

enum HotSwapRuntimeInfo {
    static var osName: String {
        #if os(macOS)
        return "macos"
        #elseif os(Linux)
        return "linux"
        #elseif os(Windows)
        return "windows"
        #else
        return "unknown"
        #endif
    }

    static var archName: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    static var sharedLibraryExtension: String {
        #if os(macOS)
        return "dylib"
        #elseif os(Windows)
        return "dll"
        #else
        return "so"
        #endif
    }

    static func sha256Hex(fileAt url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return ZigveeCrypto.toHex(ZigveeCrypto.sha256(Array(data)))
    }

    static func compareSemVer(_ a: String, _ b: String) -> Int {
        func parts(_ s: String) -> [Int] {
            let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "^v", with: "^[vV]", options: .regularExpression)
                .split(separator: "-", maxSplits: 1).first.map(String.init) ?? s
            let nums = clean.split(separator: ".").map { Int($0) ?? 0 }
            return [
                nums.count > 0 ? nums[0] : 0,
                nums.count > 1 ? nums[1] : 0,
                nums.count > 2 ? nums[2] : 0
            ]
        }
        let pa = parts(a)
        let pb = parts(b)
        for i in 0..<3 {
            if pa[i] < pb[i] { return -1 }
            if pa[i] > pb[i] { return 1 }
        }
        return 0
    }

    static func defaultStorageDir() -> URL {
        if let env = ProcessInfo.processInfo.environment["ZIGVEE_HOT_DIR"],
           !env.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return expandPath(env)
        }
        return expandPath("~/Documents/Zigvee/hot_runtime")
    }

    static func findSwiftc() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "/usr/bin/swiftc",
            "/opt/swift/usr/bin/swiftc",
            "\(home)/swift/usr/bin/swiftc",
            "/usr/local/swift/usr/bin/swiftc",
            "/usr/local/bin/swiftc",
            "\(home)/.swiftly/bin/swiftc",
            "\(home)/.local/share/swiftly/bin/swiftc"
        ]
        for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
            return c
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = "\(dir)/swiftc"
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }
}

// MARK: - Level 1: Module-Level Hot Code Swapping (Current & Old Model)

/// C-ABI function pointer types exported by hot-swappable Zigvee modules (`@_cdecl`).
private typealias ZVModuleVersionFn = @convention(c) () -> UnsafePointer<CChar>?
private typealias ZVModuleInvokeFn = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
private typealias ZVModuleCodeChangeFn = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
private typealias ZVModuleFreeFn = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void

final class LoadedHotModuleVersion: @unchecked Sendable {
    let name: String
    let version: String
    let originalPath: String
    let stagedPath: String
    let sha256: String
    let loadedAt: Date
    let handle: UnsafeMutableRawPointer?
    fileprivate let versionFn: ZVModuleVersionFn?
    fileprivate let invokeFn: ZVModuleInvokeFn
    fileprivate let codeChangeFn: ZVModuleCodeChangeFn?
    fileprivate let freeFn: ZVModuleFreeFn?

    var inFlightCalls: Int = 0
    var totalCalls: Int = 0
    var purged: Bool = false

    fileprivate init(
        name: String,
        version: String,
        originalPath: String,
        stagedPath: String,
        sha256: String,
        handle: UnsafeMutableRawPointer?,
        versionFn: ZVModuleVersionFn?,
        invokeFn: ZVModuleInvokeFn,
        codeChangeFn: ZVModuleCodeChangeFn?,
        freeFn: ZVModuleFreeFn?
    ) {
        self.name = name
        self.version = version
        self.originalPath = originalPath
        self.stagedPath = stagedPath
        self.sha256 = sha256
        self.loadedAt = Date()
        self.handle = handle
        self.versionFn = versionFn
        self.invokeFn = invokeFn
        self.codeChangeFn = codeChangeFn
        self.freeFn = freeFn
    }

    func toJSON(slot: String) -> [String: Any] {
        let iso = ISO8601DateFormatter()
        return [
            "slot": slot,
            "name": name,
            "version": version,
            "path": stagedPath,
            "original_path": originalPath,
            "sha256": sha256,
            "loaded_at": iso.string(from: loadedAt),
            "in_flight_calls": inFlightCalls,
            "total_calls": totalCalls,
            "supports_code_change": codeChangeFn != nil
        ]
    }
}

final class HotModuleManager: @unchecked Sendable {
    struct ModuleSlotPair {
        var current: LoadedHotModuleVersion?
        var old: LoadedHotModuleVersion?
        var stateJSON: String = "{}"
    }

    private let lock = NSLock()
    private var slots: [String: ModuleSlotPair] = [:]
    /// Serializes load/unload/sync so a sync never sees a module loaded but not yet saved. Taken before `lock`.
    private let changeLock = NSRecursiveLock()
    private var savedNames: Set<String> = []       // modules seen in `hot_modules`
    private var issues: [String: (sha256: String, message: String)] = [:]
    let storageDir: URL
    private let database: ZigveeDatabase?

    init(storageDir: URL = HotSwapRuntimeInfo.defaultStorageDir(), database: ZigveeDatabase? = nil) {
        self.storageDir = storageDir.standardizedFileURL
        self.database = database
        try? FileManager.default.createDirectory(
            at: storageDir.appendingPathComponent("modules"),
            withIntermediateDirectories: true
        )
    }

    deinit {
        lock.lock()
        let all = slots
        slots.removeAll()
        lock.unlock()
        for (_, pair) in all {
            if let c = pair.current, c.inFlightCalls == 0 { closeHandle(c) }
            if let o = pair.old, o.inFlightCalls == 0 { closeHandle(o) }
        }
    }

    private func sanitizeModuleName(_ raw: String) throws -> String {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 64 else {
            throw HotSwapError.invalidArgument("Module name must be 1–64 characters.")
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        guard clean.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw HotSwapError.invalidArgument("Module name may only contain letters, digits, '_' and '-'.")
        }
        return clean
    }

    private func closeHandle(_ mod: LoadedHotModuleVersion) {
        #if !os(Windows)
        if let h = mod.handle {
            _ = dlclose(h)
        }
        #endif
        // The saved Current copy must outlive this process so the next one can restore it.
        let isSaved = database?.listHotModules()?.contains { $0.path == mod.stagedPath } ?? false
        if !isSaved { try? FileManager.default.removeItem(atPath: mod.stagedPath) }
    }

    private func openDynamicLibrary(name: String, requestedVersion: String?, sourceURL: URL, alreadyStaged: Bool = false) throws -> LoadedHotModuleVersion {
        #if os(Windows)
        throw HotSwapError.unsupportedPlatform("POSIX dlopen hot-module loading is supported on macOS and Linux; Windows uses Level 2/3 upgrades.")
        #else
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw HotSwapError.dlopenFailed("Library file not found at \(sourceURL.path)")
        }
        let sha = try HotSwapRuntimeInfo.sha256Hex(fileAt: sourceURL)
        let ext = sourceURL.pathExtension.isEmpty ? HotSwapRuntimeInfo.sharedLibraryExtension : sourceURL.pathExtension
        let stageDir = storageDir.appendingPathComponent("modules")
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        let uniqueName = "\(name)-\(UUID().uuidString.prefix(8).lowercased()).\(ext)"
        let stagedURL = alreadyStaged ? sourceURL : stageDir.appendingPathComponent(uniqueName)
        if !alreadyStaged { try FileManager.default.copyItem(at: sourceURL, to: stagedURL) }
        func discardStagedCopy() {
            if !alreadyStaged { try? FileManager.default.removeItem(at: stagedURL) }
        }

        guard let handle = dlopen(stagedURL.path, RTLD_NOW | RTLD_LOCAL) else {
            let err = dlerror().map { String(cString: $0) } ?? "unknown dlopen error"
            discardStagedCopy()
            throw HotSwapError.dlopenFailed(err)
        }

        guard let invokeSym = dlsym(handle, "zigvee_module_invoke") else {
            _ = dlclose(handle)
            discardStagedCopy()
            throw HotSwapError.symbolMissing("zigvee_module_invoke")
        }
        let invokeFn = unsafeBitCast(invokeSym, to: ZVModuleInvokeFn.self)
        let versionFn: ZVModuleVersionFn? = dlsym(handle, "zigvee_module_version").map {
            unsafeBitCast($0, to: ZVModuleVersionFn.self)
        }
        let codeChangeFn: ZVModuleCodeChangeFn? = dlsym(handle, "zigvee_module_code_change").map {
            unsafeBitCast($0, to: ZVModuleCodeChangeFn.self)
        }
        let freeFn: ZVModuleFreeFn? = dlsym(handle, "zigvee_module_free").map {
            unsafeBitCast($0, to: ZVModuleFreeFn.self)
        }

        var resolvedVersion = (requestedVersion ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if resolvedVersion.isEmpty, let vFn = versionFn, let cStr = vFn() {
            resolvedVersion = String(cString: cStr)
        }
        if resolvedVersion.isEmpty {
            resolvedVersion = "1.0.0-\(sha.prefix(8))"
        }

        return LoadedHotModuleVersion(
            name: name,
            version: resolvedVersion,
            originalPath: sourceURL.path,
            stagedPath: stagedURL.path,
            sha256: sha,
            handle: handle,
            versionFn: versionFn,
            invokeFn: invokeFn,
            codeChangeFn: codeChangeFn,
            freeFn: freeFn
        )
        #endif
    }

    /// Compiles a Swift source string into a shared library (`.dylib` / `.so`) and hot-loads it into Current.
    func compileAndLoadModule(
        name: String,
        version: String? = nil,
        swiftSource: String,
        autoPurgeOld: Bool = false,
        codeChangeExtra: String? = nil
    ) throws -> [String: Any] {
        #if os(Windows)
        throw HotSwapError.unsupportedPlatform("Live swiftc hot-module compilation is supported on macOS and Linux.")
        #else
        let cleanName = try sanitizeModuleName(name)
        guard let swiftc = HotSwapRuntimeInfo.findSwiftc() else {
            throw HotSwapError.compileFailed("swiftc compiler not found on host PATH.")
        }
        let buildDir = storageDir.appendingPathComponent("build-\(UUID().uuidString.prefix(8).lowercased())")
        try FileManager.default.createDirectory(at: buildDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: buildDir) }

        let srcURL = buildDir.appendingPathComponent("\(cleanName).swift")
        let outURL = buildDir.appendingPathComponent("lib\(cleanName).\(HotSwapRuntimeInfo.sharedLibraryExtension)")
        try swiftSource.write(to: srcURL, atomically: true, encoding: .utf8)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: swiftc)
        proc.arguments = ["-emit-library", "-O", srcURL.path, "-o", outURL.path]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        let outData = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0, FileManager.default.fileExists(atPath: outURL.path) else {
            let msg = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "exit \(proc.terminationStatus)"
            throw HotSwapError.compileFailed(String(msg.prefix(1200)))
        }

        return try loadModule(
            name: cleanName,
            version: version,
            libraryPath: outURL.path,
            autoPurgeOld: autoPurgeOld,
            codeChangeExtra: codeChangeExtra
        )
        #endif
    }

    /// BEAM-style `code:load_file(Module)`:
    /// Promotes newly loaded library to Current, demotes previous Current to Old,
    /// enforces the 2-version purge rule, and invokes optional `code_change/3` state migration.
    func loadModule(
        name: String,
        version: String? = nil,
        libraryPath: String,
        autoPurgeOld: Bool = false,
        codeChangeExtra: String? = nil
    ) throws -> [String: Any] {
        let cleanName = try sanitizeModuleName(name)
        let url = expandPath(libraryPath)
        changeLock.lock()
        defer { changeLock.unlock() }

        // Check BEAM 2-version constraint BEFORE dlopen so we never leak a handle
        var pendingPurge: LoadedHotModuleVersion? = nil
        var priorCurrentVersion: String? = nil
        var priorStateJSON: String = "{}"

        lock.lock()
        let existing = slots[cleanName]
        if let oldMod = existing?.old, existing?.current != nil {
            if autoPurgeOld && oldMod.inFlightCalls == 0 {
                pendingPurge = oldMod
            } else {
                lock.unlock()
                throw HotSwapError.purgeRequired(module: cleanName, oldVersion: oldMod.version, inFlight: oldMod.inFlightCalls)
            }
        }
        priorCurrentVersion = existing?.current?.version
        priorStateJSON = existing?.stateJSON
            ?? database?.getHotModuleState(name: cleanName)
            ?? "{}"
        lock.unlock()

        // Open and verify symbols outside lock
        let loaded = try openDynamicLibrary(name: cleanName, requestedVersion: version, sourceURL: url)

        // Run OTP `code_change/3` callback if exported by the new version
        var migratedState = priorStateJSON
        var codeChangeRan = false
        if let ccFn = loaded.codeChangeFn {
            let fromVer = priorCurrentVersion ?? "0.0.0"
            let stateInput: String
            if let extra = codeChangeExtra, !extra.isEmpty {
                stateInput = Self.mergeCodeChangeInput(stateJSON: priorStateJSON, extraJSON: extra)
            } else {
                stateInput = priorStateJSON
            }
            let outPtr: UnsafeMutablePointer<CChar>? = fromVer.withCString { fPtr in
                stateInput.withCString { sPtr in
                    ccFn(fPtr, sPtr)
                }
            }
            if let ptr = outPtr {
                migratedState = String(cString: ptr)
                if let freeFn = loaded.freeFn {
                    freeFn(ptr)
                } else {
                    free(ptr)
                }
                codeChangeRan = true
            }
        }

        // Atomically promote new -> Current, previous Current -> Old
        var toCloseAfterUnlock: LoadedHotModuleVersion? = nil
        lock.lock()
        var pair = slots[cleanName] ?? ModuleSlotPair()
        if let oldMod = pair.old, pair.current != nil {
            if autoPurgeOld && oldMod.inFlightCalls == 0 {
                toCloseAfterUnlock = oldMod
                pair.old = nil
            } else if pendingPurge == nil {
                lock.unlock()
                closeHandle(loaded)
                throw HotSwapError.purgeRequired(module: cleanName, oldVersion: oldMod.version, inFlight: oldMod.inFlightCalls)
            }
        }
        let demoted = pair.current
        pair.old = demoted
        pair.current = loaded
        pair.stateJSON = migratedState
        slots[cleanName] = pair
        let response: [String: Any] = [
            "ok": true,
            "module": cleanName,
            "current": loaded.toJSON(slot: "current"),
            "old": demoted?.toJSON(slot: "old") ?? NSNull(),
            "purged_previous_old": toCloseAfterUnlock != nil,
            "code_change_executed": codeChangeRan,
            "state_json": migratedState
        ]
        lock.unlock()

        if let closing = toCloseAfterUnlock {
            closeHandle(closing)
        }
        try? database?.upsertHotModule(
            name: cleanName,
            currentVersion: loaded.version,
            currentPath: loaded.stagedPath,
            currentSHA256: loaded.sha256,
            oldVersion: demoted?.version ?? "",
            oldPath: demoted?.stagedPath ?? "",
            stateJSON: migratedState
        )
        issues[cleanName] = nil
        return response
    }

    func currentVersion(name: String) -> (version: String, sha256: String)? {
        lock.lock()
        defer { lock.unlock() }
        return slots[name]?.current.map { ($0.version, $0.sha256) }
    }

    func loadedModuleNames() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return slots.filter { $0.value.current != nil }.keys.sorted()
    }

    /// Saved modules this process could not restore, as "name: reason".
    func syncIssues() -> [String] {
        changeLock.lock()
        defer { changeLock.unlock() }
        return issues.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value.message)" }
    }

    /// Matches loaded modules to `hot_modules`: restores saved ones, adopts newer versions, and drops ones another
    /// process unloaded. Only checksum-verified files inside this runtime's own modules folder are opened.
    func syncFromDatabase() {
        #if !os(Windows)
        changeLock.lock()
        defer { changeLock.unlock() }
        guard let rows = database?.listHotModules() else { return }
        let names = Set(rows.map(\.name))
        for gone in savedNames.subtracting(names) {
            issues[gone] = nil
            detach(name: gone)
        }
        savedNames = names

        let folder = storageDir.appendingPathComponent("modules").standardizedFileURL.path + "/"
        for row in rows where !row.path.isEmpty {
            if currentVersion(name: row.name)?.sha256 == row.sha256 || issues[row.name]?.sha256 == row.sha256 { continue }
            do {
                let url = URL(fileURLWithPath: row.path).standardizedFileURL
                guard url.path.hasPrefix(folder) else { throw HotSwapError.pathTraversal(row.path) }
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw HotSwapError.dlopenFailed("saved file is missing; load the module again")
                }
                let actual = try HotSwapRuntimeInfo.sha256Hex(fileAt: url)
                guard actual == row.sha256 else {
                    throw HotSwapError.checksumMismatch(file: url.lastPathComponent, expected: row.sha256, actual: actual)
                }
                let loaded = try openDynamicLibrary(name: row.name, requestedVersion: row.version, sourceURL: url, alreadyStaged: true)
                lock.lock()
                var pair = slots[row.name] ?? ModuleSlotPair()
                let replaced = pair.old
                replaced?.purged = true
                let closeNow = replaced?.inFlightCalls == 0
                pair.old = pair.current
                pair.current = loaded
                pair.stateJSON = row.stateJSON
                slots[row.name] = pair
                lock.unlock()
                if closeNow, let replaced { closeHandle(replaced) }
                issues[row.name] = nil
            } catch {
                issues[row.name] = (row.sha256, error.localizedDescription)
            }
        }
        #endif
    }

    /// Removes a module entirely (Current, Old and its saved copy). Other processes drop it on their next sync.
    func unloadModule(name: String, force: Bool = false) throws -> [String: Any] {
        let cleanName = try sanitizeModuleName(name)
        changeLock.lock()
        defer { changeLock.unlock() }
        let saved = database?.listHotModules()?.first { $0.name == cleanName }
        lock.lock()
        let pair = slots[cleanName]
        let busy = (pair?.current?.inFlightCalls ?? 0) + (pair?.old?.inFlightCalls ?? 0)
        lock.unlock()
        guard pair != nil || saved != nil else { throw HotSwapError.moduleNotFound(cleanName) }
        if busy > 0 && !force {
            throw HotSwapError.oldModuleBusy(module: cleanName, oldVersion: pair?.current?.version ?? "", inFlight: busy)
        }
        try database?.deleteHotModule(name: cleanName)
        savedNames.remove(cleanName)
        issues[cleanName] = nil
        detach(name: cleanName)
        // Not loaded here (e.g. safe mode): remove the saved copy directly, but only from our own folder.
        if pair?.current == nil, let path = saved?.path {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            if url.path.hasPrefix(storageDir.appendingPathComponent("modules").standardizedFileURL.path + "/") {
                try? FileManager.default.removeItem(at: url)
            }
        }
        return ["ok": true, "module": cleanName, "unloaded": true, "deferred_until_drained": busy > 0]
    }

    /// Takes a module out of service; versions still executing close when their last call returns.
    private func detach(name: String) {
        lock.lock()
        let pair = slots.removeValue(forKey: name)
        let versions = [pair?.current, pair?.old].compactMap { $0 }
        versions.forEach { $0.purged = true }
        let idle = versions.filter { $0.inFlightCalls == 0 }
        lock.unlock()
        idle.forEach(closeHandle)
    }

    private static func mergeCodeChangeInput(stateJSON: String, extraJSON: String) -> String {
        guard let sData = stateJSON.data(using: .utf8),
              var sObj = (try? JSONSerialization.jsonObject(with: sData)) as? [String: Any],
              let eData = extraJSON.data(using: .utf8),
              let eObj = (try? JSONSerialization.jsonObject(with: eData)) as? [String: Any] else {
            return stateJSON
        }
        sObj["_code_change_extra"] = eObj
        if let out = try? JSONSerialization.data(withJSONObject: sObj, options: [.sortedKeys]),
           let str = String(data: out, encoding: .utf8) {
            return str
        }
        return stateJSON
    }

    /// Invokes the Current version of a hot-loaded module (fully qualified external call transition).
    /// Increments `inFlightCalls` while executing so concurrent purges never unload active code!
    func invokeModule(name: String, action: String, payload: String = "{}") throws -> [String: Any] {
        let cleanName = try sanitizeModuleName(name)
        lock.lock()
        guard let mod = slots[cleanName]?.current else {
            lock.unlock()
            throw HotSwapError.moduleNotFound(cleanName)
        }
        mod.inFlightCalls += 1
        mod.totalCalls += 1
        lock.unlock()

        let t0 = Date()
        let resultText: String
        do {
            let outPtr: UnsafeMutablePointer<CChar>? = action.withCString { aPtr in
                payload.withCString { pPtr in
                    mod.invokeFn(aPtr, pPtr)
                }
            }
            if let ptr = outPtr {
                resultText = String(cString: ptr)
                if let freeFn = mod.freeFn {
                    freeFn(ptr)
                } else {
                    free(ptr)
                }
            } else {
                resultText = ""
            }
        }
        let elapsedMs = max(0, Int((Date().timeIntervalSince(t0) * 1000.0).rounded()))

        var shouldCloseDeferred = false
        lock.lock()
        mod.inFlightCalls = max(0, mod.inFlightCalls - 1)
        if mod.purged && mod.inFlightCalls == 0 {
            shouldCloseDeferred = true
        }
        lock.unlock()
        if shouldCloseDeferred {
            closeHandle(mod)
        }

        return [
            "ok": true,
            "module": cleanName,
            "version": mod.version,
            "action": action,
            "output": resultText,
            "elapsed_ms": elapsedMs
        ]
    }

    /// BEAM-style `code:purge(Module)`: unloads the Old version once drained (or detaches if forced).
    func purgeOld(name: String, force: Bool = false) throws -> [String: Any] {
        let cleanName = try sanitizeModuleName(name)
        var toCloseNow: LoadedHotModuleVersion? = nil
        var purgedVersion = ""
        var deferredClose = false
        changeLock.lock()
        defer { changeLock.unlock() }

        lock.lock()
        guard var pair = slots[cleanName] else {
            lock.unlock()
            throw HotSwapError.moduleNotFound(cleanName)
        }
        guard let oldMod = pair.old else {
            lock.unlock()
            return [
                "ok": true,
                "module": cleanName,
                "purged": false,
                "message": "No Old version loaded for '\(cleanName)'."
            ]
        }
        if oldMod.inFlightCalls > 0 && !force {
            let inFlight = oldMod.inFlightCalls
            lock.unlock()
            throw HotSwapError.oldModuleBusy(module: cleanName, oldVersion: oldMod.version, inFlight: inFlight)
        }
        purgedVersion = oldMod.version
        oldMod.purged = true
        if oldMod.inFlightCalls == 0 {
            toCloseNow = oldMod
        } else {
            deferredClose = true
        }
        pair.old = nil
        slots[cleanName] = pair
        let currentRef = pair.current
        let stateJSON = pair.stateJSON
        lock.unlock()

        if let closing = toCloseNow {
            closeHandle(closing)
        }
        if let cur = currentRef {
            try? database?.upsertHotModule(
                name: cleanName,
                currentVersion: cur.version,
                currentPath: cur.stagedPath,
                currentSHA256: cur.sha256,
                oldVersion: "",
                oldPath: "",
                stateJSON: stateJSON
            )
        }
        return [
            "ok": true,
            "module": cleanName,
            "purged": true,
            "purged_version": purgedVersion,
            "deferred_until_drained": deferredClose
        ]
    }

    func setModuleState(name: String, stateJSON: String) throws {
        let cleanName = try sanitizeModuleName(name)
        lock.lock()
        var pair = slots[cleanName] ?? ModuleSlotPair()
        pair.stateJSON = stateJSON
        slots[cleanName] = pair
        let cur = pair.current
        let old = pair.old
        lock.unlock()

        try database?.upsertHotModule(
            name: cleanName,
            currentVersion: cur?.version ?? "",
            currentPath: cur?.stagedPath ?? "",
            currentSHA256: cur?.sha256 ?? "",
            oldVersion: old?.version ?? "",
            oldPath: old?.stagedPath ?? "",
            stateJSON: stateJSON
        )
    }

    func totalInFlightCalls() -> Int {
        lock.lock()
        defer { lock.unlock() }
        var total = 0
        for (_, pair) in slots {
            total += pair.current?.inFlightCalls ?? 0
            total += pair.old?.inFlightCalls ?? 0
        }
        return total
    }

    func inspectModules() -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return slots.keys.sorted().map { key in
            let pair = slots[key]!
            var entry: [String: Any] = [
                "name": key,
                "state_json": pair.stateJSON,
                "has_current": pair.current != nil,
                "has_old": pair.old != nil
            ]
            if let c = pair.current { entry["current"] = c.toJSON(slot: "current") }
            if let o = pair.old { entry["old"] = o.toJSON(slot: "old") }
            return entry
        }
    }

    func verifyLoadedModulesHealthy() -> (ok: Bool, details: [String]) {
        lock.lock()
        let snapshot = slots
        lock.unlock()
        var issues: [String] = []
        for (name, pair) in snapshot {
            guard let cur = pair.current else {
                issues.append("Module '\(name)' has no Current version loaded")
                continue
            }
            if cur.handle == nil {
                issues.append("Module '\(name)' Current handle is null")
            }
            if !FileManager.default.fileExists(atPath: cur.stagedPath) {
                issues.append("Module '\(name)' staged file missing at \(cur.stagedPath)")
            }
        }
        return (issues.isEmpty, issues)
    }
}

// MARK: - Level 2: Application-Level Stateful Upgrades (.appup / .relup + code_change/3)

struct SQLMigrationStep: Equatable {
    let id: String
    let upSQL: String
    let downSQL: String
}

struct KVStateTransformStep {
    let namespace: String
    let key: String
    let mergeJSON: [String: Any]
}

struct ModuleUpgradeStep {
    let name: String
    let version: String?
    let libraryPath: String?
    let swiftSource: String?
    let autoPurgeOld: Bool
    let codeChangeExtra: String?
}

struct BinaryHandoffSpec {
    let executablePath: String
    let verifySHA256: String?
}

struct AppUpgradeManifest {
    let releaseID: String
    let fromVersion: String
    let toVersion: String
    let description: String
    let suspendAutoLoop: Bool
    let drainTimeoutSeconds: Double
    let sqlMigrations: [SQLMigrationStep]
    let kvStateTransforms: [KVStateTransformStep]
    let moduleUpgrades: [ModuleUpgradeStep]
    let binaryHandoff: BinaryHandoffSpec?

    static func parse(from dict: [String: Any]) throws -> AppUpgradeManifest {
        let toVer = ((dict["to_version"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !toVer.isEmpty else {
            throw HotSwapError.invalidArgument("Upgrade manifest missing required 'to_version'.")
        }
        let releaseID = ((dict["release_id"] as? String) ?? "rel-\(toVer)-\(UUID().uuidString.prefix(6).lowercased())")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fromVer = ((dict["from_version"] as? String) ?? AppMetadata.version)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let description = (dict["description"] as? String) ?? "Application release upgrade \(fromVer) -> \(toVer)"
        let suspendAL = (dict["suspend_autoloop"] as? Bool) ?? true
        let drainSec = (dict["drain_timeout_seconds"] as? Double) ?? Double((dict["drain_timeout_seconds"] as? Int) ?? 10)

        var sqlSteps: [SQLMigrationStep] = []
        if let rawMigs = dict["sql_migrations"] as? [[String: Any]] {
            for m in rawMigs {
                let id = ((m["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let up = ((m["up_sql"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let down = ((m["down_sql"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty, !up.isEmpty else {
                    throw HotSwapError.invalidArgument("Each sql_migration requires non-empty 'id' and 'up_sql'.")
                }
                sqlSteps.append(SQLMigrationStep(id: id, upSQL: up, downSQL: down))
            }
        }

        var kvSteps: [KVStateTransformStep] = []
        if let rawKV = dict["kv_state_transforms"] as? [[String: Any]] {
            for item in rawKV {
                let ns = ((item["namespace"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let key = ((item["key"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !ns.isEmpty, !key.isEmpty, let merge = item["merge_json"] as? [String: Any] else {
                    throw HotSwapError.invalidArgument("Each kv_state_transforms entry requires 'namespace', 'key', and 'merge_json' object.")
                }
                kvSteps.append(KVStateTransformStep(namespace: ns, key: key, mergeJSON: merge))
            }
        }

        var modSteps: [ModuleUpgradeStep] = []
        if let rawMods = dict["module_upgrades"] as? [[String: Any]] {
            for m in rawMods {
                let name = ((m["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else {
                    throw HotSwapError.invalidArgument("Each module_upgrades entry requires 'name'.")
                }
                let extraStr: String?
                if let s = m["code_change_extra"] as? String {
                    extraStr = s
                } else if let obj = m["code_change_extra"] as? [String: Any],
                          let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) {
                    extraStr = String(data: d, encoding: .utf8)
                } else {
                    extraStr = nil
                }
                modSteps.append(ModuleUpgradeStep(
                    name: name,
                    version: m["version"] as? String,
                    libraryPath: m["library_path"] as? String,
                    swiftSource: m["swift_source"] as? String,
                    autoPurgeOld: (m["auto_purge_old"] as? Bool) ?? true,
                    codeChangeExtra: extraStr
                ))
            }
        }

        var handoff: BinaryHandoffSpec? = nil
        if let rawH = dict["binary_handoff"] as? [String: Any],
           let exe = (rawH["executable_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !exe.isEmpty {
            handoff = BinaryHandoffSpec(
                executablePath: expandPath(exe).path,
                verifySHA256: (rawH["verify_sha256"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }

        return AppUpgradeManifest(
            releaseID: releaseID,
            fromVersion: fromVer,
            toVersion: toVer,
            description: description,
            suspendAutoLoop: suspendAL,
            drainTimeoutSeconds: max(0.2, min(120.0, drainSec)),
            sqlMigrations: sqlSteps,
            kvStateTransforms: kvSteps,
            moduleUpgrades: modSteps,
            binaryHandoff: handoff
        )
    }
}

final class AppReleaseHandler: @unchecked Sendable {
    private let lock = NSLock()
    private var state: String = "ready" // ready, suspending, upgrading, handing_off
    private let database: ZigveeDatabase?
    private let moduleManager: HotModuleManager

    /// Optional callback supplied by `BuiltInMCPServer` to perform zero-downtime `execv` handoff
    /// of the live listening TCP socket FD after the HTTP response flushes.
    var onScheduleZeroDowntimeExec: ((_ executablePath: String) -> Bool)?

    init(database: ZigveeDatabase?, moduleManager: HotModuleManager) {
        self.database = database
        self.moduleManager = moduleManager
    }

    var currentState: String {
        lock.lock()
        defer { lock.unlock() }
        return state
    }

    /// Executes a synchronized 4-phase `.appup`/`.relup` upgrade:
    ///   1. Suspend & drain mutating work
    ///   2. Run transactional SQLite migrations, `kv_store` state transforms, and module `code_change/3`
    ///   3. Schedule optional zero-downtime binary handoff (`execv` with inherited socket FD)
    ///   4. Resume suspended work & record release audit in `zigvee.db`
    func applyUpgrade(_ manifest: AppUpgradeManifest) throws -> [String: Any] {
        lock.lock()
        guard state == "ready" else {
            let cur = state
            lock.unlock()
            throw HotSwapError.upgradeFailed("Another upgrade is already in progress (state=\(cur)).")
        }
        state = "suspending"
        lock.unlock()

        var phases: [String] = []
        var wasAlreadyPaused = false
        var kvSnapshots: [(namespace: String, key: String, previous: String?)] = []

        func restoreAndMarkReady() {
            if manifest.suspendAutoLoop && !wasAlreadyPaused {
                try? database?.setKV(namespace: "autoloop", key: "paused", json: "false")
            }
            lock.lock()
            state = "ready"
            lock.unlock()
        }

        do {
            // Phase 1: Suspend & Drain
            if manifest.suspendAutoLoop, let db = database {
                wasAlreadyPaused = (db.getKV(namespace: "autoloop", key: "paused") == "true")
                if !wasAlreadyPaused {
                    try db.setKV(namespace: "autoloop", key: "paused", json: "true")
                }
                phases.append("suspend:autoloop_paused")
            }

            let deadline = Date().addingTimeInterval(manifest.drainTimeoutSeconds)
            while moduleManager.totalInFlightCalls() > 0 && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            let remaining = moduleManager.totalInFlightCalls()
            phases.append("drain:in_flight=\(remaining)")

            lock.lock()
            state = "upgrading"
            lock.unlock()

            // Phase 2a: Transactional SQLite schema migrations
            var appliedMigrationIDs: [String] = []
            if !manifest.sqlMigrations.isEmpty {
                guard let db = database else {
                    throw HotSwapError.upgradeFailed("Database unavailable for sql_migrations.")
                }
                appliedMigrationIDs = try db.applySQLMigrationsTransactionally(
                    releaseID: manifest.releaseID,
                    migrations: manifest.sqlMigrations.map { (id: $0.id, upSQL: $0.upSQL, downSQL: $0.downSQL) }
                )
                phases.append("sql_migrations:applied=\(appliedMigrationIDs.count)")
            }

            // Phase 2b: Stateful KV JSON record transforms (gen_server state record migration)
            var transformedKVKeys: [String] = []
            if !manifest.kvStateTransforms.isEmpty {
                guard let db = database else {
                    throw HotSwapError.upgradeFailed("Database unavailable for kv_state_transforms.")
                }
                for step in manifest.kvStateTransforms {
                    let prev = db.getKV(namespace: step.namespace, key: step.key)
                    kvSnapshots.append((step.namespace, step.key, prev))
                    var merged: [String: Any] = [:]
                    if let prev, let d = prev.data(using: .utf8),
                       let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                        merged = obj
                    }
                    for (k, v) in step.mergeJSON {
                        merged[k] = v
                    }
                    let outData = try JSONSerialization.data(withJSONObject: merged, options: [.sortedKeys])
                    guard let outStr = String(data: outData, encoding: .utf8) else {
                        throw HotSwapError.upgradeFailed("Failed to serialize transformed state for \(step.namespace)/\(step.key).")
                    }
                    try db.setKV(namespace: step.namespace, key: step.key, json: outStr)
                    transformedKVKeys.append("\(step.namespace)/\(step.key)")
                }
                phases.append("kv_state_transforms:count=\(transformedKVKeys.count)")
            }

            // Phase 2c: Module hot-swaps with OTP `code_change/3`
            var upgradedModules: [[String: Any]] = []
            for modStep in manifest.moduleUpgrades {
                let res: [String: Any]
                if let src = modStep.swiftSource, !src.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    res = try moduleManager.compileAndLoadModule(
                        name: modStep.name,
                        version: modStep.version,
                        swiftSource: src,
                        autoPurgeOld: modStep.autoPurgeOld,
                        codeChangeExtra: modStep.codeChangeExtra
                    )
                } else if let lib = modStep.libraryPath, !lib.isEmpty {
                    res = try moduleManager.loadModule(
                        name: modStep.name,
                        version: modStep.version,
                        libraryPath: lib,
                        autoPurgeOld: modStep.autoPurgeOld,
                        codeChangeExtra: modStep.codeChangeExtra
                    )
                } else {
                    throw HotSwapError.invalidArgument("Module upgrade '\(modStep.name)' requires 'library_path' or 'swift_source'.")
                }
                upgradedModules.append(res)
            }
            if !upgradedModules.isEmpty {
                phases.append("modules_swapped:count=\(upgradedModules.count)")
            }

            // Phase 3: Optional zero-downtime binary handoff (execv with inherited listening socket FD)
            var handoffScheduled = false
            if let handoff = manifest.binaryHandoff {
                let url = URL(fileURLWithPath: handoff.executablePath)
                guard FileManager.default.isExecutableFile(atPath: url.path) else {
                    throw HotSwapError.upgradeFailed("Binary handoff target is not executable: \(url.path)")
                }
                if let expected = handoff.verifySHA256, !expected.isEmpty {
                    let actual = try HotSwapRuntimeInfo.sha256Hex(fileAt: url)
                    guard actual.lowercased() == expected.lowercased() else {
                        throw HotSwapError.checksumMismatch(file: url.path, expected: expected, actual: actual)
                    }
                }
                if let scheduler = onScheduleZeroDowntimeExec {
                    lock.lock()
                    state = "handing_off"
                    lock.unlock()
                    handoffScheduled = scheduler(url.path)
                    phases.append("binary_handoff:scheduled=\(handoffScheduled)")
                } else {
                    phases.append("binary_handoff:verified_no_live_listener")
                }
            }

            // Phase 4: Resume & persist release audit
            restoreAndMarkReady()
            phases.append("resume:ready")

            let summary = "Applied \(manifest.releaseID) (\(manifest.fromVersion) -> \(manifest.toVersion))"
            try? database?.insertHotUpgradeRecord(
                releaseID: manifest.releaseID,
                fromVersion: manifest.fromVersion,
                toVersion: manifest.toVersion,
                status: "completed",
                summary: summary,
                phasesJSON: (try? String(data: JSONSerialization.data(withJSONObject: phases), encoding: .utf8)) ?? "[]"
            )

            return [
                "ok": true,
                "release_id": manifest.releaseID,
                "from_version": manifest.fromVersion,
                "to_version": manifest.toVersion,
                "status": "completed",
                "phases": phases,
                "applied_sql_migrations": appliedMigrationIDs,
                "transformed_kv_keys": transformedKVKeys,
                "upgraded_modules": upgradedModules,
                "binary_handoff_scheduled": handoffScheduled,
                "schema_user_version": database?.schemaUserVersion() ?? 0
            ]
        } catch {
            // Rollback KV state snapshots on failure (SQLite migrations already rolled back transactionally)
            for snap in kvSnapshots.reversed() {
                if let prev = snap.previous {
                    try? database?.setKV(namespace: snap.namespace, key: snap.key, json: prev)
                } else {
                    try? database?.deleteKV(namespace: snap.namespace, key: snap.key)
                }
            }
            restoreAndMarkReady()
            phases.append("rolled_back:\(error.localizedDescription)")
            try? database?.insertHotUpgradeRecord(
                releaseID: manifest.releaseID,
                fromVersion: manifest.fromVersion,
                toVersion: manifest.toVersion,
                status: "rolled_back",
                summary: error.localizedDescription,
                phasesJSON: (try? String(data: JSONSerialization.data(withJSONObject: phases), encoding: .utf8)) ?? "[]"
            )
            throw error
        }
    }
}

// MARK: - Level 3: System/Runtime Patching (otp_patch_apply & sanity_check)

struct SystemPatchFileSpec {
    let sourceRelative: String
    let targetRelative: String
    let sha256: String
    let modeOctal: Int?
}

struct SystemPatchManifest {
    let patchID: String
    let version: String
    let description: String
    let minZigveeVersion: String?
    let maxZigveeVersion: String?
    let requiredOS: String
    let requiredArch: String
    let files: [SystemPatchFileSpec]
    let sqlMigrations: [SQLMigrationStep]
    let moduleReloads: [ModuleUpgradeStep]

    static func parse(from dict: [String: Any]) throws -> SystemPatchManifest {
        let patchID = ((dict["patch_id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let version = ((dict["version"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !patchID.isEmpty, !version.isEmpty else {
            throw HotSwapError.invalidArgument("Patch manifest requires non-empty 'patch_id' and 'version'.")
        }
        let desc = (dict["description"] as? String) ?? "System runtime patch \(patchID)"
        let deps = (dict["runtime_dependencies"] as? [String: Any]) ?? [:]
        let minVer = (deps["min_zigvee_version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let maxVer = (deps["max_zigvee_version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reqOS = ((deps["os"] as? String) ?? "any").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let reqArch = ((deps["arch"] as? String) ?? "any").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var fileSpecs: [SystemPatchFileSpec] = []
        if let rawFiles = dict["files"] as? [[String: Any]] {
            for f in rawFiles {
                let src = ((f["source"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let dst = ((f["target"] as? String) ?? src).trimmingCharacters(in: .whitespacesAndNewlines)
                let sha = ((f["sha256"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !src.isEmpty, !dst.isEmpty, sha.count == 64 else {
                    throw HotSwapError.invalidArgument("Each patch file requires 'source', 'target', and 64-char hex 'sha256'.")
                }
                let modeVal: Int? = (f["mode"] as? String).flatMap { Int($0, radix: 8) }
                fileSpecs.append(SystemPatchFileSpec(sourceRelative: src, targetRelative: dst, sha256: sha, modeOctal: modeVal))
            }
        }

        var migs: [SQLMigrationStep] = []
        if let rawMigs = dict["sql_migrations"] as? [[String: Any]] {
            for m in rawMigs {
                let id = ((m["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let up = ((m["up_sql"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let down = ((m["down_sql"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty, !up.isEmpty else { continue }
                migs.append(SQLMigrationStep(id: id, upSQL: up, downSQL: down))
            }
        }

        var modSteps: [ModuleUpgradeStep] = []
        if let rawMods = dict["module_reloads"] as? [[String: Any]] {
            for m in rawMods {
                let name = ((m["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                modSteps.append(ModuleUpgradeStep(
                    name: name,
                    version: m["version"] as? String,
                    libraryPath: m["library_path"] as? String,
                    swiftSource: m["swift_source"] as? String,
                    autoPurgeOld: (m["auto_purge_old"] as? Bool) ?? true,
                    codeChangeExtra: m["code_change_extra"] as? String
                ))
            }
        }

        return SystemPatchManifest(
            patchID: patchID,
            version: version,
            description: desc,
            minZigveeVersion: (minVer?.isEmpty == false) ? minVer : nil,
            maxZigveeVersion: (maxVer?.isEmpty == false) ? maxVer : nil,
            requiredOS: reqOS,
            requiredArch: reqArch,
            files: fileSpecs,
            sqlMigrations: migs,
            moduleReloads: modSteps
        )
    }
}

final class SystemPatchManager: @unchecked Sendable {
    let storageDir: URL
    let targetInstallRoot: URL
    private let database: ZigveeDatabase?
    private let moduleManager: HotModuleManager

    init(
        storageDir: URL = HotSwapRuntimeInfo.defaultStorageDir(),
        targetInstallRoot: URL? = nil,
        database: ZigveeDatabase? = nil,
        moduleManager: HotModuleManager
    ) {
        self.storageDir = storageDir.standardizedFileURL
        self.targetInstallRoot = (targetInstallRoot ?? storageDir.appendingPathComponent("runtime_root")).standardizedFileURL
        self.database = database
        self.moduleManager = moduleManager
        try? FileManager.default.createDirectory(at: self.targetInstallRoot, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(
            at: self.storageDir.appendingPathComponent("patches/backups"),
            withIntermediateDirectories: true
        )
    }

    private static func atomicReplaceFile(from src: URL, to dst: URL) throws {
        #if os(Windows)
        let fm = FileManager.default
        if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
        try fm.moveItem(at: src, to: dst)
        #else
        if rename(src.path, dst.path) != 0 {
            let err = errno
            let fm = FileManager.default
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            do {
                try fm.moveItem(at: src, to: dst)
            } catch {
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(err),
                    userInfo: [NSLocalizedDescriptionKey: "Failed to atomically replace \(dst.path) (errno \(err)): \(error.localizedDescription)"]
                )
            }
        }
        #endif
    }

    private func safeResolve(relative: String, under root: URL) throws -> URL {
        let trimmed = relative.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.contains("..") else {
            throw HotSwapError.pathTraversal(relative)
        }
        let resolved = root.appendingPathComponent(trimmed).standardizedFileURL
        let rootPath = root.standardizedFileURL.path
        guard resolved.path == rootPath || resolved.path.hasPrefix(rootPath + "/") else {
            throw HotSwapError.pathTraversal(relative)
        }
        return resolved
    }

    func verifyRuntimeDependencies(_ manifest: SystemPatchManifest, currentVersion: String = AppMetadata.version) throws {
        if let minV = manifest.minZigveeVersion,
           HotSwapRuntimeInfo.compareSemVer(currentVersion, minV) < 0 {
            throw HotSwapError.dependencyMismatch("Zigvee \(currentVersion) is older than required min_zigvee_version \(minV).")
        }
        if let maxV = manifest.maxZigveeVersion,
           HotSwapRuntimeInfo.compareSemVer(currentVersion, maxV) > 0 {
            throw HotSwapError.dependencyMismatch("Zigvee \(currentVersion) exceeds supported max_zigvee_version \(maxV).")
        }
        if manifest.requiredOS != "any" && manifest.requiredOS != HotSwapRuntimeInfo.osName {
            throw HotSwapError.dependencyMismatch("Patch requires OS '\(manifest.requiredOS)' (host is '\(HotSwapRuntimeInfo.osName)').")
        }
        if manifest.requiredArch != "any" && manifest.requiredArch != HotSwapRuntimeInfo.archName {
            throw HotSwapError.dependencyMismatch("Patch requires arch '\(manifest.requiredArch)' (host is '\(HotSwapRuntimeInfo.archName)').")
        }
    }

    /// `otp_patch_apply` equivalent: verifies `runtime_dependencies` and SHA-256 checksums,
    /// snapshots previous files for rollback, applies patch atomically, and runs `sanityCheck()`.
    func applyPatchBundle(bundleDir: URL, targetRootOverride: URL? = nil, currentVersion: String = AppMetadata.version) throws -> [String: Any] {
        let stdBundle = bundleDir.standardizedFileURL
        let manifestURL: URL
        let baseDir: URL
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: stdBundle.path, isDirectory: &isDir), isDir.boolValue {
            manifestURL = stdBundle.appendingPathComponent("patch.json")
            baseDir = stdBundle
        } else {
            manifestURL = stdBundle
            baseDir = stdBundle.deletingLastPathComponent()
        }
        let data = try Data(contentsOf: manifestURL)
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw HotSwapError.invalidArgument("Invalid JSON in \(manifestURL.path).")
        }
        let manifest = try SystemPatchManifest.parse(from: obj)
        return try applyPatch(
            manifest: manifest,
            sourceBundleDir: baseDir,
            targetRootOverride: targetRootOverride,
            currentVersion: currentVersion
        )
    }

    func applyPatch(
        manifest: SystemPatchManifest,
        sourceBundleDir: URL,
        targetRootOverride: URL? = nil,
        currentVersion: String = AppMetadata.version
    ) throws -> [String: Any] {
        // 1. Verify runtime_dependencies BEFORE touching disk
        try verifyRuntimeDependencies(manifest, currentVersion: currentVersion)

        let installRoot = (targetRootOverride ?? targetInstallRoot).standardizedFileURL
        try FileManager.default.createDirectory(at: installRoot, withIntermediateDirectories: true)

        // 2. Pre-verify every source file & SHA-256 checksum before mutating any target file
        var verifiedPairs: [(spec: SystemPatchFileSpec, src: URL, dst: URL)] = []
        for spec in manifest.files {
            let srcURL = try safeResolve(relative: spec.sourceRelative, under: sourceBundleDir)
            let dstURL = try safeResolve(relative: spec.targetRelative, under: installRoot)
            guard FileManager.default.fileExists(atPath: srcURL.path) else {
                throw HotSwapError.invalidArgument("Patch source file missing: \(srcURL.path)")
            }
            let actualSHA = try HotSwapRuntimeInfo.sha256Hex(fileAt: srcURL)
            guard actualSHA.lowercased() == spec.sha256.lowercased() else {
                throw HotSwapError.checksumMismatch(file: spec.sourceRelative, expected: spec.sha256, actual: actualSHA)
            }
            verifiedPairs.append((spec, srcURL, dstURL))
        }

        // 3. Create rollback snapshot backup
        let backupDir = storageDir.appendingPathComponent("patches/backups/\(manifest.patchID)")
        try? FileManager.default.removeItem(at: backupDir)
        try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)

        var backupEntries: [[String: Any]] = []
        var installedFilesMeta: [[String: Any]] = []
        let fm = FileManager.default

        do {
            for (idx, item) in verifiedPairs.enumerated() {
                let existed = fm.fileExists(atPath: item.dst.path)
                var backupRel = ""
                if existed {
                    backupRel = "file_\(idx).bak"
                    try fm.copyItem(at: item.dst, to: backupDir.appendingPathComponent(backupRel))
                }
                backupEntries.append([
                    "target_path": item.dst.path,
                    "existed_before": existed,
                    "backup_file": backupRel
                ])

                // Atomic install (write temp + replace)
                try fm.createDirectory(at: item.dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                let tmpDst = item.dst.deletingLastPathComponent()
                    .appendingPathComponent(".\(item.dst.lastPathComponent).patchtmp-\(UUID().uuidString.prefix(6))")
                try fm.copyItem(at: item.src, to: tmpDst)
                #if !os(Windows)
                if let mode = item.spec.modeOctal {
                    try? fm.setAttributes([.posixPermissions: mode], ofItemAtPath: tmpDst.path)
                }
                #endif
                if fm.fileExists(atPath: item.dst.path) {
                    try Self.atomicReplaceFile(from: tmpDst, to: item.dst)
                } else {
                    try fm.moveItem(at: tmpDst, to: item.dst)
                }
                installedFilesMeta.append([
                    "target": item.dst.path,
                    "sha256": item.spec.sha256
                ])
            }

            let rollbackManifest: [String: Any] = [
                "patch_id": manifest.patchID,
                "version": manifest.version,
                "install_root": installRoot.path,
                "entries": backupEntries
            ]
            let rbData = try JSONSerialization.data(withJSONObject: rollbackManifest, options: [.prettyPrinted, .sortedKeys])
            try rbData.write(to: backupDir.appendingPathComponent("rollback.json"), options: .atomic)

            // Optional SQL migrations & hot module reloads bundled with the patch
            if !manifest.sqlMigrations.isEmpty, let db = database {
                _ = try db.applySQLMigrationsTransactionally(
                    releaseID: manifest.patchID,
                    migrations: manifest.sqlMigrations.map { (id: $0.id, upSQL: $0.upSQL, downSQL: $0.downSQL) }
                )
            }
            for modStep in manifest.moduleReloads {
                if let lib = modStep.libraryPath {
                    let resolvedLib = lib.hasPrefix("/") ? lib : installRoot.appendingPathComponent(lib).path
                    _ = try moduleManager.loadModule(
                        name: modStep.name,
                        version: modStep.version,
                        libraryPath: resolvedLib,
                        autoPurgeOld: modStep.autoPurgeOld,
                        codeChangeExtra: modStep.codeChangeExtra
                    )
                } else if let src = modStep.swiftSource {
                    _ = try moduleManager.compileAndLoadModule(
                        name: modStep.name,
                        version: modStep.version,
                        swiftSource: src,
                        autoPurgeOld: modStep.autoPurgeOld,
                        codeChangeExtra: modStep.codeChangeExtra
                    )
                }
            }

            let filesJSON = (try? String(data: JSONSerialization.data(withJSONObject: installedFilesMeta), encoding: .utf8)) ?? "[]"
            try? database?.upsertHotPatchRecord(
                patchID: manifest.patchID,
                version: manifest.version,
                status: "applied",
                description: manifest.description,
                backupPath: backupDir.path,
                filesJSON: filesJSON
            )

            // 4. Verify system integrity via `sanityCheck()` (`system_information:sanity_check()`)
            let sanity = sanityCheck()
            let healthy = (sanity["healthy"] as? Bool) ?? false
            if !healthy {
                _ = try? rollbackPatch(patchID: manifest.patchID)
                let errs = (sanity["errors"] as? [String]) ?? ["Unknown sanity check failure"]
                throw HotSwapError.sanityCheckFailed(errs)
            }

            return [
                "ok": true,
                "patch_id": manifest.patchID,
                "version": manifest.version,
                "description": manifest.description,
                "install_root": installRoot.path,
                "installed_files": installedFilesMeta,
                "backup_path": backupDir.path,
                "sanity_check": sanity
            ]
        } catch {
            // Auto-rollback if partial file replacement occurred
            if fm.fileExists(atPath: backupDir.appendingPathComponent("rollback.json").path) {
                _ = try? rollbackPatch(patchID: manifest.patchID)
            }
            throw error
        }
    }

    /// Rolls back a previously applied Level 3 patch from its backup snapshot.
    func rollbackPatch(patchID: String) throws -> [String: Any] {
        let backupDir = storageDir.appendingPathComponent("patches/backups/\(patchID)")
        let rbURL = backupDir.appendingPathComponent("rollback.json")
        guard FileManager.default.fileExists(atPath: rbURL.path) else {
            throw HotSwapError.invalidArgument("No rollback snapshot found for patch '\(patchID)'.")
        }
        let data = try Data(contentsOf: rbURL)
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let entries = obj["entries"] as? [[String: Any]] else {
            throw HotSwapError.invalidArgument("Malformed rollback.json for patch '\(patchID)'.")
        }

        let fm = FileManager.default
        var restored = 0
        var removed = 0
        for entry in entries.reversed() {
            guard let targetPath = entry["target_path"] as? String else { continue }
            let existed = (entry["existed_before"] as? Bool) ?? false
            let bakFile = (entry["backup_file"] as? String) ?? ""
            let targetURL = URL(fileURLWithPath: targetPath)
            if existed && !bakFile.isEmpty {
                let bakURL = backupDir.appendingPathComponent(bakFile)
                if fm.fileExists(atPath: bakURL.path) {
                    let tmp = targetURL.deletingLastPathComponent()
                        .appendingPathComponent(".\(targetURL.lastPathComponent).rbtmp-\(UUID().uuidString.prefix(6))")
                    try fm.copyItem(at: bakURL, to: tmp)
                    if fm.fileExists(atPath: targetURL.path) {
                        try Self.atomicReplaceFile(from: tmp, to: targetURL)
                    } else {
                        try fm.moveItem(at: tmp, to: targetURL)
                    }
                    restored += 1
                }
            } else if !existed {
                try? fm.removeItem(at: targetURL)
                removed += 1
            }
        }

        try? database?.updateHotPatchStatus(patchID: patchID, status: "rolled_back")
        let sanity = sanityCheck()
        return [
            "ok": true,
            "patch_id": patchID,
            "status": "rolled_back",
            "files_restored": restored,
            "files_removed": removed,
            "sanity_check": sanity
        ]
    }

    /// `system_information:sanity_check()` equivalent: verifies SQLite integrity, WAL/FTS5,
    /// loaded hot modules, and SHA-256 integrity of all applied system patches on disk.
    func sanityCheck() -> [String: Any] {
        var checks: [[String: Any]] = []
        var errors: [String] = []

        // 1. SQLite PRAGMA integrity_check & WAL/FTS5
        if let db = database {
            let integrity = db.integrityCheck()
            let ok = (integrity.lowercased() == "ok")
            if !ok { errors.append("SQLite integrity_check returned: \(integrity)") }
            checks.append(["name": "sqlite_integrity", "ok": ok, "detail": integrity])

            let rag = db.ragStats()
            checks.append([
                "name": "sqlite_fts5_rag",
                "ok": true,
                "detail": "docs=\(rag.documents), chunks=\(rag.chunks), fts5=\(rag.fts5Available), user_version=\(db.schemaUserVersion())"
            ])
        } else {
            checks.append(["name": "sqlite_integrity", "ok": true, "detail": "no database bound"])
        }

        // 2. Loaded Hot Modules (Level 1)
        let modCheck = moduleManager.verifyLoadedModulesHealthy()
        if !modCheck.ok { errors.append(contentsOf: modCheck.details) }
        checks.append([
            "name": "hot_modules",
            "ok": modCheck.ok,
            "detail": modCheck.ok ? "\(moduleManager.inspectModules().count) module(s) healthy" : modCheck.details.joined(separator: "; ")
        ])

        // 3. Applied Patch File Checksums (Level 3)
        var verifiedFiles = 0
        var patchErrors: [String] = []
        if let db = database {
            let applied = db.listHotPatches(limit: 50).filter { ($0["status"] as? String) == "applied" }
            for p in applied {
                let pid = (p["patch_id"] as? String) ?? ""
                let fJSON = (p["files_json"] as? String) ?? "[]"
                if let d = fJSON.data(using: .utf8),
                   let arr = (try? JSONSerialization.jsonObject(with: d)) as? [[String: Any]] {
                    for item in arr {
                        guard let path = item["target"] as? String,
                              let expected = (item["sha256"] as? String)?.lowercased() else { continue }
                        let url = URL(fileURLWithPath: path)
                        guard FileManager.default.fileExists(atPath: path) else {
                            patchErrors.append("Patch \(pid) missing file: \(path)")
                            continue
                        }
                        if let actual = try? HotSwapRuntimeInfo.sha256Hex(fileAt: url) {
                            if actual.lowercased() == expected {
                                verifiedFiles += 1
                            } else {
                                patchErrors.append("Patch \(pid) checksum drift at \(path)")
                            }
                        } else {
                            patchErrors.append("Patch \(pid) unreadable file: \(path)")
                        }
                    }
                }
            }
        }
        if !patchErrors.isEmpty { errors.append(contentsOf: patchErrors) }
        checks.append([
            "name": "applied_patches_checksums",
            "ok": patchErrors.isEmpty,
            "detail": patchErrors.isEmpty ? "\(verifiedFiles) patched file(s) verified" : patchErrors.joined(separator: "; ")
        ])

        return [
            "healthy": errors.isEmpty,
            "runtime_version": AppMetadata.version,
            "os": HotSwapRuntimeInfo.osName,
            "arch": HotSwapRuntimeInfo.archName,
            "checks": checks,
            "errors": errors,
            "checked_at": ISO8601DateFormatter().string(from: Date())
        ]
    }
}

// MARK: - Unified 3-Level Hot Code Swap Coordinator

final class HotCodeSwapCoordinator: @unchecked Sendable {
    let storageDir: URL
    let moduleManager: HotModuleManager
    let releaseHandler: AppReleaseHandler
    let patchManager: SystemPatchManager
    private let database: ZigveeDatabase?

    init(
        storageDir: URL = HotSwapRuntimeInfo.defaultStorageDir(),
        targetInstallRoot: URL? = nil,
        database: ZigveeDatabase? = nil
    ) {
        self.storageDir = storageDir.standardizedFileURL
        self.database = database
        self.moduleManager = HotModuleManager(storageDir: self.storageDir, database: database)
        self.releaseHandler = AppReleaseHandler(database: database, moduleManager: self.moduleManager)
        self.patchManager = SystemPatchManager(
            storageDir: self.storageDir,
            targetInstallRoot: targetInstallRoot,
            database: database,
            moduleManager: self.moduleManager
        )
    }

    func statusSnapshot() -> [String: Any] {
        let modules = moduleManager.inspectModules()
        let upgrades = database?.listHotUpgrades(limit: 15) ?? []
        let patches = database?.listHotPatches(limit: 15) ?? []
        let migrations = database?.listSchemaMigrations(limit: 25) ?? []
        return [
            "runtime_version": AppMetadata.version,
            "os": HotSwapRuntimeInfo.osName,
            "arch": HotSwapRuntimeInfo.archName,
            "storage_dir": storageDir.path,
            "upgrade_state": releaseHandler.currentState,
            "schema_user_version": database?.schemaUserVersion() ?? 0,
            "level1_modules": [
                "count": modules.count,
                "in_flight_calls": moduleManager.totalInFlightCalls(),
                "swiftc_available": HotSwapRuntimeInfo.findSwiftc() != nil,
                "modules": modules
            ],
            "level2_upgrades": [
                "migrations_applied": migrations.count,
                "recent_upgrades": upgrades
            ],
            "level3_patches": [
                "recent_patches": patches,
                "sanity": patchManager.sanityCheck()
            ]
        ]
    }

    /// Performs zero-downtime POSIX `execv` replacing the running process image while
    /// keeping the listening TCP socket FD open (`FD_CLOEXEC` cleared) and passing `--mcp-inherit-fd <fd>`.
    static func performZeroDowntimeExec(executablePath: String, listenFD: Int32, originalArgs: [String]) -> Bool {
        #if os(Windows)
        return false
        #else
        guard listenFD >= 0 else { return false }
        let flags = fcntl(listenFD, F_GETFD)
        guard flags >= 0 else { return false }
        _ = fcntl(listenFD, F_SETFD, flags & ~FD_CLOEXEC)

        // Rebuild argv replacing any previous --mcp-inherit-fd value
        var nextArgs: [String] = [executablePath]
        var i = 1
        while i < originalArgs.count {
            if originalArgs[i] == "--mcp-inherit-fd" {
                i += 2
                continue
            }
            nextArgs.append(originalArgs[i])
            i += 1
        }
        nextArgs.append("--mcp-inherit-fd")
        nextArgs.append("\(listenFD)")

        var cArgs: [UnsafeMutablePointer<CChar>?] = nextArgs.map { strdup($0) }
        cArgs.append(nil)
        execv(executablePath, &cArgs)
        // Only reached if execv fails
        for p in cArgs where p != nil { free(p) }
        return false
        #endif
    }
}
