import AppKit
import AVFoundation
import Foundation
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Persistence Models (Soundtrack Library & Singer Profiles)

struct SingerProfile: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var styleHint: String
    var vocalGender: String
    var vocalLanguage: String
    var fixedSeed: String = ""
}

struct MusicTrackItem: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String
    var fileName: String
    var createdAt: Date = Date()
    var durationSeconds: Double
    var bpm: Int
    var keyScale: String
    var timeSignature: String
    var caption: String
    var lyrics: String
    var instrumental: Bool
    var vocalGender: String
    var vocalLanguage: String
    var seed: UInt64
    var steps: Int
    var audioFormat: String
    var isFavorite: Bool = false
    var coverArtPath: String? = nil
    var generationSeconds: Double = 0
    var modelName: String? = nil
}

struct MusicGenrePreset: Identifiable {
    let id: String
    let name: String
    let caption: String
    let bpm: Int
    let keyScale: String
    let timeSignature: String
    let vocalGender: String
    let sampleLyrics: String
}

// MARK: - Music Library Store (~/Documents/Zigvee/music)

final class MusicLibraryStore {
    let directory: URL
    let databaseURL: URL
    private let tracksURL: URL
    private let profilesURL: URL
    private let database: ZigveeDatabase?

    init(directory: URL? = nil, databaseURL: URL? = nil) {
        let defaultBase = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents/Zigvee/music").standardizedFileURL
        let base = (directory ?? defaultBase).standardizedFileURL
        self.directory = base
        self.tracksURL = base.appendingPathComponent("music_library.json")
        self.profilesURL = base.appendingPathComponent("singer_profiles.json")
        let resolvedDB: URL
        if let databaseURL {
            resolvedDB = databaseURL.standardizedFileURL
        } else if base == defaultBase {
            resolvedDB = ZigveeDatabase.defaultDatabaseURL
        } else {
            resolvedDB = base.appendingPathComponent("zigvee.db")
        }
        self.databaseURL = resolvedDB
        self.database = try? ZigveeDatabase.shared(at: resolvedDB)
    }

    func ensureDirectory() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func fileURL(for item: MusicTrackItem) -> URL {
        directory.appendingPathComponent(item.fileName)
    }

    func loadTracks() -> [MusicTrackItem] {
        if let db = database {
            let rows = db.listMediaItems(kind: "macos_music")
            if !rows.isEmpty || db.getKV(namespace: "macos", key: "music_library_migrated") == "true" {
                let decoder = JSONDecoder()
                let tracks: [MusicTrackItem] = rows.compactMap { row in
                    guard let meta = row["metadataJSON"] as? String,
                          let data = meta.data(using: .utf8) else { return nil }
                    return try? decoder.decode(MusicTrackItem.self, from: data)
                }
                return tracks
                    .filter { FileManager.default.fileExists(atPath: fileURL(for: $0).path) }
                    .sorted { $0.createdAt > $1.createdAt }
            }
        }
        // One-time migration from legacy music_library.json
        guard let data = try? Data(contentsOf: tracksURL),
              let decoded = try? JSONDecoder().decode([MusicTrackItem].self, from: data) else {
            return []
        }
        let filtered = decoded
            .filter { FileManager.default.fileExists(atPath: fileURL(for: $0).path) }
            .sorted { $0.createdAt > $1.createdAt }
        saveTracks(filtered)
        return filtered
    }

    func saveTracks(_ tracks: [MusicTrackItem]) {
        if let db = database {
            let enc = JSONEncoder()
            let iso = ISO8601DateFormatter()
            let rows: [(id: String, kind: String, title: String, prompt: String, model: String, filePath: String, metadataJSON: String, favorite: Bool, createdAt: String)] = tracks.compactMap { t in
                guard let data = try? enc.encode(t),
                      let json = String(data: data, encoding: .utf8) else { return nil }
                return (
                    id: t.id.uuidString,
                    kind: "macos_music",
                    title: t.title,
                    prompt: t.caption,
                    model: t.modelName ?? "",
                    filePath: t.fileName,
                    metadataJSON: json,
                    favorite: t.isFavorite,
                    createdAt: iso.string(from: t.createdAt)
                )
            }
            try? db.replaceMediaItems(rows, forKind: "macos_music")
            try? db.setKV(namespace: "macos", key: "music_library_migrated", json: "true")
            return
        }
        ensureDirectory()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(tracks) {
            try? data.write(to: tracksURL, options: .atomic)
        }
    }

    private static var defaultProfiles: [SingerProfile] {
        [
            SingerProfile(
                name: "Zigvee (Electro-Pop Female)",
                styleHint: "Polished futuristic electro-pop anthem, confident female lead vocals, bright arpeggiated synthesizers, heroic tech energy",
                vocalGender: "female",
                vocalLanguage: "en",
                fixedSeed: ""
            ),
            SingerProfile(
                name: "Zigvee (Electro-Pop Male)",
                styleHint: "Polished futuristic electro-pop anthem, confident male lead vocals, bright arpeggiated synthesizers, heroic tech energy",
                vocalGender: "male",
                vocalLanguage: "en",
                fixedSeed: ""
            )
        ]
    }

    func loadProfiles() -> [SingerProfile] {
        if let db = database {
            let payloads = db.listSingerProfilePayloads()
            if !payloads.isEmpty {
                let decoder = JSONDecoder()
                let decoded: [SingerProfile] = payloads.compactMap {
                    guard let data = $0.data(using: .utf8) else { return nil }
                    return try? decoder.decode(SingerProfile.self, from: data)
                }
                if !decoded.isEmpty { return decoded }
            }
        }
        // One-time migration from legacy singer_profiles.json
        if let data = try? Data(contentsOf: profilesURL),
           let decoded = try? JSONDecoder().decode([SingerProfile].self, from: data),
           !decoded.isEmpty {
            saveProfiles(decoded)
            return decoded
        }
        return Self.defaultProfiles
    }

    func saveProfiles(_ profiles: [SingerProfile]) {
        if let db = database {
            let enc = JSONEncoder()
            let rows: [(id: String, name: String, payloadJSON: String)] = profiles.compactMap { p in
                guard let data = try? enc.encode(p),
                      let json = String(data: data, encoding: .utf8) else { return nil }
                return (p.id.uuidString, p.name, json)
            }
            try? db.replaceSingerProfiles(rows)
            return
        }
        ensureDirectory()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(profiles) {
            try? data.write(to: profilesURL, options: .atomic)
        }
    }
}

// MARK: - Native AVAudioPlayer Playback Controller

@MainActor
final class MusicAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var currentTrackID: UUID? = nil
    @Published var isPlaying: Bool = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var volume: Float = 0.85 {
        didSet { player?.volume = volume }
    }

    private var player: AVAudioPlayer?
    private var timer: Timer?

    func play(track: MusicTrackItem, url: URL) {
        if currentTrackID == track.id, let p = player {
            if p.isPlaying {
                p.pause()
                isPlaying = false
                stopTimer()
            } else {
                p.play()
                isPlaying = true
                startTimer()
            }
            return
        }
        stop()
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.volume = volume
            p.prepareToPlay()
            p.play()
            self.player = p
            self.currentTrackID = track.id
            self.duration = p.duration
            self.currentTime = 0
            self.isPlaying = true
            startTimer()
        } catch {
            self.isPlaying = false
        }
    }

    func seek(to seconds: Double) {
        guard let p = player else { return }
        let clamped = max(0, min(p.duration, seconds))
        p.currentTime = clamped
        currentTime = clamped
    }

    func stop() {
        stopTimer()
        player?.stop()
        player = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        currentTrackID = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.isPlaying = false
            self.currentTime = 0
            self.stopTimer()
        }
    }

    private func startTimer() {
        stopTimer()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let p = self.player else { return }
                self.currentTime = p.currentTime
                self.isPlaying = p.isPlaying
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}

// MARK: - Music Studio ViewModel

@MainActor
final class MusicStudioViewModel: ObservableObject {
    static let presets: [MusicGenrePreset] = [
        MusicGenrePreset(
            id: "zigvee",
            name: "Zigvee Electro-Pop",
            caption: "Polished futuristic electro-pop anthem, confident lead vocals, catchy pop hooks, driving synth bass, punchy four-on-the-floor beat, bright arpeggiated synthesizers, soaring anthemic chorus, modern high-quality production, heroic triumphant tech energy",
            bpm: 120,
            keyScale: "A Minor",
            timeSignature: "4/4",
            vocalGender: "auto",
            sampleLyrics: """
            [verse]
            Three a.m. and the servers are humming
            Red light blinking but I'm already coming
            Racks in the cold aisle breathing in the dark
            I'm the ghost in the wire, I'm the spark

            [chorus]
            Zigvee, Zigvee
            Keeping all the lights on, doing what I can
            Uptime in my veins, automation in my hands
            I'm the one who holds the line, I'm Zigvee
            """
        ),
        MusicGenrePreset(
            id: "synthwave",
            name: "Neon Synthwave",
            caption: "Retro-futuristic 80s synthwave, warm analog pads, punchy gated reverb drums, driving arpeggiated bassline, glowing nocturnal highway mood, crisp studio master",
            bpm: 108,
            keyScale: "D Minor",
            timeSignature: "4/4",
            vocalGender: "auto",
            sampleLyrics: ""
        ),
        MusicGenrePreset(
            id: "cinematic",
            name: "Epic Orchestra",
            caption: "Sweeping cinematic orchestral score, lush soaring strings, bold brass fanfare, deep taiko percussion, uplifting heroic movie soundtrack, wide concert hall mix",
            bpm: 96,
            keyScale: "C Major",
            timeSignature: "4/4",
            vocalGender: "auto",
            sampleLyrics: ""
        ),
        MusicGenrePreset(
            id: "lofi",
            name: "Chill Lo-Fi Beats",
            caption: "Warm lo-fi hip-hop instrumental, dusty Rhodes electric piano chords, mellow jazz guitar, gentle vinyl crackle, relaxed boom-bap groove, cozy late-night coding vibe",
            bpm: 82,
            keyScale: "F Major",
            timeSignature: "4/4",
            vocalGender: "auto",
            sampleLyrics: ""
        ),
        MusicGenrePreset(
            id: "cyberpunk-rock",
            name: "Cyberpunk Rock",
            caption: "Retro-futuristic rock with distorted guitar, synthesized bass, and atmospheric effects, ideal for video games and sci-fi projects",
            bpm: 120,
            keyScale: "D Minor",
            timeSignature: "4/4",
            vocalGender: "male",
            sampleLyrics: "In the neon city, we ignite the night"
        ),
        MusicGenrePreset(
            id: "indie-folk",
            name: "Indie Folk",
            caption: "Simple acoustic folk with acoustic guitar, banjo, and harmonica, perfect for storytelling and introspection",
            bpm: 70,
            keyScale: "A Major",
            timeSignature: "4/4",
            vocalGender: "female",
            sampleLyrics: "Underneath the old oak tree, we'll sit and sing"
        ),
        MusicGenrePreset(
            id: "ambient-space",
            name: "Ambient Space",
            caption: "Spacey, atmospheric soundscapes with synths, ambient pads, and subtle drones, ideal for sci-fi and fantasy environments",
            bpm: 80,
            keyScale: "C Major",
            timeSignature: "4/4",
            vocalGender: "auto",
            sampleLyrics: "Whispers in the void, distant celestial bodies"
        ),
        MusicGenrePreset(
            id: "lofi-chillhop",
            name: "Lo-Fi Chillhop",
            caption: "Relaxing, mellow beats with a focus on atmosphere and mood",
            bpm: 82,
            keyScale: "F Major",
            timeSignature: "4/4",
            vocalGender: "auto",
            sampleLyrics: "Chill beats, ambient pads, and soothing melodies"
        ),
        MusicGenrePreset(
            id: "orchestral-trailer",
            name: "Orchestral Trailer",
            caption: "Grand, epic soundscapes perfect for trailers and epic moments",
            bpm: 110,
            keyScale: "D Minor",
            timeSignature: "4/4",
            vocalGender: "auto",
            sampleLyrics: "Grand strings, brass, and percussion, perfect for epic moments"
        ),
        MusicGenrePreset(
            id: "synthwave-outrun",
            name: "Synthwave Outrun",
            caption: "High-energy, futuristic soundscapes with a focus on speed and excitement",
            bpm: 118,
            keyScale: "A Minor",
            timeSignature: "4/4",
            vocalGender: "male",
            sampleLyrics: "Synth leads, drum machines, and futuristic beats, perfect for high-energy moments"
        )
    ]

    static let keyScaleOptions: [String] = [
        "", "C Major", "A Minor", "G Major", "E Minor", "D Major", "B Minor",
        "F Major", "D Minor", "A Major", "F# Minor", "E Major", "C# Minor", "Bb Major", "G Minor"
    ]

    static let timeSignatureOptions: [String] = ["4/4", "3/4", "2/4", "6/8"]
    static let vocalGenderOptions: [(id: String, label: String)] = [
        ("", "Auto"), ("male", "Male"), ("female", "Female"), ("duet", "Duet"), ("choir", "Choir")
    ]
    static let vocalLanguageOptions: [(id: String, label: String)] = [
        ("en", "English"), ("es", "Spanish"), ("fr", "French"), ("de", "German"),
        ("it", "Italian"), ("pt", "Portuguese"), ("ja", "Japanese"), ("ko", "Korean"),
        ("zh", "Chinese"), ("hi", "Hindi"), ("unknown", "Auto")
    ]

    // Model Selection (Local Metal + Cloud Lyria + External MCP)
    @Published var selectedModel: MusicModelKind = .aceStepTurbo {
        didSet {
            guard oldValue != selectedModel else { return }
            applyModelDefaults()
            refreshModelStatus()
        }
    }
    @Published var selectedMCPServerID: UUID? = nil

    // Parameters
    @Published var caption: String = MusicStudioViewModel.presets[0].caption
    @Published var lyrics: String = MusicStudioViewModel.presets[0].sampleLyrics
    @Published var instrumental: Bool = false
    @Published var vocalGender: String = "female" {
        didSet {
            guard oldValue != vocalGender else { return }
            syncCaptionGenderCue(to: vocalGender)
        }
    }
    @Published var vocalLanguage: String = "en"
    @Published var bpm: Int = 120
    @Published var durationSeconds: Double = 30.0
    @Published var keyScale: String = "A Minor"
    @Published var timeSignature: String = "4/4"
    @Published var inferenceSteps: Int = 8
    @Published var guidanceScale: Float = 1.0
    @Published var samplerMode: AceStepSamplerMode = .euler
    @Published var seedText: String = ""
    @Published var fadeInSeconds: Double = 0.0
    @Published var fadeOutSeconds: Double = 1.5
    @Published var audioFormat: AceStepAudioFormat = .m4a
    @Published var outputName: String = ""
    @Published var coverArtURL: URL? = nil

    // Singer Profiles
    @Published var singerProfiles: [SingerProfile] = []
    @Published var selectedProfileID: UUID? = nil

    // Library & Search
    @Published var tracks: [MusicTrackItem] = []
    @Published var searchQuery: String = ""
    @Published var favoritesOnly: Bool = false

    // Runtime & Status
    @Published var isGenerating: Bool = false
    @Published var progressStage: String = ""
    @Published var progressFraction: Double = 0
    @Published var progressDetail: String = ""
    @Published var statusError: String? = nil
    @Published var modelsReady: Bool = false
    @Published var readinessLabel: String = "Ready"
    @Published var missingModels: [String] = []

    let store: MusicLibraryStore
    let externalAPIs: ExternalAPISettingsStore
    let mcpStore: MCPSettingsStore
    let player = MusicAudioPlayer()
    var onBeforeGenerateFreeLocalLLM: (() -> Void)?
    private var generationTask: Task<Void, Never>?

    init(
        store: MusicLibraryStore = MusicLibraryStore(),
        externalAPIs: ExternalAPISettingsStore? = nil,
        mcpStore: MCPSettingsStore? = nil
    ) {
        self.store = store
        self.externalAPIs = externalAPIs ?? ExternalAPISettingsStore()
        self.mcpStore = mcpStore ?? MCPSettingsStore()
        self.tracks = store.loadTracks()
        self.singerProfiles = store.loadProfiles()
        self.selectedMCPServerID = self.mcpStore.servers.first?.id
        refreshModelStatus()
    }

    var modelsDirectory: URL {
        switch selectedModel {
        case .aceStepTurbo, .aceStepBase, .aceStepSFT:
            return AceStepMLXEngine.defaultModelsDirectory()
        case .stableAudioOpenSmall:
            return StableAudioMLXEngine.defaultModelsDirectory()
        case .musicGenSmall:
            return MusicGenMLXEngine.defaultModelsDirectory()
        case .diffRhythm:
            return DiffRhythmMLXEngine.defaultModelsDirectory()
        case .googleLyria4, .googleLyria35, .googleLyria3Pro, .googleLyria3Clip, .mcpServer:
            return StorageLocations.directory(for: .llmModels)
        }
    }

    func applyModelDefaults() {
        durationSeconds = max(selectedModel.minDurationSeconds, min(selectedModel.maxDurationSeconds, durationSeconds))
        inferenceSteps = selectedModel.defaultSteps
        guidanceScale = selectedModel.defaultGuidanceScale
        if !selectedModel.supportsLyrics {
            instrumental = true
        }
    }

    func isModelReady(_ kind: MusicModelKind) -> Bool {
        switch kind {
        case .aceStepTurbo:
            return AceStepMLXEngine.modelsStatus(in: AceStepMLXEngine.defaultModelsDirectory(), variantSubdirectory: "acestep-v15-turbo").ready
        case .aceStepBase:
            return AceStepMLXEngine.modelsStatus(in: AceStepMLXEngine.defaultModelsDirectory(), variantSubdirectory: "acestep-v15-base").ready
        case .aceStepSFT:
            return AceStepMLXEngine.modelsStatus(in: AceStepMLXEngine.defaultModelsDirectory(), variantSubdirectory: "acestep-v15-sft").ready
        case .stableAudioOpenSmall:
            return StableAudioMLXEngine.modelsStatus(in: StableAudioMLXEngine.defaultModelsDirectory()).ready
        case .musicGenSmall:
            return MusicGenMLXEngine.modelsStatus(in: MusicGenMLXEngine.defaultModelsDirectory()).ready
        case .diffRhythm:
            return DiffRhythmMLXEngine.modelsStatus(in: DiffRhythmMLXEngine.defaultModelsDirectory()).ready
        case .googleLyria4, .googleLyria35, .googleLyria3Pro, .googleLyria3Clip:
            return externalAPIs.hasKey(for: .gemini)
        case .mcpServer:
            return !mcpStore.servers.isEmpty
        }
    }

    func refreshModelStatus() {
        switch selectedModel {
        case .aceStepTurbo:
            let st = AceStepMLXEngine.modelsStatus(in: AceStepMLXEngine.defaultModelsDirectory(), variantSubdirectory: "acestep-v15-turbo")
            modelsReady = st.ready
            missingModels = st.missing
            readinessLabel = st.ready ? "Metal Ready" : "Not Downloaded"
        case .aceStepBase:
            let st = AceStepMLXEngine.modelsStatus(in: AceStepMLXEngine.defaultModelsDirectory(), variantSubdirectory: "acestep-v15-base")
            modelsReady = st.ready
            missingModels = st.missing
            readinessLabel = st.ready ? "Metal Ready" : "Not Downloaded"
        case .aceStepSFT:
            let st = AceStepMLXEngine.modelsStatus(in: AceStepMLXEngine.defaultModelsDirectory(), variantSubdirectory: "acestep-v15-sft")
            modelsReady = st.ready
            missingModels = st.missing
            readinessLabel = st.ready ? "Metal Ready" : "Not Downloaded"
        case .stableAudioOpenSmall:
            let st = StableAudioMLXEngine.modelsStatus(in: StableAudioMLXEngine.defaultModelsDirectory())
            modelsReady = st.ready
            missingModels = st.missing
            readinessLabel = st.ready ? "Metal Ready" : "Not Downloaded"
        case .musicGenSmall:
            let st = MusicGenMLXEngine.modelsStatus(in: MusicGenMLXEngine.defaultModelsDirectory())
            modelsReady = st.ready
            missingModels = st.missing
            readinessLabel = st.ready ? "Metal Ready" : "Not Downloaded"
        case .diffRhythm:
            let st = DiffRhythmMLXEngine.modelsStatus(in: DiffRhythmMLXEngine.defaultModelsDirectory())
            modelsReady = st.ready
            missingModels = st.missing
            readinessLabel = st.ready ? "Metal Ready" : "Not Downloaded"
        case .googleLyria4, .googleLyria35, .googleLyria3Pro, .googleLyria3Clip:
            let hasKey = externalAPIs.hasKey(for: .gemini)
            modelsReady = hasKey
            missingModels = hasKey ? [] : ["Gemini API key in Settings (⌘,)"]
            readinessLabel = hasKey ? "Gemini Ready" : "API Key Needed"
        case .mcpServer:
            if selectedMCPServerID == nil {
                selectedMCPServerID = mcpStore.servers.first?.id
            }
            let hasServer = mcpStore.servers.contains(where: { $0.id == selectedMCPServerID }) || !mcpStore.servers.isEmpty
            modelsReady = hasServer
            missingModels = hasServer ? [] : ["Configure an MCP server in Settings (⌘,)"]
            readinessLabel = hasServer ? "MCP Ready" : "No MCP Server"
        }
    }

    var filteredTracks: [MusicTrackItem] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return tracks.filter { item in
            if favoritesOnly && !item.isFavorite { return false }
            if q.isEmpty { return true }
            return item.title.lowercased().contains(q)
                || item.caption.lowercased().contains(q)
                || item.lyrics.lowercased().contains(q)
                || item.keyScale.lowercased().contains(q)
        }
    }

    func syncCaptionGenderCue(to gender: String) {
        let g = gender.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard g == "female" || g == "male" else { return }
        let opposite = (g == "female") ? "male" : "female"
        if let rx = try? NSRegularExpression(pattern: "\\b\(opposite)\\b", options: [.caseInsensitive]) {
            let range = NSRange(caption.startIndex..<caption.endIndex, in: caption)
            let updated = rx.stringByReplacingMatches(in: caption, options: [], range: range, withTemplate: g)
            if updated != caption {
                caption = updated
            }
        }
    }

    func applyPreset(_ preset: MusicGenrePreset) {
        caption = preset.caption
        bpm = preset.bpm
        keyScale = preset.keyScale
        timeSignature = preset.timeSignature
        vocalGender = preset.vocalGender == "auto" ? "" : preset.vocalGender
        if preset.sampleLyrics.isEmpty {
            instrumental = true
            lyrics = ""
        } else {
            instrumental = false
            lyrics = preset.sampleLyrics
        }
    }

    func addSingerProfile(name: String, styleHint: String, gender: String, language: String, seed: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let prof = SingerProfile(
            name: trimmed,
            styleHint: styleHint.trimmingCharacters(in: .whitespacesAndNewlines),
            vocalGender: gender,
            vocalLanguage: language,
            fixedSeed: seed.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        singerProfiles.append(prof)
        selectedProfileID = prof.id
        store.saveProfiles(singerProfiles)
    }

    func deleteSingerProfile(_ id: UUID) {
        singerProfiles.removeAll { $0.id == id }
        if selectedProfileID == id { selectedProfileID = nil }
        store.saveProfiles(singerProfiles)
    }

    func generate() {
        let cleanCaption = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanCaption.isEmpty else {
            statusError = "Enter a music style prompt / caption first."
            return
        }
        refreshModelStatus()
        guard modelsReady else {
            statusError = "\(selectedModel.shortName) is not ready: \(missingModels.joined(separator: ", "))"
            return
        }

        // Unload any active Metal chat LLM before running local Metal music models
        if selectedModel.isLocal {
            onBeforeGenerateFreeLocalLLM?()
        }
        player.stop()

        statusError = nil
        isGenerating = true
        progressStage = "Starting \(selectedModel.shortName)…"
        progressFraction = 0.02
        progressDetail = selectedModel.isLocal ? "Preparing Swift Metal pipeline" : "Preparing remote request"

        let activeProfile = singerProfiles.first { $0.id == selectedProfileID }
        let effectiveGender = vocalGender.isEmpty ? (activeProfile?.vocalGender ?? "") : vocalGender
        let effectiveLang = (activeProfile?.vocalLanguage.isEmpty == false && vocalLanguage == "unknown")
            ? (activeProfile?.vocalLanguage ?? "en")
            : vocalLanguage
        let parsedSeed: UInt64? = {
            if let s = UInt64(seedText.trimmingCharacters(in: .whitespacesAndNewlines)) { return s }
            if let ps = activeProfile?.fixedSeed, let s = UInt64(ps) { return s }
            return nil
        }()

        let clampedDuration = max(selectedModel.minDurationSeconds, min(selectedModel.maxDurationSeconds, durationSeconds))
        let variantSubdir: String = {
            switch selectedModel {
            case .aceStepBase: return "acestep-v15-base"
            case .aceStepSFT: return "acestep-v15-sft"
            default: return "acestep-v15-turbo"
            }
        }()

        let req = AceStepMusicRequest(
            caption: cleanCaption,
            lyrics: lyrics,
            instrumental: selectedModel.supportsLyrics ? instrumental : true,
            vocalGender: effectiveGender,
            vocalLanguage: effectiveLang,
            bpm: bpm,
            durationSeconds: clampedDuration,
            keyScale: keyScale,
            timeSignature: timeSignature,
            inferenceSteps: inferenceSteps,
            guidanceScale: guidanceScale,
            shift: 3.0,
            variantSubdirectory: variantSubdir,
            samplerMode: samplerMode,
            seed: parsedSeed,
            fadeInSeconds: fadeInSeconds,
            fadeOutSeconds: fadeOutSeconds,
            audioFormat: audioFormat,
            outputName: outputName,
            coverArtURL: coverArtURL,
            modelsRootDirectory: modelsDirectory,
            outputDirectory: store.directory
        )
        let styleHint = activeProfile?.styleHint ?? ""
        let chosenModel = selectedModel
        let geminiKey = externalAPIs.apiKey(for: .gemini)
        let chosenMCP = mcpStore.servers.first(where: { $0.id == selectedMCPServerID }) ?? mcpStore.servers.first
        let reqCopy = req

        generationTask = Task { [weak self] in
            guard let self else { return }
            let progressCB: @Sendable (AceStepMusicProgress) -> Void = { [weak self] prog in
                Task { @MainActor in
                    self?.progressStage = prog.stage
                    self?.progressFraction = prog.fraction
                    self?.progressDetail = prog.detail
                }
            }
            do {
                let res: AceStepMusicResult
                switch chosenModel {
                case .aceStepTurbo, .aceStepBase, .aceStepSFT:
                    res = try await AceStepMLXEngine.generateSong(request: reqCopy, singerStyleHint: styleHint, onProgress: progressCB)
                case .stableAudioOpenSmall:
                    res = try await StableAudioMLXEngine.generateAudio(request: reqCopy, onProgress: progressCB)
                case .musicGenSmall:
                    res = try await MusicGenMLXEngine.generateMusic(request: reqCopy, onProgress: progressCB)
                case .diffRhythm:
                    res = try await DiffRhythmMLXEngine.generateSong(request: reqCopy, singerStyleHint: styleHint, onProgress: progressCB)
                case .googleLyria4, .googleLyria35, .googleLyria3Pro, .googleLyria3Clip:
                    res = try await GoogleLyriaMusicClient.generateSong(
                        modelID: chosenModel.rawValue,
                        apiKey: geminiKey,
                        request: reqCopy,
                        singerStyleHint: styleHint,
                        onProgress: progressCB
                    )
                case .mcpServer:
                    guard let srv = chosenMCP else {
                        throw NSError(domain: "MCPMusicClient", code: 404, userInfo: [NSLocalizedDescriptionKey: "No MCP server configured. Add one in Settings (⌘,)."])
                    }
                    res = try await MCPMusicClient.generateSong(server: srv, request: reqCopy, singerStyleHint: styleHint, onProgress: progressCB)
                }

                let track = MusicTrackItem(
                    title: res.outputURL.deletingPathExtension().lastPathComponent,
                    fileName: res.outputURL.lastPathComponent,
                    createdAt: Date(),
                    durationSeconds: res.durationSeconds,
                    bpm: reqCopy.bpm,
                    keyScale: reqCopy.keyScale,
                    timeSignature: reqCopy.timeSignature,
                    caption: res.effectiveCaption,
                    lyrics: reqCopy.instrumental ? "" : reqCopy.lyrics,
                    instrumental: reqCopy.instrumental,
                    vocalGender: reqCopy.vocalGender,
                    vocalLanguage: reqCopy.vocalLanguage,
                    seed: res.seedUsed,
                    steps: reqCopy.inferenceSteps,
                    audioFormat: res.outputURL.pathExtension.lowercased(),
                    isFavorite: false,
                    coverArtPath: reqCopy.coverArtURL?.path,
                    generationSeconds: res.elapsedSeconds,
                    modelName: chosenModel.shortName
                )
                self.tracks.insert(track, at: 0)
                self.store.saveTracks(self.tracks)
                self.isGenerating = false
                self.progressFraction = 1.0
                self.progressDetail = String(format: "Generated with %@ in %.1fs", chosenModel.shortName, res.elapsedSeconds)
                self.player.play(track: track, url: res.outputURL)
            } catch is CancellationError {
                self.isGenerating = false
                self.progressStage = "Cancelled"
                self.progressDetail = "Music generation stopped."
            } catch {
                self.isGenerating = false
                self.statusError = error.localizedDescription
            }
        }
    }

    func stopGeneration() {
        generationTask?.cancel()
        generationTask = nil
    }

    func toggleFavorite(_ track: MusicTrackItem) {
        guard let idx = tracks.firstIndex(where: { $0.id == track.id }) else { return }
        tracks[idx].isFavorite.toggle()
        store.saveTracks(tracks)
    }

    func renameTrack(_ track: MusicTrackItem, newTitle: String) {
        let clean = AceStepMLXEngine.sanitizeOutputName(newTitle)
        guard !clean.isEmpty, let idx = tracks.firstIndex(where: { $0.id == track.id }) else { return }
        let oldURL = store.fileURL(for: track)
        let ext = oldURL.pathExtension
        let newFileName = "\(clean).\(ext)"
        let newURL = store.directory.appendingPathComponent(newFileName)
        if oldURL != newURL, !FileManager.default.fileExists(atPath: newURL.path) {
            try? FileManager.default.moveItem(at: oldURL, to: newURL)
            tracks[idx].fileName = newFileName
        }
        tracks[idx].title = clean
        store.saveTracks(tracks)
    }

    func deleteTrack(_ track: MusicTrackItem) {
        if player.currentTrackID == track.id {
            player.stop()
        }
        try? FileManager.default.removeItem(at: store.fileURL(for: track))
        tracks.removeAll { $0.id == track.id }
        store.saveTracks(tracks)
    }

    func reuseParameters(from track: MusicTrackItem) {
        caption = track.caption
        lyrics = track.lyrics
        instrumental = track.instrumental
        vocalGender = track.vocalGender
        vocalLanguage = track.vocalLanguage
        bpm = track.bpm
        durationSeconds = max(10, min(300, track.durationSeconds))
        keyScale = track.keyScale
        timeSignature = track.timeSignature
        inferenceSteps = track.steps
        seedText = "\(track.seed)"
    }

    func pickCoverArt() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK {
            coverArtURL = panel.url
        }
    }

    func exportCopy(of track: MusicTrackItem) {
        let src = store.fileURL(for: track)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = track.fileName
        if panel.runModal() == .OK, let dst = panel.url {
            try? FileManager.default.removeItem(at: dst)
            try? FileManager.default.copyItem(at: src, to: dst)
        }
    }
}

// MARK: - SwiftUI Music Studio Window

struct MusicStudioWindowView: View {
    @ObservedObject var viewModel: MusicStudioViewModel
    @ObservedObject private var player: MusicAudioPlayer
    @State private var showNewProfileSheet = false
    @State private var renamingTrack: MusicTrackItem? = nil
    @State private var renameDraft: String = ""

    // New singer profile form state
    @State private var newProfName = ""
    @State private var newProfStyle = ""
    @State private var newProfGender = "male"
    @State private var newProfLang = "en"
    @State private var newProfSeed = ""

    init(viewModel: MusicStudioViewModel) {
        self.viewModel = viewModel
        self.player = viewModel.player
    }

    var body: some View {
        HSplitView {
            leftComposerPanel
                .frame(minWidth: 380, idealWidth: 440, maxWidth: 540)
            rightLibraryPanel
                .frame(minWidth: 420, maxWidth: .infinity)
        }
        .frame(minWidth: 880, minHeight: 620)
        .sheet(isPresented: $showNewProfileSheet) {
            newProfileSheet
        }
        .alert("Rename Track", isPresented: Binding(
            get: { renamingTrack != nil },
            set: { if !$0 { renamingTrack = nil } }
        )) {
            TextField("Track name", text: $renameDraft)
            Button("Save") {
                if let t = renamingTrack {
                    viewModel.renameTrack(t, newTitle: renameDraft)
                }
                renamingTrack = nil
            }
            Button("Cancel", role: .cancel) { renamingTrack = nil }
        }
        .onAppear {
            viewModel.refreshModelStatus()
        }
    }

    private var leftComposerPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Header & Model Readiness Badge
                HStack {
                    Image(systemName: "music.quarternote.3")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Zigvee Music Studio")
                            .font(.headline)
                        Text(viewModel.selectedModel.subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    HStack(spacing: 5) {
                        Circle()
                            .fill(viewModel.modelsReady ? Color.green : Color.orange)
                            .frame(width: 8, height: 8)
                        Text(viewModel.readinessLabel)
                            .font(.caption2.weight(.semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background((viewModel.modelsReady ? Color.green : Color.orange).opacity(0.15))
                    .clipShape(Capsule())
                }

                // Music Model Selector (Local Metal + Cloud Lyria + MCP)
                GroupBox("Music Model") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Picker("Model", selection: $viewModel.selectedModel) {
                                Section("Local Apple Silicon Metal (100% Swift)") {
                                    ForEach(MusicModelKind.localModels) { kind in
                                        Text("\(viewModel.isModelReady(kind) ? "● " : "○ ")\(kind.displayName)")
                                            .tag(kind)
                                    }
                                }
                                Section("Cloud & Remote") {
                                    ForEach(MusicModelKind.cloudModels) { kind in
                                        Text("\(viewModel.isModelReady(kind) ? "● " : "○ ")\(kind.displayName)")
                                            .tag(kind)
                                    }
                                }
                            }
                            .labelsHidden()

                            Button {
                                viewModel.refreshModelStatus()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help("Refresh installed model status")
                        }

                        if viewModel.selectedModel == .mcpServer {
                            if viewModel.mcpStore.servers.isEmpty {
                                Text("No external MCP servers configured yet. Add one in Settings (⌘,).")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            } else {
                                Picker("MCP Server", selection: $viewModel.selectedMCPServerID) {
                                    ForEach(viewModel.mcpStore.servers) { srv in
                                        Text("\(srv.name) (\(srv.url))").tag(Optional(srv.id))
                                    }
                                }
                                .controlSize(.small)
                            }
                        } else if !viewModel.modelsReady {
                            Text("Missing: \(viewModel.missingModels.joined(separator: ", "))")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .lineLimit(2)
                        }
                    }
                    .padding(4)
                }

                // Song Length / Duration Controls
                GroupBox("Song Length") {
                    let minDur = viewModel.selectedModel.minDurationSeconds
                    let maxDur = viewModel.selectedModel.maxDurationSeconds
                    let stepVal: Double = (viewModel.selectedModel == .stableAudioOpenSmall) ? 1 : 5
                    let midDur = ((minDur + maxDur) / 2.0).rounded()
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Duration:")
                                .font(.caption.weight(.semibold))
                            Text("\(formatTime(viewModel.durationSeconds)) (\(Int(viewModel.durationSeconds.rounded()))s)")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.15))
                                .clipShape(Capsule())
                            Spacer()
                            Stepper(
                                "",
                                value: $viewModel.durationSeconds,
                                in: minDur...maxDur,
                                step: stepVal
                            )
                            .id("stepper-\(viewModel.selectedModel.rawValue)")
                            .labelsHidden()
                            .controlSize(.small)
                        }

                        VStack(spacing: 2) {
                            Slider(
                                value: Binding(
                                    get: { max(minDur, min(maxDur, viewModel.durationSeconds)) },
                                    set: { raw in
                                        let snapped = (raw / stepVal).rounded() * stepVal
                                        viewModel.durationSeconds = max(minDur, min(maxDur, snapped))
                                    }
                                ),
                                in: minDur...maxDur
                            )
                            .id("slider-\(viewModel.selectedModel.rawValue)")

                            HStack {
                                Text(formatTime(minDur))
                                Spacer()
                                Text(formatTime(midDur))
                                Spacer()
                                Text(formatTime(maxDur))
                            }
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        }

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(viewModel.selectedModel.durationPresets, id: \.self) { sec in
                                    let isSelected = abs(viewModel.durationSeconds - sec) < 0.5
                                    Button(sec >= 60 ? "\(Int(sec) / 60)m\(Int(sec) % 60 == 0 ? "" : " \(Int(sec) % 60)s")" : "\(Int(sec))s") {
                                        viewModel.durationSeconds = max(minDur, min(maxDur, sec))
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(isSelected ? .accentColor : .secondary)
                                    .controlSize(.mini)
                                }
                            }
                        }
                    }
                    .padding(4)
                }

                // Quick Style Presets
                VStack(alignment: .leading, spacing: 6) {
                    Text("Quick Style Presets")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(MusicStudioViewModel.presets) { preset in
                                Button(preset.name) {
                                    viewModel.applyPreset(preset)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                }

                // Style Caption
                VStack(alignment: .leading, spacing: 5) {
                    Text("Style / Prompt Caption")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    TextEditor(text: $viewModel.caption)
                        .font(.callout)
                        .frame(height: 68)
                        .padding(4)
                        .background(Color(nsColor: .textBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25)))
                }

                // Vocals, Gender, Language & Singer Profiles
                if viewModel.selectedModel.supportsLyrics {
                GroupBox("Vocals & Singer Profile") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("Instrumental Only (No Vocals)", isOn: $viewModel.instrumental)
                            .toggleStyle(.switch)
                            .controlSize(.small)

                        if !viewModel.instrumental {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Vocal Voice").font(.caption2).foregroundStyle(.secondary)
                                    Picker("Voice", selection: $viewModel.vocalGender) {
                                        ForEach(MusicStudioViewModel.vocalGenderOptions, id: \.id) { opt in
                                            Text(opt.label).tag(opt.id)
                                        }
                                    }
                                    .labelsHidden()
                                }
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Language").font(.caption2).foregroundStyle(.secondary)
                                    Picker("Language", selection: $viewModel.vocalLanguage) {
                                        ForEach(MusicStudioViewModel.vocalLanguageOptions, id: \.id) { opt in
                                            Text(opt.label).tag(opt.id)
                                        }
                                    }
                                    .labelsHidden()
                                }
                            }

                            HStack {
                                Text("Singer Profile").font(.caption2).foregroundStyle(.secondary)
                                Spacer()
                                Button("+ New Profile") { showNewProfileSheet = true }
                                    .buttonStyle(.link)
                                    .font(.caption2)
                            }
                            Picker("Singer Profile", selection: $viewModel.selectedProfileID) {
                                Text("None").tag(Optional<UUID>.none)
                                ForEach(viewModel.singerProfiles) { prof in
                                    Text(prof.name).tag(Optional(prof.id))
                                }
                            }
                            .labelsHidden()

                            VStack(alignment: .leading, spacing: 4) {
                                Text("Lyrics ([verse], [pre-chorus], [chorus], [bridge])")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                TextEditor(text: $viewModel.lyrics)
                                    .font(.system(.caption, design: .monospaced))
                                    .frame(height: 110)
                                    .padding(4)
                                    .background(Color(nsColor: .textBackgroundColor))
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                            }
                        }
                    }
                    .padding(4)
                }
                }

                // Musical & Diffusion Controls
                GroupBox("Musical & Model Parameters") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("BPM: \(viewModel.bpm)").font(.caption.monospacedDigit())
                            Slider(value: Binding(
                                get: { Double(viewModel.bpm) },
                                set: { viewModel.bpm = Int($0.rounded()) }
                            ), in: 40...220, step: 1)
                        }

                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Key Scale").font(.caption2).foregroundStyle(.secondary)
                                Picker("Key", selection: $viewModel.keyScale) {
                                    ForEach(MusicStudioViewModel.keyScaleOptions, id: \.self) { k in
                                        Text(k.isEmpty ? "Auto" : k).tag(k)
                                    }
                                }
                                .labelsHidden()
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Time Sig").font(.caption2).foregroundStyle(.secondary)
                                Picker("Time", selection: $viewModel.timeSignature) {
                                    ForEach(MusicStudioViewModel.timeSignatureOptions, id: \.self) { ts in
                                        Text(ts).tag(ts)
                                    }
                                }
                                .labelsHidden()
                            }
                        }

                        if viewModel.selectedModel.supportsSteps {
                            HStack {
                                Text("Steps: \(viewModel.inferenceSteps)").font(.caption.monospacedDigit())
                                Slider(value: Binding(
                                    get: { Double(viewModel.inferenceSteps) },
                                    set: { viewModel.inferenceSteps = Int($0.rounded()) }
                                ), in: 4...60, step: 1)
                            }
                        }

                        if viewModel.selectedModel.supportsCFG {
                            HStack {
                                Text("Guidance (CFG): \(String(format: "%.1f", viewModel.guidanceScale))").font(.caption.monospacedDigit())
                                Slider(value: Binding(
                                    get: { Double(viewModel.guidanceScale) },
                                    set: { viewModel.guidanceScale = Float($0) }
                                ), in: 1.0...12.0, step: 0.5)
                            }
                        }

                        HStack(spacing: 10) {
                            if viewModel.selectedModel == .aceStepTurbo || viewModel.selectedModel == .aceStepBase || viewModel.selectedModel == .aceStepSFT {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Sampler").font(.caption2).foregroundStyle(.secondary)
                                    Picker("Sampler", selection: $viewModel.samplerMode) {
                                        ForEach(AceStepSamplerMode.allCases) { s in
                                            Text(s.label).tag(s)
                                        }
                                    }
                                    .labelsHidden()
                                }
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Seed (blank = random)").font(.caption2).foregroundStyle(.secondary)
                                TextField("Random", text: $viewModel.seedText)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption.monospacedDigit())
                            }
                        }

                        HStack(spacing: 10) {
                            HStack {
                                Text("Fade In: \(String(format: "%.1fs", viewModel.fadeInSeconds))").font(.caption2.monospacedDigit())
                                Slider(value: $viewModel.fadeInSeconds, in: 0...15, step: 0.5)
                            }
                            HStack {
                                Text("Fade Out: \(String(format: "%.1fs", viewModel.fadeOutSeconds))").font(.caption2.monospacedDigit())
                                Slider(value: $viewModel.fadeOutSeconds, in: 0...15, step: 0.5)
                            }
                        }

                        HStack(spacing: 10) {
                            Picker("Format", selection: $viewModel.audioFormat) {
                                ForEach(AceStepAudioFormat.allCases) { f in
                                    Text(f.label).tag(f)
                                }
                            }
                            .controlSize(.small)

                            Button {
                                viewModel.pickCoverArt()
                            } label: {
                                Label(viewModel.coverArtURL?.lastPathComponent ?? "Cover Art…", systemImage: "photo")
                                    .lineLimit(1)
                            }
                            .controlSize(.small)
                        }

                        TextField("Output filename (optional, e.g. Zigvee_Anthem)", text: $viewModel.outputName)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                    }
                    .padding(4)
                }

                // Progress / Error Banner
                if viewModel.isGenerating {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            ProgressView()
                                .controlSize(.small)
                            Text(viewModel.progressStage)
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Text("\(Int(viewModel.progressFraction * 100))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        ProgressView(value: viewModel.progressFraction)
                        Text(viewModel.progressDetail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .background(Color.accentColor.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }

                if let err = viewModel.statusError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.1))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                // Generate / Stop Button
                HStack(spacing: 10) {
                    if viewModel.isGenerating {
                        Button(role: .destructive) {
                            viewModel.stopGeneration()
                        } label: {
                            Label("Stop Generation", systemImage: "stop.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.large)
                    } else {
                        Button {
                            viewModel.generate()
                        } label: {
                            Label("Generate with \(viewModel.selectedModel.shortName)", systemImage: "waveform.badge.plus")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(!viewModel.modelsReady)
                    }
                }
            }
            .padding(16)
        }
    }

    private var rightLibraryPanel: some View {
        VStack(spacing: 0) {
            // Live Playback Deck
            playbackDeck
                .padding(14)
                .background(.bar)
            Divider()

            // Search & Favorites Bar
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search tracks, lyrics, or style…", text: $viewModel.searchQuery)
                        .textFieldStyle(.plain)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.25)))

                Toggle(isOn: $viewModel.favoritesOnly) {
                    Label("Favorites", systemImage: viewModel.favoritesOnly ? "star.fill" : "star")
                }
                .toggleStyle(.button)
                .controlSize(.small)

                Button {
                    viewModel.store.ensureDirectory()
                    NSWorkspace.shared.open(viewModel.store.directory)
                } label: {
                    Label("Folder", systemImage: "folder")
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            if viewModel.filteredTracks.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "music.note.house")
                        .font(.system(size: 40))
                        .foregroundStyle(.tertiary)
                    Text("No generated songs yet")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    Text("Pick a style preset on the left (or customize lyrics, BPM, and voice) and click Generate Song to compose offline on Apple Silicon Metal.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(viewModel.filteredTracks) { track in
                        trackRow(track)
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private var playbackDeck: some View {
        let activeTrack = viewModel.tracks.first { $0.id == player.currentTrackID }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Button {
                    if let active = activeTrack {
                        player.play(track: active, url: viewModel.store.fileURL(for: active))
                    } else if let first = viewModel.filteredTracks.first {
                        player.play(track: first, url: viewModel.store.fileURL(for: first))
                    }
                } label: {
                    Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 34))
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .disabled(viewModel.filteredTracks.isEmpty && activeTrack == nil)

                VStack(alignment: .leading, spacing: 2) {
                    Text(activeTrack?.title ?? "Playback Workspace")
                        .font(.headline)
                        .lineLimit(1)
                    if let t = activeTrack {
                        Text("\(t.bpm) BPM • \(t.keyScale.isEmpty ? "Auto Key" : t.keyScale) • \(t.audioFormat.uppercased()) • Seed \(t.seed)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("\(viewModel.tracks.count) track(s) in ~/Documents/Zigvee/music")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                HStack(spacing: 6) {
                    Image(systemName: "speaker.fill").font(.caption2).foregroundStyle(.secondary)
                    Slider(value: Binding(
                        get: { Double(player.volume) },
                        set: { player.volume = Float($0) }
                    ), in: 0...1)
                    .frame(width: 80)
                }
            }

            HStack(spacing: 8) {
                Text(formatTime(player.currentTime))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Slider(value: Binding(
                    get: { max(0, min(player.duration, player.currentTime)) },
                    set: { player.seek(to: $0) }
                ), in: 0...max(0.1, player.duration))
                .id(player.currentTrackID)
                .disabled(activeTrack == nil)
                Text(formatTime(player.duration))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func trackRow(_ track: MusicTrackItem) -> some View {
        let isActive = player.currentTrackID == track.id
        return HStack(spacing: 10) {
            Button {
                player.play(track: track, url: viewModel.store.fileURL(for: track))
            } label: {
                Image(systemName: (isActive && player.isPlaying) ? "pause.fill" : "play.fill")
                    .frame(width: 26, height: 26)
                    .background(isActive ? Color.accentColor : Color.secondary.opacity(0.16))
                    .foregroundStyle(isActive ? Color.white : Color.primary)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(track.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(track.audioFormat.uppercased())
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.14))
                        .foregroundStyle(Color.accentColor)
                        .clipShape(Capsule())
                    if let m = track.modelName, !m.isEmpty {
                        Text(m)
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.14))
                            .foregroundStyle(.secondary)
                            .clipShape(Capsule())
                    }
                }
                Text("\(formatTime(track.durationSeconds)) • \(track.bpm) BPM • \(track.keyScale.isEmpty ? "Auto" : track.keyScale) • \(track.instrumental ? "Instrumental" : "Vocals") • Seed \(track.seed)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(track.caption)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer()

            Button {
                viewModel.toggleFavorite(track)
            } label: {
                Image(systemName: track.isFavorite ? "star.fill" : "star")
                    .foregroundStyle(track.isFavorite ? .yellow : .secondary)
            }
            .buttonStyle(.plain)
            .help("Favorite")

            Menu {
                Button("Reuse Parameters") { viewModel.reuseParameters(from: track) }
                Button("Rename…") {
                    renameDraft = track.title
                    renamingTrack = track
                }
                Button("Save Copy…") { viewModel.exportCopy(of: track) }
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([viewModel.store.fileURL(for: track)])
                }
                Divider()
                Button("Delete", role: .destructive) { viewModel.deleteTrack(track) }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .frame(width: 24)
        }
        .padding(.vertical, 4)
    }

    private var newProfileSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Singer Profile").font(.headline)
            TextField("Profile name (e.g. Zigvee Male)", text: $newProfName)
                .textFieldStyle(.roundedBorder)
            TextField("Voice & style hint", text: $newProfStyle)
                .textFieldStyle(.roundedBorder)
            HStack {
                Picker("Voice", selection: $newProfGender) {
                    ForEach(MusicStudioViewModel.vocalGenderOptions, id: \.id) { opt in
                        Text(opt.label).tag(opt.id)
                    }
                }
                Picker("Language", selection: $newProfLang) {
                    ForEach(MusicStudioViewModel.vocalLanguageOptions, id: \.id) { opt in
                        Text(opt.label).tag(opt.id)
                    }
                }
            }
            TextField("Optional fixed seed", text: $newProfSeed)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel") { showNewProfileSheet = false }
                Button("Save Profile") {
                    viewModel.addSingerProfile(
                        name: newProfName,
                        styleHint: newProfStyle,
                        gender: newProfGender,
                        language: newProfLang,
                        seed: newProfSeed
                    )
                    newProfName = ""
                    newProfStyle = ""
                    newProfSeed = ""
                    showNewProfileSheet = false
                }
                .buttonStyle(.borderedProminent)
                .disabled(newProfName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 400)
    }

    private func formatTime(_ sec: Double) -> String {
        let total = max(0, Int(sec.rounded()))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
