// SZUNET iPad prototype — import this file into Scriptable.
// Configure in Scriptable; run from Shortcuts with {ssid, ip} network details.
// No credentials belong in this file or in shortcut parameters.

const SZUDorm = (() => {
  const root = "http://172.30.255.42";
  const paths = {
    status: root + "/drcom/chkstatus",
    list: root + ":801/eportal/portal/online_list",
    login: root + ":801/eportal/portal/login",
  };
  const key = "szunet.ipad.dorm.v1";
  const loginWindowMs = 60_000;
  const messages = {
    network: "未确认宿舍 Wi-Fi 和本机 IPv4，已停止。",
    setup: "请先在 Scriptable 中运行本脚本并设置账号。",
    unknown: "校园网状态未能确认，未继续登录。",
    other: "当前会话属于其他账号，未更换登录。",
    online: "当前设备已登录校园网。",
    limit: "在线设备数量已达上限，未替换其他设备。",
    failed: "认证未成功，请在官方页面检查账号或密码。",
    unverified: "已尝试登录，但尚未确认当前设备在线。请稍后手动检查。",
    success: "已确认当前设备登录校园网。",
    transport: "校园网请求未完成；请检查网络与本地网络权限。",
    ready: "登录前检查通过，本次诊断没有提交登录请求。若手动登录仍失败，需要检查认证响应；若手动登录成功而自动化失败，需要检查自动化触发。",
    cooldown: "近期已尝试登录，本次跳过重复认证；稍后再检查。",
  };
  const result = (code, detail = "") => ({code, message: messages[code], detail});
  const text = value => typeof value === "string" ? value.trim() : "";
  const account = value => text(value).replace(/^,1,/, "");
  function ip(value) {
    if (typeof value !== "string" || !/^(\d{1,3}\.){3}\d{1,3}$/.test(value)) return "";
    const parts = value.split(".").map(Number);
    if (parts.some(n => n > 255)) return "";
    return parts.join(".");
  }
  function campusIP(value) {
    const valueIP = ip(value), p = valueIP.split(".").map(Number);
    return valueIP && p[0] === 172 && p[1] >= 16 && p[1] <= 31 ? valueIP : "";
  }
  function parse(body) {
    const value = body.trim();
    const match = value.match(/^[\w.$]+\(([\s\S]*)\)\s*;?$/);
    const decoded = JSON.parse(match ? match[1] : value);
    if (!decoded || typeof decoded !== "object" || Array.isArray(decoded)) throw new Error("shape");
    return decoded;
  }
  function flag(value) {
    if ([true, 1, "1", "true", "online"].includes(value)) return true;
    if ([false, 0, "0", "false", "offline"].includes(value)) return false;
    return null;
  }
  function status(value) {
    return {
      online: flag(value.result),
      account: account(value.uid || value.user_account || value.account),
      ip: ip(value.v46ip || value.ss5 || value.v4ip || value.olip),
    };
  }
  function devices(value, username, sourceIP) {
    if (!Array.isArray(value.list)) return null;
    const identities = new Set(), macIPs = new Set(), fallbackIPs = [];
    let exact = false;
    for (const row of value.list) {
      if (!row || typeof row !== "object") return null;
      const owner = account(row.user_account || row.username);
      if (!owner) return null;
      if (owner !== username) continue;
      const address = ip(row.online_ip);
      if (address === sourceIP) exact = true;
      const mac = text(row.online_mac).replace(/[:-]/g, "").toLowerCase();
      if (/^[0-9a-f]{12}$/.test(mac) && !["000000000000", "111111111111"].includes(mac)) {
        identities.add("mac:" + mac);
        if (address) macIPs.add(address);
      } else if (address && address !== "0.0.0.0") {
        fallbackIPs.push(address);
      } else return null;
    }
    for (const address of fallbackIPs) if (!macIPs.has(address)) identities.add("ip:" + address);
    return {count: identities.size, exact};
  }
  function claimLoginWindow(files, now = Date.now()) {
    const directory = files.libraryDirectory();
    const marker = String(now) + "-" + Math.random().toString(36).slice(2);
    const pending = files.joinPath(directory, "szunet-ipad-auth-pending-" + marker);
    // copy() fails when its destination already exists. Claim the current and
    // next minute so two runs across a minute boundary still share a slot.
    // Keep the small, credential-free markers: they also pace Wi-Fi flapping.
    files.writeString(pending, marker);
    try {
      const slot = Math.floor(now / loginWindowMs);
      for (const number of [slot, slot + 1]) {
        const destination = files.joinPath(directory, "szunet-ipad-auth-slot-" + number);
        try { files.copy(pending, destination); }
        catch (error) {
          if (files.fileExists(destination)) return false;
          throw error;
        }
        if (files.readString(destination) !== marker) return false;
      }
      return true;
    } finally {
      try { files.remove(pending); } catch (_) { /* A stale temporary marker cannot authorize login. */ }
    }
  }
  async function run(input, io, diagnostic = false) {
    // The shortcut supplies current values, never a hard-coded SSID/IP pair.
    if (!input || typeof input !== "object" || Array.isArray(input)) return result("network", "INPUT_NOT_DICTIONARY：未收到网络参数词典。");
    if (!text(input.ssid)) return result("network", "SSID_MISSING：未取得 Wi-Fi 名称，请检查快捷指令的网络名称动作和权限。");
    if (text(input.ssid) !== "SZU_CTC&CMCC") return result("network", "SSID_MISMATCH：当前 Wi-Fi 名称与默认宿舍网名称不同。");
    if (!campusIP(input.ip)) return result("network", "LOCAL_IP_INVALID：没有取得有效的本地校园 IPv4，或还未分配地址。");
    const sourceIP = campusIP(input.ip);
    let attempted = false;
    let stage = "首次状态查询";
    try {
      const before = status(await io.get("status", {callback: "dr1002"}));
      if (!before.ip) return result("unknown", "PORTAL_IP_MISSING：状态接口未返回有效的设备 IPv4。");
      if (before.ip !== sourceIP) return result("unknown", "PORTAL_IP_MISMATCH：服务器看到的 IP 与快捷指令取得的本机 IP 不同。");
      if (before.online === null) return result("unknown", "PORTAL_STATE_UNKNOWN：无法识别服务器的在线状态字段。");
      stage = "读取本机保存的账号";
      const credentials = io.credentials();
      if (!credentials || !account(credentials.username) || !credentials.password) return result("setup");
      const username = account(credentials.username);
      if (before.online) return result(before.account === username ? "online" : "other");
      stage = "查询在线设备清单";
      let list = null;
      try { list = devices(await io.get("list", {callback: "dr9999"}), username, sourceIP); }
      catch (_) { /* Offline portals may not expose the account-wide list. */ }
      if (list && list.exact) return result("unknown", "SESSION_CONFLICT：状态显示离线，但设备清单仍包含当前设备。");
      if (list && list.count >= 3) return result("limit");
      // Re-read the source identity just before authentication. Scriptable cannot
      // bind a socket to Wi-Fi: this is a prototype, not desktop route parity.
      stage = "登录前再次查询状态";
      const latest = status(await io.get("status", {callback: "dr1002"}));
      if (latest.ip !== sourceIP || latest.online !== false) return result("unknown", "STATE_CHANGED：两次检查的网络身份或会话状态发生变化。");
      // Match desktop definitive-offline recovery: an unavailable device count
      // stays unknown, but cannot make normal login impossible while logged out.
      // Known limits still block. Never send a device-replacement request.
      if (diagnostic) return result("ready", list
        ? "PRECHECK_PASSED：已到达登录前最后一步；诊断在此停止。"
        : "DEVICE_COUNT_UNAVAILABLE：两次确认本机离线，设备数量不可读；可尝试一次普通登录，诊断在此停止。");
      stage = "限制重复认证";
      if (typeof io.claimLogin !== "function") return result("unknown", "AUTH_GATE_UNAVAILABLE：无法确认重复登录门控。");
      try {
        if (!io.claimLogin()) return result("cooldown");
      } catch (_) {
        return result("unknown", "AUTH_GATE_UNAVAILABLE：无法保存登录占用位，本次没有认证。");
      }
      stage = "提交登录请求";
      attempted = true;
      const ack = await io.get("login", {
        callback: "dr1003", login_method: "1", user_account: ",1," + username,
        user_password: credentials.password, wlan_user_ip: sourceIP,
      });
      if (flag(ack.result) === false) return result("failed");
      stage = "登录后查询状态";
      const after = status(await io.get("status", {callback: "dr1002"}));
      return result(after.online === true && after.account === username && after.ip === sourceIP
        ? "success" : "unverified");
    } catch (error) {
      // Never expose transport errors: they can contain the credential URL.
      const safeCodes = ["HTTP_STATUS", "RESPONSE_URL", "RESPONSE_FORMAT"];
      const reason = error && safeCodes.includes(error.safeCode) ? error.safeCode : "REQUEST_OR_PERMISSION";
      return result(attempted ? "unverified" : "transport", stage + " / " + reason);
    }
  }
  function transport(RequestType) {
    return async (operation, query) => {
      if (!Object.prototype.hasOwnProperty.call(paths, operation)) throw new Error("endpoint");
      const url = paths[operation] + "?" + Object.entries(query)
        .map(([name, value]) => encodeURIComponent(name) + "=" + encodeURIComponent(value)).join("&");
      const request = new RequestType(url);
      request.method = "GET";
      request.timeoutInterval = 5;
      request.headers = {Referer: root + "/", "Cache-Control": "no-cache"};
      request.onRedirect = () => null;
      const body = await request.loadString();
      if (!request.response || request.response.statusCode !== 200) {
        throw Object.assign(new Error("transport"), {safeCode: "HTTP_STATUS"});
      }
      if (request.response.url !== url) throw Object.assign(new Error("transport"), {safeCode: "RESPONSE_URL"});
      try { return parse(body); }
      catch (_) { throw Object.assign(new Error("format"), {safeCode: "RESPONSE_FORMAT"}); }
    };
  }
  async function main(inline = false) {
    let shortcutOutput;
    if (config.runsInApp && !args.shortcutParameter) {
      const menu = new Alert();
      menu.title = "深大宿舍网 · iPad";
      menu.message = "设置完成后，请从快捷指令运行登录。账号保存在 Scriptable 钥匙串中。";
      menu.addAction("设置账号");
      menu.addDestructiveAction("删除保存的账号");
      menu.addCancelAction("取消");
      const choice = await menu.presentSheet();
      if (choice === 1 && Keychain.contains(key)) Keychain.remove(key);
      if (choice === 0) {
        const form = new Alert();
        form.title = "设置宿舍网账号";
        form.message = "只在你自己的 iPad 输入。此步骤仅保存，不发送登录请求。";
        form.addTextField("校园卡号");
        form.addSecureTextField("校园网密码");
        form.addAction("保存");
        form.addCancelAction("取消");
        if (await form.presentAlert() === 0) {
          const username = account(form.textFieldValue(0));
          const password = form.textFieldValue(1);
          const notice = new Alert();
          if (username && password) {
            Keychain.set(key, JSON.stringify({username, password}));
            notice.message = "账号已保存。请按安装说明创建快捷指令；本次没有发送登录请求。";
          } else {
            notice.message = "账号和密码都需要填写，本次未保存。";
          }
          notice.addAction("好");
          await notice.presentAlert();
        }
      }
    } else {
      const diagnostic = args.shortcutParameter && args.shortcutParameter.diagnostic === "1";
      const output = await run(args.shortcutParameter, {
        get: transport(Request),
        credentials: () => Keychain.contains(key) ? JSON.parse(Keychain.get(key)) : null,
        claimLogin: () => claimLoginWindow(FileManager.local()),
      }, diagnostic);
      shortcutOutput = diagnostic
        ? "深大宿舍网诊断 v2\n" + output.code + "\n" + output.message + "\n" + output.detail
          + "\n本次未提交密码、未登录或退出。"
        : output;
    }
    // Run Inline Script consumes the async function's return value. Calling
    // Script.complete() here can finish its extension before Shortcuts receives it.
    if (!inline) {
      if (shortcutOutput !== undefined) Script.setShortcutOutput(shortcutOutput);
      Script.complete();
    }
    return shortcutOutput;
  }
  return {run, parse, devices, claimLoginWindow, transport, main};
})();

// Node imports only the pure protocol functions; no requests occur on import.
if (typeof Script === "undefined") module.exports = SZUDorm;
else await SZUDorm.main();
