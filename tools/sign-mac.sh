#!/bin/bash
# Prepare a separate local copy. Never grant trust, remove quarantine or replace a live app.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
cd "$(dirname "$0")"
fail() { echo "$*" >&2; exit 1; }
[[ $# == 1 ]] || fail 'Usage: bash sign-mac.sh "OmniDisplay Local Signer"'
name=$1
[[ -n $name && $name != -* && $name != *'"'* ]] || fail "Provide a dedicated Code Signing certificate name."
src=OmniDisplay.app
dest=Signed
[[ ! -e $dest && ! -L $dest ]] || fail "Signed already exists. Start in a fresh extracted folder."
[[ -d $src && ! -L $src ]] || fail "Missing OmniDisplay.app beside this script."
[[ -z $(find "$src" -type l -print -quit) ]] || fail "Unexpected link inside bundle."
plist=$src/Contents/Info.plist
[[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist") == io.omnidisplay.app ]] || fail "Unexpected bundle ID."
[[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist") == OmniDisplay ]] || fail "Unexpected executable."
fingerprint=$(security find-identity -v -p codesigning | awk -F'"' -v n="$name" '$2==n {split($1,a," "); print a[2]}')
[[ $fingerprint =~ ^[0-9A-Fa-f]{40}$ ]] || fail "Expected one valid code-signing identity named $name in Keychain Access."
stage=$(mktemp -d "./.sign.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/$src"
ditto "$src" "$app"
codesign --force --sign "$fingerprint" --timestamp=none "$app"
codesign --verify --strict --all-architectures "$app"
codesign -d --extract-certificates="$stage/leaf" "$app" 2>/dev/null
actual=$(shasum -a 1 "$stage/leaf0" | awk '{print toupper($1)}')
[[ $actual == "$fingerprint" ]] || fail "Unexpected signing identity."
mkdir "$dest"
mv "$app" "$dest/$src"
echo "Verified $dest/$src. Quit any running copy before installing. This app is not notarized."
