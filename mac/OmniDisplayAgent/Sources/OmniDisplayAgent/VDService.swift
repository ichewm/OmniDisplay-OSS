// VDService.swift — Parent-side virtual display management (helper-process architecture)
//
// A dedicated child owns each display. Reuse a verified surviving helper
// after an abnormal exit, sweep orphans before creation and bound retries.
// Stop and Quit terminate the child and verify that the display disappears.
// The liveness monitor reports unexpected losses to the application.

import Foundation
import CoreGraphics
import ColorSync
import Darwin
import os

/// Parent-side handle to the virtual display owned by the helper process
/// (displayID + helper pid; does not retain the CGVirtualDisplay object).
final class VDHandle: Sendable {
    let displayID: CGDirectDisplayID
    let pid: pid_t
    let product: UInt32
    let serial: UInt32
    let w: Int
    let h: Int
    /// Helper adopted across sessions (parent has no Process object for it; managed by pid).
    let adopted: Bool

    init(displayID: CGDirectDisplayID, pid: pid_t, product: UInt32, serial: UInt32,
         w: Int, h: Int, adopted: Bool) {
        self.displayID = displayID
        self.pid = pid
        self.product = product
        self.serial = serial
        self.w = w
        self.h = h
        self.adopted = adopted
    }

    var isAlive: Bool {
        displayID != kCGNullDirectDisplay &&
        VirtualDisplayController.activeIDs().contains(displayID)
    }

    var bounds: CGRect {
        displayID == kCGNullDirectDisplay ? .zero : CGDisplayBounds(displayID)
    }
}

/// q owns lifecycle state and timer events. Only the cancellation request,
/// in-flight PID and death callback cross queues, protected by locks.
final class VDService: @unchecked Sendable {

    /// Retry policy (tightened 2026-11-03, adopted from external review): 2 attempts total =
    /// initial + 1 recovery. Attempt 1 uses the persisted identity (preserves macOS arrangement
    /// memory); attempt 2 switches to a fresh random identity. No further identity rotation —
    /// under F5 deep occupation a new identity is likely rejected too, and repeated
    /// create/destroy cycles only burden WindowServer (prefer temporary unavailability over
    /// manufacturing a storm).
    private static let maxAttempts = 2
    private static let attemptDelays: [TimeInterval] = [0, 3]
    /// Timeout for one helper from spawn to emitting its result line.
    /// Note: external advice was 10s, but the helper's internal residual wait can take 8s +
    /// ~2s to create; 10s would kill the healthy path → use 20s.
    private static let helperReplyTimeout: TimeInterval = 20
    /// Circuit-breaker cooldown (failure memory across ensure() calls; prevents a creation
    /// storm from user/self-heal repeated attempts): 60s after a full failure; 120s after
    /// ≥2 consecutive failures. While cooling down, ensure() returns nil immediately
    /// (adoption is exempt).
    private static let cooldownBase: TimeInterval = 60
    private static let cooldownCap: TimeInterval = 120

    private let log = AgentLog.shared
    private let q = DispatchQueue(label: "omnidisplay.vdservice")

    private var current: VDHandle?                 // mutated only on q
    private var helperProcess: Process?                 // helper spawned this session (nil if adopted)
    /// Write end of the helper's stdin (mode-switch command channel; nil for adopted
    /// helpers — no pipe, so only rebuild is possible).
    private var helperStdin: Pipe?
    // Hold the lease from before adoption through teardown, not just creation.
    private var lease: Int32?
    private func releaseLease() {
        if let fd = lease { Self.releaseLock(fd); lease = nil }
    }
    deinit { releaseLease() }
    private var ensuring = false
    // Only q touches the handle. Cancellation must also reach a blocked ensure.
    private var cancelled = false
    private var cancelRequested: Bool {
        get { pendingPIDLock.withLock { cancelled } }
        set { pendingPIDLock.withLock { cancelled = newValue } }
    }
    private var unconfirmedDisplay: CGDirectDisplayID?
    private var shuttingDown = false
    /// pid of a helper just spawned by an in-flight ensure (for shutdown to kill immediately).
    /// Written on q, read from caller threads — locked to prevent tearing (review fix 2026-11-03).
    private var pendingHelperPID: pid_t = 0
    private let pendingPIDLock = NSLock()
    private var monitorTimer: DispatchSourceTimer?
    /// In-flight debounce marker: displayID of the first miss;
    /// non-nil while a re-check is pending. Read/written only on q; cleared in
    /// stopMonitorLocked / on handle replacement (stale state must never block the next
    /// death detection).
    private var confirmPendingDeathDisplayID: CGDirectDisplayID?

    /// Invoked on the main thread when the helper dies unexpectedly (display disappears and
    /// it was not an intentional shutdown by this service).
    private let deathHandler = OSAllocatedUnfairLock<(@MainActor @Sendable () -> Void)?>(initialState: nil)
    var onUnexpectedDeath: (@MainActor @Sendable () -> Void)? {
        get { deathHandler.withLock { $0 } }
        set { deathHandler.withLock { $0 = newValue } }
    }

    // MARK: - Own executable (helper = re-exec self)

    static var selfPath: String {
        if let url = Bundle.main.executableURL,
           FileManager.default.isExecutableFile(atPath: url.path) {
            return url.path
        }
        // CLI fallback: argv[0] (may be relative → make absolute)
        var url = URL(fileURLWithPath: CommandLine.arguments[0])
        if !url.path.hasPrefix("/") {
            url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(CommandLine.arguments[0])
        }
        return url.standardizedFileURL.path
    }

    // MARK: - Identity persistence (remember and reuse on success; preserves macOS display arrangement memory)

    private static let idKeyProduct = "omnidisplay.vd.identity.product"
    private static let idKeySerial = "omnidisplay.vd.identity.serial"

    static func loadIdentity() -> (product: UInt32, serial: UInt32) {
        let d = UserDefaults.standard
        if let p = d.object(forKey: idKeyProduct) as? Int,
           let s = d.object(forKey: idKeySerial) as? Int {
            return (UInt32(p), UInt32(s))
        }
        return freshIdentity()
    }

    private static func saveIdentity(_ id: (product: UInt32, serial: UInt32)) {
        UserDefaults.standard.set(Int(id.product), forKey: idKeyProduct)
        UserDefaults.standard.set(Int(id.serial), forKey: idKeySerial)
    }

    /// Fresh random identity (0x1000-0x1FFF range; used on deep occupation / identity conflict).
    static func freshIdentity() -> (product: UInt32, serial: UInt32) {
        (UInt32(0x1000 + arc4random_uniform(0x1000)), UInt32(1 + arc4random_uniform(0xFFFE)))
    }

    // MARK: - Registry (across sessions: adopt a surviving helper / detect orphans)

    private static var registryURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OmniDisplay", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("vd-state.json")
    }

    private struct Registry {
        var pid: Int = 0
        var displayID: Int = 0
        var product: Int = 0
        var serial: Int = 0
        var w: Int = 0
        var h: Int = 0
        var helperPath: String = ""
        /// Helper process start time (epoch seconds; pid+path+start-time triple prevents
        /// mistaken adoption after pid reuse).
        var helperStart: Double = 0

        static func load() -> Registry? {
            guard let data = try? Data(contentsOf: registryURL),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
            var r = Registry()
            r.pid = obj["pid"] as? Int ?? 0
            r.displayID = obj["displayID"] as? Int ?? 0
            r.product = obj["product"] as? Int ?? 0
            r.serial = obj["serial"] as? Int ?? 0
            r.w = obj["w"] as? Int ?? 0
            r.h = obj["h"] as? Int ?? 0
            r.helperPath = obj["helperPath"] as? String ?? ""
            r.helperStart = obj["helperStart"] as? Double ?? 0
            return r
        }

        func save() {
            let obj: [String: Any] = ["pid": pid, "displayID": displayID, "product": product,
                                      "serial": serial, "w": w, "h": h, "helperPath": helperPath,
                                      "helperStart": helperStart]
            if let data = try? JSONSerialization.data(withJSONObject: obj) {
                try? data.write(to: registryURL, options: .atomic)
            }
        }

        static func remove() {
            try? FileManager.default.removeItem(at: registryURL)
        }
    }

    // MARK: - Mode switch (best practice: switch modes on the existing display object, no rebuild)

    /// Switch virtual display resolution/orientation (~0.1s, zero interruption).
    /// Only works for helpers spawned **this session** (they have a stdin pipe); adopted
    /// helpers have no pipe and return false. Pipeline adaptation happens automatically via
    /// the stats poll (detects VD bounds change → restarts the stream).
    func switchMode(w: Int, h: Int) -> Bool {
        var result = false
        q.sync {
            guard let pipe = helperStdin,
                  let handle = current, handle.isAlive else { return }
            let cmd: [String: Any] = ["cmd": "mode", "w": w, "h": h]
            if let data = try? JSONSerialization.data(withJSONObject: cmd) {
                pipe.fileHandleForWriting.write(data + Data("\n".utf8))
                log.info("vd", "mode switch command -> \(w)x\(h) (helper stdin, zero interruption)")
                result = true
            }
        }
        return result
    }

    /// Read the active handle on the service queue. CoreGraphics only needs
    /// the display ID and should not hold up a pending shutdown.
    func verifyMode(w: Int, h: Int) async -> Bool {
        let id: CGDirectDisplayID? = await withCheckedContinuation { continuation in
            readDisplayID { continuation.resume(returning: $0) }
        }
        guard let id else { return false }
        let bounds = CGDisplayBounds(id)
        let ok = abs(Int(bounds.width) - w) <= 2 && abs(Int(bounds.height) - h) <= 2
        log.info("vd", "mode verify: \(Int(bounds.width))x\(Int(bounds.height)) vs \(w)x\(h) -> \(ok)")
        return ok
    }

    private func readDisplayID(_ completion: @escaping @Sendable (CGDirectDisplayID?) -> Void) {
        q.async { [weak self] in
            guard let handle = self?.current, handle.isAlive else {
                completion(nil)
                return
            }
            completion(handle.displayID)
        }
    }

    /// Sweep orphan virtual displays when the service will NOT start (measured 2026-11-04:
    /// an orphan VD swallows new windows — the Settings window gets assigned to the virtual
    /// display and neither physical screen shows it). An orphan VD is only useful right
    /// before the service starts (instant adoption); with the service stopped it is just a
    /// zombie. Call only on branches that definitely won't start the service (the ensure()
    /// path adopts instead and must not kill).
    func cleanupOrphanDisplays() {
        q.async { [weak self] in
            guard let self = self, self.current == nil else { return }
            guard let lockFD = Self.acquireLock(timeout: 3) else { return }
            defer { Self.releaseLock(lockFD) }
            let n = VirtualDisplayController.omniDisplayCount()
            guard n > 0 else { return }
            self.log.info("vd", "service not running but \(n) orphan virtual display(s) present -> sweeping (prevents window swallowing)")
            self.logSnapshot("cleanup_orphans", ["count": n])
            self.killStaleHelpers()
            if self.sweepOrphanLocked() { self.removeRegistryIfOwned(deadPid: nil) }
        }
    }

    // MARK: - ensure: guarantee a live virtual display (async; completion on the internal serial queue)

    /// Guarantee a virtual display is online. Existing live handle → reuse directly;
    /// otherwise adopt → sweep orphans → bounded retries spawning the helper.
    /// On failure, complete with nil (caller reports "try again later"; no looping).
    func ensure(w: Int, h: Int, completion: @escaping @Sendable (VDHandle?) -> Void) {
        cancelRequested = false
        q.async { [weak self] in
            guard let self = self else { completion(nil); return }
            self.ensureLocked(w: w, h: h, completion: completion)
        }
    }

    private func ensureLocked(w: Int, h: Int, completion: @escaping @Sendable (VDHandle?) -> Void) {
        // 1) Existing live handle: size matches → reuse; user changed resolution setting →
        //    mark for rebuild. ⚠️ Do NOT tear down immediately: teardown must happen after
        //    the circuit-breaker/lock gates — otherwise changing resolution during cooldown
        //    would destroy the user's only VD and then be refused a rebuild by the cooldown
        //    (re-review fix 2026-11-03).
        var rebuildCurrent = false
        if let cur = current, cur.isAlive {
            if cur.w == w, cur.h == h {
                completion(cur)
                return
            }
            log.info("vd", "resolution setting \(w)x\(h) differs from current virtual display \(cur.w)x\(cur.h) -> rebuild after gates pass")
            logSnapshot("rebuild_size", ["want": "\(w)x\(h)", "have": "\(cur.w)x\(cur.h)"])
            rebuildCurrent = true
        }
        if !rebuildCurrent, current != nil {
            log.warn("vd", "virtual display handle is dead (display=\(current!.displayID)) -> rebuilding")
            logSnapshot("handle_dead", ["displayID": Int(current!.displayID)])
            cleanupDeadHandleLocked()
        }
        guard !ensuring else {
            log.warn("vd", "ensure already in flight; ignoring concurrent request")
            completion(nil)
            return
        }
        ensuring = true
        defer { ensuring = false }

        guard let fd = lease ?? Self.acquireLock(timeout: Self.lockTimeout) else {
            log.warn("vd", "another OmniDisplay manager holds the lock (vd.lock)")
            completion(nil)
            return
        }
        lease = fd
        defer { if current == nil { releaseLease() } }

        // Recover a matching helper only after an abnormal exit.
        var staleAdopted: VDHandle?
        if current == nil, let adopted = adoptLocked(w: w, h: h) {
            if adopted.w == w, adopted.h == h {
                current = adopted
                Self.resetStreak()
                logSnapshot("adopted")
                completion(adopted)
                return
            }
            log.info("vd", "adopted virtual display \(adopted.w)x\(adopted.h) differs from setting \(w)x\(h) -> rebuild after gates pass")
            logSnapshot("rebuild_size", ["want": "\(w)x\(h)", "have": "\(adopted.w)x\(adopted.h)"])
            staleAdopted = adopted
        }

        // 3) Circuit-breaker cooldown: no creation for 60s after a full failure (120s after
        //    ≥2 consecutive) — prevents spam-click / self-heal storms.
        let (streak, last) = Self.readStreak()
        let cd = Self.cooldownSeconds(failStreak: streak, lastFailAt: last, now: Date(),
                                      base: Self.cooldownBase, cap: Self.cooldownCap)
        if cd > 0 {
            if let staleAdopted { current = staleAdopted; shutdownLocked(sweep: false, completion: nil) }
            log.warn("vd", "virtual display creation skipped: circuit-breaker cooldown (\(Int(cd))s left, \(streak) consecutive failure(s)) — retry after cooldown")
            logSnapshot("ensure_cooldown", ["remainingSec": Int(cd), "streak": streak, "want": "\(w)x\(h)"])
            completion(nil)
            return
        }

        logSnapshot("ensure_create", ["want": "\(w)x\(h)", "streak": streak])

        // 4.2) Registry is stale but the system has OmniDisplay VDs and no live helper →
        //      an orphan helper is holding the identity. Kill it (otherwise sweeping and
        //      creating are both blocked — measured 2026-11-04 10:32; placed after the
        //      lock + cooldown gates to avoid killing the wrong process).
        if current == nil, staleAdopted == nil, VirtualDisplayController.omniDisplayCount() > 0 {
            log.warn("vd", "in-lock: \(VirtualDisplayController.omniDisplayCount()) OmniDisplay VD(s) with no adoptable helper -> cleaning orphans")
            killStaleHelpers()
        }

        // 4.5) Gates passed → tear down the size-mismatched old VD (confirm unregistration
        //      before creating the new one; the new helper has its own 8s residual wait as
        //      a second line of defense). The identity will likely rotate here (attempt-1
        //      is often rejected by WindowServer deep occupation) → the old identity dies
        //      permanently → unregister its ColorSync device to prevent ghost profiles.
        if rebuildCurrent {
            if let cur = current {
                Self.unregisterColorSyncDevice(displayID: cur.displayID)
            }
            shutdownLocked(sweep: false, completion: nil)
        }
        if let stale = staleAdopted {
            // Display still online and about to be rebuilt with the same identity (attempt-1
            // is often rejected → identity rotation) → unregister its ColorSync device
            // before killing (prevents ghost profiles; same as the rebuildCurrent branch).
            Self.unregisterColorSyncDevice(displayID: stale.displayID)
            current = stale
            shutdownLocked(sweep: false, completion: nil)
        }

        // 5) Auto-sweep orphans (force-kill leftovers; identities held by live helpers fail
        //    the claim, which is expected).
        guard current == nil, sweepOrphanLocked() else { completion(nil); return }

        // 6) Bounded retries spawning the helper (initial + 1 recovery; new process each
        //    time; a failure exits immediately without leaking).
        var identity = Self.loadIdentity()
        for attempt in 1...Self.maxAttempts {
            if cancelRequested {
                log.warn("vd", "ensure cancelled by shutdown (before attempt \(attempt))")
                completion(nil)
                return
            }
            if attempt > 1 {
                identity = Self.freshIdentity()
                log.info("vd", "recovery attempt \(attempt)/\(Self.maxAttempts): switching to fresh identity product=0x\(String(identity.product, radix: 16)) serial=\(identity.serial) (new process)")
                Thread.sleep(forTimeInterval: Self.attemptDelays[min(attempt - 1, Self.attemptDelays.count - 1)])
            }
            if let handle = spawnHelperLocked(w: w, h: h, identity: identity, attempt: attempt) {
                current = handle
                Self.saveIdentity(identity)
                Registry(pid: Int(handle.pid), displayID: Int(handle.displayID),
                         product: Int(identity.product), serial: Int(identity.serial),
                         w: w, h: h, helperPath: Self.selfPath,
                         helperStart: Self.processStartTime(handle.pid) ?? 0).save()
                Self.resetStreak()
                log.info("vd", "virtual display ready \(w)x\(h) (helper pid=\(handle.pid) display=\(handle.displayID) product=0x\(String(identity.product, radix: 16)) serial=\(identity.serial))")
                logSnapshot("created")
                startMonitorLocked()
                completion(handle)
                return
            }
            logSnapshot("attempt_failed", ["attempt": attempt,
                                           "identity": "0x\(String(identity.product, radix: 16))/\(identity.serial)"])
        }
        guard !cancelRequested else { completion(nil); return }
        Self.bumpStreak()
        log.error("vd", "virtual display creation failed: \(Self.maxAttempts) attempts exhausted (WindowServer deep-occupation window; see vdsnap/vd-helper.log snapshots) -> entering circuit-breaker cooldown; retry later, no system restart needed")
        logSnapshot("ensure_failed")
        completion(nil)
    }

    /// Adoption: the registry helper is still alive and its display is online → take over
    /// directly (instant readiness after an App restart).
    private func adoptLocked(w: Int, h: Int) -> VDHandle? {
        guard let r = Registry.load(), r.pid > 0, r.pid != getpid(), pid_t(exactly: r.pid) != nil,
              UInt32(exactly: r.product) != nil, UInt32(exactly: r.serial) != nil,
              UInt32(exactly: r.displayID) != nil, !r.helperPath.isEmpty else { return nil }
        guard Self.samePath(r.helperPath, Self.selfPath) else {
            log.info("vd", "registry helper path mismatch (\(r.helperPath)) -> not adopting")
            return nil
        }
        // pid alive and executable path matches (guards against pid-reuse misjudgment).
        guard Self.process(pid_t(r.pid), hasPath: r.helperPath) else {
            log.info("vd", "registry helper pid=\(r.pid) is gone or path mismatch -> not adopting")
            return nil
        }
        // Triple verification with process start time (pid + path + start moment; skipped
        // for legacy registries without this field).
        if r.helperStart > 0 {
            guard let start = Self.processStartTime(pid_t(r.pid)), abs(start - r.helperStart) < 1.0 else {
                log.warn("vd", "registry helper pid=\(r.pid) start-time mismatch (pid reuse?) -> not adopting")
                return nil
            }
        }
        // Display still online (displayID first; fallback matches by identity — covers the
        // narrow window where the "created" line was emitted but the registry displayID
        // was not yet updated).
        let actives = VirtualDisplayController.activeIDs()
        var displayID: CGDirectDisplayID = kCGNullDirectDisplay
        if r.displayID != 0, actives.contains(CGDirectDisplayID(r.displayID)) {
            displayID = CGDirectDisplayID(r.displayID)
        } else {
            displayID = actives.first {
                CGDisplayVendorNumber($0) == 0x4F44 &&
                CGDisplayModelNumber($0) == UInt32(r.product) &&
                CGDisplaySerialNumber($0) == UInt32(r.serial)
            } ?? kCGNullDirectDisplay
        }
        guard displayID != kCGNullDirectDisplay else {
            // After killing we MUST wait for process exit:
            // without waiting, the identity is still occupied and ensure attempt-1 (same
            // identity) would fail → a fresh identity gets burned for nothing (arrangement
            // memory +1). The pid's path was verified earlier (r.helperPath), so killing
            // directly here is safe.
            log.info("vd", "helper pid=\(r.pid) alive but display gone -> killing (waiting for exit to free the identity for attempt-1) then rebuilding")
            kill(pid_t(r.pid), SIGTERM)
            if !waitProcessExit(pid: pid_t(r.pid), process: nil, timeout: 2.5) {
                kill(pid_t(r.pid), SIGKILL)
                _ = waitProcessExit(pid: pid_t(r.pid), process: nil, timeout: 1.5)
            }
            Registry.remove()
            return nil
        }
        let handle = VDHandle(displayID: displayID, pid: pid_t(r.pid),
                              product: UInt32(r.product), serial: UInt32(r.serial),
                              w: r.w, h: r.h, adopted: true)
        log.info("vd", "adopted surviving helper pid=\(handle.pid) display=\(displayID) (kept from previous session, instant readiness)")
        startMonitorLocked()
        return handle
    }

    /// Spawn one helper (new process); returns the handle on success, nil on failure/timeout
    /// (the helper exits by itself).
    private func spawnHelperLocked(w: Int, h: Int, identity: (product: UInt32, serial: UInt32), attempt: Int) -> VDHandle? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Self.selfPath)
        p.arguments = ["--vd-helper", "--w", "\(w)", "--h", "\(h)",
                       "--product", "\(identity.product)", "--serial", "\(identity.serial)"]
        let stdoutPipe = Pipe()
        p.standardOutput = stdoutPipe
        // stdin pipe: keep the write end for mode-switch commands (best practice: no display rebuild).
        let stdinPipe = Pipe()
        p.standardInput = stdinPipe
        p.standardError = FileHandle.nullDevice   // helper logs go to vd-helper.log; discard stderr to avoid pipe blocking
        do {
            try p.run()
        } catch {
            log.error("vd", "virtual display creation failed (attempt \(attempt): failed to spawn helper process \(error))")
            return nil
        }
        helperStdin = stdinPipe
        pendingPIDLock.lock()
        pendingHelperPID = p.processIdentifier
        pendingPIDLock.unlock()

        // Write the registry first (pid known), then wait for the result — if the parent
        // crashes in this window, the next run can still adopt/sweep by pid + identity.
        Registry(pid: Int(p.processIdentifier), displayID: 0,
                 product: Int(identity.product), serial: Int(identity.serial),
                 w: w, h: h, helperPath: Self.selfPath,
                 helperStart: Self.processStartTime(p.processIdentifier) ?? 0).save()

        guard let line = Self.readLine(from: stdoutPipe, timeout: Self.helperReplyTimeout),
              let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let event = obj["event"] as? String else {
            // Timeout / no output / bad JSON: kill and abandon this attempt.
            log.warn("vd", "virtual display creation failed (attempt \(attempt)/\(Self.maxAttempts): helper timeout or malformed output) -> killing helper")
            if p.isRunning { p.terminate() }
            _ = p.waitUntilExitAfterTimeout(3)
            pendingPIDLock.lock()
            pendingHelperPID = 0
            pendingPIDLock.unlock()
            return nil
        }
        pendingPIDLock.lock()
        pendingHelperPID = 0
        pendingPIDLock.unlock()

        if event == "created",
           let displayID = obj["displayID"] as? Int, displayID != 0 {
            helperProcess = p
            p.terminationHandler = { [weak self] _ in self?.handleHelperExit() }
            return VDHandle(displayID: CGDirectDisplayID(displayID), pid: p.processIdentifier,
                            product: identity.product, serial: identity.serial,
                            w: w, h: h, adopted: false)
        }

        let detail = (obj["detail"] as? String) ?? (obj["error"] as? String) ?? "?"
        p.waitUntilExit()
        log.warn("vd", "virtual display creation failed (attempt \(attempt)/\(Self.maxAttempts), identity product=0x\(String(identity.product, radix: 16)) serial=\(identity.serial): \(detail)) -> helper exited (half-registered leak is unregistered with it)")
        return nil
    }

    // MARK: - shutdown: unregister the virtual display (SIGTERM helper → confirm display is gone)

    /// Stop the virtual display: SIGTERM the helper (process exit = display unregistered),
    /// poll to confirm it is gone; SIGKILL as a fallback for stubborn cases, and sweep
    /// orphans if anything remains. completion(unregistration confirmed?) is invoked on q.
    /// sweep=false skips the sweep step (time-budget protection on the CLI exit path).
    func shutdown(sweep: Bool = true, completion: (@Sendable (Bool) -> Void)? = nil) {
        cancelRequested = true
        // If ensure is waiting on a freshly spawned helper → kill it directly so ensure
        // exits its wait immediately; verify the pid's executable path first (extreme
        // pid-reuse must not kill an innocent process).
        let pending: pid_t = {
            pendingPIDLock.lock(); defer { pendingPIDLock.unlock() }
            return pendingHelperPID
        }()
        if pending != 0, Self.process(pending, hasPath: Self.selfPath) {
            kill(pending, SIGTERM)
        }
        q.async { [weak self] in
            guard let self = self else { completion?(false); return }
            self.shutdownLocked(sweep: sweep) { ok in
                if self.current == nil { self.releaseLease() }
                completion?(ok)
            }
        }
    }

    private func shutdownLocked(sweep: Bool, completion: (@Sendable (Bool) -> Void)?) {
        stopMonitorLocked()
        guard let handle = current else {
            removeRegistryIfOwned(deadPid: nil)
            if let display = unconfirmedDisplay {
                guard waitDisplayGone(displayID: display, timeout: 5) else {
                    completion?(false)
                    return
                }
                unconfirmedDisplay = nil
            }
            completion?(true)
            return
        }
        shuttingDown = true
        defer { shuttingDown = false }
        current = nil
        log.info("vd", "destroying virtual display display=\(handle.displayID): SIGTERM helper pid=\(handle.pid) -> process exit unregisters it")

        // Note: no ColorSync unregister on this path — the identity torn down by a user
        // stop / proactive lock teardown will come back (next start / unlock reuses it via
        // attempt-1), and its registry entry is benign; unregistering would only add two
        // ~4s colorsyncd cycles (measured: ColorSyncUnregisterDevice is a synchronous XPC,
        // 4.4s). Only paths where the identity dies permanently (identity-rotating rebuild
        // / orphan sweep) unregister.

        if Self.process(handle.pid, hasPath: Self.selfPath) { kill(handle.pid, SIGTERM) }
        var exited = waitProcessExit(pid: handle.pid, process: helperProcess, timeout: 2.5)
        if !exited {
            log.warn("vd", "helper pid=\(handle.pid) did not exit within 2.5s -> SIGKILL fallback")
            if Self.process(handle.pid, hasPath: Self.selfPath) { kill(handle.pid, SIGKILL) }
            exited = waitProcessExit(pid: handle.pid, process: helperProcess, timeout: 1.5)
        }
        guard exited else {
            current = handle
            log.error("vd", "shutdown incomplete: helper is still running")
            completion?(false)
            return
        }
        helperProcess = nil
        // Close the stdin pipe (helper stops its command loop on EOF).
        try? helperStdin?.fileHandleForWriting.close()
        helperStdin = nil

        // Confirm the display is unregistered from the system (acceptance criterion 1).
        let gone = waitDisplayGone(displayID: handle.displayID, timeout: 5)
        var ok = gone
        if !ok, sweep {
            log.warn("vd", "display \(handle.displayID) unregistration timed out -> orphan sweep fallback")
            sweepOrphanLocked()
            ok = waitDisplayGone(displayID: handle.displayID, timeout: 5)
        }
        // Conditional registry removal: only delete the entry owned by our pid (never
        // delete a concurrent manager's fresh registry).
        removeRegistryIfOwned(deadPid: Int(handle.pid))
        unconfirmedDisplay = ok ? nil : handle.displayID
        logSnapshot("shutdown_done", ["ok": ok, "displayID": Int(handle.displayID)])
        log.info("vd", ok ? "virtual display unregistered from system" : "WARN: virtual display unregistration not confirmed (next launch will auto-sweep)")
        completion?(ok)
    }

    // MARK: - Unexpected-death monitoring

    private func startMonitorLocked() {
        guard monitorTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: q)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in self?.checkAliveLocked() }
        monitorTimer = timer
        timer.resume()
    }

    private func stopMonitorLocked() {
        monitorTimer?.cancel()
        monitorTimer = nil
        // Invalidate any in-flight debounce re-check (the asyncAfter closure verifies
        // monitorTimer is alive; clearing here as well prevents a stale pending flag from
        // blocking the next death detection — miss registration has a nil check).
        confirmPendingDeathDisplayID = nil
    }

    private func checkAliveLocked() {
        guard let handle = current, !shuttingDown, !ensuring else { return }
        if handle.isAlive {
            confirmPendingDeathDisplayID = nil   // online: cancel any pending suspicion
            return
        }
        // A single CG display sample can miss a healthy screen during a
        // session switch or hot-plug. Confirm the loss after the debounce.
        guard confirmPendingDeathDisplayID == nil else { return }   // a re-check is already in flight
        confirmPendingDeathDisplayID = handle.displayID
        log.info("vd", "display=\(handle.displayID) missing from CG list (single sample unreliable: session-switch/hot-plug transient) -> re-checking in \(VDPolicy.deathConfirmDelay)s")
        let missed = handle.displayID
        q.asyncAfter(deadline: .now() + VDPolicy.deathConfirmDelay) { [weak self] in
            guard let self = self else { return }
            // Race guard: the monitor must still be running at re-check time
            // (stopped/rebuilt → this suspicion is void).
            guard self.monitorTimer != nil else { return }
            self.confirmDeathLocked(displayID: missed)
        }
    }

    /// Debounce re-check (on q): still missing → unexpected death; back online → withdraw suspicion.
    private func confirmDeathLocked(displayID: CGDirectDisplayID) {
        defer { confirmPendingDeathDisplayID = nil }
        // Handle replaced (rebuild/adopt) / shutting down or creating → discard this confirmation.
        guard let handle = current, handle.displayID == displayID,
              !shuttingDown, !ensuring else { return }
        guard !handle.isAlive else {
            log.info("vd", "display=\(displayID) back online on re-check (CG list transient flap) -> not dead, continuing")
            return
        }
        log.error("vd", "virtual display disappeared unexpectedly (display=\(handle.displayID) helper pid=\(handle.pid), not stopped by this service)")
        logSnapshot("unexpected_death", ["displayID": Int(handle.displayID), "helperPid": Int(handle.pid)])
        cleanupDeadHandleLocked()
        if let cb = onUnexpectedDeath {
            DispatchQueue.main.async(execute: cb)
        }
    }

    /// terminationHandler of the helper Process (spawned this session) → unexpected death if
    /// not stopped intentionally.
    private func handleHelperExit() {
        q.async { [weak self] in
            guard let self = self, self.current != nil, !self.shuttingDown else { return }
            // The display may still be present (race between terminationHandler and display
            // unregistration) — the polling monitor decides.
        }
    }

    private func cleanupDeadHandleLocked() {
        let dead = current
        current = nil
        helperProcess = nil
        stopMonitorLocked()
        // A session switch can remove the display while its helper still
        // owns the identity. Check for PID reuse before terminating it.
        if let dead = dead, Self.process(dead.pid, hasPath: Self.selfPath) {
            log.warn("vd", "unexpected-death cleanup: killing surviving helper pid=\(dead.pid) (display torn down but process alive — prevents zombie/identity squatting; identity frees once it exits)")
            kill(dead.pid, SIGTERM)
            if !waitProcessExit(pid: dead.pid, process: nil, timeout: 2.5) {
                log.warn("vd", "helper pid=\(dead.pid) did not exit within 2.5s -> SIGKILL fallback")
                kill(dead.pid, SIGKILL)
                _ = waitProcessExit(pid: dead.pid, process: nil, timeout: 1.5)
            }
        }
        // Closing stdin releases the descriptor. A helper can survive EOF
        // for adoption after an unexpected parent exit.
        try? helperStdin?.fileHandleForWriting.close()
        helperStdin = nil
        if let deadPid = dead?.pid {
            removeRegistryIfOwned(deadPid: Int(deadPid))
        } else {
            Registry.remove()
        }
    }

    /// Conditional registry removal: with deadPid non-nil, delete only that pid's entry;
    /// with nil, delete only entries whose process is definitely dead (prevents cross-process
    /// mis-deletion: another manager may have committed its own fresh registry).
    private func removeRegistryIfOwned(deadPid: Int?) {
        guard let r = Registry.load() else { return }
        if let dead = deadPid {
            if r.pid != dead {
                log.info("vd", "registry belongs to another helper (pid=\(r.pid)); keeping it")
                return
            }
            Registry.remove()
            return
        }
        if let pid = pid_t(exactly: r.pid), !Self.process(pid, hasPath: r.helperPath) {
            Registry.remove()
        } else {
            log.info("vd", "registry helper pid=\(r.pid) still alive (another manager); keeping it")
        }
    }

    // MARK: - Orphan sweep

    /// Spawn a --vd-clean child that claims all 0x4F44 displays and exits (= unregisters
    /// them). Claims against identities held by live helpers fail, as expected.
    @discardableResult
    private func sweepOrphanLocked() -> Bool {
        let orphans = VDHelperMode.orphanList()
        guard !orphans.isEmpty else { return true }
        log.info("vd", "detected \(orphans.count) leftover OmniDisplay virtual display(s) -> auto sweep (claim + exit to unregister)")
        // Orphan displays are still online at this moment → unregister each one's ColorSync
        // device first (prevents ghost profiles; they die as soon as the claimer exits).
        for o in orphans {
            Self.unregisterColorSyncDevice(displayID: o.id)
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Self.selfPath)
        p.arguments = ["--vd-clean"]
        p.standardOutput = Pipe()
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
        } catch {
            log.error("vd", "failed to spawn sweep process: \(error)")
            return false
        }
        p.waitUntilExitAfterTimeout(15)
        let gone = waitAllOmniDisplaysGone(timeout: 8)
        if gone {
            log.info("vd", "orphan sweep complete: no OmniDisplay virtual displays left in the system")
        } else {
            log.warn("vd", "orphans remain after sweep (identities may be held by live helpers)")
        }
        return gone
    }

    // MARK: - Circuit-breaker memory / cross-process lock / system snapshot (adopted from external review 2026-11-03)

    private static let failStreakKey = "omnidisplay.vd.failStreak"
    private static let lastFailKey = "omnidisplay.vd.lastFailAt"

    private static func readStreak() -> (streak: Int, last: Date?) {
        let d = UserDefaults.standard
        let s = d.integer(forKey: failStreakKey)
        let timestamp = d.double(forKey: lastFailKey)
        return (s, timestamp > 0 ? Date(timeIntervalSince1970: timestamp) : nil)
    }

    private static func bumpStreak() {
        let d = UserDefaults.standard
        d.set(d.integer(forKey: failStreakKey) + 1, forKey: failStreakKey)
        d.set(Date().timeIntervalSince1970, forKey: lastFailKey)
    }

    /// Never signal a process by matching an arbitrary command-line substring.
    private func killStaleHelpers() {
        guard let registry = Registry.load(), registry.pid > 0,
              let pid = pid_t(exactly: registry.pid), pid != getpid(),
              registry.helperStart > 0, Self.samePath(registry.helperPath, Self.selfPath),
              Self.process(pid, hasPath: Self.selfPath),
              let start = Self.processStartTime(pid), abs(start - registry.helperStart) < 0.01 else { return }
        kill(pid, SIGTERM)
        _ = waitProcessExit(pid: pid, process: nil, timeout: 2.5)
        _ = waitAllOmniDisplaysGone(timeout: 5)
    }

    /// Clear the circuit-breaker cooldown (called before device-driven proactive rebuilds —
    /// this is a user action, not a failure retry).
    func clearCooldown() {
        q.async { [weak self] in
            Self.resetStreak()
            self?.log.info("vd", "circuit-breaker state cleared (device-driven proactive rebuild)")
        }
    }

    private static func resetStreak() {
        UserDefaults.standard.removeObject(forKey: failStreakKey)
        UserDefaults.standard.removeObject(forKey: lastFailKey)
    }

    /// Remaining cooldown seconds (pure function; unit-tested in tools/vd-policy-selftest.swift):
    /// streak*base capped at cap; streak 0 / expired → 0.
    static func cooldownSeconds(failStreak: Int, lastFailAt: Date?, now: Date,
                                base: TimeInterval = 60, cap: TimeInterval = 120) -> TimeInterval {
        guard failStreak > 0, let last = lastFailAt else { return 0 }
        let required = min(TimeInterval(failStreak) * base, cap)
        return max(0, required - now.timeIntervalSince(last))
    }

    /// Cross-process single-instance lock (flock; prevents the App and CLI from concurrently
    /// deciding themselves into double helpers). Protects the whole "sweep → create → commit
    /// registry" section; the kernel releases it automatically when the process dies.
    /// Timeout can be overridden via the OMNIDISPLAY_VD_LOCK_TIMEOUT environment variable
    /// (for tests).
    private static var lockPath: String {
        registryURL.deletingLastPathComponent().appendingPathComponent("vd.lock").path
    }

    private static var lockTimeout: TimeInterval {
        ProcessInfo.processInfo.environment["OMNIDISPLAY_VD_LOCK_TIMEOUT"].flatMap { Double($0) } ?? 10
    }

    @discardableResult
    private static func acquireLock(timeout: TimeInterval) -> Int32? {
        let fd = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return fd }
            if Date() >= deadline { close(fd); return nil }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    private static func releaseLock(_ fd: Int32) {
        flock(fd, LOCK_UN)
        close(fd)
    }

    /// System-level snapshot (vdsnap module, single-line JSON): three observation layers —
    /// CG display list / helper process / failure memory. Note: snapshots only help
    /// investigating known issues; they cannot prove that WindowServer deep occupation has
    /// cleared (no public probe exists).
    private func logSnapshot(_ event: String, _ extra: [String: Any]? = nil) {
        var obj: [String: Any] = ["event": event]
        if let c = current {
            obj["helper"] = ["pid": Int(c.pid), "displayID": Int(c.displayID),
                             "adopted": c.adopted, "alive": c.isAlive]
        } else {
            obj["helper"] = NSNull()
        }
        obj["displays"] = Self.displaySnapshot()
        let (streak, last) = Self.readStreak()
        obj["failStreak"] = streak
        if let l = last { obj["lastFailAgo"] = Int(Date().timeIntervalSince(l)) }
        if let e = extra { for (k, v) in e { obj[k] = v } }
        if let data = try? JSONSerialization.data(withJSONObject: obj),
           let line = String(data: data, encoding: .utf8) {
            log.info("vdsnap", line)
        }
    }

    static func displaySnapshot() -> [[String: Any]] {
        VirtualDisplayController.activeIDs().map { id in
            let b = CGDisplayBounds(id)
            return ["id": Int(id), "vendor": Int(CGDisplayVendorNumber(id)),
                    "product": Int(CGDisplayModelNumber(id)), "serial": Int(CGDisplaySerialNumber(id)),
                    "w": Int(b.width), "h": Int(b.height), "online": CGDisplayIsOnline(id)] as [String: Any]
        }
    }

    /// Process start time (epoch seconds; pid + path + start-time triple prevents mistaken
    /// adoption after pid reuse).
    static func processStartTime(_ pid: pid_t) -> Double? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, info.kp_proc.p_pid == pid else { return nil }
        let t = info.kp_proc.p_starttime
        return Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000
    }

    // MARK: - Utilities

    /// Whether the pid is alive and its executable path equals `path` (guards against
    /// pid-reuse misjudgment; proc_pidpath works for same-user processes).
    /// ⚠️ proc_pidpath returns the real path, while the registry/callers may store a
    /// symlinked path (e.g. SwiftPM's .build/release → .build/out/Products/Release) — both
    /// sides MUST be resolved through symlinks before comparing, otherwise CLI-side
    /// adoption/kill verification always fails (measured 2026-11-03).
    static func samePath(_ a: String, _ b: String) -> Bool {
        URL(fileURLWithPath: a).resolvingSymlinksInPath().path
            == URL(fileURLWithPath: b).resolvingSymlinksInPath().path
    }

    /// Resolve the UUID before teardown while the display is still online.
    /// Stale device records can cause repeated work in colorsyncd.
    /// This unregisters the display only. System-owned ICC profile files remain on disk.
    static func unregisterColorSyncDevice(displayID: CGDirectDisplayID) {
        guard displayID != kCGNullDirectDisplay else { return }
        guard let cfUUID = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else {
            AgentLog.shared.info("vd", "ColorSync unregister skipped: display=\(displayID) already offline (UUID unresolvable)")
            return
        }
        // Resolve before teardown. Pass only a value across queues.
        let uuid = CFUUIDCreateString(nil, cfUUID) as String
        // Fire-and-forget (2026-11-17 second revision): measured to be a synchronous XPC
        // that triggers a full colorsyncd repository cycle, 4.4s+ and variable (once >6s).
        // Waiting synchronously only blocks the rebuild path (the first version waited 6s
        // and raced the test assertion). The UUID is already resolved and the unregister
        // call itself does not depend on the display being alive (the registry is keyed by
        // UUID); it completes in the background and the result is logged asynchronously.
        AgentLog.shared.info("vd", "ColorSync unregister submitted (display=\(displayID), completing in background — prevents ghost profiles)")
        DispatchQueue.global(qos: .utility).async {
            guard let device = CFUUIDCreateFromString(nil, uuid as CFString) else { return }
            // ColorSyncDevice.h specifies "mntr" as the display device class.
            let ok = ColorSyncUnregisterDevice("mntr" as CFString, device)
            AgentLog.shared.info("vd", ok ? "ColorSync device unregistered (display=\(displayID))"
                                           : "ColorSync unregister returned false (display=\(displayID), possibly already removed from registry)")
        }
    }

    static func process(_ pid: pid_t, hasPath path: String) -> Bool {
        var buf = [CChar](repeating: 0, count: 4096)
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard n > 0 else { return false }
        return samePath(String(cString: buf), path)
    }

    private func waitProcessExit(pid: pid_t, process: Process?, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        if let p = process {
            while p.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            return !p.isRunning
        }
        while kill(pid, 0) == 0 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        return kill(pid, 0) != 0
    }

    private func waitDisplayGone(displayID: CGDirectDisplayID, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !VirtualDisplayController.activeIDs().contains(displayID) { return true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return !VirtualDisplayController.activeIDs().contains(displayID)
    }

    private func waitAllOmniDisplaysGone(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if VirtualDisplayController.omniDisplayCount() == 0 { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return VirtualDisplayController.omniDisplayCount() == 0
    }

    /// Blocking read of a pipe until the first '\n' or EOF (with timeout; after timeout the
    /// reader thread ends naturally when the helper is killed).
    static func readLine(from pipe: Pipe, timeout: TimeInterval) -> String? {
        let sem = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock<String?>(initialState: nil)
        DispatchQueue.global(qos: .userInitiated).async {
            var data = Data()
            let fh = pipe.fileHandleForReading
            while true {
                let chunk = fh.availableData   // blocks until data or EOF
                if chunk.isEmpty { break }
                data.append(chunk)
                if data.contains(UInt8(ascii: "\n")) { break }
                if data.count > 16_384 { break }
            }
            if let s = String(data: data, encoding: .utf8) {
                result.withLock { $0 = s.split(separator: "\n").first.map(String.init) }
            }
            sem.signal()
        }
        if sem.wait(timeout: .now() + timeout) == .timedOut { return nil }
        return result.withLock { $0 }
    }
}

private extension Process {
    /// Timed version of waitUntilExit (gives up after the timeout; does not kill the process).
    @discardableResult
    func waitUntilExitAfterTimeout(_ timeout: TimeInterval) -> Bool {
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.waitUntilExit()
            sem.signal()
        }
        return sem.wait(timeout: .now() + timeout) != .timedOut
    }
}
