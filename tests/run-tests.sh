#!/bin/bash
# Default suite leaves running sessions, user preferences and displays alone.
set -eu
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
T=$(mktemp -d -t OmniDisplayTests)
trap 'rm -rf "$T"' EXIT
M=mac/OmniDisplayAgent/Sources/OmniDisplayAgent
A=mac/OmniDisplayApp/OmniDisplayApp
core=()
for src in "$M"/*.swift; do
    [[ $src == */main.swift ]] || core+=("$src")
done
pass() { echo "  ✅ $1"; }
fail() { echo "  ❌ $1" >&2; exit 1; }

# G-1: the CLI smoke client bypasses UIKit. Check all receiver sources so a
# second recognizer installed by the display controller cannot escape detection.
if python3 - <<'PY'
from pathlib import Path
import re

def source(path):
    return re.sub(r"//[^\n]*", "", path.read_text())

ios = Path("ios/OmniDisplayReceiver/OmniDisplayReceiver")
receiver = "\n".join(source(p) for p in ios.rglob("*.swift"))
touch = source(ios / "TouchController.swift")
injector = source(Path("mac/OmniDisplayAgent/Sources/OmniDisplayAgent/InputInjector.swift"))
expected = {
    "dragRecognizer": ("UIPanGestureRecognizer", 1),
    "scrollRecognizer": ("UIPanGestureRecognizer", 2),
    "tapRecognizer": ("UITapGestureRecognizer", 1),
    "rightClickRecognizer": ("UITapGestureRecognizer", 2),
}
installed = re.findall(r"\.addGestureRecognizer\s*\(\s*(\w+)", receiver)
assert sorted(installed) == sorted(expected), installed
for name, (kind, fingers) in expected.items():
    config = touch.split("var " + name + ":", 1)[1].split("}()", 1)[0]
    assert kind in config, name
    fields = ("minimumNumberOfTouches", "maximumNumberOfTouches") if kind == "UIPanGestureRecognizer" else ("numberOfTouchesRequired",)
    for field in fields:
        assert re.search(rf"\.{field}\s*=\s*{fingers}\b", config), (name, field)
assert set(re.findall(r'sendInput\(kind: "(\w+)"', touch)) == {"down", "move", "up", "scroll", "rdown", "rup"}
assert not re.search(r'sendGesture\s*\(|"gesture"', receiver)
assert not re.search(r'case\s+"gesture"|postSystemShortcut\s*\(', injector)
PY
then
  pass "[regression] only tap, drag, two-finger scroll and right-click; no system gesture shortcuts"
else
  fail "[regression] finger gesture bindings or shortcut handling changed"
fi

# Run the archive entry point inside an unrelated Git repository.
archive="$T/outer/Source Archive"
git init -q "$T/outer"
mkdir -p "$archive/tests" "$archive/Config"
cp tests/check-source.sh "$archive/tests/"
touch "$archive/Config/Mac.local.xcconfig"
bash "$archive/tests/check-source.sh" --validate-only
ln -s ../Config "$archive/tests/link"
if bash "$archive/tests/check-source.sh" --validate-only >/dev/null 2>&1; then
    fail "source snapshot followed a symbolic link"
fi
pass "unpacked source check ignores parent Git data and local signing, rejects symlinks"

rm "$archive/tests/link"
mkdir -p "$archive/docs/media"
printf 'unreviewed image' > "$archive/docs/media/menu.png"
if bash "$archive/tests/check-source.sh" --validate-only >/dev/null 2>&1; then
    fail "unreviewed media passed the source check"
fi
rm "$archive/docs/media/menu.png"
printf '[external file](../private.txt)\n' > "$archive/README.md"
touch "$T/outer/private.txt"
if bash "$archive/tests/check-source.sh" --validate-only >/dev/null 2>&1; then
    fail "a link outside the source snapshot passed validation"
fi
rm "$archive/README.md"
pass "media changes and out-of-tree documentation links need review"

bad_icon="$archive/ios/OmniDisplayReceiver/OmniDisplayReceiver/Assets.xcassets/AppIcon.appiconset"
mkdir -p "$bad_icon"
printf 'replaced icon' > "$bad_icon/icon_1024.png"
if bash "$archive/tests/check-source.sh" --validate-only >/dev/null 2>&1; then
    fail "unreviewed icon passed the source check"
fi
pass "unreviewed icon rejected"
python3 -B tests/distribution.py
pass "clean package inputs, bundle allowlists, output and signing guards"

# Check the inputs here. check-source.sh also reads the two built apps.
python3 - <<'PY_VERSION'
from pathlib import Path
import plistlib
import re

versions = Path('Config/Version.xcconfig').read_text()
assert re.fullmatch(r'MARKETING_VERSION = \d+(?:\.\d+){1,2}\nCURRENT_PROJECT_VERSION = \d+\n', versions)
for folder, config in [('mac/OmniDisplayApp', 'Mac'), ('ios/OmniDisplayReceiver', 'Receiver')]:
    project = Path(folder)
    spec = (project / 'project.yml').read_text()
    assert 'ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon' in spec
    if config == "Mac":
        assert "excludes: [AppIcon.icns]" in spec, "Legacy icons can overwrite the compiled catalog"
    icon = project / project.name / 'Assets.xcassets/AppIcon.appiconset'
    assert (icon / 'icon_1024.png').is_file()
    assert 'icon_1024.png' in (icon / 'Contents.json').read_text()
    for kind in ['Debug', 'Release']:
        assert f'{kind}: ../../Config/{config}.xcconfig' in spec
    assert not re.search(r'^\s*(DEVELOPMENT_TEAM|PRODUCT_BUNDLE_IDENTIFIER|MARKETING_VERSION|CURRENT_PROJECT_VERSION):', spec, re.M)
    settings = Path(f'Config/{config}.xcconfig').read_text()
    assert '#include "Version.xcconfig"' in settings
    assert f'#include? "{config}.local.xcconfig"' in settings
    info = plistlib.loads((project / project.name / 'Info.plist').read_bytes())
    assert info['CFBundleShortVersionString'] == '$(MARKETING_VERSION)'
    assert info['CFBundleVersion'] == '$(CURRENT_PROJECT_VERSION)'
PY_VERSION
if grep -rnE '\?\? "0\.[0-9]|"v0\.[0-9]' mac/OmniDisplayAgent/Sources mac/OmniDisplayApp/OmniDisplayApp ios/OmniDisplayReceiver/OmniDisplayReceiver --include='*.swift' 2>/dev/null | grep -vE '^[[:space:]]*//|///'; then
  fail "[regression] version single-source (hardcoded version found in sources)"
fi
pass "both apps use Config/Version.xcconfig and optional local signing settings"

cmp "$M/ODP.swift" ios/OmniDisplayReceiver/OmniDisplayReceiver/ODP.swift
pass "Mac and iPad protocol definitions match"
swift build -c release -Xswiftc -strict-concurrency=complete --package-path mac/OmniDisplayAgent > "$T/build.log" || { cat "$T/build.log"; exit 1; }
pass "Mac CLI build"

# Keep the real transport cleanup callbacks, suppress all CGEvent posting.
I=ios/OmniDisplayReceiver/OmniDisplayReceiver
testCore=()
for src in "${core[@]}"; do
    [[ $src == */AgentRuntime.swift ]] || testCore+=("$src")
done
cat "$M/AgentRuntime.swift" tests/input-lifecycle.swift > "$T/Runtime.swift"
cat tests/pairing.swift tests/contacts.swift tests/storage.swift tests/prompt.swift > "$T/main.swift"
swiftc -j 4 -swift-version 5 -D PAIRING_TESTS -D INTEGRATION_TEST -o "$T/input" "$T/main.swift" "$T/Runtime.swift" \
    "$I/Contact.swift" "$A/PairingPrompt.swift" "${testCore[@]}"
# Keep synthetic approvals out of the installed app's pairing audit.
mkdir -p "$T/home/Library/Preferences"
CFFIXED_USER_HOME="$T/home" OMNIDISPLAY_LOG="$T/input.log" "$T/input"
grep -Fq 'rejectOnce src=USB fp=A' "$T/home/Library/Logs/OmniDisplay/pair-audit.log" ||
    fail "pairing regression must write only to its temporary audit log"
# In addition to runtime checks in prompt.swift, keep the wire distinction
# between a duplicate and a user's explicit refusal in the real reply path.
grep -Fq 'case .pending: reply(["t": ODP.approvalPending])' "$M/AgentRuntime.swift" ||
    fail "an outstanding approval must not be translated to a rejection"

# G-3: the USB listener must recover even when a control connection still reports ready.
python3 - "$I/Session.swift" <<'PY_USB'
import sys
from pathlib import Path
session = Path(sys.argv[1]).read_text()
resume = session.split("private func installLifecycleObserver()", 1)[1].split("private func teardownConns()", 1)[0]
assert resume.index("usbListener.ensure(.foreground)") < resume.index("controlConn?.state")
watchdog = session.split("private func startUSBWatchdog()", 1)[1].split("private func startUSBProgressWatch()", 1)[0]
assert watchdog.index("usbListener.ensure(.heartbeatTimeout)") < watchdog.index("self.usbTeardownAndFallback()")
# A timer queued before suspension must not treat the previous connection's
# frames as proof of recovery. A late packet is not a new frame either.
teardown = session.split("private func teardownConns()", 1)[1].split("private func handleDisconnect(", 1)[0]
assert "resetVideoProgress()" in teardown
progress = session.split("private func resetVideoProgress()", 1)[1].split("private func reportReception(", 1)[0]
assert "framesSinceBannerCheck = 0" in progress
receive = session.split("private func handleVideoDatagram(", 1)[1]
assert receive.index("lastDeliveredSeq = seq") < receive.index("framesSinceBannerCheck += 1")
assert receive.index("deliver(.frame(") < receive.index("guard rendererReady else") < receive.index("framesSinceBannerCheck += 1")
assert "if !isShowing || entry.isKeyframe" in receive
PY_USB
pass "reconnect banner requires current frames and still clears on keyframes"
swiftc -swift-version 5 -o "$T/discovery" "$I/DeviceBrowser.swift" tests/receiver-discovery.swift
"$T/discovery"
# Run the receiver's handshake callbacks on macOS with deterministic transports.
sed 's/^import UIKit$/import CoreGraphics/' "$I/Session.swift" > "$T/main.swift"
cat tests/frames.swift tests/receiver-handshake.swift >> "$T/main.swift"
swiftc -swift-version 5 -o "$T/handshake" "$T/main.swift" "$I/ODP.swift" "$I/FrameAssembler.swift"
"$T/handshake"
cp tests/usb-listener.swift "$T/main.swift"
swiftc -swift-version 5 -o "$T/usb" "$I/USBListener.swift" "$T/main.swift"
port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
"$T/usb" "$port"

# Link the production code and run VideoToolbox on synthetic frames.
cat tests/pairing.swift tests/encoder.swift tools/vd-policy-selftest.swift > "$T/main.swift"
swiftc -j 4 -swift-version 5 -D PAIRING_TESTS -o "$T/unit" "${core[@]}" "$T/main.swift" 2>"$T/compile.log" || {
    cat "$T/compile.log"; exit 1
}
OMNIDISPLAY_LOG="$T/unit.log" "$T/unit"
pass "first frame and replay deliver IDR and fresh SPS/PPS (3 default + 3 software runs)"

# Exercise AppKit's nested termination loop without starting a second service.
python3 - "$A/AppDelegate.swift" "$T/AppDelegate.swift" <<'PY'
from pathlib import Path
import sys
source = Path(sys.argv[1]).read_text()
source = source.replace('        setupStatusBar()\n','''        setupStatusBar()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            let model = AppModel.shared
            precondition(AppModel.loginStatus(.requiresApproval, requested: true).1 != nil)
            precondition(AppModel.loginStatus(.notRegistered, requested: true).0 == false)
            precondition(AppModel.loginStatus(.enabled, requested: false).1 != nil)
            precondition(AppModel.loginStatus(.enabled, requested: true).1 == nil)
            model.activeClientName = "Device A"
            model.activeClientFp = "A"
            model.clearClientIfRemoved("B")
            precondition(model.activeClientName == "Device A" && model.activeClientFp == "A")
            model.clearClientIfRemoved("A")
            precondition(model.activeClientName == nil && model.activeClientFp == nil)
            print("Login status and device selection passed")
            guard let button = self.statusItem?.button else { exit(11) }
            self.toggleStatusPanel(button)
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard self.statusPopover?.isShown == true else { print("Popover not shown", button.frame); exit(12) }
            print("Panel opened")
            self.showSettingsWindow()
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard self.settingsWindow?.isVisible == true else { exit(13) }
            print("Settings opened")
            self.settingsWindow?.close()
            self.closeStatusPanel()
            NSApp.terminate(nil)
        }
        if CommandLine.arguments.contains("-testUI") { return }
''')
Path(sys.argv[2]).write_text(source)
PY
app=()
while IFS= read -r -d '' src; do app+=("$src"); done < <(find "$A" -name '*.swift' ! -name AppDelegate.swift -print0)
swiftc -j 4 -swift-version 5 -D APP_MODE -parse-as-library -o "$T/OmniUITest" "$T/AppDelegate.swift" "${app[@]}" "${core[@]}" 2>"$T/app.log" || {
    cat "$T/app.log"; exit 1
}
pass "menu bar App build"
case "${1:-}" in
    "") ;;
    --quit-installed)
        # Explicitly exercise the installed app, including the actual helper and system display list.
        python3 tests/quit-installed.py
        ;;
    --ui|--integration)
        OMNIDISPLAY_LOG="$T/ui.log" python3 - "$T/OmniUITest" <<'PY'
import subprocess, sys
subprocess.run([sys.argv[1], "-testUI", "-onboardingCompleted", "YES"], timeout=20, check=True)
PY
        pass "panel, settings and quit while stopped"
        if [[ $1 == --integration ]]; then
            bash tests/integration.sh
        fi
        ;;
    *) fail "usage: bash tests/run-tests.sh [--ui|--integration|--quit-installed]" ;;
esac
