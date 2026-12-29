// BrowseView.swift — iPad home/connect/display (v0.7 UX fixes)
import SwiftUI

struct BrowseView: View {
    @State private var pendingForget: DiscoveredMac?
    @State private var forgetFailed = false
    @StateObject private var browser = DeviceBrowser()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationView {
            Group {
                switch browser.phase {
                case .browsing, .connecting:
                    browsePage
                case .streaming, .reconnecting:
                    displayPage
                case .failed(let msg):
                    failedPage(msg)
                }
            }
            .navigationTitle("OmniDisplay")
            .navigationBarHidden(browser.phase == .streaming || browser.phase == .reconnecting)
        }
        .navigationViewStyle(.stack)
        .statusBarHidden(browser.phase == .streaming || browser.phase == .reconnecting)
        .persistentSystemOverlays(.hidden)
        .confirmationDialog("忘记这台 Mac 的配对和证书？", isPresented: Binding(
            get: { pendingForget != nil }, set: { if !$0 { pendingForget = nil } }
        ), presenting: pendingForget) { device in
            Button("忘记并重新配对", role: .destructive) {
                browser.disconnect()
                forgetFailed = !Session.forget(device.endpoint)
            }
        } message: { device in
            Text("下次连接「\(device.name)」时需要重新确认。")
        }
        .alert("无法删除配对信息，请解锁后重试", isPresented: $forgetFailed) {}
        .onAppear { browser.startBrowsing() }
        .onDisappear { browser.stopBrowsing() }
        .onChange(of: scenePhase) { _, phase in
            // App resumed from background/lock -> NWBrowser may already be zombie (measured 2026-11-03); rebuild browsing
            if phase == .active, browser.phase == .browsing {
                browser.refreshBrowsing()
            }
        }
    }

    // MARK: - Browse page

    private var browsePage: some View {
        VStack(spacing: 16) {
            Image(systemName: "display")          // E1: plain icon (was a warning icon)
                .font(.system(size: 44))
                .foregroundStyle(.tint)
            Text("附近的 Mac")
                .font(.title2.bold())
            if browser.devices.isEmpty {
                VStack(spacing: 8) {
                    if browser.phase == .browsing {
                        if browser.statusText.isEmpty { ProgressView() }
                        Text(browser.statusText.isEmpty ? "正在搜索…" : browser.statusText)
                            .foregroundStyle(.secondary)
                        Button("重新搜索") { browser.refreshBrowsing() }
                            .buttonStyle(.bordered)
                    }
                    Text("请确保 Mac 菜单栏的 OmniDisplay 服务已启动\n且 iPad 与 Mac 在同一网络")
                        .font(.caption)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.tertiary)
                }.padding(.top, 4)
            } else {
                ForEach(browser.devices) { dev in
                    Button {
                        browser.connect(dev)
                    } label: {
                        HStack {
                            Image(systemName: "desktopcomputer")
                                .font(.system(size: 22))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(dev.name).font(.body)
                                Text("点按连接")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                        }
                        .padding()
                        .background(RoundedRectangle(cornerRadius: 12).fill(.quaternary))
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("忘记这台 Mac", role: .destructive) { pendingForget = dev }
                    }
                }
            }
            if browser.phase == .connecting {
                VStack(spacing: 8) {
                    ProgressView()
                    Text(browser.statusText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    // E2: cancel button while connecting
                    Button("取消") { browser.disconnect() }
                        .font(.footnote)
                        .buttonStyle(.bordered)
                }
                .padding(.top, 4)
            }
        }
        .padding()
    }

    // MARK: - Display page

    private var displayPage: some View {
        ZStack(alignment: .top) {
            if let session = browser.session {
                DisplayScreen(session: session)
                    .id(ObjectIdentifier(session))
                    .ignoresSafeArea()
            }
            if browser.phase == .reconnecting {
                Button {
                    browser.disconnect()
                } label: {
                    HStack(spacing: 6) {
                        Text(friendlyReconnectText)
                        Image(systemName: "xmark.circle")
                    }
                    .font(.footnote)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Capsule().fill(.black.opacity(0.65)))
                    .foregroundStyle(.white)
                    .padding(.top, 44)
                }
                .buttonStyle(.plain)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            // E5：退出按钮改为「断开」语义图标 + 悬停提示
            Button {
                browser.disconnect()
            } label: {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.white.opacity(0.4))
                    .shadow(radius: 2)
            }
            .padding(14)
            .help("断开并返回设备列表")
        }
    }

    private var friendlyReconnectText: String {
        let raw = browser.statusText
        // Exact-match semantics; contains("USB") is wrong — "USB 隧道就绪" is a success
        // message the old code misrendered as "USB disconnected" (wrong banner on every
        // USB takeover, 2026-11-03).
        if raw.contains("USB 断开") { return "USB 断开，正在切换网络…" }
        if raw.contains("USB 隧道就绪") { return "USB 已连接，正在启动画面…" }
        if raw.contains("服务未启动") { return "未连上 Mac（服务未开启？），持续重试…" }
        if raw.contains("建立安全") { return "正在连接 Mac…" }
        if raw.contains("重连") || raw.contains("重试") { return "连接中断，正在重连…" }
        return raw.isEmpty ? "重连中…" : raw
    }

    // MARK: - Failure page

    private func failedPage(_ msg: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 40))
                .foregroundStyle(.orange)
            Text(msg).multilineTextAlignment(.center).textSelection(.enabled)
            // E3: show unblock guidance when denied
            if msg.contains("永久拒绝") || msg.contains("黑名单") {
                VStack(spacing: 4) {
                    Text("解除方法：")
                        .font(.caption.bold())
                    Text("在 Mac 上点击菜单栏 OmniDisplay 图标 →\n配对设备 → 已永久拒绝 → 移出")
                        .font(.caption)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary))
            }
            Button("返回重试") { browser.disconnect() }
                .buttonStyle(.borderedProminent)
        }
        .padding()
    }
}

struct DisplayScreen: UIViewControllerRepresentable {
    let session: Session

    func makeUIViewController(context: Context) -> DisplayViewController {
        let vc = DisplayViewController()
        vc.session = session
        return vc
    }

    func updateUIViewController(_ vc: DisplayViewController, context: Context) {}
}
