import Foundation

/// What you hand an agent: a fixed set of fields, so every job starts with the
/// same information and nothing important is left implicit.
///
/// Rendered into the prompt as labeled lines ("Goal: …", "Done when: …"), which
/// `Brief.parse(_:)` can read back.
public struct Brief: Codable, Equatable, Sendable {
    /// Short name for lists and cards, e.g. "Fix login redirect".
    public var title: String
    /// What should be true when the job is done, and why it matters.
    public var intent: String
    /// Checkable conditions that mean the job is finished.
    public var doneWhen: [String]
    /// Files or folders the agent may change. Empty means the whole folder.
    public var owns: [String]
    /// Things the agent must not do (on top of the harness's own rules).
    public var mustNot: [String]
    /// Anything else the agent should know: background, links, prior attempts.
    public var context: String?

    public init(
        title: String,
        intent: String,
        doneWhen: [String] = [],
        owns: [String] = [],
        mustNot: [String] = [],
        context: String? = nil
    ) {
        self.title = title
        self.intent = intent
        self.doneWhen = doneWhen
        self.owns = owns
        self.mustNot = mustNot
        self.context = context
    }

    public enum Label {
        public static let title = "Title"
        public static let intent = "Goal"
        public static let doneWhen = "Done when"
        public static let owns = "Owns"
        public static let mustNot = "Must not"
        public static let context = "Context"
    }

    /// The brief as labeled lines, ready to put in a prompt.
    public func rendered() -> String {
        var lines: [String] = []
        lines.append("\(Label.title): \(title)")
        lines.append("\(Label.intent): \(intent)")
        if !doneWhen.isEmpty { lines.append("\(Label.doneWhen): " + doneWhen.joined(separator: "; ")) }
        if !owns.isEmpty { lines.append("\(Label.owns): " + owns.joined(separator: ", ")) }
        if !mustNot.isEmpty { lines.append("\(Label.mustNot): " + mustNot.joined(separator: "; ")) }
        if let context, !context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("\(Label.context): \(context)")
        }
        return lines.joined(separator: "\n")
    }

    /// Problems that make a brief hard to act on. Empty means it's fine.
    /// Advisory: the runner doesn't refuse a brief with warnings.
    public var warnings: [String] {
        var warnings: [String] = []
        if intent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { warnings.append("The brief has no goal.") }
        if doneWhen.isEmpty { warnings.append("The brief doesn't say when the job is done.") }
        return warnings
    }

    /// Reads a rendered brief back. Lines without a known label join the part
    /// before them; text before any label becomes the intent.
    public static func parse(_ text: String) -> Brief {
        let parts = LabeledText.parts(
            of: text,
            labels: [Label.title, Label.intent, Label.doneWhen, Label.owns, Label.mustNot, Label.context]
        )
        func list(_ value: String?, separators: CharacterSet) -> [String] {
            guard let value else { return [] }
            return value.components(separatedBy: separators)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        let listSeparators = CharacterSet(charactersIn: ";\n")
        let intent = parts[Label.intent.lowercased()] ?? parts[LabeledText.unlabeledKey] ?? ""
        return Brief(
            title: parts[Label.title.lowercased()] ?? String(intent.prefix(60)),
            intent: intent,
            doneWhen: list(parts[Label.doneWhen.lowercased()], separators: listSeparators),
            owns: list(parts[Label.owns.lowercased()], separators: CharacterSet(charactersIn: ",;\n")),
            mustNot: list(parts[Label.mustNot.lowercased()], separators: listSeparators),
            context: parts[Label.context.lowercased()]
        )
    }
}

/// Splits "Label: text" blocks. Shared by briefs and reports.
enum LabeledText {
    static let unlabeledKey = ""

    /// Each part keyed by its lowercased label. Continuation lines join the
    /// part above. Markdown decoration around labels (`**Outcome:**`, `- `) is ignored.
    static func parts(of text: String, labels: [String]) -> [String: String] {
        let knownLabels = Set(labels.map { $0.lowercased() })
        var parts: [String: String] = [:]
        var currentLabel: String? = nil
        for rawLine in text.components(separatedBy: .newlines) {
            if let (label, value) = labeledLine(rawLine, knownLabels: knownLabels) {
                currentLabel = label
                parts[label] = value
                continue
            }
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let key = currentLabel ?? unlabeledKey
            let existing = parts[key] ?? ""
            parts[key] = existing.isEmpty ? line : existing + "\n" + line
        }
        return parts
    }

    private static func labeledLine(_ rawLine: String, knownLabels: Set<String>) -> (String, String)? {
        let decoration = CharacterSet(charactersIn: "*_#->•` ")
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let label = String(line[..<colon]).trimmingCharacters(in: decoration).lowercased()
        guard knownLabels.contains(label) else { return nil }
        let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: decoration.union(.whitespaces))
        return (label, value)
    }
}
