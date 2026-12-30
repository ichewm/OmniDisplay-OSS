import AppKit

@MainActor
enum PairingPrompt {
    static func make(name: String, source: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "「\(name)」请求连接"
        alert.informativeText = """
        连接方式：\(source == "USB" ? "USB 数据线" : "局域网")

        这台设备能查看虚拟屏，用触控或触控笔控制指针、点击、拖动、滚动和右键。远程键盘输入已禁用。
        请只允许你刚刚发起的连接。设备名称由对方提供。
        永久拒绝后可在已配对设备中解除。30 秒内未选择将拒绝本次连接。
        """
        alert.alertStyle = .warning
        // AppKit assigns Return to the first button. Keep all grants explicit.
        alert.addButton(withTitle: "拒绝本次")
        alert.addButton(withTitle: "仅本次允许")
        alert.addButton(withTitle: "允许并记住")
        alert.addButton(withTitle: "永久拒绝")
        return alert
    }

    static func decision(for response: NSApplication.ModalResponse) -> PairingManager.ApprovalResult {
        switch response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue {
        case 1: return .sessionOnly
        case 2: return .trust
        case 3: return .reject
        default: return .rejectOnce
        }
    }

    // The user can designate the virtual display as the main screen.
    // It has no visible content on the receiver until approval succeeds.
    static func approvalScreen<Screen>(_ screens: [Screen], vendor: (Screen) -> UInt32?) -> Screen? {
        screens.first { screen in
            guard let id = vendor(screen) else { return false }
            return id != 0x4F44
        }
    }

    static func present(name: String, source: String, current: @escaping @Sendable () -> Bool) -> PairingManager.ApprovalResult {
        guard current(), NSApp.modalWindow == nil else { return .rejectOnce }
        guard let screen = approvalScreen(NSScreen.screens, vendor: { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            else { return nil }
            return CGDisplayVendorNumber(id)
        }) else {
            AgentLog.shared.warn("pair", "no local display available for approval")
            return .rejectOnce
        }
        let alert = make(name: name, source: source)
        alert.layout()
        let area = screen.visibleFrame
        let size = alert.window.frame.size
        let origin = NSPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2)
        alert.window.setFrameOrigin(origin)
        alert.window.collectionBehavior.insert(.moveToActiveSpace)
        alert.window.level = .floating
        NSApp.activate(ignoringOtherApps: true)
        AgentLog.shared.info("pair", "presenting approval on local display via " + source)
        let escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard NSApp.modalWindow === alert.window, event.keyCode == 53 else { return event }
            NSApp.stopModal(withCode: .alertFirstButtonReturn)
            return nil
        }
        let deadline = Date().addingTimeInterval(30)
        let timer = Timer(timeInterval: 1, repeats: true) { _ in
            // The countdown is scheduled exclusively on RunLoop.main.
            MainActor.assumeIsolated {
                guard NSApp.modalWindow === alert.window else { return }
                let seconds = Int(ceil(deadline.timeIntervalSinceNow))
                if !current() || seconds <= 0 {
                    NSApp.stopModal(withCode: .alertFirstButtonReturn)
                } else {
                    alert.buttons[0].title = "拒绝本次（\(seconds)s）"
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        defer {
            timer.invalidate()
            if let escape { NSEvent.removeMonitor(escape) }
        }
        let result = alert.runModal()
        return current() && deadline.timeIntervalSinceNow > 0 ? decision(for: result) : .rejectOnce
    }
}
