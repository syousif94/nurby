import SwiftUI

/// An error in words for people: what didn't work, and why. The engine's own text is kept for the agent.
struct ErrorText: Equatable {
    let title: String
    let detail: String

    init(title: String, detail: String) { self.title = title; self.detail = detail }

    /// `command`: the engine command that failed, if it was one. Without it, a message that starts
    /// "Couldn't …: why" gives its own title.
    init(_ raw: String, command: String? = nil) {
        if let command {
            self.init(title: Self.titles[command] ?? Self.fallback(command), detail: Self.clean(raw))
        } else if raw.hasPrefix("Couldn't "), let r = raw.range(of: ": ") {
            self.init(title: String(raw[..<r.lowerBound]), detail: Self.clean(String(raw[r.upperBound...])))
        } else {
            self.init(title: "That didn't work", detail: Self.clean(raw))
        }
    }

    private static let titles: [String: String] = [
        "sketch.dimension": "Couldn't set that dimension", "sketch.create": "Couldn't start the sketch", "sketch.edit": "Couldn't open the sketch",
        "sketch.finish": "Couldn't save the sketch", "sketch.project": "Couldn't bring that in", "sketch.mirror": "Couldn't mirror that",
        "sketch.delete": "Couldn't delete that",
        "timeline.edit": "Couldn't change that step", "timeline.delete": "Couldn't delete that step", "timeline.rename": "Couldn't rename that step",
        "timeline.reorder": "That step can't go there", "timeline.roll_to": "Couldn't roll back to there",
        "parameters.add": "Couldn't add that parameter", "parameters.change": "Couldn't change that value", "parameters.delete": "Couldn't delete that parameter",
        "edit.undo": "Couldn't undo", "edit.redo": "Couldn't redo",
        "file.export": "Couldn't export the design", "file.new": "Couldn't make a new design", "file.save_as": "Couldn't save the design",
        "doc.open": "Couldn't open the design",
        "sheet.flange": "Couldn't make that flange", "sheet.hem": "Couldn't make that hem", "sheet.unfold": "Couldn't unfold the part",
        "sheet.refold": "Couldn't fold the part back", "sheet.manage_rules": "Couldn't change the sheet's rule",
        "sheet.export_dxf": "Couldn't export the flat pattern", "sheet.export_bend_table": "Couldn't export the bend table",
    ]

    private static func fallback(_ command: String) -> String {
        let parts = command.split(separator: ".")
        guard parts.count >= 2 else { return "That didn't work" }
        switch parts[0] {
        case "solid": return "Couldn't make the \(parts[1].replacingOccurrences(of: "_", with: " "))"
        case "sketch": return "Couldn't add that to the sketch"
        default: return "That didn't work"
        }
    }

    /// Without command names and code marks, as a sentence.
    static func clean(_ raw: String) -> String {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("`"), let r = t.range(of: "is not available right now: ") { t = String(t[r.upperBound...]) }
        // "Nurby AI 503: the model is overloaded": the status is no help to anyone reading it.
        if let r = t.range(of: #"^[A-Za-z][A-Za-z ]* \d{3}: (?=\S)"#, options: .regularExpression) { t = String(t[r.upperBound...]) }
        for p in ["Expression: ", "expression: "] where t.hasPrefix(p) { t = String(t.dropFirst(p.count)) }
        t = t.replacingOccurrences(of: "`", with: "")
        guard let first = t.first, let last = t.last else { return t }
        t = first.uppercased() + t.dropFirst()
        return last.isLetter || last.isNumber || ")]\"”".contains(last) ? t + "." : t
    }
}

/// One look for everything that goes wrong: an icon, what happened, why, and what to do about it.
/// `floating` is a glass card over the view; otherwise it sits in a list or panel on a light tint.
struct ErrorCard: View {
    /// A failure is red; something the person only has to set up or allow is blue.
    enum Tone { case failure, setup }
    struct Action { let title: String; let symbol: String; let run: () -> Void }

    let text: ErrorText
    var tone: Tone = .failure
    var symbol = "exclamationmark.triangle.fill"
    var floating = false
    var action: Action? = nil
    var dismiss: (() -> Void)? = nil
    /// The whole message is showing (a long one is cut to three lines until it is tapped).
    @State private var open = false

    private var color: Color { tone == .failure ? Theme.conflict : Theme.accent }

    var body: some View {
        let card = HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(.system(size: 14, weight: .semibold)).foregroundStyle(color)
                .frame(width: 32, height: 32).background(color.opacity(0.15), in: .circle)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(text.title).font(.subheadline.weight(.semibold))
                if !text.detail.isEmpty {
                    Text(text.detail).font(.footnote).foregroundStyle(.primary.opacity(0.75)).lineLimit(open ? nil : 3)
                }
                if let action {
                    Button(action: action.run) {
                        Label(action.title, systemImage: action.symbol).font(.footnote.weight(.semibold))
                            .padding(.horizontal, 12).frame(height: 30)
                            .background(Theme.accent.opacity(0.15), in: .capsule)
                            .contentShape(.capsule)
                    }
                    .buttonStyle(.plain).foregroundStyle(Theme.accent)
                    .padding(.top, 6)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let dismiss {
                Button(action: dismiss) {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary)
                        .frame(width: 32, height: 32).contentShape(.rect)
                }
                .buttonStyle(.plain).accessibilityLabel("Dismiss")
            }
        }
        .padding(12)
        .contentShape(.rect)
        .onTapGesture { withAnimation(.snappy(duration: 0.2)) { open.toggle() } }
        .contextMenu {
            Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = "\(text.title)\n\(text.detail)" }
        }
        if floating {
            card.glassEffect(in: .rect(cornerRadius: 22))
        } else {
            card.background(color.opacity(0.08), in: .rect(cornerRadius: 16, style: .continuous))
        }
    }
}

/// The design's last error, floating until it is dismissed, something works, or ten seconds pass.
struct ErrorToast: View {
    let design: DesignModel
    /// Puts a request about the error in the agent's message box; nil where there is no agent to ask.
    var ask: ((String) -> Void)? = nil

    var body: some View {
        ZStack {
            if let raw = design.error {
                let text = ErrorText(raw, command: design.errorCommand)
                ErrorCard(text: text, floating: true, action: action(raw), dismiss: { design.error = nil })
                    .frame(maxWidth: 420)
                    .id(design.errorCount)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .task {
                        AccessibilityNotification.Announcement("\(text.title). \(text.detail)").post()
                        try? await Task.sleep(for: .seconds(10))
                        if !Task.isCancelled { design.error = nil }
                    }
            }
        }
        .animation(.snappy(duration: 0.3), value: design.error == nil ? 0 : design.errorCount)
    }

    /// The agent can help with modelling, not with files.
    private func action(_ raw: String) -> ErrorCard.Action? {
        guard let ask, let c = design.errorCommand, !c.hasPrefix("file."), !c.hasPrefix("doc."), !c.hasPrefix("edit.") else { return nil }
        return .init(title: "Fix with agent", symbol: "sparkles") {
            design.error = nil
            ask("I tried something and got this error (\(c)): \(raw)\nPlease work out why and fix it.")
        }
    }
}
