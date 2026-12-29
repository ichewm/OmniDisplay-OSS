// OmniDisplayApp.swift — 菜单栏应用（v0.7 UX 重构）
// 信息层级：状态区(大) → 指标条 → 快捷操作 → 设备管理(折叠) → 底部
import SwiftUI
import ServiceManagement

@main
struct OmniDisplayApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    init() {
        // ── SIGPIPE 免疫（必须在任何 socket 使用之前）──
        // 2026-11-04 实测主 App 被 SIGPIPE 杀死（launchd: exited due to SIGPIPE）：
        // USB 隧道被对端 RST 后，视频线程在 teardown 竞态窗口向旧 fd 发送 send()
        // → BSD 默认 SIGPIPE 终止进程。macOS 无 MSG_NOSIGNAL，进程级忽略 + fd 级 SO_NOSIGPIPE 双保险。
        signal(SIGPIPE, SIG_IGN)

        // ── helper 子进程分派（必须在任何 App 状态初始化之前）──
        if VDHelperMode.isHelperInvocation() {
            VDHelperMode.run()
        }
    }

    // 菜单栏由 AppDelegate 的 NSStatusItem 管理（比 SwiftUI MenuBarExtra 可靠——
    // 后者在频繁增删 VD 触发的系统菜单栏刷新中偶尔丢失图标，实测 2026-11-03）
    var body: some Scene {
        Settings { EmptyView() }   // macOS 要求至少一个 Scene
    }
}

// MARK: - 主面板

struct MenuContent: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                HeroStatusView(model: model)
                QuickActionsView(model: model)
                DevicesCard(model: model)
                FooterCard(model: model)
            }
            .padding(10)
        }
        .frame(width: 320, height: 500)
        .onAppear {
            model.refreshPermissions()
            model.refreshLoginStatus()
        }
    }
}

// MARK: - 状态区（视觉重心：连接状态 + 活跃设备 + 通道）

struct HeroStatusView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                // 状态图标
                ZStack {
                    Circle()
                        .fill(statusColor.opacity(0.22))
                        .frame(width: 40, height: 40)
                    Image(systemName: statusIcon)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(statusColor)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(statusTitle)
                        .font(.system(size: 14, weight: .semibold))
                    Text(statusSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if model.agentRunning {
                // 指标条
                HStack(spacing: 0) {
                    metric("\(model.liveStats["fps"] ?? 0)", "FPS")
                    divider
                    metric(String(format: "%.1f", Double(model.liveStats["kbps"] ?? 0) / 1000), "Mbps")
                    divider
                    metric("\(model.liveStats["keyframes"] ?? 0)", "关键帧/s")
                    divider
                    metric("\(model.liveStats["in"] ?? 0)", "输入/s")
                }
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 8).fill(.quinary))
            }

            // 权限异常警示（只要权限缺失就显示——不跟 agentRunning 绑定：
            // 运行中权限被撤销 → 服务自动停止 → agentRunning=false，若绑定服务状态
            // 警示条会消失；「重新运行向导」按钮删除后这里就是唯一修复入口，
            // 不能出现死路 2026-11-04）
            if !model.permScreen || !model.permAX {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                    Text(!model.permScreen ? "屏幕录制权限缺失" : "辅助功能权限缺失")
                    Spacer()
                    Button("修复") { model.rerunOnboarding() }
                        .buttonStyle(.link).font(.caption)
                }
                .font(.caption)
                .foregroundStyle(.orange)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(.orange.opacity(0.1)))
            }

            // 启动失败时保留原因和重试入口。
            if let serviceError = model.serviceError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                    Text(serviceError).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("重试") { model.startAgent() }
                        .buttonStyle(.link).font(.caption)
                }
                .font(.caption)
                .foregroundStyle(.red)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(.red.opacity(0.22)))
            }

            // 服务开关
            Button {
                model.agentRunning ? model.stopAgent() : model.startAgent()
            } label: {
                HStack {
                    if model.isStarting {
                        ProgressView().controlSize(.small)
                        Text("启动中…").font(.system(size: 12, weight: .medium))
                    } else {
                        Image(systemName: model.agentRunning ? "stop.fill" : "play.fill")
                        Text(model.agentRunning ? "停止服务" : "启动服务")
                            .font(.system(size: 12, weight: .medium))
                    }
                    Spacer()
                }
                .padding(.vertical, 8).padding(.horizontal, 12)
                .background(RoundedRectangle(cornerRadius: 8)
                    .fill(model.agentRunning ? Color.red.opacity(0.20) : Color.accentColor.opacity(0.22)))
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(.background).shadow(radius: 0.5))
    }

    private var statusColor: Color {
        if !model.agentRunning { return .red }
        if case .failed = model.streamState { return .red }
        return model.hasClient ? .green : .orange
    }
    private var statusIcon: String {
        if !model.agentRunning { return "stop.circle" }
        if case .failed = model.streamState { return "exclamationmark.triangle" }
        if model.usbActive { return "cable.connector" }
        return model.hasClient ? "wifi" : "antenna.radiowaves.left.and.right"
    }
    private var statusTitle: String {
        if model.serviceError != nil { return "服务启动失败" }
        if !model.agentRunning { return "服务已停止" }
        switch model.streamState {
        case .starting: return "正在启动画面"
        case .failed(.capture): return "屏幕采集失败"
        case .failed(.encoder): return "视频编码失败"
        case .failed(.display): return "虚拟屏未就绪"
        case .idle, .streaming: break
        }
        if model.hasClient { return "已连接" }
        return "等待连接"   // 不预设设备类型（iPad/iPhone/Mac 都可连）
    }
    private var statusSubtitle: String {
        if model.serviceError != nil { return "请按下方提示处理后重试" }
        if !model.agentRunning { return "点击下方按钮启动" }
        if case .failed = model.streamState { return "检查权限和设置后，在接收端重连" }
        if let name = model.activeClientName {
            let eff = model.effectiveConfig
            return "\(name) · \(model.usbActive ? "USB" : "WiFi") · \(eff?.fps ?? model.fps)fps"
        }
        return "打开 iPhone / iPad 上的 OmniDisplay App 即可连接"
    }

    private var divider: some View {
        Rectangle().fill(.quinary).frame(width: 1, height: 22)
    }
    private func metric(_ v: String, _ l: String) -> some View {
        VStack(spacing: 1) {
            Text(v).font(.system(size: 14, weight: .medium, design: .rounded))
            Text(l).font(.system(size: 8.5)).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - 快捷操作

struct QuickActionsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            quickAction(icon: "rectangle.on.rectangle", label: "排列显示器") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension")!)
            }
            quickAction(icon: "gearshape", label: "设置") {
                AppDelegate.active?.showSettingsWindow()
            }
            quickAction(icon: "doc.text.magnifyingglass", label: "诊断日志") {
                NSWorkspace.shared.selectFile(AgentLog.shared.logPath, inFileViewerRootedAtPath: "")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(.background).shadow(radius: 0.5))
    }

    private func quickAction(icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 15))
                Text(label).font(.system(size: 9.5))
            }
            .frame(maxWidth: .infinity)
            .foregroundStyle(.primary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)   // AX 可按名字命中（SwiftUI 自定义 label 默认无名字）
    }
}

// MARK: - 设备管理（含确认删除）

struct DevicesCard: View {
    @ObservedObject var model: AppModel
    @State private var pendingRemoval: PairingManager.Device?
    @State private var renamingDevice: PairingManager.Device?
    @State private var renameText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("配对设备", systemImage: "personalhotspot")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Spacer()
                Text(model.pairing.trusted.isEmpty ? "" : "\(model.pairing.trusted.count) 台")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if model.pairing.trusted.isEmpty {
                Text("iPad/iPhone 首次连接并在 Mac 上确认后，会出现在这里")
                    .font(.caption2).foregroundStyle(.tertiary)
                    .padding(.vertical, 3)
            } else {
                ForEach(model.pairing.trusted) { dev in
                    deviceRow(dev)
                }
            }
            blacklistSection
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(.background).shadow(radius: 0.5))
        .alert("重命名设备", isPresented: Binding(
            get: { renamingDevice != nil },
            set: { if !$0 { renamingDevice = nil } })) {
            TextField("设备名称", text: $renameText)
            Button("保存") {
                let trimmed = renameText.trimmingCharacters(in: .whitespaces)
                if let d = renamingDevice, !trimmed.isEmpty {
                    model.pairing.rename(fingerprint: d.fingerprint, name: trimmed)
                    model.objectWillChange.send()
                }
                renamingDevice = nil
            }
            Button("取消", role: .cancel) { renamingDevice = nil }
        } message: {
            Text("iOS 上报的设备名可能是通用名（iPad/iPhone），重命名用于区分多台同类设备")
        }
        .alert("移除配对设备？", isPresented: Binding(
            get: { pendingRemoval != nil },
            set: { if !$0 { pendingRemoval = nil } })) {
            Button("移除并断开", role: .destructive) {
                if let d = pendingRemoval {
                    model.removeDevice(d)
                    model.objectWillChange.send()
                }
                pendingRemoval = nil
            }
            Button("取消", role: .cancel) { pendingRemoval = nil }
        } message: {
            Text("「\(pendingRemoval?.name ?? "")」将立即断开连接，下次连接需重新确认。")
        }
    }
    private var blacklistSection: some View {
        let entries = model.pairing.blacklistEntries
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "nosign")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                Text("已永久拒绝（\(entries.count)）")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Spacer()
            }
            if entries.isEmpty {
                Text("在配对确认选「永久拒绝」的设备会出现在这里：其连接请求将被静默拒绝，不再弹窗")
                    .font(.caption2).foregroundStyle(.tertiary)
                    .padding(.vertical, 2)
            } else {
                ForEach(entries) { e in
                    HStack(spacing: 8) {
                        Image(systemName: "iphone.slash")
                            .font(.caption)
                            .foregroundStyle(.orange.opacity(0.8))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(e.name.isEmpty ? "未知设备" : e.name).font(.caption)
                            Text("\(e.fp.prefix(8))… · \(relative(e.at))拒绝")
                                .font(.caption2).foregroundStyle(.tertiary)
                        }
                        Spacer()
                        Button {
                            withAnimation(.easeOut(duration: 0.2)) {
                                model.pairing.unblacklist(e.fp)
                            }
                            model.objectWillChange.send()
                        } label: {
                            Text("移出")
                                .font(.caption2.bold())
                                .foregroundStyle(.blue)
                                .padding(.horizontal, 9).padding(.vertical, 3)
                                .background(Capsule().fill(.blue.opacity(0.20)))
                        }
                        .buttonStyle(.borderless)
                        .help("移出后设备可重新请求配对（会再次弹窗确认）")
                    }
                    .padding(.vertical, 2)
                }
                Text("移出后设备下次连接会重新弹出配对确认")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(entries.isEmpty ? AnyShapeStyle(Color.gray.opacity(0.25)) : AnyShapeStyle(Color.orange.opacity(0.22))))
    }

    private func deviceRow(_ dev: PairingManager.Device) -> some View {
        HStack(spacing: 8) {
            let isActive = model.activeClientFp == dev.fingerprint && model.hasClient   // 按指纹匹配（同名设备不全亮）
            ZStack {
                Image(systemName: "ipad.landscape")
                    .font(.caption)
                    .foregroundStyle(.tint)
                if isActive {
                    Circle().fill(.green).frame(width: 6, height: 6)
                        .offset(x: 8, y: -6)
                }
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(dev.name).font(.caption)
                Text(relative(dev.lastSeen))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                renamingDevice = dev
                renameText = dev.name
            } label: {
                Image(systemName: "pencil")
                    .font(.caption2)
                    .foregroundStyle(.secondary.opacity(0.7))
            }
            .buttonStyle(.borderless)
            .help("重命名（区分多台同类设备）")
            Button {
                pendingRemoval = dev
            } label: {
                Image(systemName: "trash")
                    .font(.caption2)
                    .foregroundStyle(.red.opacity(0.6))
            }
            .buttonStyle(.borderless)
            .help("移除配对（需重新确认）")
        }
        .padding(.vertical, 2)
    }

    private func relative(_ d: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "zh_CN")
        return f.localizedString(for: d, relativeTo: Date())
    }
}

// MARK: - 底部

// MARK: - 自绘开关（后台 App 上系统 Toggle 的 ON 怞被 macOS 去饱和渲染，
// .tint 无效；自绘 fill 颜色不受激活状态影响，实测 2026-11-05）
struct AlwaysColoredSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label
            Spacer(minLength: 8)
            Button {
                configuration.isOn.toggle()
            } label: {
                ZStack {
                    Capsule()
                        .fill(configuration.isOn ? Color.green : Color.secondary.opacity(0.35))
                        .frame(width: 34, height: 20)
                    Circle()
                        .fill(.white)
                        .frame(width: 16, height: 16)
                        .shadow(color: .black.opacity(0.2), radius: 0.5)
                        .offset(x: configuration.isOn ? 7 : -7)
                }
                .animation(.easeInOut(duration: 0.15), value: configuration.isOn)
            }
            .buttonStyle(.plain)
        }
        .contentShape(Rectangle())
    }
}

struct FooterCard: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Toggle(isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) })) {
                    Label("开机自启动", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .toggleStyle(AlwaysColoredSwitchStyle())   // 自绘：系统 Toggle 在
                                                             // 后台 App 上 ON 怞被去饱和
                                                             // （.tint 也救不了，实测
                                                             // 2026-11-05 ×2）
                .controlSize(.mini)
                Spacer()
                // 版本号唯一源：Info.plist（project.yml MARKETING_VERSION）；无 bundle 时显示 dev
                Text("v\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")")
                    .font(.system(size: 9)).foregroundStyle(.tertiary)
            }
            if let message = model.loginMessage {
                Text(message).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                // 「重新运行向导」已删（2026-11-04）：与顶部权限警示条的「修复」按钮
                // 调同一函数（rerunOnboarding），功能重复且命名误导（用户不知道向导=权限修复）。
                // 权限修复唯一入口 = 权限缺失时面板顶部警示条的「修复」按钮。
                Spacer()
                Button("退出", role: .destructive) { NSApp.terminate(nil) }
            }
            .font(.caption)
            .buttonStyle(.link)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(.background).shadow(radius: 0.5))
    }
}
