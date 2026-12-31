# OmniDisplay 中文安装与排障

[在线拖动窗口体验](https://ichewm.github.io/OmniDisplay-OSS/?lang=zh#demo) · [English setup](06-quickstart.md) · [项目首页](../README.md)

用 iPad 作为 Mac 扩展屏。两端使用同一版本，先在可信局域网配对，再接 USB 数据线。此版本不提供预签名安装包。项目采用 [MIT 许可证](../LICENSE)。

[![Mac 与 iPad 并排显示山景，点击体验拖动窗口](site/display.svg)](https://ichewm.github.io/OmniDisplay-OSS/?lang=zh#demo)

**已经下载 Mac ZIP 和 iPad IPA？** 先按[免编译安装指南](packages-zh.md)校验并签名，随后跳到[首次连接](#3-首次连接)。只有源码包时，从下面第一步开始。

## 1. 准备工具

准备 Xcode 和命令行工具、macOS 与 iOS SDK、XcodeGen 及 Python 3。Python 用于测试脚本。本次构建使用 Xcode 27.2 和 XcodeGen 2.46.0。项目部署目标是 macOS 13 与 iPadOS 17，最低版本仍需真机验证。虚拟屏依赖私有 API，升级系统后可能需要适配。

先打开一次 Xcode 完成组件安装。使用 Homebrew 时可以执行 `brew install xcodegen`。可以用下面的命令获取源码并生成两个工程。如果已经[下载源码压缩包](https://github.com/ichewm/OmniDisplay-OSS/archive/refs/heads/main.zip)，解压后在项目根目录只执行最后一行。

```bash
git clone https://github.com/ichewm/OmniDisplay-OSS.git
cd OmniDisplay-OSS
bash tools/setup.sh
```

脚本会检查两个 SDK 并生成工程，不会安装应用、登录账户或修改本地签名配置。如果 Xcode 安装在其他位置，可在当前终端将 `DEVELOPER_DIR` 指向对应的 `Contents/Developer` 目录。

如只想验证编译，参见[无签名构建命令](06-quickstart.md#compile-without-installing)。可先运行 `bash tests/run-tests.sh`。硬件集成测试会临时创建显示器，日常使用时无需运行。

## 2. 在自己的设备上运行

1. 在 Xcode 打开 `mac/OmniDisplayApp/OmniDisplayApp.xcodeproj`。选择 My Mac，配置可用于本机调试的签名身份，运行应用。以后尽量使用同一签名身份。
2. 点击菜单栏的显示器图标。按向导在系统设置中允许屏幕录制和辅助功能。若提示需要重启应用，请退出后重开。登录时自动启动可以跳过，系统要求批准时，在系统设置的登录项页面确认。
3. 连接并解锁 iPad，按设备提示信任 Mac、启用开发者模式。在 Xcode 账户设置中登录你自己的 Apple 账户，打开 `ios/OmniDisplayReceiver/OmniDisplayReceiver.xcodeproj`。
4. 在接收端目标的 Signing & Capabilities 中选择自己的 Personal Team 和唯一 Bundle Identifier。选择实体 iPad 作为运行目标，点击 Run。个人签名到期后用相同账户、标识和设备重新运行。无需向别人提供账户或密码。
5. 新增源文件或更改项目配置后重新生成工程。XcodeGen 会覆盖工程中的手动设置，要保留签名选择，请把[接收端示例](../Config/Receiver.local.xcconfig.example)复制到 `Config/Receiver.local.xcconfig`，把两处占位符换成自己的 Team ID 和唯一的 Bundle ID。Mac 端可以在 `Config/Mac.local.xcconfig` 保存本地团队或签名身份。这两份本地文件已被 Git 忽略。不要把个人配置写进 project.yml。

## 3. 首次连接

- Mac 菜单栏点击「启动服务」，两台设备接入同一个可信局域网。在 iPad 允许本地网络访问，打开「附近的 Mac」并点选自己的电脑。
- 只有刚在自己设备上发起连接时才允许。回车、Esc 和超时均拒绝本次。「仅本次允许」只批准当前连接。「允许并记住」会保存凭据，可自动切换到 USB。初次配对需要网络，即使已接线也一样。
- 配对弹窗决定哪台设备能查看虚拟屏并用触控或触控笔操作 Mac。如果无法静默验证已保存的凭据，Mac 会在本地屏幕上再次请求配对。仅确认你刚发起的连接。选择「允许并记住」并成功保存后，旧凭据会被替换。
- 在 Mac 系统设置的「显示器」中排列扩展屏，再将窗口拖过去。支持单指点击和拖动、双指滚动和双指轻点右键。Mac 拒绝远程键盘事件。Pencil 压感未完成真机验收。
- 「停止服务」移除虚拟屏并保留菜单。「退出」会先停止服务并确认虚拟屏注销。锁定 Mac 也会移除虚拟屏，解锁后自动恢复此前运行的服务。

[查看菜单面板](media/menu.png) · [查看连接切换动图](media/handoff.gif)

静止桌面上的帧率可能很低。检查画面是否在更新时可以移动一个窗口，观察菜单内的帧率和接收端画面。

## 4. 排障

附近设备搜索失败后会清除旧列表，最多自动重试三次。检查本地网络权限和 Wi-Fi 后可以点击「重新搜索」。

| 提示或现象 | 建议操作 |
| --- | --- |
| 服务启动失败 | 按菜单提示排查。证书或密钥缺失时，从可信备份成对恢复。监听失败时，检查本地网络权限、Bonjour 和 UDP 限制后重试。 |
| 等待 Mac 确认超时 | 返回列表，重新点选 Mac，在 30 秒内确认 Mac 本地屏幕上的 OmniDisplay 配对请求。 |
| 找不到 Mac | 检查服务、本地网络权限、防火墙和无线网络的设备隔离设置。 |
| Mac 正在服务另一台设备 | 先在已连接设备上退出显示页面，再重新连接。 |
| 无法读取或保存配对 | 请解锁 Mac 的钥匙串后重试。配对对话框出现时也可选择「仅本次允许」。 |
| 正在恢复画面 | 显示恢复前触控会暂停。接收端会请求关键帧，仍未恢复时自动重连。画面出现后重新开始拖动。 |
| 永久拒绝 | 在 Mac 菜单的设备管理中移出永久拒绝名单。 |
| 证书改变 | 停止尝试连接。在自己 Mac 的 OmniDisplay 设置中对照完整 SHA-256 指纹。只有确认更换原因且两边完全一致时，才在 iPad 返回列表，长按 Mac 选择「忘记这台 Mac」，重新配对。无法确认时保留原配对。 |
| 屏幕采集失败 | 核对正在运行的 Mac 应用是否获得屏幕录制权限。必要时重开应用，再从 iPad 重连。 |
| 视频编码失败 | 降低画质或帧率，点击「重启服务（应用设置）」后重试。 |
| 接线后仍走网络 | 确认使用支持数据的线缆、iPad 已信任 Mac 且配对时选择过「允许并记住」。 |

在 Xcode 的方案设置中打开 Run → Arguments。Mac 端添加环境变量 `OMNIDISPLAY_LOG_LEVEL`，值为 `info`。接收端添加两个启动参数 `-omnidisplay.logLevel` 和 `info`。重新运行并复现一次，再取消勾选并重开应用。文件日志默认等级为 Debug 构建的 debug 和 Release 构建的 error。

安全问题请按[私密报告说明](../SECURITY.md#reporting)处理。普通问题反馈请附上系统版本、构建版本、连接方式、操作步骤和实际结果。日志可能带有姓名、设备名称、地址和证书标识。请先阅读[隐私与日志说明](../SECURITY.md)，不要上传原始日志、证书、配对数据或屏幕内容。
