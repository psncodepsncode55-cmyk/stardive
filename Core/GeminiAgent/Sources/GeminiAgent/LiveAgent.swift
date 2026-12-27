import Foundation
import StardiveProtocol

/// Listens to one spoken command at a time, shows Gemini the screen and does what it asks,
/// until the command is finished.
@MainActor
public final class LiveAgent {
    public enum State: Equatable, Sendable {
        case idle, listening, thinking, acting
        /// Something risky waits for the user's yes.
        case asking
    }

    public struct Timing: Sendable {
        /// Pause before looking again after an action, and before a second look when nothing changed.
        public var settle: Duration = .milliseconds(150)
        public var secondLook: Duration = .milliseconds(350)
        /// How long the model may stay silent.
        public var silence: Duration = .seconds(20)
        public init() {}
    }

    /// What the phone's errors mean, so that this package needs no particular phone.
    public struct Errors: Sendable {
        /// The reason when the phone refused one action and the work can go on; nil otherwise.
        public var refusal: @Sendable (Error) -> String?
        /// What to tell the user.
        public var explain: @Sendable (Error) -> String

        public init(refusal: @escaping @Sendable (Error) -> String? = { _ in nil },
                    explain: @escaping @Sendable (Error) -> String = { "\($0)" }) {
            self.refusal = refusal
            self.explain = explain
        }
    }

    /// The state, and a short line to show.
    public var onState: ((State, String) -> Void)?
    /// 24 kHz 16-bit speech from the model.
    public var onAudio: ((Data) -> Void)?
    /// Speech playing now should stop.
    public var onSilence: (() -> Void)?
    /// The model asked for a yes; open the microphone once its speech has played.
    public var onQuestion: (() -> Void)?
    /// A command ended. `problem` is nil when it went well.
    public var onFinish: ((_ summary: String, _ problem: String?) -> Void)?
    public var onHeard: ((String) -> Void)?
    public var onLog: ((String) -> Void)?

    public private(set) var state = State.idle

    private struct Risk: Equatable {
        var name: String
        var app: String
        /// What the text fields said, so a yes to one text never sends another.
        var fields: [String]

        static let save = Risk(name: "save_job", app: "", fields: [])
        static let question = Risk(name: "ask_user", app: "", fields: [])
    }

    /// One finished command, kept in memory so it can be taught as a job.
    private struct Work {
        var heard: String
        var actions: [String]
        var answer: String
        var at: ContinuousClock.Instant

        var line: String {
            "User: \(heard.isEmpty ? "(unclear)" : heard)\nDone: \(actions.isEmpty ? "nothing" : actions.joined(separator: "; "))\nYou said: \(answer)"
        }
    }

    private let phone: any PhoneControl
    private let session: LiveSession
    private let timing: Timing
    private let errors: Errors
    private let jobs: JobBook
    private var recent: [Work] = []
    /// What worked in this command.
    private var actions: [String] = []
    private var draft: Job?
    /// The model has been given the record in this command, so its steps are not made up.
    private var hasRecord = false
    private var stepLimit = 40
    /// The last tap that changed nothing, and how many times in a row.
    private var vain = (what: "", count: 0)

    /// Goes up with every command and stop. Work from an earlier one sees that and ends.
    private var turn = 0
    private var active = false
    private var look: Task<Observation, Error>?
    private var ending: Task<Void, Never>?
    private var work: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var screen: Observation?
    private var heard = ""
    private var said = ""
    private var steps = 0
    private var working = 0
    private var asked: Risk?
    private var approved: Risk?
    private var began = ContinuousClock.now

    public init(phone: any PhoneControl, session: LiveSession, timing: Timing = Timing(), errors: Errors = Errors(), jobs: JobBook? = nil) {
        self.jobs = jobs ?? JobBook()
        self.phone = phone
        self.session = session
        self.timing = timing
        self.errors = errors
        session.onMessage = { [weak self] in self?.receive($0) }
        session.onClose = { [weak self] in self?.closed($0) }
    }

    // MARK: - Talking

    /// Starts a command. Whatever was running stops first.
    public func beginTalk() {
        let question = asked
        abandon()
        if session.needsReplacing { session.close() }
        // A new conversation has not seen what the yes was for, so that has to be asked again.
        // A question or a job to save is told to it below.
        if session.isOpen || question == .save || question == .question { asked = question }
        var extra = jobs.jobs.isEmpty ? "" : "\nSaved jobs: " + jobs.jobs.map(\.name).joined(separator: "; ")
        if !session.isOpen, !recentWork(4).isEmpty { extra += "\nEarlier commands, for reference only:\n" + recentWork(4) }
        if !session.isOpen, question == .save, let draft { extra += "\nWaiting for the yes to save: \(Self.text(draft))" }
        actions = []
        stepLimit = 40
        hasRecord = false
        vain = ("", 0)
        turn += 1
        active = true
        heard = ""
        said = ""
        steps = 0
        let current = turn
        show(.listening, "")
        session.send(["realtimeInput": ["activityStart": [String: Any]()]])
        let phone = phone
        look = Task { [weak self] in
            let screen = try await phone.observe(includeImage: true)
            guard let self, self.turn == current else { throw CancellationError() }
            self.screen = screen
            if let jpeg = screen.jpeg {
                self.session.send(["realtimeInput": ["video": Self.image(jpeg)]])
            }
            self.session.send(["realtimeInput": ["text": Self.list(screen) + extra]])
            return screen
        }
    }

    /// 16 kHz 16-bit mono microphone audio.
    public func hear(_ audio: Data) {
        guard state == .listening else { return }
        session.send(["realtimeInput": ["audio": ["data": audio.base64EncodedString(), "mimeType": "audio/pcm;rate=16000"]]])
    }

    /// The user finished speaking. The command is sent once the screen has been too.
    public func endTalk() {
        guard state == .listening, let look else { return }
        began = .now
        approved = asked
        asked = nil
        show(.thinking, "")
        let current = turn
        ending = Task { [weak self] in
            do {
                _ = try await look.value
                guard let self, self.turn == current else { return }
                self.session.send(["realtimeInput": ["activityEnd": [String: Any]()]])
                self.log("command sent")
                self.watch()
            } catch {
                guard let self, self.turn == current else { return }
                self.fail(self.errors.explain(error))
            }
        }
    }

    /// Stops everything: nothing more is pressed and the conversation is forgotten.
    public func stop() {
        let wasActive = active
        abandon()
        session.close()
        show(.idle, "")
        if wasActive { log("stopped") }
    }

    private func abandon() {
        if active, state != .listening { remember("(stopped)") }
        turn += 1
        active = false
        look?.cancel(); ending?.cancel(); work?.cancel(); watchdog?.cancel()
        look = nil; ending = nil; work = nil; watchdog = nil
        working = 0
        asked = nil
        approved = nil
        onSilence?()
    }

    // MARK: - From the model

    private func receive(_ message: [String: Any]) {
        if let content = message["serverContent"] as? [String: Any] {
            if let text = (content["inputTranscription"] as? [String: Any])?["text"] as? String, active {
                heard += text
                onHeard?(heard)
            }
            // While the user is speaking, anything the model still says belongs to the last command.
            guard active, state != .listening else { return }
            // Our next picture cut the last turn off; what it had begun to say is not an answer.
            if content["interrupted"] as? Bool == true { said = ""; return }
            if let text = (content["outputTranscription"] as? [String: Any])?["text"] as? String {
                said += text
                watch()
            }
            for part in (content["modelTurn"] as? [String: Any])?["parts"] as? [[String: Any]] ?? [] {
                if let encoded = (part["inlineData"] as? [String: Any])?["data"] as? String, let audio = Data(base64Encoded: encoded) {
                    onAudio?(audio)
                    watch()
                }
            }
            // A turn that ends without speech is the late end of the one before a tool call.
            if content["turnComplete"] as? Bool == true, working == 0, !said.isEmpty { spoke() }
        }
        if let calls = (message["toolCall"] as? [String: Any])?["functionCalls"] as? [[String: Any]], active, state != .listening {
            watchdog?.cancel()
            working += 1
            let previous = work, current = turn
            work = Task { [weak self] in
                await previous?.value
                await self?.run(calls, turn: current)
            }
        }
    }

    private func spoke() {
        watchdog?.cancel()
        if asked != nil {
            active = false
            remember(said)
            show(.asking, said)
            log("asks: \(said)")
            onQuestion?()
        } else {
            finish(said, problem: nil)
        }
    }

    private func closed(_ why: String) {
        log("connection closed: \(why)")
        let lower = why.lowercased()
        let reason = lower.contains("api key") ? "المفتاح غير صحيح. حطه من جديد في الإعدادات."
            : lower.contains("quota") || lower.contains("exhausted") ? "خلص الحد المجاني حالياً. جرب بعد دقيقة."
            : "انقطع الاتصال بـGemini."
        // Between commands the service hangs up on its own; the next command connects again.
        if active { fail(reason) } else if state == .asking { asked = nil; show(.idle, "") }
    }

    // MARK: - Doing

    private func run(_ calls: [[String: Any]], turn current: Int) async {
        guard turn == current else { return }
        show(.acting, "")
        var responses: [[String: Any]] = []
        var told: [String] = []
        var over: (summary: String, success: Bool)?
        var ignored = false
        var index = 0
        do {
            while index < calls.count {
                let name = calls[index]["name"] as? String ?? ""
                let arguments = calls[index]["args"] as? [String: Any] ?? [:]
                let results: [String]
                if asked != nil {
                    results = ["skipped: first ask the user"]
                } else if name == "done" {
                    over = (arguments["summary"] as? String ?? "", arguments["success"] as? Bool ?? true)
                    results = ["ok"]
                } else if name == "ignore" {
                    ignored = true
                    results = ["ok"]
                } else if let keys = keyRun(calls[index...]) {
                    // Calculator and keypad keys do not move the screen, so they go in one request.
                    try await phone.perform(taps: keys.map { .tap(element: $0.index) }, decidedFrom: screen!)
                    guard turn == current else { return }
                    approved = nil
                    results = keys.map { "tapped \($0.name)" }
                    actions += results
                    try await settle(turn: current)
                } else {
                    results = [try await perform(name, arguments, turn: current)]
                }
                guard turn == current else { return }
                for result in results {
                    let call = calls[index]
                    let callName = call["name"] as? String ?? ""
                    steps += 1
                    log("\(callName): \(result.prefix(100))")
                    told.append("\(callName): \(result)")
                    var response: [String: Any] = ["name": callName, "response": ["result": result], "scheduling": "SILENT"]
                    if let id = call["id"] { response["id"] = id }
                    responses.append(response)
                    index += 1
                }
            }
        } catch {
            guard turn == current else { return }
            fail(errors.explain(error))
            return
        }
        working -= 1
        session.send(["toolResponse": ["functionResponses": responses]])
        if ignored, over == nil {
            // Talk that was not for the phone ends without a sound.
            watchdog?.cancel()
            active = false
            asked = nil
            approved = nil
            show(.idle, "")
            return
        }
        if let over {
            finish(over.summary, problem: over.success ? nil : (over.summary.isEmpty ? "ما قدرت أسويها." : over.summary))
            return
        }
        guard vain.count < 3 else {
            finish("", problem: "ضغطت أكثر من مرة وما تغير شي، فوقفت.")
            return
        }
        guard steps <= stepLimit else {
            fail("خطوات وايد وما خلص. وقفته.")
            return
        }
        said = ""
        var parts: [[String: Any]] = []
        if let jpeg = screen?.jpeg { parts.append(["inlineData": Self.image(jpeg)]) }
        let next = asked == nil ? "Continue the same command, or call done if it is finished." : "Ask the user now, in one short sentence, and call no tool."
        parts.append(["text": "Results: \(told.joined(separator: "; "))\n\(screen.map(Self.list) ?? "")\n\(next)"])
        session.send(["clientContent": ["turns": [["role": "user", "parts": parts] as [String: Any]], "turnComplete": true] as [String: Any]])
        show(.thinking, "")
        watch()
    }

    /// The taps at the start of `calls` when there are several and all are listed keys.
    private func keyRun(_ calls: ArraySlice<[String: Any]>) -> [ScreenElement]? {
        guard let screen else { return nil }
        var keys: [ScreenElement] = []
        for call in calls {
            guard call["name"] as? String == "tap", let arguments = call["args"] as? [String: Any],
                  case .element(let element) = Targeting.find(arguments, on: screen), element.isKey else { break }
            keys.append(element)
        }
        return keys.count > 1 ? keys : nil
    }

    /// Does one thing and looks at the screen again. The answer is for the model.
    private func perform(_ name: String, _ arguments: [String: Any], turn current: Int) async throws -> String {
        guard let screen else { return "not done: no screen yet" }
        let action: Action
        var result = "ok"
        // A yes covers only the very next thing done.
        let yes = approved
        if name != "wait" { approved = nil }
        switch name {
        case "tap":
            let x: Double, y: Double, target: String
            switch Targeting.find(arguments, on: screen) {
            case .element(let element):
                (action, x, y, target) = (.tap(element: element.index), element.centerX, element.centerY, element.name)
            case .point(let px, let py, let label):
                (action, x, y, target) = (.tapPoint(x: px, y: py), px, py, label)
            case .none(let why):
                return why
            }
            if RiskCheck.isRisky(x: x, y: y, name: target, on: screen), let answer = needsYes(target, on: screen, given: yes) { return answer }
            result = "tapped \(target)"
        case "press_enter":
            if RiskCheck.returnMaySend(on: screen), let answer = needsYes("return key", on: screen, given: yes) { return answer }
            action = .enter
        case "type_text":
            if screen.elements.contains(where: { $0.kind == "SecureTextField" }) {
                return "not typed: this screen has a password field. The user types here themself. Call done and say so."
            }
            // A line break typed into some apps sends.
            let text = (arguments["text"] as? String ?? "").replacingOccurrences(of: "\r", with: "")
            action = .type(text: RiskCheck.returnMaySend(on: screen) ? text.replacingOccurrences(of: "\n", with: " ") : text)
        case "swipe":
            guard let direction = SwipeDirection(rawValue: arguments["direction"] as? String ?? "") else { return "not done: unknown direction" }
            action = .swipe(direction)
        case "open_app":
            action = .open(app: arguments["name"] as? String ?? "")
        case "home":
            action = .home
        case "wait":
            action = .wait(seconds: min(5, (arguments["seconds"] as? NSNumber)?.doubleValue ?? 1))
        case "ask_user":
            asked = .question
            return "Ask the user now and wait for the answer."
        case "open_job":
            guard let job = jobs.find(arguments["name"] as? String ?? "") else {
                return jobs.jobs.isEmpty ? "no job is saved yet" : "no such job. Saved jobs: \(jobs.jobs.map(\.name).joined(separator: "; "))"
            }
            stepLimit = 100
            return Self.text(job)
        case "save_job":
            return prepare(arguments)
        case "confirm_save":
            guard let job = draft else { return "NOT SAVED: call save_job first" }
            guard yes == .save else {
                asked = .save
                return "NOT SAVED: this needs the user's yes. Say the name and the steps briefly, ask, and wait."
            }
            guard !RiskCheck.refuses(heard) else { return "NOT SAVED: the user did not agree. If they want a change, call save_job again; otherwise call done." }
            guard jobs.save(job) else { return "NOT SAVED: the phone could not store it. Call done and say so." }
            draft = nil
            return "saved \(job.name)"
        default:
            return "not done: unknown tool"
        }
        do {
            try await phone.perform(action, decidedFrom: screen)
        } catch {
            guard let reason = errors.refusal(error) else { throw error }
            result = "failed: \(reason.prefix(200))"
        }
        if !result.hasPrefix("failed"), let line = Self.describe(action, result) { actions.append(line) }
        guard turn == current else { throw CancellationError() }
        try await settle(turn: current)
        if action.isTap {
            let same = self.screen.map { $0.elements == screen.elements && $0.appBundleID == screen.appBundleID && $0.jpeg == screen.jpeg } ?? false
            vain = !same ? ("", 0) : (result, vain.what == result ? vain.count + 1 : 1)
            if same { result += " (nothing changed on the screen)" }
        }
        return result
    }

    private func prepare(_ arguments: [String: Any]) -> String {
        func clean(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let name = clean(arguments["name"] as? String ?? "")
        let steps = (arguments["steps"] as? [String] ?? []).map(clean).filter { !$0.isEmpty }
        guard !name.isEmpty, name.count <= 60 else { return "NOT SAVED: give a short name" }
        guard hasRecord else {
            hasRecord = true
            let work = recentWork(12)
            return "NOT PREPARED YET. The record of the last commands:\n\(work.isEmpty ? "(nothing)" : work)\n"
                + (jobs.find(name).map { "The job as saved now:\n\(Self.text($0))\n" } ?? "")
                + "Call save_job again with the complete steps, checked against this."
        }
        guard !steps.isEmpty, steps.count <= 40, steps.allSatisfy({ $0.count <= 300 }) else { return "NOT SAVED: give 1 to 40 short steps" }
        let isNew = !jobs.jobs.contains { $0.name == name }
        guard !isNew || jobs.jobs.count < 50 else { return "NOT SAVED: 50 jobs are saved already. The user can delete some in the app." }
        draft = Job(name: name, steps: steps)
        asked = .save
        return "NOT SAVED YET: this needs the user's yes. Say the name and the steps briefly, ask whether to save \(isNew ? "it" : "it in place of the old one"), and wait."
    }

    private func remember(_ answer: String) {
        guard !actions.isEmpty || !heard.isEmpty else { return }
        recent.append(Work(heard: heard, actions: actions, answer: answer, at: .now))
        if recent.count > 20 { recent.removeFirst(recent.count - 20) }
        actions = []
    }

    /// The last commands of the past two hours, oldest first.
    private func recentWork(_ count: Int) -> String {
        recent.filter { ContinuousClock.now - $0.at < .seconds(7_200) }.suffix(count).map(\.line).joined(separator: "\n\n")
    }

    /// What an action did, in words. nil for waiting, which is not worth teaching.
    private static func describe(_ action: Action, _ result: String) -> String? {
        switch action {
        case .tap, .tapPoint: result
        case .type(let text): "typed \"\(text)\""
        case .open(let app): "opened the app \(app)"
        case .enter: "pressed Return"
        case .swipe(let direction): "swiped \(direction.rawValue)"
        case .home: "went to the Home Screen"
        default: nil
        }
    }

    private static func text(_ job: Job) -> String {
        "Job \"\(job.name)\":\n" + job.steps.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
    }

    /// nil when the user has just said yes to exactly this; otherwise the answer for the model.
    private func needsYes(_ name: String, on screen: Observation, given: Risk?) -> String? {
        let risk = Risk(name: name, app: screen.appBundleID, fields: screen.elements.filter(\.isTextInput).map(\.label))
        if given == risk {
            guard RiskCheck.refuses(heard) else { return nil }
            return "NOT DONE: the user said no. Leave it and call done."
        }
        asked = risk
        return "NOT DONE: this needs the user's yes. Ask the user in one short sentence that says exactly what will happen, call no tool, and wait."
    }

    /// Looks at the screen after an action, and once more when nothing has changed yet.
    private func settle(turn current: Int) async throws {
        try await Task.sleep(for: timing.settle)
        let before = screen
        var now = try await phone.observe(includeImage: true)
        if now.elements == before?.elements, now.appBundleID == before?.appBundleID {
            try await Task.sleep(for: timing.secondLook)
            now = try await phone.observe(includeImage: true)
        }
        guard turn == current else { throw CancellationError() }
        screen = now
    }

    // MARK: - Ending

    private func finish(_ summary: String, problem: String?) {
        watchdog?.cancel()
        if active { remember(problem ?? summary) }
        active = false
        asked = nil
        approved = nil
        show(.idle, problem ?? summary)
        log(problem.map { "ended: \($0)" } ?? "finished: \(summary)")
        onFinish?(summary, problem)
    }

    private func fail(_ reason: String) {
        abandon()
        session.close()
        finish("", problem: reason)
    }

    private func watch() {
        watchdog?.cancel()
        let current = turn, silence = timing.silence
        watchdog = Task { [weak self] in
            try? await Task.sleep(for: silence)
            guard !Task.isCancelled, let self, self.turn == current, self.active, self.working == 0 else { return }
            self.fail("Gemini ما رد.")
        }
    }

    private func show(_ state: State, _ detail: String) {
        self.state = state
        onState?(state, detail)
    }

    private func log(_ line: String) {
        let elapsed = (ContinuousClock.now - began).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        onLog?(String(format: "%6.2f  ", seconds) + line)
    }

    // MARK: - Words and pictures

    private static func image(_ jpeg: Data) -> [String: Any] {
        ["mimeType": "image/jpeg", "data": jpeg.base64EncodedString()]
    }

    static func list(_ screen: Observation) -> String {
        let lines = screen.elements.prefix(150).map { "\($0.index) \($0.kind) \"\($0.name.prefix(100))\"" }
        return "App: \(screen.appBundleID)\(screen.keyboardVisible ? ", keyboard open" : "")\nScreen elements:\n" + lines.joined(separator: "\n")
    }
}

private extension Action {
    var isTap: Bool {
        switch self {
        case .tap, .tapPoint: true
        default: false
        }
    }
}

/// Finds what the model means by a tap. A tap never lands on something with another name than
/// the one the model gave.
enum Targeting {
    enum Target {
        case element(ScreenElement)
        case point(x: Double, y: Double, label: String)
        case none(String)
    }

    static func find(_ arguments: [String: Any], on screen: Observation) -> Target {
        let label = arguments["label"] as? String ?? ""
        let number = (arguments["number"] as? NSNumber)?.intValue ?? 0
        if let element = screen.element(number), matches(element, label) { return .element(element) }

        let wanted = simple(label)
        guard !wanted.isEmpty else { return .none("not tapped: give the element's label") }
        let same = screen.elements.filter { simple($0.label) == wanted || simple($0.identifier) == wanted }
        let near = same.isEmpty ? screen.elements.filter { matches($0, label) } : same
        if near.count == 1 { return .element(near[0]) }
        if near.count > 1 {
            return .none("not tapped: several elements fit \"\(label)\": \(near.prefix(8).map { String($0.index) }.joined(separator: ", ")). Give the right number.")
        }
        if number == 0, let x = (arguments["x"] as? NSNumber)?.doubleValue, let y = (arguments["y"] as? NSNumber)?.doubleValue,
           (0...1000).contains(x), (0...1000).contains(y) {
            return .point(x: x / 1000 * screen.width, y: y / 1000 * screen.height, label: label)
        }
        return .none("not tapped: \"\(label)\" is not on the screen now. Use the new list.")
    }

    private static func matches(_ element: ScreenElement, _ label: String) -> Bool {
        let wanted = simple(label)
        guard !wanted.isEmpty else { return false }
        return [simple(element.label), simple(element.identifier)].contains { name in
            guard !name.isEmpty else { return false }
            if name == wanted { return true }
            return min(name.count, wanted.count) >= 3 && (name.contains(wanted) || wanted.contains(name))
        }
    }

    private static func simple(_ text: String) -> String {
        RiskCheck.plain(text).lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
