import TalkieDelegationKit
import Foundation

// `delegate`: run one coding-agent job from a brief and print its report.
// Progress goes to standard error; the result goes to standard output.
// Exit codes: 0 done, 2 needs you, 1 failed, 130 stopped.

let version = "0.1.1"

let usage = """
    delegate \(version): hand a brief to Claude Code or Codex and get a structured report back.

    USAGE
      delegate run [options]          Run a job and print its report
      delegate template               Print an example brief (JSON)
      delegate parse-report [file]    Parse an agent's final message (stdin if no file) into report JSON
      delegate version

    RUN OPTIONS
      --agent claude|codex            Default: claude
      --folder PATH                   Project folder. Default: current folder
      --brief FILE                    Brief as JSON ("-" reads stdin). Flags below override its fields
      --title TEXT  --goal TEXT  --context TEXT
      --done-when TEXT                Repeatable
      --owns PATH                     Repeatable
      --must-not TEXT                 Repeatable
      --continue SESSION_ID           Pick up an agent session (e.g. to answer its "Needs you")
      --message TEXT                  What to send into that session
      --review [claude|codex]         Run the optional read-only reviewer after a job with changes
      --no-commit                     Don't let the agent commit
      --host TEXT                     Who the agent is told started it. Default: "a delegate command"
      --timeout MINUTES               Default: 60
      --json                          Print the full outcome as JSON instead of text
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("delegate: " + message + "\n").utf8))
    exit(1)
}

func printError(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

func readInput(_ path: String) -> Data {
    if path == "-" { return FileHandle.standardInput.readDataToEndOfFile() }
    guard let data = FileManager.default.contents(atPath: path) else { fail("can't read \(path)") }
    return data
}

let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    return encoder
}()

func printJSON<T: Encodable>(_ value: T) {
    guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else { fail("couldn't encode JSON") }
    print(text)
}

struct Options {
    var values: [String: [String]] = [:]
    var flags: Set<String> = []

    static let valueOptions: Set<String> = ["--agent", "--folder", "--brief", "--title", "--goal", "--context", "--done-when",
                                            "--owns", "--must-not", "--continue", "--message", "--host", "--timeout"]
    static let flagOptions: Set<String> = ["--no-commit", "--json"]

    init(_ arguments: ArraySlice<String>) {
        var remaining = Array(arguments)
        while !remaining.isEmpty {
            let argument = remaining.removeFirst()
            if argument == "--review" {
                flags.insert(argument)
                if let next = remaining.first, AgentKind(rawValue: next) != nil {
                    values[argument, default: []].append(remaining.removeFirst())
                }
            } else if Self.flagOptions.contains(argument) {
                flags.insert(argument)
            } else if Self.valueOptions.contains(argument) {
                guard !remaining.isEmpty else { fail("\(argument) needs a value") }
                values[argument, default: []].append(remaining.removeFirst())
            } else {
                fail("unknown option \(argument)\n\n\(usage)")
            }
        }
    }

    func value(_ name: String) -> String? { values[name]?.last }
    func list(_ name: String) -> [String] { values[name] ?? [] }
}

func describe(_ outcome: JobOutcome, job: Job) -> String {
    var lines = ["\(outcome.status.displayName.uppercased()) · \(job.brief.title) · \(job.agent.displayName) in \(job.folderName)"]
    if let failure = outcome.failureReason { lines.append("Why: \(failure)") }
    if let report = outcome.report {
        if let needsYou = report.needsYou { lines.append("Needs you: \(needsYou)") }
        if let outcomeText = report.outcome { lines.append("Outcome: \(outcomeText)") }
        if let changed = report.changed { lines.append("Changed: \(changed)") }
        if let checked = report.checked { lines.append("Checked: \(checked)") }
        if let noticed = report.noticed { lines.append("Noticed: \(noticed)") }
    }
    if !outcome.changedFiles.isEmpty { lines.append("Files: " + outcome.changedFiles.joined(separator: ", ")) }
    for commit in outcome.commits { lines.append("Commit: \(commit.hash) \(commit.subject)") }
    if let review = outcome.review {
        lines.append("Review: " + (review.outcome ?? "no verdict"))
        if let blocker = review.needsYou { lines.append("Review needs you: \(blocker)") }
    }
    if let sessionID = outcome.sessionID { lines.append("Session: \(sessionID)") }
    return lines.joined(separator: "\n")
}

func runCommand(_ options: Options) async -> Int32 {
    var brief = Brief(title: "", intent: "")
    if let briefPath = options.value("--brief") {
        let data = readInput(briefPath)
        if let decoded = try? JSONDecoder().decode(Brief.self, from: data) {
            brief = decoded
        } else if let text = String(data: data, encoding: .utf8) {
            brief = Brief.parse(text)
        }
    }
    if let title = options.value("--title") { brief.title = title }
    if let goal = options.value("--goal") { brief.intent = goal }
    if let context = options.value("--context") { brief.context = context }
    brief.doneWhen += options.list("--done-when")
    brief.owns += options.list("--owns")
    brief.mustNot += options.list("--must-not")
    if brief.title.isEmpty { brief.title = String(brief.intent.prefix(60)) }

    let agentName = options.value("--agent") ?? "claude"
    guard let agent = AgentKind(rawValue: agentName) else { fail("--agent must be claude or codex") }
    let folder = URL(fileURLWithPath: options.value("--folder") ?? FileManager.default.currentDirectoryPath).standardizedFileURL.path

    let continuing = options.value("--continue")
    if continuing == nil, brief.intent.isEmpty { fail("give a brief with --brief or --goal") }
    if continuing != nil, options.value("--message") == nil { fail("--continue needs --message") }

    var policy = HarnessPolicy(hostDescription: options.value("--host") ?? "a delegate command",
                               allowsCommits: !options.flags.contains("--no-commit"))
    if let minutes = options.value("--timeout").flatMap(Double.init) { policy.timeout = minutes * 60 }
    let review: ReviewPolicy = options.flags.contains("--review")
        ? .afterChanges(agent: options.value("--review").flatMap(AgentKind.init(rawValue:)))
        : .off

    let job = Job(agent: agent, brief: brief, folderPath: folder, continuingSessionID: continuing, message: options.value("--message"))
    let runner = JobRunner(configuration: RunnerConfiguration(policy: policy, review: review))

    signal(SIGINT, SIG_IGN)
    let interruptSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    interruptSource.setEventHandler { Task { await runner.stop(job.id) } }
    interruptSource.resume()

    let handle = await runner.start(job)
    for warning in handle.warnings { printError("warning: \(warning)") }
    printError("Started \(agent.displayName) in \(job.folderName): \(brief.title)")
    var finalOutcome: JobOutcome?
    for await event in handle.events {
        switch event {
        case .step(let step): printError("  · \(step)")
        case .session(let id): printError("  session \(id)")
        case .reviewStarted: printError("Reviewing the changes…")
        case .finished(let outcome): finalOutcome = outcome
        }
    }
    guard let outcome = finalOutcome else { return 130 }
    if options.flags.contains("--json") {
        struct Output: Encodable { let job: Job; let outcome: JobOutcome }
        printJSON(Output(job: job, outcome: outcome))
    } else {
        print(describe(outcome, job: job))
    }
    switch outcome.status {
    case .finished: return 0
    case .needsYou: return 2
    case .stopped, .interrupted: return 130
    case .failed, .running: return 1
    }
}

let arguments = CommandLine.arguments
switch arguments.dropFirst().first {
case "run":
    let options = Options(arguments.dropFirst(2))
    let code = await runCommand(options)
    exit(code)
case "template":
    printJSON(Brief(
        title: "Fix login redirect",
        intent: "After signing in, people land on the page they came from instead of the home page.",
        doneWhen: ["Signing in from /settings returns to /settings", "Existing auth tests pass"],
        owns: ["src/auth/"],
        mustNot: ["Change the session cookie format"],
        context: "Reported in issue #42."
    ))
case "parse-report":
    let path = arguments.count > 2 ? arguments[2] : "-"
    let text = String(data: readInput(path), encoding: .utf8) ?? ""
    printJSON(Report.parse(text))
case "version", "--version":
    print(version)
case nil, "help", "--help", "-h":
    print(usage)
default:
    fail("unknown command \(arguments[1])\n\n\(usage)")
}
