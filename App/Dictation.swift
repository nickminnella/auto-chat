import AVFoundation
import Observation
import Speech

/// Press the mic, talk, press it again. Recognition stays on the phone when it can.
@MainActor @Observable
final class Dictation {
    private(set) var listening = false
    private(set) var text = ""
    var problem: String?

    /// Not made until talked to. The chat screen makes one of these on every redraw and
    /// throws it away, and letting a recognizer go waits on the speech service.
    @ObservationIgnored private lazy var recognizer = SFSpeechRecognizer()
    private let audio = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?

    func start() async {
        problem = nil
        let speech = await withCheckedContinuation { done in
            SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0 == .authorized) }
        }
        let microphone = await AVAudioApplication.requestRecordPermission()
        guard speech, microphone, let recognizer, recognizer.isAvailable else {
            problem = "Allow Microphone and Speech Recognition for auto-chat in Settings to talk to it."
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
            request.addsPunctuation = true
            let input = audio.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0 else { problem = "No microphone is available."; return }
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in request.append(buffer) }
            audio.prepare()
            try audio.start()
            text = ""
            self.request = request
            listening = true
            task = recognizer.recognitionTask(with: request) { [weak self] result, _ in
                guard let transcription = result?.bestTranscription.formattedString else { return }
                Task { @MainActor in self?.text = transcription }
            }
        } catch {
            problem = "Couldn't start listening: \(error.localizedDescription)"
            stop()
        }
    }

    /// Returns what was heard.
    @discardableResult
    func stop() -> String {
        audio.stop()
        audio.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
        listening = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        return text
    }
}
