#!/bin/bash
# Checks the built SDK the way a user would: compile a small app against the
# XCFramework alone (no package sources), run it, and run the CLI.
set -euo pipefail
VERSION="${1:-dev}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STAGE="$ROOT/.build/sdk/TalkieDelegationKit-$VERSION"
CHECK="$ROOT/.build/sdk/check"
rm -rf "$CHECK" && mkdir -p "$CHECK"

SLICE="$(find "$STAGE/TalkieDelegationKit.xcframework" -maxdepth 1 -type d -name 'macos-*' | head -n 1)"
[ -n "$SLICE" ] || { echo "no macOS slice in the XCFramework"; exit 1; }
lipo -info "$SLICE/TalkieDelegationKit.framework/TalkieDelegationKit"
lipo -info "$STAGE/bin/delegate"

cat > "$CHECK/main.swift" <<'SWIFT'
import TalkieDelegationKit
let brief = Brief(title: "t", intent: "do it", doneWhen: ["done"])
let report = Report.parse("Outcome: ok\nNeeds you: Pick A or B?")
precondition(report.needsYou == "Pick A or B?")
precondition(Brief.parse(brief.rendered()) == brief)
let runner = JobRunner()
print("SDK OK", brief.title, report.outcome ?? "", type(of: runner))
SWIFT
xcrun swiftc -F "$SLICE" -framework TalkieDelegationKit -Xlinker -rpath -Xlinker "$SLICE" "$CHECK/main.swift" -o "$CHECK/app"
"$CHECK/app"
"$STAGE/bin/delegate" version
printf 'Outcome: ok\nNeeds you: nothing\n' | "$STAGE/bin/delegate" parse-report
echo "== dmg"
MOUNT="$CHECK/mount"
mkdir -p "$MOUNT"
hdiutil attach -nobrowse -readonly -mountpoint "$MOUNT" "$ROOT/.build/sdk/TalkieDelegationKit-$VERSION.dmg" >/dev/null
trap 'hdiutil detach "$MOUNT" -quiet || true' EXIT
for item in TalkieDelegationKit.xcframework bin/delegate README.md LICENSE examples/brief.json; do
  [ -e "$MOUNT/$item" ] || { echo "the DMG is missing $item"; exit 1; }
done
"$MOUNT/bin/delegate" version
(cd "$ROOT/.build/sdk" && shasum -a 256 -c SHA256SUMS.txt)
echo "SDK verified"
