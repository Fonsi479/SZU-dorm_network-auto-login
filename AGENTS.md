# SZUNET 项目规则

深圳大学校园网本地客户端（Dorm Dr.COM/ePortal + Teaching SRun，v2 源码在 `main`，`macos-v1.1.0` 为历史 Python 归档）。详情见 `README.md`、`SECURITY.md`、`docs/VERSIONING_AND_RELEASES.md`。

## 硬边界
- **未明确要求不做真实校园网登录/退出/连通性测试**；禁止断开、退出或重配 Shadowrocket VPN。
- **零凭据泄露**：macOS 仅用 Keychain、Windows 仅用 Credential Manager；配置、CLI 参数、日志和诊断中严禁写入密码或会话令牌。
- **环境门控**：`nonCampus`/`ambiguous`/`unknown`、Provider 关闭或会话未知时，凭据读取和认证请求必须为 0；单时刻最多 1 个认证操作，不修改 DNS/路由/VPN，不需管理员权限。
- **验证标注**：Teaching SRun 在离线/合成夹具通过后仍标注 `PENDING_CAMPUS_VALIDATION`，不把本地模拟等价于真实教学区实测。
- **Git 与发布**：仅在主目录开发，禁止另克隆临时目录直推；不把 `libszu_core.a` 等可重建二进制混入无关提交；公开仓推送/发布前核对 `origin/main` 与测试，打包安装清理遵循 `$mac-app-release`。
