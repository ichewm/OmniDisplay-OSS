#!/bin/bash
# Check a clean source tree, including generated projects and compiled bundles.
set -euo pipefail
cd "$(dirname "$0")/.."
unset PYTHONOPTIMIZE
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
tmp=$(mktemp -d -t OmniSource)
trap 'rm -rf "$tmp"' EXIT
src="$tmp/Source snapshot"
if [[ -e .git ]]; then
    git diff --cached --check
    git checkout-index --all --prefix="$src/"
else
    # An unpacked archive may live inside an unrelated Git worktree.
    # Preserve symlinks so the source checks below can reject them.
    python3 - "$src" <<'PY_COPY'
from pathlib import Path
import shutil
import sys

out = Path(sys.argv[1]).resolve()
if Path.cwd() in out.parents:
    raise SystemExit("Set TMPDIR to a directory outside the source tree")
shutil.copytree(".", out, symlinks=True, ignore=shutil.ignore_patterns(
    ".DS_Store", ".build", "DerivedData", "*.xcodeproj", "*.local.xcconfig", "__pycache__"
))
PY_COPY
fi
cd "$src"
python3 - <<'PY'
from hashlib import sha256
from pathlib import Path
import re

ICONS = {
    "mac/OmniDisplayApp/OmniDisplayApp/Assets.xcassets/AppIcon.appiconset/icon_1024.png":
        "7a68853302217a7607e276600cc56fb749bd44868482f7cad133caa4e07b1084",
    "ios/OmniDisplayReceiver/OmniDisplayReceiver/Assets.xcassets/AppIcon.appiconset/icon_1024.png":
        "cf43f21c193fd74d7c27730ff93763d307e496e9bd2ce260fa91f6b10a32e64f",
}

# Only reviewed icons and UI captures are exempt from the UTF-8 source checks.
media = {
    'docs/media/handoff.gif': '498556b6404736d4864d95368055e81682b690b427f59bbf7f640b8732540d9c',
    'docs/media/menu.png': 'ffab5ac51b4983699e6e5a8028590db03c489d210fae83894007bc11128a9ca2',
}
roots = {'.gitignore', '.github', 'README.md', 'CONTRIBUTING.md', 'CHANGELOG.md',
         'SECURITY.md', 'LICENSE', 'docs', 'tests', 'Config', 'ios', 'mac', 'tools'}
for p in Path('.').rglob('*'):
    if '.git' in p.parts:
        continue
    assert not p.is_symlink(), p
    assert p.parts[0] in roots, p
    assert not p.name.endswith(('.local.xcconfig', '.xcodeproj', '.app', '.p12', '.cer', '.pem', '.mobileprovision', '.log', '.key', '.env')), p
    if not p.is_file():
        continue
    if str(p) in ICONS:
        assert sha256(p.read_bytes()).hexdigest() == ICONS[str(p)], p
        continue
    if p.parts[:2] == ('docs', 'media'):
        assert sha256(p.read_bytes()).hexdigest() == media.get(str(p)), p
        continue
    s = p.read_text(encoding='utf-8')
    assert '\0' not in s, p
    assert not re.search(r'^\s*DEVELOPMENT_TEAM\s*[:=]\s*[A-Z0-9]{10}\b', s, re.M), p
    assert not re.search(r'-----BEGIN [A-Z ]*PRIVATE[ ]KEY-----|/User[s]/[^/]+/|\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}\b', s), p
    if p.suffix == '.md':
        for location in re.findall(r'\]\(([^)#\s]+)', s):
            if '://' not in location:
                target = (p.parent / location).resolve()
                assert Path.cwd() in target.parents and target.exists(), (p, location)
PY
if [[ ${1:-} == --validate-only ]]; then
    exit 0
fi
bash tools/setup.sh
bash tests/run-tests.sh
build_app() {
    local project=$1 scheme=$2 platform=$3
    (
        cd "$project"
        xcodebuild -quiet -project "$scheme.xcodeproj" -scheme "$scheme" \
            -configuration Release -destination "generic/platform=$platform" \
            -derivedDataPath "$tmp/$platform" CODE_SIGNING_ALLOWED=NO SWIFT_STRICT_CONCURRENCY=complete build
    )
}
build_app mac/OmniDisplayApp OmniDisplayApp macOS
build_app ios/OmniDisplayReceiver OmniDisplayReceiver iOS
python3 - "$tmp" <<'PY'
from pathlib import Path
import plistlib
import sys

root = Path(sys.argv[1])
versions = dict(line.split(' = ') for line in Path('Config/Version.xcconfig').read_text().splitlines())
for bundle, identifier in [
    ('macOS/Build/Products/Release/OmniDisplay.app/Contents', 'io.omnidisplay.app'),
    ('iOS/Build/Products/Release-iphoneos/OmniDisplayReceiver.app', 'org.example.omnidisplay.receiver'),
]:
    info = plistlib.loads((root / bundle / 'Info.plist').read_bytes())
    assert info['CFBundleIdentifier'] == identifier, bundle
    assert info['CFBundleShortVersionString'] == versions['MARKETING_VERSION'], bundle
    assert info['CFBundleVersion'] == versions['CURRENT_PROJECT_VERSION'], bundle
    if identifier == 'io.omnidisplay.app':
        assert info.get('CFBundleIconName') == 'AppIcon', bundle
        assert (root / bundle / 'Resources/AppIcon.icns').is_file(), bundle
    else:
        assert info['CFBundleIcons~ipad']['CFBundlePrimaryIcon']['CFBundleIconName'] == 'AppIcon', bundle
        assert (root / bundle / 'Assets.car').is_file(), bundle
    print(f"Verified {identifier} {info['CFBundleShortVersionString']} ({info['CFBundleVersion']})")
PY
