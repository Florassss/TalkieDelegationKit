import Foundation

/// Which coding agent runs the job.
public enum AgentKind: String, Codable, CaseIterable, Sendable {
    case claudeCode = "claude"
    case codex

    public var displayName: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        }
    }

    public var executableName: String {
        switch self {
        case .claudeCode: return "claude"
        case .codex: return "codex"
        }
    }
}

/// Where a job is in its life.
public enum JobStatus: String, Codable, Sendable {
    case running
    /// Ended with its work done.
    case finished
    /// Ended on a question or decision only a person can make (the report's
    /// "Needs you"). Send the answer with `Job.continuing(...)` to pick it up.
    case needsYou = "needs_you"
    case failed
    /// Stopped on request.
    case stopped
    /// The host quit while it was running. The runner never sets this; hosts
    /// that save jobs use it when they load one that was still running.
    case interrupted

    public var isActive: Bool { self == .running }

    public var displayName: String {
        switch self {
        case .running: return "Working"
        case .finished: return "Done"
        case .needsYou: return "Needs you"
        case .failed: return "Failed"
        case .stopped: return "Stopped"
        case .interrupted: return "Interrupted"
        }
    }
}

/// One piece of delegated work: a brief, an agent, and a folder.
public struct Job: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let agent: AgentKind
    public let brief: Brief
    /// The project folder the agent works in.
    public let folderPath: String
    /// Set to pick up an existing agent session (Claude Code forks it, Codex resumes it).
    public let continuingSessionID: String?
    /// For a continuation: the message sent into the session instead of the full brief.
    public let message: String?
    /// The kind of job. Reviews never edit files.
    public let role: Role

    public enum Role: String, Codable, Sendable {
        case worker
        case reviewer
    }

    public init(
        id: UUID = UUID(),
        agent: AgentKind,
        brief: Brief,
        folderPath: String,
        continuingSessionID: String? = nil,
        message: String? = nil,
        role: Role = .worker
    ) {
        self.id = id
        self.agent = agent
        self.brief = brief
        self.folderPath = folderPath
        self.continuingSessionID = continuingSessionID
        self.message = message
        self.role = role
    }

    /// A follow-up into the session a finished or waiting job left behind,
    /// e.g. your answer to its "Needs you".
    public static func continuing(
        _ previous: Job,
        sessionID: String,
        message: String,
        agent: AgentKind? = nil
    ) -> Job {
        Job(agent: agent ?? previous.agent, brief: previous.brief, folderPath: previous.folderPath,
            continuingSessionID: sessionID, message: message, role: previous.role)
    }

    public var isContinuation: Bool { continuingSessionID != nil }

    /// Whether the job may write in its folder.
    public var writes: Bool { role == .worker }

    public var folderName: String { URL(fileURLWithPath: folderPath).lastPathComponent }
}

/// A commit a job added.
public struct JobCommit: Codable, Equatable, Sendable {
    public let hash: String
    public let subject: String

    public init(hash: String, subject: String) {
        self.hash = hash
        self.subject = subject
    }
}

/// How a job ended.
public struct JobOutcome: Codable, Equatable, Sendable {
    public var status: JobStatus
    /// The parsed report, when the agent sent a final message.
    public var report: Report?
    /// Why it failed, in plain words.
    public var failureReason: FailureReason?
    /// The agent's session, to resume or continue it.
    public var sessionID: String?
    /// Folder-relative paths the job changed (reported by the agent or seen by git).
    public var changedFiles: [String]
    /// Commits the job added, newest first.
    public var commits: [JobCommit]
    /// The optional reviewer's verdict, when review was on and ran.
    public var review: Report?
    public var startedAt: Date
    public var finishedAt: Date

    public init(status: JobStatus, report: Report? = nil, failureReason: FailureReason? = nil,
                sessionID: String? = nil, changedFiles: [String] = [], commits: [JobCommit] = [],
                review: Report? = nil, startedAt: Date, finishedAt: Date) {
        self.status = status
        self.report = report
        self.failureReason = failureReason
        self.sessionID = sessionID
        self.changedFiles = changedFiles
        self.commits = commits
        self.review = review
        self.startedAt = startedAt
        self.finishedAt = finishedAt
    }
}

/// Why a job failed.
public enum FailureReason: Codable, Equatable, Sendable, CustomStringConvertible {
    case folderMissing(String)
    case agentNotInstalled(AgentKind)
    case notSignedIn(AgentKind)
    case timedOut(TimeInterval)
    case agentError(String)

    public var description: String {
        switch self {
        case .folderMissing(let path): return "The project folder doesn't exist: \(path)"
        case .agentNotInstalled(let agent): return "\(agent.displayName) isn't installed."
        case .notSignedIn(let agent): return "\(agent.displayName) isn't signed in. Run `\(agent.executableName)` once in a terminal to sign in."
        case .timedOut(let seconds): return "It ran for over \(Int(seconds / 60)) minutes, so it was stopped."
        case .agentError(let detail): return detail
        }
    }
}

/// Something the runner tells you while a job runs.
public enum JobEvent: Sendable, Equatable {
    /// A short step, e.g. "Reading routes.ts".
    case step(String)
    /// The agent reported its session ID.
    case session(String)
    /// The optional reviewer started on this job's work.
    case reviewStarted
    /// The job ended. Always the last event.
    case finished(JobOutcome)
}

/// Advisory warnings when starting a job. The runner never refuses to start.
public enum StartWarning: Equatable, Sendable, CustomStringConvertible {
    /// Another writing job is already working in this folder (or one inside or around it).
    case folderBusy(otherJobID: UUID, folderPath: String)
    /// More jobs are running than a person can comfortably review.
    case manyJobs(running: Int, comfortable: Int)
    /// The brief is missing something; see `Brief.warnings`.
    case weakBrief([String])

    public var description: String {
        switch self {
        case .folderBusy(_, let folderPath):
            return "Another job is already writing in \(URL(fileURLWithPath: folderPath).lastPathComponent). Two agents editing one folder can undo each other's work."
        case .manyJobs(let running, let comfortable):
            return "\(running) jobs are running, more than the \(comfortable) you can comfortably review."
        case .weakBrief(let problems):
            return problems.joined(separator: " ")
        }
    }
}
