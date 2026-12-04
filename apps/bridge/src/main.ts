#!/usr/bin/env node
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { existsSync, readFileSync, statSync } from "node:fs";
import type { Server } from "node:http";
import { homedir, hostname } from "node:os";
import { dirname, join, resolve } from "node:path";
import { toHex, type KeyPair, type Noise } from "@craftstead/crypto";
import { loadNoiseNode } from "@craftstead/crypto/node";
import type { DevtoolsCapability, DevtoolsCapabilityName, DevtoolsStatus } from "@craftstead/protocol";
import { SessionAdapters } from "./adapters/index.js";
import {
  ADMIN_HOST,
  ensureAdminToken,
  isPreviewDeployment,
  readAdminPortFile,
  resolveAdminPort,
  startAdminServer,
  writeAdminPortFile,
  type AdminActions,
  type AdminDevice,
  type AdminMessage,
} from "./admin.js";
import { Devtools, isDevtoolsCapability } from "./devtools.js";
import {
  SESSIOND_ALREADY_RUNNING,
  startSessiondServer,
  type SessiondServer,
} from "./hosted/sessiond/server.js";
import { SessionNotifier } from "./notify.js";
import { Pusher } from "./push.js";
import {
  RelayApi,
  RelayClient,
  RelayError,
  type RelayHandlers,
} from "./relay-client.js";
import { DeviceSession, PairingSession, type ChannelSession } from "./sessions.js";
import { defaultStateDir, Store } from "./store.js";
import { UploadStore } from "./uploads.js";
import { BRIDGE_VERSION } from "./version.js";

const VERSION = BRIDGE_VERSION;
const DEVICE_TTL_OPTIONS: Record<string, number | null> = {
  manual: null,
  "1h": 3600,
  "24h": 86400,
  "7d": 7 * 86400,
  "30d": 30 * 86400,
};

function usage(): void {
  console.log(`agent-bridge ${VERSION}

用法:
  agent-bridge init --relay <url> [--web <url>] [--name <name>]
  agent-bridge invite [--ttl 300]
  agent-bridge serve
  agent-bridge devices [ttl <manual|1h|24h|7d|30d>]   (默认 30d)
  agent-bridge revoke <deviceId>
  agent-bridge devtools [files|terminal] [on|off|status] [--ttl 3600]
  agent-bridge port [<端口>]   (管理接口端口；preview 默认 47826，生产默认 47825)
  agent-bridge status
  agent-bridge info

状态目录: ${defaultStateDir()} (可用 AGENT_BRIDGE_HOME 覆盖)`);
}

function flag(args: string[], name: string): string | undefined {
  const index = args.indexOf(`--${name}`);
  if (index === -1) return undefined;
  return args[index + 1];
}

function normalizeUrl(value: string): string {
  const url = new URL(value);
  // 中继承载设备凭据和消息，必须走加密通道；本地回环保留 http 方便开发。
  if (url.protocol !== "https:" && !isLoopbackHost(url.hostname)) {
    throw new Error(`relay 地址必须是 https（本地回环地址除外）：${value}`);
  }
  url.pathname = url.pathname.replace(/\/+$/, "");
  url.search = "";
  url.hash = "";
  return url.toString().replace(/\/$/, "");
}

function isLoopbackHost(hostname: string): boolean {
  const name = hostname.replace(/^\[|\]$/g, "").toLowerCase();
  return name === "localhost" || name === "127.0.0.1" || name === "::1";
}

function requireConfig(store: Store): {
  relayUrl: string;
  roomId: string;
  bridgeToken: string;
  webUrl: string;
  hostName: string;
  identity: KeyPair;
} {
  const relayUrl = store.meta("relay_url");
  const roomId = store.meta("room_id");
  const bridgeToken = store.meta("bridge_token");
  const privateKey = store.meta("identity_private");
  const publicKey = store.meta("identity_public");
  if (!relayUrl || !roomId || !bridgeToken || !privateKey || !publicKey) {
    throw new Error("尚未初始化，先运行 agent-bridge init");
  }
  return {
    relayUrl,
    roomId,
    bridgeToken,
    webUrl: store.meta("web_url") ?? relayUrl,
    hostName: store.hostName(),
    identity: {
      privateKey: Uint8Array.from(Buffer.from(privateKey, "base64")),
      publicKey: Uint8Array.from(Buffer.from(publicKey, "base64")),
    },
  };
}

function inviteUrl(webUrl: string, relayUrl: string, roomId: string, inviteToken: string): string {
  const params = new URLSearchParams({ relay: relayUrl, room: roomId, invite: inviteToken });
  return `${webUrl.replace(/\/+$/, "")}/#/pair?${params.toString()}`;
}

async function commandInit(args: string[]): Promise<void> {
  const relayArg = flag(args, "relay");
  if (!relayArg) throw new Error("init 需要 --relay <url>");
  const relayUrl = normalizeUrl(relayArg);
  const webUrl = normalizeUrl(flag(args, "web") ?? relayUrl);
  const hostName = flag(args, "name") ?? hostname();
  const store = new Store();
  try {
    if (store.meta("bridge_token")) throw new Error("已经初始化过；如需换房间请先备份并删除状态目录");

    const health = await fetch(new URL("/v1/health", relayUrl));
    if (!health.ok) throw new Error(`中继不可用：HTTP ${health.status}`);

    // 房间号与凭据都在本机生成：中继只转发，首个用这份凭据连上来的 bridge 认领该房间。
    const roomId = randomUUID();
    const bridgeToken = randomBytes(32).toString("base64url");
    const noise = await loadNoiseNode();
    const identity = noise.generateKeyPair();

    store.setMeta("relay_url", relayUrl);
    store.setMeta("web_url", webUrl);
    store.setMeta("room_id", roomId);
    store.setMeta("bridge_token", bridgeToken);
    store.setMeta("host_name", hostName);
    store.setMeta("identity_private", Buffer.from(identity.privateKey).toString("base64"));
    store.setMeta("identity_public", Buffer.from(identity.publicKey).toString("base64"));
    store.setMeta("bridge_version", VERSION);

    console.log(`已初始化，房间 ${roomId}`);
    console.log(`公钥 ${toHex(identity.publicKey)}`);
    console.log("下一步：agent-bridge serve（保持常驻），再运行 agent-bridge invite 生成配对链接");
  } finally {
    store.close();
  }
}

/** The token is minted here and never sent to the relay: only its hash leaves this process. */
async function mintInvite(
  api: RelayApi,
  store: Store,
  config: { webUrl: string; relayUrl: string; roomId: string },
  ttlSeconds: number,
): Promise<{ url: string; expiresAt: number }> {
  const inviteToken = randomBytes(32).toString("base64url");
  const inviteId = randomUUID();
  const invite = await api.createInvite({
    inviteId,
    tokenHash: createHash("sha256").update(inviteToken).digest("hex"),
    ttlSeconds,
  });
  store.saveInvite({
    id: inviteId,
    token: inviteToken,
    createdAt: Date.now(),
    expiresAt: invite.expiresAt,
    usedAt: null,
  });
  store.clearExpiredInvites();
  return {
    url: inviteUrl(config.webUrl, config.relayUrl, config.roomId, inviteToken),
    expiresAt: invite.expiresAt,
  };
}

async function commandInvite(args: string[]): Promise<void> {
  const ttl = Number(flag(args, "ttl") ?? "300");
  if (!Number.isFinite(ttl) || ttl < 30 || ttl > 600) throw new Error("--ttl 必须在 30..600 秒之间");
  const store = new Store();
  try {
    const config = requireConfig(store);
    const api = new RelayApi(config.relayUrl, config.roomId, config.bridgeToken);
    const invite = await mintInvite(api, store, config, ttl);
    console.log(`邀请有效期至 ${new Date(invite.expiresAt).toLocaleTimeString()}（一次性）`);
    console.log(invite.url);
    const status = await api.status().catch(() => null);
    if (status && !status.bridgeOnline) {
      console.log("注意：serve 当前未连接中继，浏览器将无法完成配对");
    }
  } finally {
    store.close();
  }
}

async function commandDevices(args: string[]): Promise<void> {
  const store = new Store();
  try {
    if (args[0] === "ttl") {
      const option = args[1];
      if (!option || !Object.hasOwn(DEVICE_TTL_OPTIONS, option)) {
        throw new Error(
          `用法：agent-bridge devices ttl <${Object.keys(DEVICE_TTL_OPTIONS).join("|")}>`,
        );
      }
      // 配对时由 serve 现读这个值，写入后对下一次配对立即生效。
      store.setMeta("device_ttl", option);
      const ttl = DEVICE_TTL_OPTIONS[option] ?? null;
      console.log(
        ttl === null
          ? "已设置：之后配对的新设备不会过期（manual）"
          : `已设置：之后配对的新设备有效期 ${option}`,
      );
      return;
    }
    const config = requireConfig(store);
    const api = new RelayApi(config.relayUrl, config.roomId, config.bridgeToken);
    const remote = await api.devices();
    const local = new Map(store.devices().map((device) => [device.id, device]));
    for (const device of remote.devices) {
      const record = local.get(device.deviceId);
      const state = device.revokedAt
        ? "已撤销"
        : device.expiresAt && device.expiresAt < Date.now()
          ? "已过期"
          : "有效";
      const name = record?.name ?? device.name;
      console.log(`${device.deviceId}  ${name}  ${state}`);
    }
  } finally {
    store.close();
  }
}

async function commandRevoke(args: string[]): Promise<void> {
  const deviceId = args[0];
  if (!deviceId) throw new Error("用法：agent-bridge revoke <deviceId>");
  const store = new Store();
  try {
    const config = requireConfig(store);
    const api = new RelayApi(config.relayUrl, config.roomId, config.bridgeToken);
    await api.revokeDevice(deviceId);
    store.revokeDevice(deviceId);
    console.log(`已撤销 ${deviceId}`);
  } finally {
    store.close();
  }
}

/**
 * Asks the running bridge to flip one switch: it owns the running commands, so a
 * direct database write from this process would leave them executing.
 */
async function setDevtoolsOnBridge(
  store: Store,
  capability: DevtoolsCapabilityName,
  enabled: boolean,
  ttlSeconds: number | null,
): Promise<DevtoolsStatus | null> {
  let token: string;
  try {
    token = readFileSync(join(store.dir, "admin-token"), "utf8").trim();
  } catch {
    return null;
  }
  if (!token) return null;
  const port = resolveAdminPort(store.dir, {
    relayUrl: store.meta("relay_url"),
    legacyMeta: store.meta("admin_port"),
  });
  try {
    const response = await fetch(`http://${ADMIN_HOST}:${port}/devtools`, {
      method: "POST",
      headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
      body: JSON.stringify({ capability, enabled, ttlSeconds }),
      signal: AbortSignal.timeout(3_000),
    });
    if (!response.ok) return null;
    return (await response.json()) as DevtoolsStatus;
  } catch {
    return null;
  }
}

function printDevtools(status: DevtoolsStatus): void {
  const line = (label: string, capability: DevtoolsCapability): string =>
    `${label}：${capability.enabled ? "已开启" : "已关闭"}${
      capability.expiresAt ? `（${new Date(capability.expiresAt).toLocaleTimeString()} 失效）` : ""
    }`;
  console.log(line("文件浏览", status.files));
  console.log(line("命令执行", status.terminal));
}

/** Remote file browsing and command execution are off unless turned on here or in the menu bar. */
async function commandDevtools(args: string[]): Promise<void> {
  const store = new Store();
  try {
    let local: Devtools | null = null;
    const localDevtools = (): Devtools => {
      local ??= new Devtools(store, new SessionAdapters(store), (line) => console.log(line));
      return local;
    };
    const first = args[0];
    if (first === undefined || first === "status") {
      printDevtools(localDevtools().status());
      return;
    }
    if (!isDevtoolsCapability(first)) {
      throw new Error("用法：agent-bridge devtools [files|terminal] [on|off|status] [--ttl 3600]");
    }
    const action = args[1] ?? "status";
    let next: DevtoolsStatus | null = null;
    if (action === "on") {
      const ttlRaw = flag(args, "ttl") ?? "3600";
      const ttl = Number(ttlRaw);
      if (!Number.isFinite(ttl) || ttl < 60 || ttl > 86_400) throw new Error("--ttl 必须在 60..86400 秒之间");
      next = await setDevtoolsOnBridge(store, first, true, ttl);
      if (!next) next = localDevtools().setEnabled(first, true, ttl);
    } else if (action === "off") {
      next = await setDevtoolsOnBridge(store, first, false, null);
      if (!next) {
        console.log("Bridge 未在运行：只更新本地状态，下次启动时生效");
        next = localDevtools().setEnabled(first, false);
      }
    } else if (action !== "status") {
      throw new Error("用法：agent-bridge devtools [files|terminal] [on|off|status] [--ttl 3600]");
    }
    printDevtools(next ?? localDevtools().status());
  } finally {
    store.close();
  }
}

/** 查看或设置本状态目录的管理接口端口；文件与菜单栏共用同一份。 */
async function commandPort(args: string[]): Promise<void> {
  const store = new Store();
  try {
    const relayUrl = store.meta("relay_url");
    if (args.length === 0) {
      const port = resolveAdminPort(store.dir, { relayUrl, legacyMeta: store.meta("admin_port") });
      const source = process.env["AGENT_BRIDGE_ADMIN_PORT"]
        ? "环境变量 AGENT_BRIDGE_ADMIN_PORT"
        : readAdminPortFile(store.dir) !== null
          ? join(store.dir, "admin-port")
          : isPreviewDeployment(relayUrl)
            ? "preview 默认值"
            : "生产默认值";
      console.log(`${port}（${source}）`);
      return;
    }
    if (args.length > 1) throw new Error("用法：agent-bridge port [<端口>]");
    const port = Number(args[0]);
    writeAdminPortFile(store.dir, port);
    console.log(`已保存 ${port}：${join(store.dir, "admin-port")}；运行中的 Bridge 重启后生效`);
  } finally {
    store.close();
  }
}

/** Prints one JSON line describing the local state; never throws when uninitialized. */
async function commandInfo(): Promise<void> {
  const store = new Store();
  try {
    const relayUrl = store.meta("relay_url");
    const roomId = store.meta("room_id");
    console.log(
      JSON.stringify({
        initialized: Boolean(relayUrl && roomId && store.meta("bridge_token")),
        relayUrl,
        roomId,
        webUrl: store.meta("web_url") ?? relayUrl,
        hostName: store.hostName(),
        stateDir: store.dir,
        version: VERSION,
      }),
    );
  } finally {
    store.close();
  }
}

async function commandStatus(): Promise<void> {
  const store = new Store();
  try {
    const config = requireConfig(store);
    const api = new RelayApi(config.relayUrl, config.roomId, config.bridgeToken);
    const status = await api.status();
    console.log(`房间 ${status.roomId}`);
    console.log(`中继连接 ${status.bridgeOnline ? "在线" : "离线"}`);
    console.log(`有效设备 ${status.deviceCount}`);
  } finally {
    store.close();
  }
}

/** 本地时间 `YYYY-MM-DD HH:mm:ss`：跨天排查时只有时分秒会分不清是哪一天。 */
function logTimestamp(date = new Date()): string {
  const pad = (value: number): string => String(value).padStart(2, "0");
  return (
    `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} ` +
    `${pad(date.getHours())}:${pad(date.getMinutes())}:${pad(date.getSeconds())}`
  );
}

function log(line: string): void {
  console.log(`[${logTimestamp()}] ${line}`);
}

/** 菜单栏里的一天以内只显示时分，跨天的补上日期。 */
function formatDeviceEvent(at: number, line: string): string {
  const date = new Date(at);
  const now = new Date();
  const time = date.toLocaleTimeString("zh-CN", { hour12: false });
  const sameDay =
    date.getFullYear() === now.getFullYear() &&
    date.getMonth() === now.getMonth() &&
    date.getDate() === now.getDate();
  return sameDay ? `[${time}] ${line}` : `[${date.getMonth() + 1}-${date.getDate()} ${time}] ${line}`;
}

async function commandServe(): Promise<void> {
  const store = new Store();
  const config = requireConfig(store);
  const noise: Noise = await loadNoiseNode();
  const api = new RelayApi(config.relayUrl, config.roomId, config.bridgeToken);
  store.clearExpiredInvites();
  const adapters = new SessionAdapters(store);
  const uploads = new UploadStore(store.dir);
  const devtools = new Devtools(store, adapters, log);
  const pusher = new Pusher(store, log);
  const notifier = new SessionNotifier(adapters, pusher, log);

  let stopping = false;
  let relay: RelayClient | null = null;
  /** Live channel → session, with the device it belongs to for the menu bar app. */
  const sessions = new Map<
    string,
    {
      channel: string;
      session: ChannelSession;
      kind: "pair" | "device";
      deviceId?: string;
      name?: string;
      /** Pairing only: the code the user compares on both screens. */
      code?: string;
      since: number;
    }
  >();
  let relayOnline = false;

  const dropDevice = (deviceId: string): number => {
    let closed = 0;
    for (const entry of [...sessions.values()]) {
      if (entry.deviceId !== deviceId) continue;
      entry.session.dispose();
      closed += 1;
    }
    return closed;
  };

  // 设备过期/撤销平时只在建立通道时检查一次；长期在线的通道要定期复核，否则吊销后仍然能用。
  const deviceCheckTimer = setInterval(() => {
    for (const [channel, entry] of [...sessions.entries()]) {
      if (!entry.deviceId) continue;
      const device = store.device(entry.deviceId);
      const reason = !device
        ? "设备已不存在"
        : device.revokedAt !== null
          ? "设备已撤销"
          : device.expiresAt !== null && device.expiresAt < Date.now()
            ? "设备已过期"
            : null;
      if (!reason) continue;
      log(`断开设备「${entry.name ?? entry.deviceId}」：${reason}`);
      entry.session.dispose();
      if (sessions.get(channel) === entry) sessions.delete(channel);
    }
  }, 60_000);
  deviceCheckTimer.unref();

  /** 这台 Mac 自己的操作（改设置、清理设备、打开远程页面）也记一份，和设备日志分开。 */
  const HOST_LOG_ID = "__host__";

  /** 菜单栏的每设备操作日志；存在本地库里，Bridge 重启后还在。 */
  const recordEvent = (deviceId: string, line: string): void => {
    try {
      store.recordDeviceEvent(deviceId, line);
    } catch (error) {
      // 写日志失败不能连累设备通道本身。
      log(`操作日志写入失败：${error instanceof Error ? error.message : String(error)}`);
    }
  };
  const recordHostEvent = (line: string): void => recordEvent(HOST_LOG_ID, line);

  /** 菜单栏的日志页与气泡：最近收到的用户输入，内存里留这么多条。 */
  const recentMessages: AdminMessage[] = [];
  const MAX_RECENT_MESSAGES = 200;
  const recordMessage = (message: AdminMessage): void => {
    recentMessages.push(message);
    if (recentMessages.length > MAX_RECENT_MESSAGES) {
      recentMessages.splice(0, recentMessages.length - MAX_RECENT_MESSAGES);
    }
  };

  const adminActions: AdminActions = {
    async snapshot() {
      const devtoolsStatus = devtools.status();
      const local = new Map(store.devices().map((device) => [device.id, device]));
      const online = new Set(
        [...sessions.values()].flatMap((entry) => (entry.deviceId ? [entry.deviceId] : [])),
      );
      let devices: AdminDevice[] = [];
      let error: string | undefined;
      try {
        const remote = await api.devices();
        devices = remote.devices.map((device) => ({
          deviceId: device.deviceId,
          name: local.get(device.deviceId)?.name ?? device.name,
          createdAt: device.createdAt,
          expiresAt: device.expiresAt,
          revokedAt: device.revokedAt,
          lastSeenAt: device.lastSeenAt,
          // 中继侧的设备列表没有 clientType，以本地记录为准（缺省 web）。
          clientType: local.get(device.deviceId)?.clientType ?? "web",
          online: online.has(device.deviceId),
          log: store
            .deviceEvents(device.deviceId)
            .map((event) => formatDeviceEvent(event.at, event.line)),
        }));
      } catch (cause) {
        error = cause instanceof Error ? cause.message : String(cause);
      }
      return {
        version: VERSION,
        hostName: config.hostName,
        roomId: config.roomId,
        webUrl: config.webUrl,
        relayOnline,
        bridgePid: process.pid,
        devices,
        connections: [...sessions.values()].map((entry) => ({
          channel: entry.channel,
          kind: entry.kind,
          deviceId: entry.deviceId ?? null,
          name: entry.name ?? null,
          since: entry.since,
        })),
        devtools: devtoolsStatus,
        hostLog: store
          .deviceEvents(HOST_LOG_ID, 100)
          .map((event) => formatDeviceEvent(event.at, event.line)),
        pairings: [...sessions.values()]
          .filter((entry) => entry.kind === "pair")
          .map((entry) => ({ channel: entry.channel, code: entry.code ?? null, since: entry.since })),
        ...(error ? { error } : {}),
      };
    },
    async disconnectDevice(deviceId: string) {
      const closed = dropDevice(deviceId);
      if (closed > 0) recordEvent(deviceId, "已从菜单断开连接");
      return { closed };
    },
    async revokeDevice(deviceId: string) {
      await api.revokeDevice(deviceId);
      store.revokeDevice(deviceId);
      recordEvent(deviceId, "证书已作废（从菜单）");
      return { closed: dropDevice(deviceId) };
    },
    async disconnectAll() {
      let closed = 0;
      for (const entry of [...sessions.values()]) {
        if (entry.deviceId) recordEvent(entry.deviceId, "已断开全部连接（从菜单）");
        entry.session.dispose();
        closed += 1;
      }
      return { closed };
    },
    async revokeAll() {
      const pending = store.devices().filter((device) => device.revokedAt === null);
      const failed: string[] = [];
      let revoked = 0;
      let closed = 0;
      for (const device of pending) {
        try {
          await api.revokeDevice(device.id);
          store.revokeDevice(device.id);
          recordEvent(device.id, "证书已作废（从菜单全部作废）");
          closed += dropDevice(device.id);
          revoked += 1;
        } catch (error) {
          failed.push(`${device.name}：${error instanceof Error ? error.message : String(error)}`);
        }
      }
      return { revoked, closed, failed };
    },
    async createInvite(ttlSeconds: number) {
      const invite = await mintInvite(api, store, config, ttlSeconds);
      recordHostEvent(`生成配对邀请（${Math.round(ttlSeconds / 60)} 分钟有效）`);
      return invite;
    },
    async setDevtools(capability: DevtoolsCapabilityName, enabled: boolean, ttlSeconds: number | null) {
      const status = devtools.setEnabled(capability, enabled, ttlSeconds);
      const label = capability === "files" ? "文件浏览" : "命令执行";
      const until = ttlSeconds ? `（${Math.round(ttlSeconds / 60)} 分钟后自动关闭）` : "";
      recordHostEvent(`远程${label}${enabled ? `已开启${until}` : "已关闭"}`);
      return status;
    },
    recordHostEvent(line: string) {
      recordEvent(HOST_LOG_ID, line);
    },
    recentMessages(since: number) {
      // since=0 是初次加载：给最近一批，不要 200 条全倒给菜单栏。
      return since > 0
        ? recentMessages.filter((item) => item.at > since)
        : recentMessages.slice(-50);
    },
    async purgeRevokedDevices() {
      const failed: string[] = [];
      // 菜单栏列的是中继那份设备清单，所以先以它为准，再补上本地还留着的作废记录。
      const candidates = new Map<string, string>();
      try {
        for (const device of (await api.devices()).devices) {
          if (device.revokedAt !== null) candidates.set(device.deviceId, device.name);
        }
      } catch (error) {
        failed.push(`读取中继设备列表失败：${error instanceof Error ? error.message : String(error)}`);
      }
      for (const device of store.devices()) {
        if (device.revokedAt !== null) candidates.set(device.id, device.name);
      }
      const purged = new Set<string>();
      for (const [deviceId, name] of candidates) {
        try {
          await api.purgeDevice(deviceId);
          store.purgeDevice(deviceId);
          purged.add(deviceId);
        } catch (error) {
          failed.push(`${name}：${error instanceof Error ? error.message : String(error)}`);
        }
      }
      // 中继还没升级到支持彻底删除时，DELETE 照样回 200，实际只是重新标记作废。
      // 复查一遍清单，把还在的算失败，别在菜单里报一个假的成功数。
      if (purged.size > 0) {
        try {
          const remaining = new Set((await api.devices()).devices.map((device) => device.deviceId));
          for (const deviceId of [...purged]) {
            if (!remaining.has(deviceId)) continue;
            purged.delete(deviceId);
            failed.push(`${candidates.get(deviceId) ?? deviceId}：中继上仍然存在（中继尚未支持彻底删除）`);
          }
        } catch (error) {
          failed.push(`复查设备列表失败：${error instanceof Error ? error.message : String(error)}`);
        }
      }
      if (purged.size > 0) recordHostEvent(`清理了 ${purged.size} 个已作废设备`);
      return { purged: purged.size, failed };
    },
    hostedConfig() {
      return adapters.hostedConfig();
    },
    setHostedConfig(patch) {
      if (Array.isArray(patch.dirs)) {
        const before = adapters.hostedConfig().dirs.length;
        const info = adapters.setHostedDirs(patch.dirs, patch.probe ?? []);
        recordHostEvent(`托管白名单：${before} 个目录 → ${info.dirs.length} 个目录`);
      }
      if (typeof patch.allowBypassPermissions === "boolean") {
        adapters.setHostedAllowBypass(patch.allowBypassPermissions);
        recordHostEvent(patch.allowBypassPermissions ? "托管会话允许 bypassPermissions" : "托管会话不再允许 bypassPermissions");
      }
      if (patch.reprobe === true) adapters.reprobeHostedDirs();
      return adapters.hostedConfig();
    },
    async projectDirs() {
      const { projects } = await adapters.projects();
      const dirs: string[] = [];
      for (const project of projects) {
        if (!project.cwd) continue;
        // 不 realpath：这是「导入现有工程目录」的候选列表，真正的校验在加入白名单时做。
        // 逐个 realpath 会在工程位于桌面/文档/下载/外置磁盘时弹一轮授权。
        const dir = resolve(project.cwd);
        // 目录已经不在了就别列出来，否则加入白名单时才报错。
        if (!existsSync(dir)) continue;
        if (!dirs.includes(dir)) dirs.push(dir);
      }
      return dirs;
    },
  };

  const handlers: RelayHandlers = {
    onChannelOpen(message) {
      if (sessions.has(message.channel)) {
        sessions.get(message.channel)?.session.dispose();
        sessions.delete(message.channel);
      }
      const close = (): void => {
        sessions.delete(message.channel);
        relay?.closeChannel(message.channel, "session ended");
      };
      const send = (frame: Uint8Array): void => {
        relay?.send(message.channel, frame);
      };

      if (message.mode === "pair") {
        const invite = message.inviteId ? store.invite(message.inviteId) : null;
        if (!invite) {
          log(`配对失败：未知邀请 ${message.inviteId ?? "?"}`);
          relay?.closeChannel(message.channel, "unknown invite");
          return;
        }
        if (invite.usedAt !== null || invite.expiresAt < Date.now()) {
          log(`配对失败：邀请 ${invite.id} 已使用或已过期`);
          relay?.closeChannel(message.channel, "invite expired");
          return;
        }
        log(`收到配对连接，邀请 ${invite.id}`);
        const entry = {
          channel: message.channel,
          session: new PairingSession({
            noise,
            identity: config.identity,
            roomId: config.roomId,
            channel: message.channel,
            send,
            log,
            close,
            invite,
            api,
            store,
            hostName: config.hostName,
            version: VERSION,
            // 默认 30 天：长期有效的设备凭据一旦丢失就再也不会自己失效，需要用户显式改回 manual。
            deviceTtlSeconds: DEVICE_TTL_OPTIONS[store.meta("device_ttl") ?? "30d"] ?? null,
            onConfirmCode: (code) => {
              const entry = sessions.get(message.channel);
              if (entry) entry.code = code;
            },
          }),
          kind: "pair" as const,
          since: Date.now(),
        };
        sessions.set(message.channel, entry);
        // 邀请过期后这条配对通道就没用了；中继在 Bridge 断线时发不出 channel.close，
        // 不主动清理的话它会一直挂在 sessions 里，菜单栏窗口就会显示早已作废的确认码。
        const timer = setTimeout(() => {
          if (sessions.get(message.channel) !== entry) return;
          entry.session.dispose();
        }, Math.max(0, invite.expiresAt - Date.now()));
        timer.unref?.();
        return;
      }

      const device = message.deviceId ? store.device(message.deviceId) : null;
      if (!device) {
        log(`设备连接失败：未知设备 ${message.deviceId ?? "?"}`);
        relay?.closeChannel(message.channel, "unknown device");
        return;
      }
      if (device.revokedAt !== null) {
        log(`设备连接失败：${device.id} 已撤销`);
        relay?.closeChannel(message.channel, "device revoked");
        return;
      }
      if (device.expiresAt !== null && device.expiresAt < Date.now()) {
        log(`设备连接失败：${device.id} 已过期`);
        relay?.closeChannel(message.channel, "device expired");
        return;
      }
      log(`设备「${device.name}」正在连接`);
      sessions.set(message.channel, {
        channel: message.channel,
        session: new DeviceSession({
          noise,
          identity: config.identity,
          roomId: config.roomId,
          channel: message.channel,
          send,
          log: (line) => {
            log(line);
            recordEvent(device.id, line);
          },
          activity: (line) => recordEvent(device.id, line),
          close,
          device,
          api,
          store,
          hostName: config.hostName,
          version: VERSION,
          adapters,
          uploads,
          devtools,
          pusher,
          onMessage: recordMessage,
        }),
        kind: "device",
        deviceId: device.id,
        name: device.name,
        since: Date.now(),
      });
    },
    onChannelClose(channel) {
      const entry = sessions.get(channel);
      if (!entry) return;
      if (entry.deviceId) recordEvent(entry.deviceId, "连接断开");
      entry.session.dispose();
      sessions.delete(channel);
    },
    onPeerState() {
      // room-level state; nothing to do while serving
    },
    onFrame(channel, frame) {
      sessions.get(channel)?.session.handleFrame(frame);
    },
  };

  // 管理接口的 HTTP server 会一直占着事件循环，退出时必须主动关掉，否则 SIGTERM 之后
  // 进程会一直挂着（数据库已关，接口只剩 "database is not open"）。
  let adminServer: Server | null = null;
  const shutdown = (): void => {
    if (stopping) return;
    stopping = true;
    log("正在退出…");
    clearInterval(deviceCheckTimer);
    notifier.stop();
    for (const entry of sessions.values()) entry.session.dispose();
    sessions.clear();
    // 托管会话的探测子进程也在这里收：SIGTERM 之后不该留下等人的 node -e。
    adapters.dispose();
    relay?.close(1000, "shutdown");
    adminServer?.close();
    adminServer?.closeAllConnections();
    // 事件循环里还剩中继 WebSocket 的关闭握手、适配器持有的 UDS、子进程计时器等句柄，
    // 关不干净时进程会一直停在“正在退出…”。给收尾一点时间后强制退出。
    setTimeout(() => process.exit(0), 500).unref();
  };
  process.on("SIGINT", shutdown);
  process.on("SIGTERM", shutdown);

  log(`Bridge ${VERSION} 启动，房间 ${config.roomId}`);
  notifier.start();
  for (const app of adapters.apps().apps) {
    if (app.capabilities.send || app.status === "unavailable") continue;
    log(`发送不可用（${app.name}）：${app.capabilities.sendDetail ?? app.capabilities.reason ?? "原因未知"}`);
  }

  const adminPort = resolveAdminPort(store.dir, {
    relayUrl: config.relayUrl,
    legacyMeta: store.meta("admin_port"),
  });
  try {
    adminServer = await startAdminServer({
      port: adminPort,
      token: ensureAdminToken(store.dir),
      actions: adminActions,
      log,
    });
    log(`本地管理接口 http://${ADMIN_HOST}:${adminPort}（令牌 ${join(store.dir, "admin-token")}）`);
    process.on("exit", () => adminServer?.close());
  } catch (error) {
    log(`本地管理接口启动失败：${error instanceof Error ? error.message : String(error)}`);
  }

  let backoff = 1_000;
  while (!stopping) {
    relay = new RelayClient(config.relayUrl, config.roomId, config.bridgeToken, handlers);
    try {
      await relay.connect();
      relayOnline = true;
      backoff = 1_000;
      log("已连接中继，等待设备连接");
      const info = await relay.waitClosed();
      relayOnline = false;
      if (stopping) break;
      log(`中继连接断开（${info.code}${info.reason ? ` ${info.reason}` : ""}），重连中…`);
    } catch (error) {
      relayOnline = false;
      if (stopping) break;
      if (error instanceof RelayError) {
        log(`中继拒绝连接：${error.code} ${error.message}`);
        if (error.code === "invalid_credential" || error.code === "not_found") {
          log("房间已被其他凭据占用（或状态目录来自另一份部署），需要重新初始化");
          break;
        }
      } else {
        log(`连接失败：${error instanceof Error ? error.message : String(error)}`);
      }
      await new Promise((resolve) => setTimeout(resolve, backoff));
      backoff = Math.min(backoff * 2, 30_000);
    }
  }

  store.close();
}

/**
 * 隐藏子命令：常驻的 sessiond，持有托管会话子进程的 stdio。
 * Bridge 重启只断开这条 UDS 连接，正在跑的那一轮不受影响。
 */
async function commandServeSessiond(): Promise<void> {
  let server: SessiondServer;
  try {
    server = await startSessiondServer({
      stateDir: defaultStateDir(),
      log: (line) => console.log(line),
    });
  } catch (error) {
    // 已有实例在跑时安静退出，避免拉起第二份守护进程。
    if (error instanceof Error && error.message === SESSIOND_ALREADY_RUNNING) return;
    throw error;
  }
  console.log(`sessiond 监听 ${server.socketPath}`);
  const shutdown = (): void => {
    // close 里先给所有子进程发 SIGTERM，再留一点收尾时间退出。
    void server.close().finally(() => process.exit(0));
  };
  process.on("SIGTERM", shutdown);
  process.on("SIGINT", shutdown);
  await new Promise<void>(() => {
    // 常驻，直到信号触发。
  });
}

/**
 * launchd / Finder 拉起的 app 只带 `/usr/bin:/bin:/usr/sbin:/sbin`，而托管会话和 CLI
 * 适配器都靠 PATH 找 node / pi / claude / codex：pi 的入口是 `#!/usr/bin/env node` 脚本，
 * 缺 node 会直接以 127 退出，会话就再也 resume 不起来。子进程全部继承 process.env，
 * 所以启动时补一次即可（放在已有 PATH 之后，不改变用户自己的解析优先级）。
 */
function ensureToolPath(): void {
  const home = homedir();
  const candidates = [
    join(home, ".bun", "bin"),
    "/opt/homebrew/bin",
    "/usr/local/bin",
    join(home, ".local", "bin"),
    // 随 app 打包的 Node 运行时：本机没装 node 时的兜底。
    dirname(process.execPath),
  ];
  const parts = (process.env["PATH"] ?? "").split(":").filter(Boolean);
  for (const dir of candidates) {
    if (parts.includes(dir)) continue;
    try {
      if (!statSync(dir).isDirectory()) continue;
    } catch {
      continue;
    }
    parts.push(dir);
  }
  process.env["PATH"] = parts.join(":");
}

async function main(): Promise<void> {
  ensureToolPath();
  const [command, ...args] = process.argv.slice(2);
  switch (command) {
    case "init":
      await commandInit(args);
      return;
    case "invite":
      await commandInvite(args);
      return;
    case "serve":
      await commandServe();
      return;
    case "serve-sessiond":
      await commandServeSessiond();
      return;
    case "devices":
      await commandDevices(args);
      return;
    case "revoke":
      await commandRevoke(args);
      return;
    case "devtools":
      await commandDevtools(args);
      return;
    case "port":
      await commandPort(args);
      return;
    case "status":
      await commandStatus();
      return;
    case "info":
      await commandInfo();
      return;
    case "--version":
    case "version":
      console.log(VERSION);
      return;
    default:
      usage();
      if (command) process.exitCode = 2;
  }
}

main().catch((error: unknown) => {
  console.error(error instanceof Error ? error.message : String(error));
  process.exitCode = 1;
});
