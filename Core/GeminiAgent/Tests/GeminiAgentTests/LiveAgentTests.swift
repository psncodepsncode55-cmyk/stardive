import StardiveProtocol
import XCTest
@testable import GeminiAgent

/// Stands in for the Live service: `reply` answers each picture or finished command.
private final class FakeSocket: LiveSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [[String: Any]] = []
    private let stream: AsyncThrowingStream<String, Error>
    private let input: AsyncThrowingStream<String, Error>.Continuation
    private var replies: [[String: Any]]
    /// Not empty: the service hangs up with this text instead of starting.
    let closeText: String

    init(_ replies: [[String: Any]], refuses: String = "") {
        self.replies = replies
        closeText = refuses
        (stream, input) = AsyncThrowingStream.makeStream(of: String.self)
    }

    var sent: [[String: Any]] { lock.withLock { log } }
    var kinds: [String] {
        sent.map { message in
            if let live = message["realtimeInput"] as? [String: Any] { return live.keys.first! }
            return message.keys.first!
        }
    }

    func send(_ text: String) {
        let message = try! JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
        let answer: [String: Any]? = lock.withLock {
            log.append(message)
            if message["setup"] != nil, !closeText.isEmpty { input.finish(); return nil }
            if message["setup"] != nil { return ["setupComplete": [String: Any]()] }
            let live = message["realtimeInput"] as? [String: Any]
            guard message["clientContent"] != nil || live?["activityEnd"] != nil, !replies.isEmpty else { return nil }
            return replies.removeFirst()
        }
        guard let answer else { return }
        input.yield(String(decoding: try! JSONSerialization.data(withJSONObject: answer), as: UTF8.self))
    }

    func receive() async throws -> String {
        for try await text in stream { return text }
        throw CancellationError()
    }

    func close() { input.finish() }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = -1
    func up() -> Int { lock.withLock { value += 1; return value } }
}

private actor FakePhone: PhoneControl {
    var screens: [String: [ScreenElement]]
    var at: String
    var moves: [String: String]
    var done: [String] = []

    init(at: String, screens: [String: [ScreenElement]], moves: [String: String] = [:]) {
        self.at = at
        self.screens = screens
        self.moves = moves
    }

    func observe(includeImage: Bool) async throws -> Observation {
        Observation(jpeg: Data([1, 2, 3]), width: 400, height: 800, elements: screens[at]!, appBundleID: at)
    }

    func perform(_ action: Action, decidedFrom observation: Observation) async throws {
        let what: String
        switch action {
        case .tap(let number): what = "tap \(observation.element(number)!.label)"
        case .tapPoint(let x, let y): what = "point \(Int(x)),\(Int(y))"
        case .open(let app): what = "open \(app)"
        case .type(let text): what = "type \(text)"
        default: what = "\(action)"
        }
        done.append(what)
        if let next = moves[what] { at = next }
    }
}

private func element(_ index: Int, _ kind: String, _ label: String, y: Double) -> ScreenElement {
    ScreenElement(index: index, kind: kind, label: label, x: 0, y: y, width: 400, height: 40)
}

private func call(_ name: String, _ arguments: [String: Any] = [:]) -> [String: Any] {
    ["toolCall": ["functionCalls": [["id": "1", "name": name, "args": arguments] as [String: Any]]]]
}

private func calls(_ list: [(String, [String: Any])]) -> [String: Any] {
    ["toolCall": ["functionCalls": list.enumerated().map { ["id": "\($0.offset)", "name": $0.element.0, "args": $0.element.1] as [String: Any] }]]
}

private func speech(_ text: String) -> [String: Any] {
    ["serverContent": ["outputTranscription": ["text": text], "turnComplete": true] as [String: Any]]
}

@MainActor
final class LiveAgentTests: XCTestCase {
    private var summary: String?
    private var problem: String?
    private var questions = 0

    private func make(_ phone: FakePhone, _ replies: [[String: Any]], silence: Duration = .seconds(5), jobs: JobBook? = nil) -> (LiveAgent, FakeSocket) {
        let socket = FakeSocket(replies)
        var timing = LiveAgent.Timing()
        timing.settle = .milliseconds(1)
        timing.secondLook = .milliseconds(1)
        timing.silence = silence
        let agent = LiveAgent(phone: phone, session: LiveSession(connect: { socket }), timing: timing, jobs: jobs ?? JobBook())
        agent.onFinish = { [weak self] in self?.summary = $0; self?.problem = $1 }
        agent.onQuestion = { [weak self] in self?.questions += 1 }
        return (agent, socket)
    }

    private func wait(_ condition: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<600 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), "timed out", line: line)
    }

    private let chat = [element(1, "TextField", "Message", y: 700), element(2, "Button", "إرسال", y: 750)]

    func testCommandRunsToDoneInOrder() async throws {
        let phone = FakePhone(at: "home", screens: ["home": [element(1, "Icon", "Settings", y: 0)],
                                                    "settings": [element(1, "Cell", "Wi-Fi, Home", y: 0), element(2, "Cell", "Bluetooth", y: 50)],
                                                    "wifi": [element(1, "Switch", "Wi-Fi (on)", y: 0)]],
                              moves: ["open Settings": "settings", "tap Wi-Fi, Home": "wifi"])
        let (agent, socket) = make(phone, [call("open_app", ["name": "Settings"]), call("tap", ["number": 1, "label": "Wi-Fi, Home"]),
                                           call("done", ["success": true, "summary": "تم"])])
        agent.beginTalk()
        agent.hear(Data([0, 0]))
        agent.endTalk()
        try await wait { self.summary != nil }
        XCTAssertEqual(summary, "تم")
        XCTAssertNil(problem)
        let done = await phone.done
        XCTAssertEqual(done, ["open Settings", "tap Wi-Fi, Home"])
        let kinds = socket.kinds
        XCTAssertEqual(Array(kinds.prefix(2)), ["setup", "activityStart"])
        XCTAssertLessThan(kinds.firstIndex(of: "video")!, kinds.firstIndex(of: "activityEnd")!)
        XCTAssertLessThan(kinds.firstIndex(of: "text")!, kinds.firstIndex(of: "activityEnd")!)
        XCTAssertEqual(kinds.suffix(5), ["toolResponse", "clientContent", "toolResponse", "clientContent", "toolResponse"])
    }

    func testSendWaitsForYesAndThenRunsOnce() async throws {
        let phone = FakePhone(at: "chat", screens: ["chat": chat])
        let send = call("tap", ["number": 2, "label": "إرسال"])
        let (agent, _) = make(phone, [send, speech("أرسلها؟"), send, send, speech("أرسل مرة ثانية؟")])
        agent.beginTalk(); agent.endTalk()
        try await wait { self.questions == 1 }
        var done = await phone.done
        XCTAssertEqual(done, [])
        XCTAssertEqual(agent.state, .asking)
        agent.beginTalk(); agent.endTalk()
        try await wait { self.questions == 2 }
        done = await phone.done
        XCTAssertEqual(done, ["tap إرسال"], "one yes is for one tap")
    }

    func testChangedTextNeedsANewYes() async throws {
        let phone = FakePhone(at: "chat", screens: ["chat": chat, "other": [element(1, "TextField", "Message (else)", y: 700), chat[1]]],
                              moves: ["type else": "other"])
        let send = call("tap", ["number": 2, "label": "إرسال"])
        let (agent, _) = make(phone, [send, speech("أرسلها؟"), call("type_text", ["text": "else"]), send, speech("أرسل هذي؟")])
        agent.beginTalk(); agent.endTalk()
        try await wait { self.questions == 1 }
        agent.beginTalk(); agent.endTalk()
        try await wait { self.questions == 2 }
        let done = await phone.done
        XCTAssertEqual(done, ["type else"])
    }

    func testWrongNumberNeverTapsAnotherThing() async throws {
        let phone = FakePhone(at: "a", screens: ["a": [element(1, "Button", "Edit", y: 0), element(2, "Button", "Share", y: 50)]])
        let (agent, _) = make(phone, [call("tap", ["number": 1, "label": "Share"]), call("tap", ["number": 1, "label": "Camera"]),
                                      call("done", ["success": false, "summary": "ما لقيته"])])
        agent.beginTalk(); agent.endTalk()
        try await wait { self.problem != nil }
        let done = await phone.done
        XCTAssertEqual(done, ["tap Share"])
        XCTAssertEqual(problem, "ما لقيته")
    }

    func testPasswordsAreNotTyped() async throws {
        let phone = FakePhone(at: "login", screens: ["login": [element(1, "SecureTextField", "Password", y: 0)]])
        let (agent, _) = make(phone, [call("type_text", ["text": "x"]), call("done", ["success": false, "summary": "اكتبها انت"])])
        agent.beginTalk(); agent.endTalk()
        try await wait { self.problem != nil }
        let done = await phone.done
        XCTAssertEqual(done, [])
    }

    func testStopEndsTheWork() async throws {
        let phone = FakePhone(at: "a", screens: ["a": [element(1, "Button", "Next", y: 0)]])
        let tap = call("tap", ["number": 1, "label": "Next"])
        let (agent, _) = make(phone, [tap, call("wait", ["seconds": 5]), tap])
        agent.beginTalk(); agent.endTalk()
        try await wait { agent.state == .acting }
        agent.stop()
        let before = await phone.done.count
        try await Task.sleep(for: .milliseconds(200))
        let after = await phone.done.count
        XCTAssertLessThanOrEqual(after, max(before, 1))
        XCTAssertEqual(agent.state, .idle)
        XCTAssertNil(summary)
    }

    func testSilentModelFails() async throws {
        let phone = FakePhone(at: "a", screens: ["a": []])
        let (agent, _) = make(phone, [], silence: .milliseconds(50))
        agent.beginTalk(); agent.endTalk()
        try await wait { self.problem != nil }
        XCTAssertEqual(agent.state, .idle)
    }

    private func model(_ socket: FakeSocket) -> String? { (socket.sent.first?["setup"] as? [String: Any])?["model"] as? String }

    func testLive4GoesOnWhenLive1IsUsedUp() async throws {
        let phone = FakePhone(at: "a", screens: ["a": []])
        let done = call("done", ["success": true, "summary": "تم"])
        let sockets = [FakeSocket([], refuses: "1011 You exceeded your current quota"), FakeSocket([done, done])]
        let next = Counter()
        let session = LiveSession(options: LiveOptions(voice: "Kore"), connect: { sockets[next.up()] })
        var models: [LiveModel] = []
        session.onModel = { model, _ in models.append(model) }
        let agent = LiveAgent(phone: phone, session: session)
        agent.onFinish = { [weak self] in self?.summary = $0; self?.problem = $1 }
        agent.beginTalk(); agent.hear(Data([0, 0])); agent.endTalk()
        try await wait { self.summary != nil }
        XCTAssertNil(problem)
        XCTAssertEqual(models, [.live1, .live4])
        XCTAssertEqual(model(sockets[0]), "models/gemini-live-1")
        XCTAssertEqual(model(sockets[1]), "models/gemini-4-live")
        XCTAssertTrue(sockets[1].kinds.contains("audio"), "the command itself is sent again")
        let setup = try XCTUnwrap(sockets[1].sent.first?["setup"] as? [String: Any])
        XCTAssertTrue("\(setup["generationConfig"] ?? "")".contains("Kore"))
    }

    func testAWrongKeyIsNotTriedOnAnotherModel() async throws {
        let sockets = [FakeSocket([], refuses: "1007 API key not valid"), FakeSocket([])]
        let next = Counter()
        let agent = LiveAgent(phone: FakePhone(at: "a", screens: ["a": []]), session: LiveSession(connect: { sockets[next.up()] }))
        agent.onFinish = { [weak self] in self?.summary = $0; self?.problem = $1 }
        agent.beginTalk()
        try await wait { self.problem != nil }
        XCTAssertTrue(sockets[1].sent.isEmpty)
    }

    func testTappingInVainStops() async throws {
        let phone = FakePhone(at: "a", screens: ["a": [element(1, "Icon", "Notes", y: 0)]])
        let tap = call("tap", ["number": 1, "label": "Notes"])
        let (agent, _) = make(phone, [tap, tap, tap, tap, tap])
        agent.beginTalk(); agent.endTalk()
        try await wait { self.problem != nil }
        let done = await phone.done
        XCTAssertEqual(done.count, 3)
    }

    /// What the tools answered, in order.
    private func results(_ socket: FakeSocket) -> [String] {
        socket.sent.compactMap { $0["toolResponse"] as? [String: Any] }.flatMap { $0["functionResponses"] as? [[String: Any]] ?? [] }
            .compactMap { ($0["response"] as? [String: Any])?["result"] as? String }
    }

    /// The same reply, with what the user was heard to say.
    private func said(_ words: String, _ reply: [String: Any]) -> [String: Any] {
        reply.merging(["serverContent": ["inputTranscription": ["text": words]]]) { $1 }
    }

    func testWorkBecomesAJobAfterAYes() async throws {
        let phone = FakePhone(at: "a", screens: ["a": [element(1, "Button", "Next", y: 0)]])
        let book = JobBook()
        let save = call("save_job", ["name": "الصبح", "steps": ["اضغط Next"]])
        let (agent, socket) = make(phone, [said("اضغط نكست", call("tap", ["number": 1, "label": "Next"])), call("done", ["success": true, "summary": "تم"]),
                                           call("save_job", ["name": "الصبح", "steps": ["غلط"]]), save, speech("أحفظها؟"),
                                           said("اي", call("confirm_save")), call("done", ["success": true, "summary": "انحفظت"])], jobs: book)
        agent.beginTalk(); agent.endTalk()
        try await wait { self.summary == "تم" }
        agent.beginTalk(); agent.endTalk()
        try await wait { self.questions == 1 }
        XCTAssertEqual(book.jobs, [], "nothing is saved before the yes")
        XCTAssertTrue(results(socket).contains { $0.contains("اضغط نكست") && $0.contains("tapped Next") })
        agent.beginTalk(); agent.endTalk()
        try await wait { self.summary == "انحفظت" }
        XCTAssertEqual(book.jobs, [Job(name: "الصبح", steps: ["اضغط Next"])])
    }

    func testANoSavesNothing() async throws {
        let phone = FakePhone(at: "a", screens: ["a": []])
        let book = JobBook()
        let (agent, _) = make(phone, [call("save_job", ["name": "x", "steps": ["y"]]), call("save_job", ["name": "x", "steps": ["y"]]), speech("أحفظها؟"), said("لا", call("confirm_save")),
                                      call("done", ["success": true, "summary": "ما حفظت"])], jobs: book)
        agent.beginTalk(); agent.endTalk()
        try await wait { self.questions == 1 }
        agent.beginTalk(); agent.endTalk()
        try await wait { self.summary != nil }
        XCTAssertEqual(book.jobs, [])
    }

    func testASavedJobStillAsksBeforeSending() async throws {
        let phone = FakePhone(at: "chat", screens: ["chat": chat])
        let book = JobBook()
        XCTAssertTrue(book.save(Job(name: "تقرير الصبح", steps: ["اضغط إرسال"])))
        let send = call("tap", ["number": 2, "label": "إرسال"])
        let (agent, socket) = make(phone, [call("open_job", ["name": "تقرير الصبح"]), call("ask_user"), speech("شنو أكتب؟"), said("اي", send), speech("أرسلها؟")], jobs: book)
        agent.beginTalk(); agent.endTalk()
        try await wait { self.questions == 1 }
        XCTAssertTrue(results(socket)[0].contains("1. اضغط إرسال"))
        agent.beginTalk(); agent.endTalk()
        try await wait { self.questions == 2 }
        let done = await phone.done
        XCTAssertEqual(done, [], "an answer to a question is not a yes to sending")
    }

    func testJobsStayOnDisk() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("jobs.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let book = JobBook(file: file)
        XCTAssertTrue(book.save(Job(name: "تقرير الصبح", steps: ["1"])))
        XCTAssertTrue(book.save(Job(name: "إغلاق", steps: ["1"])))
        XCTAssertTrue(book.save(Job(name: "اغلاق", steps: ["2"])), "another spelling is the same job")
        XCTAssertEqual(JobBook(file: file).jobs.map(\.steps), [["1"], ["2"]])
        XCTAssertEqual(book.find("الصبح")?.name, "تقرير الصبح")
        XCTAssertNil(book.find("شي ثاني"))
        book.remove("اغلاق")
        XCTAssertEqual(JobBook(file: file).jobs.count, 1)
        try Data("broken".utf8).write(to: file)
        XCTAssertEqual(JobBook(file: file).jobs, [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).count, 1, "the damaged file is kept")
    }

    func testTalkNotForThePhoneEndsQuietly() async throws {
        let phone = FakePhone(at: "a", screens: ["a": [element(1, "Button", "Next", y: 0)]])
        let (agent, socket) = make(phone, [call("ignore")])
        agent.beginTalk(); agent.endTalk()
        try await wait { agent.state == .idle }
        XCTAssertEqual(socket.kinds.last, "toolResponse")
        XCTAssertNil(summary)
        XCTAssertNil(problem)
        let done = await phone.done
        XCTAssertEqual(done, [])
    }

    func testKeysGoTogetherInOrder() async throws {
        let phone = FakePhone(at: "calc", screens: ["calc": [element(1, "Key", "1", y: 0), element(2, "Key", "2", y: 50)]])
        let (agent, _) = make(phone, [calls([("tap", ["number": 1, "label": "1"]), ("tap", ["number": 2, "label": "2"]), ("tap", ["number": 1, "label": "1"])]),
                                      speech("121")])
        agent.beginTalk(); agent.endTalk()
        try await wait { self.summary != nil }
        let done = await phone.done
        XCTAssertEqual(done, ["tap 1", "tap 2", "tap 1"])
        XCTAssertEqual(summary, "121")
    }
}

final class SpeechStartTests: XCTestCase {
    /// 100 ms of sound, marked so that it can be found again.
    private func sound(_ mark: UInt8) -> Data { Data(repeating: mark, count: 3_200) }

    func testKeepsTheFirstWord() {
        var start = SpeechStart()
        for _ in 0..<30 { XCTAssertNil(start.hear(sound(0), loudness: 0.004)) }
        XCTAssertNil(start.hear(sound(1), loudness: 0.03))
        XCTAssertNil(start.hear(sound(2), loudness: 0.03))
        let begun = start.hear(sound(3), loudness: 0.03)
        XCTAssertGreaterThanOrEqual(begun?.count ?? 0, 32_000)
        XCTAssertEqual(begun?.suffix(9_600), sound(1) + sound(2) + sound(3))
        XCTAssertLessThan(start.floor * 3, 0.03, "the speech itself must not count as noise")
    }

    func testKnocksAndSteadyNoiseDoNotStart() {
        var start = SpeechStart()
        for index in 0..<50 { XCTAssertNil(start.hear(sound(0), loudness: index % 10 == 0 ? 0.3 : 0.004)) }
        var fan = SpeechStart()
        for _ in 0..<100 { _ = fan.hear(sound(0), loudness: 0.02) }
        for _ in 0..<100 { XCTAssertNil(fan.hear(sound(0), loudness: 0.02)) }
    }
}

final class RiskCheckTests: XCTestCase {
    private func risky(_ kind: String, _ label: String) -> Bool {
        let screen = Observation(jpeg: nil, width: 400, height: 800, elements: [element(1, kind, label, y: 0)])
        return RiskCheck.isRisky(x: 10, y: 10, name: label, on: screen)
    }

    func testRiskyNames() {
        for label in ["Send", "إرسال", "ارسال", "حذف", "الدفع", "تأكيد", "Place Order", "Delete Chat", "نشر"] {
            XCTAssertTrue(risky("Button", label), label)
        }
        for label in ["Settings", "الإعدادات", "Posts", "حول", "Wi-Fi", "رجوع"] {
            XCTAssertFalse(risky("Button", label), label)
        }
        XCTAssertFalse(risky("Key", "Delete"))
        XCTAssertFalse(risky("TextField", "Send a message"))
    }

    func testRefusals() {
        for text in ["لا", "لا خلاص لا ترسل", "No.", "Don't send it", "كنسل"] { XCTAssertTrue(RiskCheck.refuses(text), text) }
        for text in ["اي", "إي طرشها", "yes send it", "الحين"] { XCTAssertFalse(RiskCheck.refuses(text), text) }
    }
}
