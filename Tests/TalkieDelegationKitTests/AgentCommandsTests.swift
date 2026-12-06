import XCTest
@testable import TalkieDelegationKit

final class AgentCommandsTests: XCTestCase {
    let brief = Brief(title: "t", intent: "do it", doneWhen: ["done"])
    let allFlags = "--permission-mode --allowedTools --disallowedTools --fork-session --sandbox"

    func testClaudeWorkerArguments() {
        let job = Job(agent: .claudeCode, brief: brief, folderPath: "/tmp")
        let arguments = AgentCommands.claudeArguments(for: job, policy: HarnessPolicy(), availableFlags: allFlags)
        XCTAssertEqual(arguments, ["-p", "--output-format", "stream-json", "--verbose",
                                   "--permission-mode", "acceptEdits",
                                   "--allowedTools", AgentCommands.claudeCommitCommands.joined(separator: ",")])
    }

    func testClaudeWithoutCommitsAllowsNoShell() {
        let job = Job(agent: .claudeCode, brief: brief, folderPath: "/tmp")
        let arguments = AgentCommands.claudeArguments(for: job, policy: HarnessPolicy(allowsCommits: false), availableFlags: allFlags)
        XCTAssertFalse(arguments.contains("--allowedTools"))
    }

    func testClaudeReviewerCannotEdit() {
        let job = Job(agent: .claudeCode, brief: brief, folderPath: "/tmp", role: .reviewer)
        let arguments = AgentCommands.claudeArguments(for: job, policy: HarnessPolicy(), availableFlags: allFlags)
        XCTAssertTrue(arguments.contains("Edit,Write,NotebookEdit,MultiEdit"))
        XCTAssertFalse(arguments.contains("acceptEdits"))
        XCTAssertFalse(arguments.joined().contains("git commit"))
    }

    func testClaudeContinuationForks() {
        let job = Job(agent: .claudeCode, brief: brief, folderPath: "/tmp", continuingSessionID: "abc", message: "Keep the old API")
        let arguments = AgentCommands.claudeArguments(for: job, policy: HarnessPolicy(), availableFlags: allFlags)
        XCTAssertEqual(Array(arguments.suffix(3)), ["--resume", "abc", "--fork-session"])
        let prompt = AgentCommands.prompt(for: job, policy: HarnessPolicy())
        XCTAssertTrue(prompt.hasSuffix("Keep the old API"))
    }

    func testOldClaudeSkipsUnknownFlags() {
        let job = Job(agent: .claudeCode, brief: brief, folderPath: "/tmp", continuingSessionID: "abc", message: "m")
        let arguments = AgentCommands.claudeArguments(for: job, policy: HarnessPolicy(), availableFlags: "--resume only")
        XCTAssertEqual(arguments, ["-p", "--output-format", "stream-json", "--verbose", "--resume", "abc"])
    }

    func testCodexArguments() {
        let job = Job(agent: .codex, brief: brief, folderPath: "/work")
        XCTAssertEqual(AgentCommands.codexArguments(for: job, answerFilePath: "/a.txt", availableFlags: allFlags),
                       ["exec", "--skip-git-repo-check", "--color", "never", "--cd", "/work",
                        "--sandbox", "workspace-write", "--output-last-message", "/a.txt", "-"])
        let review = Job(agent: .codex, brief: brief, folderPath: "/work", role: .reviewer)
        XCTAssertTrue(AgentCommands.codexArguments(for: review, answerFilePath: "/a.txt", availableFlags: allFlags).contains("read-only"))
        let resume = Job(agent: .codex, brief: brief, folderPath: "/work", continuingSessionID: "s1", message: "m")
        XCTAssertEqual(AgentCommands.codexArguments(for: resume, answerFilePath: "/a.txt", availableFlags: ""),
                       ["exec", "resume", "--skip-git-repo-check", "-c", "sandbox_mode=\"workspace-write\"",
                        "--output-last-message", "/a.txt", "s1", "-"])
    }

    func testPromptCarriesRulesBriefAndReportFormat() {
        let job = Job(agent: .claudeCode, brief: Brief(title: "t", intent: "do it", owns: ["src/"]), folderPath: "/tmp")
        let prompt = AgentCommands.prompt(for: job, policy: HarnessPolicy(hostDescription: "Talkie"))
        XCTAssertTrue(prompt.contains("started from Talkie"))
        XCTAssertTrue(prompt.contains("Owns: src/"))
        XCTAssertTrue(prompt.contains("Needs you:"))
        XCTAssertTrue(prompt.contains("never `git add -A`"))
    }

    func testSessionIDs() {
        let stream = #"{"type":"system","subtype":"init","session_id":"11111111-2222-3333-4444-555555555555"}"#
        XCTAssertEqual(AgentCommands.claudeSessionID(fromStreamOutput: stream), "11111111-2222-3333-4444-555555555555")
        XCTAssertEqual(AgentCommands.codexSessionID(fromOutput: "model: x\nsession id: 0199a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b\n"),
                       "0199a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b")
    }

    func testProgressStepsAndWrittenPaths() {
        let edit = #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Edit","input":{"file_path":"/w/src/a.ts"}}]}}"#
        XCTAssertEqual(AgentCommands.claudeProgressStep(fromStreamLine: edit), "Editing a.ts")
        XCTAssertEqual(AgentCommands.claudeWrittenPaths(fromStreamOutput: edit + "\n" + edit), ["/w/src/a.ts"])
        XCTAssertNil(AgentCommands.claudeProgressStep(fromStreamLine: #"{"type":"user"}"#))
    }

    func testClaudeAnswer() {
        let ok = ProcessResult(exitCode: 0, standardOutput: #"{"type":"result","result":"Outcome: done","is_error":false}"#, standardError: "")
        XCTAssertEqual(AgentCommands.claudeAnswer(from: ok), .answer("Outcome: done"))
        let signedOut = ProcessResult(exitCode: 1, standardOutput: "", standardError: "Not logged in. Please run /login")
        XCTAssertEqual(AgentCommands.claudeAnswer(from: signedOut), .notSignedIn)
        let broken = ProcessResult(exitCode: 1, standardOutput: "", standardError: "boom")
        XCTAssertEqual(AgentCommands.claudeAnswer(from: broken), .failed("boom"))
    }

    func testFolderOverlap() {
        XCTAssertTrue(JobRunner.foldersOverlap("/a/b", "/a/b/"))
        XCTAssertTrue(JobRunner.foldersOverlap("/a/b", "/a/b/c"))
        XCTAssertTrue(JobRunner.foldersOverlap("/a/b/c", "/a/b"))
        XCTAssertFalse(JobRunner.foldersOverlap("/a/b", "/a/bc"))
    }

    func testEnvironmentRemovesAPIKeys() {
        let resolved = EnvironmentPolicy(addedVariables: ["X": "1"], extraPathEntries: ["/extra"])
            .resolved(base: ["ANTHROPIC_API_KEY": "k", "PATH": "/usr/bin"])
        XCTAssertNil(resolved["ANTHROPIC_API_KEY"])
        XCTAssertEqual(resolved["X"], "1")
        XCTAssertEqual(resolved["PATH"], "/extra:/usr/bin")
    }
}
