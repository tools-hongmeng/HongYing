# 从源码到本地应用

构建机使用 Apple 芯片的 Mac、macOS 14.4 或更高版本、Xcode 命令行工具、支持 2024 edition 的 Rust 和 Cargo、arm64 JDK 17（含 jlink、jmods）以及 Python 3.9 或更高版本。所有命令从项目根目录执行。首次使用可运行 `make help` 查看入口。

## 在干净的检出目录做回归

使用独立克隆的仓库或解压后的源码目录。源码审计会跳过根目录的 Git 元数据目录，采用普通文件作为 `.git` 的附加工作树会被拒绝。

```sh
make ci
```

`ci` 顺序执行 `doctor`、`audit`、`test`、`source`。任何一步失败都会返回非零退出码。这里使用模拟 HDC 和模拟 SDK，测试不读取手机、已有授权或本机的运行数据。无需准备 `deps/`。Rust 使用提交的 Cargo.lock 和 `--frozen`。

| 命令 | 检查范围 |
| --- | --- |
| `make doctor` | 检查系统版本、架构、工具、JDK 和 Cargo 项目配置 |
| `make audit` | 审计当前源码目录的文件清单、文本内容和敏感信息特征 |
| `make test-tools` | 验证源码清单、归档字节与权限、符号链接处理、摘要和异常路径 |
| `make test-core` | Rust 协议、输入合并与控制消息顺序 |
| `make test-macos` | Swift 正式入口类型检查，窗口布局、触控、画面暂停与视频编解码测试 |
| `make test-bridge` | Java 屏幕状态检测与模拟采集、控制回归 |
| `make test-pipeline` | 用生产 Rust 程序启动 Java 进程，通过模拟设备验证导航、拖动、退出与清理 |
| `make test` 或 `./tests/run.sh` | 顺序运行以上五组测试 |
| `make source` | 重新审计源码，把同一份已检查内容写入 ZIP 并生成摘要 |

新增文件时，在根目录的 `.gitignore` 逐级列出目录与文件，使用以 `!/` 开头的精确路径。Git、源码审计和源码 ZIP 共用这份清单。审计会拒绝缺失或清单外的源码，忽略 `.git/`、`.build/`、`deps/` 与 Finder 的常规 `.DS_Store` 文件。发布前还需核对 Git 暂存文件，防止误提交已跟踪或强制添加的本地数据。

## 构建与打包

先按[第三方组件说明](../THIRD_PARTY.md)准备四个输入文件。默认目录为仓库根目录下的 `deps/`。构建时会将输入复制到独立的暂存目录，按 [config/deps.sha256](../config/deps.sha256) 核对副本，再编译程序并生成 JRE。

```sh
make package
open .build/鸿映.app
```

也可用 `make package DEPS_DIR="/path/to/deps"` 指定外部目录。只需生成 App 时运行 `make build` 或 `./build.sh`。单独使用脚本时，可将外部目录作为唯一参数传给 `./build.sh`。

| 产物 | 用途 |
| --- | --- |
| `.build/鸿映.app` | 通过检查的临时签名应用，`make smoke` 可单独复查 |
| `.build/packages/HongYing-<版本>-<构建号>-source.zip` | 源码包，解压后进入 HongYing 目录可重新执行 `make ci` |
| `.build/packages/HongYing-<版本>-<构建号>-macos-arm64.zip` | 本地应用包，打包后自动解压并复查 |
| 同名 `.zip.sha256` | 最终 ZIP 的 SHA-256 校验文件 |

版本、构建号与最低系统版本来自 [config/Info.plist](../config/Info.plist)。打包前后均检查 App 签名、架构、依赖摘要、敏感信息特征和内置 Java 运行时，不启动投屏。源码归档固定文件顺序、时间戳和权限，同一环境中相同内容和执行标志可生成相同的源码 ZIP。应用包包含本机编译器和 JDK 的产物，不保证重复构建字节一致。

```sh
(cd .build/packages && shasum -a 256 -c *.zip.sha256)
```

应用 ZIP 请用 macOS 访达或 `ditto -x -k <应用包路径> <空目录>` 解压，保留中文包名、权限和 JRE 符号链接。流水线间传递原始 ZIP 和校验文件，避免其他解压工具改变路径编码或丢失链接。

`make clean` 删除整个 `.build/`，包括本地 App、归档和编译缓存。请先退出从该目录启动的应用，另存需要保留的产物。

## 接入持续集成

- 在无设备授权和签名凭据的 Apple 芯片 macOS 执行机上，检出一个提交，运行 `make ci`。保留退出码和测试结果。Swift 的图形及编解码测试需要可用的 macOS 图形环境。
- 在受信任的独立构建目录检出同一提交，准备固定依赖目录，运行 `make package DEPS_DIR="$DEPS_DIR"`。不要向外部贡献的代码开放含凭据或调试授权的执行环境。
- 当前仓库只提供命令入口。应用使用本地临时签名，尚未进行 Developer ID 签名、公证或第三方组件再分发许可确认。应用包仅供本机验证，不自动上传或发布。
