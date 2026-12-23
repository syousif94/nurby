import Foundation

/// A model's price in US dollars per million tokens. (Same table as Traces' Pricing.swift; keep the two in step.)
struct Price: Hashable {
    var input: Double
    var output: Double
    var cacheRead: Double
    /// 5-minute cache writes (what automatic caching uses).
    var cacheWrite: Double
    /// Claude Haiku 5.5 charges more once a prompt passes 100K tokens.
    var long: (threshold: Int, input: Double, output: Double)? = nil

    static func == (a: Price, b: Price) -> Bool {
        a.input == b.input && a.output == b.output && a.cacheRead == b.cacheRead && a.cacheWrite == b.cacheWrite
    }
    func hash(into h: inout Hasher) { h.combine(input); h.combine(output) }

    /// "$4 / $20 per M" (input / output per million tokens).
    var label: String { input == 0 && output == 0 ? "Free" : "\(Self.money(input)) / \(Self.money(output)) per M" }

    static func money(_ v: Double) -> String {
        if v == 0 { return "free" }
        if v == v.rounded() { return String(format: "$%.0f", v) }
        if v >= 0.1 { return String(format: "$%.2f", v) }
        return "$" + String(format: "%.3g", v)
    }

    func cost(_ u: Usage) -> Double {
        let prompt = u.input + u.cacheRead + u.cacheWrite
        var (inP, outP) = (input, output)
        if let long, prompt > long.threshold { (inP, outP) = (long.input, long.output) }
        let scale = input > 0 ? inP / input : 1   // a free model: 0 / 0 is NaN, which JSON can't save
        return (Double(u.input) * inP + Double(u.output) * outP
                + Double(u.cacheRead) * cacheRead * scale + Double(u.cacheWrite) * cacheWrite * scale) / 1_000_000
    }

    /// Claude API list prices, by model id (the Models API doesn't return prices).
    /// Cache writes are 1.25× input (5-minute TTL).
    static func claude(_ id: String) -> Price? {
        func p(_ i: Double, _ o: Double, read: Double) -> Price { Price(input: i, output: o, cacheRead: read, cacheWrite: i * 1.25) }
        let bare = id.hasPrefix("anthropic/") ? String(id.dropFirst(10)) : id
        // Longest prefix first, so "claude-opus-5-5" isn't taken for "claude-opus-5".
        let table: [(String, Price)] = [
            ("claude-fable-5-2", p(8, 40, read: 0.20)), ("claude-mythos-5-2", p(8, 40, read: 0.20)),
            ("claude-fable-5-1", p(10, 50, read: 0.25)), ("claude-mythos-5-1", p(10, 50, read: 0.25)),
            ("claude-fable-5", p(10, 50, read: 1)), ("claude-mythos-5", p(10, 50, read: 1)),
            ("claude-opus-5-5", p(4, 20, read: 0.20)),
            ("claude-opus-5", p(5, 25, read: 0.50)),
            ("claude-opus-4-8", p(5, 25, read: 0.50)), ("claude-opus-4-7", p(5, 25, read: 0.50)),
            ("claude-opus-4-6", p(5, 25, read: 0.50)), ("claude-opus-4-5", p(5, 25, read: 0.50)),
            ("claude-opus-4", p(15, 75, read: 1.50)),
            ("claude-sonnet-5-5", p(2, 10, read: 0.10)),
            ("claude-sonnet-5", p(2, 10, read: 0.20)),
            ("claude-sonnet-4", p(3, 15, read: 0.30)),
            ("claude-haiku-5-5", { var x = p(0.10, 0.50, read: 0.01); x.long = (100_000, 0.50, 2.50); return x }()),
            ("claude-haiku-4-5", p(1, 5, read: 0.10)),
        ]
        return table.first { bare.hasPrefix($0.0) }?.1
    }
}

/// Tokens used by one model call, and what it cost.
struct Usage: Hashable {
    var input = 0        // uncached input
    var output = 0
    var cacheRead = 0
    var cacheWrite = 0
    var cost: Double?    // nil when the price is unknown; includes `searchCost`
    /// Web searches the model ran in this call (OpenRouter's server tool) and what they cost.
    var searches = 0
    var searchCost: Double?

    var promptTokens: Int { input + cacheRead + cacheWrite }

    /// "$0.012 · 18.2k in · 640 out"
    var label: String {
        var parts: [String] = []
        if let cost { parts.append(Usage.dollars(cost)) }
        parts.append("\(Usage.tokens(promptTokens)) in")
        parts.append("\(Usage.tokens(output)) out")
        if let s = searchLabel { parts.append(s) }
        return parts.joined(separator: " · ")
    }

    /// "2 searches $0.014", when the model searched the web.
    var searchLabel: String? {
        guard searches > 0 else { return nil }
        return "\(searches) search\(searches == 1 ? "" : "es")" + (searchCost.map { " " + Usage.dollars($0) } ?? "")
    }

    /// Exa's list price per search (up to 10 results), the engine the app asks for: used when a reply
    /// counts its searches without pricing them.
    static let searchPrice = 0.007

    mutating func add(_ u: Usage) {
        input += u.input
        output += u.output
        cacheRead += u.cacheRead
        cacheWrite += u.cacheWrite
        if let c = u.cost { cost = (cost ?? 0) + c }
        searches += u.searches
        if let c = u.searchCost { searchCost = (searchCost ?? 0) + c }
    }

    static func tokens(_ n: Int) -> String {
        n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1e6) : n >= 100_000 ? String(format: "%.0fk", Double(n) / 1e3)
            : n >= 1000 ? String(format: "%.1fk", Double(n) / 1e3) : "\(n)"
    }

    /// Small amounts get more digits: "$0.0042", "$0.031", "$1.24".
    static func dollars(_ v: Double) -> String {
        v < 0.01 ? String(format: "$%.4f", v) : v < 1 ? String(format: "$%.3f", v) : String(format: "$%.2f", v)
    }

    var json: [String: Any] {
        var o: [String: Any] = ["i": input, "o": output, "cr": cacheRead, "cw": cacheWrite]
        if let cost { o["$"] = cost }
        if searches > 0 { o["s"] = searches }
        if let searchCost { o["s$"] = searchCost }
        return o
    }

    init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0, cost: Double? = nil) {
        self.input = input; self.output = output; self.cacheRead = cacheRead; self.cacheWrite = cacheWrite; self.cost = cost
    }

    init?(json: Any?) {
        guard let o = json as? [String: Any] else { return nil }
        self.init(input: o["i"] as? Int ?? 0, output: o["o"] as? Int ?? 0, cacheRead: o["cr"] as? Int ?? 0,
                  cacheWrite: o["cw"] as? Int ?? 0, cost: o["$"] as? Double)
        searches = o["s"] as? Int ?? 0
        searchCost = o["s$"] as? Double
    }
}
