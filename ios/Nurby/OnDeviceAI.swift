import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

// The device's own language model (Apple Intelligence), for small jobs that shouldn't cost a model call:
// naming a new project from what was asked for, and saying in a few words what a chat is about.
// (Same file in Traces and Nurby; keep the two in step.)
enum OnDeviceAI {
    /// Whether this device has the model, switched on and ready.
    static var available: Bool {
        #if canImport(FoundationModels)
        SystemLanguageModel.default.isAvailable
        #else
        false
        #endif
    }

    /// The model's answer to `prompt`, or nil when there is no model, it declines or it takes longer than `seconds`.
    static func write(_ prompt: String, instructions: String, within seconds: Double = 8) async -> String? {
        #if canImport(FoundationModels)
        guard available else { return nil }
        return await withTaskGroup(of: String?.self) { group in
            group.addTask { try? await LanguageModelSession(instructions: instructions).respond(to: prompt).content }
            group.addTask { try? await Task.sleep(for: .seconds(seconds)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        #else
        return nil
        #endif
    }

    /// A name of a few words for a new project, from the request that starts it ("M3 Mounting Plate").
    /// `what`: the kind of thing the app makes ("a part", "a circuit board").
    static func projectName(for request: String, what: String) async -> String? {
        let answer = await write(String(request.prefix(1500)),
                                 instructions: "You name new projects in a design app. The person describes \(what) they want made. "
                                     + "Reply with only a name for it of two to four words, in title case: no quotes, no punctuation, no explanation.",
                                 within: 5)
        return answer.flatMap { line($0, max: 40) }
    }

    /// What a chat is about, in a few words, from its first request and its latest reply.
    static func chatTitle(request: String, reply: String) async -> String? {
        let answer = await write("Request:\n\(request.prefix(1500))\n\nReply:\n\(reply.prefix(1500))",
                                 instructions: "You write titles for chats between a person and a design assistant. "
                                     + "Reply with only a title of at most seven words that says what the chat is about: no quotes, no full stop, no explanation.")
        return answer.flatMap { line($0, max: 70) }
    }

    /// The answer's first line without quotes, markup or a closing full stop; nil when it is empty or longer than a title.
    static func line(_ text: String, max: Int) -> String? {
        let first = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let clean = first.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’*#`. ").union(.whitespaces))
        return clean.isEmpty || clean.count > max ? nil : clean
    }
}
