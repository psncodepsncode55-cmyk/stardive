import AVFoundation
import Combine
import Foundation
import GeminiAgent
import RunnerClient
import UIKit

/// The app's one session: microphone, Gemini Live and the phone.
@MainActor
final class VoiceController: ObservableObject {
    static let shared = VoiceController()

    @Published private(set) var isStarting = false
    @Published private(set) var isRunning = false
    @Published private(set) var state = LiveAgent.State.idle
    @Published private(set) var note = ""
    @Published private(set) var heard = ""
    @Published private(set) var answer = ""
    @Published private(set) var problem = ""
    @Published private(set) var level: Float = 0
    @Published private(set) var hasKey = SecretStore.get(.gemini) != nil
    @Published private(set) var log: [String] = []
    /// Listens again by itself after every command, without a button.
    @Published var handsFree = UserDefaults.standard.object(forKey: "handsFree") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(handsFree, forKey: "handsFree")
            problemsInARow = 0
        }
    }
    /// Too many commands failed one after the other, so it waits for the button.
    var handsFreeWaits: Bool { problemsInARow >= 3 }

    /// The model and the voice, kept between launches.
    @Published var options = LiveOptions(model: LiveModel(rawValue: UserDefaults.standard.string(forKey: "model") ?? "") ?? .live1,
                                         voice: UserDefaults.standard.string(forKey: "voice") ?? "") {
        didSet {
            UserDefaults.standard.set(options.model.rawValue, forKey: "model")
            UserDefaults.standard.set(options.voice, forKey: "voice")
            session?.options = options
        }
    }
    /// The model working now, for the screen.
    @Published private(set) var modelName = ""
    private var session: LiveSession?

    /// The jobs the user taught.
    @Published private(set) var jobs: [Job] = []
    private let book = JobBook(file: URL.applicationSupportDirectory.appending(path: "jobs.json"))

    private let audio = AudioIO()
    private var agent: LiveAgent?
    private var monitor: AudioInputMonitor?
    private var watch: Timer?
    private var speech = SpeechEnd()
    private var speechStart = SpeechStart()
    private var startedBySpeech = false
    private var deafUntil = ContinuousClock.now
    @Published private var problemsInARow = 0
    private var levelShown = ContinuousClock.now
    private let systemVoice = AVSpeechSynthesizer()

    private init() {
        jobs = book.jobs
        book.onChange = { [weak self] in self?.jobs = $0 }
    }

    func removeJob(_ job: Job) { book.remove(job.name) }

    // MARK: - Session

    func start() async {
        guard !isRunning, !isStarting else { return }
        problem = ""
        guard let key = SecretStore.get(.gemini) else {
            problem = "حط مفتاح Gemini في الإعدادات أول."
            return
        }
        isStarting = true
        defer { isStarting = false; note = "" }
        do {
            guard await AVAudioApplication.requestRecordPermission() else {
                problem = "لازم تسمح بالمايك من إعدادات الآيفون."
                return
            }
            let phone = try await connectRunner()
            try audio.start { [weak self] in self?.microphone($0, $1) }
            let session = LiveSession(apiKey: key, options: options)
            session.onModel = { [weak self] model, standsIn in
                self?.modelName = model.title + (standsIn ? " (احتياطي)" : "")
                self?.add("model: \(model.rawValue)\(standsIn ? ", standing in" : "")")
            }
            self.session = session
            connect(LiveAgent(phone: phone, session: session, errors: PhoneErrors.agent, jobs: book))
            problemsInARow = 0
            isRunning = true
            keepMicrophoneAlive()
            add("session started")
        } catch {
            audio.stop()
            problem = PhoneErrors.explain(error)
        }
    }

    func stop() {
        agent?.stop()
        agent = nil
        session = nil
        modelName = ""
        watch?.invalidate()
        watch = nil
        monitor?.stop()
        monitor = nil
        audio.stop()
        isRunning = false
        state = .idle
        level = 0
        add("session stopped")
    }

    /// The one talk control: starts listening, or ends the sentence when already listening.
    /// During work it stops the work and listens.
    func talk() {
        guard let agent, monitor?.paused != true else { return }
        problemsInARow = 0
        if state == .listening {
            endSentence()
        } else {
            agent.beginTalk()
        }
    }

    func stopWork() { agent?.stop() }

    func saveKey(_ key: String) -> Bool {
        let saved = SecretStore.set(key, for: .gemini)
        hasKey = SecretStore.get(.gemini) != nil
        problem = ""
        return saved
    }

    func removeKey() {
        SecretStore.remove(.gemini)
        hasKey = SecretStore.get(.gemini) != nil
    }

    // MARK: - Parts

    private func connect(_ agent: LiveAgent) {
        self.agent = agent
        agent.onState = { [weak self] state, detail in
            guard let self else { return }
            self.state = state
            switch state {
            case .listening:
                self.heard = ""; self.answer = ""; self.problem = ""
                self.systemVoice.stopSpeaking(at: .immediate)
                self.speech.begin(floor: self.speechStart.floor, speaking: self.startedBySpeech)
                // A tone now would cover what the user is saying.
                if !self.startedBySpeech { self.audio.play(.listen) }
            case .asking:
                self.answer = detail
            default: break
            }
        }
        agent.onHeard = { [weak self] in self?.heard = $0 }
        agent.onAudio = { [weak self] in self?.audio.play($0) }
        agent.onSilence = { [weak self] in self?.audio.silence() }
        agent.onQuestion = { [weak self] in
            guard let self else { return }
            self.audio.afterSpeech { [weak self] in
                guard let self, self.state == .asking else { return }
                self.agent?.beginTalk()
            }
        }
        agent.onFinish = { [weak self] summary, problem in
            guard let self else { return }
            self.answer = summary
            if let problem {
                self.problem = problem
                self.problemsInARow += 1
                self.audio.play(.problem)
                self.say(problem)
            } else {
                self.problemsInARow = 0
                self.audio.play(.done)
            }
        }
        agent.onLog = { [weak self] in self?.add($0) }
    }

    /// Problems are read by the iPhone's own voice, because the user is usually in another app.
    private func say(_ text: String) {
        let words = AVSpeechUtterance(string: text)
        words.voice = AVSpeechSynthesisVoice(language: "ar-SA")
        systemVoice.usesApplicationAudioSession = true
        systemVoice.speak(words)
    }

    private func microphone(_ data: Data, _ loudness: Float) {
        if ContinuousClock.now - levelShown > .milliseconds(100) {
            levelShown = .now
            level = state == .listening ? min(1, loudness * 8) : 0
        }
        guard state == .listening else {
            if state == .idle { waitForSpeech(data, loudness) } else { speechStart.forget() }
            return
        }
        agent?.hear(data)
        switch speech.hear(loudness) {
        case .listening: break
        case .finished: endSentence()
        case .nothingSaid:
            agent?.stop()
            audio.play(.problem)
        }
    }

    /// While idle: begins a command as soon as somebody speaks. Until then the sound stays here.
    private func waitForSpeech(_ data: Data, _ loudness: Float) {
        // The phone's own voice, and its echo, is not the user.
        if audio.isPlaying || systemVoice.isSpeaking { deafUntil = .now + .milliseconds(500) }
        guard ContinuousClock.now >= deafUntil else { return speechStart.forget() }
        guard let begun = speechStart.hear(data, loudness: loudness), handsFree, !handsFreeWaits, let agent,
              // Not a video or music, and not with the iPhone locked.
              !AVAudioSession.sharedInstance().isOtherAudioPlaying,
              UIApplication.shared.isProtectedDataAvailable else { return }
        startedBySpeech = true
        agent.beginTalk()
        startedBySpeech = false
        agent.hear(begun)
    }

    private func endSentence() {
        audio.play(.heard)
        agent?.endTalk()
    }

    private func keepMicrophoneAlive() {
        monitor = AudioInputMonitor(engine: { [weak self] in self?.audio.engine }, pause: { [weak self] in
            // A sentence cut in half must not become a command.
            self?.agent?.stop()
            self?.audio.stop()
        }, resume: { [weak self] in
            guard let self, self.isRunning else { throw CancellationError() }
            try self.audio.start { [weak self] in self?.microphone($0, $1) }
        }, fail: { [weak self] message in
            self?.stop()
            self?.problem = message
        })
        watch = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.monitor?.check(buffers: self.audio.buffers)
            }
        }
    }

    /// Uses the stored pairing with the on-phone runner, or asks the user to approve a new one.
    private func connectRunner() async throws -> RunnerClient {
        if let stored = SecretStore.get(.runner),
           let credentials = try? JSONDecoder().decode(RunnerCredentials.self, from: Data(stored.utf8)) {
            let client = RunnerClient(credentials: credentials)
            do {
                _ = try await client.call("device_info")
                return client
            } catch RunnerError.unauthorized {
                // The runner no longer knows this key; pair again below.
                SecretStore.remove(.runner)
            }
        }
        note = "وافق على طلب iCTRL اللي يطلع لك فوق"
        let client = RunnerClient(credentials: nil)
        let credentials = try await client.pair(clientName: "Amer")
        SecretStore.set(String(decoding: try JSONEncoder().encode(credentials), as: UTF8.self), for: .runner)
        return client
    }

    /// Kept in memory only, until the app quits.
    private func add(_ line: String) {
        log.append(line)
        if log.count > 300 { log.removeFirst(log.count - 300) }
    }
}

extension LiveModel {
    var title: String {
        switch self {
        case .live1: "Live 1"
        case .live4: "Live 4"
        }
    }
}
