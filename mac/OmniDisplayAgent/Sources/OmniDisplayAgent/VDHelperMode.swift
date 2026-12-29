// VDHelperMode.swift — Helper child-process mode (spawned by the parent re-exec'ing itself; shared by App and CLI)
//
// A failed registration can still hold resources until the creating
// process exits. Each attempt gets its own process. The parent bounds
// retries and recovers orphaned displays before starting a new helper.
//
// Two modes (stdout carries only single-line JSON protocol output; everything else goes
// to vd-helper.log / stderr):
//   --vd-helper --w W --h H --product P --serial S   create and hold the virtual display;
//        SIGTERM/SIGINT → exit(0) → display unregistered.
//   --vd-clean   claim all vendor=0x4F44 orphan displays; exit unregisters them.

import Foundation
import CoreGraphics

@MainActor
enum VDHelperMode {

    /// Whether this process was invoked in helper mode (dispatched first thing in main / App.init).
    nonisolated static func isHelperInvocation(_ args: [String] = CommandLine.arguments) -> Bool {
        args.contains("--vd-helper") || args.contains("--vd-clean")
    }

    /// Entry point. ⚠️ Must be called on the main thread (CGVirtualDisplay creation red
    /// line); never returns.
    static func run() -> Never {
        assert(Thread.isMainThread, "VD helper must run on main thread")
        // AgentLog selects the helper log and reserves stdout for the JSON protocol.
        if CommandLine.arguments.contains("--vd-clean") {
            cleanMain()
        } else {
            helperMain()
        }
    }

    // MARK: - JSON output (the only content allowed on stdout)

    private static func emit(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              var line = String(data: data, encoding: .utf8) else { return }
        line.append("\n")
        fputs(line, stdout)
        fflush(stdout)
    }

    private static func intArg(_ name: String, _ def: Int, _ args: [String]) -> Int {
        guard let i = args.firstIndex(of: name), i + 1 < args.count, let v = Int(args[i + 1]) else { return def }
        return v
    }

    // MARK: - --vd-helper: create and hold the virtual display

    /// The VD object held for the process lifetime (process lifetime = display lifetime).
    private static var liveVD: VirtualDisplayController?
    /// Anti-App-Nap activity reference (must stay alive until process exit).
    private static var vdHolderActivity: AnyObject?
    private static var exitLogged = false

    private static func helperMain() -> Never {
        let L = AgentLog.shared
        let args = CommandLine.arguments
        let w = intArg("--w", 1920, args)
        let h = intArg("--h", 1440, args)
        let product = UInt32(intArg("--product", 0x1001, args))
        let serial = UInt32(intArg("--serial", 1, args))
        L.info("vdhelper", "=== OmniDisplay VD helper started pid=\(getpid()) \(w)x\(h) product=0x\(String(product, radix: 16)) serial=\(serial) ===")

        // Residual wait (the parent already swept orphans; this only covers the
        // unregistration race with the previous helper's exit — a short window).
        let deadline = Date().addingTimeInterval(8)
        var leftovers: [CGDirectDisplayID] = []
        while Date() < deadline {
            leftovers = VirtualDisplayController.activeIDs().filter { CGDisplayVendorNumber($0) == 0x4F44 }
            if leftovers.isEmpty { break }
            L.warn("vdhelper", "waiting for \(leftovers.count) leftover virtual display(s) to unregister (previous helper exit race)...")
            Thread.sleep(forTimeInterval: 1)
        }
        if !leftovers.isEmpty {
            L.error("vdhelper", "leftover virtual displays \(leftovers) did not disappear -> this process gives up creating and exits (parent will retry with a fresh identity)")
            emit(["event": "failed", "error": "leftovers", "detail": "leftover displays not unregistered: \(leftovers)"])
            exit(1)
        }

        // Create (main-thread red line; failure = this process exits and any half-
        // registered leak is unregistered with it — the core safety net of the helper
        // architecture).
        do {
            let ctrl = try VirtualDisplayController.createWithIdentifier(w: w, h: h, product: product, serial: serial)
            liveVD = ctrl
            L.info("vdhelper", "virtual display created display=\(ctrl.displayID) -> held for process lifetime (SIGTERM unregisters)")
            emit(["event": "created", "displayID": Int(ctrl.displayID), "pid": Int(getpid()),
                  "product": Int(product), "serial": Int(serial), "w": w, "h": h])
        } catch {
            L.error("vdhelper", "virtual display creation failed (\(error)) -> this process exits; any half-registered leak is unregistered with it")
            emit(["event": "failed", "error": "createFailed", "detail": "\(error)"])
            exit(1)
        }

        // Resident: wait for SIGTERM/SIGINT → exit(0) → display unregisters with the
        // process (no in-process destruction exists, nor is one possible).
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler {
            if !exitLogged { exitLogged = true; L.info("vdhelper", "SIGTERM -> exiting (display unregistered)") }
            exit(0)
        }
        termSrc.resume()
        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSrc.setEventHandler {
            if !exitLogged { exitLogged = true; L.info("vdhelper", "SIGINT -> exiting (display unregistered)") }
            exit(0)
        }
        intSrc.resume()
        // Anti App Nap: the activity token must be held (discarding the return value ends
        // the activity immediately and the protection is void — review fix).
        vdHolderActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep],
                                                                  reason: "OmniDisplay virtual display holder")

        // stdin command loop: the parent writes JSON lines to switch modes (best
        // practice: no display-object rebuild).
        startStdinCommands()

        RunLoop.main.run()
        exit(0)   // theoretically unreachable
    }

    // MARK: - stdin command channel ({"cmd":"mode","w":1440,"h":1920})

    private static func startStdinCommands() {
        let fh = FileHandle.standardInput
        // FileHandle may deliver a partial line or several commands at once.
        // Only the main actor consumes the bytes and touches the display.
        fh.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            DispatchQueue.main.async {
                commands.append(data) { w, h in
                    AgentLog.shared.info("vdhelper", "mode switch command received -> \(w)x\(h)")
                    liveVD?.applyMode(w: w, h: h)
                }
            }
        }
    }

    private static var commands = ModeCommands()

    // MARK: - --vd-clean: orphan claim sweep (claim + process exit = unregister)

    private static func cleanMain() -> Never {
        let L = AgentLog.shared
        let targets = orphanList()
        guard !targets.isEmpty else {
            L.info("vdclean", "no orphan virtual displays (0 displays with vendor=0x4F44)")
            emit(["event": "cleaned", "claimed": 0, "total": 0])
            exit(0)
        }
        L.info("vdclean", "found \(targets.count) OmniDisplay display(s), claiming...")
        var claimed = 0
        for t in targets {
            autoreleasepool {
                if claim(product: t.product, serial: t.serial) != nil {
                    claimed += 1
                    L.info("vdclean", "display id=\(t.id) product=\(t.product) serial=\(t.serial): claimed")
                } else {
                    L.warn("vdclean", "display id=\(t.id) product=\(t.product) serial=\(t.serial): claim failed (identity may be held by a live helper)")
                }
            }
        }
        L.info("vdclean", "claimed \(claimed)/\(targets.count) -> this process exits; all claimed displays are unregistered")
        emit(["event": "cleaned", "claimed": claimed, "total": targets.count])
        exit(0)
    }

    nonisolated static func orphanList() -> [(id: CGDirectDisplayID, product: UInt32, serial: UInt32)] {
        VirtualDisplayController.activeIDs().compactMap { id in
            guard CGDisplayVendorNumber(id) == 0x4F44 else { return nil }
            return (id, CGDisplayModelNumber(id), CGDisplaySerialNumber(id))
        }
    }

    /// Claim = re-init with the same identity. On success this process becomes the
    /// display's owner; exiting unregisters it. Returns the held object (the caller must
    /// keep the reference until process exit).
    private static var claimedObjects: [NSObject] = []
    @discardableResult
    private static func claim(product: UInt32, serial: UInt32) -> NSObject? {
        guard let descClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type,
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let displayClass = NSClassFromString("CGVirtualDisplay") as? NSObject.Type else { return nil }

        let desc = descClass.init()
        desc.setValue("OmniDisplay", forKey: "name")
        desc.setValue(UInt32(0x4F44), forKey: "vendorID")
        desc.setValue(product, forKey: "productID")
        desc.setValue(serial, forKey: "serialNum")
        desc.setValue(UInt32(1920), forKey: "maxPixelsWide")
        desc.setValue(UInt32(1440), forKey: "maxPixelsHigh")
        desc.setValue(NSValue(size: CGSize(width: 443, height: 332)), forKey: "sizeInMillimeters")
        func makeMode(_ w: UInt32, _ h: UInt32, _ rate: Double) -> NSObject {
            let allocated = modeClass.perform(NSSelectorFromString("alloc"))!.takeRetainedValue() as! NSObject
            let sel = NSSelectorFromString("initWithWidth:height:refreshRate:")
            typealias ModeInit = @convention(c) (NSObject, Selector, UInt, UInt, Double) -> AnyObject?
            return unsafeBitCast(allocated.method(for: sel), to: ModeInit.self)(allocated, sel, UInt(w), UInt(h), rate)! as! NSObject
        }
        let settings = settingsClass.init()
        settings.setValue(false, forKey: "hiDPI")
        settings.setValue([makeMode(1920, 1440, 60.0)], forKey: "modes")

        guard let rawAlloc = displayClass.perform(NSSelectorFromString("alloc")) else { return nil }
        let allocated = rawAlloc.takeUnretainedValue() as! NSObject
        let anchor = Unmanaged.passRetained(allocated)
        defer { anchor.release() }
        guard let display = allocated.perform(NSSelectorFromString("initWithDescriptor:"), with: desc)?
            .takeUnretainedValue() as? NSObject else { return nil }
        _ = display.perform(NSSelectorFromString("applySettings:"), with: settings)
        claimedObjects.append(display)
        return display
    }
}

/// The helper receives newline-delimited JSON via a pipe. Preserve incomplete
/// lines between reads and skip malformed commands without losing the next one.
struct ModeCommands {
    private var buffer = Data()

    mutating func append(_ data: Data, apply: (Int, Int) -> Void) {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            let line = buffer.prefix(upTo: nl)
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  obj["cmd"] as? String == "mode",
                  let w = obj["w"] as? Int, let h = obj["h"] as? Int else { continue }
            apply(w, h)
        }
    }
}
