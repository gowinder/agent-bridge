import {
  RELAY_PING,
  RELAY_PONG,
  RELAY_PROTOCOL_VERSION,
  RELAY_WS_PATH,
  type DeviceListResponse,
  type InviteResponse,
  type RegisterDeviceResponse,
  type RelayServerMessage,
  type RoomStatusResponse,
} from "@craftstead/protocol";
import { fromHex, toHex } from "@craftstead/crypto";

export class RelayError extends Error {
  readonly code: string;
  readonly status: number;

  constructor(code: string, message: string, status: number) {
    super(message);
    this.name = "RelayError";
    this.code = code;
    this.status = status;
  }
}

async function readJson(response: Response): Promise<unknown> {
  const text = await response.text();
  try {
    return JSON.parse(text);
  } catch {
    return null;
  }
}

function errorCode(body: unknown, fallback: string): string {
  if (typeof body === "object" && body !== null) {
    const error = (body as Record<string, unknown>)["error"];
    if (typeof error === "object" && error !== null) {
      const code = (error as Record<string, unknown>)["code"];
      const message = (error as Record<string, unknown>)["message"];
      if (typeof code === "string") return `${code}: ${typeof message === "string" ? message : ""}`;
    }
  }
  return fallback;
}

export class RelayApi {
  constructor(
    private readonly relayUrl: string,
    private readonly roomId: string,
    private readonly bridgeToken: string,
  ) {}

  private async call(path: string, init: RequestInit = {}): Promise<unknown> {
    const response = await fetch(new URL(`/v1/rooms/${this.roomId}${path}`, this.relayUrl), {
      ...init,
      headers: {
        authorization: `Bearer ${this.bridgeToken}`,
        "content-type": "application/json",
        ...(init.headers ?? {}),
      },
    });
    const body = await readJson(response);
    if (!response.ok) {
      throw new RelayError(errorCode(body, "request_failed"), `relay error (${response.status})`, response.status);
    }
    return body;
  }

  async createInvite(input: {
    inviteId: string;
    tokenHash: string;
    ttlSeconds?: number;
  }): Promise<InviteResponse> {
    return (await this.call("/invites", {
      method: "POST",
      body: JSON.stringify(input),
    })) as InviteResponse;
  }

  async registerDevice(input: {
    deviceId: string;
    name: string;
    publicKey: string;
    ttlSeconds: number | null;
  }): Promise<RegisterDeviceResponse> {
    return (await this.call("/devices", {
      method: "POST",
      body: JSON.stringify(input),
    })) as RegisterDeviceResponse;
  }

  async devices(): Promise<DeviceListResponse> {
    return (await this.call("/devices", { method: "GET" })) as DeviceListResponse;
  }

  async revokeDevice(deviceId: string): Promise<void> {
    await this.call(`/devices/${deviceId}`, { method: "DELETE" });
  }

  /** 删掉中继上的设备记录（只对已作废的设备用），否则菜单栏还会把它列出来。 */
  async purgeDevice(deviceId: string): Promise<void> {
    await this.call(`/devices/${deviceId}?purge=1`, { method: "DELETE" });
  }

  async status(): Promise<RoomStatusResponse> {
    return (await this.call("/status", { method: "GET" })) as RoomStatusResponse;
  }
}

export interface RelayHandlers {
  onChannelOpen(message: Extract<RelayServerMessage, { type: "channel.open" }>): void;
  onChannelClose(channel: string, reason: string | undefined): void;
  onPeerState(bridgeOnline: boolean): void;
  onFrame(channel: string, frame: Uint8Array): void;
}

interface CloseInfo {
  code: number;
  reason: string;
}

/** 心跳参数；`0` 表示关掉对应行为（测试/排障时用）。 */
export interface RelayHeartbeatOptions {
  heartbeatIntervalMs?: number;
  heartbeatTimeoutMs?: number;
  closeGraceMs?: number;
}

const DEFAULT_HEARTBEAT_INTERVAL_MS = 30_000;
const DEFAULT_HEARTBEAT_TIMEOUT_MS = 15_000;
const DEFAULT_CLOSE_GRACE_MS = 3_000;
/** 中继以 1006/1005 之类无信息的方式断线；应用层统一用 4000 表示"我方主动判死"。 */
const FORCE_CLOSE_CODE = 4000;

function websocketUrl(relayUrl: string, roomId: string): string {
  const url = new URL(relayUrl);
  url.protocol = url.protocol === "https:" ? "wss:" : "ws:";
  url.pathname = RELAY_WS_PATH;
  url.search = `?room=${encodeURIComponent(roomId)}`;
  return url.toString();
}

export class RelayClient {
  private ws: WebSocket | null = null;
  private closeResolve: ((info: CloseInfo) => void) | null = null;
  private readonly closedPromise: Promise<CloseInfo>;
  private readonly heartbeatIntervalMs: number;
  private readonly heartbeatTimeoutMs: number;
  private readonly closeGraceMs: number;
  private heartbeatTimer: ReturnType<typeof setInterval> | null = null;
  private pongTimer: ReturnType<typeof setTimeout> | null = null;
  private closeGraceTimer: ReturnType<typeof setTimeout> | null = null;
  /** closeResolve 只能触发一次：close 事件与兜底定时器可能先后到。 */
  private settledClose = false;

  constructor(
    private readonly relayUrl: string,
    private readonly roomId: string,
    private readonly bridgeToken: string,
    private readonly handlers: RelayHandlers,
    options: RelayHeartbeatOptions = {},
  ) {
    this.closedPromise = new Promise((resolve) => {
      this.closeResolve = resolve;
    });
    this.heartbeatIntervalMs = options.heartbeatIntervalMs ?? DEFAULT_HEARTBEAT_INTERVAL_MS;
    this.heartbeatTimeoutMs = options.heartbeatTimeoutMs ?? DEFAULT_HEARTBEAT_TIMEOUT_MS;
    this.closeGraceMs = options.closeGraceMs ?? DEFAULT_CLOSE_GRACE_MS;
  }

  connect(timeoutMs = 10_000): Promise<void> {
    return new Promise((resolve, reject) => {
      const ws = new WebSocket(websocketUrl(this.relayUrl, this.roomId));
      this.ws = ws;
      ws.binaryType = "arraybuffer";
      let settled = false;
      const timer = setTimeout(() => {
        if (settled) return;
        settled = true;
        try {
          ws.close(4000, "auth timeout");
        } catch {
          // ignore
        }
        reject(new Error("relay hello timed out"));
      }, timeoutMs);

      ws.addEventListener("open", () => {
        ws.send(
          JSON.stringify({
            v: RELAY_PROTOCOL_VERSION,
            type: "hello",
            role: "bridge",
            room: this.roomId,
            credential: { kind: "bridge", token: this.bridgeToken },
          }),
        );
      });

      ws.addEventListener("message", (event) => {
        const data = (event as MessageEvent).data as string | ArrayBuffer;
        if (typeof data === "string") {
          // 心跳回应：中继的 auto-response 直接回一行文本，不走业务控制消息分支。
          if (data === RELAY_PONG) {
            this.clearPongTimer();
            return;
          }
          let message: RelayServerMessage;
          try {
            message = JSON.parse(data) as RelayServerMessage;
          } catch {
            return;
          }
          if (message.type === "ready") {
            if (!settled) {
              settled = true;
              clearTimeout(timer);
              this.startHeartbeat();
              resolve();
            }
            return;
          }
          if (message.type === "error") {
            if (!settled) {
              settled = true;
              clearTimeout(timer);
              reject(new RelayError(message.code, message.message, 401));
            }
            return;
          }
          if (message.type === "channel.open") {
            this.handlers.onChannelOpen(message);
            return;
          }
          if (message.type === "channel.close") {
            this.handlers.onChannelClose(message.channel, message.reason);
            return;
          }
          if (message.type === "peer.state") {
            this.handlers.onPeerState(message.bridgeOnline);
            return;
          }
          // 字段顺序被中转层重排过时也认 pong（只认 type）。
          if ((message as { type?: unknown }).type === "pong") {
            this.clearPongTimer();
          }
          return;
        }
        const frame = new Uint8Array(data);
        if (frame.length < 17) return;
        this.handlers.onFrame(toHex(frame.subarray(0, 16)), frame.subarray(16));
      });

      ws.addEventListener("error", () => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        reject(new Error("relay websocket error"));
      });

      ws.addEventListener("close", (event) => {
        clearTimeout(timer);
        this.clearTimers();
        this.ws = null;
        if (!settled) {
          settled = true;
          reject(new Error(`relay closed during hello (${event.code})`));
        }
        this.resolveClosed({ code: event.code, reason: event.reason });
      });
    });
  }

  send(channel: string, frame: Uint8Array): void {
    const ws = this.ws;
    if (!ws || ws.readyState !== WebSocket.OPEN) return;
    const out = new Uint8Array(16 + frame.length);
    out.set(fromHex(channel), 0);
    out.set(frame, 16);
    try {
      ws.send(out);
    } catch {
      // 写失败说明底层 socket 已经死了：不能静默返回，否则调用方以为发出去了。
      this.forceClose(FORCE_CLOSE_CODE, "send failed");
    }
  }

  closeChannel(channel: string, reason?: string): void {
    const ws = this.ws;
    if (!ws || ws.readyState !== WebSocket.OPEN) return;
    if (!/^[0-9a-f]{32}$/.test(channel)) return;
    try {
      ws.send(
        JSON.stringify({
          v: RELAY_PROTOCOL_VERSION,
          type: "channel.close",
          channel,
          ...(reason === undefined ? {} : { reason }),
        }),
      );
    } catch {
      this.forceClose(FORCE_CLOSE_CODE, "send failed");
    }
  }

  /** hello 得到 ready 之后才开始：连接没建立就发 ping 会被中继当成脏数据。 */
  private startHeartbeat(): void {
    if (this.heartbeatIntervalMs <= 0) return;
    this.clearHeartbeatTimer();
    this.heartbeatTimer = setInterval(() => this.beat(), this.heartbeatIntervalMs);
    this.heartbeatTimer.unref?.();
  }

  private beat(): void {
    const ws = this.ws;
    if (!ws) return;
    // 上一个 ping 还在等 pong：继续等它的超时，不重置计时器（否则 timeout 永远追不上）。
    if (this.pongTimer !== null) return;
    if (ws.readyState !== WebSocket.OPEN) {
      // 半开连接：socket 看着还在，其实早就不通了。
      this.forceClose(FORCE_CLOSE_CODE, "heartbeat not open");
      return;
    }
    try {
      ws.send(RELAY_PING);
    } catch {
      this.forceClose(FORCE_CLOSE_CODE, "send failed");
      return;
    }
    if (this.heartbeatTimeoutMs <= 0) return;
    this.pongTimer = setTimeout(() => {
      this.pongTimer = null;
      this.forceClose(FORCE_CLOSE_CODE, "heartbeat timeout");
    }, this.heartbeatTimeoutMs);
    this.pongTimer.unref?.();
  }

  /**
   * 主动判死：先正常 close，再挂一个兜底定时器。
   *
   * 死 socket 常常永远不派发 close 事件（对方机器断电、NAT 会话表过期），只靠
   * `ws.close()` 会让 `waitClosed()` 永不 resolve，外层重连逻辑因此停摆。
   */
  private forceClose(code: number, reason: string): void {
    this.clearTimers();
    const ws = this.ws;
    try {
      ws?.close(code, reason);
    } catch {
      // ignore
    }
    if (this.closeGraceMs <= 0) {
      this.ws = null;
      this.resolveClosed({ code, reason });
      return;
    }
    this.closeGraceTimer = setTimeout(() => {
      this.closeGraceTimer = null;
      this.ws = null;
      this.resolveClosed({ code, reason });
    }, this.closeGraceMs);
    this.closeGraceTimer?.unref?.();
  }

  private resolveClosed(info: CloseInfo): void {
    if (this.settledClose) return;
    this.settledClose = true;
    this.closeResolve?.(info);
  }

  private clearHeartbeatTimer(): void {
    if (this.heartbeatTimer) clearInterval(this.heartbeatTimer);
    this.heartbeatTimer = null;
  }

  private clearPongTimer(): void {
    if (this.pongTimer) clearTimeout(this.pongTimer);
    this.pongTimer = null;
  }

  private clearCloseGraceTimer(): void {
    if (this.closeGraceTimer) clearTimeout(this.closeGraceTimer);
    this.closeGraceTimer = null;
  }

  private clearTimers(): void {
    this.clearHeartbeatTimer();
    this.clearPongTimer();
    this.clearCloseGraceTimer();
  }

  get connected(): boolean {
    return this.ws?.readyState === WebSocket.OPEN;
  }

  close(code = 1000, reason = "shutdown"): void {
    this.clearTimers();
    try {
      this.ws?.close(code, reason);
    } catch {
      // ignore
    }
  }

  waitClosed(): Promise<CloseInfo> {
    return this.closedPromise;
  }
}
