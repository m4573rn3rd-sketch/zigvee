import AVFoundation
import Foundation
import Speech

struct VoiceOption: Identifiable, Hashable {
    let id: String          // Empty string "" means System Default
    let displayName: String
}

/// Splits streamed assistant output into natural spoken sentences while stripping Markdown and code fences.
struct SpeechSentenceBuffer {
    private var buffer: String = ""

    mutating func append(_ chunk: String) -> [String] {
        guard !chunk.isEmpty else { return [] }
        buffer += chunk

        // Hold back while inside an unclosed fenced code block so we don't read raw code aloud.
        let fenceCount = buffer.components(separatedBy: "```").count - 1
        if fenceCount % 2 == 1 {
            return []
        }

        var ready: [String] = []
        while let splitIdx = findSentenceBreak(in: buffer) {
            let segment = String(buffer[..<splitIdx])
            buffer = String(buffer[splitIdx...])
            let cleaned = VoiceController.sanitizeForSpeech(segment)
            if !cleaned.isEmpty {
                ready.append(cleaned)
            }
        }
        return ready
    }

    mutating func flush() -> String? {
        let remaining = buffer
        buffer = ""
        let cleaned = VoiceController.sanitizeForSpeech(remaining)
        return cleaned.isEmpty ? nil : cleaned
    }

    mutating func reset() {
        buffer = ""
    }

    private func findSentenceBreak(in text: String) -> String.Index? {
        // Prefer paragraph break
        if let range = text.range(of: "\n\n") {
            return range.upperBound
        }

        // Look for sentence-ending punctuation followed by whitespace (avoid cutting very short fragments like "1. ")
        var idx = text.startIndex
        var count = 0
        while idx < text.endIndex {
            let ch = text[idx]
            let next = text.index(after: idx)
            count += 1
            if (ch == "." || ch == "!" || ch == "?"), count >= 12 {
                if next < text.endIndex && text[next].isWhitespace {
                    return text.index(after: next)
                }
            }
            idx = next
        }
        return nil
    }
}

/// Native macOS Speech-to-Text (`SFSpeechRecognizer` + `AVAudioEngine`) and Text-to-Speech (`AVSpeechSynthesizer`).
@MainActor
final class VoiceController: NSObject, ObservableObject {
    private enum Keys {
        static let spokenEnabled = "zigvee_spoken_responses_enabled"
        static let micEnabled = "zigvee_mic_enabled"
        static let voiceID = "zigvee_voice_identifier"
        static let speechRate = "zigvee_speech_rate"
        static let preferOnDevice = "zigvee_prefer_on_device_stt"
        static let autoSendVoice = "zigvee_auto_send_voice"
    }

    @Published var spokenResponsesEnabled: Bool {
        didSet {
            UserDefaults.standard.set(spokenResponsesEnabled, forKey: Keys.spokenEnabled)
            if !spokenResponsesEnabled {
                stopSpeaking()
            }
        }
    }

    @Published var microphoneEnabled: Bool {
        didSet {
            UserDefaults.standard.set(microphoneEnabled, forKey: Keys.micEnabled)
            if !microphoneEnabled {
                stopListening()
                voiceStatus = nil
            }
        }
    }

    @Published var selectedVoiceIdentifier: String {
        didSet {
            UserDefaults.standard.set(selectedVoiceIdentifier, forKey: Keys.voiceID)
        }
    }

    @Published var speechRate: Float {
        didSet {
            UserDefaults.standard.set(speechRate, forKey: Keys.speechRate)
        }
    }

    @Published var preferOnDeviceRecognition: Bool {
        didSet {
            UserDefaults.standard.set(preferOnDeviceRecognition, forKey: Keys.preferOnDevice)
        }
    }

    @Published var autoSendVoice: Bool {
        didSet {
            UserDefaults.standard.set(autoSendVoice, forKey: Keys.autoSendVoice)
        }
    }

    @Published private(set) var isSpeaking: Bool = false
    @Published private(set) var isListening: Bool = false
    @Published private(set) var audioLevel: Float = 0.0
    @Published var voiceStatus: String?
    @Published private(set) var availableVoices: [VoiceOption] = []

    /// Invoked as live transcription updates the prompt text.
    var onTranscriptUpdate: ((String) -> Void)?
    /// Invoked when auto-send triggers after a brief pause in speech.
    var onAutoSend: ((String) -> Void)?

    private let synthesizer = AVSpeechSynthesizer()
    private var sentenceBuffer = SpeechSentenceBuffer()

    private let audioEngine = AVAudioEngine()
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private var draftPrefix: String = ""
    private var latestTranscript: String = ""

    override init() {
        let defaults = UserDefaults.standard
        self.spokenResponsesEnabled = defaults.object(forKey: Keys.spokenEnabled) as? Bool ?? false
        self.microphoneEnabled = defaults.object(forKey: Keys.micEnabled) as? Bool ?? false
        self.selectedVoiceIdentifier = defaults.string(forKey: Keys.voiceID) ?? ""
        let savedRate = defaults.object(forKey: Keys.speechRate) as? Float ?? AVSpeechUtteranceDefaultSpeechRate
        self.speechRate = min(0.65, max(0.35, savedRate))
        self.preferOnDeviceRecognition = defaults.object(forKey: Keys.preferOnDevice) as? Bool ?? true
        self.autoSendVoice = defaults.object(forKey: Keys.autoSendVoice) as? Bool ?? false

        super.init()
        synthesizer.delegate = self
        refreshAvailableVoices()
    }

    func refreshAvailableVoices() {
        let currentLangPrefix = String(Locale.current.identifier.prefix(2)).lowercased()
        let all = AVSpeechSynthesisVoice.speechVoices()
        let filtered = all.filter { voice in
            let lang = voice.language.lowercased()
            return lang.hasPrefix(currentLangPrefix) || lang.hasPrefix("en")
        }
        let sorted = filtered.sorted { lhs, rhs in
            if lhs.quality.rawValue != rhs.quality.rawValue {
                return lhs.quality.rawValue > rhs.quality.rawValue
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        var options: [VoiceOption] = [VoiceOption(id: "", displayName: "System Default")]
        var seen: Set<String> = [""]
        for v in sorted where !seen.contains(v.identifier) {
            seen.insert(v.identifier)
            let qualityTag: String
            switch v.quality {
            case .premium: qualityTag = " (Premium)"
            case .enhanced: qualityTag = " (Enhanced)"
            default: qualityTag = ""
            }
            options.append(VoiceOption(id: v.identifier, displayName: "\(v.name) — \(v.language)\(qualityTag)"))
        }
        availableVoices = options
    }

    // MARK: - Text-to-Speech (Spoken Responses)

    func beginStreamingSpeech() {
        sentenceBuffer.reset()
        stopSpeaking()
    }

    func enqueueStreamingChunk(_ chunk: String) {
        guard spokenResponsesEnabled else { return }
        let sentences = sentenceBuffer.append(chunk)
        for s in sentences {
            speakRaw(s)
        }
    }

    func flushStreamingSpeech() {
        guard spokenResponsesEnabled else {
            sentenceBuffer.reset()
            return
        }
        if let tail = sentenceBuffer.flush() {
            speakRaw(tail)
        }
    }

    func speakText(_ text: String) {
        let cleaned = Self.sanitizeForSpeech(text)
        guard !cleaned.isEmpty else { return }
        stopSpeaking()
        speakRaw(cleaned)
    }

    func testVoice() {
        speakText("Hello! Zigvee spoken responses are enabled on your Mac.")
    }

    func stopSpeaking() {
        sentenceBuffer.reset()
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        isSpeaking = false
    }

    private func speakRaw(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        if !selectedVoiceIdentifier.isEmpty,
           let voice = AVSpeechSynthesisVoice(identifier: selectedVoiceIdentifier) {
            utterance.voice = voice
        }
        utterance.rate = speechRate
        utterance.postUtteranceDelay = 0.08
        isSpeaking = true
        synthesizer.speak(utterance)
    }

    // MARK: - Speech-to-Text (Microphone Voice Input)

    func toggleListening(existingDraft: String) {
        if isListening {
            stopListening()
        } else {
            Task {
                await startListening(existingDraft: existingDraft)
            }
        }
    }

    func startListening(existingDraft: String) async {
        guard microphoneEnabled else {
            voiceStatus = "Enable Microphone in Settings (⌘,) first."
            return
        }
        guard !isListening else { return }

        // Stop TTS so the microphone doesn't capture the AI's own voice
        stopSpeaking()
        voiceStatus = "Requesting microphone & speech access…"

        let micGranted = await requestMicrophonePermission()
        guard micGranted else {
            voiceStatus = "Microphone access denied. Enable Zigvee in System Settings → Privacy & Security → Microphone."
            return
        }

        let speechStatus = await requestSpeechPermission()
        guard speechStatus == .authorized else {
            voiceStatus = "Speech Recognition denied. Enable Zigvee in System Settings → Privacy & Security → Speech Recognition."
            return
        }

        guard let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable else {
            voiceStatus = "Speech recognizer is currently unavailable on this Mac."
            return
        }
        speechRecognizer = recognizer

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if preferOnDeviceRecognition && recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        recognitionRequest = request

        draftPrefix = existingDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        latestTranscript = ""

        let inputNode = audioEngine.inputNode
        inputNode.removeTap(onBus: 0)
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 && format.channelCount > 0 else {
            voiceStatus = "No active microphone input device detected."
            recognitionRequest = nil
            return
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self, weak request] buffer, _ in
            request?.append(buffer)
            guard let channelData = buffer.floatChannelData?[0] else { return }
            let frameLength = Int(buffer.frameLength)
            guard frameLength > 0 else { return }
            var sum: Float = 0
            for i in 0..<frameLength {
                let sample = channelData[i]
                sum += sample * sample
            }
            let rms = sqrt(sum / Float(frameLength))
            let normalized = min(1.0, max(0.0, rms * 10.0))
            Task { @MainActor [weak self] in
                guard let self, self.isListening else { return }
                self.audioLevel = self.audioLevel * 0.65 + normalized * 0.35
            }
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            recognitionRequest = nil
            voiceStatus = "Could not start microphone: \(error.localizedDescription)"
            return
        }

        isListening = true
        let modeNote = request.requiresOnDeviceRecognition ? "On-device" : "macOS"
        voiceStatus = "Listening (\(modeNote))…"

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self, self.isListening else { return }

                if let result {
                    let spoken = result.bestTranscription.formattedString
                    self.latestTranscript = spoken
                    let combined = self.draftPrefix.isEmpty ? spoken : "\(self.draftPrefix) \(spoken)"
                    self.onTranscriptUpdate?(combined)

                    if self.autoSendVoice && !spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.scheduleAutoSendTimer()
                    }
                    if result.isFinal {
                        let finalText = combined.trimmingCharacters(in: .whitespacesAndNewlines)
                        self.stopListening()
                        if self.autoSendVoice && !finalText.isEmpty {
                            self.onAutoSend?(finalText)
                        }
                    }
                }

                if let error {
                    let nsErr = error as NSError
                    // Ignore benign cancellation errors triggered by stopListening()
                    if nsErr.code != 216 && nsErr.code != 203 && nsErr.code != 1110 {
                        self.voiceStatus = "Speech error: \(error.localizedDescription)"
                    }
                    self.stopListening()
                }
            }
        }
    }

    func stopListening() {
        silenceTimer?.invalidate()
        silenceTimer = nil

        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)

        recognitionRequest?.endAudio()
        recognitionRequest = nil

        recognitionTask?.cancel()
        recognitionTask = nil

        isListening = false
        audioLevel = 0.0
        if voiceStatus?.hasPrefix("Listening") == true || voiceStatus?.hasPrefix("Requesting") == true {
            voiceStatus = nil
        }
    }

    func shutdown() {
        stopListening()
        stopSpeaking()
    }

    private func scheduleAutoSendTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 1.8, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isListening else { return }
                let spoken = self.latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                let combined = self.draftPrefix.isEmpty ? spoken : "\(self.draftPrefix) \(spoken)"
                self.stopListening()
                if !combined.isEmpty {
                    self.onAutoSend?(combined)
                }
            }
        }
    }

    private func requestMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { cont in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    cont.resume(returning: granted)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private func requestSpeechPermission() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        if current != .notDetermined {
            return current
        }
        return await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
    }

    // MARK: - Speech Text Sanitizer

    /// Cleans Markdown, thinking tags, and fenced code blocks so spoken responses sound natural.
    nonisolated static func sanitizeForSpeech(_ raw: String) -> String {
        var text = raw

        // Strip any <think>...</think> blocks
        text = text.replacingOccurrences(
            of: #"<think>[\s\S]*?</think>"#,
            with: " ",
            options: .regularExpression
        )

        // Replace fenced code blocks with a brief spoken cue
        text = text.replacingOccurrences(
            of: #"```[\s\S]*?```"#,
            with: " (code snippet omitted) ",
            options: .regularExpression
        )

        // Convert Markdown links [label](url) -> label
        text = text.replacingOccurrences(
            of: #"\[([^\]]+)\]\([^\)]+\)"#,
            with: "$1",
            options: .regularExpression
        )

        // Strip inline code ticks, bold/italic markers, and heading hashes
        text = text.replacingOccurrences(of: "`", with: "")
        text = text.replacingOccurrences(of: "**", with: "")
        text = text.replacingOccurrences(of: "__", with: "")
        text = text.replacingOccurrences(
            of: #"(?m)^\s{0,3}#{1,6}\s+"#,
            with: "",
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: #"(?m)^\s*[-*•]\s+"#,
            with: "",
            options: .regularExpression
        )

        // Collapse whitespace
        text = text.replacingOccurrences(
            of: #"\s+"#,
            with: " ",
            options: .regularExpression
        )

        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension VoiceController: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.isSpeaking = true
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if !self.synthesizer.isSpeaking {
                self.isSpeaking = false
            }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.isSpeaking = false
        }
    }
}
