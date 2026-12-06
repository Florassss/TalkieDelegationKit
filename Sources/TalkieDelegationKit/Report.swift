import Foundation

/// What an agent hands back: a fixed set of fields, so the host can tell at a
/// glance what changed, whether it was checked, and whether it needs a person.
public struct Report: Codable, Equatable, Sendable {
    /// What is now true, in a sentence or two.
    public var outcome: String?
    /// Files changed and the commit, or nil when the agent said nothing changed.
    public var changed: String?
    /// How the agent verified the work.
    public var checked: String?
    /// The question or decision only a person can make. Nil means none.
    public var needsYou: String?
    /// Risks, follow-ups, surprises.
    public var noticed: String?
    /// The agent's full final message.
    public var rawText: String

    public init(outcome: String? = nil, changed: String? = nil, checked: String? = nil,
                needsYou: String? = nil, noticed: String? = nil, rawText: String) {
        self.outcome = outcome
        self.changed = changed
        self.checked = checked
        self.needsYou = needsYou
        self.noticed = noticed
        self.rawText = rawText
    }

    public enum Label {
        public static let outcome = "Outcome"
        public static let changed = "Changed"
        public static let checked = "Checked"
        public static let needsYou = "Needs you"
        public static let noticed = "Noticed"
        public static let all = [outcome, changed, checked, needsYou, noticed]
    }

    /// True when the agent stopped on a question only a person can answer.
    public var isWaitingOnPerson: Bool { needsYou != nil }

    /// True when the message followed the format (at least an outcome).
    public var isStructured: Bool { outcome != nil }

    /// What the agent is told to end with. `Report.parse` reads exactly these labels.
    public static let instructions = """
        End with this report and nothing after it, one labeled line each (a line may continue on the next):
        Outcome: one or two sentences on what is now true.
        Changed: the files you changed and the commit, or "nothing".
        Checked: how you verified it (tests run and their result, what you looked at), or "not checked" and why.
        Needs you: the question or decision only the user can make, or "nothing".
        Noticed: anything else they should know (risks, follow-ups, surprises), or "nothing".
        """

    /// Reads an agent's final message. Fields the agent left out, or answered
    /// with "nothing"/"none", come back nil. A message with no labels at all
    /// becomes the outcome, so nothing is lost.
    public static func parse(_ text: String) -> Report {
        let parts = LabeledText.parts(of: text, labels: Label.all)
        func field(_ label: String) -> String? { meaningful(parts[label.lowercased()]) }
        var report = Report(
            outcome: field(Label.outcome),
            changed: field(Label.changed),
            checked: field(Label.checked),
            needsYou: field(Label.needsYou),
            noticed: field(Label.noticed),
            rawText: text
        )
        let hasAnyLabel = Label.all.contains { parts[$0.lowercased()] != nil }
        if !hasAnyLabel {
            report.outcome = meaningful(text)
        }
        return report
    }

    /// Nil for empty text or text that means "none".
    static func meaningful(_ value: String?) -> String? {
        guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        let normalized = text.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "*_-•.\"'` ").union(.whitespacesAndNewlines))
        let meansNone: Set<String> = ["nothing", "none", "no", "n/a", "na", "nope", "nothing to decide", "nothing needed", "-"]
        if meansNone.contains(normalized) || normalized.hasPrefix("nothing") || normalized.hasPrefix("none") {
            return nil
        }
        return text
    }
}
