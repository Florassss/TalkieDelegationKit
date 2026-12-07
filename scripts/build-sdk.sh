#!/bin/bash
# Builds the downloadable SDK zip:
#   TalkieDelegationKit-<version>/
#     TalkieDelegationKit.xcframework   prebuilt, universal (Apple silicon + Intel), macOS 13+
#     bin/delegate                       the command line tool, universal
#     README.md, LICENSE, examples/brief.json
# packaged twice: as a .zip and as a .dmg (same contents), plus SHA256SUMS.txt.
# Usage: scripts/build-sdk.sh <version>     (run on a Mac with Xcode; CI does this)
set -euo pipefail

VERSION="${1:-dev}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
WORK="$ROOT/.build/sdk"
NAME="TalkieDelegationKit-$VERSION"
STAGE="$WORK/$NAME"
rm -rf "$WORK"
mkdir -p "$STAGE/bin" "$STAGE/examples"

echo "== delegate command line tool"
swift build -c release --arch arm64 --arch x86_64 --product delegate
cp .build/apple/Products/Release/delegate "$STAGE/bin/delegate"

echo "== TalkieDelegationKit.xcframework"
# Archive the library as a dynamic framework with a stable module interface.
# The library is only marked dynamic for this build; Package.swift is restored after.
cp Package.swift "$WORK/Package.swift.orig"
trap 'cp "$WORK/Package.swift.orig" "$ROOT/Package.swift"' EXIT
sed -i '' 's/\.library(name: "TalkieDelegationKit", targets:/.library(name: "TalkieDelegationKit", type: .dynamic, targets:/' Package.swift
grep -q 'type: .dynamic' Package.swift || { echo "couldn't mark the library dynamic"; exit 1; }

xcodebuild archive \
  -scheme TalkieDelegationKit \
  -destination "generic/platform=macOS" \
  -archivePath "$WORK/macos.xcarchive" \
  -derivedDataPath "$WORK/derived" \
  SKIP_INSTALL=NO \
  BUILD_LIBRARY_FOR_DISTRIBUTION=YES \
  | tail -n 20

FRAMEWORK="$(find "$WORK/macos.xcarchive/Products" -type d -name TalkieDelegationKit.framework | head -n 1)"
[ -n "$FRAMEWORK" ] || { echo "no framework in the archive"; exit 1; }

# Xcode doesn't put a Swift package's module into the framework; copy it in.
MODULE="$(find "$WORK/derived" -type d -name TalkieDelegationKit.swiftmodule -path '*Release*' | head -n 1)"
[ -n "$MODULE" ] || { echo "no swiftmodule found"; exit 1; }
if [ -d "$FRAMEWORK/Versions/Current" ]; then
  mkdir -p "$FRAMEWORK/Versions/Current/Modules"
  cp -R "$MODULE" "$FRAMEWORK/Versions/Current/Modules/"
  ln -sfh Versions/Current/Modules "$FRAMEWORK/Modules"
else
  mkdir -p "$FRAMEWORK/Modules"
  cp -R "$MODULE" "$FRAMEWORK/Modules/"
fi
ls -R "$FRAMEWORK" | head -n 40

xcodebuild -create-xcframework -framework "$FRAMEWORK" -output "$STAGE/TalkieDelegationKit.xcframework"

echo "== docs"
cp sdk/README.md "$STAGE/README.md"
cp LICENSE "$STAGE/LICENSE"
"$STAGE/bin/delegate" template > "$STAGE/examples/brief.json"
sed -i '' "s/{{VERSION}}/$VERSION/g" "$STAGE/README.md"

echo "== zip"
(cd "$WORK" && ditto -c -k --keepParent "$NAME" "$NAME.zip")

echo "== dmg"
hdiutil create -volname "TalkieDelegationKit $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$WORK/$NAME.dmg"

(cd "$WORK" && shasum -a 256 "$NAME.zip" "$NAME.dmg" > SHA256SUMS.txt)
echo "Built $WORK/$NAME.zip and $WORK/$NAME.dmg"
