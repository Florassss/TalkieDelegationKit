import XCTest
@testable import TalkieDelegationKit

/// Runs the real runner against a fake `claude` script, in a scratch git repo.
final class JobRunnerTests: XCTestCase {
    var scratch: URL!
    var repo: URL!
    var locator: AgentLocator!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("dk-tests-\(UUID().uuidString)")
        repo = scratch.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try shell("git init -q && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m init", in: repo)
        locator = AgentLocator()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    /// A fake Claude Code: prints stream-json, optionally writes and commits a file, then the final report.
    func installFakeClaude(finalMessage: String, writesFile: Bool = true, sleepSeconds: Int = 0) throws {
        let escaped = finalMessage
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        let script = """
            #!/bin/sh
            if [ "$1" = "--help" ]; then echo "--permission-mode --allowedTools --fork-session"; exit 0; fi
            cat > "$PWD/../prompt.txt"
            echo "$@" > "$PWD/../args.txt"
            echo '{"type":"system","subtype":"init","session_id":"11111111-2222-3333-4444-555555555555"}'
            echo '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Write","input":{"file_path":"'"$PWD"'/hello.txt"}}]}}'
            \(writesFile ? "echo hi > hello.txt && git add hello.txt && git -c user.email=t@t -c user.name=t commit -q -m 'Add hello'" : "")
            sleep \(sleepSeconds)
            printf '%s\\n' '{"type":"result","result":"\(escaped)","is_error":false}'
            """
        let path = scratch.appendingPathComponent("claude").path
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        locator.setExecutablePath(path, for: .claudeCode)
    }

    func makeRunner(review: ReviewPolicy = .off) -> JobRunner {
        JobRunner(configuration: RunnerConfiguration(policy: HarnessPolicy(hostDescription: "tests"), review: review,
                                                     useLoginShell: false, locator: locator))
    }

    func testFinishedJobReportsFilesCommitsAndSession() async throws {
        try installFakeClaude(finalMessage: "Outcome: added hello\nChanged: hello.txt\nChecked: looked\nNeeds you: nothing\nNoticed: nothing")
        let job = Job(agent: .claudeCode, brief: Brief(title: "Hello", intent: "Add hello", doneWhen: ["file exists"]), folderPath: repo.path)
        let collector = EventCollector()
        let outcome = await makeRunner().run(job) { collector.add($0) }

        XCTAssertEqual(outcome.status, .finished)
        XCTAssertEqual(outcome.report?.outcome, "added hello")
        XCTAssertEqual(outcome.sessionID, "11111111-2222-3333-4444-555555555555")
        XCTAssertEqual(outcome.changedFiles, ["hello.txt"])
        XCTAssertEqual(outcome.commits.map(\.subject), ["Add hello"])
        XCTAssertTrue(collector.events.contains(.step("Writing hello.txt")))
        XCTAssertTrue(collector.events.contains(.session("11111111-2222-3333-4444-555555555555")))

        let prompt = try String(contentsOf: scratch.appendingPathComponent("prompt.txt"), encoding: .utf8)
        XCTAssertTrue(prompt.contains("Goal: Add hello"))
        let args = try String(contentsOf: scratch.appendingPathComponent("args.txt"), encoding: .utf8)
        XCTAssertTrue(args.contains("acceptEdits"))
    }

    func testNeedsYouStatus() async throws {
        try installFakeClaude(finalMessage: "Outcome: half done\nNeeds you: Drop the v1 API?", writesFile: false)
        let job = Job(agent: .claudeCode, brief: Brief(title: "t", intent: "i", doneWhen: ["d"]), folderPath: repo.path)
        let outcome = await makeRunner().run(job)
        XCTAssertEqual(outcome.status, .needsYou)
        XCTAssertEqual(outcome.report?.needsYou, "Drop the v1 API?")
    }

    func testFolderBusyAndWeakBriefWarnings() async throws {
        try installFakeClaude(finalMessage: "Outcome: ok", writesFile: false, sleepSeconds: 2)
        let runner = makeRunner()
        let first = await runner.start(Job(agent: .claudeCode, brief: Brief(title: "a", intent: "a", doneWhen: ["x"]), folderPath: repo.path))
        XCTAssertTrue(first.warnings.isEmpty)
        let second = await runner.start(Job(agent: .claudeCode, brief: Brief(title: "b", intent: "b"), folderPath: repo.path + "/sub"))
        XCTAssertTrue(second.warnings.contains(.folderBusy(otherJobID: first.jobID, folderPath: repo.path)))
        XCTAssertTrue(second.warnings.contains { if case .weakBrief = $0 { return true } else { return false } })
        _ = await first.outcome()
        _ = await second.outcome()
        let idle = await runner.runningJobIDs
        XCTAssertTrue(idle.isEmpty)
    }

    func testManyJobsWarning() async throws {
        try installFakeClaude(finalMessage: "Outcome: ok", writesFile: false, sleepSeconds: 2)
        let runner = JobRunner(configuration: RunnerConfiguration(comfortableConcurrentJobs: 1, useLoginShell: false, locator: locator))
        let brief = Brief(title: "a", intent: "a", doneWhen: ["x"])
        let first = await runner.start(Job(agent: .claudeCode, brief: brief, folderPath: repo.path))
        let second = await runner.start(Job(agent: .claudeCode, brief: brief, folderPath: repo.path, role: .reviewer))
        XCTAssertEqual(second.warnings, [.manyJobs(running: 2, comfortable: 1)])
        await runner.stopAll()
        _ = await first.outcome()
        _ = await second.outcome()
    }

    func testStopEndsWithStopped() async throws {
        try installFakeClaude(finalMessage: "Outcome: ok", writesFile: false, sleepSeconds: 20)
        let runner = makeRunner()
        let handle = await runner.start(Job(agent: .claudeCode, brief: Brief(title: "a", intent: "a"), folderPath: repo.path))
        try await Task.sleep(nanoseconds: 300_000_000)
        await runner.stop(handle.jobID)
        let outcome = await handle.outcome()
        XCTAssertEqual(outcome?.status, .stopped)
    }

    func testReviewerRunsAfterChangesWhenEnabled() async throws {
        try installFakeClaude(finalMessage: "Outcome: looks right\nNeeds you: nothing")
        let job = Job(agent: .claudeCode, brief: Brief(title: "Hello", intent: "Add hello", doneWhen: ["x"]), folderPath: repo.path)
        let collector = EventCollector()
        let outcome = await makeRunner(review: .afterChanges(agent: nil)).run(job) { collector.add($0) }
        XCTAssertEqual(outcome.review?.outcome, "looks right")
        XCTAssertTrue(collector.events.contains(.reviewStarted))
        // The reviewer ran last: read-only flags and the reviewer prompt.
        let args = try String(contentsOf: scratch.appendingPathComponent("args.txt"), encoding: .utf8)
        XCTAssertFalse(args.contains("acceptEdits"))
        let prompt = try String(contentsOf: scratch.appendingPathComponent("prompt.txt"), encoding: .utf8)
        XCTAssertTrue(prompt.contains("You are a reviewer"))
    }

    func testMissingFolderAndAgent() async {
        let runner = makeRunner()
        let missing = await runner.run(Job(agent: .claudeCode, brief: Brief(title: "a", intent: "a"), folderPath: "/no/such/folder"))
        XCTAssertEqual(missing.failureReason, .folderMissing("/no/such/folder"))
        locator.setExecutablePath("/no/such/codex", for: .codex)
        let broken = await runner.run(Job(agent: .codex, brief: Brief(title: "a", intent: "a"), folderPath: repo.path))
        XCTAssertEqual(broken.status, .failed)
    }

    private func shell(_ command: String, in folder: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = folder
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, command)
    }
}

final class EventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [JobEvent] = []
    func add(_ event: JobEvent) { lock.lock(); stored.append(event); lock.unlock() }
    var events: [JobEvent] { lock.lock(); defer { lock.unlock() }; return stored }
}
