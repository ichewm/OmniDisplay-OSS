// AppDelegate.swift — App 生命周期 + 配对四态弹窗 + 首启向导窗口（NSWindow 承载）
import AppKit
import ServiceManagement
import SwiftUI
import Combine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    /// 所有自有窗口的锚定屏（2026-11-04 用户实测：窗口在多块物理屏间乱飞——
    /// 向导一块屏、弹窗另一块屏。根因：NSWindow.center()/系统默认摆放跟随
    /// 「焦点屏」，焦点在哪块屏窗口就落哪。统一显式锚定主屏（含菜单栏的屏），
    /// 保证向导/设置/弹窗永远在同一块物理屏上）。
    private static var anchorScreen: NSScreen {
        NSScreen.screens.first ?? NSScreen.main ?? NSScreen.screens[0]
    }

    /// 把窗口居中放到锚定屏（替代 NSWindow.center() 的焦点屏跟随行为）
    private func placeOnAnchorScreen(_ w: NSWindow) {
        let sf = Self.anchorScreen.visibleFrame
        let f = w.frame
        w.setFrameOrigin(NSPoint(x: sf.midX - f.width / 2, y: sf.midY - f.height / 2))
    }

    /// 当前实例（macOS 26 实测：@NSApplicationDelegateAdaptor 下 NSApp.delegate 指向
    /// SwiftUI 私有的 SwiftUI.AppDelegate 转发器，(NSApp.delegate as? AppDelegate) 恒为 nil
    /// ——菜单栏按钮里那类 cast 会静默无操作，必须用本引用）
    static private(set) var active: AppDelegate?

    override init() {
        super.init()
        Self.active = self
    }

    private var onboardingWindow: NSWindow?

    // MARK: - 菜单栏（NSStatusItem，比 SwiftUI MenuBarExtra 可靠——不受 VD 增删触发的
    // 系统菜单栏刷新影响，实测 2026-11-03 频繁丢失图标）

    private var statusItem: NSStatusItem?
    private var statusPopover: NSPopover?
    private var iconCancellable: Any?
    /// 面板外点击监听（方案 B：transient 对未激活 LSUIElement App 失效，手动监听关闭）
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?

    private func setupStatusBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let imgOK = NSImage(systemSymbolName: "display", accessibilityDescription: "OmniDisplay") != nil
        AgentLog.shared.info("app", "status item created: item=\(item) button=\(item.button != nil) symbol-ok=\(imgOK)")
        item.button?.image = NSImage(systemSymbolName: "display", accessibilityDescription: "OmniDisplay")
        item.button?.target = self
        item.button?.action = #selector(toggleStatusPanel(_:))
        statusItem = item
        updateStatusIcon()
        // 观察 AppModel 变化更新图标
        iconCancellable = AppModel.shared.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.updateStatusIcon() }
        }
    }

    private func updateStatusIcon() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let m = AppModel.shared
            let name: String
            if !m.agentRunning { name = "display" }
            else if m.usbActive { name = "display.and.arrow.down" }
            else { name = "display" }
            self.statusItem?.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "OmniDisplay")
        }
    }

    @objc private func toggleStatusPanel(_ sender: NSButton) {
        if let p = statusPopover, p.isShown {
            closeStatusPanel()
            return
        }
        let p = NSPopover()
        p.contentViewController = NSHostingController(
            rootView: MenuContent().environmentObject(AppModel.shared)
        )
        p.contentSize = NSSize(width: 340, height: 520)
        p.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        statusPopover = p
        installOutsideClickMonitors()
    }

    // MARK: - 面板外点击自动关闭（方案 B，2026-11-04）
    // NSPopover.behavior = .transient 依赖「popover 是 key window」——LSUIElement 后台
    // App 未激活时 popover 拿不到 key status，点外部永不触发关闭（实测：须再点图标）。
    // 曾尝试 show 后 NSApp.activate（方案 A）——已回滚（菜单栏状态异常嫌疑）。
    // 本方案：全局+本地事件监听，点击落在面板矩形（含状态栏图标）之外 → 主动关闭。

    private func installOutsideClickMonitors() {
        removeOutsideClickMonitors()
        // 全局监听：其他 App 区域的点击（global monitor 收不到本 App 自己的事件）
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            self?.closeIfClickedOutside()
        }
        // 本地监听：本 App 区域的点击（面板自身/图标区域由矩形判断排除）
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            // 边界修复：点击落在 App 的其他子窗口（面板内的确认对话框 alert 等）上
            // ——那不是「面板范围外」，不算外部点击，不关闭（否则点 alert 按钮会把
            // 面板连 alert 一起销毁，确认操作永远点不下去）
            if let w = event.window, let self = self,
               let panelWin = self.statusPopover?.contentViewController?.view.window,
               w !== panelWin, w !== self.statusItem?.button?.window {
                return event
            }
            self?.closeIfClickedOutside()
            return event
        }
    }

    private func removeOutsideClickMonitors() {
        if let m = globalClickMonitor { NSEvent.removeMonitor(m); globalClickMonitor = nil }
        if let m = localClickMonitor { NSEvent.removeMonitor(m); localClickMonitor = nil }
    }

    private func closeIfClickedOutside() {
        guard let p = statusPopover, p.isShown,
              let panelWin = p.contentViewController?.view.window else { return }
        let mouse = NSEvent.mouseLocation   // AppKit 全局坐标（与 window.frame 同系）
        var panelFrame = panelWin.frame
        // 状态栏图标区域并入面板范围：点图标走 button action 的 toggle 关闭，
        // 避免与 monitor 竞争导致「点图标关了又立即弹开」
        if let btnWin = statusItem?.button?.window { panelFrame = panelFrame.union(btnWin.frame) }
        if !panelFrame.contains(mouse) {
            closeStatusPanel()
        }
    }

    private func closeStatusPanel() {
        statusPopover?.performClose(nil)
        removeOutsideClickMonitors()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 菜单栏（NSStatusItem 替代 SwiftUI MenuBarExtra，防频繁 VD 增删时图标丢失）
        setupStatusBar()

        // 单实例保护：双开会互相干扰（两个 VD 创建循环/繁殖孤儿 display）。
        // 竞态处理：旧实例可能正处于 quit 过程（quit→open 快速切换场景，
        // 其 VD destroy 轮询可达数秒）——先等 2.5s 复查，旧实例已退则本实例接管
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let bundleID = Bundle.main.bundleIdentifier ?? "io.omnidisplay.app"
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != selfPID }
        if let existing = others.first {
            AgentLog.shared.warn("app", "another instance detected pid=\(existing.processIdentifier); waiting for it to exit...")
            existing.activate(options: [.activateAllWindows])
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                Task { @MainActor in
                    let still = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                        .filter { $0.processIdentifier != selfPID }
                    if still.isEmpty {
                        AgentLog.shared.info("app", "previous instance exited -> this instance takes over")
                        self.startServices()
                    } else {
                        AgentLog.shared.info("app", "previous instance still alive -> this instance exits (single-instance guard)")
                        NSApp.terminate(nil)
                    }
                }
            }
            return
        }
        startServices()
    }

    /// 正常初始化（配对 UI + 向导/自动启动）
    private func startServices() {
        AppModel.shared.pairing.approvalUI = { _, name, source, current, completion in
            DispatchQueue.main.async {
                completion(PairingPrompt.present(name: name, source: source, current: current))
            }
        }

        // 首启向导 / 自动启动
        AppModel.shared.maybeShowOnboarding()
        if AppModel.shared.showOnboarding {
            showOnboardingWindow()
        }
    }

    // MARK: - 向导窗口（NSWindow 承载 SwiftUI）

    /// reset=true：销毁重建（@State 重置）——「修复」入口需要重新走 onAppear 跳页逻辑；
    /// 复用旧窗口时 SwiftUI 视图不重建，page 停在旧值（实测点「修复」弹回第 4 页死胡同）
    func showOnboardingWindow(reset: Bool = false) {
        if reset, let old = onboardingWindow {
            onboardingWindow = nil
            old.close()
        }
        if let w = onboardingWindow {
            presentWindow(w)
            return
        }
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 540),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false
        )
        w.title = "欢迎使用 OmniDisplay"
        w.level = .floating   // 同设置窗口：防被前台 App 压住
        w.appearance = NSApp.appearance   // 跟随系统浅色/深色（防固定浅色模式）
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: OnboardingView().environmentObject(AppModel.shared))
        onboardingWindow = w
        presentWindow(w)
    }

    /// 关闭向导窗口：缩小+淡出动画，缩向主屏右上（菜单栏方向），
    /// 向用户暗示“以后在菜单栏找我们”（动画目标也锚定主屏，与窗口同屏）
    func closeOnboardingWindow() {
        guard let w = onboardingWindow else { return }
        let screenFrame = Self.anchorScreen.visibleFrame
        let target = NSRect(x: screenFrame.maxX - 40, y: screenFrame.maxY - 10, width: 20, height: 12)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.4
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            w.animator().setFrame(target, display: false)
            w.animator().alphaValue = 0
        }, completionHandler: {
            DispatchQueue.main.async {
                w.orderOut(nil)
                w.setFrame(NSRect(x: 0, y: 0, width: 480, height: 540), display: false)
                w.alphaValue = 1
            }
        })
    }

    // MARK: - 设置窗口（自建：macOS 26 菜单栏 App 的 Settings scene 不可靠）

    private var settingsWindow: NSWindow?

    func showSettingsWindow() {
        if let w = settingsWindow {
            presentWindow(w)
            return
        }
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 510),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false
        )
        w.title = "OmniDisplay 设置"
        w.level = .floating   // LSUIElement 后台 App 的常规窗口会被前台 App 压住，浮层保证可见
        w.appearance = NSApp.appearance   // 跟随系统浅色/深色（防固定浅色模式）
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: SettingsView().environmentObject(AppModel.shared))
        settingsWindow = w
        presentWindow(w)
    }

    /// 前置显示窗口：每次显示都重新锚定主屏（复用窗口的 frame 可能停在
    /// 关闭动画的复位位置 (0,0)——旧版只在创建时定位，复用时窗口乱飞/出屏，
    /// CGWindowList 实测窗口落在 (0,612) 屏外区域 2026-11-04）
    private func presentWindow(_ w: NSWindow) {
        placeOnAnchorScreen(w)
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        w.orderFrontRegardless()   // 无条件前置：不依赖 App 激活状态
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, weak w] in
            guard self != nil, let w = w, w.isVisible else { return }
            NSApp.activate(ignoringOtherApps: true)
            if !w.isKeyWindow { w.makeKeyAndOrderFront(nil) }
            w.orderFrontRegardless()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        removeOutsideClickMonitors()   // 防 monitor 悬挂
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A normal quit has the same observable result as Stop Service.
        // AppKit keeps its run loop alive while the helper unregisters the display.
        AppModel.shared.prepareForTermination { stopped in
            sender.reply(toApplicationShouldTerminate: stopped)
            if !stopped {
                let alert = NSAlert()
                alert.messageText = "尚未确认虚拟屏已关闭"
                alert.informativeText = "服务已停止。请稍后再点一次退出，以重新检查虚拟屏。"
                alert.runModal()
            }
        }
        return .terminateLater
    }
}
