# SZU Campus Network

深圳大学校园网本地客户端：保留宿舍区 Dr.COM / ePortal 基线，并新增教学区 SRun Provider。Dorm 与 Teaching 独立启用、独立保存凭据，由唯一 Coordinator 负责环境门控、互斥、取消、退避和 fatal 熔断。

## 快速开始

1. 下载与电脑对应的 ZIP，完整解压到固定的文件夹：

   | 电脑 | 下载 |
   |---|---|
   | Windows 10 / 11，大多数电脑 | [x64 版](https://github.com/Fonsi479/SZU-dorm_network-auto-login/releases/download/windows-v2.0.0-beta.3/SZU-Campus-Network-Windows-x64-v2.0.0-beta.3.zip) |
   | Windows 11，骁龙等 ARM 电脑 | [ARM64 版](https://github.com/Fonsi479/SZU-dorm_network-auto-login/releases/download/windows-v2.0.0-beta.3/SZU-Campus-Network-Windows-arm64-v2.0.0-beta.3.zip) |
   | macOS 13 及以上，Apple 芯片和 Intel | [macOS 版](https://github.com/Fonsi479/SZU-dorm_network-auto-login/releases/download/macos-v2.0.0-beta.3/SZU-Campus-Network-macOS-v2.0.0-beta.3.zip) |

2. 打开程序。安装包没有商业签名，第一次会被系统拦下：
   - **Windows**：点“更多信息”，再点“仍要运行”。
   - **macOS**：先把 `SZU Dorm Login.app` 拖到“应用程序”再打开。被拦下后，到“系统设置 → 隐私与安全性”点“仍要打开”。
3. 填写校园网账号和密码。Windows 在“宿舍区”设置，macOS 会自动弹出设置窗口。
4. 打开“开机自启”（Windows）或“登录时启动”（macOS）。之后掉线会自动重连。

程序会留在 Windows 托盘或 macOS 菜单栏。要停止自动重连，请从图标菜单退出。详细步骤见压缩包里的 [`README-CN.txt`](packaging/windows/README-CN.txt)（Windows）或 [`使用说明.txt`](packaging/macos/使用说明.txt)（macOS）。

> 当前 Teaching SRun 仅通过合成向量、离线 Fixture 与本地自动化验证。真实教学区登录、动态 ACID、现场源路由、账号产品后缀以及 SRun 注销均为 `PENDING_CAMPUS_VALIDATION`。Teaching 默认关闭，未证实的注销不会发送请求。

## 下载与版本

macOS 和 Windows 最新测试版均为 `2.0.0-beta.3`。GitHub 自动生成的 `Source code` 包含完整双平台源码；普通用户应下载与系统对应的 ZIP，而不是源码包。

| 版本线 | macOS | Windows | 状态 |
|---|---|---|---|
| 2.0 Beta 3 | [`macos-v2.0.0-beta.3`](https://github.com/Fonsi479/SZU-dorm_network-auto-login/releases/tag/macos-v2.0.0-beta.3) | [`windows-v2.0.0-beta.3`](https://github.com/Fonsi479/SZU-dorm_network-auto-login/releases/tag/windows-v2.0.0-beta.3) | 修复掉线后重连，Windows 关窗后驻留托盘 |
| 2.0 Beta 2 | [`macos-v2.0.0-beta.2`](https://github.com/Fonsi479/SZU-dorm_network-auto-login/releases/tag/macos-v2.0.0-beta.2) | [`windows-v2.0.0-beta.2`](https://github.com/Fonsi479/SZU-dorm_network-auto-login/releases/tag/windows-v2.0.0-beta.2) | 历史候选 |
| 2.0 Beta 1 | [`macos-v2.0.0-beta.1`](https://github.com/Fonsi479/SZU-dorm_network-auto-login/releases/tag/macos-v2.0.0-beta.1) | [`windows-v2.0.0-beta.1`](https://github.com/Fonsi479/SZU-dorm_network-auto-login/releases/tag/windows-v2.0.0-beta.1) | 历史候选 |
| 1.x Legacy | [`macos-v1.1.0`](https://github.com/Fonsi479/SZU-dorm_network-auto-login/releases/tag/macos-v1.1.0) | [`windows-v1.0.0`](https://github.com/Fonsi479/SZU-dorm_network-auto-login/releases/tag/windows-v1.0.0) | Dorm-only 历史归档，不含 v2 安全修复 |

macOS 与 Windows 始终使用独立 Tag、Release 和资产，但 v2 源码统一由 `main` 维护。完整分支、版本号和晋级规则见 [版本与发行策略](docs/VERSIONING_AND_RELEASES.md)。

注意：历史 `macos-v1.1.0` 实际是 Python/rumps 版本，不是当前 Swift App；它只为回滚与迁移保留。

## 宿舍网重连

- Mac、Windows 和 [iPad 快捷指令](apps/ipad/README.md) 在确认本机离线后，即使已显示 3 台在线或无法获取设备数，也可以尝试普通登录。校园网服务器决定是否接受，满额时可能让其他设备下线。客户端不会主动选择、注销或解绑其他设备。
- Mac 和 Windows 默认优先恢复本机连接。自动登录成功并核实账号和本机 IP 后，如果在同一网络再次掉线，最早 30 秒后可在下一次检查时重连。macOS 保留已保存的“宿舍网优先重连”设置。服务器拒绝登录时不会立即重试。
- iPad 每次触发最多尝试一次登录，不参与连续重连。旧快捷指令内嵌旧脚本，需要重新导入新版。

## 安全原则

- `nonCampus`、`ambiguous`、`unknown`、Provider 关闭或会话状态未知时，读取凭据和认证请求均为 0。
- 桌面端普通登录须验证网络环境、Portal 身份、源路由和本机离线状态。自动恢复 Portal 假在线时，还须确认直连出口失败、清单缺少本机精确记录且账号无冲突。
- macOS 使用 Keychain，Windows 使用 Credential Manager；配置、CLI、进程参数、日志和诊断中不保存密码。
- 认证请求绑定目标路由选出的源 IP；SRun 使用 HTTPS 默认 TLS 校验、固定 Portal 主机、禁用系统代理继承和跨主机重定向。
- 任意时刻最多一个认证操作。网络 generation 改变、暂停或退出会取消旧任务，旧结果不得继续发送后续请求。
- 不需要管理员权限，不修改 DNS、路由、VPN 或代理，不安装系统级守护进程，也不开放 localhost HTTP 端口。

完整说明见 [SECURITY.md](SECURITY.md) 与 [PRIVACY.md](PRIVACY.md)。

## Provider 与默认值

| Provider | 协议 | 默认 | 凭据 | 注销 |
|---|---|---:|---|---|
| Dorm | Dr.COM / ePortal | 开启 | 独立 credential reference | 保留已验证基线 |
| Teaching | SRun BX1 | 关闭 | 独立 credential reference | 禁用，等待现场验证 |

两个 Provider 可以分别关闭。两个都开启时，Coordinator 也只会选择唯一 verified Provider；若两者同时 verified，则返回 `ENV_AMBIGUOUS` 并停止。

## 独立发行

macOS 与 Windows 在进程内调用同一份 Rust 核心，处理宿舍 DrCOM、教学区深澜、登录调度和状态转换。macOS 用 Swift 集成菜单栏和钥匙串，Windows 用 TypeScript 编写界面，通过 WebView2 和 Python 后台连接系统凭据管理器及 Rust 核心。两端分别构建和发布。

### macOS

- macOS 13 或更新版本，单一通用 App 同时包含 arm64 与 x86_64。Swift 界面和系统集成使用 AppKit/SwiftUI、Network.framework、Security、ServiceManagement，协议与状态机通过进程内 Rust 静态库运行。
- 为兼容 1.x 升级、Bundle ID、Keychain 与登录项，App Bundle 仍名为 `SZU Dorm Login.app`；这不表示 v2 仅支持 Dorm。
- 最终 App 不依赖 Python，也不依赖 Codex 管家仓库或外部相对路径 Package。
- 独立 App 保持状态栏形态，不打开主窗口；状态栏提供 Dorm/Teaching 状态与开关、暂停/恢复、立即检查、明确登录、设置、诊断和退出。
- App 内附无密码 JSON CLI `szu-campus-netctl`，供脚本或 Codex 管家可选调用。

开发与验证：

```bash
swift test --disable-automatic-resolution
swift build --configuration release --disable-automatic-resolution
bash scripts/build_app.sh
bash scripts/verify_app.sh
```

SwiftPM 使用仓库中的通用 XCFramework。修改 `rust/core/` 源码后，用 Rust/Cargo 和 Xcode 更新静态库及构建记录：

```bash
rustup target add aarch64-apple-darwin x86_64-apple-darwin
python3 scripts/prepare_macos_rust.py
```

生成发行 ZIP 的构建环境也需要 Cargo 和锁定版本的本地依赖缓存，用于生成 SBOM。可以在打包前通过 `cargo fetch --locked --manifest-path rust/core/Cargo.toml` 准备缓存。

App 产物：

```text
dist/SZU Dorm Login.app
```

### Windows

- Windows 10/11 分别提供原生 x64 和 ARM64 包。两个可执行文件都内置 Rust 核心。GUI 还需要 Microsoft Edge WebView2 Evergreen Runtime，JSON CLI 可独立运行。
- `SZU Campus Network.exe` 是 GUI；`szu-campus-netctl.exe` 是 JSON CLI。
- 密码只通过 GUI 写入 Windows Credential Manager；CLI 不接受密码字段、参数、环境变量或配置值。

可在其他平台先构建本机 Rust 动态库，再运行 Python 源码检查。

```bash
cargo build --locked --release --manifest-path rust/core/Cargo.toml
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s tests -v
python3 scripts/verify_windows_package.py --package-root .
```

Windows 构建机使用 Node/npm 编译界面，使用同架构的 Python、Rust MSVC 目标和 Visual Studio C++ 工具链生成 PE 文件。

```powershell
# x64。ARM64 改用 aarch64-pc-windows-msvc、requirements-windows-arm64.lock 和 --architecture arm64
rustup target add x86_64-pc-windows-msvc
py -3 -m venv .venv
.\.venv\Scripts\python.exe -m pip install --require-hashes -r requirements-windows.lock
.\.venv\Scripts\python.exe scripts\build_windows_exe.py --version 2.0.0
.\.venv\Scripts\python.exe scripts\build_windows_package.py --version 2.0.0 --release-label beta.3 --architecture x64
```

## JSON CLI 契约

CLI 从 stdin 读取一个 JSON 对象，stdout 只写一个 JSON 结果对象；stderr 仅允许脱敏诊断。请求不允许包含 `password`、`secret`、`token`、`cookie` 或凭据值。

示例：

```json
{"schemaVersion":1,"requestId":"local-status-1","command":"status","provider":"auto","interactive":false,"timeoutSeconds":15}
```

支持的高层命令为：

```text
status check login logout pause resume open-settings diagnostics
```

`login` 仍须经过 Coordinator 授权后才读取对应系统凭据。Teaching `logout` 返回 `SRUN_LOGOUT_DISABLED`。

## 配置与迁移

配置仅保存 Provider 开关、账号标签、credential reference 与非敏感网络参数，不保存密码。Teaching 在 v2 迁移后仍默认关闭。

macOS 配置与日志：

```text
~/Library/Application Support/szu-netlogin/config.json
~/Library/Logs/szu-netlogin/netlogin.log
```

Windows 配置与日志位于当前用户的本地应用数据目录。迁移不会自动恢复旧客户端、复制明文密码或删除旧文件；发现旧 macOS Python 配置/LaunchAgent 时只提供显式导入与清理路径。

操作前请阅读 [迁移与回滚](docs/MIGRATION_AND_ROLLBACK.md)。

## SwiftPM 嵌入与 Codex 管家

`SZUNETEmbedded` 把同一套 Provider、Coordinator、安全门控、设置和通用 SwiftUI 页面作为进程内模块公开；宿主不需要安装独立 App 或调用 CLI，也不得复制这套实现。独立 `SZU Dorm Login.app` 继续作为完整发行形态。

`SZUNETFeature` 继续保持传输无关和 CLI 兼容，不链接 `SZUNetCore`。需要完整进程内能力的宿主显式依赖 `SZUNETEmbedded`；脚本和旧消费者仍可使用稳定 JSON CLI。两种形态都没有 localhost HTTP 服务。

宿主可从 Git URL 或本地 checkout 引用同一公开产品：

```swift
dependencies: [
    .package(url: "https://github.com/Fonsi479/SZU-dorm_network-auto-login.git", branch: "main"),
]

// target dependencies
.product(name: "SZUNETEmbedded", package: "szustd")
```

本地开发可给 checkout 一个稳定别名：

```swift
dependencies: [
    .package(name: "SZUNET", path: "../campus"),
]

.product(name: "SZUNETEmbedded", package: "SZUNET")
```

官方同 Team 构建使用 `89546MG775.com.fonsi.szunet.credentials` 共享 Keychain access group；构建时必须提供授权该组的 provisioning profile。普通源码自编译/ad-hoc 构建保持 local 模式，不会冒充可共享凭据。

详见 [Codex 管家适配边界](docs/CODEX_BUTLER_ADAPTER.md)。

## 现场验收边界

本仓库不会在开发机上主动运行真实校园登录、注销或循环探测，也不会断开或重配 Shadowrocket/VPN。返校后应从 Teaching 默认关闭开始，人工、小流量、逐项验证并记录脱敏证据。

- [返校验收清单](docs/CAMPUS_ACCEPTANCE_CHECKLIST.md)
- [发行检查清单](docs/RELEASE_CHECKLIST.md)
- [迁移与回滚](docs/MIGRATION_AND_ROLLBACK.md)

任何未执行的真实网络、Windows Defender/SmartScreen、Authenticode、Apple notarization 或无障碍设备验收都必须继续标为 `PENDING_CAMPUS_VALIDATION` 或 `BLOCKED`，不得写成通过。

## 源码结构

```text
Package.swift                  可从 Git URL 直接引用的公开 SwiftPM 入口
macos/                         原生 Swift App、CLI、SZUNETFeature/Embedded 与测试
apps/windows_desktop/          Windows TypeScript 界面与桌面后台
src/szu_netlogin/              Windows/Python 平台适配和 CLI
protocol-spec/                 双平台共享 Schema、Fixture、向量和错误码
packaging/windows/             PyInstaller spec
scripts/                       平台构建、验证、SBOM 与发行脚本
docs/                          架构、验收、适配、迁移和发行说明
```

`reports/` 仅保存在开发机且被 Git 忽略；公开仓库和 GitHub Source archive 不包含本机验收记录。

## 分支与历史版本

| 分支 | 用途 | 状态 |
|---|---|---|
| `main` | v2 唯一源码主线：共享协议、macOS、Windows 与可选适配 | 当前维护 |
| `macswift` | macOS Swift 1.x Dorm-only | Legacy，只读保留 |
| `winpython` | Windows Python 1.x Dorm-only | Legacy，只读保留 |
| `macpython` | macOS Python 1.x | EOL 历史归档 |

v2 不再创建长期 `macos-v2` / `windows-v2` 源码分支；平台边界由构建目录、Tag 和 Release 资产保证。历史 Tag 不删除、不重写。

## 许可与第三方说明

项目采用 [MIT + NO CLAUDE License (MITNC-1.0)](LICENSE)。SRun 实现为 clean-room 实现；公开 MIT 项目只用于协议事实和黑盒向量交叉验证，没有复制第三方实现源码。详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

历史 Dorm 参考：

- [1136623363/SZU-Drcom](https://github.com/1136623363/SZU-Drcom)
- [Sleepstars/SZU-login](https://github.com/Sleepstars/SZU-login)
