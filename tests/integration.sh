#!/bin/bash
# Opt-in hardware suite. Never quit another instance, touch its defaults or post real input.
set -u
cd "$(dirname "$0")/.." || exit 1
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 15 ] || { echo "Requires macOS 15+ for in-memory identities"; exit 1; }
T=$(mktemp -d -t OmniIntegration) || exit 1
LOCK="${TMPDIR:-/tmp}/OmniDisplay-integration-$UID.lock"
mkdir "$LOCK" || { echo "Integration suite already running"; exit 1; }
PASS=0; FAIL=0
FLOG="$T/session.log"
BIN="$T/OmniDisplayAgent"
M=mac/OmniDisplayAgent/Sources/OmniDisplayAgent
AGENT_PID='' OLDHP='' LOCKPID='' FAKEHP=''
cleanup() {
  for pid in "$AGENT_PID" "$OLDHP" "$LOCKPID" "$FAKEHP"; do
    [ -z "$pid" ] || kill -TERM "$pid" 2>/dev/null || true
  done
  rmdir "$LOCK"
  rm -rf "$T"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
pass() { PASS=$((PASS+1)); echo "  ✅ $1"; }
fail() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
has() { grep -q "$1" "$FLOG" && pass "$2" || fail "$2"; }
hasnt() { if [ -r "$FLOG" ] && ! grep -q "$1" "$FLOG"; then pass "$2"; else fail "$2"; fi; }
stop_agent() {
  kill -"${1:-INT}" "$AGENT_PID" || { fail "agent already stopped"; exit 1; }
  for _ in {1..160}; do
    if ! kill -0 "$AGENT_PID" 2>/dev/null; then
      wait "$AGENT_PID" || fail "abnormal exit"
      AGENT_PID=
      return
    fi
    sleep .1
  done
  fail "shutdown timeout"
  exit 1
}
# Virtual display counter (vendor 0x4F44 = OmniDisplay)
cat > "$T/count.swift" <<'EOF'
import CoreGraphics
var c: UInt32 = 0
CGGetActiveDisplayList(0, nil, &c)
var n = 0
if c > 0 {
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(c))
    CGGetActiveDisplayList(c, &ids, &c)
    for i in ids.prefix(Int(c)) where CGDisplayVendorNumber(i) == 0x4F44 { n += 1 }
}
print(n)
EOF
swiftc -j 4 -o "$T/count" "$T/count.swift" || exit 1
vd_count() { "$T/count"; }
if pgrep -x OmniDisplay >/dev/null || pgrep -x OmniDisplayAgent >/dev/null || [ "$(vd_count)" != 0 ]; then
  echo "An existing service or display is in use. Integration tests did not change it."
  exit 2
fi
core=()
for src in "$M"/*.swift; do
  [[ $src == */main.swift ]] || core+=("$src")
done
cp tests/network.swift "$T/main.swift" || exit 1
swiftc -j 4 -swift-version 5 -o "$T/network" "${core[@]}" "$T/main.swift" || exit 1
swiftc -j 4 -D INTEGRATION_TEST -swift-version 5 -o "$BIN" "$M"/*.swift || exit 1
export HOME="$T/home" CFFIXED_USER_HOME="$T/home" OMNIDISPLAY_LOG_LEVEL=info
STATE="$HOME/Library/Application Support/OmniDisplay"
mkdir -p "$STATE" "$HOME/Library/Preferences" || exit 1
OMNIDISPLAY_LOG="$T/network.log" "$T/network" || exit 1
start_agent() {
  OMNIDISPLAY_LOG="$1" "$BIN" --w "$2" --h "$3" --no-usb "${@:4}" >"$T/output" 2>&1 &
  AGENT_PID=$!
}
start_agent "$FLOG" 1024 768
for _ in {1..30}; do grep -q 'virtual display ready' "$FLOG" 2>/dev/null && break; sleep 1; done
kill -0 "$AGENT_PID" || { cat "$T/output"; exit 1; }
pass "Agent alive"
[ -f "$STATE/vd-state.json" ] || { cat "$FLOG"; fail "isolated state missing"; exit 1; }
echo "-- Components ready --"
sleep 4
has "virtual display ready" "VD created"
has "TCP+TLS listener" "Control channel"
has "QUIC datagram listener" "Video channel (QUIC)"
has "USB polling disabled" "USB isolation (--no-usb)"
has "SIGPIPE: ignored" "[regression] SIGPIPE immunity (2026-11-04 USB tunnel RST process-kill bug)"

# 4) Simulated receiver: full protocol chain
echo "-- Protocol chain (simulated device) --"
if python3 tests/smoke-client.py "$FLOG" "$T/network" > "$T/client.log" 2>&1; then
  pass "client full flow"
  cat "$T/client.log" | sed 's/^/    /'
else
  fail "client full flow"
  cat "$T/client.log" | sed 's/^/    /'
fi

# 5) Streaming verification (mini 1024x768 VD; letterbox mode: stream size = full VD frame, no crop)
echo "-- Streaming --"
sleep 3
has "STREAMING START" "Entered STREAMING"
has "full=1024x768 (letterbox full-frame)" "Letterbox full-frame stream started"
has "start re-entered while streaming" "[regression] re-entered start forces keyframe (no pipeline restart)"
hasnt "encoder started 1024x472" "[regression] letterbox mode does not crop"
has "encoder started 1024x768" "Encoder started at full VD size"
# SCK is change-driven: 0 frames on a static virtual display is normal; only assert no capture errors
if grep -q "cap.*FATAL\|stream STOPPED" "$FLOG"; then fail "Capture error-free"; else pass "Capture error-free"; fi
if grep "stats" "$FLOG" | tail -3 | grep -qEv "cap=0 enc=0"; then pass "frames flowing (content changing)"; else echo "  info: 0 frames (virtual display static; normal)"; fi

# Input path (down/up/scroll from smoke-client must be counted and injected by the Mac)
has "inDown=1"     "[regression] input path counter inDown"
has "inUp=1"       "[regression] input path counter inUp"
has "inScroll=1"   "[regression] input path counter inScroll"
# Sum over stats intervals in case a press and release straddle a timer tick.
if awk '/\[stats\]/ {
    for (i=1; i<=NF; i++) {
        split($i, field, "=")
        if (field[1] == "inRDown") down += field[2]
        if (field[1] == "inRUp") up += field[2]
    }
} END { exit !(down == 2 && up == 2) }' "$FLOG"; then
  pass "[regression] two right-clicks logged independently of left-clicks"
else
  fail "[regression] expected two inRDown and two inRUp events"
fi

# No accumulation while running: exactly 1 OmniDisplay virtual display at any time (acceptance criterion 2)
VD_NOW=$(vd_count)
[ "$VD_NOW" = "1" ] && pass "[regression] exactly 1 virtual display while running (helper architecture, no accumulation)" || fail "[regression] exactly 1 virtual display while running (saw $VD_NOW)"

# 6) Regression red lines (historical bug assertions)
echo "-- Regression red lines --"
# A similarly named unrelated process must survive all lifecycle tests.
python3 -c 'import time; time.sleep(180)' --vd-helper-fake &
FAKEHP=$!
hasnt "STREAMING start failed" "[regression] no streaming startup failures"
# Count actual failed attempts rather than only the final exhaustion message.
VD_FAIL_COUNT=$(grep -c 'attempt_failed' "$FLOG")
if [ "$VD_FAIL_COUNT" -eq 0 ]; then
  pass "[regression] VD created in one shot, no failures no retries"
elif [ "$VD_FAIL_COUNT" -eq 1 ] && grep -q "virtual display ready" "$FLOG"; then
  pass "[regression] VD failed once then recovered"
else
  fail "[regression] VD creation failed without recovery"
fi
hasnt "helper timeout"    "[regression] VD creation timeout"
if [ "$VD_FAIL_COUNT" -gt 0 ]; then
  grep -q "recovery attempt" "$FLOG" && pass "[regression] rebuild failure retried" || fail "[regression] rebuild failure not retried"
else
  pass "[regression] no rebuild failures"
fi
# Actually pause and resume the owned agent, then require a new stats line.
before=$(wc -l < "$FLOG")
kill -STOP "$AGENT_PID" || exit 1
sleep .25
kill -CONT "$AGENT_PID" || exit 1
for _ in {1..10}; do
  tail -n "+$((before+1))" "$FLOG" | grep -q '\[stats\]' && break
  sleep 1
done
tail -n "+$((before+1))" "$FLOG" | grep -q '\[stats\]' && pass "suspend recovered" || fail "suspend deadlock"
# Acceptance criterion 3: no failure message may ever ask the user to reboot/log out
hasnt "please restart your Mac" "[regression] never suggests restarting the Mac"
# Helper-architecture assertion: the VD is held by a helper process
has "held by helper process"     "[regression] VD held by helper process"
# New strategy: system snapshot instrumentation (three observation layers)
has "vdsnap"              "[regression] system snapshot observability (vdsnap)"
has "ensure_create"      "[regression] snapshot before creation"

# -- Circuit-breaker cooldown regression (new strategy: ensure skips creation for 60s after a full failure; anti-spam) --
echo "-- Circuit-breaker cooldown --"
stop_agent
pass "graceful exit"
has "SIGTERM helper" "[regression] SIGTERM sent to helper on stop"
[ ! -f "$STATE/vd-state.json" ] && pass "owned registry cleared" || fail "stale registry"
[ "$(vd_count)" = 0 ] && pass "virtual display unregistered after service stop" || fail "display leftover"

# Inject cooldown through the test process's argument domain only.
start_agent "$T/cooldown" 1024 768 -omnidisplay.vd.failStreak 1 -omnidisplay.vd.lastFailAt "$(date +%s)"
sleep 4
grep -q "circuit-breaker cooldown" "$T/cooldown" && pass "full failure cooldown" || fail "cooldown"
if grep -q "virtual display ready" "$T/cooldown"; then fail "VD during cooldown"; else pass "no VD during cooldown"; fi
stop_agent
python3 - "$STATE/vd.lock" <<'PY' &
import fcntl, sys, time
with open(sys.argv[1], "a") as f:
    fcntl.flock(f, fcntl.LOCK_EX)
    time.sleep(7)
PY
LOCKPID=$!
sleep 1
export OMNIDISPLAY_VD_LOCK_TIMEOUT=2
start_agent "$T/lock" 1024 768
sleep 4
grep -q "holds the lock" "$T/lock" && pass "cross-process lock" || fail "cross-process lock"
if grep -q "virtual display ready" "$T/lock"; then fail "VD despite lock"; else pass "no VD while locked"; fi
stop_agent
wait "$LOCKPID"
LOCKPID=
unset OMNIDISPLAY_VD_LOCK_TIMEOUT

# -- Resolution-change rebuild regression (runs after the main flow so the world is clean) --
# Scenario: last session left a 1024x768 VD + registry; the user changes the setting to 1280x960 and starts the service
echo "-- Resolution rebuild --"
"$BIN" --vd-helper --w 1024 --h 768 --product 4660 --serial 777 >"$T/helper.json" 2>/dev/null &
OLDHP=$!
# Wait for the helper to finish creating (up to 12s: includes the clean-world wait)
for _ in {1..12}; do [ "$(vd_count)" = "1" ] && break; sleep 1; done
[ "$(vd_count)" = "1" ] || { fail "[regression] old-size VD ready (precondition)"; kill -9 $OLDHP 2>/dev/null; }
python3 - "$OLDHP" "$BIN" "$STATE/vd-state.json" <<'PY'
import json, sys
with open(sys.argv[3], 'w') as out:
    json.dump(dict(pid=int(sys.argv[1]), displayID=0, product=4660, serial=777,
                   w=1024, h=768, helperPath=sys.argv[2], helperStart=0.0), out)
PY
start_agent "$T/rebuild" 1280 960
for _ in {1..30}; do grep -q "virtual display ready 1280x960" "$T/rebuild" 2>/dev/null && break; sleep 1; done
# 30s budget: includes the staleAdopted path ColorSync unregister XPC (~4.4s measured; fire-and-forget with a 6s wait cap)
grep -q "rebuild after gates pass" "$T/rebuild" && pass "[regression] resolution change unregisters the old-size VD" || fail "[regression] resolution change unregisters the old-size VD"
grep -q "ColorSync unregister submitted" "$T/rebuild" && pass "[regression] identity-rotating rebuild submits ColorSync unregister (anti-ghost, issue #11)" || fail "[regression] identity-rotating rebuild submits ColorSync unregister"
grep -q "virtual display ready 1280x960" "$T/rebuild" && pass "[regression] new size 1280x960 rebuilt and ready" || fail "[regression] new size rebuilt and ready"
VD_NOW=$(vd_count)
[ "$VD_NOW" = "1" ] && pass "[regression] no accumulation during rebuild" || fail "[regression] no accumulation during rebuild（$VD_NOW）"
kill -0 $OLDHP 2>/dev/null && fail "old helper unregistered" || pass "old helper unregistered"
stop_agent TERM
grep -q "SIGTERM — shutting down" "$T/rebuild" || fail "SIGTERM did not run orderly shutdown"
[ ! -f "$STATE/vd-state.json" ] || fail "SIGTERM left registry state"
pass "rebuilt agent exits gracefully on SIGTERM"
kill -0 "$FAKEHP" && pass "unrelated helper survives" || fail "unrelated helper was killed"
if pgrep -f "^$BIN" >/dev/null; then fail "test process left over"; else pass "agent and helper exited"; fi
VD_NOW=$(vd_count)
[ "$VD_NOW" = "0" ] && pass "[regression] rebuild flow ends with VD cleanly unregistered" || fail "[regression] rebuild leftover ($VD_NOW)"

echo ""
echo "=== Result: $PASS passed / $FAIL failed ==="
if [ "$FAIL" -ne 0 ]; then tail -80 "$FLOG"; exit 1; fi
