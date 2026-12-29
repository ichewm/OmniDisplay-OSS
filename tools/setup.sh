#!/bin/bash
# Generate projects without installing tools, changing signing, or launching apps.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -ne 0 ]]; then
    echo "Usage: bash tools/setup.sh" >&2
    exit 2
fi

if [[ -z "${DEVELOPER_DIR:-}" && -d /Applications/Xcode.app/Contents/Developer ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
for tool in xcodebuild xcrun xcodegen; do
    if ! command -v "$tool" >/dev/null; then
        echo "Missing $tool. See docs/06-quickstart.md for installation instructions." >&2
        exit 1
    fi
done
xcodebuild -version
xcodegen --version
for sdk in macosx iphoneos; do
    if ! xcrun --sdk "$sdk" --show-sdk-version; then
        echo "Select a full Xcode installation with the $sdk SDK via DEVELOPER_DIR." >&2
        exit 1
    fi
done
for project in mac/OmniDisplayApp ios/OmniDisplayReceiver; do
    (cd "$project" && xcodegen generate)
done
if [[ ! -f Config/Receiver.local.xcconfig ]]; then
    echo "For device signing, see Config/Receiver.local.xcconfig.example or choose your team in Xcode."
fi
echo "Open mac/OmniDisplayApp/OmniDisplayApp.xcodeproj and ios/OmniDisplayReceiver/OmniDisplayReceiver.xcodeproj."
