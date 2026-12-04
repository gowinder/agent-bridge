import assert from "node:assert/strict";
import { test } from "node:test";
import { RELAY_PING, RELAY_PONG } from "@craftstead/protocol";
import { RelayClient } from "../dist/relay-client.js";

/**
 * 心跳测试不需要真中继：RelayClient 只用 `new WebSocket(url)` + 标准事件接口，
 * 换掉全局 WebSocket 就能精确控制「回不回 pong」「什么时候派发 close」。
 */
class FakeSocket {
  static OPEN = 1;
  static CONNECTING = 0;
  static CLOSING = 2;
  static CLOSED = 3;
  static instances = [];

  constructor(url) {
    this.url = url;
    this.readyState = FakeSocket.CONNECTING;
    this.sent = [];
    this.listeners = new Map();
    this.autoPong = true;
    /** 底层死 socket 的行为：close() 之后永远不派发 close 事件。 */
    this.suppressCloseEvent = false;
    /** 模拟写通道异常。 */
    this.failSends = false;
    FakeSocket.instances.push(this);
    queueMicrotask(() => {
      if (this.readyState !== FakeSocket.CONNECTING) return;
      this.readyState = FakeSocket.OPEN;
      this.emit("open", {});
    });
  }

  addEventListener(type, listener) {
    const list = this.listeners.get(type) ?? [];
    list.push(listener);
    this.listeners.set(type, list);
  }

  emit(type, event) {
    for (const listener of this.listeners.get(type) ?? []) listener(event);
  }

  send(data) {
    if (this.failSends) throw new Error("socket write failed");
    if (this.readyState !== FakeSocket.OPEN) throw new Error("socket is not open");
    this.sent.push(data);
    if (typeof data !== "string") return;
    if (data.includes('"hello"')) {
      queueMicrotask(() => {
        this.emit("message", {
          data: JSON.stringify({ v: 2, type: "ready", role: "bridge", bridgeOnline: true }),
        });
      });
      return;
    }
    if (data === RELAY_PING && this.autoPong) {
      queueMicrotask(() => this.emit("message", { data: RELAY_PONG }));
    }
  }

  close(code, reason) {
    if (this.readyState === FakeSocket.CLOSED) return;
    this.closedWith = { code, reason };
    this.readyState = FakeSocket.CLOSED;
    if (this.suppressCloseEvent) return;
    queueMicrotask(() => this.emit("close", { code, reason }));
  }

  pingCount() {
    return this.sent.filter((item) => item === RELAY_PING).length;
  }
}

function withFakeWebSocket(t) {
  const previous = globalThis.WebSocket;
  globalThis.WebSocket = FakeSocket;
  FakeSocket.instances = [];
  t.after(() => {
    globalThis.WebSocket = previous;
  });
}

const handlers = {
  onChannelOpen() {},
  onChannelClose() {},
  onPeerState() {},
  onFrame() {},
};

function makeClient(options) {
  return new RelayClient("https://relay.example", "room-1", "bridge-token", handlers, options);
}

/** `waitClosed()` 只有在 4000 兜底或 close 事件到达时才 resolve，超时说明实现僵死了。 */
async function within(promise, ms) {
  let timer;
  const timeout = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error(`未在 ${ms}ms 内完成`)), ms);
  });
  try {
    return await Promise.race([promise, timeout]);
  } finally {
    clearTimeout(timer);
  }
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

test("收到 RELAY_PONG 时心跳不断开连接", async (t) => {
  withFakeWebSocket(t);
  const client = makeClient({ heartbeatIntervalMs: 20, heartbeatTimeoutMs: 40, closeGraceMs: 10 });
  await client.connect();
  const socket = FakeSocket.instances.at(-1);
  assert.equal(client.connected, true);

  await sleep(140);
  assert.equal(client.connected, true, "回 pong 的连接不该被关掉");
  assert.ok(socket.pingCount() >= 3, `应已发出多次 ping，实际 ${socket.pingCount()}`);
  assert.equal(socket.readyState, FakeSocket.OPEN);

  client.close(1000, "done");
  const info = await within(client.waitClosed(), 500);
  assert.equal(info.code, 1000);
});

test("不回 RELAY_PONG 时以 4000/heartbeat timeout 强制关闭", async (t) => {
  withFakeWebSocket(t);
  const client = makeClient({ heartbeatIntervalMs: 20, heartbeatTimeoutMs: 40, closeGraceMs: 10 });
  await client.connect();
  const socket = FakeSocket.instances.at(-1);
  socket.autoPong = false;

  const info = await within(client.waitClosed(), 1_000);
  assert.equal(info.code, 4000);
  assert.equal(info.reason, "heartbeat timeout");
  assert.deepEqual(socket.closedWith, { code: 4000, reason: "heartbeat timeout" });
  assert.equal(client.connected, false);
});

test("底层 socket 不派发 close 事件时，closeGraceMs 兜底 resolve", async (t) => {
  withFakeWebSocket(t);
  const client = makeClient({ heartbeatIntervalMs: 20, heartbeatTimeoutMs: 30, closeGraceMs: 60 });
  await client.connect();
  const socket = FakeSocket.instances.at(-1);
  socket.autoPong = false;
  socket.suppressCloseEvent = true;

  const info = await within(client.waitClosed(), 1_000);
  assert.equal(info.code, 4000);
  assert.equal(info.reason, "heartbeat timeout");
});

test("close() 之后定时器全部清理，不再发 ping", async (t) => {
  withFakeWebSocket(t);
  const client = makeClient({ heartbeatIntervalMs: 20, heartbeatTimeoutMs: 40, closeGraceMs: 10 });
  await client.connect();
  const socket = FakeSocket.instances.at(-1);
  // 底层不再派发 close 事件：验证清理靠的是 close() 自己，而不是事件。
  socket.suppressCloseEvent = true;
  await sleep(60);

  client.close(1000, "shutdown");
  const sentAfterClose = socket.sent.length;
  // TS 的 private 只是编译期修饰，运行时就是普通字段：直接断言定时器句柄已置空。
  assert.equal(client.heartbeatTimer, null);
  assert.equal(client.pongTimer, null);
  assert.equal(client.closeGraceTimer, null);

  await sleep(120);
  assert.equal(socket.sent.length, sentAfterClose, "关闭后不该再有任何心跳写操作");
});

test("写通道抛错时立刻强制关闭，不静默僵死", async (t) => {
  withFakeWebSocket(t);
  const client = makeClient({ heartbeatIntervalMs: 0, heartbeatTimeoutMs: 0, closeGraceMs: 10 });
  await client.connect();
  const socket = FakeSocket.instances.at(-1);
  socket.failSends = true;

  client.send("0123456789abcdef0123456789abcdef", new Uint8Array([1, 2, 3]));
  const info = await within(client.waitClosed(), 500);
  assert.equal(info.code, 4000);
  assert.equal(info.reason, "send failed");
});

test("定时器 unref，不阻挡进程退出", async (t) => {
  withFakeWebSocket(t);
  const client = makeClient({ heartbeatIntervalMs: 20, heartbeatTimeoutMs: 20, closeGraceMs: 10 });
  await client.connect();
  const socket = FakeSocket.instances.at(-1);
  socket.autoPong = false;
  // 已经在跑的心跳若没有 unref，这里会挂住整个测试进程；能走到断言就说明是 unref 过的。
  const timer = client.heartbeatTimer;
  assert.ok(timer, "心跳定时器应已创建");
  assert.equal(typeof timer.unref, "function");
  client.close();
  await within(client.waitClosed(), 500);
});
