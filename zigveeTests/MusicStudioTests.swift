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
            caption: "ambient orchestral score",
            instrumental: true,
            vocalGender: "female"
        )
        XCTAssertFalse(instEffective.contains("female"))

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
}
