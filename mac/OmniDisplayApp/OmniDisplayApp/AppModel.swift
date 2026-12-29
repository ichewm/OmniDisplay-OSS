// AppModel.swift — App state hub (v0.6: realtime metrics / permissions / auto-start)
import SwiftUI
import ApplicationServices
import CoreGraphics
import ScreenCaptureKit
import ServiceManagement

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    let pairing = PairingManager()
    private(set) var runtime: AgentRuntime?
    /// In-process configuration restarts reuse the display. Stop and Quit
    /// unregister it by shutting down its dedicated helper.
    private let vdService = VDService()
    // Sequence listener startup, pipeline teardown and display requests
    // without waiting for any of them on AppKit's event loop.
    private let lifecycle = DispatchQueue(label: "omnidisplay.lifecycle")
    private(set) var isTerminating = false
    private(set) var vdHandle: VDHandle?

    @Published var agentRunning = false
    @Published var usbActive = false
    @Published var liveStats: [String: Int] = [:]
    /// Visual error for virtual-display creation failure (no dialog: panel banner + retry button).
    @Published var serviceError: String?
    @Published private(set) var launchAtLogin = false
    @Published private(set) var loginMessage: String?
    @Published private(set) var streamState: AgentRuntime.StreamState = .idle
    /// Whether the user has made the "launch at login" choice in onboarding (fresh-install reset semantics:
    /// onboarding incomplete and no choice made → proactively unregister legacy SMAppService entries,
    /// letting the wizard's choice decide — otherwise the system-level registration persists across
    /// uninstall/reinstall and a reinstalling user always sees auto-start on with no way to choose, 2026-11-05)
    var launchChoiceMade: Bool {
        get { UserDefaults.standard.bool(forKey: "launchChoiceMade") }
        set { UserDefaults.standard.set(newValue, forKey: "launchChoiceMade") }
    }

    /// Fresh-install reset: onboarding incomplete and no choice made → clear the system's leftover auto-start registration,
    /// making the wizard's final choice the sole decision point. Debounce: once a choice exists, never reset again
    /// (repeated app restarts during onboarding won't flip the user's just-chosen "on" back off).
    private func resetAutoStartForFreshInstallIfNeeded() {
        guard !onboardingCompleted, !launchChoiceMade else { return }
        if SMAppService.mainApp.status == .enabled {
            try? SMAppService.mainApp.unregister()
            AgentLog.shared.info("app", "fresh install: unregistered legacy login-item (user will choose again in onboarding)")
        }
    }
    @Published var permScreen = false
    @Published var permAX = false
    @Published var showOnboarding = false
    /// Screen-recording permission at process start (for the wizard's "restart needed after granting" logic).
    let permScreenAtLaunch: Bool
    private var permTimer: Timer?

    @AppStorage("fps") var fps: Int = 60
    @AppStorage("quality") var quality: String = "balanced"

    var hasClient: Bool {
        streamState == .streaming && (liveStats["usb"] == 1 || liveStats["quic"] == 1)
    }
    /// The actually-active client (reported at hello; nil when all channels drop).
    /// Before v0.8 this wrongly used pairing.trusted.last (the last paired device), showing iPhone while an iPad was connected;
    /// the green dot matches by fingerprint (name matching lights up all identically-named devices).
    @Published var activeClientName: String?
    @Published var activeClientFp: String?

    var statusIcon: String {
        if !agentRunning { return "display" }
        if usbActive { return "display.and.arrow.down" }
        return "display"
    }

    var autoStart: Bool {
        return UserDefaults.standard.object(forKey: "autoStart") as? Bool ?? true
    }
    init() {
        // The startup snapshot uses a real SCK check (async, may not be ready before the first frame; preflight provides the initial value).
        permScreenAtLaunch = CGPreflightScreenCaptureAccess()
        AgentLog.shared.info("app", "=== OmniDisplay App started (menu bar mode) ===")
        // Helper unexpected death (external kill): stop the pipeline then auto-restart once (a second failure reports an explicit error; no looping).
        vdService.onUnexpectedDeath = { [weak self] in
            self?.handleUnexpectedVDDeath()
        }
        // Fresh-install reset of legacy auto-start registrations (at the end of init: all stored properties initialized;
        // assigning @Published inside init doesn't trigger didSet, so reset first then read the real state).
        resetAutoStartForFreshInstallIfNeeded()
        refreshLoginStatus()
        startLockObserving()
    }

    // MARK: - First-launch onboarding

    var onboardingCompleted: Bool {
        UserDefaults.standard.bool(forKey: "onboardingCompleted")
    }

    /// Show the wizard on first launch or when permissions are missing (called at app startup).
    func maybeShowOnboarding() {
        refreshPermissions()
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        let screen = permScreen ? "OK" : "missing"
        let accessibility = permAX ? "OK" : "missing"
        let preflight = permScreenPreflight ? "OK" : "NO"
        AgentLog.shared.info("app", "permission snapshot screen=\(screen) ax=\(accessibility) preflight=\(preflight) build=\(build) pid=\(getpid())")
        let show = !onboardingCompleted || !permScreen || !permAX
        AgentLog.shared.info("app", "onboarding decision completed=\(onboardingCompleted) screen=\(permScreen) ax=\(permAX) -> \(show ? "show wizard" : (autoStart ? "autostart" : "no autostart"))")
        if show {
            showOnboarding = true
            startPermissionWatch()
            // Product-level fix (2026-11-04): orphan virtual displays MUST be swept when the service won't start.
            // An orphan VD is only useful right before the service starts (instant adoption); with the service down it
            // swallows new windows (measured: the Settings window got assigned to the virtual display, invisible on all physical screens).
            // The keep-helper optimization only pays off at the next service start, benefiting ensure's adoption path.
            vdService.cleanupOrphanDisplays()
        } else if autoStart {
            startAgent()
        }
    }

    /// Reopen the permission wizard (sole entry: the "Fix" button on the panel's permission warning bar, visible when missing;
    /// the bottom "Re-run wizard" button was removed 2026-11-04).
    /// pendingPermJump: on wizard onAppear, jump straight to the first ungranted page (the old version dead-ended on page 4).
    @Published var pendingPermJump = false
    func rerunOnboarding() {
        pendingPermJump = true
        showOnboarding = true
        startPermissionWatch()
        AppDelegate.active?.showOnboardingWindow(reset: true)
    }

    var permissionsReady: Bool { permScreen && permAX }

    @Published var isStarting = false

    func completeOnboarding() {
        UserDefaults.standard.set(true, forKey: "onboardingCompleted")
        launchChoiceMade = true   // finishing the wizard counts as having chosen (incl. "Later" = skip with default)
        showOnboarding = false
        startPermissionWatch()
        // No auto-start with incomplete permissions (avoids mysterious failures) — the panel has a fix entry.
        if permissionsReady && autoStart && !agentRunning {
            startAgent()
        } else if !permissionsReady {
            AgentLog.shared.info("app", "permissions incomplete; skipping autostart -> sweeping orphan virtual displays (prevents window swallowing)")
            vdService.cleanupOrphanDisplays()
        }
        AppDelegate.active?.closeOnboardingWindow()
    }

    /// Restart the app (only for permission-refresh scenarios; the VD lifecycle no longer depends on restarts).
    func requestRelaunch() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Pass the bundle as data, including when its path contains a quote.
        task.arguments = ["-c", #"while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; open "$2""#,
                          "relaunch", String(getpid()), Bundle.main.bundlePath]
        try? task.run()
        NSApp.terminate(nil)
    }

    // MARK: - Permission watcher (low-frequency polling: granted -> auto-continue, revoked -> downgrade notice)
    // 5s interval (was 0.5s -> saves ~1.5% CPU; permission changes are rare, a 5s detection delay is negligible).

    func startPermissionWatch() {
        guard permTimer == nil else { return }
        let t = Timer(timeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshPermissions() }   // preflight only, zero dialogs
        }
        RunLoop.main.add(t, forMode: .common)
        permTimer = t
        refreshPermissions()
    }

    /// UI truth: preflight true is trusted directly; when false, use the last real SCK result
    /// (SCK queries pop a system dialog without permission — never put them in a polling loop).
    private var permScreenPreflight = false
    private var lastSCKCheck = Date.distantPast

    /// Permission refresh: preflight only (any active SCK query may trigger a system dialog without permission,
    /// causing a "dialog -> handle -> window activates -> query again -> dialog again" loop — a trap already stepped in; don't reintroduce).
    func refreshPermissions() {
        permAX = AXIsProcessTrusted()
        let pf = CGPreflightScreenCaptureAccess()
        let wasOK = permScreen
        permScreenPreflight = pf
        if pf { permScreen = true }
        // preflight dropped to false while the service runs -> permissions may have been revoked; stop the service (the real state is verified at startup).
        if wasOK && !pf && agentRunning {
            AgentLog.shared.warn("app", "preflight turned false -> stopping service pending verification")
            stopAgent()
        }
    }

    // MARK: - Agent control (virtual display = helper process; the main-thread red line applies only inside the helper)

    // The effective config snapshotted at agent start (for the "not applied" reminder).
    private(set) var effectiveConfig: (res: String, fps: Int, quality: String)?
    /// Last VD rebuild moment (anti-rotation-oscillation: no repeated rebuilds within 10s).
    private var lastVDResizeAt = Date.distantPast

    /// Start generation (review fix: an old ensure callback masquerading as a new result / wrongly killing the new-generation VD race).
    private var startGeneration = 0

    // MARK: - Unexpected display loss
    /// Historical unexpected-death moments (epoch seconds; the window is VDPolicy.deathBackoffWindow).
    private var unexpectedDeathEpochs: [Double] = []
    /// Self-heal restart ticket: manual start/stop bumps it, voiding in-flight delayed restarts (preventing a leftover closure from pulling the service back after the user pressed "Stop"); the unexpected-death path captures the current ticket and verifies it unchanged before executing.
    /// Initialized to 1: avoids meaningless equality with Int's default 0.
    private var deathRestartTicket = 1

    /// Delay recovery while the display list is empty during a session switch.
    /// Repeated losses within the backoff window require a manual restart.
    private func handleUnexpectedVDDeath() {
        guard agentRunning else { return }
        let now = Date().timeIntervalSince1970
        unexpectedDeathEpochs = VDPolicy.recentDeaths(unexpectedDeathEpochs + [now], now: now)
        guard VDPolicy.shouldAutoRestart(deathEpochs: unexpectedDeathEpochs, now: now) else {
            AgentLog.shared.error("app", "virtual display vanished \(VDPolicy.deathBackoffLimit)+ times within \(Int(VDPolicy.deathBackoffWindow / 60)) minutes -> auto-restart stopped (anti-storm); awaiting manual start")
            serviceError = "虚拟屏反复被系统拆毁，已停止自动恢复——请稍后在面板手动启动服务"
            stopPipeline()
            return
        }
        // Session-switch-aware delay (fix 3): all-empty list -> cooldown; non-empty -> immediate.
        let activeCount = VirtualDisplayController.activeIDs().count
        let delay = VDPolicy.rebuildDelay(activeDisplayCount: activeCount)
        if delay > 0 {
            AgentLog.shared.warn("app", "virtual display vanished with an all-empty CG display list (lock/unlock session switch) -> auto-restarting service in \(Int(delay))s")
        } else {
            AgentLog.shared.warn("app", "virtual display vanished unexpectedly -> auto-restarting service once")
        }
        // The helper was already killed by VDService's unexpected-death cleanup (identity released); no killVD needed.
        stopPipeline()
        deathRestartTicket += 1
        let ticket = deathRestartTicket
        Task { @MainActor in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            // Ticket mismatch = the user manually started/stopped in between -> this self-heal is void;
            // agentRunning double-check: don't double-start if the user already started.
            guard deathRestartTicket == ticket, !agentRunning else { return }
            if delay > 0 {
                AgentLog.shared.info("app", "session-switch cooldown \(Int(delay))s elapsed -> restarting service")
            }
            startAgent()
        }
    }

    // MARK: - Lock and unlock
    // Release the display at lock time to maximize the time available for
    // WindowServer to release its identity before the next registration.

    /// Whether the session is currently locked (maintained by lock/unlock notifications).
    private var screenLocked = false
    /// Proactive avoidance active: already torn down for lock, owing one unlock rebuild.
    private var lockTeardownActive = false
    /// Last lock moment (for log attribution).
    private var lastLockAt = Date.distantPast
    private var lockObservers: [NSObjectProtocol] = []

    private func startLockObserving() {
        guard lockObservers.isEmpty else { return }
        let center = DistributedNotificationCenter.default()
        let locked = center.addObserver(forName: Notification.Name("com.apple.screenIsLocked"),
                                        object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleScreenLocked() }
        }
        let unlocked = center.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"),
                                          object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleScreenUnlocked() }
        }
        lockObservers = [locked, unlocked]
        AgentLog.shared.info("app", "proactive lock avoidance armed (screenIsLocked/Unlocked observers)")
    }

    /// Screen locked: proactively unregister the virtual display cleanly (ahead of the system's session-switch teardown).
    private func handleScreenLocked() {
        screenLocked = true
        lastLockAt = Date()
        // Only avoid when the service is running (or starting); already in an avoidance cycle or the service is down -> nothing to do.
        guard agentRunning || isStarting, !lockTeardownActive else { return }
        lockTeardownActive = true
        deathRestartTicket += 1   // void in-flight delayed self-heals (proactive avoidance owns this cycle).
        // Log the audit-critical info: which identity was torn down (serial unchanged after the unlock rebuild = reuse succeeded).
        let ident = vdHandle.map { " (identity product=0x\(String($0.product, radix: 16)) serial=\($0.serial), display=\($0.displayID))" } ?? " (no VD handle)"
        AgentLog.shared.warn("app", "screen locked -> proactively destroying virtual display \(ident) (ahead of the session-switch teardown; identity releases from now, attempt-1 should reuse on unlock, no more ICC growth)")
        stopAgent()   // clean path: SIGTERM the helper + confirm the display is gone (the identity comes back; no ColorSync unregister).
    }

    /// Screen unlocked: rebuild the service after a delay (avoiding display-subsystem transients right at unlock).
    private func handleScreenUnlocked() {
        screenLocked = false
        guard lockTeardownActive else { return }
        let lockedSec = Int(Date().timeIntervalSince(lastLockAt))
        AgentLog.shared.info("app", "screen unlocked (locked \(lockedSec)s) -> rebuilding service in \(Int(VDPolicy.unlockRebuildDelay))s")
        deathRestartTicket += 1
        let ticket = deathRestartTicket
        Task { @MainActor in
            if VDPolicy.unlockRebuildDelay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(VDPolicy.unlockRebuildDelay * 1_000_000_000))
            }
            // Locked again during the delay (rapid lock/unlock cycles): the obligation stands; reschedule at the next unlock.
            if self.screenLocked { return }
            // Ticket mismatch = the user manually started/stopped, or a new avoidance cycle began → that path owns the obligation now.
            self.lockTeardownActive = false
            guard ticket == self.deathRestartTicket, !self.agentRunning else { return }
            // Audit baseline: the ColorSync profile count before rebuild (stays flat if identity reuse succeeds; +1 = identity rotated).
            let icc = (try? FileManager.default.contentsOfDirectory(atPath: "/Library/ColorSync/Profiles/Displays"))?
                .filter { $0.hasPrefix("OmniDisplay") && $0.hasSuffix(".icc") }.count ?? -1
            AgentLog.shared.info("app", "unlock rebuild: restarting service (locked \(lockedSec)s; ColorSync profile count before rebuild = \(icc); stays flat if identity reuse succeeds)")
            self.startAgent()
        }
    }

    func startAgent() {
        guard !isTerminating, !isStarting else { return }
        deathRestartTicket += 1   // manual/config start -> void any in-flight delayed self-heal (prevents double starts).
        // Check permissions before creating a display that cannot be captured.
        guard permissionsReady else {
            AgentLog.shared.warn("app", "service start blocked: permissions incomplete (screen=\(permScreen) ax=\(permAX)) -> routing to onboarding; no virtual display created")
            serviceError = nil
            rerunOnboarding()   // pendingPermJump jumps straight to the first ungranted page.
            return
        }
        AgentLog.shared.info("app", "startAgent permission snapshot screen=" + (permScreen ? "OK" : "missing") + " ax=" + (permAX ? "OK" : "missing"))
        // Idempotent restart: stop the old pipeline but keep the virtual display (a live helper is reused directly; Stop Service and Quit both unregister).
        if runtime != nil { stopPipeline() }
        isStarting = true
        serviceError = nil
        let w = 1920, h = 1440   // initial VD size (auto-matches the device's screen aspect once connected).
        let bitrate = quality == "retina" ? 25_000_000 : (quality == "balanced" ? 12_000_000 : 8_000_000)
        effectiveConfig = ("1920x1440", fps, quality)
        // Virtual display: spawn/adopt the helper asynchronously (never blocks the main thread; bounded retries then an error).
        startGeneration += 1
        let gen = startGeneration
        lifecycle.async { [weak self, service = vdService] in
            service.ensure(w: w, h: h) { [weak self] handle in
                Task { @MainActor in
                    guard let self = self else { return }
                    // Generation mismatch = a late callback from an older start: drop silently (VDService state belongs to the new generation;
                    // if the user already stopped, stopAgent's shutdown handled unregistration — no action needed here).
                    guard self.startGeneration == gen else { return }
                    // The user hit stop in between (isStarting reset) -> drop this result and unregister the just-spawned helper.
                    guard self.isStarting, self.runtime == nil else {
                        if handle != nil { self.vdService.shutdown() }
                        return
                    }
                    guard let handle = handle else {
                        self.isStarting = false
                        self.agentRunning = false
                        self.serviceError = "虚拟屏资源暂时不可用，请稍后再试"
                        AgentLog.shared.error("app", "virtual display unavailable; service not started (helper retries exhausted; retry later, no system restart needed)")
                        return
                    }
                    self.vdHandle = handle
                    self.startRuntime(w: w, h: h, bitrate: bitrate)
                }
            }
        }
    }

    private func startRuntime(w: Int, h: Int, bitrate: Int) {
        let rt = AgentRuntime(options: .init(w: w, h: h, fps: fps,
                                             bitrate: bitrate, maxBitrate: bitrate),
                              pairing: pairing, vd: vdHandle)
        // Device-aspect-driven VD sizing: the virtual display IS a monitor and should match the device screen.
        // Best practice: prefer a mode switch (0.1s); verify after 2s and automatically degrade to a rebuild (2-3s) if ineffective.
        var callbacks = AgentRuntime.Callbacks()
        callbacks.onVDResize = { [weak self, weak rt] w, h in
            Task { @MainActor in
                guard let self, let rt, self.runtime === rt else { return }
                // Debounce: no repetition within 1.5s.
                guard Date().timeIntervalSince(self.lastVDResizeAt) > 1.5 else { return }
                self.lastVDResizeAt = Date()
                if self.vdService.switchMode(w: w, h: h) {
                    AgentLog.shared.info("app", "VD mode switch -> \(w)x\(h) (command sent; verifying in 2s)")
                    // Verify after 2s: the applySettings private API may not support runtime mode switches.
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard self.runtime === rt else { return }
                    let ok = await self.vdService.verifyMode(w: w, h: h)
                    guard self.runtime === rt else { return }
                    if ok {
                        AgentLog.shared.info("app", "VD mode switch effective \(w)x\(h) OK")
                    } else {
                        AgentLog.shared.warn("app", "VD mode switch ineffective (applySettings may not support runtime switching) -> degrading to rebuild")
                        self.rebuildVD(w: w, h: h, rt: rt)
                    }
                } else {
                    // The adopted helper has no stdin pipe -> rebuild directly.
                    AgentLog.shared.info("app", "device aspect \(w)x\(h) -> helper has no pipe; rebuilding virtual display")
                    self.rebuildVD(w: w, h: h, rt: rt)
                }
            }
        }
        callbacks.onStreamState = { [weak self, weak rt] state in
            Task { @MainActor in
                guard let self, let rt, self.runtime === rt else { return }
                self.streamState = state
            }
        }
        callbacks.onStats = { [weak self, weak rt] stats in
            Task { @MainActor in
                guard let self, let rt, self.runtime === rt else { return }
                self.liveStats = stats
                self.usbActive = stats["usb"] == 1
            }
        }
        callbacks.onClient = { [weak self, weak rt] c in
            Task { @MainActor in
                guard let self, let rt, self.runtime === rt else { return }
                self.activeClientName = c?.name
                self.activeClientFp = c?.fp
            }
        }
        runtime = rt
        lifecycle.async { [callbacks, weak self] in
            let result = rt.start(callbacks: callbacks)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.runtime === rt, !self.isTerminating else { return }
                self.isStarting = false
                switch result {
                case .success:
                    self.agentRunning = true
                    AgentLog.shared.info("app", "agent started")
                case .failure(let failure):
                    self.serviceError = failure.guidance
                    AgentLog.shared.error("app", "agent failed to start: \(failure)")
                    self.stopAgent()
                }
            }
        }
    }

    func restartAgent() {
        stopPipeline()   // config-change restart: keep the virtual display, avoiding pointless unregister/rebuild cycles.
        startAgent()
    }

    /// Remove a paired device (UI entry): delete the record + kick the line immediately.
    /// Deleting only the record lets the device linger until a natural disconnect (measured issue 2026-11-03);
    /// after the kick the device reconnects -> the pairing confirmation pops again (the token died with the record).
    func removeDevice(_ dev: PairingManager.Device) {
        pairing.remove(fingerprint: dev.fingerprint)
        runtime?.kickDevice(fp: dev.fingerprint)
        clearClientIfRemoved(dev.fingerprint)
        AgentLog.shared.info("app", "removed paired device")
    }

    func clearClientIfRemoved(_ fp: String) {
        if activeClientFp == fp {
            activeClientFp = nil
            activeClientName = nil
        }
    }

    /// Repeated Quit requests share one outstanding AppKit reply.
    func prepareForTermination(_ reply: @escaping @MainActor @Sendable (Bool) -> Void) {
        guard !isTerminating else { return }
        isTerminating = true
        lockTeardownActive = false
        stopAgent { [weak self] stopped in
            if !stopped { self?.isTerminating = false }
            reply(stopped)
        }
    }

    func stopAgent(completion: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        stopPipeline()
        vdHandle = nil
        lifecycle.async { [vdService] in
            vdService.shutdown { ok in
                // terminateLater runs AppKit's modal loop, sometimes inside a main-queue
                // callback. A second main-queue dispatch would wait for that callback.
                RunLoop.main.perform(inModes: [.common, .modalPanel]) {
                    AgentLog.shared.info("app", ok ? "service stopped, virtual display unregistered"
                                                    : "service stopped, virtual display removal unconfirmed")
                    MainActor.assumeIsolated { completion?(ok) }
                }
            }
        }
    }

    private func stopPipeline() {
        startGeneration += 1
        usbActive = false
        deathRestartTicket += 1   // manual/config stop -> void any in-flight delayed self-heal (prevents the service being pulled back after a stop).
        if let runtime { lifecycle.async { runtime.stop() } }
        runtime = nil
        agentRunning = false
        isStarting = false
        streamState = .idle
        liveStats.removeAll()
        activeClientName = nil
        activeClientFp = nil
    }

    /// Rebuild the VD (fallback for a failed mode switch or a pipe-less helper).
    private func rebuildVD(w: Int, h: Int, rt: AgentRuntime) {
        vdService.clearCooldown()   // device-driven proactive rebuilds are exempt from the breaker (a user action, not a failure retry).
        vdService.ensure(w: w, h: h) { [weak self] handle in
            Task { @MainActor in
                guard let self = self, self.runtime === rt, let handle = handle else { return }
                self.vdHandle = handle
                rt.updateVD(handle)
            }
        }
    }



    // MARK: - Launch at login

    static func loginStatus(_ status: SMAppService.Status, requested: Bool? = nil) -> (Bool, String?) {
        if status == .requiresApproval {
            return (false, "请在系统设置 → 通用 → 登录项与扩展中允许 OmniDisplay。")
        }
        let enabled = status == .enabled
        if let requested, requested != enabled {
            return (enabled, "未能更改登录项，请检查应用位置和系统登录项设置。")
        }
        return (enabled, nil)
    }

    func refreshLoginStatus(requested: Bool? = nil) {
        (launchAtLogin, loginMessage) = Self.loginStatus(SMAppService.mainApp.status, requested: requested)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        do {
            if enabled && service.status == .notRegistered {
                try service.register()
            } else if !enabled && (service.status == .enabled || service.status == .requiresApproval) {
                try service.unregister()
            }
        } catch {
            AgentLog.shared.warn("app", "SMAppService: \(error)")
        }
        refreshLoginStatus(requested: enabled)
    }
}
