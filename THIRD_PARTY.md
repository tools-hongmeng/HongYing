# 第三方组件

源码不含第三方二进制。请在项目根目录创建本地 `deps/`，将下表中的 4 个文件直接放入该目录。也可用 `make build DEPS_DIR="/path/to/deps"` 或 `./build.sh /path/to/deps` 指定其他目录。构建前请核对下载来源和上游许可。

| 文件 | 用途 | 来源 |
|---|---|---|
| `hdc` | 无线调试 | OpenHarmony 7.0 的 macOS arm64 工具链 |
| `libusb_shared.dylib` | HDC 配套动态库 | 同一工具链，和 HDC 同目录 |
| `NOTICE.txt` | 工具链第三方声明 | 同一工具链，保留原文件 |
| `hosScrcpy-1.0.18-beta.jar` | 视频采集和输入 | HOScrcpy 1.0.18-beta |

## 获取与核验

在 [OpenHarmony 7.0 发行目录](https://repo.huaweicloud.com/openharmony/os/7.0-Release/) 查找 `L2-SDK-MAC-M1-PUBLIC_20260829.tar.gz`。打开归档中的 `sdk/packages/ohos-sdk/darwin/toolchains-darwin-arm64-26.0.0.38-Release.zip`，从其 `toolchains/` 子目录提取上表前三个文件。

HOScrcpy 的[上游项目](https://gitcode.com/OpenHarmonyToolkitsPlaza/HOScrcpy)提供项目说明。本机构建使用过[社区镜像的固定提交](https://github.com/ns-zzj/dsh-hos-scrcpy/tree/c2f94df15542d471f8c5d9908a78e335041caa4f/resources)中的同名 JAR。该 JAR 未签名。四个输入文件的预期 SHA-256 列在 [config/deps.sha256](config/deps.sha256) 中。构建、应用检查和解压复查使用同一份清单。摘要只能确认与已测试文件一致，不能代替来源和授权核实。

## 构建产物

构建脚本将上述 4 个文件和本机 JDK 17 通过 jlink 生成的精简运行环境放入应用，保留工具链声明和运行环境的 legal 目录。离线回归使用项目自有的模拟类。若准备公开分发安装包，请先核实所用 JDK、工具链和 SDK 的许可与声明要求。当前尚未确认 HOScrcpy JAR 的二进制再分发授权。
