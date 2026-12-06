import Foundation

/// When the optional reviewer runs. Off unless you turn it on.
public enum ReviewPolicy: Codable, Equatable, Sendable {
    case off
    /// After a worker job finishes with changes, a read-only reviewer checks
    /// them against the brief. Nil agent means the worker's own agent.
    case afterChanges(agent: AgentKind?)
}

public struct RunnerConfiguration: Sendable {
    public var policy: HarnessPolicy
    public var review: ReviewPolicy
    /// Past this many running jobs, starting another returns a `.manyJobs`
    /// warning. Nothing is refused.
    public var comfortableConcurrentJobs: Int
    public var environment: EnvironmentPolicy
    /// Run agents through the user's login shell (same PATH and tokens as their terminal).
    public var useLoginShell: Bool
    public var locator: AgentLocator

    public init(
        policy: HarnessPolicy = HarnessPolicy(),
        review: ReviewPolicy = .off,
        comfortableConcurrentJobs: Int = 4,
        environment: EnvironmentPolicy = EnvironmentPolicy(),
        useLoginShell: Bool = RunnerConfiguration.defaultUsesLoginShell,
        locator: AgentLocator = .shared
    ) {
        self.policy = policy
        self.review = review
        self.comfortableConcurrentJobs = comfortableConcurrentJobs
        self.environment = environment
        self.useLoginShell = useLoginShell
        self.locator = locator
    }

    public static var defaultUsesLoginShell: Bool {
        #if os(macOS)
        return true
        #else
        return false
        #endif
    }
}

/// A started job: its warnings and its event stream (steps, then `.finished`).
public struct JobHandle: Sendable {
    public let jobID: UUID
    public let warnings: [StartWarning]
    public let events: AsyncStream<JobEvent>

    /// Waits for the job to end and returns how it ended.
    public func outcome() async -> JobOutcome? {
        for await event in events {
            if case .finished(let outcome) = event { return outcome }
        }
        return nil
    }
}

/// Runs jobs, several at once. Warns (never refuses) when two writing jobs
/// share a folder or when more jobs run than a person can comfortably review.
public actor JobRunner {
    public let configuration: RunnerConfiguration

    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var writingFolders: [UUID: String] = [:]

    public init(configuration: RunnerConfiguration = RunnerConfiguration()) {
        self.configuration = configuration
    }

    public var runningJobIDs: [UUID] { Array(tasks.keys) }

    /// What `start` would warn about, without starting anything.
    public func warnings(forStarting job: Job) -> [StartWarning] {
        var warnings: [StartWarning] = []
        if job.writes, let other = writingFolders.first(where: { Self.foldersOverlap($0.value, job.folderPath) }) {
            warnings.append(.folderBusy(otherJobID: other.key, folderPath: other.value))
        }
        let runningAfterStart = tasks.count + 1
        if runningAfterStart > configuration.comfortableConcurrentJobs {
            warnings.append(.manyJobs(running: runningAfterStart, comfortable: configuration.comfortableConcurrentJobs))
        }
        if !job.isContinuation, !job.brief.warnings.isEmpty {
            warnings.append(.weakBrief(job.brief.warnings))
        }
        return warnings
    }

    /// Starts the job right away and returns its warnings and events.
    @discardableResult
    public func start(_ job: Job) -> JobHandle {
        let warnings = warnings(forStarting: job)
        let (events, continuation) = AsyncStream<JobEvent>.makeStream(bufferingPolicy: .unbounded)
        guard tasks[job.id] == nil else {
            continuation.finish()
            return JobHandle(jobID: job.id, warnings: warnings, events: events)
        }
        if job.writes { writingFolders[job.id] = job.folderPath }
        let configuration = configuration
        tasks[job.id] = Task {
            let emit: @Sendable (JobEvent) -> Void = { continuation.yield($0) }
            var outcome = await Self.execute(job, configuration: configuration, emit: emit)
            if case .afterChanges(let reviewAgent) = configuration.review, job.role == .worker,
               outcome.status == .finished, !outcome.changedFiles.isEmpty || !outcome.commits.isEmpty, !Task.isCancelled {
                emit(.reviewStarted)
                let reviewJob = Job(agent: reviewAgent ?? job.agent, brief: job.brief, folderPath: job.folderPath, role: .reviewer)
                let reviewOutcome = await Self.execute(reviewJob, configuration: configuration, workerReport: outcome.report, emit: { _ in })
                outcome.review = reviewOutcome.report
            }
            self.jobEnded(job.id)
            continuation.yield(.finished(outcome))
            continuation.finish()
        }
        return JobHandle(jobID: job.id, warnings: warnings, events: events)
    }

    /// Starts the job and waits for it to end.
    public func run(_ job: Job, onEvent: (@Sendable (JobEvent) -> Void)? = nil) async -> JobOutcome {
        let handle = start(job)
        var finalOutcome: JobOutcome?
        for await event in handle.events {
            onEvent?(event)
            if case .finished(let outcome) = event { finalOutcome = outcome }
        }
        return finalOutcome ?? JobOutcome(status: .stopped, startedAt: Date(), finishedAt: Date())
    }

    /// Stops the job's agent; its stream ends with a `.stopped` outcome.
    public func stop(_ jobID: UUID) {
        tasks[jobID]?.cancel()
    }

    public func stopAll() {
        for task in tasks.values { task.cancel() }
    }

    private func jobEnded(_ jobID: UUID) {
        tasks[jobID] = nil
        writingFolders[jobID] = nil
    }

    /// Same folder, or one inside the other.
    public static func foldersOverlap(_ first: String, _ second: String) -> Bool {
        let a = URL(fileURLWithPath: first).standardizedFileURL.path
        let b = URL(fileURLWithPath: second).standardizedFileURL.path
        return a == b || a.hasPrefix(b.hasSuffix("/") ? b : b + "/") || b.hasPrefix(a.hasSuffix("/") ? a : a + "/")
    }

    // MARK: Running one job

    static func execute(
        _ job: Job,
        configuration: RunnerConfiguration,
        workerReport: Report? = nil,
        emit: @escaping @Sendable (JobEvent) -> Void
    ) async -> JobOutcome {
        let startedAt = Date()
        func ended(_ status: JobStatus, report: Report? = nil, failure: FailureReason? = nil,
                   sessionID: String? = nil, files: [String] = [], commits: [JobCommit] = []) -> JobOutcome {
            JobOutcome(status: status, report: report, failureReason: failure, sessionID: sessionID,
                       changedFiles: files, commits: commits, startedAt: startedAt, finishedAt: Date())
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: job.folderPath, isDirectory: &isDirectory), isDirectory.boolValue else {
            return ended(.failed, failure: .folderMissing(job.folderPath))
        }
        guard let executable = configuration.locator.executablePath(for: job.agent) else {
            return ended(.failed, failure: .agentNotInstalled(job.agent))
        }
        let before = job.writes ? GitTracker.snapshot(folderPath: job.folderPath) : GitTracker.Snapshot(head: nil, dirtyPaths: [])
        let prompt = Data(AgentCommands.prompt(for: job, policy: configuration.policy, workerReport: workerReport).utf8)
                let timeout = configuration.policy.timeout

        var answerText: String?
        var sessionID: String?
        var reportedPaths: [String] = []
        var failure: FailureReason?

        do {
            switch job.agent {
            case .claudeCode:
                let help = await configuration.locator.helpText(for: .claudeCode, executablePath: executable)
                let arguments = AgentCommands.claudeArguments(for: job, policy: configuration.policy, availableFlags: help)
                let sessionReporter = SessionReporter(emit: emit)
                let result = try await ProcessRunner.run(.init(
                    executablePath: executable, arguments: arguments, standardInput: prompt, workingDirectory: job.folderPath,
                    useLoginShell: configuration.useLoginShell, environment: configuration.environment, timeout: timeout
                )) { line in
                    if let step = AgentCommands.claudeProgressStep(fromStreamLine: line) { emit(.step(step)) }
                    if line.contains("\"session_id\""), let id = AgentCommands.claudeSessionID(fromStreamOutput: line) {
                        sessionReporter.report(id)
                    }
                }
                sessionID = AgentCommands.claudeSessionID(fromStreamOutput: result.standardOutput)
                reportedPaths = AgentCommands.claudeWrittenPaths(fromStreamOutput: result.standardOutput)
                if Task.isCancelled { break }
                switch AgentCommands.claudeAnswer(from: result) {
                case .answer(let text): answerText = text
                case .notSignedIn: failure = .notSignedIn(.claudeCode)
                case .failed(let detail): failure = .agentError(detail)
                }

            case .codex:
                let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("delegationkit-\(job.id.uuidString)")
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: scratch) }
                let answerFile = scratch.appendingPathComponent("answer.txt")
                let help = job.isContinuation ? "" : await configuration.locator.helpText(for: .codex, executablePath: executable, subcommand: ["exec"])
                let arguments = AgentCommands.codexArguments(for: job, answerFilePath: answerFile.path, availableFlags: help)
                emit(.step("Working in \(job.folderName)"))
                let result = try await ProcessRunner.run(.init(
                    executablePath: executable, arguments: arguments, standardInput: prompt, workingDirectory: job.folderPath,
                    useLoginShell: configuration.useLoginShell, environment: configuration.environment, timeout: timeout
                ))
                let combined = result.standardOutput + "\n" + result.standardError
                sessionID = AgentCommands.codexSessionID(fromOutput: combined) ?? job.continuingSessionID
                if let sessionID { emit(.session(sessionID)) }
                if Task.isCancelled { break }
                let finalMessage = (try? String(contentsOf: answerFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
                if result.exitCode == 0, let finalMessage, !finalMessage.isEmpty {
                    answerText = finalMessage
                } else if AgentCommands.looksLikeSignInProblem(combined) {
                    failure = .notSignedIn(.codex)
                } else {
                    failure = .agentError("Codex stopped with exit code \(result.exitCode). "
                        + String(result.standardError.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300)))
                }
            }
        } catch is CancellationError {
            // Reported as stopped below.
        } catch ProcessRunnerError.timedOut {
            failure = .timedOut(timeout)
        } catch {
            if !Task.isCancelled { failure = .agentError(error.localizedDescription) }
        }

        var files: [String] = []
        var commits: [JobCommit] = []
        if job.writes {
            let changes = GitTracker.changes(since: before, folderPath: job.folderPath)
            files = reportedPaths.map { GitTracker.relativePath($0, folderPath: job.folderPath) } + changes.files
            var seen = Set<String>()
            files = files.filter { seen.insert($0).inserted }
            commits = changes.commits
        }

        if Task.isCancelled { return ended(.stopped, sessionID: sessionID, files: files, commits: commits) }
        if let failure { return ended(.failed, failure: failure, sessionID: sessionID, files: files, commits: commits) }
        let report = Report.parse(answerText ?? "")
        return ended(report.isWaitingOnPerson ? .needsYou : .finished, report: report, sessionID: sessionID, files: files, commits: commits)
    }

    /// Emits the session ID once, the first time it appears.
    private final class SessionReporter: @unchecked Sendable {
        private let lock = NSLock()
        private var reported = false
        private let emit: @Sendable (JobEvent) -> Void

        init(emit: @escaping @Sendable (JobEvent) -> Void) { self.emit = emit }

        func report(_ id: String) {
            lock.lock()
            let first = !reported
            reported = true
            lock.unlock()
            if first { emit(.session(id)) }
        }
    }
}
