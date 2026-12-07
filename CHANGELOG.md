# Changelog

## 0.1.0 (unreleased)

- Fixed-field `Brief` and `Report`, with a `needsYou` job status.
- `JobRunner` for Claude Code (`claude -p`) and Codex (`codex exec`): progress events, session IDs, continuation (Claude forks the session), stop, timeout, git file and commit tracking.
- Advisory warnings: one writer per folder, more than 4 running jobs, weak brief.
- Optional read-only reviewer, off by default.
- `delegate` command line tool with JSON output.
- Downloadable SDK zip per release: prebuilt XCFramework, `delegate` binary, README. Release button in Actions.
