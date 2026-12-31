## OmniDisplay v0.10.1 · Build 24

You can now skip compilation on both devices. Download the **Mac universal ZIP** and **receiver IPA** below, verify both against `SHA256SUMS.txt` and sign them locally. The Mac app is unnotarized and the iPad needs a valid development profile. See the [installation guide](https://github.com/ichewm/OmniDisplay-OSS/blob/v0.10.1/docs/packages.md) before running a script.

- Both apps now use the same icon as the project site.
- The Mac build contains Apple silicon and Intel slices. Device testing covered Apple silicon and iPad 9. Fastlane re-signing used an Xcode-generated profile.
- Prefer Xcode? Use the matching `-source.zip` and follow [the source guide](https://github.com/ichewm/OmniDisplay-OSS/blob/v0.10.1/docs/06-quickstart.md). GitHub’s automatic archives have separate checksums.
- Pair on a trusted network. An approved receiver can see your virtual screen and control your pointer. macOS updates can affect the private display API.

## 中文说明

这个版本增加两端的预编译附件和统一图标。下载下方 **Mac 通用 ZIP** 与 **iPad IPA**，用 `SHA256SUMS.txt` 校验，再按[安装指南](https://github.com/ichewm/OmniDisplay-OSS/blob/v0.10.1/docs/packages-zh.md)自行签名。Mac 应用未经 Apple 公证，iPad 需要有效的开发描述文件。

Mac 包含 Apple 芯片和 Intel 两种架构，真机覆盖 Apple 芯片 Mac 与 iPad 9。已用 Xcode 生成的描述文件配合 Fastlane 重签。也可以下载 `-source.zip` 按[源码指南](https://github.com/ichewm/OmniDisplay-OSS/blob/v0.10.1/docs/quickstart-zh.md)自行构建。清单只校验项目上传的三个附件。

请仅在可信网络配对。授权设备可以查看扩展屏并控制指针。虚拟显示依赖私有 API，系统升级可能影响兼容性。
