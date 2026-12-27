# WatchWatch AI 开发文档（活跃区 ≤8KB）

完整历史记录与详细 ADR 已归档至 [AI_DEV_LOG-2026-12.md](archive/AI_DEV_LOG-2026-12.md)。

## 1. 定位与命令
- 目标：**Watch 主显示（像素办公室）+ iPhone 纯传输中继（DNS-SD / TLS 固定指纹 / Happy Eyeballs / WatchConnectivity）+ macOS Agent 状态服务**。
- 生成工程：`python3 scripts/generate-xcodeproj.py`（真机签名传 `--team-id` / `--bundle-prefix`，仓库 `project.pbxproj` 保持匿名）。
- 启动 TLS 服务：`./scripts/run-lan-server.sh --port 47822 --session-id ww-lan-mac-03 --scenario local --local-hours 24 --local-active-sec 180`
- `G1` 门禁：`./scripts/check-watchwatch.sh`（UI 改动加 `--with-xcode`）；单测：`swift test -c release --filter <Name>`。
- Skill 挂载：独立仓 `../app-delivery-framework-skill`（已精简至 `11.6KB`，`main` @ `095e61f`）与 `../art-review-skill`；`vendor/jacobin/` 冻结勿改。

## 2. 红线与入口
- **Watch 端硬红线**：零私钥、零网络、零 URL Scheme、零 SQLite、零 `RelayEndpointPlan.swift`。
- **隐私红线**：禁入库 prompt/preview/thinking/完整路径/TLS 凭证/`server-seq.json`/Team ID/UDID/邮箱。
- **版权边界**：保留 Pixtuoid MIT 声明；不移植 Rust 或闭源 `pixtuoid/apple`。
- **核心入口**：
  - `Sources/WatchWatchCore/`：`Protocol.swift`、`LocalAgentScanner.swift`、`RelayEndpointPlan.swift`、`PixelOfficeRenderer.swift`、`ModularCharacter.swift`、`OfficeLifecycle.swift`、`SceneStore.swift`
  - `Sources/WatchWatchServer/main.swift`：TLS JSONL 服务端（内存 PKCS#12、`scanQueue`、`resume`、seq 上界与 64KB 裁剪）
  - `WatchWatchApp/{iOS,Watch}/`：`RelayService.swift`、`OfficeMainView.swift`、`WatchSessionReceiver.swift`、`FigurineCoverFlowView.swift`
  - `scripts/`：`check-watchwatch.sh`、`capture-ui-matrix.sh`、`stress-connectivity.py`、`agent_sim.py`、`pull-flight-logs.py`
- **关键 ADR**：内存导入 PKCS#12（避钥匙串弹窗与 ~20ms IPC）；Happy Eyeballs `+150ms` 并发竞速；活跃 WAL 禁 `immutable=1`；`NW*`/`WCSession.sendMessage`/`beginBackgroundTask` 回调须在 `nonisolated` 函数（Gate 4 守卫）。

## 3. 当前状态与待办
- **进度**：核心三端联调、`37×44` 模块化角色 + 16 DLC + 下班休息区、`iPhone↔Watch` 4 通路精简、Mac 压测模拟器与三端 `FlightLog`、Watch `B3` 重复 `stop_send` 修复（真机短窗 `dup_stops=0 / err=0`）与模拟端 3 项压测缺陷修复均已完成；本机 `47822` 运行新 Release 二进制（`PID 1986`，`seq=1319`，`scan_ok=True`）。
- **待办**：
  - [ ] 真机长窗实测：`18s` 租约轮换、`Wi-Fi` 切换、`Eco/Balanced/Turbo` 切档与 `freeze` 异常橙点（`user_verified`）
  - [ ] 切换双端为 `Release` 构建并测 `Power Profiler` 耗电（`%/h`）与 30m 稳定性
  - [ ] 把 `Int.max` 污染 `server-seq.json` 恢复与 `64KB` 裁剪兜底固化为常驻单测/压测用例
  - [ ] 按需跟进自定义「捏人」编辑 UI 及历史 `RV` 非阻塞备注（见归档文档）
- **阻塞**：双端仍为 Debug 构建，真实续航数据未采（`needs_measurement`）。

## 4. 高价值避坑（Gotchas）
- **`Network.framework` `nw_association` ~60s TTL**：短突发连接后 `1.5–10s` `footprint` 线性涨（`4.8→20MB`）属系统延迟回收，须静置 `≥65s` + `heap -s` 对照，切勿误判为永久泄漏。
- **Swift `-O` 剥离 `assert(...)`**：Release 压测/测试工具严禁用 `assert` 执行副作用或打开 DB，须用 `guard ... else { fatalError(...) }`。
- **iOS 前台 `backgroundTimeRemaining == DBL_MAX`**：IEEE 754 `isFinite == true`，须用 `WatchStreamPolicy.safeBackgroundRemainingSeconds` 限制 `0...3600`。
- **iOS 无头唤醒 `applicationState`**：后台拉起时可能是 `.inactive` 或 `.active`（`bgRemainSec() != nil`），靠 `isEffectivelyInBackground` 统一识别。
- **Mac `watchwatch-server` 序列号/帧上限**：外部 `resume` 限 `1e12`、持久化坏值（`> Int.max - 1e9`）重置回 `0`、自增守 `Int.max`；出站限 `maxLineBytes - 1024`。
- **调试快照防竞态**：`-wwDemoSnapshot` 必须停用 `activateWatchConnectivity()`。
- **真机签名不污染仓库**：用 `xcodebuild` 命令行覆盖 `DEVELOPMENT_TEAM` 与 bundle ID，勿改 `project.pbxproj`。

## 5. 最近变更记录（倒序，更早见归档）

### [2026-12-27] 精简框架仓至 11.6KB（1/13.4）并清理业务仓 G1 重复构建与旧误判报告
- `Skill（独立仓）`: `../app-delivery-framework-skill` `main` @ `095e61f`（`.md` `155KB → 11.6KB`、`L0/L1/L2` 分档、合并 `scripts/check.py`、删 `android-automotive`、`27/27` 单测通过）。
- `Changed`: `scripts/check-watchwatch.sh` `[2/5]` 仅在可执行文件缺失时重编，消除与 `[1/5] swift test -c release` 的重复 Release 构建；`.test-artifacts/t1b-run/` 旧报告标 `SUPERSEDED`；本文档无损归档历史至 `docs/archive/AI_DEV_LOG-2026-12.md`。

### [2026-12-27] 修复模拟端压测命中 3 项缺陷并证伪永久内存泄漏
- `Fixed`: `Sources/WatchWatchServer/main.swift`（分离 `maxResumeSeq=1e12` / `maxPersistedSeq=Int.max-1e9` / `seq<Int.max` 防 `SIGTRAP` 与冻结；64KB 出站二分裁剪与兜底 + `sessionId<=256B`；`[weak conn]` 与 `stateUpdateHandler=nil`）；`Sources/WatchWatchCore/LocalAgentScanner.swift`（`String(decoding:as:UTF8.self)` 修中文跨 `16KB/256KB` 丢记录）；`Tests/WatchWatchCoreTests/LocalAgentScannerTests.swift`（`3×3` UTF-8 回归测试）。
- `Verified`: `G1` R3 `PASS`（`31/31`）、`Codex RV` R3 `APPROVE`、`T1` `14/14`（R1）、`T1b` R3 `8/8`、`Core` R3 全过、4 极端边界 `PASS`；`47822` 已重启至 `PID 1986`。
