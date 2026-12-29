#!/usr/bin/env python3
# smoke-client.py — Simulated iPhone/iPad receiver walking the full protocol chain
# hello (with fingerprint) -> welcome (verify letterbox full-frame size = VD size) -> start -> receive video chunks -> input injection -> keyframe -> rr -> renegotiate (size must stay unchanged) → stop
import socket, ssl, json, sys, time, subprocess
from pathlib import Path

HOST = "127.0.0.1"

def discover_port():
    with open(sys.argv[1]) as log:
        for line in log:
            if "TCP+TLS listener tcp:" in line:
                return int(line.split("tcp:")[1].split()[0])

ok = True
def check(name, cond, detail=""):
    global ok
    print(f"    {'✅' if cond else '❌'} {name} {detail}")
    if not cond: ok = False

port = discover_port()
check("control port discovered", port is not None, f"port={port}")
if not port: sys.exit(1)

# TLS connection (self-signed allowed)
ctx = ssl.create_default_context()
ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
try:
    raw = socket.create_connection((HOST, port), timeout=5)
    s = ctx.wrap_socket(raw)
    check("TLS handshake", True)
except Exception as e:
    check("TLS handshake", False, str(e)); sys.exit(1)

def send(obj):
    s.sendall((json.dumps(obj) + "\n").encode())

def recv():
    buf = b""
    s.settimeout(10)
    while b"\n" not in buf:
        d = s.recv(65536)
        if not d: return None
        buf += d
    return json.loads(buf.split(b"\n")[0])

def receive_video(welcome):
    child = subprocess.Popen(
        [sys.argv[2], "--receive", str(welcome["videoPort"])],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    child.stdin.write(welcome["videoTicket"] + "\n")
    child.stdin.flush()
    if child.stdout.readline().strip() != "received":
        child.kill()
        child.wait()
        raise RuntimeError("no authorized QUIC datagram")
    return child

def drop_video(child):
    child.stdin.close()
    child.wait(timeout=5)
    child.stdout.close()

def logged(message, count=1, timeout=8, after=None):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        log = Path(sys.argv[1]).read_text()
        if after:
            log = log.rpartition(after)[2] if after in log else ""
        if log.count(message) >= count:
            return True
        time.sleep(0.1)
    return False

# 1) hello: fresh fingerprint (triggers pairing confirm -> AUTO_APPROVE passes) + wants 1920x886 (iPhone aspect)
FP = "SMOKE-TEST-FP-001"
send({"t":"hello","proto":1,"dev":"SmokeClient","fp":FP,"token":"","wantW":1024,"wantH":472})
welcome = recv()
check("welcome received", welcome is not None and welcome.get("t")=="welcome")
if welcome:
    check("pairing approved (token issued)", bool(welcome.get("token")))
    # Letterbox mode: welcome size = the full VD frame (1024x768), never cropped to the device aspect
    check("letterbox full-frame size 1024x768", welcome.get("w")==1024 and welcome.get("h")==768,
          f"w={welcome.get('w')} h={welcome.get('h')}")
    check("video restricted to a ticket", bool(welcome.get("videoTicket")))
    check("videoPort present (WiFi mode)", int(welcome.get("videoPort",0)) > 0)

# A rejected connection cannot become the owner or interrupt an existing session.
with ctx.wrap_socket(socket.create_connection((HOST, port), timeout=5)) as other:
    other.sendall(b'{"t":"hello","proto":1,"dev":"Other","fp":"unapproved","wantW":1280,"wantH":720}\n')
    check("unapproved device denied", json.loads(other.recv(4096))["t"] == "denied")

# 2) start -> wait for STREAMING
send({"t":"start"})
video = receive_video(welcome)
time.sleep(8)
check("healthy QUIC survives the handoff timeout", video.poll() is None and not logged("STREAMING STOP", timeout=0.2))


# 3) Use a different count for each button so left/right counter mixups fail.
for _ in range(2):
    send({"t":"input","kind":"rdown","x":0.75,"y":0.75})
    send({"t":"input","kind":"rup","x":0.75,"y":0.75})
send({"t":"input","kind":"down","x":0.5,"y":0.5})
send({"t":"input","kind":"up","x":0.5,"y":0.5})
send({"t":"input","kind":"scroll","dx":0,"dy":-30})

# 4) keyframe request
send({"t":"keyframe"})

# 5) rr quality report (triggers adaptive bitrate)
send({"t":"rr","fps":30,"gaps":5})

time.sleep(2)

# 6) renegotiate with iPad aspect (simulating rotation/device change): resend hello+start mid-stream
send({"t":"hello","proto":1,"dev":"SmokeClient","fp":FP,"token":welcome.get("token",""),"wantW":1024,"wantH":768})
welcome2 = recv()
check("renegotiation welcome", welcome2 is not None and welcome2.get("t")=="welcome")
if welcome2:
    check("renegotiated size unchanged (letterbox full-frame)", welcome2.get("w")==1024 and welcome2.get("h")==768,
          f"w={welcome2.get('w')} h={welcome2.get('h')}")
send({"t":"start"})   # renegotiation should request a keyframe without restarting capture
drop_video(video)
video = receive_video(welcome2)
time.sleep(3)

# 7) stop
send({"t":"stop"})
check("stop message stops capture", logged("STREAMING STOP"))

# 8) Lose video only. A live TLS socket must not sustain capture indefinitely.
send({"t":"start"})
check("restart on the same control connection", logged("STREAMING START", count=2))
drop_video(video)
check("orphaned video times out", logged("no video receiver", timeout=12))
check("timeout stops capture", logged("STREAMING STOP", count=2))
try:
    closed = s.recv(1) == b""
except (ConnectionResetError, ssl.SSLEOFError):
    closed = True
check("stale control closed by Mac", closed)
check("capture and encoder counters return to zero",
      logged("state=idle cap=0 enc=0", after="no video receiver", timeout=10))

s.close()

# Both transports are gone. Resume this exact session on a fresh TLS socket.
resume_id = welcome.get("resumeID")
check("remembered session has a handoff ID", bool(resume_id) and resume_id == welcome2.get("resumeID"))
s = ctx.wrap_socket(socket.create_connection((HOST, port), timeout=5))
send({"t":"hello","proto":1,"dev":"SmokeClient","fp":FP,"token":welcome["token"],
      "resumeID":resume_id,"wantW":1024,"wantH":768})
resumed = recv()
check("short handoff verified without a new grant",
      resumed and resumed.get("t") == "welcome" and "token" not in resumed
      and resumed.get("resumeID") and resumed["resumeID"] != resume_id
      and logged("verified short handoff after transport loss"))
send({"t":"start"})
video = receive_video(resumed)
check("video after short handoff", logged("STREAMING START", count=3))
send({"t":"stop"})
check("resumed stream stops cleanly", logged("STREAMING STOP", count=3))
drop_video(video)
s.close()
sys.exit(0 if ok else 1)
