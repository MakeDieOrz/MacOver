# PlayTools (MacOver 1.1)

[English](./README.md) · **简体中文** · [日本語](./README.ja.md)

`PlayTools` 是 [MacOver](../README.zh-CN.md) 注入至目标应用内的 Mac Catalyst（`arm64`）运行时框架（基于 `PlayCover/PlayTools@e222ce0` 衍生，遵循 **AGPL-3.0** 协议）。它直接跟随 `PlayCover.xcworkspace` 原生构建（无需 Carthage 或外部补丁），并与 `AKInterface.bundle`、`CoverUseBridge` 协同工作，提供显示缩放、键位映射、系统与硬件虚拟化、虚拟相机/定位、安全模式崩溃恢复、共享内存遥测以及可扩展用户插件支持。

## 核心能力

### 显示控制与 AppKit 窗口桥接

支持按应用粒度精细配置显示与外观参数：

- 分辨率预设（`1080p`、`1440p`、`4K` 及自定义宽高）
- 纵横比与窗口缩放策略（`16:9`、`16:10`、`4:3`、等比适配及自由缩放）
- 自定义缩放因子（`1.0`、`1.5`、`2.0` 等）与 GPU 像素负载预算估算
- 帧率上限动态钳制（`CADisplayLink` / `MTKView`）
- 运行期间切换屏幕方向与画面旋转
- 应用分类（`LSApplicationCategoryType`，例如设为 `game` 以归入“屏幕使用时间”游戏分类）
- 自定义 Discord Rich Presence 动态与设备型号伪装（支持 `M1`/`M4`/`M5` iPad、`A12X` 及 `iPhone` 档位）

`AKInterface.bundle` 与 `PTCoordinateMath` 协同提供显式 AppKit `NSWindow` 几何、鼠标捕获与方向同步桥接，适配新版 macOS 窗口机制。

### 键位映射与触控转换

将桌面端输入实时转换为 iOS 多点触控事件（基于 `PTFakeTouch` 与 `PTCoordinateMath`）：

- **支持外设**：键盘、鼠标、触控板、游戏手柄
- **映射动作**：点击按钮（Button）、固定/自由摇杆（Fixed / Floating Joystick）、视角控制（Camera Control）、拖拽轮盘按键（Draggable Button）

### 模块化运行时子系统（`PlayTools/PlayTools/Subsystems/`）

PlayTools 将运行时 Hook 拆分为职责清晰的 C 与 Objective-C 子系统单元：

- **文件系统虚拟化（`PTFSVirtualizer`、`PTFSVirtualizerObjC`、`PTFSOpenStat`、`PTFSAttrStatfs`、`PTFSMutatorsWalkers`、`PTFSProcDir`、`PTFSPathResolver`）**：沙盒容器路径虚拟化、词法路径归一化、Root WorkDir 映射及敏感路径隐藏保护。
- **动态链接器与 ObjC 运行时（`PTDyldVirtualizer`、`PTDyldLoaders`、`PTObjCRuntimeVirtualizer`、`PTDetectionRules`）**：dyld 动态库映像过滤，拦截 `dlopen`、`dlsym`、`objc_*` 等符号和类探测请求。
- **系统与设备属性伪装（`PTSystemSpoofer`、`PTSystemSpooferObjC`、`PTSystemSpooferIdentity`、`PTSystemSpooferSysctl`、`PTSystemSpooferIOKitMG`、`PTSystemSpooferMachVM`、`PTSystemSpooferSyscallMIG`、`PTSystemSpooferEnvBundle`）**：设备型号、面向 macOS 26/27 的 `reportedIOSVersion`、Mach VM、环境变量与 `sysctl`/`IOKit`/`MobileGestalt` 伪装。
- **内联系统调用拦截（`PTSvcInterceptor`、`PTArm64StubMath`）**：试验性 ARM64 内联 `svc #0x80` 指令拦截，用于通过更严格的环境一致性检测，在安全模式下自动绕过。
- **代码签名与权限查询（`PTEntitlements`、`PTCodeSignParser`）**：`csops` 签名状态、`ptrace` 调试检测及 Entitlement 查询兼容。
- **网络控制与 MITM（`PTNetworkVirtualizer`、`PTNetworkRules`、`PTNetworkSocketIf`）**：按应用生效的规则化网络拦截、内置代理路由及单应用隔离自定义 CA 的 SSL Pinning 兼容绕过。
- **图形与虚拟相机（`PTGraphicsVirtualizer`、`PTMetalLibRewriter`、`PTVirtualCameraFeed`、`PTMediaInputSpooferObjC`）**：Metal 缩放 Hook 与 AVFoundation 虚拟相机喂流（支持本地图片、动态二维码或循环 MP4/MOV 视频）。
- **定位、传感器与 WebKit（`PTLocationVirtualizer`、`PTCoreMotionVirtualizer`、`PTWebKitVirtualizer`、`PTWebKitScripts`）**：实时接管 CoreLocation 与 WebView 定位并支持 GNSS 自然漂移、运动传感器限频及 WebKit 兼容脚本。
- **系统框架兼容（`PTFrameworkCompatCloud`、`PTFrameworkCompatServices`）**：为 Mac Catalyst 补充 iOS 系统服务与云框架兼容垫片。
- **共享内存遥测、注册表与追踪（`PTTelemetryShm`、`PTRegistration`、`PTDebugTrace`、`PTInterposeRegistry`）**：无后台线程/无额外文件句柄的共享内存 FPS/GPU/拦截统计，线程安全动态隐藏注册表，以及 TLV 安全防重入系统调用追踪。

### PlayChain 与 `KeyCover`（`PlayedAppleDB`）

`PlayedAppleDB` 为受 Keychain 权限或登录异常影响的应用提供单应用隔离的本地 SQLite 替代存储（启用 WAL 模式，并支持通过宿主机钥匙串中的 `KeyCover` AES-GCM 主密钥加密），无需关闭 SIP 或 AMFI。在数据库结构迁移前，`PlayedAppleDBBackup` 会自动创建原子化预迁移备份以防凭据丢失。

---

## Safe Mode 安全模式（`PTSafeMode`）

为避免插件冲突或错误配置导致目标应用陷入启动闪退循环：

1. 启动时会在应用专属 PlayTools 缓存目录写入 `.launching_in_progress` 面包屑标记；当应用稳定运行超过启动窗口后自动清除。
2. 若应用在启动初期（`< 3 秒`）发生异常崩溃退出，下次启动会自动触发 **Safe Mode** 并向宿主机汇报安全模式告警：
   - 跳过加载 `UserPlugins/` 中的用户插件；
   - 停用自定义网络规则与内联系统调用拦截；
   - 跳过帧率上限与 iOS 版本覆盖，并将渲染缩放因子（`customScaler`）回退至 `1.0`。
3. 正常退出（或手动清除状态）后会清理安全模式标记，后续启动恢复原有配置。

---

## 用户插件与自动化桥接（`PTPluginContainer`、`CoverUseBridge`）

宿主机在安装及每次启动时会通过 `PlayTools.syncUserPlugins` 将如下目录中的插件同步至目标应用 `Frameworks/UserPlugins/`：

```text
~/Library/Containers/app.makedie.MacOver/PlayTools/UserPlugins/<bundleID>/
```

目录型插件或与 dylib 配对的 `<PluginName>.manifest.json` 遵循 `PTPluginManifest` 结构：

- `manifestVersion`：清单版本号（如 `"1.0"`）
- `identifier`：插件反向域名标识
- `name`：插件显示名称
- `version`：插件版本号
- `minPlayToolsVersion`：最低兼容的 PlayTools 版本（如 `"1.0.0"` 或 `"0.0.0"`）
- `targetBundleIdentifiers`：允许加载的目标应用 Bundle ID 数组（或 `["*"]`）
- `loadPriority`：加载优先级整数（数值越小越早加载，默认 `100`）
- `capabilities`：声明能力标签数组
- `entrypoint`：插件目录内入口 `.dylib` 文件名

插件可通过 `PlayTools/PlayTools/Subsystems/PTRegistration.h` 导出的 C ABI 动态向核心反检测注册表隐藏自身映像与类：

- `pt_register_hidden_module(const char *image_name_fragment)`
- `pt_register_hidden_class(const char *objc_class_name)`
- `pt_register_hidden_image_header(const void *mach_header)`

**自动化桥接（`PlayTools/CoverUseBridge`）**：按需启用的进程内桥接插件，仅在通过 MacOver / MCP 启用时加载，提供 60Hz 触控手势与无遮挡窗口截图（仅监听 `127.0.0.1` 并受容器内 `0600` 会话令牌保护）；关闭时不会向目标应用写入任何桥接代码。

> 当 `PTSafeMode` 激活时，所有 `UserPlugins/` 加载都会被自动跳过。

---

## 运行时诊断追踪（`PLAYTOOLS_DEBUG_LOG=1`）

在目标应用环境变量中设置 `PLAYTOOLS_DEBUG_LOG=1` 时，`PTDebugTrace` 无需挂载调试器即可向 `stderr` 输出 TLV 安全、防递归且不破坏 `errno` 的拦截追踪日志，格式为：

```text
[PlayTools] [<subsystem>] <function>: <message>
```

可观测 `spoofer`、`dyld`、`fs`、`entitlements`、`network`、`graphics`、`reg` 等子系统的实时拦截与注入事件。

---

## 工作原理

IPA 安装阶段由 `PlayCoverMachO` 校验 Mach-O 架构并在二进制中写入 `LC_LOAD_DYLIB` 依赖以指向 `PlayTools.framework`。目标应用启动时，由 `PlayLoader` 在安全的初始化时序下完成子系统与 TLV 就绪初始化，加载 `AKInterface.bundle`、校验 `PTSafeMode` 与 `PTPluginContainer`、按需发布 `PTTelemetryShm` 遥测并将桌面输入与窗口状态桥接给 iOS 应用。

PlayTools 的本地化采用 String Catalog（`PlayTools/PlayTools/Playtools.xcstrings`），完整覆盖全部 **21 种语言**（`ar, ca, da, de, en, es, fa, fr, hi, id, it, ja, ko, pt-BR, ro, ru, tr, uk, vi, zh-Hans, zh-Hant`），并编译为 `PlayTools.strings` 以避免与目标应用自身的 `Localizable.strings` 冲突。

---

## 构建、静态分析与测试

`PlayTools` 直接作为面向 macOS 26.0+ 的 **Mac Catalyst（`arm64`）** 原生目标通过 `PlayCover.xcworkspace` 或 `PlayTools/PlayTools.xcodeproj` 编译。

### 跟随主工程全量构建

在仓库根目录执行以下命令即可自动编译并内嵌 `PlayTools.framework`、`AKInterface.bundle` 与 `CoverUseBridge` 至 `MacOver.app`：

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -workspace PlayCover.xcworkspace \
  -scheme PlayCover \
  -configuration Release \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  build
```

### 单独构建 PlayTools 与运行单元测试

```sh
# 单独构建 Mac Catalyst (arm64) PlayTools
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project PlayTools/PlayTools.xcodeproj \
  -scheme PlayTools \
  -configuration Debug \
  -destination 'generic/platform=macOS,variant=Mac Catalyst' \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  build

# 运行 PlayToolsTests 单元测试
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -workspace PlayCover.xcworkspace \
  -scheme PlayCoverTests \
  -configuration Debug \
  -only-testing:PlayToolsTests \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  test
```

### 一键校验、静态分析与实时集成测试

```sh
# 一键全量检查（SwiftLint、纯 C 单测、SwiftPM、Clang 静态分析、PlayCoverTests、RuntimeHarness）
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./ci/fast_check.sh --full

# 校验 .clang-format / .clang-tidy 并运行 Clang Static Analyzer（目标 0 告警）
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./ci/run_static_analysis.sh --check-format

# 启动真实 Mac Catalyst 进程验证注入、Safe Mode、PluginManifest 与 PLAYTOOLS_DEBUG_LOG=1
python3 Tests/RuntimeHarness/run_runtime_harness.py \
  --playtools-framework <path/to/PlayTools.framework> \
  --verbose
```

## 构建产物

- **`PlayTools.framework`**：注入目标 iOS 应用的 Mac Catalyst 核心动态库框架。
- **`AKInterface.bundle`**：位于 `PlayTools.framework/PlugIns/AKInterface.bundle` 的原生 AppKit 桥接包，负责鼠标/键盘控制与窗口几何桥接。
- **`CoverUseBridge`**：按需部署的 60Hz 触控手势与无遮挡截图自动化插件。
- **`PlayTools.strings`**：完整覆盖 21 种语言的本地化资源（`*.lproj/PlayTools.strings`），在安装和启动时同步到目标应用容器中。
