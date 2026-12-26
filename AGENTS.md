# WatchWatch 项目规范与协作指南

## 1. 项目定位
- 目标：从 0 构建 **Watch 主显示（像素办公室）+ iPhone 纯传输中继节点 + 桌面端 Agent 状态服务**（本机已安装 Xcode 27.2）。
- 边界：**基于 Pixtuoid（MIT）开源的前端绘制资产（`pixtuoid-scene/sprites/default` + `pack.toml` 语义与绘制规则）在 watchOS 原生重做渲染；通信架构借鉴其 `pixtuoid serve`（DNS-SD + 局域网 TLS 证书固定配对 + JSON Lines 流 → iPhone 仅作中继缓存/重连/通知 → WatchConnectivity 传摘要且 Watch 零密钥）**。保留上游 MIT 版权声明；不移植 Rust 源码或闭源 `pixtuoid/apple`。

## 2. Skill 挂载与角色约定（必读）
- **现行 Skill 仓**（通过 `.agents/skills.json` 挂载，零副本漂移）：
  - 总开发框架：`../app-delivery-framework-skill`（含 `skills/` 核心手册、`scripts/compose-matrix.py`、`scripts/review-code-codex.sh` 与 `packs/connectivity`）
  - 视觉盲审：`../art-review-skill`（含 `scripts/review-visual-codex.sh`）
- **历史冻结仓**：`vendor/jacobin/`（上游 `https://github.com/1412SamZ/jacobin.git`，冻结于 `aa8688f`，勿直接改写；`scripts/update-skills.sh` 仅用于检查/同步该历史仓，发现未提交改动不得强行覆盖）。
- **角色归属（不写死特定产品）**：
  - `Worker`：**以当前对话中用户执行/指定的 Agent 为准**，不得在规则中写死产品名，也不得在缺失 CLI 时静默切换到其他模型/CLI。
  - `Reviewer`（`RV` / `CR`）：使用与 `Worker` 异构的独立只读模型（默认 `Codex CLI`，可按用户指定替换）。

## 3. 默认工程协作流程（App Delivery Framework）
- **P0 · 动工前对齐与方法偏差（必贴）**：新建/修改需求先读 `../app-delivery-framework-skill/SKILL.md` 与 `references/task-brief-template.md`，贴出精简简报（`MUST_KEEP`、`NON_GOALS`、不变量与反例、可行性前置检查、`confirmed/proposed/assumed/unknown` 标注）；若实际实现路径偏离用户原话，必须显式写明**方法偏差（指定 → 实际 → 原因 → 是否改变验收）**。
- **P1 · `H2` 人工定稿停点（必停）**：凡涉及新建/重绘美术资产、像素图或 UI 方向，先出预览图并**停下来等用户拍板（`H2`）**，不得跳过直接集成进业务代码。
- **Bug / 回归 / 偶现问题**：插入 `jacobin-defect`，先定复现预算、停止条件和证据门槛，未复现不得宣称已修复。
- **领域包边界**：`packs/android-automotive` 仅审查 Android Automotive 显示链路，本项目为 Apple (macOS/iOS/watchOS)，遇到该审查项显式标 `not_applicable`；改动 `RelayService`/TLS/配对/重连时追加 `packs/connectivity/jacobin-connectivity-review/SKILL.md` 审查。
- **P3 · 四重硬门禁（必跑，修完必重跑受影响门禁）**：凡改动 `WatchWatchApp/`、`PixelOfficeRenderer.swift`、`PixtuoidAssets.swift`、`ModularCharacter.swift` 或 `Assets/`，收口前按序跑通：`./scripts/check-watchwatch.sh --with-xcode`（`G1`）→ `./scripts/capture-ui-matrix.sh`（`CAP`，复用 `compose-matrix.py`）→ `../app-delivery-framework-skill/scripts/review-code-codex.sh --g1-file <g1+cap摘要>`（`RV`）→ `../art-review-skill/scripts/review-visual-codex.sh`（`CR`）。
- **P4 · 三层证据与 6 列收尾表**：严格区分 `artifact_verified` / `runtime_verified` / `user_verified`（`overall` 取最低层，缺真机/运行证据不得宣称整体 `passed`），收尾必贴对照表：`规则 | 实测值与单位 | 条件与样本 | 证据位置 | pass/fail/unverified | 剩余不确定与最便宜下一步`。
