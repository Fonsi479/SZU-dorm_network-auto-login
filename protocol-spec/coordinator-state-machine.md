# CampusNetworkCoordinator 状态机

## 状态

```text
idle
probing(generation)
ambiguous
nonCampus
supported(provider)
checkingSession(provider)
online(provider)
offline(provider)
authorizingCredentialUse(provider)
loggingIn(provider)
backingOff(provider, until)
paused
cancelled
fatal(provider, error)
```

## 事件

- appStarted / networkChanged / wake / manualCheck
- autoToggleChanged / providerToggleChanged / pause / resume
- manualLogin / logout
- probeSucceeded / probeFailed
- statusOnline / statusOffline / statusUnknown
- loginSucceeded / loginFailed / cancelled
- generationChanged

## 选择算法

1. 创建新的 `networkGeneration`，取消旧 generation 全部任务。
2. 运行无凭据探测。
3. 分别询问 Provider 的 `supports()`，不并发发送认证请求。
4. 选择结果：
   - 0 个支持：`nonCampus` 或 `ambiguous`；
   - 1 个 verified 支持：进入该 Provider；
   - 2 个支持或证据冲突：`ambiguous`，停止；
   - probable/unknown：仅显示诊断，不自动登录。
5. Provider 开关关闭则不认证。
6. 通常只有明确 `offline` 才能进入凭据授权。Dorm 自动恢复另有一个收窄例外：
   桌面端直连外网失败且门户列表能确认缺少本机精确记录，账号无冲突。
7. 登录后再次状态核验，ACK 不是最终结果。

## 四种开关组合

| Dorm | Teaching | 行为 |
|---|---|---|
| 关 | 关 | 仅无凭据诊断；手动登录也提示先启用 Provider |
| 开 | 关 | 只允许 Dorm；Teaching 证据出现时不尝试 Dorm |
| 关 | 开 | 只允许 Teaching；Dorm 证据出现时不尝试 Teaching |
| 开 | 开 | 识别并只选唯一 Provider；不明确则停止 |

## 退避

- 每个 Provider 独立失败计数：2/5/10/15 分钟封顶，并加 0–15% 抖动。
- 网络 generation 变化保留失败退避、普通认证间隔和凭据或账号类 fatal 状态，清除上个网络未使用的提前重试机会。
- 每次进入凭据授权后，默认至少间隔 120 秒才再次自动认证。macOS 和 Windows 宿舍区常规定时或事件触发的自动登录经门户确认账号和本机地址匹配后，同一网络上若再次明确离线，满 30 秒可在下一次探测时提前重试一次。提前重试也会重新计时 120 秒，关闭优先重连后不能连续触发。手动登录、退出、会话不明或仅外网探测失败均不会获得这次机会。
- macOS 和 Windows 默认优先重连。每次提前重试成功且重新核对通过后，都能在上述条件下再次提前重试。macOS 按本机已保存的开关执行。启用优先重连时，桌面界面手动退出会先暂停自动登录。iPad 每次触发至多认证一次。
- 网络变化或系统唤醒后，macOS 和 Windows 先等待 10 秒，让网络稳定，再自动认证。等待期间只做无凭据探测。
- 登录冷却、失败退避和 fatal 熔断只由共享核心执行。桌面宿主按固定间隔检查，不另加退避。一次确认在线的检查会清除之前的失败计数。
- Dorm 会话在线或不明时才探测直连外网。只有全部测试站点失败才算出口不可用。部分站点可达时不判定掉线，不读取凭据，也不重新登录。
- 登录请求超时或返回 5xx 时，先复查门户会话。确认本机已在线则按成功处理，不重复提交。
- 密码错误、账号不存在、欠费、产品无效：不自动重试。
- Dorm 手动登录与自动恢复均依据本机会话。设备数只用于桌面状态展示，满额和未知均可尝试普通认证。门户拒绝登录时不立即重试，不主动注销或解绑其他设备。
- DNS/超时/临时 5xx 可重试；TLS/证书错误视为 fatal，禁止降级。

## 并发不变量

- 全局最多一个认证操作。
- 同一 generation 只允许一个状态查询链。
- Provider 内不能产生未托管后台循环。
- UI 退出时取消所有 Task/线程并等待有限清理时间。
