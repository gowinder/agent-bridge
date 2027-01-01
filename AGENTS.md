# Agent 约束

## 分支与部署

- `develop` → preview 环境
- `main` → production 环境
- 两者都不直接 push，改动一律走 PR。

依据：`.github/workflows/deploy.yml` 中 `preview` job 仅在 `develop` 上运行，`production` job 仅在 `main` 上运行。

## 分支模型

- feature 分支从 `develop` 切出，PR 合回 `develop`
- 需要上线时，再开 `develop` → `main` 的 PR

## 发版

- 每次发布生产环境（`develop` → `main` 的 PR）必须递增版本号，不能复用已发布过的版本号。
- 版本号写在仓库根 `package.json` 的 `version`，并同步 `package-lock.json`；提交信息用 `chore(release): <version>`。
- 同一个发版 PR 内更新 `CHANGELOG.md`：把 `[Unreleased]` 下的改动归入新版本号与日期，分类用 Added / Changed / Fixed / Removed。
- 预发布 tag（`v0.11.10-rc.1`）可以直接打在 `develop` 的提交上，不用先合 main；正式 tag 必须打在 main 上。
- 每个 Release / prerelease（推 `v*` tag）的说明必须写清「相对上一个版本改了什么」：内容取自 `CHANGELOG.md` 里该版本的小节，由 release 工作流自动拼进 Release 说明；这一节缺失时工作流直接失败，不能只发版本号与安装步骤。

## 开发流程

1. 在 worktree 中开发，不在主 checkout 直接改：
   `git worktree add .claude/worktrees/<name> -b feat/<name> origin/develop`
2. 完成后提交、推送 feature 分支，创建 PR，base 为 `develop`。
3. PR 由开发者自行审核（不再使用 Codex 审核）：合并前通读完整 diff，重点看回归面与向后兼容；可派独立 reviewer 交叉核对。
4. 审核发现的问题必须修复并推送到同一分支，PR 自动更新；修复后重跑检查。
5. 审核意见清零后再合并到 `develop`；preview 验证通过后，再走 `develop` → `main`。

## 提交前检查

- `npm run check`（lint + `tsc -b` + web `tsc --noEmit`）必须通过。
- 改动涉及 wasm 或 web 构建时，本地也跑一遍部署链路：
  - `npm run build:wasm -w @craftstead/crypto`
  - `npm run build -w @craftstead/web`
- `npm test`（`npm run build && node --test apps/bridge/test`）也要通过。

## 约定

- 提交信息用中文 Angular 风格：`feat(scope): ...`、`fix(scope): ...`。
- 会话来源（agent 适配器）新增或改动时，同步检查同级的其他适配器是否需要相同处理。

## P0 工程门禁（2026-12-31 倒金字塔清单）

- `npm run check` = lint + `tsc -b` + web `tsc --noEmit`；合并前 check 与 `npm test` 必须全绿。跑测试/实验脚本前 `AGENT_BRIDGE_HOME` 必须指向临时目录，绝不写生产 state/。
- CI（`.github/workflows/ci.yml`）在 push/PR 跑 check + test，无密钥；与 deploy/release workflow 语义分离：不升版本号的合并不会触发 preview/production 部署（deploy.yml 以版本变化为门），发版仍走既有流程。
- lint 只开抓 bug 规则（`eslint.config.mjs`），真 bug 规则禁降级 warn；TS 关 no-undef 由 tsc 兜底，各包 globals 分开配。
- 部署后 `npm run verify:prod`：只读 GET 探正式域 agent-bridge.craftstead.app（web shell、/v1/health、/v1/ws 426），不带 token、不开房间。relay 只暴露协议版本，应用版本号以 GitHub release/CHANGELOG 对照。
