// Logger.swift — Agent logging system
// Dual output: stdout + file (~/Library/Logs/OmniDisplay/agent-latest.log, size-bounded rotation)
// Design philosophy: you just test; diagnosis comes from reading logs. High-frequency events are aggregated per second by each module; per-frame/per-event writes are forbidden.

import Foundation
import CoreGraphics
import ApplicationServices
import Darwin

final class AgentLog: Sendable {
    static let shared = AgentLog()

    private let lock = NSLock()
    private let file: RollingLog
    /// Whether to mirror to stdout synchronously (must be OFF in the --vd-helper child: stdout is the JSON protocol channel to the parent).
    private let echoStdout: Bool
    private let echoStderr: Bool

    let logPath: String

    /// Dedicated log for the VD helper child (separated from the main session log so the two processes never write the same file).
    static var helperLogPath: String {
        NSHomeDirectory() + "/Library/Logs/OmniDisplay/vd-helper.log"
    }

    private init() {
        minLevel = Self.resolveMinLevel()
        let helper = VDHelperMode.isHelperInvocation()
        let path = ProcessInfo.processInfo.environment["OMNIDISPLAY_LOG"]
            ?? NSHomeDirectory() + "/Library/Logs/OmniDisplay/agent-latest.log"
        logPath = helper ? Self.helperLogPath : path
        file = RollingLog(path: logPath, limit: helper ? 1_000_000 : 4_000_000, backups: helper ? 1 : 3)
        echoStdout = !helper
        echoStderr = helper
    }

    enum Level: String {
        case D = "DEBUG", I = "INFO", W = "WARN", E = "ERROR"
        /// Severity ordering (for level filtering: D < I < W < E).
        var rank: Int {
            switch self { case .D: return 0; case .I: return 1; case .W: return 2; case .E: return 3 }
        }
        var label: String { "debug/info/warn/error".components(separatedBy: "/")[rank] }
    }

    /// Minimum output level (log-leveling, 2026-11-05):
    ///   Priority: env OMNIDISPLAY_LOG_LEVEL > UserDefaults omnidisplay.logLevel
    ///   > build-type default (Debug build = full debug; Release build = errors only).
    ///   Example to raise level for diagnosis: OMNIDISPLAY_LOG_LEVEL=info .build/release/OmniDisplayAgent ...
    ///   (GUI App: defaults write io.omnidisplay.app omnidisplay.logLevel info)
    private let minLevel: Level

    private static func resolveMinLevel() -> Level {
        func parse(_ s: String?) -> Level? {
            guard let s = s?.lowercased() else { return nil }
            switch s {
            case "debug", "d": return .D
            case "info", "i": return .I
            case "warn", "warning", "w": return .W
            case "error", "e": return .E
            default: return nil
            }
        }
        let env = ProcessInfo.processInfo.environment["OMNIDISPLAY_LOG_LEVEL"]
        let ud = UserDefaults.standard.string(forKey: "omnidisplay.logLevel")
        if let l = parse(env) ?? parse(ud) { return l }
        // --vd-helper / --vd-clean children: default info (separate small log;
        // all lines are key VD lifecycle events — mode switch/create/SIGTERM — where
        // noise reduction is pointless and hurts diagnosis).
        if VDHelperMode.isHelperInvocation() { return .I }
        #if DEBUG
        return .D
        #else
        return .E
        #endif
    }

    func log(_ level: Level, _ module: String, _ msg: String, force: Bool = false) {
        // Level filter: anything below minLevel is dropped (force keeps lines that must land on disk, like the session header).
        guard force || level.rank >= minLevel.rank else { return }
        let ts = Self.tsFormatter.string(from: Date())
        let line = "\(ts) [\(level.rawValue)] [\(module)] \(msg)"
        write(line: line)
    }

    private func write(line: String) {
        lock.lock()
        if echoStdout { print(line) }
        if echoStderr { fputs(line + "\n", stderr) }
        file.append(line)
        lock.unlock()
    }

    func info(_ m: String, _ msg: String) { log(.I, m, msg) }
    func warn(_ m: String, _ msg: String) { log(.W, m, msg) }
    func error(_ m: String, _ msg: String) { log(.E, m, msg) }
    func debug(_ m: String, _ msg: String) { log(.D, m, msg) }

    func flush() {
        lock.lock(); defer { lock.unlock() }
        file.flush()
    }

    /// Session header: environment + permissions + arguments (the first entry point for diagnosis; force writes unconditionally —
    /// it must exist even in error-only mode, otherwise errors lack context).
    func writeHeader(opts: (w: Int, h: Int, fps: Int, bitrate: Int), args: [String]) {
        func h(_ m: String, _ msg: String) { log(.I, m, msg, force: true) }
        let os = ProcessInfo.processInfo
        let model = hostModel()
        let vdProbe = NSClassFromString("CGVirtualDisplay") != nil ? "available" : "MISSING(!)"
        // The single source of the version number = MARKETING_VERSION in Config/Version.xcconfig (propagated via Info.plist).
        // Never hardcode a version anywhere; the CLI (swift build, no Info.plist) falls back to "dev".
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        h("boot", "=== OmniDisplay Agent v\(appVersion) session ===")
        h("boot", "log level: \(minLevel.rawValue) (raise via OMNIDISPLAY_LOG_LEVEL or defaults omnidisplay.logLevel)")
        h("boot", "macOS \(os.operatingSystemVersionString) | \(model) | pid \(getpid())")
        h("boot", "args: \(args.joined(separator: " "))")
        h("boot", "config: \(opts.w)x\(opts.h)@\(opts.fps) h264 \(opts.bitrate)bps")
        // SIGPIPE immunity regression anchor (2026-11-04: the main App was once killed by SIGPIPE; the entry point sets signal(SIGPIPE, SIG_IGN)
        // and this idempotent re-set leaves a log anchor for run-tests.sh to assert).
        signal(SIGPIPE, SIG_IGN)
        h("boot", "SIGPIPE: ignored (writing to a closed socket no longer kills the process)")
        h("boot", "CGVirtualDisplay private API: \(vdProbe)")
        h("boot", "TCC screen-capture: \(CGPreflightScreenCaptureAccess() ? "granted" : "DENIED")")
        h("boot", "TCC accessibility: \(AXIsProcessTrusted() ? "granted" : "DENIED(input-inject-will-fail)")")
        h("boot", "TCC listen-event: \(CGPreflightListenEventAccess() ? "granted" : "denied(optional)")")
        h("boot", "displays at boot: \(VirtualDisplayController.activeIDs().map(String.init).joined(separator: ","))")
        h("boot", "log file: \(logPath)")
    }

    private func hostModel() -> String {
        var size: Int = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return "?" }
        var buf = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &buf, nil, nil, 0)
        return String(cString: buf)
    }

    private static let tsFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss.SSS"
        return f
    }()
}

/// Counter collection: modules bump thread-safely; the stats timer aggregates, prints and zeroes them every second.
/// All access to counters, including drain and reset, takes the same lock.
final class Metrics: @unchecked Sendable {
    static let shared = Metrics()
    private let lock = NSLock()
    private var counters: [String: Int] = [:]

    func bump(_ key: String, _ n: Int = 1) {
        lock.lock(); counters[key, default: 0] += n; lock.unlock()
    }

    /// Drain (take and zero) everything.
    func drain() -> [String: Int] {
        lock.lock(); defer { lock.unlock() }
        let c = counters
        counters.removeAll(keepingCapacity: true)
        return c
    }
}
