// The microphone part is based on Stardive's App/MicCapture.swift.
import AVFoundation
import GeminiAgent

/// Microphone in (16 kHz) and model speech out (24 kHz) on one engine, so that starting to
/// speak never disturbs the microphone. The running microphone also keeps the app alive while
/// another app is in front.
@MainActor
final class AudioIO {
    private(set) var engine: AVAudioEngine?
    /// Microphone buffers so far; the monitor uses it to notice a dead microphone.
    private(set) var buffers = 0

    private var player: AVAudioPlayerNode?
    private let speechFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    private var waiting = 0
    var isPlaying: Bool { waiting > 0 }
    private var generation = 0
    private var whenQuiet: (() -> Void)?

    /// `receive` gets each microphone buffer and its loudness, in order.
    func start(_ receive: @escaping @MainActor (Data, Float) -> Void) throws {
        guard engine == nil else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)
        do {
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0,
                  format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else { throw NoInput() }
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: speechFormat)
            let tap = Tap(sampleRate: format.sampleRate)
            // @Sendable: this runs on the audio thread, not on the main actor.
            input.installTap(onBus: 0, bufferSize: 2048, format: format) { @Sendable [weak self] buffer, _ in
                guard let (audio, loudness) = tap.receive(buffer) else { return }
                DispatchQueue.main.async {
                    guard let self, self.engine != nil else { return }
                    self.buffers += 1
                    receive(audio, loudness)
                }
            }
            self.engine = engine
            self.player = player
            engine.prepare()
            try engine.start()
            player.play()
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        silence()
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Plays 24 kHz 16-bit speech after what is already queued.
    func play(_ pcm: Data) {
        let samples = pcm.withUnsafeBytes { raw in
            (0..<raw.count / 2).map { Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32768 }
        }
        schedule(samples)
    }

    enum Tone { case listen, heard, done, problem }

    func play(_ tone: Tone) {
        let notes: [Float] = switch tone {
        case .listen: [880]
        case .heard: [660]
        case .done: [660, 880]
        case .problem: [440, 330]
        }
        let length = 1_900
        schedule(notes.flatMap { frequency in
            (0..<length).map { index in
                let position = Float(index)
                // Fades in and out, so it does not click.
                let envelope = min(1, min(position, Float(length) - position) / 300)
                return 0.25 * envelope * sin(2 * .pi * frequency * position / 24_000)
            }
        })
    }

    /// Stops what is playing or queued.
    func silence() {
        generation += 1
        waiting = 0
        whenQuiet = nil
        guard let player, engine?.isRunning == true else { return }
        player.stop()
        player.play()
    }

    /// Runs `action` once everything queued has been heard; at once when nothing is playing.
    func afterSpeech(_ action: @escaping () -> Void) {
        if waiting == 0 { action() } else { whenQuiet = action }
    }

    private func schedule(_ samples: [Float]) {
        guard !samples.isEmpty, let player, engine?.isRunning == true,
              let buffer = AVAudioPCMBuffer(pcmFormat: speechFormat, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        waiting += 1
        let current = generation
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { @Sendable [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.generation == current else { return }
                self.waiting -= 1
                if self.waiting == 0, let action = self.whenQuiet {
                    self.whenQuiet = nil
                    action()
                }
            }
        }
        if !player.isPlaying { player.play() }
    }

    private struct NoInput: LocalizedError {
        var errorDescription: String? { "ما في مايك شغال." }
    }

    /// Used only by its microphone callback, which is serial.
    private final class Tap: @unchecked Sendable {
        private var converter: PCM16Converter

        init(sampleRate: Double) { converter = PCM16Converter(inputSampleRate: sampleRate) }

        func receive(_ buffer: AVAudioPCMBuffer) -> (Data, Float)? {
            guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else { return nil }
            let samples = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
            var sum: Float = 0
            for sample in samples { sum += sample * sample }
            return (converter.convert(samples), (sum / Float(samples.count)).squareRoot())
        }
    }
}

/// Decides from loudness when the user has started and finished speaking.
struct SpeechEnd {
    private var floor: Float = 0.004
    private var began = ContinuousClock.now
    private var lastSpeech: ContinuousClock.Instant?

    enum Verdict { case listening, finished, nothingSaid }

    /// `floor` is the room's noise. `speaking` when the user has already begun.
    mutating func begin(floor: Float, speaking: Bool, at now: ContinuousClock.Instant = .now) {
        self.floor = floor
        began = now
        lastSpeech = speaking ? now : nil
    }

    mutating func hear(_ loudness: Float, at now: ContinuousClock.Instant = .now) -> Verdict {
        // The start tone is still in the air.
        guard now - began > .milliseconds(300) else { return .listening }
        if loudness > max(0.01, floor * 3) { lastSpeech = now }
        if now - began > .seconds(25) { return lastSpeech == nil ? .nothingSaid : .finished }
        guard let lastSpeech else { return now - began > .seconds(6) ? .nothingSaid : .listening }
        return now - lastSpeech > .milliseconds(900) ? .finished : .listening
    }
}
