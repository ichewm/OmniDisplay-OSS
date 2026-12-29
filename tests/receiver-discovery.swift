// Compile the real DeviceBrowser with deterministic discovery and session callbacks.
// A cancelled browser can still have events waiting on the main actor.
import Foundation
import Network

@MainActor
final class NWBrowser {
    struct Result { let endpoint: NWEndpoint }
    static var last: NWBrowser?
    var stateUpdateHandler: ((Network.NWBrowser.State) -> Void)?
    var browseResultsChangedHandler: (([Result], Void) -> Void)?
    var cancelled = false

    init(for descriptor: Network.NWBrowser.Descriptor, using params: NWParameters) {}
    func start(queue: DispatchQueue) { Self.last = self }
    func cancel() { cancelled = true }
}

final class Session {
    var onState: ((String, Bool, String?) -> Void)?
    init(macEndpoint: NWEndpoint) {}
    func start() {}
    func stop() {}
}

struct DiscoveryLog {
    func info(_ module: String, _ message: String) {}
    func warn(_ module: String, _ message: String) {}
    func error(_ module: String, _ message: String) { precondition(module == "bonjour") }
}
let RLog = DiscoveryLog()

@main
struct DiscoveryTest {
    @MainActor
    static func main() async {
        let picker = DeviceBrowser()
        let endpoint = NWEndpoint.service(name: "test", type: "_omnidisplay._tcp", domain: "local.", interface: nil)
        picker.startBrowsing()
        for _ in 1...3 {
            let scan = NWBrowser.last!
            precondition(!scan.cancelled)
            scan.browseResultsChangedHandler?([.init(endpoint: endpoint)], ())
            await drain()
            precondition(picker.devices.count == 1)
            let device = picker.devices[0]
            picker.connect(device)
            precondition(scan.cancelled)
            let old = picker.session!
            picker.connect(device)
            let current = picker.session!
            precondition(current !== old)
            old.onState?("stale", false, "obsolete")
            await drain()
            precondition(picker.phase == .connecting && picker.session === current)
            let other = DeviceBrowser()
            other.connect(device)
            precondition(other.session !== current && picker.session === current)
            precondition(picker.session === current)
            let status = picker.statusText
            picker.startBrowsing()
            precondition(NWBrowser.last === scan)
            scan.stateUpdateHandler?(.failed(.dns(-65569)))
            await drain()
            precondition(picker.statusText == status)
            picker.disconnect()
            precondition(picker.phase == .browsing && NWBrowser.last !== scan && other.session != nil)
            scan.browseResultsChangedHandler?([.init(endpoint: endpoint)], ())
            await drain()
            precondition(picker.devices.isEmpty)
        }
        picker.stopBrowsing()
        let failing = DeviceBrowser(retryDelay: .milliseconds(10))
        failing.startBrowsing()
        for attempt in 0...3 {
            let scan = NWBrowser.last!
            scan.browseResultsChangedHandler?([.init(endpoint: endpoint)], ())
            await drain()
            precondition(failing.devices.count == 1)
            scan.stateUpdateHandler?(.failed(.dns(-65569)))
            await drain()
            precondition(scan.cancelled && failing.devices.isEmpty)
            scan.browseResultsChangedHandler?([.init(endpoint: endpoint)], ())
            try? await Task.sleep(for: .milliseconds(90))
            precondition(failing.devices.isEmpty)
            precondition((NWBrowser.last === scan) == (attempt == 3))
        }
        let failed = NWBrowser.last!
        failing.refreshBrowsing()
        let fresh = NWBrowser.last!
        precondition(failed !== fresh && failing.statusText.isEmpty)
        fresh.stateUpdateHandler?(.failed(.dns(-65569)))
        await drain()
        failing.stopBrowsing()
        try? await Task.sleep(for: .milliseconds(50))
        precondition(NWBrowser.last === fresh && fresh.cancelled)
        print("  ✅ failed discovery clears stale Macs, retries three times and respects manual refresh and stop")
        print("  ✅ discovery stops while connected, ignores stale callbacks and restarts on return (3 cycles)")
    }

    @MainActor
    static func drain() async {
        await withCheckedContinuation { continuation in
            Task { @MainActor in continuation.resume() }
        }
    }
}
