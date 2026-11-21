# Windows 桌面客户端

入口文件：`szu_windows_desktop.py`；最终用户运行 PyInstaller 生成的 `SZU Campus Network.exe`，无需 Python 或命令行。无密码自动化入口为 `szu-campus-netctl.exe`。

界面与 macOS 状态栏客户端完全独立：

- “概览”页：Dorm/Teaching 状态、网络状态、登录控制、独立凭据与 Windows 开机自启。
- “诊断与日志”页：配置、日志、报告、暂停重置与脱敏输出。
- 关闭窗口：停止状态刷新；源码模式下还会终止仍在运行的隐藏控制子进程。

冻结版在后台工作线程内执行控制动作并把输出送回 GUI，避免 `--windowed` 程序缺少标准输出，也避免单文件程序每次点击按钮都重新解压运行时。

源码测试需要先构建 Rust 动态库。构建 EXE 需要与目标架构一致的 Python，以及对应的 Visual Studio C++ 构建工具。

```powershell
rustup target add x86_64-pc-windows-msvc
cargo build --locked --release --manifest-path rust/core/Cargo.toml --target x86_64-pc-windows-msvc
py -3 -m unittest tests.test_windows_desktop
py -3 -m py_compile apps\windows_desktop\szu_windows_desktop.py
py -3 scripts\build_windows_exe.py --version 2.0.0
py -3 scripts\build_windows_package.py --version 2.0.0 --release-label beta.1 --architecture x64
```

ARM64 构建使用 `aarch64-pc-windows-msvc`、`requirements-windows-arm64.lock` 和 `--architecture arm64`。GUI 和 JSON CLI 各自内置 `szu_core.dll`，两者的 `--self-test` 都会在离线模式检查核心接口版本。

Teaching 默认关闭且注销禁用，等待真实校园环境验收。公开 Beta 未执行 Authenticode、Defender/SmartScreen 声誉验收；下载后必须核对同一 Release 中的 `.sha256` 文件。
