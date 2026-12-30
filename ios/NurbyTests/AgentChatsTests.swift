import Foundation
import Testing
@testable import Nurby

/// Messages sent while a turn runs, and several chats running at once. Talks to `StubServer` only.
@MainActor
struct AgentChatsTests {
    typealias Fixture = AIProxyBackgroundTests.Fixture

    func until(_ seconds: Double = 10, _ done: @MainActor () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() > end { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    /// A server whose first reply waits for `gate`.
    private func serve(_ f: Fixture, gate: Flag) {
        let first = Flag()
        f.serve { req in
            guard req.httpMethod == "POST", req.url?.path.hasSuffix("chat/completions") == true else { return Wire.json(["ok": true]) }
            let held = !first.value
            first.set(true)
            return [.head(200, Wire.jobHeaders),
                    .wait { for _ in 0..<500 where held && !gate.value { Thread.sleep(forTimeInterval: 0.01) } },
                    .body(Wire.sse([Wire.text("ok"), Wire.usage]))]
        }
    }

    @Test func aMessageSentDuringATurnIsQueuedAndKeepsTheTurnGoing() async throws {
        let f = Fixture()
        let gate = Flag()
        serve(f, gate: gate)
        let agent = f.agent()
        let design = DesignModel()
        #expect(agent.send("Make a bracket", design: design))
        #expect(agent.busy)
        // Sent while the model is answering: it waits, shown as queued.
        #expect(agent.send("and make it wider", design: design))
        #expect(agent.queued.map(\.text) == ["and make it wider"])
        #expect(agent.entries.map(\.text) == ["Make a bracket"])
        gate.set(true)
        #expect(await until { !agent.busy && agent.queued.isEmpty && agent.entries.count == 4 })
        // The turn went on with it: a second model call, in the same chat.
        #expect(agent.entries.map(\.text) == ["Make a bracket", "ok", "and make it wider", "ok"])
        #expect(f.count("POST", "chat/completions") == 2)
        #expect(f.history(agent.chatID).compactMap { $0["role"] as? String } == ["user", "assistant", "user", "assistant"])
    }

    @Test func aQueuedMessageCanBeTakenBack() async throws {
        let f = Fixture()
        let gate = Flag()
        serve(f, gate: gate)
        let agent = f.agent()
        let design = DesignModel()
        #expect(agent.send("Make a bracket", design: design))
        #expect(agent.send("never mind", design: design))
        agent.unqueue(try #require(agent.queued.first).id)
        gate.set(true)
        #expect(await until { !agent.busy })
        #expect(agent.entries.map(\.text) == ["Make a bracket", "ok"])
        #expect(f.count("POST", "chat/completions") == 1)
    }

    @Test func aNewChatLeavesTheRunningOneWorking() async throws {
        let f = Fixture()
        let gate = Flag()
        serve(f, gate: gate)
        let first = f.agent()
        var shown = first
        first.group.show = { shown = $0 }
        let design = DesignModel()
        #expect(first.send("Make a bracket", design: design))
        let chat = first.chatID
        // Another chat while the first is answering: a session of its own takes the screen.
        first.anotherChat()
        #expect(shown !== first && shown.entries.isEmpty && !shown.busy)
        #expect(first.busy && shown.runningChats == [chat])
        gate.set(true)
        #expect(await until { !first.busy })
        #expect(first.entries.map(\.text) == ["Make a bracket", "ok"])
        // The finished chat is in the new session's list, and opens there.
        #expect(await until { shown.recentChats.contains { $0.id == chat } })
        shown.show(try #require(shown.recentChats.first { $0.id == chat }))
        #expect(shown.chatID == chat && shown.entries.map(\.text) == ["Make a bracket", "ok"])
    }
}
