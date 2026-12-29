// Linked directly with the production runtime by tests/run-tests.sh.
import Foundation

var pass = 0, fail = 0
func check(_ name: String, _ cond: Bool, _ detail: String = "") {
    if cond { pass += 1; print("  ✅ \(name)") }
    else { fail += 1; print("  ❌ \(name) \(detail)") }
}

func cooldown(_ count: Int, _ last: Date?, _ now: Date,
              base: Double = 60, cap: Double = 120) -> Double {
    VDService.cooldownSeconds(failStreak: count, lastFailAt: last, now: now, base: base, cap: cap)
}

print("-- VD circuit-breaker policy tests --")
let now = Date()

// 1) No failure record -> no cooldown (normal startup unrestricted)
check("no failures -> no cooldown", cooldown(0, nil, now) == 0)
check("streak 0 + last present -> no cooldown", cooldown(0, now, now) == 0)

// 2) One full failure -> 60s cooldown
check("1 full failure -> full cooldown", cooldown(1, now, now) == 60)
check("cooldown decays over time", cooldown(1, now.addingTimeInterval(-30), now) == 30, "got \(cooldown(1, now.addingTimeInterval(-30), now))")
check("cooldown expires to zero", cooldown(1, now.addingTimeInterval(-70), now) == 0)

// 3) >=2 consecutive failures -> 120s breaker (capped)
check("2 full failures -> 120s breaker", cooldown(2, now, now) == 120)
check("5 full failures still capped at 120s", cooldown(5, now, now) == 120)
check("breaker lifts after 130s", cooldown(3, now.addingTimeInterval(-130), now) == 0)

// 4) Parameters adjustable (base/cap injected)
check("custom base/cap", cooldown(4, now, now, base: 30, cap: 90) == 90)
check("custom base respects cap", cooldown(2, now, now, base: 30, cap: 90) == 60)

// 5) Edge: last in the future (clock set back) -> full cooldown, never negative
check("clock setback produces no negative", cooldown(1, now.addingTimeInterval(10), now) >= 60)

print("-- B6 bitrate decision tests --")
// 1) A static screen (both sides low fps) is never degradation (bug regression: bitrate spiral to the floor)
let r1 = AgentRuntime.b6Decide(sent: 2, fps: 2, gaps: 0, deficitStreak: 0, healthySeconds: 0, bitrate: 12000, minBitrate: 1500, maxBitrate: 25000)
check("static: both low fps -> no decay", r1.action == .hold && r1.bitrate == 12000 && r1.deficitStreak == 0, "got \(r1)")
// 2) Single-second fake deficits at still->motion transitions don't decay (bug regression: ±1s report-window misalignment)
let r2 = AgentRuntime.b6Decide(sent: 58, fps: 2, gaps: 0, deficitStreak: 0, healthySeconds: 3, bitrate: 12000, minBitrate: 1500, maxBitrate: 25000)
check("still->motion single-second fake deficit -> no decay", r2.action == .hold && r2.deficitStreak == 1, "got \(r2)")
let r3 = AgentRuntime.b6Decide(sent: 58, fps: 2, gaps: 0, deficitStreak: 1, healthySeconds: 3, bitrate: 12000, minBitrate: 1500, maxBitrate: 25000)
check("fake deficit 2nd second still no decay", r3.action == .hold && r3.deficitStreak == 2, "got \(r3)")
// 3) Sustained deficit into the 3rd second -> decay 30%
let r4 = AgentRuntime.b6Decide(sent: 58, fps: 2, gaps: 0, deficitStreak: 2, healthySeconds: 0, bitrate: 12000, minBitrate: 1500, maxBitrate: 25000)
check("sustained deficit 3s -> decay 30%", r4.action == .decay && r4.bitrate == 8400 && r4.deficitStreak == 0 && r4.healthySeconds == 0, "got \(r4)")
// 4) Packet loss decays immediately (streak-exempt)
let r5 = AgentRuntime.b6Decide(sent: 55, fps: 55, gaps: 3, deficitStreak: 0, healthySeconds: 5, bitrate: 12000, minBitrate: 1500, maxBitrate: 25000)
check("gaps>2 -> immediate decay", r5.action == .decay && r5.bitrate == 8400, "got \(r5)")
let r6 = AgentRuntime.b6Decide(sent: 55, fps: 55, gaps: 2, deficitStreak: 0, healthySeconds: 5, bitrate: 12000, minBitrate: 1500, maxBitrate: 25000)
check("gaps=2 boundary -> no decay", r6.action == .hold, "got \(r6)")
// 5) Reception catches up -> streak resets
let r7 = AgentRuntime.b6Decide(sent: 58, fps: 56, gaps: 0, deficitStreak: 2, healthySeconds: 2, bitrate: 12000, minBitrate: 1500, maxBitrate: 25000)
check("reception catches up -> streak zeroed", r7.action == .hold && r7.deficitStreak == 0, "got \(r7)")
// 6) Healthy ramp: 10s full -> +20%, healthy resets to 5
let r8 = AgentRuntime.b6Decide(sent: 55, fps: 55, gaps: 0, deficitStreak: 0, healthySeconds: 9, bitrate: 12000, minBitrate: 1500, maxBitrate: 25000)
check("10s healthy -> ramp 20%", r8.action == .ramp && r8.bitrate == 14400 && r8.healthySeconds == 5, "got \(r8)")
let r9 = AgentRuntime.b6Decide(sent: 55, fps: 55, gaps: 0, deficitStreak: 0, healthySeconds: 5, bitrate: 12000, minBitrate: 1500, maxBitrate: 25000)
check("under 10s -> no ramp", r9.action == .hold && r9.healthySeconds == 6 && r9.bitrate == 12000, "got \(r9)")
// 7) Ceiling cap / floor
let r10 = AgentRuntime.b6Decide(sent: 55, fps: 55, gaps: 0, deficitStreak: 0, healthySeconds: 9, bitrate: 25000, minBitrate: 1500, maxBitrate: 25000)
check("at ceiling -> no ramp", r10.action == .hold && r10.bitrate == 25000, "got \(r10)")
let r11 = AgentRuntime.b6Decide(sent: 55, fps: 10, gaps: 5, deficitStreak: 0, healthySeconds: 0, bitrate: 1500, minBitrate: 1500, maxBitrate: 25000)
check("decay never breaks the floor", r11.action == .decay && r11.bitrate == 1500, "got \(r11)")
// 8) No local output (static/not streaming): any received fps is not degradation
let r12 = AgentRuntime.b6Decide(sent: 0, fps: 0, gaps: 0, deficitStreak: 0, healthySeconds: 0, bitrate: 12000, minBitrate: 1500, maxBitrate: 25000)
check("sent=0 never decays", r12.action == .hold, "got \(r12)")

// —— VDPolicy (issue #10 fix) tests compiled against the real implementation
//     (this file is concatenated with VDPolicy.swift — no more inline reference;
//     divergence = compile failure/assertion failure, zero drift risk) ——
print("-- VD unexpected-death policy tests (issue #10) --")
// 1) Session-switch cooldown: all-empty list -> delay; non-empty -> immediate (issue #10 logged displays:[] twice)
check("rebuildDelay: all-empty list (session switch) -> delay \(Int(VDPolicy.sessionSwitchRebuildDelay))s",
      VDPolicy.rebuildDelay(activeDisplayCount: 0) == VDPolicy.sessionSwitchRebuildDelay)
check("rebuildDelay: physical only (1) -> rebuild immediately",
      VDPolicy.rebuildDelay(activeDisplayCount: 1) == 0)
check("rebuildDelay: physical + VD (2) -> rebuild immediately",
      VDPolicy.rebuildDelay(activeDisplayCount: 2) == 0)
// 2) Self-heal backoff: reaching the limit within the window -> stop auto-restart (anti-storm)
check("backoff: no death record -> allow", VDPolicy.shouldAutoRestart(deathEpochs: [], now: 10_000))
check("backoff: 2 within window -> allow", VDPolicy.shouldAutoRestart(deathEpochs: [9_000, 9_500], now: 10_000))
check("backoff: 3 within window -> deny", !VDPolicy.shouldAutoRestart(deathEpochs: [9_000, 9_500, 9_999], now: 10_000))
check("backoff: old records outside window don't count", VDPolicy.shouldAutoRestart(deathEpochs: [100, 200, 300], now: 10_000))
check("backoff: boundary inside window counts (just inside)", !VDPolicy.shouldAutoRestart(deathEpochs: [8_200.001, 9_000, 9_500], now: 10_000))
check("backoff: boundary outside window doesn't count (just outside)", VDPolicy.shouldAutoRestart(deathEpochs: [8_199.9, 9_000, 9_500], now: 10_000))
// 3) Window trimming (prevents unbounded record growth)
check("recentDeaths: outside window trimmed", VDPolicy.recentDeaths([100, 9_000, 9_500], now: 10_000) == [9_000, 9_500])
// 4) Debounce constraints: > 0 (real flap sample 272ms must be filterable) and <= 5s (bounded detection latency)
check("deathConfirmDelay in (0, 5s]", VDPolicy.deathConfirmDelay > 0 && VDPolicy.deathConfirmDelay <= 5)
check("sessionSwitchRebuildDelay in (5s, 60s] (long enough to clear the switch window, short enough for UX)",
      VDPolicy.sessionSwitchRebuildDelay > 5 && VDPolicy.sessionSwitchRebuildDelay <= 60)
// 5) Unlock rebuild delay (proactive lock avoidance, 2026-11-16): clears unlock transients, imperceptible
check("unlockRebuildDelay in [0, 5s]", VDPolicy.unlockRebuildDelay >= 0 && VDPolicy.unlockRebuildDelay <= 5)

print(fail == 0 ? "RESULT: PASS \(pass)" : "RESULT: FAIL \(pass)/\(pass + fail)")
exit(fail == 0 ? 0 : 1)
