import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { EventEmitter, once } from "node:events";
import { existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { HostedSessionManager } from "../dist/hosted/manager.js";
import { PiSession } from "../dist/hosted/pi-session.js";
import { killProcess, markProcessGroup } from "../dist/hosted/process-group.js";

// 会话专属的 pi agent 目录从 PI_CODING_AGENT_DIR 取源目录：测试里指到临时目录，
// 别把真实的 ~/.pi/agent 链进来。
const PI_AGENT_SOURCE = mkdtempSync(join(tmpdir(), "pi-agent-source-"));
writeFileSync(join(PI_AGENT_SOURCE, "settings.json"), JSON.stringify({}));
process.env.PI_CODING_AGENT_DIR = PI_AGENT_SOURCE;

class FakeChild extends EventEmitter {
  constructor() {
    super();
    this.pid = 5150;
    this.chunks = [];
    this.signals = [];
    this.stdin = {
      write: (chunk) => {
        this.chunks.push(chunk);
        return true;
      },
      end: () => undefined,
    };
    this.stdout = new EventEmitter();
    this.stderr = new EventEmitter();
  }

  kill(signal = "SIGTERM") {
    this.signals.push(signal);
    this.emit("exit", 0, null);
    return true;
  }

  emitJson(payload) {
    this.stdout.emit("data", `${JSON.stringify(payload)}\n`);
  }

  /** 回一条命令响应：按类型找到最近一条没回过的命令，带上它的 id。 */
  reply(command, data, extra = {}) {
    const sent = this.writes().filter((item) => item.type === command);
    const last = sent[sent.length - 1];
    assert.ok(last, `没有发出 ${command} 命令`);
    this.emitJson({ id: last.id, type: "response", command, success: true, data, ...extra });
  }

  writes() {
    return this.chunks.map((chunk) => JSON.parse(chunk.trim()));
  }
}

function piHarness(registry) {
  const root = mkdtempSync(join(tmpdir(), "pi-hosted-test-"));
  const repo = join(root, "repo");
  const stateDir = join(root, "state");
  mkdirSync(repo);
  mkdirSync(stateDir);
  writeFileSync(join(stateDir, "hosted.json"), JSON.stringify({ dirs: [repo], idleTimeoutMs: 60_000 }));
  if (registry) {
    mkdirSync(join(stateDir, "hosted"));
    writeFileSync(join(stateDir, "hosted", "sessions.json"), JSON.stringify({ sessions: registry(repo) }));
  }
  const spawns = [];
  const spawnFn = (command, args, options) => {
    const child = new FakeChild();
    spawns.push({ command, args, options, child });
    return child;
  };
  process.env.AGENT_BRIDGE_PI_PATH = process.execPath;
  const manager = new HostedSessionManager({ stateDir, spawn: spawnFn });
  return { repo, stateDir, spawns, manager };
}

/** 命令是异步回执：等到子进程里真的出现了第 count 条这类命令再回。 */
async function waitForWrite(child, type, count = 1) {
  for (let attempt = 0; attempt < 200; attempt += 1) {
    const sent = child.writes().filter((item) => item.type === type);
    if (sent.length >= count) return sent[count - 1];
    await new Promise((resolve) => setImmediate(resolve));
  }
  throw new Error(`没有等到第 ${count} 条 ${type} 命令`);
}

/** 系统消息是异步写进转录的：等到它出现再断言。 */
async function waitForSystemMessage(manager, sessionId, pattern, timeoutMs = 2_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const list = manager.messagesFor(sessionId, { limit: 20 }).messages;
    const found = [...list]
      .reverse()
      .find((item) => item.role === "system" && pattern.test(item.blocks?.[0]?.text ?? ""));
    if (found) return found;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  throw new Error(`没有等到匹配 ${pattern} 的系统消息`);
}

function piHandlers() {
  const calls = [];
  const handler = (name) => (...args) => calls.push({ name, args });
  return {
    calls,
    handlers: {
      assistant: handler("assistant"),
      system: handler("system"),
      context: handler("context"),
      pending: handler("pending"),
      busy: handler("busy"),
      settled: handler("settled"),
      title: handler("title"),
      commands: handler("commands"),
      models: handler("models"),
      model: handler("model"),
      log: handler("log"),
    },
  };
}

test("creating a pi session starts rpc mode with the bridge session id", (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  assert.equal(h.spawns.length, 1);
  const { args, options } = h.spawns[0];
  assert.equal(args[0], "--mode");
  assert.equal(args[1], "rpc");
  assert.equal(args[args.indexOf("--session-id") + 1], session.sessionId.replace("hosted:", ""));
  assert.ok(args.includes("--approve"));
  assert.ok(!args.includes("--permission-mode"));
  // 防扫描准则写进会话专属 agent 目录的全局上下文（主会话与子代理都能读到），
  // 目录建得出来时不再重复塞一份到命令行。
  const agentDir = options.env.PI_CODING_AGENT_DIR;
  assert.ok(agentDir);
  assert.match(readFileSync(join(agentDir, "AGENTS.md"), "utf8"), /不要递归扫描用户主目录/);
  const settings = JSON.parse(readFileSync(join(agentDir, "settings.json"), "utf8"));
  assert.equal(settings.subagents.defaultInheritGlobalContext, true);
  assert.ok(!args.includes("--append-system-prompt"));
});

test("pi set_model switches in place without restarting the process", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi", model: "ncncapi/claude-opus-5-5" });
  const child = h.spawns[0].child;
  child.reply("get_state", { model: { provider: "ncncapi", id: "claude-opus-5-5" } });

  // 回合进行中也能换：pi 的 set_model 不等回合结束。
  child.emitJson({ type: "agent_start" });
  const pending = h.manager.setModel(session.sessionId, "group/dsgroup");
  const sent = child.writes().filter((item) => item.type === "set_model");
  assert.equal(sent.length, 1);
  assert.equal(sent[0].provider, "group");
  assert.equal(sent[0].modelId, "dsgroup");
  child.emitJson({
    id: sent[0].id,
    type: "response",
    command: "set_model",
    success: true,
    data: { provider: "group", id: "dsgroup" },
  });
  const switched = await pending;
  assert.equal(switched.model, "group/dsgroup");
  assert.equal(h.spawns.length, 1);
  assert.deepEqual(child.signals, []);
});

test("pi refusing a model surfaces the error and keeps the record", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi", model: "ncncapi/claude-opus-5-5" });
  const child = h.spawns[0].child;
  child.reply("get_state", { model: { provider: "ncncapi", id: "claude-opus-5-5" } });

  const pending = h.manager.setModel(session.sessionId, "group/dsgroup");
  const sent = child.writes().filter((item) => item.type === "set_model").at(-1);
  child.emitJson({
    id: sent.id,
    type: "response",
    command: "set_model",
    success: false,
    error: "Model not found: dsgroup",
  });
  await assert.rejects(pending, /pi 换模型失败：Model not found/);
  const kept = h.manager.sessions().find((item) => item.sessionId === session.sessionId);
  assert.equal(kept.model, "ncncapi/claude-opus-5-5");
  assert.deepEqual(child.signals, []);
});

test("pi session without a live process records the model for the next start", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  const child = h.spawns[0].child;
  child.kill("SIGTERM");

  const switched = await h.manager.setModel(session.sessionId, "group/dsgroup");
  assert.equal(switched.model, "group/dsgroup");
  // 下一条消息按新模型重启，--provider 与 --model 都带上。
  const before = h.spawns.length;
  await h.manager.send(session.sessionId, "继续");
  assert.equal(h.spawns.length, before + 1);
  const args = h.spawns.at(-1).args;
  assert.equal(args[args.indexOf("--provider") + 1], "group");
  assert.equal(args[args.indexOf("--model") + 1], "dsgroup");
});

test("/new asks pi for a new session and resumes it by file path", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  const child = h.spawns[0].child;
  child.reply("get_state", { sessionFile: "/state/sessions/old.jsonl" });

  const pending = h.manager.send(session.sessionId, "/new");
  await waitForWrite(child, "new_session");
  child.reply("new_session", {});
  // 新会话的 id 与文件都变了：回执之后 Bridge 要再问一遍 get_state 才能记住路径。
  const statesBefore = child.writes().filter((item) => item.type === "get_state").length;
  const asked = await waitForWrite(child, "get_state", statesBefore + 1);
  const sessionPath = "/state/sessions/2026-01-01T00-00-00-000Z_新会话.jsonl";
  child.emitJson({
    id: asked.id,
    type: "response",
    command: "get_state",
    success: true,
    data: { sessionFile: sessionPath },
  });
  await pending;

  assert.equal(child.writes().filter((item) => item.type === "prompt").length, 0);
  const messages = h.manager.messagesFor(session.sessionId, { limit: 20 }).messages;
  assert.equal(messages.at(-1).role, "system");
  assert.match(messages.at(-1).blocks[0].text, /已开始新会话/);
  const saved = JSON.parse(readFileSync(join(h.stateDir, "hosted", "sessions.json"), "utf8"));
  const record = saved.sessions.find((item) => item.id === session.sessionId.replace("hosted:", ""));
  assert.equal(record.piSessionPath, sessionPath);

  // 重启后按文件续写，否则会退回 `/new` 之前的历史。
  child.kill("SIGTERM");
  const before = h.spawns.length;
  await h.manager.send(session.sessionId, "继续");
  assert.equal(h.spawns.length, before + 1);
  const args = h.spawns.at(-1).args;
  assert.equal(args[args.indexOf("--session") + 1], sessionPath);
  assert.equal(args.includes("--session-id"), false);
});

test("/compact passes the user's instructions to pi", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  const child = h.spawns[0].child;

  const sent = await h.manager.send(session.sessionId, "/compact 关注代码改动");
  // 压缩要真跑一次模型，不能占住设备通道：send 必须先返回。
  assert.equal(sent.detail, "已在托管会话里执行命令");
  const compact = await waitForWrite(child, "compact");
  assert.equal(compact.customInstructions, "关注代码改动");
  child.reply("compact", { tokensBefore: 120_000, estimatedTokensAfter: 40_000 });
  await waitForSystemMessage(h.manager, session.sessionId, /120,000 → 40,000 tokens/);
  assert.equal(child.writes().filter((item) => item.type === "prompt").length, 0);
});

test("/session reports pi's own stats as a system message", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  const child = h.spawns[0].child;

  const pending = h.manager.send(session.sessionId, "/session");
  await waitForWrite(child, "get_session_stats");
  child.reply("get_session_stats", {
    userMessages: 3,
    toolCalls: 7,
    tokens: { total: 12_345 },
    cost: 0.0432,
    contextUsage: { percent: 18 },
  });
  await pending;

  const last = h.manager.messagesFor(session.sessionId, { limit: 20 }).messages.at(-1);
  assert.equal(last.role, "system");
  assert.match(last.blocks[0].text, /用户消息 3 条、工具调用 7 次/);
  assert.match(last.blocks[0].text, /12,345 tokens/);
  assert.match(last.blocks[0].text, /上下文占用 18%/);
});

test("commands outside the bridge list still go to the model as plain text", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  const child = h.spawns[0].child;

  await h.manager.send(session.sessionId, "/tree");
  // `/tree` 依赖终端交互，Bridge 不能吞掉它：整行按普通用户消息发给 pi。
  const prompts = child.writes().filter((item) => item.type === "prompt");
  assert.equal(prompts.length, 1);
  assert.equal(prompts[0].message, "/tree");
  assert.equal(child.writes().filter((item) => item.type === "new_session").length, 0);
  const last = h.manager.messagesFor(session.sessionId, { limit: 20 }).messages.at(-1);
  assert.equal(last.role, "user");
  assert.equal(last.blocks[0].text, "/tree");
});

test("/new is refused while a turn is running", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  const child = h.spawns[0].child;
  child.emitJson({ type: "agent_start" });

  await h.manager.send(session.sessionId, "/new");
  assert.equal(child.writes().filter((item) => item.type === "new_session").length, 0);
  assert.equal(child.writes().filter((item) => item.type === "prompt").length, 0);
  const last = h.manager.messagesFor(session.sessionId, { limit: 20 }).messages.at(-1);
  assert.equal(last.role, "system");
  assert.match(last.blocks[0].text, /还在跑，等它结束再 \/new/);
});

test("registry resumes only from a usable pi session path", async (t) => {
  const h = piHarness((repo) => [
    { id: "good", cwd: repo, agent: "pi", piSessionPath: "/state/sessions/good.jsonl" },
    // 非绝对路径与夹带换行的都不可信，当成没写过，回到 --session-id。
    { id: "relative", cwd: repo, agent: "pi", piSessionPath: "sessions/relative.jsonl" },
    { id: "newline", cwd: repo, agent: "pi", piSessionPath: "/state/sessions/bad\n.jsonl" },
  ]);
  t.after(() => h.manager.dispose());

  await h.manager.send("hosted:good", "继续");
  assert.equal(h.spawns[0].args[h.spawns[0].args.indexOf("--session") + 1], "/state/sessions/good.jsonl");

  await h.manager.send("hosted:relative", "继续");
  const relative = h.spawns.at(-1).args;
  assert.equal(relative[relative.indexOf("--session-id") + 1], "relative");
  assert.equal(relative.includes("--session"), false);

  await h.manager.send("hosted:newline", "继续");
  const newline = h.spawns.at(-1).args;
  assert.equal(newline[newline.indexOf("--session-id") + 1], "newline");
  assert.equal(newline.includes("--session"), false);
});

test("pi sessions report pi as the hosting CLI, legacy records fall back to claude", (t) => {
  // 老记录没有 agent 字段，那是只有 Claude Code 的时代留下的。
  const h = piHarness((repo) => [{ id: "legacy", cwd: repo, title: "旧会话", permissionMode: "manual", createdAt: 1, updatedAt: 1 }]);
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  assert.equal(h.manager.session(session.sessionId)?.hostedAgent, "pi");
  assert.equal(h.manager.sessions().find((item) => item.sessionId === "hosted:legacy")?.hostedAgent, "claude");
});

test("a pi session remembers its own options next to claude's", (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  h.manager.create({
    path: h.repo,
    agent: "pi",
    model: "ncncapi/claude-opus-5-5",
    thinking: "high",
    subagentModel: "ncncapi/claude-haiku-4-5",
    subagentThinking: "low",
  });
  const config = JSON.parse(readFileSync(join(h.stateDir, "hosted.json"), "utf8"));
  assert.deepEqual(config.lastCreate, {
    agent: "pi",
    permissionMode: "manual",
    piModel: "ncncapi/claude-opus-5-5",
    piThinking: "high",
    subagentModel: "ncncapi/claude-haiku-4-5",
    subagentThinking: "low",
  });
});

test("switching engines keeps the other engine's remembered options", (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  // 先建一个 Claude Code 会话，记下权限模式与模型。
  h.manager.create({ path: h.repo, permissionMode: "acceptEdits", model: "claude-opus-5-5" });
  // 再建 pi 会话：它没有权限模式，不能把 claude 记下的值冲掉。
  h.manager.create({ path: h.repo, agent: "pi", model: "ncncapi/claude-sonnet-4-5" });
  const config = JSON.parse(readFileSync(join(h.stateDir, "hosted.json"), "utf8"));
  assert.deepEqual(config.lastCreate, {
    agent: "pi",
    permissionMode: "acceptEdits",
    model: "claude-opus-5-5",
    piModel: "ncncapi/claude-sonnet-4-5",
  });
});

test("pi sessions advertise the commands the bridge handles itself", (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  const child = h.spawns[0].child;
  // pi 只报自己的扩展与模板命令，Bridge 接住的那几条由它补上，网页才看得到。
  child.reply("get_commands", { commands: [{ name: "design" }] });
  assert.deepEqual(h.manager.messagesFor(session.sessionId, { limit: 1 }).slashCommands, [
    "design",
    "compact",
    "export",
    "model",
    "name",
    "new",
    "session",
    "thinking",
    "quit",
  ]);
});

test("/model switches the pi session through its native set_model", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  const child = h.spawns[0].child;

  const pending = h.manager.send(session.sessionId, "/model group/dsgroup");
  const sent = await waitForWrite(child, "set_model");
  assert.equal(sent.provider, "group");
  assert.equal(sent.modelId, "dsgroup");
  child.emitJson({
    id: sent.id,
    type: "response",
    command: "set_model",
    success: true,
    data: { provider: "group", id: "dsgroup" },
  });
  await pending;
  await waitForSystemMessage(h.manager, session.sessionId, /模型已换成 group\/dsgroup/);
  assert.equal(child.writes().filter((item) => item.type === "prompt").length, 0);
});

test("/thinking forwards a known level and rejects an unknown one", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  const child = h.spawns[0].child;

  const first = h.manager.send(session.sessionId, "/thinking high");
  const sent = await waitForWrite(child, "set_thinking_level");
  assert.equal(sent.level, "high");
  child.reply("set_thinking_level", {});
  await first;
  await waitForSystemMessage(h.manager, session.sessionId, /思考等级已设为 high/);

  await h.manager.send(session.sessionId, "/thinking ultra");
  assert.equal(child.writes().filter((item) => item.type === "set_thinking_level").length, 1);
  await waitForSystemMessage(h.manager, session.sessionId, /不支持的思考等级/);
  assert.equal(child.writes().filter((item) => item.type === "prompt").length, 0);
});

test("/name renames the session in pi and in the record", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  const child = h.spawns[0].child;

  const pending = h.manager.send(session.sessionId, "/name 新名字");
  const sent = await waitForWrite(child, "set_session_name");
  assert.equal(sent.name, "新名字");
  child.reply("set_session_name", {});
  await pending;
  await waitForSystemMessage(h.manager, session.sessionId, /已改名为「新名字」/);
  assert.equal(h.manager.sessions().find((item) => item.sessionId === session.sessionId).title, "新名字");
});

test("/export keeps the output inside the session working directory", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  const child = h.spawns[0].child;

  await h.manager.send(session.sessionId, "/export ../escape.html");
  assert.equal(child.writes().filter((item) => item.type === "export_html").length, 0);
  await waitForSystemMessage(h.manager, session.sessionId, /必须在这个会话的工作目录里/);

  const pending = h.manager.send(session.sessionId, "/export out.html");
  const sent = await waitForWrite(child, "export_html");
  // 记录的 cwd 是 canonical 过的（macOS 下 /var 会变成 /private/var），两边对齐再比。
  const root = realpathSync(h.repo);
  assert.equal(sent.outputPath, join(root, "out.html"));
  child.reply("export_html", { path: join(root, "out.html") });
  await pending;
  await waitForSystemMessage(h.manager, session.sessionId, /已导出到/);
  assert.equal(child.writes().filter((item) => item.type === "prompt").length, 0);
});

test("/quit stops the hosted process", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  const child = h.spawns[0].child;

  await h.manager.send(session.sessionId, "/quit");
  assert.ok(child.signals.includes("SIGTERM"));
  await waitForSystemMessage(h.manager, session.sessionId, /已停掉托管进程/);
});

test("/new fails loudly when pi does not report a session file", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  const child = h.spawns[0].child;

  const pending = h.manager.send(session.sessionId, "/new");
  await waitForWrite(child, "new_session");
  child.reply("new_session", {});
  // prime 那条 get_state 之后才是新建会话的这一条。
  const asked = await waitForWrite(child, "get_state", 2);
  child.emitJson({ id: asked.id, type: "response", command: "get_state", success: true, data: {} });
  await pending;
  await waitForSystemMessage(h.manager, session.sessionId, /没有报回新的会话文件/);

  const saved = JSON.parse(readFileSync(join(h.stateDir, "hosted", "sessions.json"), "utf8"));
  const record = saved.sessions.find((item) => item.id === session.sessionId.replace("hosted:", ""));
  assert.equal(record.piSessionPath, undefined);
});

test("slash commands are not answered into a pending extension dialog", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  const child = h.spawns[0].child;

  child.emitJson({
    type: "extension_ui_request",
    id: "ui-1",
    method: "select",
    title: "选一个",
    options: ["A", "B"],
  });
  await h.manager.send(session.sessionId, "/new");
  assert.equal(child.writes().filter((item) => item.type === "new_session").length, 0);
  assert.equal(child.writes().filter((item) => item.type === "extension_ui_response").length, 0);
  await waitForSystemMessage(h.manager, session.sessionId, /正在等你回答/);
});

test("an extension command with the same name wins over the bridge command", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  const child = h.spawns[0].child;

  child.reply("get_commands", { commands: [{ name: "compact" }] });
  await new Promise((resolve) => setImmediate(resolve));
  await h.manager.send(session.sessionId, "/compact 交给扩展");
  assert.equal(child.writes().filter((item) => item.type === "compact").length, 0);
  const prompts = child.writes().filter((item) => item.type === "prompt");
  assert.equal(prompts.length, 1);
  assert.equal(prompts[0].message, "/compact 交给扩展");
});

test("PiSession answers extension dialogs and parses assistant turns", () => {
  const written = [];
  const { calls, handlers } = piHandlers();
  const pi = new PiSession((line) => written.push(JSON.parse(line)), handlers);

  pi.feed(`${JSON.stringify({ type: "extension_ui_request", id: "ui-1", method: "select", title: "选一个", options: ["a", "b"] })}\n`);
  const pending = calls.find((call) => call.name === "pending");
  assert.equal(pending.args[0].id, "ui-1");

  pi.answer(pending.args[0], "b");
  assert.deepEqual(written.at(-1), { type: "extension_ui_response", id: "ui-1", value: "b" });

  pi.feed(
    `${JSON.stringify({
      type: "message_end",
      message: { role: "assistant", model: { provider: "group", id: "dsgroup" }, content: [{ type: "text", text: "好了" }] },
    })}\n`,
  );
  const assistant = calls.find((call) => call.name === "assistant");
  assert.deepEqual(assistant.args[0], [{ type: "text", text: "好了" }]);
});

test("pi context reports the model's own window instead of a 200k guess", () => {
  const written = [];
  const { calls, handlers } = piHandlers();
  const pi = new PiSession((line) => written.push(JSON.parse(line)), handlers);
  pi.prime();
  const request = written.find((item) => item.type === "get_available_models");
  pi.feed(
    `${JSON.stringify({
      id: request.id,
      type: "response",
      command: "get_available_models",
      success: true,
      data: { models: [{ provider: "codex", id: "gpt-6.1-sol", name: "6.1 sol", contextWindow: 500_000 }] },
    })}\n`,
  );
  pi.feed(
    `${JSON.stringify({
      type: "message_end",
      message: {
        role: "assistant",
        provider: "codex",
        model: "gpt-6.1-sol",
        content: [{ type: "text", text: "好了" }],
        usage: { input: 270, cacheRead: 188_288, cacheWrite: 0, output: 706 },
      },
    })}\n`,
  );
  const context = calls.find((call) => call.name === "context").args[0];
  assert.equal(context.windowTokens, 500_000);
  assert.equal(context.windowEstimated, undefined);
  assert.equal(context.model, "codex/gpt-6.1-sol");
  assert.equal(context.usedTokens, 188_558);
});

test("pi session rail lists its background subagent runs", (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  const piId = session.sessionId.replace("hosted:", "");

  const root = mkdtempSync(join(tmpdir(), "pi-subagents-test-"));
  const runs = join(root, "async-subagent-runs");
  const now = Date.now();
  writeRun(runs, "run-done", {
    sessionId: piId,
    state: "complete",
    startedAt: now - 60_000,
    lastActivityAt: now - 50_000,
    steps: [{ agent: "scout", sessionName: "scout: 数一下目录" }],
  });
  writeRun(runs, "run-live", {
    sessionId: piId,
    state: "running",
    startedAt: now - 5_000,
    lastActivityAt: now - 1_000,
    currentStep: 1,
    steps: [{ agent: "scout" }, { agent: "builder", sessionName: "builder: 写报告" }],
  });
  // 跑很久的工具调用不会重写 status.json：进程还活着就必须算在跑，别按文件年龄判。
  writeRun(runs, "run-slow", {
    sessionId: piId,
    state: "running",
    pid: process.pid,
    startedAt: now - 40 * 60_000,
    lastActivityAt: now - 30 * 60_000,
    steps: [{ agent: "builder", sessionName: "builder: 长任务" }],
  });
  // paused 是终态（pi-subagents 的 terminalState 也这么算），不该一直显示在跑。
  writeRun(runs, "run-paused", {
    sessionId: piId,
    state: "paused",
    startedAt: now - 30_000,
    lastActivityAt: now - 1_000,
    steps: [{ agent: "tester" }],
  });
  // 真实 pi-subagents 记的是会话文件绝对路径，不是裸 id。
  writeRun(runs, "run-path", {
    sessionId: `/state/sessions/--repo--/2026-11-13T22-45-14-079Z_${piId}.jsonl`,
    state: "complete",
    startedAt: now - 120_000,
    lastActivityAt: now - 110_000,
    steps: [{ agent: "reviewer" }],
  });
  // 别的会话的 run 不能混进来。
  writeRun(runs, "run-other", { sessionId: "another-session", state: "running", steps: [{ agent: "scout" }] });
  writeRun(runs, "run-other-path", { sessionId: "/tmp/sessions/2026-11-13T00-00-00-000Z_another-session.jsonl" });

  const previous = process.env.PI_SUBAGENTS_TEMP_ROOT;
  process.env.PI_SUBAGENTS_TEMP_ROOT = root;
  t.after(() => {
    if (previous === undefined) delete process.env.PI_SUBAGENTS_TEMP_ROOT;
    else process.env.PI_SUBAGENTS_TEMP_ROOT = previous;
  });

  const tasks = h.manager.rail(session.sessionId).tasks;
  assert.deepEqual(
    tasks.map((task) => [task.taskId, task.status, task.agentType, task.name]),
    [
      ["run-live", "running", "builder", "builder: 写报告"],
      ["run-paused", "done", "tester", "tester"],
      ["run-done", "done", "scout", "scout: 数一下目录"],
      ["run-path", "done", "reviewer", "reviewer"],
      // 文件时间早于 10 分钟，但 pid 还活着：长工具调用期间 status.json 不重写。
      ["run-slow", "running", "builder", "builder: 长任务"],
    ],
  );
  assert.equal(tasks[0].detail, "2 步 · 第 2 步");
});

test("后台子代理还在跑时，托管会话仍算运行中", (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const running = h.manager.create({ path: h.repo, agent: "pi" });
  const idle = h.manager.create({ path: h.repo, agent: "pi" });

  const root = mkdtempSync(join(tmpdir(), "pi-subagents-busy-"));
  const runs = join(root, "async-subagent-runs");
  const now = Date.now();
  // 主 agent 已经说完话（没有进程、RPC 也不再报 busy），但子代理还在干活。
  writeRun(runs, "run-live", {
    sessionId: running.sessionId.replace("hosted:", ""),
    state: "running",
    startedAt: now - 5_000,
    lastActivityAt: now - 1_000,
    steps: [{ agent: "builder", sessionName: "builder: 写报告" }],
  });
  writeRun(runs, "run-done", {
    sessionId: idle.sessionId.replace("hosted:", ""),
    state: "complete",
    startedAt: now - 60_000,
    lastActivityAt: now - 50_000,
    steps: [{ agent: "scout" }],
  });

  const previous = process.env.PI_SUBAGENTS_TEMP_ROOT;
  process.env.PI_SUBAGENTS_TEMP_ROOT = root;
  t.after(() => {
    if (previous === undefined) delete process.env.PI_SUBAGENTS_TEMP_ROOT;
    else process.env.PI_SUBAGENTS_TEMP_ROOT = previous;
  });

  assert.equal(h.manager.session(running.sessionId)?.busy, true);
  assert.equal(h.manager.messagesFor(running.sessionId, { limit: 20 }).busy, true);
  // 后台 run 已经结束的会话不该一直显示在跑。
  assert.equal(h.manager.session(idle.sessionId)?.busy, false);
});

test("/new 之后的会话按 pi 新 id 认后台子代理", async (t) => {
  const sessionPath = "/state/sessions/2026-01-01T00-00-00-000Z_pi-new-id.jsonl";
  const h = piHarness((repo) => [
    { id: "hosted-id", cwd: repo, agent: "pi", title: "新会话", piSessionPath: sessionPath },
  ]);
  t.after(() => h.manager.dispose());

  const root = mkdtempSync(join(tmpdir(), "pi-subagents-new-"));
  const runs = join(root, "async-subagent-runs");
  const now = Date.now();
  // 真实 status.json 记的是会话文件绝对路径，而 /new 之后 record.id 已经对不上了。
  writeRun(runs, "run-new", {
    sessionId: sessionPath,
    state: "running",
    startedAt: now - 5_000,
    lastActivityAt: now - 1_000,
    steps: [{ agent: "scout", sessionName: "scout: 数一下目录" }],
  });

  const previous = process.env.PI_SUBAGENTS_TEMP_ROOT;
  process.env.PI_SUBAGENTS_TEMP_ROOT = root;
  t.after(() => {
    if (previous === undefined) delete process.env.PI_SUBAGENTS_TEMP_ROOT;
    else process.env.PI_SUBAGENTS_TEMP_ROOT = previous;
  });

  // 先把进程拉起来：/new 之后 record.id 与 pi 的会话 id 已经不是同一个了。
  await h.manager.send("hosted:hosted-id", "继续");
  const child = h.spawns[0].child;
  // 主回合收尾，RPC 的 busy 归零；后台子代理还在跑，会话仍然算运行中。
  child.emitJson({ type: "agent_settled", aborted: false });
  assert.equal(h.manager.session("hosted:hosted-id")?.busy, true);
  assert.deepEqual(
    h.manager.rail("hosted:hosted-id").tasks.map((task) => [task.taskId, task.status]),
    [["run-new", "running"]],
  );
});

test("后台子代理还在跑时点停止会停掉进程", async (t) => {
  const h = piHarness((repo) => [{ id: "bg", cwd: repo, agent: "pi", title: "后台", createdAt: 1, updatedAt: 1 }]);
  t.after(() => h.manager.dispose());

  const root = mkdtempSync(join(tmpdir(), "pi-subagents-stop-"));
  const runs = join(root, "async-subagent-runs");
  const now = Date.now();
  writeRun(runs, "run-live", {
    sessionId: "bg",
    state: "running",
    startedAt: now - 5_000,
    lastActivityAt: now - 1_000,
    steps: [{ agent: "builder" }],
  });

  const previous = process.env.PI_SUBAGENTS_TEMP_ROOT;
  process.env.PI_SUBAGENTS_TEMP_ROOT = root;
  t.after(() => {
    if (previous === undefined) delete process.env.PI_SUBAGENTS_TEMP_ROOT;
    else process.env.PI_SUBAGENTS_TEMP_ROOT = previous;
  });

  await h.manager.send("hosted:bg", "继续");
  const child = h.spawns[0].child;
  child.emitJson({ type: "agent_settled", aborted: false });
  assert.equal(h.manager.session("hosted:bg")?.busy, true);

  // 主回合已经收尾，abort 停不掉进程内的后台 run，只能把进程停掉。
  assert.equal(h.manager.interrupt("hosted:bg").interrupted, true);
  assert.ok(child.signals.includes("SIGTERM"));
  assert.equal(h.manager.session("hosted:bg")?.busy, false);
  const last = h.manager.messagesFor("hosted:bg", { limit: 20 }).messages.at(-1);
  assert.equal(last.role, "system");
  assert.match(last.blocks[0].text, /已停止后台子代理/);
});

test("runner 进程没了，停在那儿的 running run 不再算在跑", (t) => {
  const h = piHarness((repo) => [{ id: "dead", cwd: repo, agent: "pi", title: "停掉的", createdAt: 1, updatedAt: 1 }]);
  t.after(() => h.manager.dispose());

  const root = mkdtempSync(join(tmpdir(), "pi-subagents-dead-"));
  const runs = join(root, "async-subagent-runs");
  const now = Date.now();
  // 用户停掉后台子代理后 status.json 会永远停在 running：pid 不在了就别再显示在跑。
  writeRun(runs, "run-dead", {
    sessionId: "dead",
    state: "running",
    pid: 4_194_303,
    startedAt: now - 60_000,
    lastActivityAt: now - 1_000,
    steps: [{ agent: "builder" }],
  });

  const previous = process.env.PI_SUBAGENTS_TEMP_ROOT;
  process.env.PI_SUBAGENTS_TEMP_ROOT = root;
  t.after(() => {
    if (previous === undefined) delete process.env.PI_SUBAGENTS_TEMP_ROOT;
    else process.env.PI_SUBAGENTS_TEMP_ROOT = previous;
  });

  assert.equal(h.manager.rail("hosted:dead").tasks[0].status, "done");
});

test("/new 之后的会话也能打开后台子代理记录", (t) => {
  const sessionPath = "/state/sessions/2026-01-01T00-00-00-000Z_pi-new-id.jsonl";
  const h = piHarness((repo) => [
    { id: "hosted-id", cwd: repo, agent: "pi", title: "新会话", createdAt: 1, updatedAt: 1, piSessionPath: sessionPath },
  ]);
  t.after(() => h.manager.dispose());

  const root = mkdtempSync(join(tmpdir(), "pi-subagents-msgs-"));
  const runs = join(root, "async-subagent-runs");
  // run 记在 pi 的新会话 id 下，rail 列得出来，点开也得读得到。
  writeRun(runs, "run-new", { sessionId: sessionPath, state: "complete", steps: [{ agent: "scout" }] });
  writeFileSync(
    join(runs, "run-new", "events.jsonl"),
    `${JSON.stringify({
      type: "message_end",
      message: { role: "assistant", content: [{ type: "text", text: "做完了" }], timestamp: 1 },
    })}\n`,
  );

  const previous = process.env.PI_SUBAGENTS_TEMP_ROOT;
  process.env.PI_SUBAGENTS_TEMP_ROOT = root;
  t.after(() => {
    if (previous === undefined) delete process.env.PI_SUBAGENTS_TEMP_ROOT;
    else process.env.PI_SUBAGENTS_TEMP_ROOT = previous;
  });

  const page = h.manager.taskMessages("hosted:hosted-id", "run-new", { limit: 10 });
  assert.equal(page.messages.at(-1).blocks[0].text, "做完了");
});

/** 假装用户的 pi agent 目录：真实目录里只有一个 settings.json 和一个 npm 包目录。 */
function fakeAgentDir(stateDir) {
  const source = join(stateDir, "pi-source");
  mkdirSync(join(source, "npm", "pi-subagents"), { recursive: true });
  writeFileSync(
    join(source, "settings.json"),
    JSON.stringify({ packages: ["npm:pi-subagents"], subagents: { defaultModel: "a/b" } }),
  );
  return source;
}

function withAgentDir(t, source) {
  const previous = process.env.PI_CODING_AGENT_DIR;
  process.env.PI_CODING_AGENT_DIR = source;
  t.after(() => {
    if (previous === undefined) delete process.env.PI_CODING_AGENT_DIR;
    else process.env.PI_CODING_AGENT_DIR = previous;
  });
}

function readSubagentModel(dir) {
  return JSON.parse(readFileSync(join(dir, "settings.json"), "utf8")).subagents.defaultModel;
}

test("pi subagent model gets its own agent dir instead of touching the user's", (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const source = fakeAgentDir(h.stateDir);
  withAgentDir(t, source);

  const session = h.manager.create({ path: h.repo, agent: "pi", subagentModel: "group/dsgroup" });
  const dir = h.spawns[0].options.env.PI_CODING_AGENT_DIR;
  assert.equal(dir, join(h.stateDir, "pi-agent", session.sessionId.replace("hosted:", "")));
  assert.equal(readSubagentModel(dir), "group/dsgroup");
  // 其余设置原样带过去，否则用户的 packages 等配置会丢。
  assert.deepEqual(JSON.parse(readFileSync(join(dir, "settings.json"), "utf8")).packages, ["npm:pi-subagents"]);
  // npm 必须是真目录（子项软链）：整目录软链过去 pi 会当成没装扩展。
  assert.ok(lstatSync(join(dir, "npm")).isDirectory());
  assert.equal(session.subagentModel, "group/dsgroup");
  assert.equal(h.manager.models(session.sessionId).subagentModel, "group/dsgroup");
  assert.equal(h.manager.models(session.sessionId).canSwitchSubagent, true);
  const rail = h.manager.rail(session.sessionId).environment;
  assert.equal(rail.find((row) => row.label === "子代理模型")?.value, "group/dsgroup");
});

test("pi thinking levels go to --thinking and the subagent settings", (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const source = fakeAgentDir(h.stateDir);
  withAgentDir(t, source);

  const session = h.manager.create({
    path: h.repo,
    agent: "pi",
    model: "deepseek/deepseek-flash",
    thinking: "High",
    subagentModel: "group/dsgroup",
    subagentThinking: "low",
  });
  const { args } = h.spawns[0];
  assert.equal(args[args.indexOf("--thinking") + 1], "high");
  const settings = JSON.parse(readFileSync(join(h.spawns[0].options.env.PI_CODING_AGENT_DIR, "settings.json"), "utf8"));
  assert.equal(settings.subagents.defaultModel, "group/dsgroup");
  assert.equal(settings.subagents.defaultThinking, "low");
  // 只设思考等级时模型仍沿用用户自己的 settings.json。
  const onlyThinking = h.manager.create({ path: h.repo, agent: "pi", subagentThinking: "medium" });
  const dir = h.spawns.at(-1).options.env.PI_CODING_AGENT_DIR;
  assert.equal(dir, join(h.stateDir, "pi-agent", onlyThinking.sessionId.replace("hosted:", "")));
  const copied = JSON.parse(readFileSync(join(dir, "settings.json"), "utf8"));
  assert.equal(copied.subagents.defaultModel, "a/b");
  assert.equal(copied.subagents.defaultThinking, "medium");

  const rail = h.manager.rail(session.sessionId).environment;
  assert.equal(rail.find((row) => row.label === "思考等级")?.value, "high");
  assert.equal(rail.find((row) => row.label === "子代理思考等级")?.value, "low");

  // 登记表里留着，Bridge 重启后还在。
  const saved = JSON.parse(readFileSync(join(h.stateDir, "hosted", "sessions.json"), "utf8"));
  const record = saved.sessions.find((item) => item.id === session.sessionId.replace("hosted:", ""));
  assert.equal(record.thinking, "high");
  assert.equal(record.subagentThinking, "low");
});

test("pi refuses unknown thinking levels", (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  withAgentDir(t, fakeAgentDir(h.stateDir));
  assert.throws(() => h.manager.create({ path: h.repo, agent: "pi", thinking: "ultra" }), /思考等级/);
  assert.throws(() => h.manager.create({ path: h.repo, agent: "pi", subagentThinking: "ultra" }), /思考等级/);
});

test("the thinking level can be switched from the web without restarting pi", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  withAgentDir(t, fakeAgentDir(h.stateDir));
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  const child = h.spawns.at(-1).child;

  const info = h.manager.models(session.sessionId);
  assert.equal(info.canSwitchThinking, true);
  assert.equal(info.canSwitchSubagentThinking, true);
  assert.deepEqual(info.thinkingLevels, ["off", "minimal", "low", "medium", "high", "xhigh", "max"]);
  assert.equal(info.thinking, undefined);

  const switching = h.manager.setThinking(session.sessionId, "high");
  const sent = await waitForWrite(child, "set_thinking_level");
  assert.equal(sent.level, "high");
  child.reply("set_thinking_level", {});
  await switching;
  // 进程不用停：pi 的 RPC 直接改，网页上的当前值立刻跟着变。
  assert.deepEqual(child.signals, []);
  assert.equal(h.manager.models(session.sessionId).thinking, "high");
  assert.equal(h.manager.rail(session.sessionId).environment.find((row) => row.label === "思考等级")?.value, "high");

  await assert.rejects(h.manager.setThinking(session.sessionId, "ultra"), /思考等级/);
});

test("clearing the thinking level restarts pi without --thinking", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  withAgentDir(t, fakeAgentDir(h.stateDir));
  const session = h.manager.create({ path: h.repo, agent: "pi", thinking: "high" });
  assert.equal(h.spawns[0].args[h.spawns[0].args.indexOf("--thinking") + 1], "high");

  await h.manager.setThinking(session.sessionId, null);
  await h.manager.send(session.sessionId, "继续");
  // 改回跟随 pi 设置只能靠重启进程：新进程不带 --thinking。
  assert.equal(h.spawns.at(-1).args.includes("--thinking"), false);
  assert.equal(h.manager.models(session.sessionId).thinking, undefined);
});

test("the subagent thinking level is written to the session agent dir", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const source = fakeAgentDir(h.stateDir);
  withAgentDir(t, source);
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  // 即使什么都没覆盖，也要建会话专属目录：防扫描准则放在它的 AGENTS.md 里。
  const first = h.spawns[0].options.env.PI_CODING_AGENT_DIR;
  assert.notEqual(first, source);
  assert.match(readFileSync(join(first, "AGENTS.md"), "utf8"), /不要递归扫描用户主目录/);

  await h.manager.setSubagentThinking(session.sessionId, "xhigh");
  await h.manager.send(session.sessionId, "继续");
  const dir = h.spawns.at(-1).options.env.PI_CODING_AGENT_DIR;
  const settings = JSON.parse(readFileSync(join(dir, "settings.json"), "utf8"));
  assert.equal(settings.subagents.defaultThinking, "xhigh");
  assert.equal(h.manager.models(session.sessionId).subagentThinking, "xhigh");

  // 清掉之后不再写 thinking，但目录留着（防扫描准则不能跟着丢）。
  h.spawns.at(-1).child.kill("SIGTERM");
  await h.manager.setSubagentThinking(session.sessionId, null);
  assert.ok(existsSync(dir));
  const cleared = JSON.parse(readFileSync(join(dir, "settings.json"), "utf8"));
  assert.equal(cleared.subagents?.defaultThinking, undefined);
  assert.ok(existsSync(join(dir, "AGENTS.md")));
  assert.equal(h.manager.models(session.sessionId).subagentThinking, undefined);
});

test("thinking levels are pi only", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  withAgentDir(t, fakeAgentDir(h.stateDir));
  const claude = h.manager.create({ path: h.repo });
  await assert.rejects(h.manager.setThinking(claude.sessionId, "high"), /只有 pi/);
  await assert.rejects(h.manager.setSubagentThinking(claude.sessionId, "high"), /只有 pi/);
  const info = h.manager.models(claude.sessionId);
  assert.equal(info.canSwitchThinking, undefined);
  assert.equal(info.thinkingLevels, undefined);
});

test("user's own global context file wins, guard falls back to the CLI flag", (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const source = fakeAgentDir(h.stateDir);
  writeFileSync(join(source, "AGENTS.md"), "用户自己的规则\n");
  withAgentDir(t, source);
  h.manager.create({ path: h.repo, agent: "pi" });
  const { args } = h.spawns[0];
  // 用户文件不能被盖掉，但准则也不能因此丢掉：改用命令行旗标（只覆盖主会话）。
  const guard = args.indexOf("--append-system-prompt");
  assert.ok(guard >= 0);
  assert.match(args[guard + 1], /不要递归扫描用户主目录/);
});

test("changing the subagent model restarts the idle pi process with the new setting", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const source = fakeAgentDir(h.stateDir);
  withAgentDir(t, source);
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  // 窗口未知、也没设子代理模型时也建目录：防扫描准则写在它的 AGENTS.md 里。
  assert.notEqual(h.spawns[0].options.env.PI_CODING_AGENT_DIR, source);

  const updated = await h.manager.setSubagentModel(session.sessionId, "group/dsgroup");
  assert.equal(updated.subagentModel, "group/dsgroup");
  const before = h.spawns.length;
  await h.manager.send(session.sessionId, "继续");
  assert.equal(h.spawns.length, before + 1);
  const dir = h.spawns.at(-1).options.env.PI_CODING_AGENT_DIR;
  assert.equal(readSubagentModel(dir), "group/dsgroup");

  // 清掉子代理模型：目录留着（防扫描准则不能跟着丢），但不再覆盖 defaultModel。
  h.spawns.at(-1).child.kill("SIGTERM");
  await h.manager.setSubagentModel(session.sessionId, null);
  assert.ok(existsSync(dir));
  // 不再覆盖，回落到用户 settings.json 里的 defaultModel（a/b）。
  assert.equal(readSubagentModel(dir), "a/b");
  assert.equal(h.manager.sessions().find((item) => item.sessionId === session.sessionId).subagentModel, undefined);
});

test("subagent model is refused for claude sessions and while a turn is running", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  withAgentDir(t, fakeAgentDir(h.stateDir));
  const claude = h.manager.create({ path: h.repo });
  await assert.rejects(h.manager.setSubagentModel(claude.sessionId, "group/dsgroup"), /只有 pi/);

  const pi = h.manager.create({ path: h.repo, agent: "pi" });
  const child = h.spawns.at(-1).child;
  child.emitJson({ type: "agent_start" });
  await assert.rejects(h.manager.setSubagentModel(pi.sessionId, "group/dsgroup"), /还在跑/);
  assert.deepEqual(child.signals, []);
});

test("pi compaction trigger percent is translated into pi's reserve tokens", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const source = fakeAgentDir(h.stateDir);
  // 用户自己已经配了别的压缩项，改触发点只能覆盖 reserveTokens。
  writeFileSync(
    join(source, "settings.json"),
    JSON.stringify({
      packages: ["npm:pi-subagents"],
      subagents: { defaultModel: "a/b" },
      compaction: { enabled: true, keepRecentTokens: 20_000 },
    }),
  );
  // pi 只认「预留多少 token」，窗口来自 pi 自己的模型清单。
  writeFileSync(
    join(source, "models.json"),
    JSON.stringify({ providers: { magpie: { models: [{ id: "grok-4.7", contextWindow: 1_000_000 }] } } }),
  );
  withAgentDir(t, source);
  const session = h.manager.create({ path: h.repo, agent: "pi", model: "magpie/grok-4.7" });
  // 默认 80%：1M 窗口在 800k 时压缩，换算成 reserveTokens 就是 200k。
  const presetDir = h.spawns[0].options.env.PI_CODING_AGENT_DIR;
  assert.equal(presetDir, join(h.stateDir, "pi-agent", session.sessionId.replace("hosted:", "")));
  const preset = JSON.parse(readFileSync(join(presetDir, "settings.json"), "utf8"));
  assert.equal(preset.compaction.reserveTokens, 200_000);
  assert.equal(preset.compaction.enabled, true);
  assert.equal(preset.compaction.keepRecentTokens, 20_000);

  const updated = await h.manager.setCompaction(session.sessionId, 40);
  assert.equal(updated.compactionTriggerPercent, 40);
  // 触发点没有 RPC 热改，只能停掉旧进程，下一条消息按新 settings 重启。
  assert.deepEqual(h.spawns[0].child.signals, ["SIGTERM"]);
  const before = h.spawns.length;
  await h.manager.send(session.sessionId, "继续");
  assert.equal(h.spawns.length, before + 1);
  const dir = h.spawns.at(-1).options.env.PI_CODING_AGENT_DIR;
  assert.equal(dir, join(h.stateDir, "pi-agent", session.sessionId.replace("hosted:", "")));
  const settings = JSON.parse(readFileSync(join(dir, "settings.json"), "utf8"));
  // 40% 的 1M 窗口 = 400k 触发，预留 600k。
  assert.equal(settings.compaction.reserveTokens, 600_000);
  assert.equal(settings.subagents.defaultModel, "a/b");

  const rail = h.manager.rail(session.sessionId).environment;
  assert.equal(
    rail.find((row) => row.label === "自动压缩")?.value,
    "上下文用到窗口的 40%（约 400,000 / 1,000,000 tokens）时压缩",
  );
  // 登记表里留着，Bridge 重启后还在。
  const saved = JSON.parse(readFileSync(join(h.stateDir, "hosted", "sessions.json"), "utf8"));
  const record = saved.sessions.find((item) => item.id === session.sessionId.replace("hosted:", ""));
  assert.equal(record.compactionTriggerPercent, 40);

  // 改回默认：目录留着，触发点退回 80%，用户自己的其它压缩项不动。
  h.spawns.at(-1).child.kill("SIGTERM");
  const cleared = await h.manager.setCompaction(session.sessionId, null);
  assert.equal(cleared.compactionTriggerPercent, undefined);
  const reset = JSON.parse(readFileSync(join(dir, "settings.json"), "utf8"));
  assert.equal(reset.compaction.reserveTokens, 200_000);
  assert.equal(reset.compaction.keepRecentTokens, 20_000);
  const after = h.manager.rail(session.sessionId).environment;
  assert.equal(
    after.find((row) => row.label === "自动压缩")?.value,
    "上下文用到窗口的 80%（约 800,000 / 1,000,000 tokens）时压缩（默认）",
  );
});

test("rail and summary report the reserve the running pi process actually reads", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  withAgentDir(t, piModelWindowSource(h));
  const session = h.manager.create({ path: h.repo, agent: "pi", model: "magpie/grok-4.7" });
  const dir = join(h.stateDir, "pi-agent", session.sessionId.replace("hosted:", ""));
  // 升级前启动的进程：配置文件里还是旧版算出来的 800k 预留。
  const settings = JSON.parse(readFileSync(join(dir, "settings.json"), "utf8"));
  writeFileSync(join(dir, "settings.json"), JSON.stringify({ ...settings, compaction: { reserveTokens: 800_000 } }));

  const stale = h.manager.sessions().find((item) => item.sessionId === session.sessionId);
  assert.equal(stale.compactionEffectiveReserveTokens, 800_000);
  assert.equal(
    h.manager.rail(session.sessionId).environment.find((row) => row.label === "自动压缩")?.value,
    "上下文用到窗口的 80%（约 800,000 / 1,000,000 tokens）时压缩（默认）；运行中的进程仍按旧预留 800,000（约 200,000 tokens 时压缩），重启后生效",
  );

  // 重启后进程读到的是记录里的设置，提示消失。
  h.spawns.at(-1).child.kill("SIGTERM");
  await h.manager.send(session.sessionId, "继续");
  const fresh = h.manager.sessions().find((item) => item.sessionId === session.sessionId);
  assert.equal(fresh.compactionEffectiveReserveTokens, 200_000);
  assert.equal(
    h.manager.rail(session.sessionId).environment.find((row) => row.label === "自动压缩")?.value,
    "上下文用到窗口的 80%（约 800,000 / 1,000,000 tokens）时压缩（默认）",
  );
});

function piModelWindowSource(h) {
  const source = fakeAgentDir(h.stateDir);
  writeFileSync(
    join(source, "models.json"),
    JSON.stringify({ providers: { magpie: { models: [{ id: "grok-4.7", contextWindow: 1_000_000 }] } } }),
  );
  return source;
}

test("compaction trigger and subagent model share the same agent dir", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  withAgentDir(t, piModelWindowSource(h));
  const session = h.manager.create({ path: h.repo, agent: "pi", model: "magpie/grok-4.7", subagentModel: "group/dsgroup" });
  await h.manager.setCompaction(session.sessionId, 30);
  const dir = join(h.stateDir, "pi-agent", session.sessionId.replace("hosted:", ""));
  let settings = JSON.parse(readFileSync(join(dir, "settings.json"), "utf8"));
  assert.equal(settings.compaction.reserveTokens, 700_000);
  assert.equal(settings.subagents.defaultModel, "group/dsgroup");

  // 清掉触发点不能连带把子代理模型一起清掉，触发点退回默认 80%。
  await h.manager.setCompaction(session.sessionId, null);
  settings = JSON.parse(readFileSync(join(dir, "settings.json"), "utf8"));
  assert.equal(settings.compaction.reserveTokens, 200_000);
  assert.equal(settings.subagents.defaultModel, "group/dsgroup");

  // 反过来，换子代理模型也要保留已设的触发点。
  await h.manager.setCompaction(session.sessionId, 25);
  await h.manager.setSubagentModel(session.sessionId, "other/model");
  settings = JSON.parse(readFileSync(join(dir, "settings.json"), "utf8"));
  assert.equal(settings.compaction.reserveTokens, 750_000);
  assert.equal(settings.subagents.defaultModel, "other/model");
});

test("compaction trigger is refused for non-pi sessions, bad values and while a turn runs", async (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  withAgentDir(t, fakeAgentDir(h.stateDir));
  const claude = h.manager.create({ path: h.repo });
  await assert.rejects(h.manager.setCompaction(claude.sessionId, 20), /只有 pi/);

  const pi = h.manager.create({ path: h.repo, agent: "pi" });
  await assert.rejects(h.manager.setCompaction(pi.sessionId, 10.5), /整数/);
  await assert.rejects(h.manager.setCompaction(pi.sessionId, 0), /整数/);
  await assert.rejects(h.manager.setCompaction(pi.sessionId, 101), /整数/);

  const child = h.spawns.at(-1).child;
  child.emitJson({ type: "agent_start" });
  await assert.rejects(h.manager.setCompaction(pi.sessionId, 20), /还在跑/);
  assert.deepEqual(child.signals, []);
});

test("pi model catalog comes from pi's own config files", (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const source = fakeAgentDir(h.stateDir);
  writeFileSync(
    join(source, "models.json"),
    JSON.stringify({ providers: { magpie: { models: [{ id: "group/dsgroup", name: "dsgroup · routing group" }] } } }),
  );
  writeFileSync(
    join(source, "models-store.json"),
    JSON.stringify({
      xai: { models: [{ id: "grok-4.7", name: "Grok 4.7" }] },
      deepseek: { models: [{ id: "deepseek-flash", name: "DeepSeek V4.1 Flash" }] },
    }),
  );
  // 没登录的 provider 不进清单，和 pi 的 get_available_models 一致。
  writeFileSync(join(source, "auth.json"), JSON.stringify({ deepseek: {} }));
  withAgentDir(t, source);

  assert.deepEqual(h.manager.options().piModels, [
    { id: "magpie/group/dsgroup", name: "dsgroup · routing group" },
    { id: "deepseek/deepseek-flash", name: "DeepSeek V4.1 Flash" },
  ]);
});

test("pi background run artifacts become task messages", (t) => {
  const h = piHarness();
  t.after(() => h.manager.dispose());
  const session = h.manager.create({ path: h.repo, agent: "pi" });
  const piId = session.sessionId.replace("hosted:", "");
  const root = mkdtempSync(join(tmpdir(), "pi-subagents-test-"));
  const runs = join(root, "async-subagent-runs");
  writeRun(runs, "run-msgs", { sessionId: piId, state: "complete", steps: [{ agent: "scout" }] });
  const events = [
    { type: "message_end", message: { role: "system", content: "几千字的启动提示词" } },
    { type: "message_end", message: { role: "user", content: [{ type: "text", text: "数一下文件" }], timestamp: 1000 } },
    {
      type: "message_end",
      message: {
        role: "assistant",
        content: [
          { type: "thinking", thinking: "先 ls" },
          { type: "toolCall", id: "c1", name: "bash", arguments: { command: "ls" } },
        ],
        timestamp: 2000,
      },
    },
    { type: "message_end", message: { role: "toolResult", toolCallId: "c1", content: [{ type: "text", text: "a.txt" }], timestamp: 3000 } },
    { type: "message_end", message: { role: "assistant", content: [{ type: "text", text: "共 1 个文件" }], timestamp: 4000 } },
    // 写到一半的最后一行要跳过。
    '{"type":"message_end","message":{"role":"assistant","cont',
  ];
  writeFileSync(join(runs, "run-msgs", "events.jsonl"), `${events.map((e) => JSON.stringify(e)).join("\n")}\n`);
  const previous = process.env.PI_SUBAGENTS_TEMP_ROOT;
  process.env.PI_SUBAGENTS_TEMP_ROOT = root;
  t.after(() => {
    if (previous === undefined) delete process.env.PI_SUBAGENTS_TEMP_ROOT;
    else process.env.PI_SUBAGENTS_TEMP_ROOT = previous;
  });

  const page = h.manager.taskMessages(session.sessionId, "run-msgs", { limit: 50 });
  assert.deepEqual(
    page.messages.map((message) => [message.role, message.blocks.map((block) => block.type)]),
    [
      ["user", ["text"]],
      ["assistant", ["tool"]],
      ["assistant", ["text"]],
      ["assistant", ["text"]],
    ],
  );
  assert.equal(page.messages[1].blocks[0].text, '调用 bash {"command":"ls"}');
  assert.equal(page.messages.at(-1).blocks[0].text, "共 1 个文件");
  assert.equal(page.completeness, "partial");

  // 分页游标与路径拼接都要挡住。
  const older = h.manager.taskMessages(session.sessionId, "run-msgs", { limit: 2, before: page.messages[3].messageId });
  assert.equal(older.messages.length, 2);
  assert.equal(older.nextBefore, page.messages[1].messageId);
  assert.throws(() => h.manager.taskMessages(session.sessionId, "../run-msgs", { limit: 10 }), /未知后台任务/);
});

function writeRun(runs, runId, status) {
  const dir = join(runs, runId);
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "status.json"), JSON.stringify({ runId, ...status }));
}

test("stopping a hosted process takes its grandchildren with it", async (t) => {
  const script = `
    const { spawn } = require("node:child_process");
    const child = spawn(process.execPath, ["-e", "setTimeout(() => {}, 60000)"], { stdio: "ignore" });
    process.stdout.write(String(child.pid) + "\\n");
    setInterval(() => {}, 1000);
  `;
  const parent = markProcessGroup(
    spawn(process.execPath, ["-e", script], { stdio: ["ignore", "pipe", "ignore"], detached: true }),
  );
  t.after(() => {
    try {
      killProcess(parent, "SIGKILL");
    } catch {
      // 已经退出。
    }
  });
  const grandchildPid = await new Promise((resolve, reject) => {
    let buffer = "";
    parent.stdout.on("data", (chunk) => {
      buffer += String(chunk);
      const index = buffer.indexOf("\n");
      if (index >= 0) resolve(Number(buffer.slice(0, index)));
    });
    parent.once("error", reject);
  });
  assert.ok(grandchildPid > 0);

  killProcess(parent, "SIGTERM");
  await once(parent, "exit");
  await waitForExit(grandchildPid);
  assert.throws(() => process.kill(grandchildPid, 0), /ESRCH/);
});

async function waitForExit(pid) {
  for (let attempt = 0; attempt < 40; attempt += 1) {
    try {
      process.kill(pid, 0);
    } catch {
      return;
    }
    await new Promise((resolve) => setTimeout(resolve, 50));
  }
}

test("a refused OAuth refresh turns into an actionable login hint", () => {
  const written = [];
  const { calls, handlers } = piHandlers();
  const pi = new PiSession((line) => written.push(JSON.parse(line)), handlers);
  pi.feed(
    `${JSON.stringify({
      type: "message_end",
      message: {
        role: "assistant",
        stopReason: "error",
        content: [],
        errorMessage:
          'OAuth refresh failed for openai-codex: OpenAI Codex token refresh failed (401): {"error":{"message":"Could not validate your refresh token. Please try signing in again.","type":"invalid_request_error","code":"invalid_refresh_token"}}',
      },
    })}\n`,
  );
  const notice = calls.find((call) => call.name === "system").args[0];
  assert.match(notice, /^pi 这一轮出错：pi 的 openai-codex 登录凭据已失效/);
  assert.match(notice, /pi auth login openai-codex/);
  assert.doesNotMatch(notice, /invalid_refresh_token/);
});
