# WatchWatch 项目规范与协作指南

## 1. 项目定位
- 目标：从 0 构建 **Watch 主显示（像素办公室）+ iPhone 纯传输中继节点 + 桌面端 Agent 状态服务**（本机已安装 Xcode 27.2）。
- 边界：**基于 Pixtuoid（MIT）开源的前端绘制资产（`pixtuoid-scene/sprites/default` + `pack.toml` 语义与绘制规则）在 watchOS 原生重做渲染；通信架构借鉴其 `pixtuoid serve`（DNS-SD + 局域网 TLS 证书固定配对 + JSON Lines 流 → iPhone 仅作中继缓存/重连/通知 → WatchConnectivity 传摘要且 Watch 零密钥）**。保留上游 MIT 版权声明；不移植 Rust 源码或闭源 `pixtuoid/apple`。

## 2. Jacobin Skill 集成与更新约定（必读）
- 上游仓库：`https://github.com/1412SamZ/jacobin.git`
- 本地 Git 仓库：`vendor/jacobin/`（保留完整 `.git`，勿直接改写其中的文件）
- 项目 Skill 挂载：`.agents/skills.json` 直接指向 `vendor/jacobin/skills`（零副本漂移）
- 版本锁记录：`.agents/skills-lock.json`
- 更新脚本：`scripts/update-skills.sh`

### 当用户说「更新skill」时
1. 先查看远端是否有更新并执行快进更新：
   ```bash
   ./scripts/update-skills.sh
   ```
   （如果用户只要求“看看有没有更新”，改用 `./scripts/update-skills.sh --check`。）
2. 汇报：更新前/后的 commit SHA、拉取到的提交摘要、校验通过的 skill 数量与 bundle 版本，以及 `.agents/skills-lock.json` 是否已刷新。
3. 如用户明确要求同步到本机 Codex 或全局 Gemini Skills 目录，再附加 `--sync-codex` 或 `--sync-global`（发现本地差异时先展示 diff，未经确认不使用 `--force`）。
4. 若 `vendor/jacobin` 有未提交改动导致拒绝拉取，停止并告知用户处理方式，不得强行覆盖。

## 3. 默认工程协作流程（Jacobin）
- 新建/修改需求：按 `jacobin` → `jacobin-scope` → `jacobin-acceptance` 输出范围契约与量化验收契约后再实现。
- Bug / 回归 / 偶现问题：插入 `jacobin-defect`，先定复现预算、停止条件和证据门槛，未复现不得宣称已修复。
- 领域边界：`jacobin-review` 仅审查 Android Automotive 显示链路；本项目为 Apple (macOS/iOS/watchOS)，遇到审查需求应显式标记 `not_applicable`。
- 状态与证据：严格区分 `artifact_verified` / `runtime_verified` / `user_verified`，缺失运行时证据时不得宣称整体 `passed`。
