import Foundation
import Testing
@testable import Nurby

/// Intelligram background requests (intelligram/docs/APP_INTEGRATION.md): the headers, the job id kept on disk,
/// ack, reattaching through `/stream`, picking a step up later, cancel and device registration.
/// Everything talks to `StubServer` (a URLProtocol) on made-up `.test` hosts: never the real servers.
@MainActor
struct AIProxyBackgroundTests {
    // MARK: Fixtures

    /// One made-up server per test, so tests can run side by side.
    struct Fixture {
        let host = "\(UUID().uuidString.lowercased()).test"
        let dir = FileManager.default.temporaryDirectory.appending(path: "nurby-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        var base: URL { URL(string: "https://\(host)/api/v1")! }
        var account: AIProxy.Account { AIProxy.Account(key: "sk-aip-test", email: "a@example.com", baseURL: base) }
        var chats: URL { dir.appending(path: "Chats", directoryHint: .isDirectory) }
        var pending: AIProxy.PendingStore { AIProxy.PendingStore(dir: dir.appending(path: "Pending", directoryHint: .isDirectory)) }
        let session: URLSession = {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [StubServer.self]
            return URLSession(configuration: config)
        }()

        init() { try? FileManager.default.createDirectory(at: chats, withIntermediateDirectories: true) }

        func serve(_ handler: @escaping @Sendable (URLRequest) -> [StubServer.Step]) { StubServer.serve(host, handler) }
        var requests: [StubServer.Seen] { StubServer.requests(host) }
        func count(_ method: String, _ suffix: String) -> Int { requests.filter { $0.method == method && $0.path.hasSuffix(suffix) }.count }

        @MainActor func agent() -> AgentSession {
            let agent = AgentSession(session: session, pending: pending, chats: chats, proxy: account, model: "aiproxy/echo")
            agent.waitActive = {}
            agent.retryDelay = .milliseconds(1)
            return agent
        }

        func call(_ ref: String = "chat-1", title: String = "Bracket") -> AIProxy.Call {
            AIProxy.Call(title: title, ref: ref, waitActive: {}, retryDelay: .milliseconds(1))
        }

        /// A saved chat waiting for a reply, and the pending step that says which job has it.
        func waitingChat(job: String = "job_1") -> UUID {
            let id = UUID()
            let obj: [String: Any] = ["id": id.uuidString, "title": "Make a bracket", "design": "New design", "updated": Date().timeIntervalSince1970,
                                      "entries": [["k": "user", "t": "Make a bracket"]], "history": [["role": "user", "content": "Make a bracket"]],
                                      "usage": Usage().json]
            try! JSONSerialization.data(withJSONObject: obj).write(to: chats.appending(path: "\(id.uuidString).json"))
            pending.save(.init(job: job, chat: id, server: .current, design: "New design", model: "aiproxy/echo", count: 1))
            return id
        }

        func history(_ chat: UUID) -> [[String: Any]] {
            let data = (try? Data(contentsOf: chats.appending(path: "\(chat.uuidString).json"))) ?? Data()
            return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["history"] as? [[String: Any]] ?? []
        }
    }

    func until(_ seconds: Double = 10, _ done: @MainActor () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() > end { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    // MARK: Sending

    @Test func backgroundHeadersOnlyOnTheProxyPath() async throws {
        let f = Fixture()
        f.serve { _ in [.head(200, ["Content-Type": "text/event-stream"]), .body(Wire.sse([Wire.text("hi"), Wire.usage]))] }
        // Your own OpenRouter key: an ordinary request.
        _ = try await OpenRouter.complete(base: f.base, key: "sk-or", model: "m", price: nil, messages: [], tools: [], session: f.session)
        // Intelligram: a background request, titled and tied to the chat.
        _ = try await OpenRouter.complete(base: f.base, service: "Intelligram", key: "sk-aip", model: "m", price: nil, messages: [], tools: [],
                                          background: f.call("chat-1", title: "Bracket é/1"), session: f.session)
        let posts = f.requests.filter { $0.path.hasSuffix("chat/completions") }
        #expect(posts.count == 2)
        #expect(posts[0].headers.keys.allSatisfy { !$0.lowercased().hasPrefix("x-aiproxy") })
        #expect(posts[1].header("X-AIProxy-Background") == "1")
        #expect(posts[1].header("X-AIProxy-Title") == "Bracket%20%C3%A9%2F1")
        #expect(posts[1].header("X-AIProxy-Ref") == "chat-1")
    }

    @Test func jobIsOnDiskBeforeTheBodyAndAckedAtTheEnd() async throws {
        let f = Fixture()
        let pending = f.pending
        let seen = Flag()
        f.serve { req in
            guard req.httpMethod == "POST", req.url?.path.hasSuffix("chat/completions") == true else { return Wire.json(["ok": true]) }
            return [.head(200, Wire.jobHeaders),
                    // Only headers have gone out: the step must already be on disk.
                    .wait { for _ in 0..<300 where pending.step(job: "job_1") == nil { Thread.sleep(forTimeInterval: 0.01) }; seen.set(pending.step(job: "job_1") != nil) },
                    .body(Wire.sse([Wire.text("Done."), Wire.usage]))]
        }
        let agent = f.agent()
        let design = DesignModel()
        #expect(agent.send("Make a bracket", design: design))
        let chat = agent.chatID
        #expect(await until { !agent.busy })
        #expect(seen.value)
        #expect(agent.entries.map(\.text) == ["Make a bracket", "Done."])
        // The whole reply was read here: acknowledged (so no notification), and nothing is left pending.
        #expect(await until { f.count("POST", "jobs/job_1/ack") == 1 })
        #expect(f.pending.all().isEmpty)
        #expect(f.count("POST", "chat/completions") == 1)
        let post = try #require(f.requests.first { $0.path.hasSuffix("chat/completions") })
        #expect(post.header("X-AIProxy-Background") == "1" && post.header("X-AIProxy-Ref") == chat.uuidString)
        #expect(f.history(chat).compactMap { $0["role"] as? String } == ["user", "assistant"])
    }

    @Test func pendingStepRecordsTheChatAsItWasSent() async throws {
        let f = Fixture()
        let pending = f.pending
        let gate = Flag()
        f.serve { req in
            guard req.url?.path.hasSuffix("chat/completions") == true else { return Wire.json(["ok": true]) }
            return [.head(200, Wire.jobHeaders), .wait { for _ in 0..<500 where !gate.value { Thread.sleep(forTimeInterval: 0.01) } },
                    .body(Wire.sse([Wire.text("ok"), Wire.usage]))]
        }
        let agent = f.agent()
        #expect(agent.send("Make a bracket", design: DesignModel()))
        #expect(await until { pending.step(job: "job_1") != nil })
        let step = try #require(pending.step(job: "job_1"))
        #expect(step.chat == agent.chatID && step.count == 1 && step.model == "aiproxy/echo" && step.server == .current)
        // The history up to the call is already in the chat's file.
        #expect(f.history(step.chat).compactMap { $0["role"] as? String } == ["user"])
        gate.set(true)
        #expect(await until { !agent.busy })
    }

    // MARK: Reattaching

    @Test func lostConnectionReattachesThroughTheStreamWithoutPostingAgain() async throws {
        let f = Fixture()
        let call = Wire.chunk(["choices": [["delta": ["tool_calls": [["index": 0, "id": "c1", "function": ["name": "execute", "arguments": "{\"a\":"]]]]]]])
        let rest = Wire.chunk(["choices": [["delta": ["tool_calls": [["index": 0, "function": ["arguments": "1}"]]]]]]])
        let think = Wire.chunk(["choices": [["delta": ["reasoning": "hm"]]]])
        f.serve { req in
            if req.httpMethod == "POST" {
                // Half the reply, then the connection drops.
                return [.head(200, Wire.jobHeaders), .body(Wire.sse([think, Wire.text("Hello "), call], done: false)), .fail(.networkConnectionLost)]
            }
            return [.head(200, Wire.jobHeaders), .body(Wire.sse([think, Wire.text("Hello "), Wire.text("world"), call, rest, Wire.usage]))]
        }
        var jobs: [String] = [], restarts = 0, thinking = ""
        var bg = f.call()
        bg.onJob = { jobs.append($0) }
        bg.onRestart = { restarts += 1; thinking = "" }
        let message = try await OpenRouter.complete(base: f.base, service: "Intelligram", key: "k", model: "m", price: nil, messages: [], tools: [],
                                                    background: bg, session: f.session, onThinking: { thinking += $0 })
        #expect(jobs == ["job_1"] && restarts == 1)
        #expect(f.count("POST", "chat/completions") == 1)
        #expect(f.count("GET", "jobs/job_1/stream") == 1)
        // Nothing twice: the text, the thinking and the tool call's arguments are the stored reply's.
        #expect(message["content"] as? String == "Hello world")
        #expect(thinking == "hm")
        let calls = try #require(message["tool_calls"] as? [[String: Any]])
        #expect(calls.count == 1 && (calls[0]["function"] as? [String: Any])?["arguments"] as? String == "{\"a\":1}")
        #expect((message["_usage"] as? Usage)?.cost == 0.001)
    }

    @Test func reattachKeepsTryingThenGivesUpWithoutPosting() async throws {
        let f = Fixture()
        let tries = Counter()
        f.serve { req in
            if req.httpMethod == "POST" { return [.head(200, Wire.jobHeaders), .fail(.networkConnectionLost)] }
            return tries.next() < 3 ? [.fail(.notConnectedToInternet)] : [.head(200, Wire.jobHeaders), .body(Wire.sse([Wire.text("late"), Wire.usage]))]
        }
        let message = try await OpenRouter.complete(base: f.base, service: "Intelligram", key: "k", model: "m", price: nil, messages: [], tools: [],
                                                    background: f.call(), session: f.session)
        #expect(message["content"] as? String == "late")
        #expect(f.count("POST", "chat/completions") == 1 && f.count("GET", "stream") == 3)

        // Never reachable: the error says the reply is kept, and still only one POST went out.
        let g = Fixture()
        g.serve { req in req.httpMethod == "POST" ? [.head(200, Wire.jobHeaders), .fail(.networkConnectionLost)] : [.fail(.notConnectedToInternet)] }
        var bg = g.call()
        bg.attempts = 3
        await #expect(throws: AIProxy.Detached.self) {
            _ = try await OpenRouter.complete(base: g.base, service: "Intelligram", key: "k", model: "m", price: nil, messages: [], tools: [], background: bg, session: g.session)
        }
        #expect(g.count("POST", "chat/completions") == 1 && g.count("GET", "stream") == 3)
    }

    @Test func withoutAJobALostConnectionIsStillAnError() async {
        let f = Fixture()
        f.serve { _ in [.head(200, ["Content-Type": "text/event-stream"]), .fail(.networkConnectionLost)] }
        await #expect(throws: URLError.self) {
            _ = try await OpenRouter.complete(base: f.base, key: "k", model: "m", price: nil, messages: [], tools: [], session: f.session)
        }
        #expect(f.requests.count == 1)
    }

    @Test func agentCarriesOnAfterALostConnection() async throws {
        let f = Fixture()
        f.serve { req in
            if req.httpMethod == "POST", req.url?.path.hasSuffix("chat/completions") == true {
                return [.head(200, Wire.jobHeaders), .body(Wire.sse([Wire.text("Hel")], done: false)), .fail(.networkConnectionLost)]
            }
            if req.url?.path.hasSuffix("stream") == true { return [.head(200, Wire.jobHeaders), .body(Wire.sse([Wire.text("Hello"), Wire.usage]))] }
            return Wire.json(["ok": true])
        }
        let agent = f.agent()
        #expect(agent.send("Hi", design: DesignModel()))
        #expect(await until { !agent.busy })
        #expect(agent.entries.map(\.text) == ["Hi", "Hello"])
        #expect(f.count("POST", "chat/completions") == 1)
        #expect(await until { f.count("POST", "jobs/job_1/ack") == 1 })
        #expect(f.pending.all().isEmpty)
    }

    // MARK: Questions

    @Test func aQuestionEndsTheTurnAndTheNextMessageAnswersIt() async throws {
        let f = Fixture()
        let posts = Counter()
        let ask = Wire.chunk(["choices": [["delta": ["tool_calls": [["index": 0, "id": "q1", "function": [
            "name": "ask_user", "arguments": #"{"question":"Metric or imperial?","options":["Metric","Imperial"]}"#]]]]]]])
        f.serve { req in
            guard req.httpMethod == "POST", req.url?.path.hasSuffix("chat/completions") == true else { return Wire.json(["ok": true]) }
            return [.head(200, Wire.jobHeaders), .body(Wire.sse(posts.next() == 1 ? [ask, Wire.usage] : [Wire.text("Metric it is."), Wire.usage]))]
        }
        let agent = f.agent()
        let design = DesignModel()
        #expect(agent.send("Make a bolt", design: design))
        #expect(await until { !agent.busy })
        // The question is shown with its answers, and the turn waits: no second call.
        #expect(agent.entries.map(\.text) == ["Make a bolt", "Metric or imperial?"])
        #expect(agent.entries.last?.options == ["Metric", "Imperial"])
        #expect(agent.awaitingAnswer)
        #expect(f.count("POST", "chat/completions") == 1)
        // The next message goes back as the call's result, not as a new request.
        #expect(agent.send("Metric", design: design))
        #expect(await until { !agent.busy })
        #expect(!agent.awaitingAnswer)
        #expect(agent.entries.map(\.text) == ["Make a bolt", "Metric or imperial?", "Metric", "Metric it is."])
        let history = f.history(agent.chatID)
        #expect(history.map { $0["role"] as? String } == ["user", "assistant", "tool", "assistant"])
        #expect(history[2]["tool_call_id"] as? String == "q1")
        #expect(history[2]["content"] as? String == "Metric")
        // A chat opened again shows the question (answered, so without its buttons' turn).
        let again = f.agent()
        again.open(try #require(again.chat(agent.chatID)))
        #expect(again.entries.map(\.text) == agent.entries.map(\.text))
        #expect(again.entries[1].options == ["Metric", "Imperial"])
    }

    // MARK: Picking a step up later

    @Test func resumesFromAPendingStep() async throws {
        let f = Fixture()
        let chat = f.waitingChat()
        f.serve { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("jobs/job_1") { return Wire.json(["data": ["id": "job_1", "status": "done", "ref": chat.uuidString]]) }
            if path.hasSuffix("stream") { return [.head(200, Wire.jobHeaders), .body(Wire.sse([Wire.text("Here is the bracket."), Wire.usage]))] }
            return Wire.json(["ok": true])
        }
        let agent = f.agent()
        let design = DesignModel()
        // Launch and "became active" can both ask at once: only one of them picks it up.
        async let first = agent.resumePending(design: design)
        async let second = agent.resumePending(design: design)
        let opened = await [first, second]
        #expect(opened.filter { $0 }.count == 1)
        #expect(await until { !agent.busy })
        #expect(agent.chatID == chat)
        #expect(agent.entries.map(\.text) == ["Make a bracket", "Here is the bracket."])
        #expect(f.history(chat).compactMap { $0["role"] as? String } == ["user", "assistant"])
        #expect(await until { f.count("POST", "jobs/job_1/ack") == 1 })
        #expect(f.pending.all().isEmpty)
        #expect(f.count("GET", "stream") == 1 && f.count("POST", "chat/completions") == 0)
        // Nothing is left to pick up: asking again adds nothing.
        #expect(await agent.resumePending(design: design) == false)
        #expect(agent.entries.count == 2)
    }

    @Test func failedCancelledAndExpiredSteps() async throws {
        // Failed: the error is shown as a failed step's would be.
        let f = Fixture()
        let chat = f.waitingChat()
        f.serve { req in
            (req.url?.path ?? "").hasSuffix("jobs/job_1")
                ? Wire.json(["data": ["id": "job_1", "status": "failed", "error": "Daily limit reached", "http_status": 429]]) : Wire.json(["ok": true])
        }
        let agent = f.agent()
        #expect(await agent.resumePending(design: DesignModel()))
        #expect(agent.chatID == chat && agent.entries.last?.text == "Daily limit reached" && agent.entries.last?.action == .manageAccount)
        #expect(f.pending.all().isEmpty && f.count("GET", "stream") == 0)

        // Cancelled, or gone from the server (404): dropped without a word.
        for answer in [Wire.json(["data": ["id": "job_1", "status": "cancelled"]]), [.head(404, [:]), .body(#"{"error":{"message":"No such background request.","code":"job_not_found"}}"#)]] {
            let g = Fixture()
            _ = g.waitingChat()
            g.serve { _ in answer }
            let quiet = g.agent()
            #expect(await quiet.resumePending(design: DesignModel()) == false)
            #expect(quiet.entries.isEmpty && g.pending.all().isEmpty)
        }
    }

    @Test func offlineLeavesTheStepForNextTime() async {
        let f = Fixture()
        _ = f.waitingChat()
        f.serve { _ in [.fail(.notConnectedToInternet)] }
        let agent = f.agent()
        #expect(await agent.resumePending(design: DesignModel()) == false)
        #expect(f.pending.all().count == 1 && agent.entries.isEmpty)
    }

    @Test func backgroundDeliverySavesTheReplyOnce() async throws {
        let f = Fixture()
        let chat = f.waitingChat()
        let account = f.account
        f.serve { req in
            (req.url?.path ?? "").hasSuffix("stream") ? [.head(200, Wire.jobHeaders), .body(Wire.sse([Wire.text("All done."), Wire.usage]))] : Wire.json(["ok": true])
        }
        #expect(await AgentSession.storeReply(job: "job_1", pending: f.pending, chats: f.chats, session: f.session, account: { _ in account }))
        #expect(f.history(chat).last?["content"] as? String == "All done.")
        #expect(f.count("POST", "jobs/job_1/ack") == 1)
        // The turn ended with text, so nothing is pending; a second delivery changes nothing.
        #expect(f.pending.all().isEmpty)
        #expect(await AgentSession.storeReply(job: "job_1", pending: f.pending, chats: f.chats, session: f.session, account: { _ in account }) == false)
        #expect(f.history(chat).count == 2)
    }

    // MARK: Cancel and devices

    @Test func stoppingCancelsTheJob() async throws {
        let f = Fixture()
        let pending = f.pending
        let gate = Flag()
        f.serve { req in
            guard req.httpMethod == "POST" else { return Wire.json(["ok": true]) }
            return [.head(200, Wire.jobHeaders), .body(Wire.sse([Wire.text("Thinking about")], done: false)),
                    .wait { for _ in 0..<500 where !gate.value { Thread.sleep(forTimeInterval: 0.01) } }]
        }
        let agent = f.agent()
        #expect(agent.send("Make a bracket", design: DesignModel()))
        #expect(await until { pending.step(job: "job_1") != nil })
        agent.stop()
        #expect(await until { f.count("DELETE", "jobs/job_1") == 1 })
        gate.set(true)
        #expect(!agent.busy && f.pending.all().isEmpty)
        #expect(f.count("POST", "chat/completions") == 1 && f.count("POST", "ack") == 0)
    }

    @Test func deviceRegistration() async throws {
        let f = Fixture()
        f.serve { _ in Wire.json(["ok": true]) }
        let jobs = AIProxy.Jobs(account: f.account, session: f.session)
        let token = AIProxy.hex(Data([0x00, 0xab, 0x10, 0xff]))
        #expect(token == "00ab10ff")
        try await jobs.registerDevice(token: token)
        await jobs.unregisterDevice(token: token)
        let post = try #require(f.requests.first)
        #expect(post.method == "POST" && post.path == "/api/v1/devices" && post.header("Authorization") == "Bearer sk-aip-test")
        let body = try #require(try JSONSerialization.jsonObject(with: post.body) as? [String: String])
        // Tests are a debug build: Apple's sandbox.
        #expect(body == ["token": "00ab10ff", "bundle_id": "com.sammy.nurby", "environment": "sandbox", "platform": "ios"])
        let delete = try #require(f.requests.last)
        #expect(delete.method == "DELETE" && delete.path == "/api/v1/devices/00ab10ff")
    }

    @Test func notificationPayload() {
        let target = AIProxyPush.Target(["aps": ["content-available": 1], "aiproxy": ["job": "job_9", "ref": "chat-9", "status": "done"]])
        #expect(target == AIProxyPush.Target(["aiproxy": ["ref": "chat-9", "job": "job_9"]]) && target?.ref == "chat-9" && target?.job == "job_9")
        #expect(AIProxyPush.Target(["aps": ["alert": "hi"]]) == nil)
    }
}

/// What the stub server sends: SSE chunks as text.
enum Wire {
    static func chunk(_ obj: [String: Any]) -> String { String(data: try! JSONSerialization.data(withJSONObject: obj), encoding: .utf8)! }
    static func sse(_ chunks: [String], done: Bool = true) -> String { chunks.map { "data: \($0)\n\n" }.joined() + (done ? "data: [DONE]\n\n" : "") }
    static func text(_ t: String) -> String { chunk(["choices": [["delta": ["content": t]]]]) }
    static let usage = chunk(["choices": [[String: Any]](), "usage": ["prompt_tokens": 10, "completion_tokens": 2, "cost": 0.001]])
    static let jobHeaders = ["Content-Type": "text/event-stream", "X-AIProxy-Job": "job_1"]
    static func json(_ obj: [String: Any]) -> [StubServer.Step] { [.head(200, ["Content-Type": "application/json"]), .body(chunk(obj))] }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var value: Bool { lock.withLock { on } }
    func set(_ v: Bool) { lock.withLock { on = v } }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    /// 1, 2, 3…
    func next() -> Int { lock.withLock { n += 1; return n } }
}

/// A stand-in server: each host has a handler that says what a request gets, step by step, so a reply can
/// stop after its headers, wait, or lose its connection midway.
final class StubServer: URLProtocol, @unchecked Sendable {
    enum Step: @unchecked Sendable {
        case head(Int, [String: String])
        case body(String)
        case fail(URLError.Code)
        /// Runs between steps (on the server's thread), e.g. to hold the reply open.
        case wait(@Sendable () -> Void)
    }

    struct Seen: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
        func header(_ name: String) -> String? { headers.first { $0.key.lowercased() == name.lowercased() }?.value }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: @Sendable (URLRequest) -> [Step]] = [:]
    nonisolated(unsafe) private static var seen: [String: [Seen]] = [:]

    static func serve(_ host: String, _ handler: @escaping @Sendable (URLRequest) -> [Step]) { lock.withLock { handlers[host] = handler } }
    static func requests(_ host: String) -> [Seen] { lock.withLock { seen[host] ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let request = request
        let host = request.url?.host() ?? ""
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                body.append(buffer, count: n)
            }
            stream.close()
        }
        let record = Seen(method: request.httpMethod ?? "GET", path: request.url?.path ?? "", headers: request.allHTTPHeaderFields ?? [:], body: body)
        let handler = Self.lock.withLock { () -> (@Sendable (URLRequest) -> [Step])? in
            Self.seen[host, default: []].append(record)
            return Self.handlers[host]
        }
        // Anything without a handler fails: a test can never reach a real host.
        guard let handler else { client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost)); return }
        DispatchQueue.global().async { [self] in
            for step in handler(request) {
                switch step {
                case .head(let status, let headers):
                    let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                case .body(let text):
                    client?.urlProtocol(self, didLoad: Data(text.utf8))
                case .fail(let code):
                    client?.urlProtocol(self, didFailWithError: URLError(code))
                    return
                case .wait(let work):
                    work()
                }
            }
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}
