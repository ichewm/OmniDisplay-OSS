// Recovery policy shared by the menu app, CLI and policy tests.
// Display lists can be transiently incomplete during session switches.
// Confirm a loss, delay recreation on an empty list and cap repeated retries.

import Foundation

enum VDPolicy {

    /// Require a second observation beyond transient gaps seen during hot-plug.
    /// Total detection latency ≈ monitor period 5s + this interval ≈ 6.5s.
    static let deathConfirmDelay: TimeInterval = 1.5

    /// Session-switch cooldown (seconds): on unexpected death, if the CG display list is
    /// **completely empty** (session-switch signature), delay the self-healing rebuild by
    /// this long — rebuilding immediately would hit the session-switch window (the old
    /// identity may not be released yet, and the session may tear the display down again).
    /// Non-empty list (external helper kill / ordinary flap misjudgment) → rebuild now.
    static let sessionSwitchRebuildDelay: TimeInterval = 10

    /// Rebuild delay after unlock (seconds): right at unlock the display subsystem is
    /// still recovering (physical screen re-enumeration / DPI reconfiguration) and
    /// creating a VD immediately may hit transients. 2s is enough to avoid that and
    /// imperceptible to the user (cf. BetterDisplay's +3s reconnect after wake; used
    /// exclusively by the proactive lock-teardown path, 2026-11-16).
    static let unlockRebuildDelay: TimeInterval = 2

    /// Self-healing backoff window (seconds) and limit: reaching the limit of unexpected
    /// deaths within the window → stop auto-restarting. This is the automated version of
    /// the "same symptom twice → freeze" discipline, preventing teardown storms.
    static let deathBackoffWindow: TimeInterval = 30 * 60
    static let deathBackoffLimit = 3

    /// Rebuild delay after unexpected death: empty list → session-switch cooldown; non-empty → immediate.
    static func rebuildDelay(activeDisplayCount: Int) -> TimeInterval {
        activeDisplayCount == 0 ? sessionSwitchRebuildDelay : 0
    }

    /// Whether self-healing should continue: deaths within the window < limit → true.
    /// deathEpochs are historical death moments (epoch seconds); records outside the
    /// window don't count.
    static func shouldAutoRestart(deathEpochs: [Double], now: Double) -> Bool {
        recentDeaths(deathEpochs, now: now).count < deathBackoffLimit
    }

    /// Trim death timestamps to the window (prevents unbounded growth of the record array).
    static func recentDeaths(_ epochs: [Double], now: Double) -> [Double] {
        epochs.filter { $0 > now - deathBackoffWindow }
    }
}
