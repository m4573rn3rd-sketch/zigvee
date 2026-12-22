import AVFoundation
import Foundation
import MLX
import XCTest

final class MusicStudioTests: XCTestCase {

    func testPromptBuilderEffectiveCaptionAndMetadata() {
        let effective = AceStepPromptBuilder.buildEffectiveCaption(
            caption: "energetic synthwave track",
            instrumental: false,
            vocalGender: "male",
            singerStyleHint: "bright heroic vocals"
        )
        XCTAssertTrue(effective.contains("male vocalist"))
        XCTAssertTrue(effective.contains("bright heroic vocals"))
        XCTAssertTrue(effective.contains("energetic synthwave track"))

        // Instrumental mode should NOT inject vocal gender
        let instEffective = AceStepPromptBuilder.buildEffectiveCaption(
            caption: "ambient orchestral score, confident male lead vocals",
            instrumental: true,
            vocalGender: "female"
        )
        XCTAssertFalse(instEffective.contains("female"))
        XCTAssertFalse(instEffective.lowercased().contains("male"))

        // Selecting Female must override any conflicting 'male' phrasing in caption or singer style
        let femaleOverride = AceStepPromptBuilder.buildEffectiveCaption(
            caption: "Polished electro-pop anthem, confident male lead vocals, bright synths",
            instrumental: false,
            vocalGender: "female",
            singerStyleHint: "heroic male vocalist"
        )
        XCTAssertTrue(femaleOverride.lowercased().contains("female"))
        let hasStandaloneMale = (try? NSRegularExpression(pattern: #"\bmale\b"#, options: .caseInsensitive))?
            .firstMatch(in: femaleOverride, range: NSRange(femaleOverride.startIndex..<femaleOverride.endIndex, in: femaleOverride)) != nil
        XCTAssertFalse(hasStandaloneMale, "Conflicting 'male' token leaked into female vocal prompt: \(femaleOverride)")

        let textPrompt = AceStepPromptBuilder.buildTextPrompt(
            caption: effective,
            bpm: 128,
            durationSeconds: 30,
            keyScale: "A Minor",
            timeSignature: "4/4"
        )
        XCTAssertTrue(textPrompt.contains("# Instruction"))
        XCTAssertTrue(textPrompt.contains("# Caption"))
        XCTAssertTrue(textPrompt.contains("- bpm: 128"))
        XCTAssertTrue(textPrompt.contains("- timesignature: 4"))
        XCTAssertTrue(textPrompt.contains("- keyscale: A Minor"))
        XCTAssertTrue(textPrompt.contains("- duration: 30 seconds"))
        XCTAssertTrue(textPrompt.hasSuffix("<|endoftext|>"))

        let lyricsPrompt = AceStepPromptBuilder.buildLyricsPrompt(
            lyrics: "[Verse 1]\nHello world",
            instrumental: false,
            vocalLanguage: "en"
        )
        XCTAssertTrue(lyricsPrompt.contains("# Languages\nen"))
        XCTAssertTrue(lyricsPrompt.contains("# Lyric\n[Verse 1]\nHello world<|endoftext|>"))

        let instLyrics = AceStepPromptBuilder.buildLyricsPrompt(
            lyrics: "Should be ignored",
            instrumental: true,
            vocalLanguage: "en"
        )
        XCTAssertEqual(instLyrics, "# Languages\nunknown\n\n# Lyric\n[Instrumental]<|endoftext|>")
    }

    func testPromptBuilderTimestepSchedule() {
        let turbo8 = AceStepPromptBuilder.timestepSchedule(shift: 3.0, steps: 8)
        XCTAssertEqual(turbo8.count, 8)
        XCTAssertEqual(turbo8.first ?? 0, 1.0, accuracy: 1e-4)
        XCTAssertEqual(turbo8.last ?? 0, 0.3, accuracy: 1e-4)
        for i in 1..<turbo8.count {
            XCTAssertLessThan(turbo8[i], turbo8[i - 1])
        }

        let custom12 = AceStepPromptBuilder.timestepSchedule(shift: 3.0, steps: 12)
        XCTAssertEqual(custom12.count, 12)
        XCTAssertEqual(custom12.first ?? 0, 1.0, accuracy: 1e-4)
        XCTAssertGreaterThan(custom12.last ?? 0, 0.0)
    }

    func testFadeAndNormalizeAudioPostProcessing() {
        var left = [Float](repeating: 0.25, count: 4800)
        var right = [Float](repeating: -0.25, count: 4800)
        left[10] = .nan
        right[11] = .infinity

        AceStepMLXEngine.applyFadesAndNormalize(
            left: &left,
            right: &right,
            sampleRate: 4800,
            fadeInSeconds: 0.2,
            fadeOutSeconds: 0.2
        )

        XCTAssertTrue(left.allSatisfy { $0.isFinite && $0 >= -1.0 && $0 <= 1.0 })
        XCTAssertTrue(right.allSatisfy { $0.isFinite && $0 >= -1.0 && $0 <= 1.0 })
        XCTAssertEqual(left.first ?? 1, 0, accuracy: 1e-4)
        XCTAssertEqual(left.last ?? 1, 0, accuracy: 1e-4)
        XCTAssertGreaterThan(abs(left[2400]), 0.8)
    }

    func testOutputNameSanitization() {
        XCTAssertEqual(AceStepMLXEngine.sanitizeOutputName("Infra Man! v1.5"), "Infra_Man__v1_5")
        let fallback = AceStepMLXEngine.sanitizeOutputName("   ")
        XCTAssertTrue(fallback.hasPrefix("zigvee-song-"))
    }

    func testMusicLibraryStorePersistenceAndProfiles() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-music-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = MusicLibraryStore(directory: tmp)
        store.ensureDirectory()

        // Default profile exists on clean store
        let defaultProfiles = store.loadProfiles()
        XCTAssertFalse(defaultProfiles.isEmpty)

        // Custom profile round-trip
        var profiles = defaultProfiles
        let custom = SingerProfile(
            name: "Synth Diva",
            styleHint: "soaring female synthpop lead",
            vocalGender: "female",
            vocalLanguage: "en",
            fixedSeed: "4242"
        )
        profiles.append(custom)
        store.saveProfiles(profiles)
        let reloadedProfiles = store.loadProfiles()
        XCTAssertEqual(reloadedProfiles.count, profiles.count)
        XCTAssertTrue(reloadedProfiles.contains(where: { $0.name == "Synth Diva" && $0.fixedSeed == "4242" }))

        // Track round-trip (only tracks whose file exists on disk are loaded)
        let audioFile = tmp.appendingPathComponent("test_song.m4a")
        try Data("stub".utf8).write(to: audioFile)
        let track = MusicTrackItem(
            title: "Test Anthem",
            fileName: "test_song.m4a",
            durationSeconds: 30,
            bpm: 120,
            keyScale: "A Minor",
            timeSignature: "4/4",
            caption: "electro-pop",
            lyrics: "[Verse 1]\nTesting",
            instrumental: false,
            vocalGender: "male",
            vocalLanguage: "en",
            seed: 12345,
            steps: 8,
            audioFormat: "m4a",
            isFavorite: true
        )
        store.saveTracks([track])
        let reloadedTracks = store.loadTracks()
        XCTAssertEqual(reloadedTracks.count, 1)
        XCTAssertEqual(reloadedTracks.first?.title, "Test Anthem")
        XCTAssertEqual(reloadedTracks.first?.isFavorite, true)

        // Verify Zigvee default branding (no legacy Inframan references)
        XCTAssertTrue(defaultProfiles.first?.name.contains("Zigvee") == true)
        XCTAssertFalse(defaultProfiles.first?.name.localizedCaseInsensitiveContains("inframan") == true)
        XCTAssertTrue(MusicStudioViewModel.presets.first?.name.contains("Zigvee") == true)
        XCTAssertFalse(MusicStudioViewModel.presets.first?.sampleLyrics.localizedCaseInsensitiveContains("inframan") == true)
    }

    func testMusicModelCatalogRangesAndDefaults() {
        XCTAssertEqual(MusicModelKind.localModels.count, 6)
        XCTAssertEqual(MusicModelKind.cloudModels.count, 5)
        XCTAssertEqual(MusicModelKind.stableAudioOpenSmall.maxDurationSeconds, 11)
        XCTAssertEqual(MusicModelKind.musicGenSmall.maxDurationSeconds, 30)
        XCTAssertEqual(MusicModelKind.aceStepTurbo.maxDurationSeconds, 300)
        XCTAssertEqual(MusicModelKind.googleLyria4.maxDurationSeconds, 300)
        XCTAssertTrue(MusicModelKind.aceStepBase.supportsCFG)
        XCTAssertTrue(MusicModelKind.aceStepSFT.supportsCFG)
        XCTAssertFalse(MusicModelKind.stableAudioOpenSmall.supportsLyrics)
        XCTAssertFalse(MusicModelKind.musicGenSmall.supportsLyrics)
        XCTAssertTrue(MusicModelKind.googleLyria4.isGoogleLyria)
        for kind in MusicModelKind.allCases {
            XCTAssertFalse(kind.durationPresets.isEmpty)
            XCTAssertGreaterThanOrEqual(kind.maxDurationSeconds, kind.minDurationSeconds)
        }
    }

    func testT5UnigramTokenizerRealVocab() throws {
        let candidates = [
            StableAudioMLXEngine.defaultModelsDirectory().appendingPathComponent("text_encoder/tokenizer.json"),
            MusicGenMLXEngine.defaultModelsDirectory().appendingPathComponent("tokenizer.json")
        ]
        guard let tokURL = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw XCTSkip("T5 tokenizer.json not downloaded yet")
        }
        let tok = try T5UnigramTokenizer(tokenizerJSONURL: tokURL)
        let ids = tok.encode("Upbeat synthwave electronic groove at 120 BPM", maxLength: 64)
        XCTAssertGreaterThan(ids.count, 4)
        XCTAssertEqual(ids.last, 1, "T5 Unigram tokenizer must terminate with EOS token ID 1")
    }

    func testAceStepTokenizerRealQwen3Vocab() throws {
        let root = AceStepMLXEngine.defaultModelsDirectory()
        let tokURL = root.appendingPathComponent("Qwen3-Embedding-0.6B/tokenizer.json")
        guard FileManager.default.fileExists(atPath: tokURL.path) else {
            throw XCTSkip("Qwen3-Embedding-0.6B/tokenizer.json not installed locally")
        }
        let tokenizer = try AceStepTokenizer(tokenizerJSONURL: tokURL)
        let prompt = AceStepPromptBuilder.buildTextPrompt(
            caption: "Polished futuristic electro-pop anthem",
            bpm: 120,
            durationSeconds: 30,
            keyScale: "A Minor",
            timeSignature: "4/4"
        )
        let ids = tokenizer.encode(prompt, maxLength: 256)
        XCTAssertGreaterThan(ids.count, 10)
        XCTAssertEqual(ids.last, 151_643, "Expected <|endoftext|> special token ID 151643 at end of prompt")
    }

    func testSilenceLatentLoaderRealCheckpoint() throws {
        let root = AceStepMLXEngine.defaultModelsDirectory()
        let ptURL = root.appendingPathComponent("acestep-v15-turbo/silence_latent.pt")
        guard FileManager.default.fileExists(atPath: ptURL.path) else {
            throw XCTSkip("acestep-v15-turbo/silence_latent.pt not installed locally")
        }
        let arr = try SilenceLatentLoader.load(from: ptURL, dtype: .float32)
        eval(arr)
        XCTAssertEqual(arr.shape, [1, 15_000, 64])
        let slice = arr[0, 0..<10, 0..<4].asArray(Float.self)
        XCTAssertEqual(slice.count, 40)
        XCTAssertTrue(slice.allSatisfy { $0.isFinite })
        XCTAssertGreaterThan(slice.map { abs($0) }.max() ?? 0, 1e-4)
    }

    func testLiveMetalShortSongGenerationIfOptedIn() async throws {
        guard ProcessInfo.processInfo.environment["ZIGVEE_RUN_LIVE_MUSIC_TEST"] == "1" else {
            throw XCTSkip("Set ZIGVEE_RUN_LIVE_MUSIC_TEST=1 to run full Apple Silicon Metal song generation test")
        }
        let root = AceStepMLXEngine.defaultModelsDirectory()
        let status = AceStepMLXEngine.modelsStatus(in: root)
        XCTAssertTrue(status.ready, "Missing models: \(status.missing)")

        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-live-music-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outDir) }

        let req = AceStepMusicRequest(
            caption: "Upbeat futuristic electro-pop synth groove, bright arpeggiated synths, punchy electronic drums",
            lyrics: "",
            instrumental: true,
            vocalGender: "",
            vocalLanguage: "en",
            bpm: 120,
            durationSeconds: 10.0,
            keyScale: "A Minor",
            timeSignature: "4/4",
            inferenceSteps: 8,
            shift: 3.0,
            samplerMode: .euler,
            seed: 424242,
            fadeInSeconds: 0.2,
            fadeOutSeconds: 0.5,
            audioFormat: .m4a,
            outputName: "metal_smoke_test",
            coverArtURL: nil,
            modelsRootDirectory: root,
            outputDirectory: outDir
        )

        let result = try await AceStepMLXEngine.generateSong(request: req) { prog in
            print(String(format: "[MusicTest %.0f%%] %@ — %@", prog.fraction * 100, prog.stage, prog.detail))
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: result.outputURL.path))
        XCTAssertEqual(result.sampleRate, 48_000)
        XCTAssertGreaterThanOrEqual(result.durationSeconds, 9.5)

        let audioFile = try AVAudioFile(forReading: result.outputURL)
        XCTAssertEqual(audioFile.processingFormat.channelCount, 2)
        XCTAssertGreaterThan(audioFile.length, 400_000)

        let frameCount = AVAudioFrameCount(min(audioFile.length, 48_000 * 5))
        guard let buf = AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: frameCount) else {
            XCTFail("Failed to allocate verification PCM buffer")
            return
        }
        try audioFile.read(into: buf)
        let ch0 = buf.floatChannelData![0]
        var sumSq: Double = 0
        for i in 0..<Int(buf.frameLength) {
            let v = Double(ch0[i])
            XCTAssertTrue(v.isFinite)
            sumSq += v * v
        }
        let rms = sqrt(sumSq / Double(max(1, Int(buf.frameLength))))
        print(String(format: "[MusicTest] Generated %@ (%.2fs, elapsed %.1fs, RMS=%.4f)", result.outputURL.lastPathComponent, result.durationSeconds, result.elapsedSeconds, rms))
        XCTAssertGreaterThan(rms, 0.005, "Generated audio appears silent (RMS=\(rms))")
    }

    func testLiveMetalStableAudioIfOptedIn() async throws {
        guard ProcessInfo.processInfo.environment["ZIGVEE_RUN_LIVE_STABLE_AUDIO"] == "1" else {
            throw XCTSkip("Set ZIGVEE_RUN_LIVE_STABLE_AUDIO=1 to run live Stable Audio Open Small Metal test")
        }
        let root = StableAudioMLXEngine.defaultModelsDirectory()
        let status = StableAudioMLXEngine.modelsStatus(in: root)
        XCTAssertTrue(status.ready, "Missing Stable Audio Open Small models: \(status.missing)")

        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-live-sa-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outDir) }

        let req = AceStepMusicRequest(
            caption: "120 BPM crisp futuristic electronic drum loop with bright synth chords",
            lyrics: "",
            instrumental: true,
            bpm: 120,
            durationSeconds: 5.0,
            inferenceSteps: 8,
            seed: 12345,
            fadeInSeconds: 0.1,
            fadeOutSeconds: 0.2,
            audioFormat: .m4a,
            outputName: "stable_audio_smoke",
            modelsRootDirectory: root,
            outputDirectory: outDir
        )
        let result = try await StableAudioMLXEngine.generateAudio(request: req) { prog in
            print(String(format: "[StableAudioTest %.0f%%] %@ — %@", prog.fraction * 100, prog.stage, prog.detail))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.outputURL.path))
        XCTAssertEqual(result.sampleRate, 44_100)
        let audioFile = try AVAudioFile(forReading: result.outputURL)
        XCTAssertEqual(audioFile.processingFormat.channelCount, 2)
        let frameCount = AVAudioFrameCount(min(audioFile.length, 44_100 * 5))
        let buf = AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: frameCount)!
        try audioFile.read(into: buf)
        let ch0 = buf.floatChannelData![0]
        var sumSq = 0.0
        for i in 0..<Int(buf.frameLength) {
            let v = Double(ch0[i])
            XCTAssertTrue(v.isFinite)
            sumSq += v * v
        }
        let rms = sqrt(sumSq / Double(max(1, Int(buf.frameLength))))
        print(String(format: "[StableAudioTest] Generated %@ (%.2fs, elapsed %.1fs, RMS=%.4f)", result.outputURL.lastPathComponent, result.durationSeconds, result.elapsedSeconds, rms))
        XCTAssertGreaterThan(rms, 0.005, "Stable Audio output appears silent (RMS=\(rms))")
    }

    func testLiveMetalMusicGenIfOptedIn() async throws {
        guard ProcessInfo.processInfo.environment["ZIGVEE_RUN_LIVE_MUSICGEN"] == "1" else {
            throw XCTSkip("Set ZIGVEE_RUN_LIVE_MUSICGEN=1 to run live MusicGen Small Metal test")
        }
        let root = MusicGenMLXEngine.defaultModelsDirectory()
        let status = MusicGenMLXEngine.modelsStatus(in: root)
        XCTAssertTrue(status.ready, "Missing MusicGen Small models: \(status.missing)")

        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-live-mg-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outDir) }

        let req = AceStepMusicRequest(
            caption: "Upbeat retro chiptune synth melody with punchy drums",
            lyrics: "",
            instrumental: true,
            bpm: 120,
            durationSeconds: 5.0,
            guidanceScale: 3.0,
            seed: 54321,
            fadeInSeconds: 0.1,
            fadeOutSeconds: 0.2,
            audioFormat: .m4a,
            outputName: "musicgen_smoke",
            modelsRootDirectory: root,
            outputDirectory: outDir
        )
        let result = try await MusicGenMLXEngine.generateMusic(request: req) { prog in
            print(String(format: "[MusicGenTest %.0f%%] %@ — %@", prog.fraction * 100, prog.stage, prog.detail))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.outputURL.path))
        XCTAssertEqual(result.sampleRate, 32_000)
        let audioFile = try AVAudioFile(forReading: result.outputURL)
        let frameCount = AVAudioFrameCount(min(audioFile.length, 32_000 * 5))
        let buf = AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: frameCount)!
        try audioFile.read(into: buf)
        let ch0 = buf.floatChannelData![0]
        var sumSq = 0.0
        for i in 0..<Int(buf.frameLength) {
            let v = Double(ch0[i])
            XCTAssertTrue(v.isFinite)
            sumSq += v * v
        }
        let rms = sqrt(sumSq / Double(max(1, Int(buf.frameLength))))
        print(String(format: "[MusicGenTest] Generated %@ (%.2fs, elapsed %.1fs, RMS=%.4f)", result.outputURL.lastPathComponent, result.durationSeconds, result.elapsedSeconds, rms))
        XCTAssertGreaterThan(rms, 0.005, "MusicGen output appears silent (RMS=\(rms))")
    }

    // MARK: - Video Studio Tests

    func testVideoModelCatalogAndAspectSizes() {
        XCTAssertEqual(VideoModelKind.localModels.count, 2)
        XCTAssertEqual(VideoModelKind.cloudModels.count, 6)
        XCTAssertEqual(VideoAspectRatio.landscape16x9.pixelSize(resolution: .hd720).width, 1280)
        XCTAssertEqual(VideoAspectRatio.landscape16x9.pixelSize(resolution: .hd720).height, 720)
        XCTAssertEqual(VideoAspectRatio.portrait9x16.pixelSize(resolution: .hd1080).width, 1080)
        XCTAssertEqual(VideoAspectRatio.portrait9x16.pixelSize(resolution: .hd1080).height, 1920)
        for kind in VideoModelKind.allCases {
            XCTAssertFalse(kind.durationPresets.isEmpty)
            XCTAssertGreaterThanOrEqual(kind.maxDurationSeconds, kind.minDurationSeconds)
        }
    }

    func testVideoLibraryStorePersistence() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-video-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = VideoLibraryStore(directory: tmp)
        store.ensureDirectory()
        let mp4 = tmp.appendingPathComponent("sample.mp4")
        try Data("mp4".utf8).write(to: mp4)

        let item = VideoItem(
            title: "Zigvee Launch",
            fileName: "sample.mp4",
            durationSeconds: 8,
            width: 1280,
            height: 720,
            fps: 30,
            aspectRatio: "16:9",
            prompt: "Zigvee electric-blue studio",
            modelName: "Metal Storyboard",
            hasAudioTrack: true,
            isFavorite: true
        )
        store.saveVideos([item])
        let loaded = store.loadVideos()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.title, "Zigvee Launch")
        XCTAssertEqual(loaded.first?.hasAudioTrack, true)
    }

    func testNativeSwiftVideoRendererCreatesPlayableMP4() async throws {
        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("zigvee-video-render-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outDir) }

        let req = NativeSwiftVideoRenderer.Request(
            prompt: "Zigvee futuristic electric-blue neural studio",
            titleOverlay: "Zigvee",
            durationSeconds: 2.0,
            fps: 24,
            aspectRatio: .landscape16x9,
            resolution: .hd720,
            motion: .kenBurnsZoomIn,
            sourceImageURLs: [],
            soundtrackURL: nil,
            outputName: "zigvee_smoke_video",
            outputDirectory: outDir
        )
        let res = try await NativeSwiftVideoRenderer.renderVideo(request: req) { _ in }
        XCTAssertTrue(FileManager.default.fileExists(atPath: res.outputURL.path))
        XCTAssertEqual(res.width, 1280)
        XCTAssertEqual(res.height, 720)

        let asset = AVURLAsset(url: res.outputURL)
        let dur = try await asset.load(.duration).seconds
        let tracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
        XCTAssertGreaterThanOrEqual(dur, 1.8)
    }
}
