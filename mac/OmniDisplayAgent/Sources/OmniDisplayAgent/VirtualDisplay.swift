// VirtualDisplay.swift — CGVirtualDisplay private API wrapper
// Red lines: create on the main thread / autoreleasepool / takeRetainedValue /
// desired mode first / vendor != 0.
//
// used only inside the --vd-helper child process. Rationale: CGVirtualDisplay has no
// in-process unregistration (F2); the only reliable unregistration is the creating
// process exiting; a nil return from init still half-registers and leaks the display
// (F1) and wedges subsequent creations in the same process (F3). Inside the helper
// process: success → held for the process lifetime; failure → exit immediately (the
// leak is unregistered with the process). Parent-side management lives in
// VDService.swift; the helper entry point is VDHelperMode.swift.

import Foundation
import CoreGraphics

enum VDError: Error, CustomStringConvertible {
    case classesMissing
    case createFailed
    case noDisplayID

    var description: String {
        switch self {
        case .classesMissing: return "CGVirtualDisplay private classes missing"
        case .createFailed: return "initWithDescriptor: returned nil"
        case .noDisplayID: return "displayID stayed kCGNullDirectDisplay"
        }
    }
}

struct VirtualDisplayConfig {
    var name: String = "OmniDisplay"
    var width: UInt32 = 1920
    var height: UInt32 = 1080
    var hiDPI: Bool = false
    /// Custom mode list (the desired mode MUST be first — red line); by default derived
    /// proportionally via scaledModeList. Background: registering a single mode makes
    /// switching the virtual display's resolution in System Settings > Displays fail
    /// with "the app needs to restart" (measured 2026-11-03). With a full mode ladder
    /// registered, switching works directly, and the streaming pipeline re-adapts when
    /// AgentRuntime detects the size change.
    var modeList: [(w: UInt32, h: UInt32, rate: Double)]? = nil
    var vendor: UInt32 = 0x4F44   // 'OD'
    var product: UInt32 = 0x1001
    var serial: UInt32 = 0x0001
    var ppi: Double = 110.0

    /// Derive a family of selectable modes from the base resolution (aspect preserved,
    /// even-aligned): 100% / 83% / 75% / 67% / 53%.
    static func scaledModeList(w: UInt32, h: UInt32) -> [(w: UInt32, h: UInt32, rate: Double)] {
        var out: [(w: UInt32, h: UInt32, rate: Double)] = [(w, h, 60), (w, h, 30)]   // desired mode first
        for s in [5.0 / 6.0, 0.75, 2.0 / 3.0, 8.0 / 15.0] {
            let mw = Int((Double(w) * s).rounded(.down)) & ~1
            let mh = Int((Double(h) * s).rounded(.down)) & ~1
            if mw >= 640, mh >= 480, mw < Int(w), mh < Int(h) {
                out.append((UInt32(mw), UInt32(mh), 60))
            }
        }
        return out
    }
}

/// Must be used on the main thread (holding the object = the display exists; lifetime =
/// helper process lifetime).
final class VirtualDisplayController {

    private(set) var displayID: CGDirectDisplayID = kCGNullDirectDisplay
    private(set) var object: NSObject? = nil
    private let config: VirtualDisplayConfig

    init(config: VirtualDisplayConfig) {
        self.config = config
    }

    /// Switch display mode (applySettings again on the existing display object — no
    /// rebuild, no process kill). Best practice: a mode switch takes ~0.1s (a rebuild
    /// takes 2-3s and jumps windows). ⚠️ Must be called on the main thread
    /// (CGVirtualDisplay red line).
    func applyMode(w: Int, h: Int) {
        precondition(Thread.isMainThread)
        guard let obj = object,
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type else { return }

        func makeMode(_ w: UInt32, _ h: UInt32, _ rate: Double) -> NSObject {
            let allocated = modeClass.perform(NSSelectorFromString("alloc"))!.takeRetainedValue() as! NSObject
            let sel = NSSelectorFromString("initWithWidth:height:refreshRate:")
            typealias ModeInit = @convention(c) (NSObject, Selector, UInt, UInt, Double) -> AnyObject?
            let mode = unsafeBitCast(allocated.method(for: sel), to: ModeInit.self)(allocated, sel, UInt(w), UInt(h), rate)
            return mode! as! NSObject
        }
        var modes = [NSObject]()
        for m in VirtualDisplayConfig.scaledModeList(w: UInt32(w), h: UInt32(h)) {
            modes.append(makeMode(m.w, m.h, m.rate))   // new orientation first
        }
        let settings = settingsClass.init()
        settings.setValue(false, forKey: "hiDPI")
        settings.setValue(modes, forKey: "modes")
        _ = obj.perform(NSSelectorFromString("applySettings:"), with: settings)
        AgentLog.shared.info("vdhelper", "mode switched -> \(w)x\(h)@60 (display object unchanged, zero interruption)")
    }

    /// Create with the given identity (called inside the helper process). No residual
    /// wait / identity persistence here — those belong to the parent's VDService
    /// (retrying with a new process is the only workable failure recovery).
    /// ⚠️ Must be called on the main thread (CGVirtualDisplay red line).
    static func createWithIdentifier(w: Int, h: Int, product: UInt32, serial: UInt32) throws -> VirtualDisplayController {
        precondition(Thread.isMainThread)
        var cfg = VirtualDisplayConfig()
        cfg.width = UInt32(w)
        cfg.height = UInt32(h)
        cfg.product = product
        cfg.serial = serial
        let controller = VirtualDisplayController(config: cfg)
        _ = try controller.create()
        return controller
    }

    static func activeIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    /// Number of OmniDisplay virtual screens in the system (vendor 0x4F44 'OD').
    static func omniDisplayCount() -> Int {
        activeIDs().filter { CGDisplayVendorNumber($0) == 0x4F44 }.count
    }

    @discardableResult
    func create() throws -> CGDirectDisplayID {
        precondition(Thread.isMainThread, "CGVirtualDisplay must be created on main thread")
        var captured: (NSObject, CGDirectDisplayID)? = nil
        var thrown: Error? = nil
        autoreleasepool {
            do { captured = try Self.createLocked(config) } catch { thrown = error }
        }
        if let e = thrown { throw e }
        guard let (obj, id) = captured else { throw VDError.createFailed }
        // Wait for WindowServer to finish registering (sleep-poll; displayID is already
        // synchronously available after init).
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if Self.activeIDs().contains(id) { break }
            usleep(80_000)
        }
        guard Self.activeIDs().contains(id) else {
            throw VDError.createFailed
        }
        object = obj
        displayID = id
        return id
    }


    private static func createLocked(_ config: VirtualDisplayConfig) throws -> (NSObject, CGDirectDisplayID) {
        guard let descClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type,
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let displayClass = NSClassFromString("CGVirtualDisplay") as? NSObject.Type else {
            throw VDError.classesMissing
        }

        let idsBefore = activeIDs()

        let desc = descClass.init()
        desc.setValue(config.name, forKey: "name")
        desc.setValue(config.vendor, forKey: "vendorID")
        desc.setValue(config.product, forKey: "productID")
        desc.setValue(config.serial, forKey: "serialNum")
        // maxPixels takes the larger of the two dimensions (to accommodate later
        // applyMode rotation switches — best practice).
        let maxDim = max(config.width, config.height)
        desc.setValue(maxDim, forKey: "maxPixelsWide")
        desc.setValue(maxDim, forKey: "maxPixelsHigh")
        desc.setValue(NSValue(size: CGSize(width: Double(maxDim) / config.ppi * 25.4,
                                           height: Double(maxDim) / config.ppi * 25.4)),
                      forKey: "sizeInMillimeters")

        func makeMode(_ w: UInt32, _ h: UInt32, _ rate: Double) -> NSObject {
            let allocated = modeClass.perform(NSSelectorFromString("alloc"))!.takeRetainedValue() as! NSObject
            let sel = NSSelectorFromString("initWithWidth:height:refreshRate:")
            typealias ModeInit = @convention(c) (NSObject, Selector, UInt, UInt, Double) -> AnyObject?
            let mode = unsafeBitCast(allocated.method(for: sel), to: ModeInit.self)(allocated, sel, UInt(w), UInt(h), rate)
            return mode! as! NSObject
        }
        var modes = [NSObject]()
        for m in (config.modeList ?? VirtualDisplayConfig.scaledModeList(w: config.width, h: config.height)) {
            modes.append(makeMode(m.w, m.h, m.rate))   // desired mode first (red line)
        }
        let settings = settingsClass.init()
        settings.setValue(config.hiDPI, forKey: "hiDPI")
        settings.setValue(modes, forKey: "modes")

        // alloc/init ownership: the +1 from alloc is anchored with Unmanaged and released
        // once via defer regardless of outcome — failure path: init self-releases (-1) +
        // defer (-1) → rc reaches zero; success path: only the caller's reference remains.
        guard let rawAlloc = displayClass.perform(NSSelectorFromString("alloc")) else {
            throw VDError.classesMissing
        }
        let allocated = rawAlloc.takeUnretainedValue() as! NSObject
        let anchor = Unmanaged.passRetained(allocated)   // +1 anchor (prevents a dangling reference after init failure)
        defer { anchor.release() }
        guard let display = allocated.perform(NSSelectorFromString("initWithDescriptor:"), with: desc)?
            .takeUnretainedValue() as? NSObject else {
            // F1: when init returns nil the display may already be registered (the object
            // leaks with an abnormal rc). The helper process's remedy for this case is
            // simply "exit immediately" (process exit = the leaked display unregisters
            // with it); here we only detect and faithfully throw upward — no in-process
            // rescue attempts (history shows they don't work).
            var added = false
            let deadline = Date().addingTimeInterval(0.5)
            while Date() < deadline {
                let idsAfter = activeIDs()
                if idsAfter.contains(where: { !idsBefore.contains($0) }) { added = true; break }
                usleep(50_000)   // display registration into the active list may lag
            }
            if added {
                // One explicit extra release to bring rc to zero, keeping the process-exit
                // path cleaner (defensive).
                Unmanaged.passUnretained(allocated).release()
            }
            throw VDError.createFailed
        }
        _ = display.perform(NSSelectorFromString("applySettings:"), with: settings)
        guard let idNum = display.value(forKey: "displayID") as? NSNumber else { throw VDError.noDisplayID }
        let id = idNum.uint32Value
        guard id != kCGNullDirectDisplay else { throw VDError.noDisplayID }
        return (display, id)
    }
}
