// main.swift — OmniDisplay Agent CLI entry point (v0.5: AgentRuntime + pairing security)
// The menu bar App (OmniDisplayApp) is the recommended way to run; the CLI is kept for debugging.
// Pairing confirmation: osascript system dialog (30s timeout = reject).

import Foundation
import CoreGraphics

struct CLIOptions {
    var w = 1920, h = 1440, fps = 60
    var bitrate = 12_000_000
    var usbEnabled = true
    static func parse() -> CLIOptions {
        var o = CLIOptions()
        let args = CommandLine.arguments
        var i = 1
        func val() -> Int {
            i += 1
            guard i < args.count, let value = Int(args[i]), value > 0, value <= Int32.max else {
                fputs("Expected a positive integer argument\n", stderr)
                exit(64)
            }
            return value
        }
        while i < args.count {
            switch args[i] {
            case "--w": o.w = val()
            case "--h": o.h = val()
            case "--fps": o.fps = val()
            case "--bitrate": o.bitrate = val()
            case "--no-usb": o.usbEnabled = false
            default: break
            }
            i += 1
        }
        return o
    }
}

setvbuf(stdout, nil, _IOLBF, 0)

// ── SIGPIPE immunity (measured 2026-11-04: after the USB tunnel got RST by the peer, the video thread's send()
// on the old fd raised SIGPIPE and killed the whole process. Ignored process-wide here; USBTransport adds fd-level
// SO_NOSIGPIPE as defense in depth) ──
signal(SIGPIPE, SIG_IGN)

// ── Helper child dispatch (must happen before any Agent initialization) ──
// --vd-helper = create and hold the virtual display as a resident; --vd-clean = claim orphan displays then exit to unregister.
// These two modes never return and never touch the Agent's main logic / session log / stdout (stdout is the JSON protocol channel).
if VDHelperMode.isHelperInvocation() {
    MainActor.assumeIsolated { VDHelperMode.run() }
}

let cliOpts = CLIOptions.parse()
let L = AgentLog.shared
let M = Metrics.shared
L.writeHeader(opts: (cliOpts.w, cliOpts.h, cliOpts.fps, cliOpts.bitrate), args: CommandLine.arguments)

// Pairing management (CLI: osascript dialog confirmation).
#if INTEGRATION_TEST
final class MemoryTokens: TokenStore {
    var items = [String: String]()
    func read(_ account: String) -> String? { items[account] }
    func write(_ token: String, for account: String) -> Bool { items[account] = token; return true }
    func remove(_ account: String) -> Bool { items[account] = nil; return true }
}
let pairing = PairingManager(tokens: MemoryTokens())
#else
let pairing = PairingManager()
#endif
pairing.approvalUI = { fp, name, source, current, completion in
    #if INTEGRATION_TEST
    completion(fp == "SMOKE-TEST-FP-001" && !cliOpts.usbEnabled && source == "WiFi" ? .trust : .rejectOnce)
    #else
    DispatchQueue.global().async {
        guard current() else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        // Keep untrusted text out of the AppleScript program.
        let script = """
        on run argv
            set prompt to "允许设备「" & (item 1 of argv) & "」查看虚拟屏并通过触控或触控笔移动指针、点击、拖动、滚动和右键？远程键盘输入已禁用。" & return & (item 2 of argv)
            set choice to display dialog prompt with title "OmniDisplay" buttons {"拒绝", "仅本次", "允许"} default button 1 with icon caution giving up after 30
            if gave up of choice then return "拒绝"
            return button returned of choice
        end run
        """
        p.arguments = ["-e", script, "--", name, String(fp.prefix(12))]
        let out = Pipe()
        p.standardOutput = out
        do { try p.run() } catch { completion(.rejectOnce); return }
        p.waitUntilExit()
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        switch text.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "允许": completion(.trust)
        case "仅本次": completion(.sessionOnly)
        default: completion(.rejectOnce)
        }
    }
    #endif
}

let runtime = AgentRuntime(
    options: AgentRuntime.Options(w: cliOpts.w, h: cliOpts.h, fps: cliOpts.fps,
                                  bitrate: cliOpts.bitrate, maxBitrate: cliOpts.bitrate,
                                  usbEnabled: cliOpts.usbEnabled),
    pairing: pairing
)

// Install both handlers before starting the service. An ordinary supervisor
// stop must clean up the helper just like an interactive Ctrl-C.
let shutdownSignals = [(SIGINT, "SIGINT"), (SIGTERM, "SIGTERM")]
let shutdownSources = shutdownSignals.map { number, name in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler {
        L.info("boot", "\(name) — shutting down…")
        let clean = runtime.stop()
        L.info("boot", "=== session end ===")
        L.flush()
        exit(clean ? 0 : 1)
    }
    source.resume()
    return source
}

if case .failure(let reason) = runtime.start() {
    L.error("boot", "FATAL: \(reason.guidance)")
    exit(2)
}

L.info("boot", "READY — paired devices: \(pairing.trusted.count)")
RunLoop.current.run()
