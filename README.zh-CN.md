# Terminal_Jailed

[English](README.md) | **简体中文**

NewTerm 风格的 iOS 18.0 及以上越狱终端 App（完整版 Bundle ID：`com.jbjf.terminal_jailed`，轻量版 Bundle ID：`com.jbjf.terminal_jailed_light`）。

![SSH 界面](docs/ssh.png)

## 功能

- **完整 a-Shell 终端运行时**：移植自 a-Shell 2.4.0，包含 `AShellBridge`、`TerminalSession`、`PeakShellCommands`，内置 528 个 a-Shell framework（Python 3.13、Perl、Node、FFmpeg、Vim、Helix `hx`、gitoxide `ein/gix`、Ruff、ImageMagick、OpenSSH 客户端、curl、tar、jq 等）与 862 个 `/var/jb` 越狱命令转换集（`Frameworks/JB`）。
- **端侧编译工具链**：Appwright 进程内 Swift 6.4.2 编译器（`swift`/`swiftc`）、Clang/LLVM 22、ld64.lld、内嵌 iPhoneOS 27.0 SDK（`ios27-sdk.zip`）、`xcodebuild` / `xcrun`、`codesign` / `ldid` / `zsign`（ad-hoc 签名）、WASM 编译 sysroot。
- **多窗口终端**：顶部标签栏支持多个独立终端会话同时运行、切换、关闭和新建；每个窗口保存各自的 cwd、历史与输出。
- **全屏交互终端**：内联提示符/光标、直接输入、方向键历史、Tab/Esc、硬件键盘、流式输出、滚动历史不吸底、键盘收起、粘贴选项、键盘弹出时输入行不被遮挡、⌃C 中断与强制终止当前进程。
- **内置微型 root 环境**：默认进入 `~/Documents/root`，`usr/bin` 汇集全部可执行命令链接，`bin`/`sbin`/`usr/sbin` 指向 `usr/bin`，并链接 `usr/lib`、`usr/include`、`usr/share`、`Library`、`AppBundle`；`root` 下建立 `Applications`、`AppGroups`、`ContainersShared`、`Media`、`MobileLibrary`、`SystemData`、`SystemGroups` 七个漏洞可访问目录快捷链接。每次新开终端会显示提示并自动 `ls`。
- **漏洞支持**：集成 `Hotd0g`（XPC 沙盒逃逸）与 `worse_query`（App Group 扩展），提供四档权限（App 只读/读写、逃逸只读/完整），默认“沙盒逃逸完整”，含状态检测、根目录列表和操作日志。
- **SSH / SFTP 服务器**：内置 libssh 进程内服务端，默认端口 2222，用户 `mobile` / `root` / `terminal_jailed`，默认密码 `alpine`；支持启动/停止/重启、修改端口和密码、复制连接地址；SFTP 根目录为 Documents。App 启动后自动开启。
- **文件管理器与 9 个内置查看器**：默认打开 `root`；单击按文件类型自动打开，长按“打开方式”菜单可选：文本编辑器、Quick Look、媒体播放器、十六进制编辑器、Plist 属性表编辑器、图片浏览器、SQLite3 编辑器、Web Viewer、ZIP 浏览器。
- **命令目录与 env**：`env` / `env --dirs` / `printenv`、`timeout` 无上限秒数、默认终端无超时、`which` 命令路径查询、数据工作区 `AppBundle/{bin,Library/bin,...}` 快捷链接。

## 版本

| | 完整版（Full） | 轻量版（Light） |
|---|---|---|
| Bundle ID | `com.jbjf.terminal_jailed` | `com.jbjf.terminal_jailed_light` |
| 最低系统 | iOS 18.0+ | iOS 18.0+ |
| 可与另一版共存 | 是 | 是 |
| 主要差异 | 保留全部功能与 TeX Live 2025/2026 | 移除 TeX Live 全部数据与引擎、Python A 解释器槽、Node Web 编辑器资源、不可用的 `pandoc`/`dot` |
| IPA 体积 | **3.50 GB**（3,497,212,953 字节；Release 拆分为 2 个 `<2 GiB` 分卷） | **1.15 GB**（单文件） |
| Python 解释器槽 | 2（`Python` + `pythonA`） | 1（`AShellBridge` 自动检测退回单槽） |

轻量版移除清单（共释放约 4.57 GB 原始体积）：
- `PkgSeed/Library/texlive`（TeX Live 2025、2026、texmf-local）与 20 个 TeX 引擎及依赖 framework（`xetex`、`luahbtex`、`luatex`、`pdftex`、`xdvipdfmx`、`euptex`、`bibtex`、`makeindex`、`kpathsea`、`ptexenc`、`texlua53` 及其 A 槽副本）；同步移除 `texmf.cnf`、TeX 命令字典、`bin` 空占位符、`.pkg` 回执。
- 217 个 `PythonA*` framework 与 `pythonA.framework`。
- `PkgSeed/Library/node_modules`（`monaco-editor`、`ace`、`mermaid`、`katex` 等 Web 编辑器/Mermaid 资源）。
- 上游 WASM 运行时无法执行的 `pandoc` 与 `dot`（及 `pandoc` 回执）。

`scripts/prune_light.py` 为裁剪脚本；`scripts/make_light.sh` 基于完整版 App 的 APFS clone 生成轻量版、修改 Bundle ID、重签并打包 IPA。

## 项目结构

```
Terminal_Jailed/
  Terminal_Jailed/            Swift / ObjC 源码、资源与 lproj
    AppState.swift            多窗口 / SSH / 漏洞状态
    MicroEnvironment.swift    root 微型环境、命令与依赖链接
    NativeSystemCommands.swift 原生 uname / sw_vers / hostname / whoami / id
    Workspace/                AShellBridge、TerminalSession、TerminalPackages、SSH、工具链等
    Workspace/PeakSSHServer.m 内置 SSH/SFTP 服务端（libssh）
    Views/                    终端、文件管理器、SSH、漏洞界面
    Exploits/                 Hotd0g / worse_query 集成与 LICENSE
    Resources/bari_py/        BariStore 配对模块
  scripts/
    assemble_sign.sh          组装完整版、签名嵌套二进制与主程序
    make_light.sh             生成轻量版并打包 IPA
    prune_light.py            轻量版裁剪逻辑
    fetch_runtime.sh          校验并解压仓库内置运行时资产（runtime/AShellRuntime.tar.gz.part*）
    pack_ipa.py               通用 .app → IPA 打包（保留符号链接/权限）
  runtime/                    仓库内置 AShellRuntime 分卷压缩包（每卷 <100 MiB）+ SHA256SUMS
  docs/ssh.png                SSH 界面截图
  vendor/                     libssh 头文件/动态库与 openssl.framework
  project.yml / Terminal_Jailed.xcodeproj
```

## 构建与签名

环境要求：iOS 18.0 及以上设备（App 最低部署版本为 iOS 18.0）；macOS + Xcode 27（iPhoneOS 27.0 SDK）、`xcodegen`、Python 3、`zip`/`codesign`。

完整运行时目录 `AShellRuntime/`（a-Shell 2.4.0 `Frameworks/` + `root/`、含 TeX Live 2025/2026 的 PkgSeed 软件包、转换后的 `/var/jb` 命令集、Swift 运行时、内嵌 iPhoneOS SDK 等）以分卷压缩包形式直接提交在本仓库 `runtime/` 目录（`AShellRuntime.tar.gz.part01`、`part02`……每个 `< 100 MiB`，附 `runtime/SHA256SUMS`）。在仓库根目录执行以下命令即可校验并解压：

```bash
./scripts/fetch_runtime.sh          # 校验全部分卷 SHA-256 并解压到 ./AShellRuntime
# 或指定分卷目录：./scripts/fetch_runtime.sh --archive-dir /path/to/runtime
```

`AShellRuntime/` 已被 git 忽略。构建脚本优先使用 `$ASHELL_RUNTIME`，未设置时若存在 `./AShellRuntime` 则使用它，否则回退到 `/Volumes/COW/model/AShellRuntime`。签名钥匙串、描述文件与 entitlements 不在仓库内，请自行准备或通过以下环境变量覆盖默认值：

| 变量 | 说明 |
|---|---|
| `ASHELL_RUNTIME` | 运行时目录（`Frameworks/` 与 `root/`）；未设置时自动使用 `./AShellRuntime` |
| `SIGN_KEYCHAIN` | 含签名证书的 keychain-db（默认 `/tmp/fast_sign.keychain-db`；缺失时自动从 `../certs/sign_work.keychain-db` 恢复） |
| `SIGN_IDENTITY` | 签名证书 SHA-1/名称 |
| `PROVISIONING_PROFILE` | `.mobileprovision` 描述文件 |
| `SIGN_ENTITLEMENTS` | entitlements plist（默认 `/tmp/profile_ent.plist`；缺失时自动从描述文件提取） |
| `LIGHT_IPA` | 轻量版 IPA 输出路径（默认 `build/Terminal_Jailed-light.ipa`） |
| `SKIP_IPA=1` | 仅生成轻量版 App，不打包 IPA |

```bash
# 0. 下载并解压运行时资产到 ./AShellRuntime（仅首次；分卷自动校验 SHA-256）
./scripts/fetch_runtime.sh

# 1. 生成工程并编译（或直接使用仓库内的 Terminal_Jailed.xcodeproj）
xcodegen generate
xcodebuild -project Terminal_Jailed.xcodeproj -scheme Terminal_Jailed \
  -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
  -derivedDataPath build CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build

# 2. 组装并签名完整版 → build/Assembled/Terminal_Jailed.app
./scripts/assemble_sign.sh

# 3. 打包完整版 IPA
python3 scripts/pack_ipa.py build/Assembled/Terminal_Jailed.app build/Terminal_Jailed-full.ipa

# 4. 生成、签名并打包轻量版 → build/Assembled_light/Terminal_Jailed.app + build/Terminal_Jailed-light.ipa
./scripts/make_light.sh
```

说明：
- `assemble_sign.sh` 首次运行会用 APFS clone 复制运行时并签名全部嵌套 Mach-O/framework，写入 `.nested_signed` 标记；后续增量组装只覆盖 Xcode 产物，并每次重签 `vendor/libssh/libssh.4.dylib` 与 `vendor/openssl.framework`（避免 SSH 启动时报 `libssh is not linked in this build`），最后单独重签主二进制并写入描述文件。
- `make_light.sh` 以完整版 `build/Assembled/Terminal_Jailed.app` 为 APFS clone 源，不改动完整版；每次自动把 Info.plist 的 `CFBundleIdentifier` 改为 `com.jbjf.terminal_jailed_light` 并以该 ID 签名主程序。
- 自动化测试/截图可通过启动环境变量 `TERMINAL_JAILED_TAB=ssh|files|exploits|terminal` 指定初始标签页：
  `xcrun devicectl device process launch --device <UDID> --terminate-existing -e '{"TERMINAL_JAILED_TAB":"ssh"}' com.jbjf.terminal_jailed_light`。

真机安装与启动：

```bash
xcrun devicectl device install app --device <UDID> build/Assembled/Terminal_Jailed.app
xcrun devicectl device process launch --device <UDID> --terminate-existing com.jbjf.terminal_jailed
xcrun devicectl device install app --device <UDID> build/Assembled_light/Terminal_Jailed.app
xcrun devicectl device process launch --device <UDID> --terminate-existing com.jbjf.terminal_jailed_light
```

## 发布（v1.0.0）

Release 资产（https://github.com/jbjfnb666/Terminal_Jailed/releases/tag/v1.0.0）：
- `Terminal_Jailed-light.ipa` — 轻量版单文件 IPA，1,154,152,838 字节（约 1.1 GB）；SHA-256 `dc6920c046415319a159ca1a28e689676b45a4719aec3b5b43d4cf2d629daa3a`。
- `Terminal_Jailed-full.ipa.part1` — 完整版 IPA 分卷 1，1,900,000,000 字节；SHA-256 `b28984846315eaee0347f7284d595488d51811c42fc36efe70a10a2857753d55`。
- `Terminal_Jailed-full.ipa.part2` — 完整版 IPA 分卷 2，1,597,212,953 字节；SHA-256 `60fede5dae4899da3859c811127b79b3321dd88ecf7c7ee121380ad0587df569`。
- `merge-full-ipa.sh` / `merge-full-ipa.bat` — 分卷合并脚本（macOS/Linux 与 Windows）；下载分卷后运行脚本合并为 `Terminal_Jailed-full.ipa`，自动校验两个分卷的 SHA-256。

完整版 IPA 原始大小 3,497,212,953 字节（约 3.50 GB），因 GitHub Release 单资产上限 2 GiB 拆分为两份；仓库根目录的 `merge-full-ipa.sh` / `merge-full-ipa.bat` 与 Release 资产一致。

> IPA 为 ad-hoc 开发者签名版本，描述文件仅包含构建时注册的设备 UDID；其他设备请使用 TrollStore / AltStore / 自备证书重签后安装。轻量版与完整版 Bundle ID 不同，可在同一设备共存。

## 已知限制

- 非越狱沙盒禁止 `fork`/`ptrace`/`exec` 外部 Mach-O：依赖这些机制的命令（daemon 类越狱命令、附加其他进程的 lldb/debugserver 等）会输出明确错误。
- 交互式全屏程序在内置行式终端/SSH 中受限；`pandoc`、`dot` 的 WASM 使用了当前 a-Shell 2.4.0 WASM 运行时不支持的异常处理操作码（轻量版已移除）。
- 仓库不包含签名凭据（请自行准备钥匙串/描述文件并通过环境变量指定）；完整运行时资产已提交在 `runtime/` 目录；完整版 IPA 内嵌的第三方运行时组件受各自许可约束，详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

## 许可

本项目源代码基于仓库内声明分发；捆绑或链接的第三方组件（a-Shell 运行时、Appwright AGPL-3.0、Hotd0g GPL-3.0、worse_query GPL-3.0、BariStore MIT、libssh LGPL-2.1、OpenSSL 等）遵循各自许可，详见 `THIRD_PARTY_NOTICES.md` 与源码内 `LICENSE-*` 文件。分发内嵌 Appwright 代码的构建产物时须遵守 AGPL-3.0。
