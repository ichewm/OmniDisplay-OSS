// DeviceBrowser.swift — Bonjour scanning + session assembly
import Foundation
import Network
import SwiftUI

struct DiscoveredMac: Identifiable {
    var id: NWEndpoint { endpoint }
    let name: String
    let endpoint: NWEndpoint
}

@MainActor
final class DeviceBrowser: ObservableObject {
    @Published var devices: [DiscoveredMac] = []
    @Published var phase: Phase = .browsing
    @Published var statusText = ""

    enum Phase: Equatable {
        case browsing
        case connecting
        case streaming
        case reconnecting   // auto-reconnecting after a drop (frame kept, top banner shows status)
        case failed(String)
    }

    private var browser: NWBrowser?
    private(set) var session: Session?
    private var watchdogTimer: Timer?
    private var watchdogRestarts = 0
    private static let restartLimit = 3
    private var retry: Task<Void, Never>?
    private let retryDelay: Duration

    init(retryDelay: Duration = .seconds(1)) {
        self.retryDelay = retryDelay
    }

    func startBrowsing() {
        watchdogRestarts = 0
        startBrowsingCore()
    }

    /// Restart browsing (foreground resume / watchdog): NWBrowser can go zombie after app
    /// suspension (mDNS socket dead; no discovery events after resume -> UI stuck on
    /// "searching" forever; measured 2026-11-03: only quitting and re-entering fixed it) —
    /// restarting rebuilds the socket.
    func refreshBrowsing() {
        watchdogRestarts = 0
        startBrowsingCore()
    }

    private func startBrowsingCore() {
        guard phase == .browsing else { return }
        stopBrowsing()
        devices.removeAll()
        statusText = ""
        let params = NWParameters()
        params.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjour(type: "_omnidisplay._tcp", domain: nil), using: params)
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            let devs = results.compactMap { r -> DiscoveredMac? in
                guard case let .service(name, _, _, _) = r.endpoint else { return nil }
                return DiscoveredMac(name: name, endpoint: r.endpoint)
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                let old = self.devices.map { $0.name }
                let new = devs.map { $0.name }
                if old != new {
                    RLog.info("bonjour", "devices: \(new.isEmpty ? "(none)" : new.joined(separator: ", "))")
                }
                if !devs.isEmpty { self.statusText = "" }
                self.devices = devs
            }
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                switch state {
                case .failed(let error):
                    RLog.error("bonjour", "browse failed: \(error)")
                    self.discoveryFailed()
                case .ready:
                    RLog.info("bonjour", "browsing started (_omnidisplay._tcp)")
                default: break
                }
            }
        }
        self.browser = browser
        browser.start(queue: .global())
        startBrowsingWatchdog(for: browser)
    }

    // Failures and silent timeouts share a budget. Detach the failed
    // browser immediately so its queued results cannot repopulate the list.
    private func discoveryFailed() {
        stopBrowsing()
        devices.removeAll()
        guard watchdogRestarts < Self.restartLimit else {
            statusText = "找不到附近的 Mac，请检查本地网络权限和 Wi-Fi。"
            return
        }
        watchdogRestarts += 1
        statusText = "搜索中断，正在重试…"
        let delay = retryDelay * watchdogRestarts
        retry = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled, self.phase == .browsing else { return }
            self.startBrowsingCore()
        }
    }

    /// Browse watchdog: while browsing, 8s with no results (and devices were seen before /
    /// restart budget remains) -> rebuild the browser. Guards against a zombie NWBrowser
    /// (dead socket after suspend-resume: no error, no results).
    private func startBrowsingWatchdog(for browser: NWBrowser) {
        watchdogTimer?.invalidate()
        let t = Timer(timeInterval: 8.0, repeats: false) { [weak self, weak browser] _ in
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                guard self.phase == .browsing, self.devices.isEmpty else { return }
                guard self.watchdogRestarts < Self.restartLimit else {
                    self.statusText = "找不到附近的 Mac，请检查本地网络权限和 Wi-Fi。"
                    return
                }
                self.watchdogRestarts += 1
                RLog.warn("bonjour", "no results for 8s (NWBrowser zombie?) -> restarting browse #\(self.watchdogRestarts)")
                self.startBrowsingCore()   // counter kept; max 3 times, storm-proof
            }
        }
        RunLoop.main.add(t, forMode: .common)
        watchdogTimer = t
    }

    func stopBrowsing() {
        retry?.cancel()
        retry = nil
        browser?.cancel()
        browser = nil
        watchdogTimer?.invalidate()
        watchdogTimer = nil
    }

    func connect(_ device: DiscoveredMac) {
        // Discovery is only needed on the picker. A suspended browser can
        // otherwise report an error over the active session's reconnect banner.
        stopBrowsing()
        // Prevent double instances: fully stop the old session first (rapid taps / tapping while reconnecting).
        if let old = session {
            old.stop()
            self.session = nil
        }
        phase = .connecting
        statusText = "连接 \(device.name)…"
        let session = Session(macEndpoint: device.endpoint)
        self.session = session
        session.onState = { [weak self, weak session] text, isStreaming, error in
            Task { @MainActor in
                guard let self, let session, self.session === session else { return }
                if isStreaming {
                    self.phase = .streaming
                    self.statusText = ""
                } else if let e = error {
                    // Terminal (denied/unrecoverable): fully stop the session before switching pages —
                    // otherwise the USB listener holds port 51888 forever, and after the session
                    // reference is gone its timers/listener keep running in the background
                    self.session?.stop()
                    self.session = nil
                    self.phase = .failed(e)
                } else {
                    // Connecting/reconnecting: stay on DisplayScreen (if a session exists).
                    self.phase = .reconnecting
                    self.statusText = text
                }
            }
        }
        session.start()
    }

    func disconnect() {
        session?.stop()
        session = nil
        phase = .browsing
        startBrowsing()
    }
}
