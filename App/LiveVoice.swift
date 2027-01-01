import AVFoundation
import Core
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

    /// Never let go once made: that waits on the speech service, and freezes the app if it is failing.
    private let usual = SFSpeechRecognizer()
    private var kept: [String: SFSpeechRecognizer] = [:]
    @ObservationIgnored private lazy var recognizer: SFSpeechRecognizer? = self.usual
    /// Asked once: asking waits on the speech service, which holds up the app if it is failing.
    private var onDevice = false
    /// Recognitions in a row that the speech service died on.
    private var failures = 0
    private var switched = false
    /// What is still to try if recognition keeps dying: other kinds of English, and on
    /// the phone before Apple's servers, so that what is said stays here if it can.
    private var others = LiveVoice.otherEnglish
    private static let otherEnglish = [("en-GB", true), ("en-GB", false), ("en-AU", false), ("en-IN", false)]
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
        // A backup that needs the network is no use without it: back to the usual one.
        if switched, recognizer?.isAvailable != true { startOver() }
        guard speech, microphone, let recognizer, recognizer.isAvailable else {
            problem = "Allow Microphone and Speech Recognition for auto-chat in Settings to use live mode."
            return
        }
        failures = 0
        if !switched { onDevice = recognizer.supportsOnDeviceRecognition }
        // Said each time, for as long as what is said keeps going to Apple.
        if switched, !onDevice { problem = Self.goesToApple }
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
        if let text, !text.isEmpty {
            // It is alive: deaths either side of this are not in a row.
            failures = 0
            if cancelsEcho || saying == nil { heard(text) }
        }
        guard over, mine == turn else { return }
        // 1101 and 1107: the speech service died, as it does when iOS's own model
        // for a language is broken. Retrying for ever only keeps it crashing.
        failures = error == 1101 || error == 1107 ? failures + 1 : 0
        // It gives up after a silence. One that fails at once is not retried in a spin.
        var wait = Date().timeIntervalSince(restarted) < 1 ? 2.0 : 0.1
        if failures >= 2 {
            guard switchRecognizer() else {
                // It can come right again by itself, so the next try starts from the top.
                startOver()
                problem = "Speech recognition keeps failing. Try again in a minute. If it goes on, turn Dictation off and on in Settings > General > Keyboard."
                return stop()
            }
            // The speech service needs a moment after dying, or the next one dies with it.
            wait = 3
        }
        Task {
            try? await Task.sleep(for: .seconds(wait))
            if mine == turn { restart() }
        }
    }

    private static let goesToApple = "This iPhone's speech recognition is failing, so what you say goes to Apple to be recognised. "
        + "To fix it, turn Dictation off and on in Settings > General > Keyboard."

    private func startOver() {
        recognizer = usual
        others = Self.otherEnglish
        switched = false
    }

    private func switchRecognizer() -> Bool {
        guard recognizer?.locale.identifier.hasPrefix("en") == true else { return false }
        while !others.isEmpty {
            let (id, local) = others.removeFirst()
            guard let other = kept[id] ?? SFSpeechRecognizer(locale: Locale(identifier: id)) else { continue }
            // Kept before it is judged, so that one turned down isn't let go either.
            kept[id] = other
            guard other.isAvailable, !local || other.supportsOnDeviceRecognition else { continue }
            recognizer = other
            onDevice = local
            switched = true
            failures = 0
            if !local { problem = Self.goesToApple }
            return true
        }
        return false
    }

    func say(_ text: String) {
        guard running, !text.isEmpty else { return }
        saying = saying.map { $0 + " " + text } ?? text
        synthesizer.speak(Speaking.utterance(text))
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

/// How replies sound. Left to itself iOS reads with its basic voice, whatever better one is installed.
enum Speaking {
    /// The voice they picked, by identifier. Empty for the best one installed.
    static let key = "voice"

    static var voices: [Voice] {
        let language = AVSpeechSynthesisVoice.currentLanguageCode()
        let installed = AVSpeechSynthesisVoice.speechVoices().map {
            Voice(id: $0.identifier, name: $0.name, language: $0.language, quality: $0.quality.rawValue,
                  novelty: $0.voiceTraits.contains(.isNoveltyVoice))
        }
        return Voices.suitable(installed, language: language,
                               usual: AVSpeechSynthesisVoice(language: language)?.identifier)
    }

    static func utterance(_ text: String) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        utterance.prefersAssistiveTechnologySettings = true
        let picked = UserDefaults.standard.string(forKey: key).flatMap { AVSpeechSynthesisVoice(identifier: $0) }
        utterance.voice = picked ?? voices.first.flatMap { AVSpeechSynthesisVoice(identifier: $0.id) }
        return utterance
    }
}

/// Keeps the app running after it is left while a task is under way, so the answer is still read
/// out and the banner still comes. iOS suspends an app half a minute after it is left, but leaves
/// one that is playing sound, silence included, running.
@MainActor final class Standby {
    private var player: AVAudioPlayer?
    private var until = Date.distantPast

    var running: Bool { player != nil }
    /// A task still going after this long is not worth the battery.
    var expired: Bool { Date() > until }

    /// False if it couldn't, and only iOS's half a minute is left.
    func start() -> Bool {
        until = Date().addingTimeInterval(15 * 60)
        if player != nil { return true }
        let session = AVAudioSession.sharedInstance()
        do {
            // Mixed with whatever else plays: nothing of theirs is stopped or turned down.
            try session.setCategory(.playback, options: .mixWithOthers)
            try session.setActive(true)
            let silent = try AVAudioPlayer(data: Self.second)
            silent.numberOfLoops = -1
            guard silent.play() else { return false }
            player = silent
            return true
        } catch {
            return false
        }
    }

    /// While a reply is read, other sound is turned down.
    func turnOthersDown() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: .duckOthers)
    }

    /// A reply half read is finished before the sound is given back.
    func stop(after speaker: AVSpeechSynthesizer) {
        guard player != nil else { return }
        player?.stop()
        player = nil
        Task {
            while speaker.isSpeaking { try? await Task.sleep(for: .milliseconds(300)) }
            let session = AVAudioSession.sharedInstance()
            // Unless it has started again, or live mode has taken the session over.
            guard player == nil, session.category == .playback else { return }
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? session.setCategory(.soloAmbient)
        }
    }

    /// A second of nothing, as a WAV file: 8000 samples of 16 bits, all zero.
    private static let second: Data = {
        var file = Data()
        func text(_ value: String) { file.append(contentsOf: value.utf8) }
        func number<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { file.append(contentsOf: $0) } }
        let samples: UInt32 = 16_000
        text("RIFF"); number(36 + samples); text("WAVEfmt ")
        number(UInt32(16)); number(UInt16(1)); number(UInt16(1))
        number(UInt32(8000)); number(UInt32(16_000)); number(UInt16(2)); number(UInt16(16))
        text("data"); number(samples)
        file.append(Data(count: Int(samples)))
        return file
    }()
}
