// ReceiverLog.swift — iPad-side logging
// Writes to the app sandbox Documents/omnidisplay-receiver.log (the Mac can pull it via devicectl during joint debugging)
// Also outputs to os_log (visible in the Xcode console/Console.app).

import Foundation
import UIKit
import os

final class ReceiverLog: Sendable {
    static let shared = ReceiverLog()

    private let queue = DispatchQueue(label: "omnidisplay.rlog", qos: .utility)
    private let osLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "OmniDisplayReceiver", category: "app")
    let logPath: String
    private let file: RollingLog

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let url = docs.appendingPathComponent("omnidisplay-receiver.log")
        logPath = url.path
        file = RollingLog(path: url.path, limit: 1_000_000)
        header()
    }

    private func header() {
        let p = ProcessInfo.processInfo
        log(.I, "boot", "log level: \(minLevel.rawValue) (Xcode Run argument: -omnidisplay.logLevel info)", force: true)
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        log(.I, "boot", "=== OmniDisplay Receiver session === build=\(build) \(p.operatingSystemVersionString)", force: true)
        log(.I, "boot", "log file: \(logPath)", force: true)
    }

    enum Level: String { case D = "DEBUG", I = "INFO", W = "WARN", E = "ERROR"
        var rank: Int {
            switch self { case .D: return 0; case .I: return 1; case .W: return 2; case .E: return 3 }
        }
    }

    /// Minimum output level (leveled 2026-11-05, same shape as the Mac Logger):
    ///   UserDefaults omnidisplay.logLevel > build-type default (Debug=debug / Release=error).
    ///   To raise the level for diagnosis in silent Release mode: once the iPad is connected,
    ///   the Mac side cannot change its defaults — use devicectl from the Mac or the Xcode
    ///   console (the os_log branch is unaffected by this filter; info still reaches the system log).
    private let minLevel: Level = {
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
        if let l = parse(UserDefaults.standard.string(forKey: "omnidisplay.logLevel")) { return l }
        #if DEBUG
        return .D
        #else
        return .E
        #endif
    }()

    func log(_ level: Level, _ module: String, _ msg: String, force: Bool = false) {
        guard force || level.rank >= minLevel.rank else { return }
        let ts = Self.ts.string(from: Date())
        let line = "\(ts) [\(level.rawValue)] [\(module)] \(msg)"
        queue.async { [file] in file.append(line) }
        switch level {
        case .E: self.osLog.error("\(module, privacy: .public): \(msg, privacy: .private)")
        case .W: self.osLog.warning("\(module, privacy: .public): \(msg, privacy: .private)")
        default: self.osLog.info("\(module, privacy: .public): \(msg, privacy: .private)")
        }
    }

    func info(_ m: String, _ msg: String) { log(.I, m, msg) }
    func warn(_ m: String, _ msg: String) { log(.W, m, msg) }
    func error(_ m: String, _ msg: String) { log(.E, m, msg) }
    func debug(_ m: String, _ msg: String) { log(.D, m, msg) }

    private static let ts: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss.SSS"
        return f
    }()
}

/// iPad-side high-frequency event counters (aggregated into the log every second).
final class RMetrics: Sendable {
    static let shared = RMetrics()
    private let counters = OSAllocatedUnfairLock(initialState: [String: Int]())
    @MainActor private static var timer: Timer?

    func bump(_ key: String, _ n: Int = 1) {
        counters.withLock { $0[key, default: 0] += n }
    }

    /// Start the per-second aggregation (once per app lifetime).
    @MainActor func startAutoReport() {
        guard Self.timer == nil else { return }
        let t = Timer(timeInterval: 1.0, repeats: true) { _ in
            let m = RMetrics.shared.drain()
            guard !m.isEmpty else { return }
            let sorted = m.sorted { $0.value > $1.value }
            let text = sorted.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            let streaming = sorted.contains { $0.key.hasPrefix("rx_") }
            if streaming {
                ReceiverLog.shared.log(.I, "stats", text)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        Self.timer = t
    }

    func drain() -> [String: Int] {
        counters.withLock { counts in
            defer { counts.removeAll(keepingCapacity: true) }
            return counts
        }
    }
}
