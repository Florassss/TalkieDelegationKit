import Foundation

/// Works out what a job changed, by comparing git before and after.
enum GitTracker {
    struct Snapshot: Sendable {
        let head: String?
        let dirtyPaths: Set<String>
    }

    static func snapshot(folderPath: String) -> Snapshot {
        guard let head = git(["rev-parse", "HEAD"], in: folderPath)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !head.isEmpty else { return Snapshot(head: nil, dirtyPaths: []) }
        return Snapshot(head: head, dirtyPaths: dirtyPaths(in: folderPath))
    }

    /// Files and commits since `before`. Files that were already dirty at the
    /// start are left out of the uncommitted set, since git can't say who changed them.
    static func changes(since before: Snapshot, folderPath: String) -> (files: [String], commits: [JobCommit]) {
        guard let start = before.head else { return ([], []) }
        var files: [String] = []
        let committed = git(["diff", "--name-only", "\(start)..HEAD"], in: folderPath) ?? ""
        files += committed.split(separator: "\n").map(String.init)
        files += dirtyPaths(in: folderPath).subtracting(before.dirtyPaths).sorted()
        let log = git(["log", "--format=%h%x09%s", "\(start)..HEAD"], in: folderPath) ?? ""
        let commits = log.split(separator: "\n").compactMap { line -> JobCommit? in
            let pieces = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard pieces.count == 2 else { return nil }
            return JobCommit(hash: pieces[0], subject: pieces[1])
        }
        var seen = Set<String>()
        return (files.filter { seen.insert($0).inserted }, commits)
    }

    static func dirtyPaths(in folderPath: String) -> Set<String> {
        let status = git(["status", "--porcelain", "--untracked-files=all"], in: folderPath) ?? ""
        return Set(status.split(separator: "\n").compactMap { line in
            guard line.count > 3 else { return nil }
            let path = String(line.dropFirst(3))
            if let arrow = path.range(of: " -> ") { return String(path[arrow.upperBound...]) }
            return path
        })
    }

    /// Folder-relative form of a path an agent reported.
    static func relativePath(_ path: String, folderPath: String) -> String {
        let folder = URL(fileURLWithPath: folderPath).standardizedFileURL.path
        let full = path.hasPrefix("/") ? URL(fileURLWithPath: path).standardizedFileURL.path : path
        if full.hasPrefix(folder + "/") { return String(full.dropFirst(folder.count + 1)) }
        return full
    }

    private static func git(_ arguments: [String], in folderPath: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", folderPath] + arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
