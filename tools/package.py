#!/usr/bin/env python3
"""Package clean Release builds for signing by the recipient. No install or network."""
import argparse
import hashlib
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
IOS = "OmniDisplayReceiver.app"
MAC = "OmniDisplay.app"
TARGETS = {
    "ios": ("ios/OmniDisplayReceiver", "iOS", "Release-iphoneos", IOS, "arm64"),
    "mac": ("mac/OmniDisplayApp", "macOS", "Release", MAC, "arm64 x86_64"),
}


def versions():
    raw = (ROOT / "Config/Version.xcconfig").read_text()
    match = re.fullmatch(r"MARKETING_VERSION = (\d+\.\d+\.\d+)\nCURRENT_PROJECT_VERSION = (\d+)\n", raw)
    if not match:
        raise ValueError("Expected a three-part release version and numeric build")
    return match.groups()


def run(*args, **kwargs):
    subprocess.run(args, check=True, **kwargs)


def stage_sources(src):
    # Generate projects in isolation. Never pick up a developer's local overrides.
    ignore = shutil.ignore_patterns("*.local.xcconfig", "*.xcodeproj", "*.xcworkspace",
                                   "DerivedData", ".build", "build", ".DS_Store", "xcuserdata")
    for directory in ("ios", "mac", "Config"):
        source = ROOT / directory
        if source.is_symlink():
            raise ValueError(f"Refusing linked source: {source}")
        shutil.copytree(source, src / directory, symlinks=True, ignore=ignore)
    for path in src.rglob("*"):
        if path.is_symlink():
            raise ValueError(f"Refusing linked source: {path}")


def build(src, target, tmp):
    folder, platform, product, name, archs = TARGETS[target]
    project = src / folder
    derived = tmp / platform
    run("xcodegen", "generate", cwd=project)
    run("xcodebuild", "-quiet", "-project", project.name + ".xcodeproj", "-scheme", project.name,
        "-configuration", "Release", "-destination", "generic/platform=" + platform,
        "-derivedDataPath", derived, "ARCHS=" + archs, "ONLY_ACTIVE_ARCH=NO",
        "CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO", "DEVELOPMENT_TEAM=", "build",
        cwd=project)
    app = derived / "Build/Products" / product / name
    # The arm64 linker may add an ad hoc signature even with signing disabled.
    if target == "mac" and subprocess.run(["codesign", "-d", app], stderr=subprocess.DEVNULL).returncode == 0:
        run("codesign", "--remove-signature", app)
    # A Release build can retain a debug map containing absolute paths to .o files.
    # Remove only the debug symbols before checking and archiving the device binaries.
    run("xcrun", "strip", "-S", executable(app, target))
    return app


def executable(app, target):
    if target == "ios":
        return app / "OmniDisplayReceiver"
    return app / "Contents/MacOS/OmniDisplay"


def check_paths(file):
    data = file.read_bytes()
    if any(marker in data for marker in (b"/User" + b"s/", b"/home/runner/",
                                         b"/Build/Intermediates.noindex/", b"/private/var/folders/")):
        raise ValueError(f"Build path found in {file.name}")


def verify(app, target, version):
    ios = target == "ios"
    base = app if ios else app / "Contents"
    binary = "OmniDisplayReceiver" if ios else "OmniDisplay"
    exe = executable(app, target)
    required = {"Info.plist", "PkgInfo"}
    if ios:
        required.update({binary, "Assets.car", "AppIcon60x60@2x.png", "AppIcon76x76@2x~ipad.png"})
    else:
        required.update({"MacOS/OmniDisplay", "Resources/Assets.car", "Resources/AppIcon.icns"})
    if app.is_symlink() or any(p.is_symlink() for p in app.rglob("*")):
        raise ValueError("Symlink in release bundle")
    files = {str(p.relative_to(app)) for p in app.rglob("*") if not p.is_dir()}
    expected = {str((base / p).relative_to(app)) for p in required}
    if files != expected:
        raise ValueError(f"Unexpected or missing release files: {files ^ expected}")
    for filename in files:
        check_paths(app / filename)
    info = plistlib.loads((base / "Info.plist").read_bytes())
    check = {
        "CFBundleIdentifier": "org.example.omnidisplay.receiver" if ios else "io.omnidisplay.app",
        "CFBundleExecutable": binary, "CFBundleShortVersionString": version[0],
        "CFBundleVersion": version[1], "CFBundlePackageType": "APPL",
        "DTPlatformName": "iphoneos" if ios else "macosx",
    }
    for key, value in check.items():
        if info.get(key) != value:
            raise ValueError(f"Wrong {key} in {app.name}")
    if ios:
        if info.get("NSBonjourServices") != ["_omnidisplay._tcp"] or not info.get("NSLocalNetworkUsageDescription"):
            raise ValueError("Missing discovery permissions")
        if info["CFBundleIcons~ipad"]["CFBundlePrimaryIcon"]["CFBundleIconName"] != "AppIcon":
            raise ValueError("Missing receiver icon")
    elif info.get("CFBundleIconName") != "AppIcon":
        raise ValueError("Missing Mac icon")
    if not os.access(exe, os.X_OK):
        raise ValueError("Non-executable app binary")
    archs = subprocess.check_output(["lipo", "-archs", exe], text=True).split()
    if set(archs) != set(TARGETS[target][4].split()):
        raise ValueError(f"Unexpected architectures: {archs}")
    for arch in archs:
        if "LC_CODE_SIGNATURE" in subprocess.check_output(["otool", "-arch", arch, "-l", exe], text=True):
            raise ValueError(f"Signature present in {arch}")


def archive(app, target, out, version):
    verify(app, target, version)
    ios = target == "ios"
    prefix = f"v{version[0]}-build{version[1]}"
    filename = (f"OmniDisplayReceiver-{prefix}-unsigned.ipa" if ios
                else f"OmniDisplay-{prefix}-macOS-universal-unsigned.zip")
    path = out / filename
    base = Path("Payload" if ios else ".") / app.name
    with zipfile.ZipFile(path, "x", zipfile.ZIP_DEFLATED) as z:
        for file in sorted(app.rglob("*")):
            if file.is_file():
                z.write(file, base / file.relative_to(app))
        if not ios:
            z.write(ROOT / "tools/sign-mac.sh", "sign-mac.sh")
            z.write(ROOT / "LICENSE", "LICENSE")
    with zipfile.ZipFile(path) as z:
        if z.testzip():
            raise ValueError(f"Corrupt archive: {filename}")
    with tempfile.TemporaryDirectory() as tmp:
        run("/usr/bin/unzip", "-q", path, "-d", tmp)
        verify(Path(tmp) / base, target, version)
    return path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="new directory outside the source tree")
    parser.add_argument("--target", choices=["ios", "mac", "all"], default="all")
    args = parser.parse_args()
    out = args.output.resolve()
    if out.exists() or ROOT in out.parents or args.output.is_symlink():
        parser.error("Choose an unused output path outside the source tree")
    if "DEVELOPER_DIR" not in os.environ and Path("/Applications/Xcode.app").exists():
        os.environ["DEVELOPER_DIR"] = "/Applications/Xcode.app/Contents/Developer"
    version = versions()
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out.parent) as folder:
        tmp = Path(folder)
        src, dist = tmp / "source", tmp / "dist"
        stage_sources(src)
        dist.mkdir()
        paths = []
        for target in TARGETS:
            if args.target in (target, "all"):
                paths.append(archive(build(src, target, tmp), target, dist, version))
        checks = "".join(f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}\n" for p in paths)
        (dist / "SHA256SUMS.txt").write_text(checks)
        run("shasum", "-a", "256", "-c", "SHA256SUMS.txt", cwd=dist)
        if out.exists():
            raise FileExistsError(out)
        dist.rename(out)
        print(out)


if __name__ == "__main__":
    main()
