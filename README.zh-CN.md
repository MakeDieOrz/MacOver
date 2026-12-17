<div align="center">
  <a href="https://github.com/MakeDieOrz/MacOver">
    <img src="images/logo.png" alt="MacOver Logo" width="96" height="96">
  </a>

  <h1>MacOver</h1>

  <p>
    <em>Fake it till you Mac it.</em><br />
    在 Apple Silicon Mac（macOS 26+）上原生运行解密后的 ARM64 iOS 应用与游戏。
  </p>

  <p>
    <a href="https://github.com/MakeDieOrz/MacOver/actions/workflows/ci.yml">
      <img src="https://github.com/MakeDieOrz/MacOver/actions/workflows/ci.yml/badge.svg" alt="CI">
    </a>
    <a href="https://github.com/MakeDieOrz/MacOver/releases">
      <img src="https://img.shields.io/github/v/release/MakeDieOrz/MacOver?include_prereleases&label=Release" alt="Release">
    </a>
    <a href="./LICENSE">
      <img src="https://img.shields.io/badge/License-GPLv3%20%2B%20AGPLv3-blue.svg" alt="License">
    </a>
    <img src="https://img.shields.io/badge/macOS-26%2B%20Apple%20Silicon-black.svg" alt="macOS 26+ Apple Silicon">
  </p>

  <p>
    <a href="https://github.com/MakeDieOrz/MacOver/releases">下载发布版</a>
    ·
    <a href="https://github.com/MakeDieOrz/MacOver/issues">提交问题</a>
    ·
    <a href="./docs/VPHONE_CONTAINERS.md">vphone 容器指南</a>
    ·
    <a href="./PlayTools/README.zh-CN.md">PlayTools 运行时文档</a>
    <br />
    <a href="./README.md">English</a>
    ·
    <strong>简体中文</strong>
    ·
    <a href="./README.ja.md">日本語</a>
  </p>
</div>

MacOver 是基于 [PlayCover](https://github.com/PlayCover/PlayCover) 和 [PlayTools](https://github.com/PlayCover/PlayTools) 深度重构的衍生分支，专门面向 **Apple Silicon + macOS 26 Tahoe 及更新系统**。

原理上依旧走 Mac Catalyst + 注入 `PlayTools` 原生执行 ARM64 代码，同时在 **1.3 版本**中将硬件虚拟化 iOS 容器引擎（`MacOverVPhone` + 外部 `VPhone.bundle`）、内置自主游戏智能体（`Lumine 2`）与外置 MCP 自动化统一收进单壳层 **Studio 工作区**，配合内置 MITM 网络工作台、Sparkle 多通道自动更新 + 本地签名保留权、`KeyCover` 加密钥匙串存储与精细化沙盒权限控制。

![MacOver 浅色界面](./images/light.png#gh-light-mode-only)
![MacOver 深色界面](./images/dark.png#gh-dark-mode-only)

## Studio 界面预览

![MacOver Studio 主工作区（浅色）](./images/studio-workspace-light.png#gh-light-mode-only)
![MacOver Studio 主工作区（深色）](./images/studio-workspace-dark.png#gh-dark-mode-only)

| 应用工作台（App Stage） | 网络与 MITM 工作台 |
| --- | --- |
| ![MacOver 应用工作台（浅色）](./images/studio-stage-light.png#gh-light-mode-only)![MacOver 应用工作台（深色）](./images/studio-stage-dark.png#gh-dark-mode-only) | ![MacOver 网络工作台（浅色）](./images/studio-network-light.png#gh-light-mode-only)![MacOver 网络工作台（深色）](./images/studio-network-dark.png#gh-dark-mode-only) |

## 1.3 版本亮点与原版 PlayCover 对比

| 对比维度 | 原版 PlayCover | MacOver 1.3 |
| --- | --- | --- |
| **双引擎与 vphone 容器** | 仅支持 Mac Catalyst 原生运行，需手动修改 `nvram` | 原生 Mac Catalyst 与可选 iOS 虚拟机容器双引擎并存（`MacOverVPhone` + 外部 `VPhone.bundle`、`MCIPASliceNormalizer` 宿主侧 64 位瘦身、`Coverfile` 分层构建、内置 `macover-cli` CLI、统一应用库同屏展示原生与容器实例、GUI 自动解锁直达应用以及退出时优雅停止容器），并以只读 `MCHostPreflightView` 取代旧版 PlaySign / `nvram` 修改逻辑 |
| **统一 Studio 界面与设置** | 旧版 SwiftUI 分栏布局，弹窗容易阻塞主线程 | 收敛为 macOS 26+ 原生 Liquid Glass 单壳层 **Studio**（`StudioRootView`、`StudioRail`、`StudioLiveDockHost`、`StudioCommandBar`、`StudioAppStageView`、`StudioCommandCenterView`、`StudioFleetMonitorView`、`NetworkStudioView`、`StudioStoreView`、`StudioDiagnosticsConsoleView`），将设置集成收编至左侧边栏并彻底移除 1.0 旧版分栏 UI |
| **内置 Lumine 2 与 MCP 智能体** | 无 AI / Agent 集成能力 | 内置自主游戏智能体（`PlayCoverLumine` + `StudioLumineAgentView`）：无锁共享内存后台输入、`ScreenCaptureKit` 抓帧、自适应思考与安全预算/支付护栏；同时提供 `127.0.0.1` + `0600` 令牌保护的本地 MCP 服务器（`PlayCoverMCP`、`macover-mcp`）、辅助功能 + 60Hz `CoverUseBridge` 与低 Token 自定义应用扩展（`agent-plugin/macover-cover-use`） |
| **手柄映射、按键与显示增强** | 仅支持基础固定步长触控模拟 | 新增手柄摇杆-触控响应曲线与 `CADisplayLink` 帧对齐输入同步（`PTCoordinateMath`）、合成输入 HID→Carbon 转换与鼠标指针分派，支持每应用帧率上限、Metal HUD 与像素预算调节 |
| **网络与 MITM 工作台** | 仅支持基础主机列表屏蔽 | 内置按应用生效的 HTTP/HTTPS/WebSocket MITM 抓包与代理（`PlayCoverNetwork` + `CPlayCoverNetRules`），单应用隔离自定义 Root CA、重写/Mock/重定向/Map Remote/故障注入规则、请求重放（Replay）、Dry-Run 测试器与 cURL / HAR 1.2 导出 |
| **多版本共存与安全隔离** | 固定占用 `io.playcover.PlayCover` 和全局 `~/Library/Frameworks/PlayTools.framework` | 整套独立在 `app.makedie.MacOver` 容器内，内置本地 `PlayTools.framework`、AES-GCM 加密 `KeyCover` + `PlayChain` SQLite WAL、`SecureContainerFS`、细粒度沙盒权限开关与独立 `app.makedie.MacOver.Helper` |
| **反检测与现代 iOS 兼容垫片** | 基础版 `PlayTools` Hook | 模块化 C/ObjC 子系统（`PTFSVirtualizer`、`PTDyldVirtualizer`、`PTSystemSpoofer`、可选 ARM64 `svc #0x80` `PTSvcInterceptor`）、补齐 `DeviceCheck`/`AppAttest`、`StoreKit 2`、`ActivityKit` 等现代系统框架垫片、严格仿真模式、虚拟相机、虚拟定位与无后台线程共享内存遥测（`PTTelemetryShm` / `PlayCoverTelemetry`） |
| **更新、稳定性、国际化与 CI** | 启动闪退手动排查；多语言翻译残缺 | Sparkle 双通道（Stable / Pre-release）在线更新 + Plan C 本地证书自动重签（`macover local-sign`）+ Homebrew Tap 联动；`PTSafeMode` 3 秒内闪退自动恢复；完整 **21 种语言**本地化；`./ci/fast_check.sh --full` + Clang 静态分析 + 20 项无头实测套件 |

## 安装与使用

### 环境要求

- **Apple Silicon Mac**（M1 及以上），不支持 Intel Mac。
- **macOS 26.0 Tahoe 及以上**。

### 下载安装

前往 [GitHub Releases](https://github.com/MakeDieOrz/MacOver/releases) 下载最新 `.dmg`，打开后把 `MacOver.app` 拖进 `/Applications`。

#### 通过 Homebrew 安装与更新

```sh
brew tap MakeDieOrz/tap
brew trust --cask MakeDieOrz/tap/macover   # Homebrew 7+ 需要先信任 Cask
brew install --cask MakeDieOrz/tap/macover

# 后续命令行升级
brew upgrade --cask MakeDieOrz/tap/macover
```

若本机已安装 Homebrew，当有新版本弹出时，MacOver 也支持直接在应用内完成 Homebrew 下载校验与自动重启更新（旧版 DMG 安装亦可一键切换为 Homebrew 管理）。

#### MCP 与 Agent Skill（`cover-use`）配置

`MacOver.app` 内置了 MCP 服务端（`/Applications/MacOver.app/Contents/MacOS/macover-mcp`）、`macover` CLI（`macover-cli`）以及位于 `/Applications/MacOver.app/Contents/Resources/Skills/` 的 `cover-use` Skill。

可在 **设置 -> MCP** 或 **Studio -> MCP** 中点击 **复制 Skill 安装指令** 或 **软链接安装 Skill…**，或直接向 AI Agent 发送以下指令，使 Skill 随 `MacOver.app` 升级自动更新：

```text
Install the skill from the /Applications/MacOver.app/Contents/Resources/Skills/ directory using a symbolic link to ensure the skill can be updated along with the application bundle.
```

手动软链接命令示例：

```sh
ln -s /Applications/MacOver.app/Contents/Resources/Skills/cover-use ~/.agents/skills/cover-use
```

> **Ad-hoc 签名提示**：当前 Release 包使用本地 Ad-hoc 签名，未经过苹果公证。首次打开若提示“已损坏”或“无法验证开发者”，可双击 DMG 内附带的 `Fix-MacOver.command`，或在终端清掉隔离属性后重新打开：
> ```sh
> xattr -cr /Applications/MacOver.app
> ```

### 与原版 PlayCover 共存说明

MacOver 把已安装应用、配置、键位、`PlayChain` 和 `PlayTools.framework` 全部收在 `~/Library/Containers/app.makedie.MacOver/` 内，启动 MacOver 不会碰原版 PlayCover 的 `~/Library/Frameworks/PlayTools.framework` 或旧容器数据。

唯一受限于 macOS 自身机制的是：**同一个 iOS Bundle ID** 在系统里只对应一份沙盒数据目录（`~/Library/Containers/<BundleID>`）和 LaunchServices 注册项，所以不要把同一个应用同时在 PlayCover 和 MacOver 里混着开。

## 从源码构建与测试

需要 Xcode（macOS 26 SDK 或更新版本），运行无头运行时测试还需 Python 3。

可以直接用 Xcode 打开 `PlayCover.xcworkspace`，也可以在仓库根目录用命令行跑（如果本机 `xcode-select` 指向 CommandLineTools，请保留 `DEVELOPER_DIR`）：

```sh
# 0. 一键运行完整 CI 校验（SwiftLint、纯 C 单测、SwiftPM 单测、Clang 静态分析、Xcode 单测、RuntimeHarness）
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./ci/fast_check.sh --full

# 1. 运行离线 SwiftPM 模块单测（Packages/PlayCoverModules）
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --package-path Packages/PlayCoverModules

# 2. 运行完整 Xcode 单元测试（PlayCoverMachOTests / PlayCoverCoreTests / PlayToolsTests）
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -workspace PlayCover.xcworkspace \
  -scheme PlayCoverTests \
  -configuration Debug \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO \
  test

# 3. 编译 Release 版 MacOver.app（自动打包 PlayCoverHelper、macover-mcp、macover-cli 与 PlayTools.framework）
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -workspace PlayCover.xcworkspace \
  -scheme PlayCover \
  -configuration Release \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGN_STYLE=Manual \
  build

# 4. 对 PlayTools 运行代码格式检查与 Clang 静态分析
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./ci/run_static_analysis.sh --check-format

# 5. 对编好的 PlayTools.framework 跑真实 Mac Catalyst 注入与安全模式测试
python3 Tests/RuntimeHarness/run_runtime_harness.py \
  --playtools-framework <path/to/MacOver.app/Contents/Frameworks/PlayTools.framework> \
  --verbose
```

### 更多文档

- 双引擎架构、`vphone` iOS 容器管理、`Coverfile` 语法与 `macover` CLI 使用指南：[docs/VPHONE_CONTAINERS.md](./docs/VPHONE_CONTAINERS.md)
- `PlayTools` 运行时子系统、安全模式、`CoverUseBridge`、`PluginManifest.json` 插件规范和 `PLAYTOOLS_DEBUG_LOG=1` 追踪：[PlayTools/README.zh-CN.md](./PlayTools/README.zh-CN.md)（[English](./PlayTools/README.md) · [日本語](./PlayTools/README.ja.md)）
- 宿主机工程与模块结构：[PlayCover/Documentation.docc/Documentation.md](./PlayCover/Documentation.docc/Documentation.md)

## 开源协议

仓库包含两个来自上游 PlayCover 的兼容 Copyleft 组件：

- **宿主机应用与 SwiftPM 模块（`MacOver`，衍生自 [`PlayCover/PlayCover`](https://github.com/PlayCover/PlayCover)）**：遵循 **GPL-3.0**，见 [LICENSE](./LICENSE)。
- **注入运行时（`PlayTools/`，衍生自 [`PlayCover/PlayTools@e222ce0`](https://github.com/PlayCover/PlayTools)）**：遵循 **AGPL-3.0**，见 [PlayTools/LICENSE](./PlayTools/LICENSE)。

组合打包分发的二进制（例如内嵌 `PlayTools.framework` 的 `MacOver.app`）需同时遵守 **GPL-3.0 第 13 条** 与 **AGPL-3.0 第 13 条**。

## 上游致谢与第三方库

本项目衍生自 [PlayCover](https://github.com/PlayCover/PlayCover) 社区，保留原版维护者信息：

- Lucas Lee — playcover@lucas.icu
- Depal — depal@playcover.io
- 感谢 @iVoider 最初创立了 PlayCover。

使用到的开源库：

- [PTFakeTouch](https://github.com/Ret70/PTFakeTouch)
- [Yams](https://github.com/jpsim/Yams)
- [Sparkle](https://github.com/sparkle-project/Sparkle)
- [inject](https://github.com/paradiseduo/inject) *（早期 Mach-O 注入方案参考；MacOver 已改用自研 `PlayCoverMachO`）*
