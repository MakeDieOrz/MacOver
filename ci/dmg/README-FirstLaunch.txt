MacOver First-Launch Guide / 首次打开说明
========================================

1. Drag "MacOver.app" into the "Applications" folder first.
   请先将 "MacOver.app" 拖入 "Applications"（应用程序）文件夹。

2. Because prebuilt DMG releases use ad-hoc signing (without Apple notarization),
   macOS Gatekeeper may warn on first launch ("damaged" or "unverified developer").
   由于预构建安装包采用本地 Ad-hoc 签名（未经苹果公证），首次打开时
   macOS Gatekeeper 可能会拦截并提示“已损坏”或“无法验证开发者”。

Option A — Run in Terminal / 在终端中执行（推荐）：

    xattr -cr /Applications/MacOver.app

Option B — Use Fix-MacOver.command / 使用恢复脚本：

   Open Terminal, drag "Fix-MacOver.command" into the Terminal window,
   and press Return.
   (If double-clicking "Fix-MacOver.command" inside a browser-downloaded DMG
   is also blocked by Gatekeeper, either drag it into Terminal or allow it once
   in System Settings -> Privacy & Security -> Open Anyway.)

   打开“终端”，将 "Fix-MacOver.command" 拖入终端窗口后按回车运行即可。
   （若在浏览器下载的 DMG 中直接双击该脚本同样被拦截，可将其拖进终端执行，
   或在「系统设置 -> 隐私与安全性 -> 仍要打开」中放行一次。）
