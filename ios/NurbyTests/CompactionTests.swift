import Foundation
import Testing
@testable import Nurby

/// Auto-compaction of a long chat. Talks to `StubServer` only.
@MainActor
struct CompactionTests {
    typealias Fixture = AIProxyBackgroundTests.Fixture

    func until(_ seconds: Double = 10, _ done: @MainActor () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() > end { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    @Test func aLongChatIsSummarizedBeforeTheNextCall() async throws {
        let f = Fixture()
        f.serve { req in
            guard req.httpMethod == "POST", req.url?.path.hasSuffix("chat/completions") == true else { return Wire.json(["ok": true]) }
            return [.head(200, Wire.jobHeaders), .body(Wire.sse([Wire.text("ok"), Wire.usage]))]
        }
        let agent = f.agent()
        agent.compactLimit = 9
        agent.setCompactModel("small/model", for: .aiProxy)
        defer { agent.setCompactModel("", for: .aiProxy) }
        let design = DesignModel()
        #expect(agent.send("Make a bracket", design: design))
        #expect(await until { !agent.busy })
        // Too short to be worth it: one question and its answer.
        #expect(f.count("POST", "chat/completions") == 1)
        #expect(agent.send("B", design: design))
        #expect(await until { !agent.busy })
        // The summary's call, then the turn's own.
        #expect(f.count("POST", "chat/completions") == 3)
        #expect(agent.entries.map(\.text) == ["Make a bracket", "ok", "B", "compacted the conversation", "ok"])
        let history = f.history(agent.chatID)
        #expect(history.compactMap { $0["role"] as? String } == ["user", "user", "assistant"])
        #expect((history.first?["content"] as? String)?.hasSuffix("ok") == true)
        #expect(history[1]["content"] as? String == "B")
        // The summary came from the compaction model, with the earlier messages as text and no tools.
        let posts = f.requests.filter { $0.method == "POST" && $0.path.hasSuffix("chat/completions") }
        let body = try #require((try? JSONSerialization.jsonObject(with: posts[1].body)) as? [String: Any])
        #expect(body["model"] as? String == "small/model")
        #expect(body["tools"] == nil)
        let said = (body["messages"] as? [[String: Any]])?.last?["content"] as? String ?? ""
        #expect(said.contains("USER:\nMake a bracket") && said.contains("ASSISTANT:\nok") && !said.contains("USER:\nB"))
    }

    @Test func theLastMessageIsKeptWhenThePersonWroteItAndItIsSmall() {
        var history: [[String: Any]] = [
            ["role": "user", "content": "one"], ["role": "assistant", "content": "two"],
            ["role": "user", "content": String(repeating: "x", count: 400)],
        ]
        #expect(Compaction.keepFrom(history, room: 1000) == 2)
        // Too large to keep: everything is summarized.
        #expect(Compaction.keepFrom(history, room: 50) == 3)
        // In the middle of a turn (the history ends with a tool's result): everything too.
        history.append(["role": "assistant", "content": NSNull(), "tool_calls": [["id": "c1"]]])
        history.append(["role": "tool", "tool_call_id": "c1", "content": "ok"])
        #expect(Compaction.keepFrom(history, room: 1000) == 5)
        #expect(Compaction.limit(window: 1_000_000) == 150_000)
        #expect(Compaction.limit(window: 32_000) == 24_000)
    }
}
