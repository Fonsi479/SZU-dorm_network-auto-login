# Windows 桌面客户端

解压与处理器架构对应的 Windows ZIP，打开 `SZU Campus Network.exe`。窗口使用本机 Microsoft Edge WebView2 Evergreen Runtime 显示随程序打包的 TypeScript 界面。缺少运行时时，可使用微软的 Evergreen 安装程序。[WebView2 下载](https://developer.microsoft.com/microsoft-edge/webview2/#download)

**概览**显示当前网络、自动恢复状态、宿舍和教学区账号状态、宿舍在线设备数。可在此登录、退出、暂停或恢复自动登录，修改各校区的账号、密码和启用状态，以及设置开机自启。密码保存到 Windows 凭据管理器。宿舍在线设备数仅供查看。确认本机离线后，即使已满额也会尝试普通登录。自动登录成功并核实账号与本机 IP 后，在同一网络再次掉线时，最早 30 秒后可优先重连。服务器拒绝时会显示原因。

程序运行期间，后台每 30 秒检查一次。切换网络或从睡眠恢复后，先等待 10 秒，让网络稳定，再检查并按需登录。只有一个测试站点可达时，客户端不会判定掉线，也不会重新登录。

**诊断与日志**可打开配置和日志、生成诊断报告、重置暂停状态。页面跟随系统浅色或深色设置，支持键盘切换标签页。

关闭窗口后，程序留在系统托盘，继续检查网络并自动重连。单击托盘图标或再次打开程序可显示窗口。要停止后台检查，请右键点击托盘图标，选择**退出程序**。如果系统没有可用的任务栏，关闭窗口会直接退出程序。每个登录会话只运行一个客户端。

## 开发与离线验证

界面源码位于 `ui/`。TypeScript 编译结果、样式与 HTML 合并为 `build/windows-assets/ui/index.html`，由本地 WebView2 窗口加载。类型检查和资源构建在仓库根目录运行。

```sh
npm ci --prefix apps/windows_desktop/ui
npm run check --prefix apps/windows_desktop/ui
npm run build --prefix apps/windows_desktop/ui
```

Windows 构建机需要 Node/npm、与目标架构匹配的 Python、Rust MSVC 目标和 Visual Studio C++ 工具链。构建脚本会编译前端、共享认证库和窗口库，并生成 GUI 与 JSON CLI。最终用户只需解压对应的程序包，并具备 WebView2 运行时。

```powershell
py -3 -m venv .venv
.\.venv\Scripts\python.exe -m pip install --require-hashes -r requirements-windows.lock
.\.venv\Scripts\python.exe scripts/build_windows_exe.py --version 2.0.0
.\.venv\Scripts\python.exe scripts/build_windows_package.py --version 2.0.0 --release-label beta.3 --architecture x64
& ".\dist\windows-app\SZU Campus Network.exe" --self-test
& ".\dist\windows-app\SZU Campus Network.exe" --ui-review
```

ARM64 构建使用 `requirements-windows-arm64.lock` 和 `--architecture arm64`。`--self-test` 检查共享核心并等待真实 WebView2 页面完成状态读取。`--ui-review` 使用内存中的演示数据，便于离线检查窗口。这两种模式不驻留托盘。构建后可在 Windows 上运行 `python scripts/smoke_windows_tray.py`，离线检查托盘驻留和单实例行为。公开自动化入口继续使用 `szu-campus-netctl.exe --json`，该接口不接收密码。

## 进程内接口

`desktop_backend.py` 提供窗口可用的固定命令，执行后台检查和 Windows 系统操作。`webview_host.py` 转发本地页面请求，`rust/windows-webview/` 管理窗口与 WebView2 消息循环。页面资源随 GUI 分发；窗口不启动 HTTP 服务。教学区默认关闭，教学区注销等待校园网实测。
