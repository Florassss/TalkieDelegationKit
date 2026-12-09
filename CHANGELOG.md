# Changelog

## Unreleased

- Releases are automatic: merging a new version to `main` publishes it (no draft step). The notes come from this file.

## 0.1.1

- Releases also ship a DMG with the same contents as the zip, and one SHA256SUMS.txt for both.
- Each release also carries unversioned `TalkieDelegationKit.dmg` and `.zip`, so `releases/latest/download/TalkieDelegationKit.dmg` is a permanent download link.

## 0.1.0

- Fixed-field `Brief` and `Report`, with a `needsYou` job status.
- `JobRunner` for Claude Code (`claude -p`) and Codex (`codex exec`): progress events, session IDs, continuation (Claude forks the session), stop, timeout, git file and commit tracking.
- Advisory warnings: one writer per folder, more than 4 running jobs, weak brief.
- Optional read-only reviewer, off by default.
- `delegate` command line tool with JSON output.
- Downloadable SDK zip per release: prebuilt XCFramework, `delegate` binary, README. Release button in Actions.
