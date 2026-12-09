# TalkieDelegationKit

Hand a brief to Claude Code or Codex, let it work headlessly in a folder, and get back a structured report that says what changed, how it was checked, and whether it needs you.

TalkieDelegationKit is the job harness from Talkie, pulled out so any app or script can use it. It ships as:

- **`TalkieDelegationKit`**, a Swift library (macOS 13+, also builds on Linux). Foundation only, no dependencies.
- **`delegate`**, a command line tool on the same library. It prints JSON, so TypeScript, Python or shell scripts can use it without a Swift toolchain.

It runs the agent CLIs you already have installed and signed in (`claude`, `codex`). It doesn't call any model API itself.

## The contract

Every job starts from a **brief** with fixed fields:

| Field | Meaning |
|---|---|
| `title` | Short name for lists and cards |
| `intent` | What should be true when it's done (rendered as `Goal:`) |
| `doneWhen` | Checkable conditions that mean it's finished |
| `owns` | Files or folders the agent may change (empty = whole folder) |
| `mustNot` | Things it must not do |
| `context` | Background, links, earlier attempts |

Every job ends with a **report** with fixed fields, which the agent is told to write and TalkieDelegationKit parses: `Outcome`, `Changed`, `Checked`, `Needs you`, `Noticed`. A job whose report has a real `Needs you` ends with status **`needsYou`** instead of `finished`. You answer it by continuing the session.

Harness rules every worker gets: don't stop to ask, make reasonable choices; stop and ask under "Needs you" only for decisions that change the goal, delete a lot, or pick between real alternatives; stay inside `owns`; commit only its own files (`git add <files>`, never `-A`); never push, switch branches or rewrite history. Claude Code workers can run only `git status/diff/add/commit`; Codex runs in its `workspace-write` sandbox.

Advisory, never blocking:

- **One writer per folder.** Starting a second writing job in the same folder (or one inside or around it) returns a `.folderBusy` warning.
- **Attention budget.** More than 4 jobs running at once (configurable) returns a `.manyJobs` warning.
- **Weak brief.** A brief with no goal or no "done when" returns a `.weakBrief` warning.

Optional, off by default: a **reviewer** job. With `review: .afterChanges(agent:)`, after a worker finishes with changes a read-only agent checks them against the brief, and its report lands in `outcome.review`.

## Download

Each [release](https://github.com/Florassss/TalkieDelegationKit/releases) has a zip and a DMG (same contents) with a prebuilt `TalkieDelegationKit.xcframework` (drag it into Xcode, set Embed & Sign), the `delegate` command line tool, and a short README. No Swift Package Manager needed.

Direct link to the newest DMG: https://github.com/Florassss/TalkieDelegationKit/releases/latest/download/TalkieDelegationKit.dmg

## Swift Package Manager


```swift
// Package.swift
.package(url: "https://github.com/<owner>/TalkieDelegationKit", from: "0.1.0")
```

```swift
import TalkieDelegationKit

let runner = JobRunner(configuration: RunnerConfiguration(
    policy: HarnessPolicy(hostDescription: "MyApp, their assistant"),
    review: .off
))

let job = Job(
    agent: .claudeCode,
    brief: Brief(
        title: "Fix login redirect",
        intent: "After signing in, people land on the page they came from.",
        doneWhen: ["Signing in from /settings returns to /settings", "Auth tests pass"],
        owns: ["src/auth/"],
        mustNot: ["Change the session cookie format"]
    ),
    folderPath: "/Users/me/code/web"
)

let handle = await runner.start(job)
for warning in handle.warnings { print("warning:", warning) }

for await event in handle.events {
    switch event {
    case .step(let step): print("·", step)            // "Editing redirect.ts"
    case .session(let id): print("session", id)
    case .reviewStarted: print("reviewing…")
    case .finished(let outcome):
        switch outcome.status {
        case .needsYou:
            print("Needs you:", outcome.report?.needsYou ?? "")
            // Later, with the person's answer:
            // runner.start(.continuing(job, sessionID: outcome.sessionID!, message: answer))
        case .finished: print(outcome.report?.outcome ?? "", outcome.changedFiles, outcome.commits)
        default: print(outcome.status, outcome.failureReason?.description ?? "")
        }
    }
}
```

`runner.stop(jobID)` stops a job (its stream ends with `.stopped`). Claude Code continuations fork the session (`--fork-session`), so a session open in a terminal is never written to. `Job`, `JobOutcome`, `Brief` and `Report` are `Codable` so hosts can save them.

## Command line

```sh
delegate template > brief.json          # example brief
delegate run --brief brief.json --folder ~/code/web --json
delegate run --goal "Add a dark mode toggle" --done-when "Toggle persists" --owns src/settings/
delegate run --continue <session-id> --message "Keep the v1 API" --folder ~/code/web
delegate run --brief brief.json --review            # optional reviewer
echo "$FINAL_MESSAGE" | delegate parse-report       # just the parser
```

Progress goes to standard error, the result to standard output. Exit codes: `0` done, `2` needs you, `1` failed, `130` stopped. From Node:

```js
const { execFile } = require("node:child_process");
execFile("delegate", ["run", "--brief", "brief.json", "--folder", dir, "--json"], (err, stdout) => {
  const { outcome } = JSON.parse(stdout);
  if (outcome.status === "needs_you") ask(outcome.report.needsYou);
});
```

## Build and test

```sh
swift build
swift test          # 25 tests; the runner tests use a fake `claude` script in a scratch git repo
scripts/build-sdk.sh 0.1.0 && scripts/verify-sdk.sh 0.1.0   # the downloadable zip (needs Xcode)
```

This is a standalone package, so `swift build` here doesn't touch Talkie's app signature. Talkie itself is still built with Xcode Cmd+R.

## Using it from Talkie

Add the folder as a local package in Xcode (File > Add Package Dependencies > Add Local…), link `TalkieDelegationKit` to the Talkie target, then map types:

| Talkie | TalkieDelegationKit |
|---|---|
| `TalkieBackgroundJobCommand` | `AgentCommands` |
| `TalkieBackgroundJobRunner` | `JobRunner` (an actor; hop to the main actor for UI) |
| `TalkieJobReport` | `Report` |
| `TalkieBackgroundJobStatus` | `JobStatus` (same raw values, including `needs_you`) |
| `CodingAgentKind` | `AgentKind` |

Talkie keeps its own things: the job card, the glance strip, spoken notices, the conversation archive, and the sign-in token from its Keychain (pass it as `EnvironmentPolicy(addedVariables: ["CLAUDE_CODE_OAUTH_TOKEN": token])`).

## Releasing

Releases are automatic. To ship a version:

1. Bump `version` in `Sources/delegate/main.swift` (e.g. `0.1.2`).
2. Add a `## 0.1.2` section to `CHANGELOG.md`; it becomes the release notes.
3. Merge to `main`.

The Release workflow sees a version with no release yet, runs the tests, builds and checks the zip and DMG, and publishes release `v0.1.2` (which creates the tag). Pushes that don't change the version do nothing. **Actions → Release → Run workflow** does the same by hand, for example to retry a failed run. CI also builds the zip on every push and pull request, as a downloadable workflow artifact.

### How this fits with Talkie

TalkieDelegationKit is the open part: public source, MIT, and public releases that anyone can download. The Talkie app's source stays private, and Talkie uses this SDK like any other consumer. Talkie's own app downloads are built and published separately, not from this repository.

## Status

0.1.x, early. Not yet run against real `claude` / `codex` on a Mac; the tests use a fake agent.
