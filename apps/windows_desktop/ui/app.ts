type ProviderId = "dorm" | "teaching";
type NetworkContext = ProviderId | "ambiguous" | "nonCampus" | "unknown";
interface Provider {
  enabled: boolean;
  state: string;
  account: string;
  onlineDeviceCount: number | null;
  onlineDeviceLimit: number | null;
}
interface DesktopState {
  version: string;
  networkContext: NetworkContext;
  paused: boolean;
  pauseDescription: string;
  updatedAt: string;
  busy: boolean;
  refreshing: boolean;
  startupEnabled: boolean;
  credentialAvailable: boolean;
  credentialLabel: string;
  providers: Record<ProviderId, Provider>;
  logs: string[];
  error: string | null;
}
interface ActionResult {
  success: boolean;
  message: string;
  code: string | null;
}
type BridgeArgs = Record<string, string | boolean>;
type ActionCommand = "refresh" | "login" | "pause" | "resume" | "openConfig" | "openLog"
  | "report" | "resetPause" | "logout" | "forceLogin" | "setProvider" | "setAccount"
  | "setPassword" | "setStartup";
interface DesktopBridge {
  postMessage(message: { id: number; command: string; args: BridgeArgs }): void;
  addEventListener(type: "message", listener: (event: MessageEvent) => void): void;
}
const bridge = (window as Window & { chrome?: { webview?: DesktopBridge } }).chrome?.webview;
const pending = new Map<number, {
  resolve: (value: unknown) => void;
  reject: (reason: Error) => void;
  timer: number;
}>();
let requestId = 0;
bridge?.addEventListener("message", ({ data }) => {
  if (!data || !Number.isSafeInteger(data.id)) return;
  const entry = pending.get(data.id);
  if (!entry) return;
  pending.delete(data.id);
  window.clearTimeout(entry.timer);
  if (data.ok === true) entry.resolve(data.value);
  else entry.reject(new Error(typeof data.error === "string" ? data.error : "桌面服务返回了无效结果。"));
});

function request<T>(command: string, args: BridgeArgs = {}): Promise<T> {
  return new Promise((resolve, reject) => {
    if (!bridge) {
      reject(new Error("无法连接桌面服务，请从 SZUNET Windows 客户端打开。"));
      return;
    }
    const id = ++requestId;
    const timer = window.setTimeout(() => {
      pending.delete(id);
      reject(new Error("桌面服务未及时回应，请刷新状态确认结果。"));
    }, command === "state" ? 8000 : 150000);
    pending.set(id, { resolve: (value) => resolve(value as T), reject, timer });
    try {
      bridge.postMessage({ id, command, args });
    } catch (error) {
      pending.delete(id);
      window.clearTimeout(timer);
      reject(error);
    }
  });
}

function element<T extends HTMLElement = HTMLElement>(id: string): T {
  const node = document.getElementById(id);
  if (!node) throw new Error("找不到界面元素 " + id);
  return node as T;
}

const names: Record<ProviderId, string> = { dorm: "宿舍区", teaching: "教学区" };
const networkNames: Record<NetworkContext, string> = {
  dorm: "宿舍区网络", teaching: "教学区网络", ambiguous: "校区网络待确认",
  nonCampus: "非校园网络", unknown: "网络环境未知",
};
const sessionNames: Record<string, string> = {
  online: "在线", offline: "离线", unknown: "待确认", blocked: "受限", disabled: "已关闭",
  otherSession: "在线记录与本机不匹配",
};
const providerIds: ProviderId[] = ["dorm", "teaching"];
const commandButtons: HTMLButtonElement[] = [];
const cards = new Map<ProviderId, HTMLElement>();
let state: DesktopState | undefined;
let sending = false;
let connected = false;
let handshakeSent = false;

function onAction(id: string, handler: () => void): HTMLButtonElement {
  const button = element<HTMLButtonElement>(id);
  commandButtons.push(button);
  button.addEventListener("click", handler);
  return button;
}

function buildProvider(provider: ProviderId): void {
  const fragment = element<HTMLTemplateElement>("provider-card").content.cloneNode(true) as DocumentFragment;
  const card = fragment.querySelector<HTMLElement>(".provider")!;
  const name = names[provider];
  card.dataset.provider = provider;
  card.querySelector("h3")!.textContent = name;
  card.querySelector("use")!.setAttribute("href", "#i-" + provider);
  const buttons = [[".provider-switch", "enabled", "启用"], [".account-button", "account", "设置账号"],
    [".password-button", "password", "设置密码"]];
  for (const [selector, suffix, label] of buttons) {
    const button = card.querySelector<HTMLButtonElement>(selector)!;
    button.id = provider + "-" + suffix;
    button.setAttribute("aria-label", name + label);
  }
  card.querySelector<HTMLElement>(".devices-row")!.hidden = provider !== "dorm";
  element("providers").append(fragment);
  cards.set(provider, card);
  onAction(provider + "-enabled", () => {
    if (state) void act("setProvider", { provider, enabled: !state.providers[provider].enabled }, "切换" + name);
  });
  onAction(provider + "-account", () => openEditor({ kind: "account", provider }));
  onAction(provider + "-password", () => openEditor({ kind: "password", provider }));
}

function selectTab(tab: "overview" | "diagnostics", focus = false): void {
  for (const id of ["overview", "diagnostics"]) {
    const selected = tab === id;
    const button = element("tab-" + id);
    button.setAttribute("aria-selected", String(selected));
    button.tabIndex = selected ? 0 : -1;
    element(id).hidden = !selected;
    if (selected && focus) button.focus();
  }
}
for (const tab of ["overview", "diagnostics"] as const) {
  const button = element("tab-" + tab);
  button.addEventListener("click", () => selectTab(tab));
  button.addEventListener("keydown", (event) => {
    let next: "overview" | "diagnostics";
    if (event.key === "Home") next = "overview";
    else if (event.key === "End") next = "diagnostics";
    else if (event.key === "ArrowLeft" || event.key === "ArrowRight") next = tab === "overview" ? "diagnostics" : "overview";
    else return;
    event.preventDefault();
    selectTab(next, true);
  });
}

function setMessage(id: string, message: string): void {
  const target = element(id);
  if (target.textContent !== message) target.textContent = message;
  target.hidden = !message;
}
function notice(message: string, error = false): void {
  element("notice").dataset.error = String(error);
  setMessage("notice", message);
}
function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : "桌面服务暂时无法响应。";
}
function updateControls(): void {
  const unavailable = !state || !connected || sending || state.busy;
  for (const button of commandButtons) button.disabled = unavailable;
  if (!state) return;
  element<HTMLButtonElement>("refresh").disabled = unavailable || state.refreshing;
  for (const provider of providerIds) {
    const button = element<HTMLButtonElement>(provider + "-password");
    button.disabled = unavailable || !state.credentialAvailable;
    button.title = state.credentialAvailable ? "" : state.credentialLabel || "凭据存储不可用";
  }
}
function setSwitch(button: HTMLElement, enabled: boolean): void {
  button.setAttribute("aria-checked", String(enabled));
  button.querySelector(".switch-label")!.textContent = enabled ? "已开启" : "已关闭";
}
function render(next: DesktopState): void {
  const network = networkNames[next.networkContext] || networkNames.unknown;
  element("network").textContent = network;
  const recovery = element("recovery");
  let label = "自动恢复已开启";
  let tone = "active";
  if (next.paused) {
    label = "自动恢复" + (next.pauseDescription || "已暂停");
    tone = "paused";
  } else if (next.networkContext === "nonCampus" || next.networkContext === "ambiguous" || next.networkContext === "unknown") {
    label = "自动恢复待命";
    tone = "waiting";
  } else if (!next.providers[next.networkContext].enabled) {
    label = "当前校区已关闭自动恢复";
    tone = "waiting";
  }
  recovery.textContent = label;
  recovery.parentElement!.dataset.tone = tone;
  element("pause").textContent = next.paused ? "继续自动恢复" : "暂停自动恢复";
  const updated = element("updated");
  const stamp = next.updatedAt.replace("T", " ");
  updated.title = stamp;
  updated.textContent = next.refreshing ? "正在刷新…" : next.busy ? "操作执行中…" :
    stamp ? "更新于 " + (stamp.match(/ (\d{2}:\d{2}:\d{2})$/)?.[1] || stamp) : "尚未更新";
  element("version").textContent = next.version ? "v" + next.version.replace(/^v/i, "") : "";
  for (const provider of providerIds) {
    const item = next.providers[provider];
    const card = cards.get(provider)!;
    setSwitch(element(provider + "-enabled"), item.enabled);
    card.querySelector(".account-value")!.textContent = item.account || "未设置";
    card.querySelector(".session-value")!.textContent = item.enabled ? sessionNames[item.state] || "待确认" : "已关闭";
    if (provider === "dorm") {
      card.querySelector(".devices-value")!.textContent = item.onlineDeviceCount == null ? "未知" :
        item.onlineDeviceLimit == null ? String(item.onlineDeviceCount) : item.onlineDeviceCount + " / " + item.onlineDeviceLimit;
    }
  }
  setSwitch(element("startup"), next.startupEnabled);
  const logs = element("logs");
  const output = next.logs.join("\n") || "暂无运行记录";
  if (logs.textContent !== output) {
    const atEnd = logs.scrollHeight - logs.scrollTop - logs.clientHeight <= 3;
    logs.textContent = output;
    if (atEnd) logs.scrollTop = logs.scrollHeight;
  }
  element("credential").textContent = "凭据存储 · " + (next.credentialLabel || (next.credentialAvailable ? "可用" : "不可用"));
  setMessage("connection-error", next.error || "");
  state = next;
  connected = true;
  updateControls();
}

// A hidden WebView can execute JavaScript and receive state without painting a
// client area. Wait for layout and an actual hit-testable tab before reporting ready.
function acknowledgePaint(): void {
  if (handshakeSent || document.hidden) return;
  handshakeSent = true;
  requestAnimationFrame(() => requestAnimationFrame(() => {
    const tab = document.querySelector<HTMLButtonElement>('[role="tab"][aria-selected="true"]')!;
    const bounds = tab.getBoundingClientRect();
    const hit = document.elementFromPoint(bounds.left + bounds.width / 2, bounds.top + bounds.height / 2);
    if (document.hidden || bounds.width <= 0 || bounds.height <= 0 || !hit || !tab.contains(hit)) {
      handshakeSent = false;
      return;
    }
    void request("ready", {
      painted: true,
      overview: cards.size === 2 && element("overview").contains(element("login")),
      diagnostics: element("diagnostics").contains(element("logs")),
    }).catch((error) => { handshakeSent = false; notice(errorMessage(error), true); });
  }));
}

let stateRequest: Promise<void> | null = null;
function readState(): Promise<void> {
  if (stateRequest) return stateRequest;
  stateRequest = (async () => {
    try {
      render(await request<DesktopState>("state"));
      acknowledgePaint();
    } catch (error) {
      connected = false;
      setMessage("connection-error", errorMessage(error));
      element("updated").textContent = state ? "状态更新中断" : "状态不可用";
      if (!state) {
        element("network").textContent = "无法读取网络状态";
        element("recovery").textContent = "自动恢复状态未知";
        element("logs").textContent = "无法读取运行记录";
        element("credential").textContent = "无法读取凭据存储状态";
      }
      updateControls();
    } finally {
      stateRequest = null;
    }
  })();
  return stateRequest;
}

async function act(command: ActionCommand, args: BridgeArgs, label: string): Promise<void> {
  if (!connected || !state || sending || state.busy) return;
  sending = true;
  updateControls();
  notice("正在" + label + "…");
  let offerSwitch = false;
  try {
    const response = request<ActionResult>(command, args);
    if (command === "setPassword") delete args.password;
    const result = await response;
    notice(result.message || (result.success ? label + "完成。" : label + "失败。"), !result.success);
    offerSwitch = command === "login" && result.success === false && result.code === "AUTH_DEVICE_LIMIT";
  } catch (error) {
    notice(errorMessage(error), true);
  } finally {
    // A poll already in flight may describe the state before this action.
    if (stateRequest) await stateRequest;
    await readState();
    sending = false;
    updateControls();
  }
  if (offerSwitch && connected && !state.busy) openEditor({ kind: "forceLogin" });
}

type EditorMode = { kind: "account" | "password"; provider: ProviderId } | { kind: "logout" | "forceLogin" };
const editor = element<HTMLDialogElement>("editor");
const form = element<HTMLFormElement>("editor-form");
const accountInput = element<HTMLInputElement>("account-input");
const passwordInput = element<HTMLInputElement>("password-input");
const passwordRepeat = element<HTMLInputElement>("password-repeat");
let mode: EditorMode | null = null;

function clearEditor(): void {
  form.reset();
  mode = null;
  setMessage("validation", "");
}
function closeEditor(): void {
  clearEditor();
  editor.close();
}
function openEditor(next: EditorMode): void {
  if (!connected || !state || sending || state.busy || editor.open) return;
  clearEditor();
  mode = next;
  const account = next.kind === "account";
  const password = next.kind === "password";
  element("account-field").hidden = !account;
  element("password-fields").hidden = !password;
  if ("provider" in next) {
    const name = names[next.provider];
    const masked = state.providers[next.provider].account;
    element("dialog-title").textContent = "设置" + name + (account ? "账号" : "密码");
    element("dialog-description").textContent = account
      ? "当前账号 · " + (masked || "未设置")
      : "为" + name + "账号 " + (masked || "（未设置）") + " 保存密码。";
    element("confirm").textContent = "保存";
  } else if (next.kind === "logout") {
    element("dialog-title").textContent = "退出校园网账号？";
    element("dialog-description").textContent = "退出后将暂停自动恢复，直到你手动恢复。";
    element("confirm").textContent = "退出账号";
  } else {
    element("dialog-title").textContent = "切换到本机登录？";
    element("dialog-description").textContent = "账号的在线设备已达上限。继续后，服务端将选择一台已在线的设备下线。";
    element("confirm").textContent = "确认切换";
  }
  editor.showModal();
  (account ? accountInput : password ? passwordInput : element("cancel")).focus();
}
element("cancel").addEventListener("click", closeEditor);
editor.addEventListener("cancel", (event) => {
  event.preventDefault();
  closeEditor();
});
form.addEventListener("submit", (event) => {
  event.preventDefault();
  if (!mode) return;
  if (!connected || !state || sending || state.busy) {
    closeEditor();
    notice("当前无法执行该操作，请检查状态后重试。", true);
    return;
  }
  if (mode.kind === "account") {
    const account = accountInput.value.trim();
    if (!account) { setMessage("validation", "请输入账号。"); accountInput.focus(); return; }
    const provider = mode.provider;
    closeEditor();
    void act("setAccount", { provider, account }, "保存账号");
  } else if (mode.kind === "password") {
    const provider = mode.provider;
    if (!state.credentialAvailable) {
      closeEditor();
      notice(state.credentialLabel || "凭据存储不可用。", true);
      return;
    }
    if (!passwordInput.value) { setMessage("validation", "请输入新密码。"); passwordInput.focus(); return; }
    if (passwordInput.value !== passwordRepeat.value) {
      setMessage("validation", "两次输入的密码不一致，请重新确认。");
      passwordRepeat.value = "";
      passwordRepeat.focus();
      return;
    }
    // postMessage copies its input synchronously. Release input fields before waiting on the host.
    const password = passwordInput.value;
    closeEditor();
    void act("setPassword", { provider, password }, "保存密码");
  } else {
    const command = mode.kind;
    closeEditor();
    void act(command, { confirmed: true }, command === "logout" ? "退出账号" : "切换到本机");
  }
});

for (const provider of providerIds) buildProvider(provider);
onAction("refresh", () => void act("refresh", {}, "刷新状态"));
onAction("login", () => void act("login", {}, "登录"));
onAction("logout", () => openEditor({ kind: "logout" }));
onAction("pause", () => {
  if (state) void act(state.paused ? "resume" : "pause", {}, state.paused ? "继续自动恢复" : "暂停自动恢复");
});
onAction("startup", () => {
  if (state) void act("setStartup", { enabled: !state.startupEnabled }, "设置开机自启");
});
onAction("open-config", () => void act("openConfig", {}, "打开配置"));
onAction("open-log", () => void act("openLog", {}, "打开日志"));
onAction("report", () => void act("report", {}, "生成诊断报告"));
onAction("reset-pause", () => void act("resetPause", {}, "重置暂停"));

function pollWhenVisible(): void {
  if (!document.hidden && !sending && bridge) void readState();
}
document.addEventListener("visibilitychange", pollWhenVisible);
window.setInterval(pollWhenVisible, 1000);
void readState();
