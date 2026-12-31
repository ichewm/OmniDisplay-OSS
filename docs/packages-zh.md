# 从发布附件安装

[English](packages.md) · [源码安装](quickstart-zh.md) · [查看 Releases](https://github.com/ichewm/OmniDisplay-OSS/releases)

两端选**同一版本**。如果该版本只有源码包（如 v0.10.0），请走源码安装流程。预编译附件省去编译步骤，两端仍需你自己签名。

## 先校验文件

从原项目同一次发布下载 Mac ZIP、iPad IPA 和 `SHA256SUMS.txt`。保留原始 ZIP，避免浏览器自动解压。在下载目录运行下面两行，逐个比对校验清单中的文件名和完整哈希值。任何一项不一致都请停止。若同时下载了项目提供的 `-source.zip`，也可以直接运行 `shasum -a 256 -c SHA256SUMS.txt`。

```bash
shasum -a 256 OmniDisplay-*-macOS-universal-unsigned.zip
shasum -a 256 OmniDisplayReceiver-*-unsigned.ipa
```

只有来自可信渠道的校验值才有参考意义。本机签名无法证明原作者身份，运行前请先阅读[签名脚本](../tools/sign-mac.sh)。

## Mac 端

1. 在「钥匙串访问」的登录钥匙串里准备一个专用的代码签名身份。首次设置可参照 [Apple 的证书说明](https://support.apple.com/guide/keychain-access/create-self-signed-certificates-kyca8916/mac)，选「证书助理 → 创建证书」，名称填 `OmniDisplay Local Signer`，身份类型选「自签名根证书」，证书类型选「代码签名」。保管好私钥。若需设置证书信任，仅对自己刚创建的证书开启「代码签名」用途的信任。执行 `security find-identity -v -p codesigning`，确认同名有效证书只有一个。
2. 将 Mac ZIP 解压到新目录。终端进入包含 `sign-mac.sh` 的目录，执行下方命令。如果已有专用身份，改用它的完整名称。后续更新请沿用同一张证书。

```bash
bash sign-mac.sh "OmniDisplay Local Signer"
```

3. 从菜单栏退出旧版，把 **Signed/OmniDisplay.app** 复制到「应用程序」后打开。脚本保留原始副本。应用未经 Apple 公证。如果 macOS 阻止打开，请先读 [Apple 的安全说明](https://support.apple.com/en-us/102445)。只有独立确认文件可信时，才考虑使用「仍要打开」。保留系统安全检查，有疑虑可按源码指南自行构建。
4. 在「系统设置 → 隐私与安全性」授予屏幕录制和辅助功能权限。按提示重新打开应用，在菜单栏选「启动服务」。

## iPad 端

1. 将原始 `-unsigned.ipa` 导入支持未签名 IPA 的可信签名工具。用自己的开发签名、包含这台设备的描述文件和唯一 Bundle ID 完成签名。续签沿用原账号和标识。请勿向他人发送密码、私钥或描述文件。
2. 按工具指引安装。设备如有提示，开启开发者模式或信任自己的开发者身份。首次启动允许访问本地网络。[免费个人团队的描述文件](https://developer.apple.com/help/account/basics/about-your-developer-account/)有效期为七天，到期前刷新，或重新签名安装。
3. 在可信局域网里选择 Mac，只批准自己刚发起的配对。想自动重连时选「允许并记住」。接上受信任的 USB 数据线，按[首次连接指南](quickstart-zh.md#3-首次连接)排列显示器。测试时请关闭其他接收端副本。

已在 Mac 上用 Xcode 生成的开发描述文件和 Fastlane 对 IPA 重签，并在 iPad 9 实机安装。SideStore、SideKite、LiveContainer 兼容性尚未验证。手边没有签名工具时，可以按 [Xcode 安装指南](quickstart-zh.md#2-在自己的设备上运行)操作。
