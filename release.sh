#!/bin/sh
# Tests, builds and publishes a version of this fork on GitHub: ./release.sh 4.19.83.1 ["What's new"]
# The first three numbers are the upstream version, the last one counts releases of the fork.
# On this Mac rather than a GitHub runner, so the signing key never leaves it.
set -e
cd "$(dirname "$0")"
v="$1"
echo "$v" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || { echo "Usage: ./release.sh 4.19.83.1 [\"What's new\"]"; exit 1; }
[ "$(git branch --show-current)" = main ] && [ -z "$(git status --porcelain)" ] || { echo "Commit everything on main first."; exit 1; }
git fetch -q origin && [ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || { echo "Push main first."; exit 1; }
gh release view "v$v" -R ikai2/FlashSpace >/dev/null 2>&1 && { echo "v$v is already out."; exit 1; }

mkdir -p .build
for test in Gestures/SwipeRecognizer Gestures/TouchDeviceRecovery FloatingApps/WindowLayers; do
    source="FlashSpace/Features/$test.swift" test="${test##*/}"
    swiftc "$source" "Tests/$test/main.swift" -o ".build/test-$test"
    ".build/test-$test"
done

export GITHUB_ACTIONS=true # skips SwiftLint and SwiftFormat in the build
xcodegen generate -q
xcodebuild -quiet -project FlashSpace.xcodeproj -scheme FlashSpace -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/dd \
    MARKETING_VERSION="$v" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Apple Development" DEVELOPMENT_TEAM=8DL7WLTS29 \
    OTHER_CODE_SIGN_FLAGS=--timestamp build # stays valid after the certificate ends
app=.build/dd/Build/Products/Release/FlashSpace.app
codesign --verify --deep --strict -R='anchor apple generic and certificate leaf[subject.OU] = "8DL7WLTS29"' "$app" # by his certificate, or stop
[ "$(defaults read "$PWD/$app/Contents/Info" CFBundleShortVersionString)" = "$v" ]
rm -f .build/FlashSpace.zip
ditto -c -k --keepParent "$app" .build/FlashSpace.zip
notes="${2:-}

**Install or update** (Apple silicon, needs \`gh\`):
\`\`\`sh
$(grep 'gh release download' README.md)
\`\`\`"
gh release create "v$v" .build/FlashSpace.zip -R ikai2/FlashSpace --target "$(git rev-parse HEAD)" --title "FlashSpace v$v (fork)" --notes "$notes"
