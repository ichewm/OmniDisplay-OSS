"""Opt-in exit regression. Requires the signed, running app with auto-start enabled."""
import json
from pathlib import Path
import subprocess
import time

app = Path.home() / "Applications/OmniDisplay.app"
registry = Path.home() / "Library/Application Support/OmniDisplay/vd-state.json"
executable = str(app / "Contents/MacOS/OmniDisplay")


def wait_for(condition, seconds=15):
    end = time.monotonic() + seconds
    while not condition():
        if time.monotonic() >= end:
            raise TimeoutError(condition.__name__)
        time.sleep(0.2)


def processes():
    lines = subprocess.check_output(["ps", "-ax", "-o", "command="], text=True).splitlines()
    return [line for line in lines if line == executable or line.startswith(executable + " ")]


def started():
    if not registry.exists():
        return False
    state = json.loads(registry.read_text())
    return state["helperPath"] == executable and len(processes()) == 2


def count():
    program = """
import CoreGraphics
var ids = [CGDirectDisplayID](repeating: 0, count: 64)
var n: UInt32 = 0
precondition(CGGetActiveDisplayList(64, &ids, &n) == .success)
print(ids.prefix(Int(n)).filter { CGDisplayVendorNumber($0) == 0x4F44 }.count)
"""
    return int(subprocess.check_output(["swift", "-e", program]))


wait_for(started)
for run in range(1, 4):
    wait_for(started)
    if count() != 1:
        raise RuntimeError("Expected exactly one virtual display")
    subprocess.run(["osascript", "-e", 'tell application id "io.omnidisplay.app" to quit'],
                   check=True, timeout=45)
    wait_for(lambda: not processes() and not registry.exists())
    if count() != 0:
        raise RuntimeError("A virtual display survived Quit")
    print(f"  ✅ Quit {run}: no app, helper, registry or virtual display", flush=True)
    subprocess.run(["open", str(app)], check=True)
wait_for(started)
if count() != 1:
    raise RuntimeError("Expected exactly one display after relaunch")
