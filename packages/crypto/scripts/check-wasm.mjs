#!/usr/bin/env node
/**
 * 完整性门禁：`wasm/noise.wasm` 已入库，sha256 与字节数钉死在 `src/node.ts`。
 *
 * 钉死值只有一份（node.ts），这里解析出来再用，避免两处常量悄悄漂移；
 * 解析不到也 fail closed —— 宁可让 CI/发布失败，也不要放过一份来路不明的 wasm。
 */

import { createHash } from "node:crypto";
import { readFileSync, statSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const wasmPath = join(root, "wasm", "noise.wasm");
const nodeSource = join(root, "src", "node.ts");

function fail(lines) {
  console.error([...lines].join("\n"));
  process.exit(1);
}

/** 从 src/node.ts 读出钉死的 sha256 与字节数；读不到就中止，不做任何兜底默认值。 */
function readPinned() {
  let source;
  try {
    source = readFileSync(nodeSource, "utf8");
  } catch (error) {
    fail([
      `校验中止：读不到 ${nodeSource}（${error?.code ?? error?.message ?? error}）。`,
      "钉死值必须以 src/node.ts 为准，无法核对就不放行。",
    ]);
  }
  const sha256 = source.match(/NOISE_WASM_SHA256\s*=\s*"([0-9a-f]{64})"/)?.[1];
  const bytes = source.match(/NOISE_WASM_BYTES\s*=\s*(\d+)/)?.[1];
  if (!sha256 || !bytes) {
    fail([
      `校验中止：${nodeSource} 里找不到 NOISE_WASM_SHA256 / NOISE_WASM_BYTES 常量。`,
      "去掉或改写了钉死值等于拆掉这道门禁；先修好常量再发布。",
    ]);
  }
  return { sha256, bytes: Number(bytes) };
}

const pinned = readPinned();

let actual;
try {
  const { size } = statSync(wasmPath);
  if (size === 0) throw new Error("文件为空");
  actual = readFileSync(wasmPath);
} catch (error) {
  fail([
    `校验中止：缺少或读不到 ${wasmPath}（${error?.code ?? error?.message ?? error}）。`,
    "该文件已入库（packages/crypto/wasm/noise.wasm）。工作区里没有它多半是检出/清理出了问题：",
    "  git checkout -- packages/crypto/wasm/noise.wasm",
    "不要用 build:wasm 现场重编顶替——runner 的 rustc 版本一变，产物哈希就变，钉死值随之失配。",
  ]);
}

const sha256 = createHash("sha256").update(actual).digest("hex");
const bytes = actual.byteLength;

if (sha256 !== pinned.sha256 || bytes !== pinned.bytes) {
  fail([
    "校验失败：wasm/noise.wasm 与 src/node.ts 钉死值不一致，拒绝打包/发布。",
    `  期望 sha256=${pinned.sha256}（${pinned.bytes} 字节）`,
    `  实际 sha256=${sha256}（${bytes} 字节）`,
    "被替换或损坏时不要绕过校验：核对来源后重装该文件；确需换 wasm 时同步更新",
    "src/node.ts 的 NOISE_WASM_SHA256 / NOISE_WASM_BYTES 并在同一个提交里入库。",
  ]);
}

console.log(`wasm 完整性校验通过：wasm/noise.wasm（${bytes} 字节，sha256=${sha256}）`);
