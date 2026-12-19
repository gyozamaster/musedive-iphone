#if !LAB_PAD
import AVFoundation
import Foundation

/// The audio setup shared by listening and reading out. While the floating agent is up the microphone stays open
/// between turns (`holdOpen`): over another app a recording cannot start, only go on.
@MainActor
enum TalkAudio {
    static var holdOpen = false

    @discardableResult
    static func activate() -> Bool {
        let audio = AVAudioSession.sharedInstance()
        // Held open for minutes: mixing, not ducking, so music elsewhere is not turned down the whole time, and
        // headphones keep playing it (A2DP out, the iPhone's own microphone in).
        let options: AVAudioSession.CategoryOptions = holdOpen
            ? [.defaultToSpeaker, .mixWithOthers, .allowBluetoothA2DP] : [.defaultToSpeaker, .duckOthers]
        do {
            // Setting the category again would restart a running engine's input; only change what differs.
            if audio.category != .playAndRecord || audio.mode != .spokenAudio || audio.categoryOptions != options {
                try audio.setCategory(.playAndRecord, mode: .spokenAudio, options: options)
            }
            // The start and end tones of a turn play while the microphone is already (or still) open.
            try? audio.setAllowHapticsAndSystemSoundsDuringRecording(true)
            try audio.setActive(true)
            return true
        } catch {
            IntentTrace.note("audio activation error=\((error as NSError).code)")
            return false
        }
    }

    static func release() {
        guard !holdOpen else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// The iPhone's microphone for one spoken turn: 16 kHz mono 16-bit, ended by the user's quiet after speaking
/// (VoiceEndDetector), a tap, or the length limit. Nothing is stored or sent from here; the caller sends the note.
@MainActor
final class VoiceRecorder {
    private let engine = AVAudioEngine()
    private var samples = [Int16]()
    private var detector = VoiceEndDetector(rate: MuseVoiceNote.rate)
    private var finished: CheckedContinuation<[Int16]?, Never>?
    private var running = false
    /// The floating agent keeps the input running between turns; samples are kept only during a turn.
    private var keptOpen = false
    private var turns = 0
    private var listenFrom = Date.distantPast
    /// The start tone plays as the turn begins, into an open microphone: not the user's speech.
    static let toneSeconds = 0.4
    /// Over another app the 「話してください」 banner's own sound follows the tone a moment later; 0.8 s keeps both out.
    static let bannerSeconds = 0.8
    /// Live input level 0...1, for the listening indicator.
    var onLevel: ((Double) -> Void)?

    init() {
        let center = NotificationCenter.default
        center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reopen() }
        }
        // A call or Siri takes the microphone; when it gives it back, a kept-open one comes back by itself (or stays
        // closed over another app, where it cannot be started: `open` then says so).
        center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let began = type == AVAudioSession.InterruptionType.began.rawValue
            MainActor.assumeIsolated {
                guard let self else { return }
                if began {
                    self.shutDown()
                    self.finish()
                } else {
                    self.reopen()
                }
            }
        }
    }

    static func permitted() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    /// Whether the microphone is listening (or ready to, for the floating agent) right now.
    var open: Bool { running && engine.isRunning }

    /// Records until the turn ends; the samples (empty when nothing was said), nil when the microphone would not run.
    func record(lead: Double = toneSeconds, onStart: () -> Void, onReady: @escaping @MainActor () -> Void) async -> [Int16]? {
        samples = []
        samples.reserveCapacity(MuseVoiceNote.rate * 4)
        detector = VoiceEndDetector(rate: MuseVoiceNote.rate)
        guard ensureRunning() else { TalkAudio.release(); return nil }
        turns += 1
        let turn = turns
        listenFrom = Date().addingTimeInterval(lead)
        onStart()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(lead))
            guard let self, self.turns == turn, self.finished != nil, self.open else { return }
            onReady()
        }
        // An engine that stops without telling would leave the turn waiting for samples forever.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(VoiceEndDetector.maxSeconds + 5))
            guard let self, self.turns == turn else { return }
            self.finish()
        }
        return await withCheckedContinuation { finished = $0 }
    }

    /// Ends the turn now (a second tap).
    func stop() { finish() }

    /// Opens the microphone for the floating agent, while Adv Pilot is still in front.
    func keepOpen() -> Bool {
        keptOpen = true
        return ensureRunning()
    }

    private func ensureRunning() -> Bool {
        if running && !engine.isRunning { shutDown() }
        return running || start()
    }

    private func reopen() {
        shutDown()
        guard keptOpen || finished != nil else { return }
        if !start() { finish() }
    }

    /// Closes the microphone; a turn still listening ends with what it has.
    func close() {
        keptOpen = false
        finish()
        shutDown()
    }

    private func start() -> Bool {
        guard TalkAudio.activate() else { return false }
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(MuseVoiceNote.rate),
                                            channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: inFormat, to: outFormat) else { return false }
        input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { [weak self] buffer, _ in
            let ratio = outFormat.sampleRate / inFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
            guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
            var given = false
            var error: NSError?
            converter.convert(to: out, error: &error) { _, status in
                if given { status.pointee = .noDataNow; return nil }
                given = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, let data = out.int16ChannelData else { return }
            let chunk = Array(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
            Task { @MainActor [weak self] in self?.take(chunk) }
        }
        do {
            try engine.start()
        } catch {
            IntentTrace.note("audio engine error=\((error as NSError).code)")
            input.removeTap(onBus: 0)
            return false
        }
        running = true
        return true
    }

    private func shutDown() {
        guard running else { return }
        running = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    private func take(_ chunk: [Int16]) {
        guard finished != nil, Date() >= listenFrom else { return }
        samples += chunk
        let ended = detector.feed(chunk)
        onLevel?(chunk.isEmpty ? 0 : min(1, detector.level / 6000))
        if ended { finish() }
    }

    private func finish() {
        guard let finished else { return }
        self.finished = nil
        if !keptOpen { shutDown(); TalkAudio.release() }
        finished.resume(returning: detector.heardSpeech ? samples : [])
    }
}

/// Muse's replies read out on the iPhone in a clear Japanese voice (the system's own; nothing leaves the phone).
@MainActor
final class ReplySpeaker: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    /// Utterances not yet finished or cancelled; the audio is let go when none is left.
    private var pending = Set<ObjectIdentifier>()

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    var speaking: Bool { !pending.isEmpty }

    func say(_ text: String) {
        if TalkAudio.holdOpen {
            TalkAudio.activate()
        } else {
            let audio = AVAudioSession.sharedInstance()
            try? audio.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try? audio.setActive(true)
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.voice
        // A little brisker and brighter than the default (0.5 / 1.0): crisp rather than calm.
        utterance.rate = 0.53
        utterance.pitchMultiplier = 1.05
        utterance.volume = 1.0
        pending.insert(ObjectIdentifier(utterance))
        synthesizer.speak(utterance)
    }

    func stop() {
        let wasSpeaking = !pending.isEmpty
        pending.removeAll()
        synthesizer.stopSpeaking(at: .immediate)
        if wasSpeaking { TalkAudio.release() }
    }

    /// The best Japanese voice installed: an enhanced or premium one when the user has downloaded it.
    private static var voice: AVSpeechSynthesisVoice? {
        let japanese = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "ja-JP" }
        return japanese.max { $0.quality.rawValue < $1.quality.rawValue } ?? AVSpeechSynthesisVoice(language: "ja-JP")
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.done(id) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.done(id) }
    }

    /// Late news of an utterance that stop() already dropped changes nothing.
    private func done(_ id: ObjectIdentifier) {
        guard pending.remove(id) != nil, pending.isEmpty else { return }
        TalkAudio.release()
    }
}
#endif
