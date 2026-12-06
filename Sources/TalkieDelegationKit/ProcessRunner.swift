import Foundation

/// The result of running a command.
public struct ProcessResult: Sendable, Equatable {
    public let exitCode: Int32
    public let standardOutput: String
    public let standardError: String

    public init(exitCode: Int32, standardOutput: String, standardError: String) {
        self.exitCode = exitCode
        self.standardOutput = standardOutput
        self.standardError = standardError
    }
}

enum ProcessRunnerError: Error {
    case timedOut
}

/// Runs a command off the calling thread, streams standard output line by
/// line, and terminates it on timeout or task cancellation.
enum ProcessRunner {
    struct Request: Sendable {
        var executablePath: String
        var arguments: [String]
        var standardInput: Data?
        var workingDirectory: String?
        /// Run through the user's login shell so the agent sees the same PATH,
        /// config and tokens as in their terminal.
        var useLoginShell: Bool
        var environment: EnvironmentPolicy
        var timeout: TimeInterval
    }

    static func run(
        _ request: Request,
        onStandardOutputLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> ProcessResult {
        let handle = RunningProcessHandle()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ProcessResult, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        continuation.resume(returning: try runSynchronously(request, handle: handle, onStandardOutputLine: onStandardOutputLine))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            handle.terminate()
        }
    }

    private final class RunningProcessHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var isCancelled = false

        func attach(_ runningProcess: Process) {
            lock.lock(); defer { lock.unlock() }
            process = runningProcess
            if isCancelled { ProcessRunner.terminateTree(runningProcess) }
        }

        func terminate() {
            lock.lock(); defer { lock.unlock() }
            isCancelled = true
            if let process, process.isRunning { ProcessRunner.terminateTree(process) }
        }
    }

    /// Filled by a drain thread; read after the process ends, possibly while
    /// a leftover child still holds the pipe, so access is locked.
    private final class Buffer: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()
        func append(_ chunk: Data) { lock.lock(); storage.append(chunk); lock.unlock() }
        func set(_ data: Data) { lock.lock(); storage = data; lock.unlock() }
        var data: Data { lock.lock(); defer { lock.unlock() }; return storage }
    }

    /// Stops the process and anything it started (a shell, a test run).
    /// Foundation starts each child in its own process group, so signal the
    /// group; fall back to the process alone if that isn't so.
    static func terminateTree(_ process: Process) {
        let pid = process.processIdentifier
        if pid > 0, getpgid(pid) == pid {
            kill(-pid, SIGTERM)
        } else {
            process.terminate()
        }
    }

    static var userShellPath: String {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? ""
        if !shell.isEmpty, FileManager.default.isExecutableFile(atPath: shell) { return shell }
        return FileManager.default.isExecutableFile(atPath: "/bin/zsh") ? "/bin/zsh" : "/bin/sh"
    }

    private static func runSynchronously(
        _ request: Request,
        handle: RunningProcessHandle,
        onStandardOutputLine: (@Sendable (String) -> Void)?
    ) throws -> ProcessResult {
        let process = Process()
        if request.useLoginShell {
            process.executableURL = URL(fileURLWithPath: userShellPath)
            process.arguments = [
                "-lic",
                "export USER=\"${USER:-$(id -un)}\" LOGNAME=\"${LOGNAME:-$(id -un)}\"; exec \"$0\" \"$@\"",
                request.executablePath,
            ] + request.arguments
        } else {
            process.executableURL = URL(fileURLWithPath: request.executablePath)
            process.arguments = request.arguments
        }
        if let workingDirectory = request.workingDirectory { process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory) }
        process.environment = request.environment.resolved()

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        let inputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        process.standardInput = inputPipe

        // Drain both pipes concurrently so a full buffer never blocks the agent.
        let outputBuffer = Buffer()
        let errorBuffer = Buffer()
        let drainGroup = DispatchGroup()
        drainGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let reading = outputPipe.fileHandleForReading
            var pending = Data()
            while true {
                let chunk = reading.availableData
                if chunk.isEmpty { break }
                outputBuffer.append(chunk)
                guard let onStandardOutputLine else { continue }
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 0x0A) {
                    let lineData = pending[pending.startIndex..<newline]
                    pending.removeSubrange(pending.startIndex...newline)
                    if let line = String(data: lineData, encoding: .utf8), !line.isEmpty { onStandardOutputLine(line) }
                }
            }
            if let onStandardOutputLine, !pending.isEmpty, let line = String(data: pending, encoding: .utf8) {
                onStandardOutputLine(line)
            }
            drainGroup.leave()
        }
        drainGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errorBuffer.set(errorPipe.fileHandleForReading.readDataToEndOfFile())
            drainGroup.leave()
        }

        try process.run()
        handle.attach(process)
        if let standardInput = request.standardInput {
            inputPipe.fileHandleForWriting.write(standardInput)
        }
        try? inputPipe.fileHandleForWriting.close()

        let deadline = Date().addingTimeInterval(request.timeout)
        while process.isRunning {
            if Date() > deadline {
                terminateTree(process)
                _ = drainGroup.wait(timeout: .now() + 3)
                throw ProcessRunnerError.timedOut
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        // A child the agent started (a shell, a test run) can keep the pipes
        // open after the agent itself exits; don't wait on it for long.
        _ = drainGroup.wait(timeout: .now() + 3)

        return ProcessResult(
            exitCode: process.terminationStatus,
            standardOutput: String(data: outputBuffer.data, encoding: .utf8) ?? "",
            standardError: String(data: errorBuffer.data, encoding: .utf8) ?? ""
        )
    }
}

/// The environment an agent runs with.
public struct EnvironmentPolicy: Sendable, Equatable {
    /// Variables removed before launch. By default API keys are removed so the
    /// agent uses the person's plan login, never a stray key in the host's environment.
    public var removedVariables: [String]
    /// Variables added or replaced, e.g. `CLAUDE_CODE_OAUTH_TOKEN`.
    public var addedVariables: [String: String]
    /// Folders put in front of PATH, where agent CLIs and node usually live.
    public var extraPathEntries: [String]

    public init(
        removedVariables: [String] = ["ANTHROPIC_API_KEY", "OPENAI_API_KEY"],
        addedVariables: [String: String] = [:],
        extraPathEntries: [String] = EnvironmentPolicy.defaultPathEntries
    ) {
        self.removedVariables = removedVariables
        self.addedVariables = addedVariables
        self.extraPathEntries = extraPathEntries
    }

    public static var defaultPathEntries: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
    }

    func resolved(base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment = base
        environment["PATH"] = (extraPathEntries + [environment["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")
        for name in removedVariables { environment.removeValue(forKey: name) }
        environment.merge(addedVariables) { _, added in added }
        return environment
    }
}
