import AVFoundation
import Observation
import Speech

/// The ears and mouth of live mode: the microphone stays open, what is heard is
/// handed on as it comes, and replies are read out.
@MainActor @Observable
final class LiveVoice: NSObject, AVSpeechSynthesizerDelegate {
    private(set) var running = false
    /// What is being read out; nil when quiet.
    private(set) var saying: String?
    var problem: String?
    /// Everything recognised since the last restart.
    var heard: (String) -> Void = { _ in }
    /// It has finished reading out, without being cut off.
    var finished: () -> Void = {}

    private var recognizer = SFSpeechRecognizer()
    /// Asked once: asking waits on the speech service, which holds up the app if it is failing.
    private var onDevice = false
    /// Recognitions in a row that the speech service died on.
    private var failures = 0
    private var switched = false
    private let audio = AVAudioEngine()
    private let synthesizer = AVSpeechSynthesizer()
    private let ear = Ear()
    private var task: SFSpeechRecognitionTask?
    /// Tells a late answer from an old recognition apart.
    private var turn = 0
    private var restarted = Date.distantPast
    private var starting = false
    /// The audio engine has been touched and needs closing.
    private var opened = false
    /// Without echo cancelling the microphone hears the reply too well to listen through it.
    private var cancelsEcho = false

    override init() {
        super.init()
        synthesizer.delegate = self
        let center = NotificationCenter.default
        center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard raw == AVAudioSession.InterruptionType.ended.rawValue else { return }
            Task { @MainActor in self?.reopen() }
        }
        // Headphones coming or going stops the audio engine.
        center.addObserver(forName: .AVAudioEngineConfigurationChange, object: audio, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reopen() }
        }
    }

    /// Call with the app in front: iOS opens a microphone for no other.
    func start() async {
        // An interruption that never said it ended leaves the audio stopped.
        if running { return reopen() }
        guard !starting else { return }
        starting = true
        defer { starting = false }
        problem = nil
        let speech = await withCheckedContinuation { done in
            SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0 == .authorized) }
        }
        let microphone = await AVAudioApplication.requestRecordPermission()
        guard speech, microphone, let recognizer, recognizer.isAvailable else {
            problem = "Allow Microphone and Speech Recognition for auto-chat in Settings to use live mode."
            return
        }
        failures = 0
        if !switched { onDevice = recognizer.supportsOnDeviceRecognition }
        do {
            try open()
        } catch {
            problem = "Couldn't start listening: \(error.localizedDescription)"
            stop()
        }
    }

    private func open() throws {
        let session = AVAudioSession.sharedInstance()
        // Mixing, so that an app a task opens can make a sound without ending this.
        try session.setCategory(.playAndRecord, mode: .default,
                                options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers])
        try session.setActive(true)
        opened = true
        let input = audio.inputNode
        cancelsEcho = (try? input.setVoiceProcessingEnabled(true)) != nil
        if cancelsEcho {
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
            // It works on sound going out as well: with no way out it fails many times a second.
            _ = audio.mainMixerNode
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "auto-chat", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone is available."])
        }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [ear] buffer, _ in ear.take(buffer) }
        audio.prepare()
        try audio.start()
        running = true
        restart()
    }

    /// Restarts audio that something else stopped. The session stays active,
    /// as one let go behind another app could not be taken back.
    private func reopen() {
        guard running, !audio.isRunning else { return }
        do {
            try open()
        } catch {
            problem = "Stopped listening: \(error.localizedDescription)"
            stop()
        }
    }

    func stop() {
        guard opened else { return }
        opened = false
        running = false
        turn += 1
        hush()
        task?.cancel()
        task = nil
        ear.give(nil)
        audio.stop()
        audio.inputNode.removeTap(onBus: 0)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        // The engine takes a recording category to mean this is still listening.
        try? AVAudioSession.sharedInstance().setCategory(.soloAmbient)
    }

    /// Starts a new transcript, leaving the microphone open.
    func restart() {
        guard running, let recognizer else { return }
        turn += 1
        let mine = turn
        task?.cancel()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // On the phone it works from the background, and nothing said leaves it.
        request.requiresOnDeviceRecognition = onDevice
        request.addsPunctuation = true
        ear.give(request)
        restarted = Date()
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let over = error != nil || result?.isFinal == true
            let code = (error as NSError?)?.code
            Task { @MainActor in self?.recognised(text, over: over, error: code, turn: mine) }
        }
    }

    private func recognised(_ text: String?, over: Bool, error: Int?, turn mine: Int) {
        guard running, mine == turn else { return }
        if let text, !text.isEmpty, cancelsEcho || saying == nil { heard(text) }
        guard over, mine == turn else { return }
        // 1101 and 1107: the speech service died, as it does when iOS's own model
        // for a language is broken. Retrying for ever only keeps it crashing.
        failures = error == 1101 || error == 1107 ? failures + 1 : 0
        if failures >= 2, !switchRecognizer() {
            problem = "Speech recognition keeps failing. In Settings > General > Keyboard, turn Dictation off and on again."
            return stop()
        }
        // It gives up after a silence. One that fails at once is not retried in a spin.
        let wait = Date().timeIntervalSince(restarted) < 1 ? 2.0 : 0.1
        Task {
            try? await Task.sleep(for: .seconds(wait))
            if mine == turn { restart() }
        }
    }

    /// Another kind of English is recognised by Apple's servers, which leaves the
    /// broken model alone. It is tried again the next time the app is opened.
    private func switchRecognizer() -> Bool {
        guard !switched, let mine = recognizer?.locale.identifier, mine.hasPrefix("en") else { return false }
        for id in ["en-GB", "en-AU", "en-IN"] where !mine.replacingOccurrences(of: "_", with: "-").hasPrefix(id) {
            guard let other = SFSpeechRecognizer(locale: Locale(identifier: id)), other.isAvailable else { continue }
            recognizer = other
            onDevice = false
            switched = true
            failures = 0
            problem = "This iPhone's speech recognition is failing, so what you say goes to Apple to be recognised. "
                + "To fix it, turn Dictation off and on in Settings > General > Keyboard."
            return true
        }
        return false
    }

    func say(_ text: String) {
        guard running, !text.isEmpty else { return }
        saying = saying.map { $0 + " " + text } ?? text
        let utterance = AVSpeechUtterance(string: text)
        utterance.prefersAssistiveTechnologySettings = true
        synthesizer.speak(utterance)
    }

    func hush() {
        saying = nil
        synthesizer.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard !self.synthesizer.isSpeaking, saying != nil else { return }
            saying = nil
            finished()
        }
    }
}

/// Hands the microphone's buffers, on the audio thread, to the recognition under way.
private final class Ear: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?

    func give(_ next: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock(); defer { lock.unlock() }
        request?.endAudio()
        request = next
    }

    func take(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        request?.append(buffer)
    }
}
