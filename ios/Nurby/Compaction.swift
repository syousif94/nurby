import Foundation

/// Auto-compaction: when a chat's history nears the model's context window, the older part is written up by a
/// model (the provider's compaction model, Settings; else the chat's own) and replaced by that summary, so a
/// long chat carries on instead of failing. The pieces that don't need a model are here; `AgentSession.compact`
/// makes the call.
enum Compaction {
    /// Compact once the next call would send more than this share of the model's context window…
    static let share = 0.75
    /// …counting no window as larger than this (a million-token window is slow and dear to fill).
    static let largestWindow = 200_000
    /// The window assumed for a model whose list doesn't give one.
    static let assumedWindow = 200_000

    /// How many tokens of history set compaction off for a model with this context window.
    static func limit(window: Int?) -> Int {
        Int(Double(min(window ?? assumedWindow, largestWindow)) * share)
    }

    /// A rough token count for messages nobody has counted yet (about four characters a token; a picture
    /// counts as 1,500).
    static func estimate(_ messages: ArraySlice<[String: Any]>) -> Int {
        var chars = 0
        for m in messages {
            if let text = m["content"] as? String { chars += text.count }
            for part in m["content"] as? [[String: Any]] ?? [] {
                chars += (part["text"] as? String)?.count ?? 6000
            }
            for call in m["tool_calls"] as? [[String: Any]] ?? [] {
                let fn = call["function"] as? [String: Any] ?? [:]
                chars += (fn["name"] as? String ?? "").count + (fn["arguments"] as? String ?? "").count
            }
        }
        return chars / 4
    }

    /// Where the part to keep word for word starts: the message the history ends with, when the person wrote
    /// it (or it carries a screenshot for the model) and it is at most `room` tokens. Otherwise
    /// `history.count`: everything is summarized.
    static func keepFrom(_ history: [[String: Any]], room: Int) -> Int {
        guard history.count > 1, let last = history.last, last["role"] as? String == "user", last["_compacted"] == nil,
              estimate(history[(history.count - 1)...]) <= room else { return history.count }
        return history.count - 1
    }

    /// The messages as plain text for the model that summarizes them: who said what, each tool call with its
    /// arguments and each result, cut to `cap` characters (pictures are only noted).
    static func transcript(_ messages: ArraySlice<[String: Any]>, cap: Int = 3000) -> String {
        func cut(_ s: String, _ n: Int) -> String { s.count > n ? String(s.prefix(n)) + " …[cut]" : s }
        var out: [String] = []
        for m in messages {
            var text = m["content"] as? String ?? ""
            if let parts = m["content"] as? [[String: Any]] {
                text = parts.map { $0["text"] as? String ?? "[picture]" }.joined(separator: "\n")
            }
            switch m["role"] as? String {
            case "user":
                out.append("USER:\n" + text)
            case "tool":
                out.append("TOOL RESULT:\n" + cut(text, cap))
            default:
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out.append("ASSISTANT:\n" + text) }
                for call in m["tool_calls"] as? [[String: Any]] ?? [] {
                    let fn = call["function"] as? [String: Any] ?? [:]
                    out.append("ASSISTANT CALLED \(fn["name"] as? String ?? "?"):\n" + cut(fn["arguments"] as? String ?? "{}", cap / 2))
                }
            }
        }
        let whole = out.joined(separator: "\n\n")
        // Still very long: the results are cut harder rather than sending more than a model takes.
        return whole.count > 500_000 && cap > 400 ? transcript(messages, cap: cap / 4) : whole
    }

    static let system = """
    You are compacting a conversation between a person and a CAD modelling agent (Nurby) that has grown too long to keep whole. \
    You get the transcript so far. Write the summary the agent will carry on from: it replaces the transcript, so anything you \
    leave out is forgotten.

    Cover, in this order:
    1. What the person asked for, in their own words where the wording matters, and their most recent request in full.
    2. The design as it stands: features, sketches and parameters by their exact names and ids, with dimensions and units.
    3. What the agent did, what failed and how it was fixed, and anything the person corrected or said they prefer.
    4. What is still to do, and what the agent was in the middle of.

    Be specific and complete rather than short, but don't repeat tool output that can be read again from the design. \
    Write only the summary.
    """

    /// The message that stands in for the summarized part of the history.
    static func message(_ summary: String, midTask: Bool) -> [String: Any] {
        ["role": "user", "_compacted": true,
         "content": "[The conversation so far was compacted to make room. This summary replaces the earlier messages. "
            + "Inspect the design again if you need details it leaves out."
            + (midTask ? " Carry on with the task from where it left off." : "") + "]\n\n" + summary]
    }
}
