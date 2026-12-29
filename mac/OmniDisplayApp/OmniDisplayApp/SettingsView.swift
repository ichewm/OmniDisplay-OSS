// SettingsView.swift — Settings window (v0.6: display / connection / effective-config control)
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Form {
            Section("显示（虚拟屏）") {
                Picker("帧率", selection: $model.fps) {
                    Text("60 fps").tag(60)
                    Text("30 fps（省电）").tag(30)
                }
                Picker("画质", selection: $model.quality) {
                    Text("性能 · 8 Mbps").tag("performance")
                    Text("均衡 · 12 Mbps").tag("balanced")
                    Text("高清 · 25 Mbps").tag("retina")
                }
            }
            Section("安全") {
                if let fingerprint = AgentIdentity.persistedFingerprintHex() {
                    Text("本机证书 SHA-256").font(.caption)
                    Text(fingerprint).font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                Text("新设备首次连接需要在此 Mac 上确认配对；已配对设备自动放行。管理见菜单栏 → 已配对设备。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section {
                if let eff = model.effectiveConfig,
                   eff.fps != model.fps || eff.quality != model.quality {
                    HStack {
                        Label("设置已更改，尚未生效", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Spacer()
                    }
                }
                HStack {
                    if model.agentRunning {
                        Button("重启服务（应用设置）") { model.restartAgent() }
                    } else {
                        Button("启动服务") { model.startAgent() }
                    }
                    Spacer()
                    Text(model.agentRunning ? "服务运行中" : "服务已停止")
                        .font(.caption)
                        .foregroundStyle(model.agentRunning ? .green : .secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 440, height: 510)
    }
}
