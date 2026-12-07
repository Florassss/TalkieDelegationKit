# TalkieDelegationKit SDK {{VERSION}}

Hand a brief to Claude Code or Codex, let it work in a folder, and get back a report that says what changed, how it was checked, and whether it needs you.

This download (zip or DMG, same contents) has everything prebuilt for macOS 13 or later, on Apple silicon and Intel:

| | |
|---|---|
| `TalkieDelegationKit.xcframework` | The Swift library, for Mac apps |
| `bin/delegate` | The command line tool, for scripts and any language |
| `examples/brief.json` | An example brief |

Both run the agent CLIs you already have installed and signed in (`claude`, `codex`).

## Add it to a Mac app (Xcode)

1. Drag `TalkieDelegationKit.xcframework` into your project navigator. Tick "Copy items if needed" and add it to your app target.
2. In the target's **General** tab, under **Frameworks, Libraries, and Embedded Content**, set it to **Embed & Sign**.
3. Your app needs to run other programs, so it can't be sandboxed: turn off App Sandbox in **Signing & Capabilities**.

```swift
import TalkieDelegationKit

let runner = JobRunner(configuration: RunnerConfiguration(
    policy: HarnessPolicy(hostDescription: "MyApp, their assistant")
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
    case .step(let step): print("·", step)
    case .finished(let outcome):
        if outcome.status == .needsYou {
            print("Needs you:", outcome.report?.needsYou ?? "")
        } else {
            print(outcome.status, outcome.report?.outcome ?? "", outcome.changedFiles)
        }
    default: break
    }
}
```

To answer a job that stopped on "Needs you", start `Job.continuing(job, sessionID: outcome.sessionID!, message: answer)`.

## Use the command line tool

```sh
# The download isn't signed with an Apple Developer ID yet, so macOS blocks
# the tool the first time. Clear the flag once (or use System Settings →
# Privacy & Security → Open Anyway after the first attempt):
xattr -d com.apple.quarantine bin/delegate     # if you copied it out of the DMG, use that path
sudo cp bin/delegate /usr/local/bin/    # optional

delegate run --brief examples/brief.json --folder ~/code/web --json
delegate run --goal "Add a dark mode toggle" --done-when "Toggle persists" --owns src/settings/
delegate run --continue <session-id> --message "Keep the v1 API" --folder ~/code/web
```

Progress goes to standard error and the result to standard output (text, or JSON with `--json`). Exit codes: `0` done, `2` needs you, `1` failed, `130` stopped. `delegate --help` lists every option.

## How jobs work

- **Brief:** title, goal, done when, owns (files it may change), must not, context.
- **Report:** the agent ends with Outcome, Changed, Checked, Needs you, Noticed. A real "Needs you" ends the job as `needsYou` instead of `finished`.
- **Rules every job gets:** don't stop to ask; stay inside "Owns"; commit only its own files; never push, switch branches or rewrite history.
- **Warnings, never blocks:** two writing jobs in one folder, more than 4 jobs at once, or a brief with no goal or "done when".
- **Optional reviewer**, off by default: a read-only agent checks finished work against the brief (`review: .afterChanges(agent: nil)` or `delegate run --review`).

Source, issues and Swift Package Manager setup: https://github.com/Florassss/TalkieDelegationKit
