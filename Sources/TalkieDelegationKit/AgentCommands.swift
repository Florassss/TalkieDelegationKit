import Foundation

/// The rules every job runs under, put ahead of the brief.
public struct HarnessPolicy: Codable, Equatable, Sendable {
    /// Who started the job, as the agent should hear it, e.g. "Talkie, their voice assistant".
    public var hostDescription: String
    /// Let the agent commit its own work with git (never push). Claude Code
    /// jobs get exactly `git status/diff/add/commit` and no other shell command.
    public var allowsCommits: Bool
    /// Extra rules added to every worker prompt.
    public var extraRules: [String]
    /// A stuck run still ends.
    public var timeout: TimeInterval

    public init(
        hostDescription: String = "an agent harness",
        allowsCommits: Bool = true,
        extraRules: [String] = [],
        timeout: TimeInterval = 60 * 60
    ) {
        self.hostDescription = hostDescription
        self.allowsCommits = allowsCommits
        self.extraRules = extraRules
        self.timeout = timeout
    }
}

/// Builds prompts and command lines, and reads agent output. Pure, so all of
/// it is testable without running an agent.
public enum AgentCommands {
    // MARK: Prompts

    public static func workerPreamble(policy: HarnessPolicy) -> String {
        var text = """
            You are running as a background job that the user started from \(policy.hostDescription). \
            Nobody is watching this session and nobody can answer questions mid-run, so don't stop to ask: \
            make reasonable choices and note them. If you reach a decision only the user can make (it \
            changes what they asked for, deletes or rewrites a lot, or picks between real alternatives), \
            do the parts that don't depend on it, then stop and put the question under "Needs you". \
            Only change what the brief's "Owns" part names, when it has one, and never do what its "Must not" part rules out.
            """
        if policy.allowsCommits {
            text += " " + """
                When you're done, if the folder is a git repository, commit your work on the current branch: \
                `git add` only the files you changed (others may have unfinished edits here, so never \
                `git add -A` or `git add .`), then `git commit` with a clear message. Don't push, switch \
                branches, or rewrite history; other shell commands are blocked.
                """
        } else {
            text += " Don't commit, push, or run shell commands; leave your changes in the working tree."
        }
        for rule in policy.extraRules { text += " " + rule }
        return text + "\n" + Report.instructions
    }

    public static func continuationPreamble(policy: HarnessPolicy) -> String {
        var text = "(Sent from \(policy.hostDescription) as a background job: nobody is watching, so don't stop to ask; "
            + "if a decision only the user can make blocks you, do what you can and put the question under \"Needs you\". "
        if policy.allowsCommits {
            text += "Commit your work when done: `git add` only the files you changed, then `git commit`; don't push. "
        }
        return text + Report.instructions + ")"
    }

    public static func reviewerPreamble(policy: HarnessPolicy) -> String {
        """
        You are a reviewer started from \(policy.hostDescription). Another agent just finished the job described \
        below in this folder. Check its work against the brief's "Done when" part: read the changed files and \
        the latest commits (`git diff`, `git log`, `git show`), and run nothing that changes files. Don't edit \
        anything. Under "Outcome" say whether the work meets the brief; under "Needs you" name anything that \
        blocks accepting it; under "Noticed" list smaller problems.
        \(Report.instructions)
        """
    }

    /// The full prompt for a job, sent on standard input.
    public static func prompt(for job: Job, policy: HarnessPolicy, workerReport: Report? = nil) -> String {
        if job.isContinuation {
            return continuationPreamble(policy: policy) + "\n\n" + (job.message ?? job.brief.rendered())
        }
        switch job.role {
        case .worker:
            return workerPreamble(policy: policy) + "\n\n" + job.brief.rendered()
        case .reviewer:
            var text = reviewerPreamble(policy: policy) + "\n\n" + job.brief.rendered()
            if let workerReport { text += "\n\nThe worker's report:\n" + workerReport.rawText }
            return text
        }
    }

    // MARK: Claude Code

    /// The only shell commands a writing Claude Code job may run.
    public static let claudeCommitCommands = ["Bash(git status:*)", "Bash(git diff:*)", "Bash(git add:*)", "Bash(git commit:*)"]
    /// What a reviewer may run: read-only git.
    public static let claudeReviewCommands = ["Bash(git status:*)", "Bash(git diff:*)", "Bash(git log:*)", "Bash(git show:*)"]

    /// `claude -p` with streaming JSON. Only flags present in `availableFlags`
    /// (the CLI's `--help`) are passed, so older versions still run.
    public static func claudeArguments(for job: Job, policy: HarnessPolicy, availableFlags: String) -> [String] {
        var arguments = ["-p", "--output-format", "stream-json", "--verbose"]
        let supports = { (flag: String) in availableFlags.isEmpty || availableFlags.contains(flag) }
        if supports("--permission-mode") {
            arguments += ["--permission-mode", job.writes ? "acceptEdits" : "default"]
        }
        let allowed = job.writes ? (policy.allowsCommits ? claudeCommitCommands : []) : claudeReviewCommands
        if !allowed.isEmpty, supports("--allowedTools") {
            arguments += ["--allowedTools", allowed.joined(separator: ",")]
        }
        if !job.writes, supports("--disallowedTools") {
            arguments += ["--disallowedTools", "Edit,Write,NotebookEdit,MultiEdit"]
        }
        if let sessionID = job.continuingSessionID {
            arguments += ["--resume", sessionID]
            // A fork leaves the original session (maybe open in a terminal) untouched.
            if supports("--fork-session") { arguments.append("--fork-session") }
        }
        return arguments
    }

    /// The session ID from Claude Code's stream-json output.
    public static func claudeSessionID(fromStreamOutput output: String) -> String? {
        for line in output.split(separator: "\n") {
            guard line.contains("\"session_id\""), let record = jsonObject(String(line)),
                  let sessionID = record["session_id"] as? String, !sessionID.isEmpty else { continue }
            return sessionID
        }
        return nil
    }

    /// A short step from one stream-json line, e.g. "Reading routes.ts".
    public static func claudeProgressStep(fromStreamLine line: String) -> String? {
        guard line.contains("\"tool_use\""), let record = jsonObject(line),
              record["type"] as? String == "assistant",
              let blocks = (record["message"] as? [String: Any])?["content"] as? [[String: Any]],
              let tool = blocks.first(where: { $0["type"] as? String == "tool_use" }) else { return nil }
        let input = tool["input"] as? [String: Any] ?? [:]
        func shortName(_ path: Any?) -> String {
            (path as? String).map { URL(fileURLWithPath: $0).lastPathComponent } ?? "a file"
        }
        switch tool["name"] as? String {
        case "Read": return "Reading \(shortName(input["file_path"]))"
        case "Edit", "MultiEdit": return "Editing \(shortName(input["file_path"]))"
        case "Write": return "Writing \(shortName(input["file_path"]))"
        case "Grep":
            let pattern = (input["pattern"] as? String).map { String($0.prefix(40)) } ?? "text"
            return "Searching for \u{201C}\(pattern)\u{201D}"
        case "Glob": return "Looking for files matching \((input["pattern"] as? String) ?? "a pattern")"
        case "Bash":
            let command = (input["command"] as? String).map { String($0.prefix(50)) } ?? "a command"
            return "Running \(command)"
        default: return (tool["name"] as? String).map { "Using \($0)" }
        }
    }

    /// Paths Claude Code wrote, from its Edit/Write tool calls.
    public static func claudeWrittenPaths(fromStreamOutput output: String) -> [String] {
        var paths: [String] = []
        for line in output.split(separator: "\n") where line.contains("\"tool_use\"") {
            guard let record = jsonObject(String(line)),
                  let blocks = (record["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
            for block in blocks where block["type"] as? String == "tool_use" {
                guard ["Edit", "Write", "MultiEdit", "NotebookEdit"].contains(block["name"] as? String ?? ""),
                      let input = block["input"] as? [String: Any],
                      let path = (input["file_path"] ?? input["notebook_path"]) as? String else { continue }
                if !paths.contains(path) { paths.append(path) }
            }
        }
        return paths
    }

    enum ClaudeAnswer: Equatable {
        case answer(String)
        case notSignedIn
        case failed(String)
    }

    /// The final message of a `claude -p` run, or why there isn't one.
    static func claudeAnswer(from result: ProcessResult) -> ClaudeAnswer {
        var finalText: String?
        var resultWasError = false
        var lastAssistantText: String?
        var authenticationFailed = false
        for line in result.standardOutput.split(separator: "\n") {
            guard let record = jsonObject(String(line)) else { continue }
            switch record["type"] as? String {
            case "result":
                finalText = record["result"] as? String
                resultWasError = (record["is_error"] as? Bool) ?? false
                if (record["api_error_status"] as? Int) == 401 { authenticationFailed = true }
            case "assistant":
                if let blocks = (record["message"] as? [String: Any])?["content"] as? [[String: Any]] {
                    let text = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
                    if !text.isEmpty { lastAssistantText = text }
                }
                if (record["error"] as? String) == "authentication_failed" { authenticationFailed = true }
            default: continue
            }
        }
        let runFailed = resultWasError || (result.exitCode != 0 && finalText == nil && lastAssistantText == nil)
        if authenticationFailed || (runFailed && looksLikeSignInProblem(result.standardOutput + "\n" + result.standardError)) {
            return .notSignedIn
        }
        if runFailed {
            let detail = (finalText ?? result.standardError).trimmingCharacters(in: .whitespacesAndNewlines)
            return .failed(detail.isEmpty ? "Claude Code exited with code \(result.exitCode)." : String(detail.prefix(300)))
        }
        guard let text = finalText ?? lastAssistantText, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failed("Claude Code returned an empty answer.")
        }
        return .answer(text)
    }

    // MARK: Codex

    /// `codex exec` in the folder, writing its final message to a file. The
    /// prompt goes in on standard input (`-`).
    public static func codexArguments(for job: Job, answerFilePath: String, availableFlags: String) -> [String] {
        let sandbox = job.writes ? "workspace-write" : "read-only"
        if let sessionID = job.continuingSessionID {
            // Resume has no --cd or --sandbox; the sandbox is set through config.
            return ["exec", "resume", "--skip-git-repo-check", "-c", "sandbox_mode=\"\(sandbox)\"",
                    "--output-last-message", answerFilePath, sessionID, "-"]
        }
        var arguments = ["exec", "--skip-git-repo-check", "--color", "never", "--cd", job.folderPath]
        if availableFlags.isEmpty || availableFlags.contains("--sandbox") { arguments += ["--sandbox", sandbox] }
        arguments += ["--output-last-message", answerFilePath, "-"]
        return arguments
    }

    /// Codex prints "session id: …" in its header.
    public static func codexSessionID(fromOutput output: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"session id:\s*([0-9a-fA-F-]{36})"#),
              let match = regex.firstMatch(in: output, range: NSRange(output.startIndex..., in: output)),
              let range = Range(match.range(at: 1), in: output) else { return nil }
        return String(output[range])
    }

    // MARK: Shared

    /// True when a failed run's output says the login is missing or expired.
    /// Only call on failed runs: a real answer may mention these words.
    public static func looksLikeSignInProblem(_ output: String) -> Bool {
        let lowercased = output.lowercased()
        let phrases = ["not logged in", "not signed in", "please run /login", "codex login", "invalid api key",
                       "authentication_failed", "authentication_error", "failed to authenticate", "token has expired",
                       "token expired", "re-authenticate", "refresh token", "unauthorized"]
        if phrases.contains(where: { lowercased.contains($0) }) { return true }
        return lowercased.range(of: #"(?<![0-9a-z])401(?![0-9a-z])"#, options: .regularExpression) != nil
    }

    static func jsonObject(_ line: String) -> [String: Any]? {
        guard let data = line.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
