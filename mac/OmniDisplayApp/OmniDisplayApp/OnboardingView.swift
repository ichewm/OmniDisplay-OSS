// OnboardingView.swift — 首启权限向导（ZoomIt/PermissionPilot 模式）
// 流程：欢迎 → 屏幕录制 → 辅助功能 → （需要时）重启 → 完成
// 状态实时刷新（0.5s 轮询）；屏幕录制授权后必须重启 App（TCC 按进程缓存）
import SwiftUI
// The SDK declares this read-only option key as a mutable C global.
@preconcurrency import ApplicationServices
import CoreGraphics

struct OnboardingView: View {
    static var screenPermRequested = false
    static var axPermRequested = false
    @EnvironmentObject var model: AppModel
    @State private var page = 0
    private var needsRelaunch: Bool {
        model.permScreen && !model.permScreenAtLaunch
    }
    /// 隐私面板 URL（donePage 直达修复按钮与 PermStepBody 共用）
    static let screenCaptureURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
    static let accessibilityURL = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"

    var body: some View {
        VStack(spacing: 0) {
            // 头部
            HStack {
                Image(systemName: "display.and.arrow.down")
                    .font(.system(size: 28))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("OmniDisplay").font(.title2.bold())
                    Text("把你的 iPad 变成 Mac 的第二块屏幕")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(page+1) / 5").font(.caption2).foregroundStyle(.tertiary)
            }
            .padding(18)

            Divider()
            ProgressView(value: Double(page + 1), total: 5)
                .padding(.horizontal, 18)

            // 页面内容
            ZStack {
                switch page {
                case 0: welcomePage
                case 1: screenPermPage
                case 2: axPermPage
                case 3: autoStartPage
                default: donePage
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            // 底部导航
            HStack {
                if page > 0 && page < 4 {
                    Button("上一步") { withAnimation { page -= 1 } }
                }
                if page == 0 {
                    Button("稍后再说") { model.completeOnboarding() }
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if page < 4 {
                    Button("继续") { withAnimation { page += 1 } }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button(needsRelaunch ? "重启 OmniDisplay" : "开始使用") {
                        if needsRelaunch { model.requestRelaunch() } else { model.completeOnboarding() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(12)
        }
        .frame(width: 480, height: 540)
        .onAppear {
            model.startPermissionWatch()
            // 权限已全部就绪（如重启后）→ 直达完成页，避免停在中间页显示旧状态
            // （实测 2026-11-04：用户授权重启后向导仍停在第 2 页显示“未检测到”，
            // 实际权限已 OK——复用窗口的 page 不刷新 + 未等 5s 轮询）
            if model.permissionsReady {
                // 权限已 OK：全新安装仍需自启选择（page 3）；已选过才直达完成（page 4）
                page = model.launchChoiceMade ? 4 : 3
            }
            // 顺序请求（2026-11-04 修正：旧版一次性请求两项 → 两个系统弹窗同时弹
            // → 用户同时看到两个设置面板，乱。现在只请求第一项，翻到第 3 页再请求第二项）
            if !model.permScreen, !Self.screenPermRequested {
                Self.screenPermRequested = true
                let ok = CGRequestScreenCaptureAccess()
                AgentLog.shared.info("perm", "onboarding requested screen recording: \(ok ? "already granted" : "requested (awaiting system dialog)")")
            }
            // 「修复」入口直达：跳到第一个未授权的权限页
            if model.pendingPermJump {
                model.pendingPermJump = false
                if !model.permScreen { page = 1 }
                else if !model.permAX { page = 2 }
            }
        }
    }

    // MARK: 页面

    private var welcomePage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                OnboardingText("OmniDisplay 需要两项 macOS 权限。整个过程约 1 分钟，只需做一次。")
                    .padding(.bottom, 4)
                permIntro(icon: "camera.metering.matrix", title: "屏幕录制（必需）",
                          desc: "采集虚拟显示器画面发送给 iPad。画面只在你的局域网内传输，不会上传。")
                permIntro(icon: "hand.point.up.left", title: "辅助功能（必需）",
                          desc: "允许用触控或触控笔移动指针、点击、拖动、滚动和右键。远程键盘输入已禁用。")
                permIntro(icon: "lock.shield", title: "配对确认（内置安全机制）",
                          desc: "每台 iPad 首次连接都需要在这台 Mac 上手动允许，防止局域网内未授权设备控制你的电脑。")
                Label("提示：授权「屏幕录制」后 macOS 会要求重启 App 才生效，最后一步会自动引导。",
                      systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.top, 4)
            }.padding()
        }
    }

    private var screenPermPage: some View {
        ScrollView {
            PermStepBody(
                granted: model.permScreen,
                reason: "采集虚拟屏画面并传输到 iPad（仅局域网，不上传）",
                settingsURL: Self.screenCaptureURL,
                allowRelaunchHint: true,
                panelHint: "macOS 26 提示：此权限在「隐私与安全性 › 录屏与系统录音」；部分版本会合并进「设备控制和数据访问」聚合面板——任一面板中勾选 OmniDisplay 均可。",
                onOpenSettings: {
                    if !Self.screenPermRequested {
                        Self.screenPermRequested = true
                        _ = CGRequestScreenCaptureAccess()
                    }
                }
            )
            .padding()
        }
    }

    @MainActor
    private static func requestAccessibility() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    private var axPermPage: some View {
        ScrollView {
            PermStepBody(
                granted: model.permAX,
                reason: "允许用触控或触控笔移动指针、点击、拖动、滚动和右键。远程键盘输入已禁用",
                settingsURL: Self.accessibilityURL,
                panelHint: "macOS 26 提示：此权限已并入「隐私与安全性 › 设备控制和数据访问」聚合面板（旧版 macOS 叫「辅助功能」）——在列表中勾选 OmniDisplay。",
                autoRequestOnAppear: { _ in
                    // 第 3 页出现时才请求（顺序授权：避免两项的系统弹窗同时弹两个设置面板）
                    guard !Self.axPermRequested else { return }
                    Self.axPermRequested = true
                    let ok = Self.requestAccessibility()
                    AgentLog.shared.info("perm", "onboarding requested accessibility: \(ok ? "already granted" : "requested (awaiting system dialog)")")
                }
            )
            .padding()
        }
    }

    // MARK: 开机自启选择页（首启流程第 4 步：两张对比卡片，开启与跳过均为明确选项）
    private var autoStartPage: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 20)
            VStack(spacing: 0) {
                Image(systemName: "arrow.clockwise.circle.fill")
                    .font(.system(size: 44))
                    .foregroundStyle(.tint)
                    .padding(.bottom, 10)
                Text("开机自动启动")
                    .font(.system(size: 17, weight: .semibold))
                Text("选择一项继续——之后随时可在菜单栏面板更改")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 3)
                    .padding(.bottom, 22)
                autoStartOption(
                    selected: model.launchAtLogin,
                    icon: "bolt.badge.clock.fill",
                    title: "开启",
                    desc: "登录 Mac 后服务自动就绪，iPad 打开即连"
                ) { model.setLaunchAtLogin(true) }
                .padding(.bottom, 10)
                autoStartOption(
                    selected: !model.launchAtLogin,
                    icon: "hand.tap",
                    title: "暂不开启（跳过）",
                    desc: "需要时从启动台/Spotlight 手动打开，不影响其他功能"
                ) { model.setLaunchAtLogin(false) }
                if let message = model.loginMessage {
                    Text(message).font(.caption).foregroundStyle(.orange)
                }
            }
            .frame(maxWidth: 420)
            Spacer(minLength: 20)
        }
    }

    private func autoStartOption(selected: Bool, icon: String, title: String, desc: String,
                                  action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle.dashed")
                .font(.system(size: 20))
                .foregroundStyle(selected ? .green : .secondary)
                .frame(width: 24)
            Image(systemName: icon)
                .font(.system(size: 22))
                .foregroundStyle(selected ? Color.green : Color.secondary)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(desc).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(selected ? Color.green.opacity(0.1) : Color.secondary.opacity(0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(selected ? Color.green : Color.clear, lineWidth: 1.5)
        )
        .contentShape(Rectangle())
        .onTapGesture { action() }
    }

    private var donePage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if needsRelaunch {
                    Label("屏幕录制已授权 —— 点击下方「重启 OmniDisplay」完成最后一步",
                          systemImage: "arrow.clockwise.circle.fill")
                        .foregroundStyle(.orange)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.1)))
                } else if model.permissionsReady {
                    Label("全部权限就绪 ✓", systemImage: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                        .font(.title3)
                } else {
                    Label("部分权限未完成", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.title3)
                    Text("服务暂不自动启动。权限缺失时菜单栏面板顶部会出现警示条，点「修复」即可补授权。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    // 直达修复（旧版此页无任何权限入口——点面板「修复」弹出的正是这页，
                    // 形成死胡同 2026-11-04）：每个缺失项给一个直跳系统设置按钮
                    VStack(spacing: 8) {
                        if !model.permScreen {
                            Button {
                                // 先发起请求（把 App 注册进 TCC 列表，否则设置里根本
                                // 不会出现 OmniDisplay——实测 2026-11-04：只开 URL
                                // 不请求，列表为空，用户无从勾选）再跳设置
                                _ = CGRequestScreenCaptureAccess()
                                if let u = URL(string: Self.screenCaptureURL) { NSWorkspace.shared.open(u) }
                            } label: {
                                Label("去授权「屏幕录制」", systemImage: "camera.metering.matrix")
                                    .frame(maxWidth: .infinity)
                            }
                            .controlSize(.large)
                            .buttonStyle(.borderedProminent)
                        }
                        if !model.permAX {
                            Button {
                                // 同上：先 AX 提示（注册进 TCC）再跳设置
                                _ = Self.requestAccessibility()
                                if let u = URL(string: Self.accessibilityURL) { NSWorkspace.shared.open(u) }
                            } label: {
                                Label("去授权「控制」（辅助功能）", systemImage: "hand.point.up.left")
                                    .frame(maxWidth: .infinity)
                            }
                            .controlSize(.large)
                            .buttonStyle(.bordered)
                        }
                        Text("勾选后如果此页状态未更新，重启 OmniDisplay 即可（权限按进程缓存）")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 4)
                }
                VStack(alignment: .leading, spacing: 8) {
                    OnboardingText("接下来：")
                    OnboardingText("1. 菜单栏出现 🖥 图标，服务已自动启动\n2. 建议在菜单栏面板开启「开机自启动」\n3. iPad 打开 OmniDisplay → 首次连接时此处会弹配对确认 → 允许\n4. 完成！之后 iPad 会自动连接")
                    Label("点「开始使用」后，本窗口会缩到菜单栏——以后在那里找我们", systemImage: "arrow.up.right.circle")
                        .font(.caption)
                        .foregroundStyle(.tint)
                }
            }.padding()
        }
    }

    private func permIntro(icon: String, title: String, desc: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 20))
                .frame(width: 28)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(desc).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - 单权限步骤组件

struct PermStepBody: View {
    let granted: Bool
    let reason: String
    let settingsURL: String
    /// 屏幕录制专属：授权状态被 TCC 按进程缓存，需重启进程刷新（ZoomIt 模式）
    var allowRelaunchHint = false
    /// macOS 26 的设置面板名称提示（Tahoe 权限体系重组：旧「辅助功能」并入
    /// 「设备控制和数据访问」聚合面板，「录屏与系统录音」仍独立——实测 2026-11-04）
    var panelHint: String = ""
    /// 页面出现时自动发起本项权限请求（顺序授权：每页只弹自己那项的系统弹窗，
    /// 避免两项同时请求 → 两个设置面板同时弹，用户实测体验混乱）
    var autoRequestOnAppear: ((Bool) -> Void)? = nil
    /// 点「打开系统设置」前的回调（先把 App 注册进 TCC 列表，否则列表里没有条目）
    var onOpenSettings: (() -> Void)? = nil
    @State private var appeared = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Image(systemName: granted ? "checkmark.circle.fill" : "circle.dashed")
                    .font(.system(size: 18))
                    .foregroundStyle(granted ? .green : .secondary)
                Text(granted ? "已授权" : "未检测到（授权后 5 秒内自动刷新）")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(granted ? .green : .primary)
                Spacer()
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8)
                .fill(granted ? Color.green.opacity(0.15) : Color.secondary.opacity(0.22)))

            OnboardingText("用途：\(reason)")

            if granted {
                Label("已检测到授权，请点击「继续」", systemImage: "checkmark")
                    .font(.caption)
                    .foregroundStyle(.green)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    if !panelHint.isEmpty {
                        Label(panelHint, systemImage: "macwindow.on.rectangle")
                            .font(.caption)
                            .foregroundStyle(.blue)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.blue.opacity(0.08)))
                    }
                    OnboardingText("操作步骤：")
                    OnboardingText("1. 点击下方按钮（会先弹系统授权框，点「打开系统设置」）\n2. 在列表中找到 OmniDisplay，打开开关（可能需要输入密码）\n3. 完成后点「继续」——授权状态 5 秒内自动刷新\n\n⚠️ 若系统弹窗未自动关闭，不用理会它，切勿点「拒绝」")
                        .padding(.bottom, 4)
                    Button {
                        onOpenSettings?()
                        if let u = URL(string: settingsURL) { NSWorkspace.shared.open(u) }
                        // 注意：不在此处做任何主动查询（死循环教训）
                    } label: {
                        Label("打开系统设置", systemImage: "gearshape.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)

                    // TCC 缓存坑：已在系统设置打开但本进程仍显示未授权 → 重启刷新
                    VStack(spacing: 6) {
                        Text("已在系统设置打开开关，但这里仍显示未授权？")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Text("屏幕录制权限按进程缓存，重启 OmniDisplay 后即完全生效")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Button {
                            AppModel.shared.requestRelaunch()
                        } label: {
                            Label("我已授权，重启 OmniDisplay", systemImage: "arrow.clockwise")
                                .frame(maxWidth: .infinity)
                        }
                        .controlSize(.regular)
                        .buttonStyle(.bordered)
                        .tint(.orange)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.22)))
                }
            }
        }
        .onAppear {
            // 顺序授权：本页出现时才发起本项请求（首次），带回调记录日志
            guard !appeared else { return }
            appeared = true
            autoRequestOnAppear?(true)
        }
    }
}

struct OnboardingText: View {
    let text: String
    init(_ t: String) { text = t }
    var body: some View {
        Text(text).font(.system(size: 12)).lineSpacing(3)
    }
}
