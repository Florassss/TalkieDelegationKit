import Foundation

/// Finds an agent CLI on this machine and reads which flags it supports.
public final class AgentLocator: @unchecked Sendable {
    public static let shared = AgentLocator()

    private let lock = NSLock()
    private var cachedPaths: [AgentKind: String] = [:]
    private var cachedHelp: [String: String] = [:]
    /// Paths you set yourself win over discovery (tests, custom installs).
    private var overrides: [AgentKind: String] = [:]

    public init() {}

    public func setExecutablePath(_ path: String?, for agent: AgentKind) {
        lock.lock(); defer { lock.unlock() }
        overrides[agent] = path
        cachedPaths[agent] = nil
    }

    /// Common install locations first, then `command -v` in the login shell.
    public func executablePath(for agent: AgentKind) -> String? {
        lock.lock()
        if let override = overrides[agent] { lock.unlock(); return override }
        if let cached = cachedPaths[agent], FileManager.default.isExecutableFile(atPath: cached) { lock.unlock(); return cached }
        lock.unlock()

        let name = agent.executableName
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var candidates = [
            "\(home)/.local/bin/\(name)",
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "\(home)/.npm-global/bin/\(name)",
            "\(home)/.bun/bin/\(name)",
        ]
        if agent == .claudeCode { candidates.insert("\(home)/.claude/local/claude", at: 1) }
        if agent == .codex {
            candidates += ["/Applications/Codex.app/Contents/Resources/codex"]
        }
        var resolved = candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
        if resolved == nil { resolved = Self.lookUpInShell(name) }

        if let resolved {
            lock.lock(); cachedPaths[agent] = resolved; lock.unlock()
        }
        return resolved
    }

    /// The CLI's `--help` text, used to pass only flags this version knows.
    func helpText(for agent: AgentKind, executablePath: String, subcommand: [String] = []) async -> String {
        let key = ([executablePath] + subcommand).joined(separator: " ")
        lock.lock()
        if let cached = cachedHelp[key] { lock.unlock(); return cached }
        lock.unlock()
        let result = try? await ProcessRunner.run(.init(
            executablePath: executablePath, arguments: subcommand + ["--help"], standardInput: nil,
            workingDirectory: nil, useLoginShell: false, environment: EnvironmentPolicy(), timeout: 15
        ))
        let help = (result?.standardOutput ?? "") + (result?.standardError ?? "")
        lock.lock(); cachedHelp[key] = help; lock.unlock()
        return help
    }

    private static func lookUpInShell(_ name: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ProcessRunner.userShellPath)
        process.arguments = ["-lc", "command -v \(name)"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let path = output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.last { $0.hasPrefix("/") }
        return path.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
    }
}
