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
- **进度**：双端已装 Release 包、外部 TestFlight `1.0.0 (1)` 工程准备完成（图标、`PrivacyInfo`、出口合规、`.xcarchive` 结构校验全过），原生 macOS 菜单栏 App `WatchWatch.app` 已装入 `/Applications/WatchWatch.app` 并监听 `47821`（旧压测 `47822`/`47829` 已停）。
- **待办**：
  - [ ] 付费账号在 Xcode Organizer Archive 上传 TestFlight `1.0.0 (1)` 并提交外部 Beta 审核（需 `Apple Distribution` 与 Mac `Developer ID` 公证）
  - [ ] 双端 Release 与 Mac 菜单栏弹窗 `user_verified` + 真实续航（`%/h`）采集
  - [ ] 补齐 `Int.max` 坏 `server-seq.json`、`64KB` 裁剪兜底、`TLSIdentityManager` 事务回滚与 `send_err` 模式切换常驻单测
- **阻塞**：本地暂无 `Apple Distribution` / `Developer ID` 证书（外部测试者运行未公证包需 `xattr` 去隔离）。

## 4. 高价值避坑（Gotchas）
- **`Network.framework` `nw_association` ~60s TTL**：短突发连接后 `1.5–10s` `footprint` 线性涨（`4.8→20MB`）属系统延迟回收，须静置 `≥65s` + `heap -s` 对照，切勿误判为永久泄漏。
- **Swift `-O` 剥离 `assert(...)`**：Release 压测/测试工具严禁用 `assert` 执行副作用或打开 DB，须用 `guard ... else { fatalError(...) }`。
- **iOS 前台 `backgroundTimeRemaining == DBL_MAX`**：IEEE 754 `isFinite == true`，须用 `WatchStreamPolicy.safeBackgroundRemainingSeconds` 限制 `0...3600`。
- **iOS 无头唤醒 `applicationState`**：后台拉起时可能是 `.inactive` 或 `.active`（`bgRemainSec() != nil`），靠 `isEffectivelyInBackground` 统一识别。
- **Mac `watchwatch-server` 序列号/帧上限**：外部 `resume` 限 `1e12`、持久化坏值（`> Int.max - 1e9`）重置回 `0`、自增守 `Int.max`；出站限 `maxLineBytes - 1024`。
- **调试快照防竞态**：`-wwDemoSnapshot` 必须停用 `activateWatchConnectivity()`。
- **真机签名不污染仓库**：用 `python3 scripts/generate-xcodeproj.py --team-id ... --bundle-prefix ...` 配合 `trap 'git checkout -- WatchWatch.xcodeproj/project.pbxproj' EXIT` 构建并 `devicectl` 分推双端（侧载 Watch 包卸载后无法从 iPhone Watch App 重下发，须直接 `devicectl` 推）。
- **iOS 27.2 `isWatchAppInstalled` 瞬态/卡死 `false`**：Watch `unreachable` 后单次 `inst=0` 曾永久 `retireCurrentSession()`（`00:24:53.600`）；须经 `WatchIdentityGuard` 仅在真实 `!isPaired` 或 `watchDirectoryURL.path` 变化时退休会话。

## 5. 最近变更记录（倒序，更早见归档）

### [2026-12-29] 功能 1–4（WidgetKit 表盘扩展、触觉反馈、DLC 分组/置顶/胡桃阿米娅升级、轻点互动与昼夜环境光）
- `Added`: `Sources/WatchWatchCore/WidgetSnapshot.swift`（`WidgetSnapshotStore` 可选 App Group 回退、`HapticEventPlanner` 同会话防误触发与 1.5s 节流、`AmbientTimeMode/Phase`、`OfficeInteractionTracker`）；`WatchWatchApp/Widget/`（`WatchWatchWidget` 4 种表盘家族扩展）。
- `Changed`: `PixtuoidAssets.swift`（动态注入 `packGroup` 与 0 号工位 `pinnedDLCId`）；`PixelOfficeRenderer.swift`（晨/昼/暮/夜天空/楼宇/地板缓存与爱心/星光/Z 互动气泡）；`WatchSessionReceiver.swift`、`FigurineCoverFlowView.swift`、`OfficeMainView.swift`（触觉开关、环境光选择、手办柜与列表图钉置顶、原生可折叠 `Section` 分组、轻点互动+再点进详情）；`scripts/generate-xcodeproj.py`（接入 Widget 目标、`--app-group` plistlib 合并 entitlements 与 `--no-widget` 方案）。
- `Verified`: `G1 --with-xcode` `PASS`（`33/33` Release 单测、零重连、TLS 固定、`@MainActor` 扫描、Xcode 三端通过且 `WatchWatchWidget.appex` 已嵌入）、`NO_WIDGET_SCHEMES=CLEAN`、`CR` R1 `VERDICT: PASS`、`RV` R3 `APPROVE`（遗留 2 条 Follow-up：entitlements 托管 ID 替换、`lastMoods` 随永久过期清理）；真机 Watch `--no-widget` Release `DEVICE_BUILD=PASS`（推送遇手表熄屏断连 `CoreDeviceError 4000`，待唤醒补推）。
- `Local-Only`: 第三方本地扩展 DLC 包与配套工具脚本均保持未提交，仅本地加载测试。

### [2026-12-28] 外部 TestFlight 1.0.0 准备与原生 macOS 菜单栏 App
- `Added`: `scripts/build-app-icons.py`（1024×1024 RGB 像素图标）、双端 `Assets.xcassets` + `PrivacyInfo.xcprivacy`（`CA92.1`）、`ITSAppUsesNonExemptEncryption=false`、`README.md`、`scripts/package-mac-server.sh`、`Sources/WatchWatchMac/{TLSIdentityManager,MacServerController,WatchWatchMacApp}.swift`、`scripts/build-mac-app.sh`。
- `Changed`: `Package.swift` 新增 `WatchWatchMac`；`main.swift` 支持 `--tls-password-file`；`generate-xcodeproj.py` 接入图标/隐私与 `--version/--build`（默认 `1.0.0/1`）；`run-lan-server.sh` 支持 `WW_SERVER_BIN`；省电模式页脚文案区分。
- `Verified`: `G1 --with-xcode` `PASS`（`32/32`）、无签名 `.xcarchive` 校验全过、`WatchWatch.app` 烟雾测试 `R3b` `PASS`（`HAS_PASS_FILE=YES`、无孤儿）、`Codex RV` R3 `APPROVE`。

### [2026-12-28] AOD 展示态、防误杀 `app_uninstalled`、Release 文案/去 Turbo 与连接逻辑瘦身
- `Added / Changed / Fixed`:
  - `Sources/WatchWatchCore/Protocol.swift`：`WatchPresentationPhase`（4 态 + 18 个去重可爱唤醒词循环）、`WatchIdentityGuard`、`WatchContextRetryBudget`；移除 `WatchSyncMode.turbo`（`"turbo"` 自动回落 `.balanced`）；`WatchRefreshQueue` 改为单槽保留 `generation`。
  - `WatchWatchApp/Watch/{OfficeMainView,WatchSessionReceiver}.swift`：接入 `isLuminanceReduced` 4 态过渡、`beginWakingPhase` 恢复 `lifecycleTimer`、合并 `finishWake(_:)` 与 `failSyncReply(...)`、`send_err` 补齐 `pendingModeRefresh` 消费。
  - `WatchWatchApp/iOS/{RelayService,RelayStatusView}.swift`：接入 `WatchIdentityGuard` 与 `7006` 有界合并补推、回前台存活分支重开 `startPingLoop()`、清冗余清理与 `startingNewStream`；Release 文案去黑话，`诊断与调试` / `渲染功耗模式` / `DEMO` / `seq` 收进 `#if DEBUG`。
  - `Tests/WatchWatchCoreTests/{WatchWatchCoreTests,RelayEndpointPlanTests}.swift`：补 `WatchIdentityGuard` + `RelayWatchSessionGate`、`onSceneActivated`、`WatchContextRetryBudget`、`WatchSyncMode`/唤醒词与单槽队列回归用例。
- `Verified`: 10min 真机压测（W1 `120/120`、W2 `5/5`、W3 `5/5`、W4 `8/8`、`watchdogs=0`）；修复后 `EA0C31E3` 真机 `ctx_tx=14/14`（`ctx_err=0`）、7 轮抬落腕无误拉黑；终版 `G1` R2 `PASS`（`32/32`、`0.909s`）、`Codex RV` R2 `APPROVE`、`DEVICE_RELEASE_BUILD=PASS`、双端 Release 已重装（`PBXPROJ_CLEAN=YES`）。

### [2026-12-27] 框架精简与模拟端压测修复（详录见归档及 commit `04a2f7e`）
- `Summary`: `app-delivery-framework-skill` 精简至 `11.6KB`（`095e61f`）；修 `main.swift` 坏 `seq`/裁剪与 `LocalAgentScanner` UTF-8 跨块容错（`G1` + `RV` R3 通过）。
