# WatchWatch 范围契约与验收账本（v1.0-delivered-simulator）

- **task_id**: `watchwatch-mvp-001`
- **artifact_version**: `v1.0`（supersedes `v0.3-draft`）
- **applied_skills**: `jacobin` (v0.4.0 @ `06aef57`), `jacobin-scope`, `jacobin-acceptance`
- **not_applicable**: `jacobin-review`（非 Android Automotive 显示链路）、`jacobin-defect`（新建交付）、`jacobin-coordination`（主 Agent 单线闭环，子 Agent = `0`；各模块顺序紧耦合）、`jacobin-upgrader`、`jacobin-methodology`
- **overall_status**: `conditional`（`artifact_verified` ✅，Simulator `runtime_verified` **全链路通过**；仅真机整机电池 `%/h` 与真机 30m 稳定性为 `unknown`，按 `jacobin-acceptance` 不宣称真机整体 `passed`）

## 1. 交付架构摘要
- **Watch 主显示（`WatchWatchApp/Watch/`）**：使用 Pixtuoid（MIT）开源 `@4x` `.sprite` 与 `pack.toml` 调色板导出为 `68.2 KB` 精简图集（`Assets/PixtuoidSprites/sprites.json`，附 `LICENSE-pixtuoid-MIT` 与 `THIRD_PARTY_NOTICES.md`），在 watchOS 原生 SwiftUI + CoreGraphics 重做渲染（`PixelOfficeRenderer.swift`）：
  - **省电机制（`v1Optimized`）**：静态房间一次烘焙缓存 + 精灵预解码缓存 + 熄屏/后台/全员 idle 严格 `0 FPS` + 活跃态 `1 FPS` 局部刷新；保留 `v0NaiveBaseline`（30 FPS 全量重绘）供同剧本 A/B 对照。
  - **布局适配（`认清优先 > 显示足够多`）**：`40mm` / `42mm` 每页 `4` 个无遮挡工位，`46mm` / `49mm` 每页 `6` 个无遮挡工位；按 `requires_action → running → idle` 优先排序，其余通过表冠/点击翻页；全屏无黑边贴合表盘，右上角留给原生 watchOS 时钟。
- **iPhone 纯传输中继（`WatchWatchApp/iOS/`）**：极简状态页，负责 Bonjour (`_watchwatch._tcp`)、可选 LAN TLS SHA-256 证书固定（Keychain 存储）、宽容 `300s` 静默窗口、后台指数退避静默 `resume(session_id, last_seq)`、持久化缓存、待处理去重通知，以及 `WCSession.updateApplicationContext` 覆盖式低功耗投递。
- **桌面端状态服务（`Sources/WatchWatchServer/`）**：Swift CLI，支持 `--loopback` / `--lan` / `--tls-p12` / Bonjour / 脏合并（默认 `5s`）/ 稀疏心跳（默认 `60s`）及故障注入参数（`--inject-silence-sec`、`--inject-drop-rate`、`--inject-disconnect-after`）。

## 2. 量化验收账本（实测证据，区分 `confirmed` / `assumed` / `unknown`）

| ID | 层级 | 指标 / 门禁 | 目标/阈值 | 实测结果 | 状态 | 证据位置 |
| --- | --- | --- | --- | --- | --- | --- |
| A-01 | `artifact_verified` | 构建、资产解析与协议单测 | `100%` 通过 | Swift Release `6/6` 通过；`xcodebuild` `WatchWatchiOS` + 嵌入 `WatchWatchWatch` `BUILD SUCCEEDED` | `verified` | `swift test -c release`, `xcodebuild` |
| A-02 | `artifact_verified` | Watch 零密钥安全门禁 & MIT 声明 | 违规 `0`；MIT 原文齐全 | Watch target `3` 个文件 `0` 处网络/TLS/Keychain 引用；`WatchSummary` 零敏感字段；`THIRD_PARTY_NOTICES.md` + `LICENSE-pixtuoid-MIT` 齐全 | `verified` | `scripts/test-zero-reinit.py`, `THIRD_PARTY_NOTICES.md` |
| A-03 | `runtime_verified` | **App 增量开销（`v0` vs `v1` proxy）** | 相对 30 FPS 基线压低 1–2 个数量级（`assumed`） | macOS Release 同剧本 6s 活跃采样（46mm `208×248`）：帧数 **`30.0×`**（`180 vs 6`）、写入像素 **`75.9×`**（`12.79M vs 168K`）、CPU 耗时 **`193.9×`**（`371.27ms vs 1.92ms`，`avg 0.32ms`）；静默 60s 帧数 **`1800×`**（`1800 vs 1`）；熄屏/后台 **`0 FPS`** | `verified`（proxy） | `WatchWatchCoreTests.testV0VsV1RenderPowerBenchmarkAndExportPreviews` |
| A-04 | `user_verified` | **Watch 整机电池耗电（真实 %/h）** | 受硬件/屏幕底噪限制，无法保证整机 100× | 需真机 1h 实测（模拟器不支持） | `unknown` | 待真机测量 |
| A-05 | `runtime_verified` | 四尺寸布局清晰无遮挡（`认清 > 数量`） | 关键 HUD/头像/铭牌/`?` 无重叠截断 | 已核查 `40mm`（4 工位）、`42mm`（4 工位）、`46mm`（6 工位）、`49mm`（6 工位）预览 PNG 及真实 `S12 46mm` / `SE 3 40mm` 模拟器截图；已修复 nav bar 黑边、猫遮挡、底部 HUD 压桌腿、42mm 铭牌重叠、`EXIT` 撞时钟 | `verified` | `.test-artifacts/previews/`, `.test-artifacts/sim-shots/` |
| A-06 | `runtime_verified` | 零误触发重连 & 物理断链静默续传 | 静默/丢包/乱序 `falseReconnect=0`, `sessionReinit=0`；物理断开后保留缓存静默 `resume` | 单测覆盖 `180s` 静默/乱序/跳包/版本不兼容（`falseReconnect=0`, `sessionReinit=0`）；真实 `watchwatch-server` E2E 注入断链后 `resume` 保持 `session=ww-e2e-test`；真实 iPhone 模拟器已连上 `watchwatch-server` 收至 `seq 2` | `verified` | `scripts/test-zero-reinit.py`, `watchwatch-server` 日志, `iphone_18pm_relay.png` |
| A-07 | `runtime_verified` | 配对模拟器 `WatchConnectivity` 实时端到端送达 | Watch 收到 iPhone 转发快照并脱离 `DEMO` | `iPhone 18 Pro Max` 显示 **`已配对 / 已安装`、`在线`、`已应用快照 47`**；配对 `Apple Watch Series 12 (46mm)` 左上角 **`DEMO` 已消失**，实时状态由 `!2 ●4 z2` 变为 **`!1 ●5 z2`**（`CX·API` 从待处理转为蓝光 `Edit` 运行，纸堆增长） | `verified` | `iphone_18pm_relay_v3.png`, `watch_s12_46mm_v3.png` |
| A-08 | `user_verified` | 真机 30 分钟稳定性与真实通知延迟 | 0 崩溃；通知 ≤ 60s（`assumed`） | 无真机与 Apple Developer 签名，未测 | `unknown` | 待真机与签名 |

## 3. 已知局限与下一步最省成本核查
1. **在 Xcode 中一键 Run 到配对真机/模拟器**，确认 `WCSession` 状态变为 `已配对 / 已安装`，验证 Watch 左上角 `DEMO` 消失并实时接收 `watchwatch-server` 更新。
2. **真机测量 `A-04` 与 `A-08`**：接入 Apple Developer Team ID，用 Xcode Energy Log 实测 `v0` vs `v1` 在真实 Apple Watch 上的整机 `%/h` 耗电。
3. **接入真实本机 Agent 数据源**：在 `WatchWatchServer` 增加 Claude Code / Codex 会话 JSONL tailer 与 hook socket（保持 `v2` 协议与 Watch 端零改动）。
4. **LAN TLS 证书固定真机实测**：用 `openssl` 生成自签 PKCS#12 测试 `--tls-p12` + iPhone 端指纹固定拒连/放行。
