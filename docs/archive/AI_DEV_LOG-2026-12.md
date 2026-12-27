# WatchWatch AI 开发文档

## 1. 项目背景与总目标
- **项目背景**：在 Apple Watch 上实时查看桌面端本地 AI Coding Agent（Codex / Antigravity / Claude 等）的运行状态，同时避免手表直连局域网、保存私钥或高频重绘耗电。
- **项目总目标**：从 0 构建 **Watch 主显示（像素办公室 + 等宽中文/英文名牌）+ iPhone 纯传输中继（DNS-SD + TLS 证书固定 + Happy Eyeballs 并发竞速 + WatchConnectivity）+ macOS 桌面端 Agent 状态服务**。

## 2. 运行、构建与验证命令
- **生成 Xcode 工程（无签名默认值）**：`python3 scripts/generate-xcodeproj.py`
- **真机签名生成 Xcode 工程**：`python3 scripts/generate-xcodeproj.py --team-id <TEAM_ID> --bundle-prefix <BUNDLE_PREFIX>`
- **启动局域网/USB TLS 服务**：`./scripts/run-lan-server.sh --port 47822 --session-id ww-lan-mac-03 --scenario local --local-hours 24 --local-active-sec 180`
- **全量 G1 门禁与 Release 测试**：`./scripts/check-watchwatch.sh`
- **单独运行核心单测**：`swift test -c release --filter <SuiteOrTest>`
- **检查/更新 Jacobin Skill**：`./scripts/update-skills.sh --check` / `./scripts/update-skills.sh`
- **环境依赖**：macOS + Xcode 27.2（Swift 6）；本地 TLS 物料与序列号默认存放于 `~/.watchwatch/tls/`（严禁入库或打印私钥/密码）。

## 3. 约束红线与边界（Red Lines & Non-Goals）
- **不可触碰区**：严禁直接编辑 `vendor/jacobin/`（由 `scripts/update-skills.sh` 管理）；改动 Skill 必须走上游仓库 PR 后再快进同步。
- **Watch 端硬红线**：Apple Watch target 必须保持**零私钥、零网络、零 URL Scheme、零 SQLite、零 `RelayEndpointPlan.swift`**，仅通过 WatchConnectivity 接收脱敏摘要。
- **隐私与公开仓库红线**：严禁将真实 prompt/preview/thinking/本机完整路径、TLS 证书/私钥/口令、`server-seq.json`、Apple Team ID、设备 UDID 或个人邮箱提交进 Git。
- **视觉约定**：桌位名牌必须保持**等宽 Retina SwiftUI 名牌**，底部排布需避开左侧花盆与右侧猫毯；表盘布局为 `40/42mm` 每页 `4` 工位、`46/49mm` 每页 `6` 工位，按 `requires_action → running → idle` 排序。
- **版权边界**：保留上游 Pixtuoid MIT 版权声明（`THIRD_PARTY_NOTICES.md`、`Assets/PixtuoidSprites/LICENSE-pixtuoid-MIT`）；不移植 Rust 源码或闭源 `pixtuoid/apple`。

## 4. 项目代码结构与查找入口
- `Sources/WatchWatchCore/`：跨端协议、扫描器、渲染与端点策略
  - `Protocol.swift`：wire 协议、`label`、`deskTitle`、`ping/pong`、超时/行缓冲上限常量
  - `LocalAgentScanner.swift`：Codex JSONL 与 Antigravity WAL SQLite 只读脱敏扫描（含静态 `ISO8601DateFormatter` 复用与 `lastGoodAGMeta` 缓存）
  - `RelayEndpointPlan.swift`：多候选地址去重、渠道标签、`orderedForRace` 与带抖动退避
  - `PixelOfficeRenderer.swift` / `PixtuoidAssets.swift` / `SceneStore.swift`：像素办公室烘焙渲染与状态存储
- `Sources/WatchWatchServer/main.swift`：macOS TLS JSON Lines 服务端（内存 PKCS#12 导入、`scanQueue` 解耦、`resume` 续传、`--seq-file`）
- `WatchWatchApp/iOS/`：iPhone 中继（`RelayService.swift`、`RelayStatusView.swift`、`WatchWatchRelayApp.swift`）
- `WatchWatchApp/Watch/`：Watch 显示端（`OfficeMainView.swift`、`WatchSessionReceiver.swift`、`WatchWatchWatchApp.swift`）
- `scripts/`：工程生成、TLS 服务启动、E2E 零重建/TLS Pin 验证、`check-watchwatch.sh` 与 Skill 更新脚本
- `docs/`：`protocol.md` 与本文档

## 5. 项目代码规范与编程风格
- **最简实现优先**：避免无谓抽象和过度设计；能由 `check-watchwatch.sh` 静态/E2E 门禁卡死的红线优先固化为脚本。
- **Swift 6 并发隔离**：`NWProtocolTLS` / `NWBrowser` / `NWConnection` / `NWPathMonitor` 回调统一放在 `nonisolated` 函数内，由 `check-watchwatch.sh` Gate 4 扫描门禁守卫。
- **状态与证据分层**：严格区分 `artifact_verified` / `runtime_verified` / `user_verified`，未在真机/运行时测过不得宣称整体 `passed`。

## 6. 关键历史决策（ADR — Why）
- **内存导入 PKCS#12（`kSecImportToMemoryOnly: true`）**：避免 `SecPKCS12Import` 写入登录钥匙串触发 `SecurityAgent` 弹窗与 `~20ms` IPC 开销，实测健康 TLSv1.3 握手从 `22.3–23.6ms` 降至 `2.2–2.5ms`。
- **Happy Eyeballs 错峰并发竞速（`+150ms`）**：主地址失效时不再串行等超时；与 pinned-TLS Bonjour `.service` 竞速并配合 `ping/pong`（`15s`/`6s`）、`NWPathMonitor`、`viability/betterPath` 与 `resume` 快进恢复。
- **移除 `mode=ro&immutable=1` SQLite 回退**：活跃写入的 WAL 数据库上 `immutable=1` 可能读到旧/半写入页；改为 `SQLITE_OPEN_READONLY` 重试 1 次 + 校验 `SQLITE_DONE` + `lastGoodAGMeta` 缓存兜底。
- **仓库默认不含 Team ID**：`WatchWatch.xcodeproj` 提交 `com.local.watchwatch` 匿名默认配置，公开安全；真机安装时通过 `scripts/generate-xcodeproj.py --team-id ... --bundle-prefix ...` 本地生成。
- **`vendor/jacobin/` 加入 `.gitignore`**：保持上游独立 Git 历史与 `scripts/update-skills.sh` 快进机制不受外层仓库干扰。

---

## 7. 当前阶段目标与进度
- **当前阶段目标**：完成公开仓库脱敏与基线建档，保持 `WATCHWATCH_G1=PASS` 与桌面端/真机稳定联调。
- **当前进度**：
  - 核心链路（Watch 像素办公室 + 等宽名牌 / iPhone TLS 中继 / macOS 服务端）已通过真机 Debug 联调与 G1 门禁。
  - Watch 端已完成「下班休息区」与工作模式（`OfficeLifecycle.swift` + 第 3 页 `LoungeView` 纯列表，保持 3 个竖向滑页不变；默认模式 2 `下班进休息区`，支持模式 1 `纯上班模式`、`待处理视同为更新`、`下班时长`/`休息区保留` 可设、过期删除再返回换新随机形象、共享 `assignmentRoster` 保障头像与工位一致）；`G1`（21/21）/`CAP`（11/11）/`CR` 全 `PASS`（`RV` 止损于 R3 后修补 3 项并补单测 14–17），已获 Apple Watch Series 11 真机 **`user_verified`**。
  - 真机反馈修复 `allowDLCForUnmatched == true` 跳过 Pass 1 强制匹配已获用户真机确认（`user_verified`：“是只有一个gemini了”）。
  - Watch 端已升级为 **37×44 全拆层模块化拼装角色**（`Assets/ChibiSprites/modular_parts.json` + `ModularCharacterRecipe` 捏人就绪数据结构）+ 统一 `pickLeastUsed` 最少出现优先算法（同时覆盖 DLC 精确匹配/非匹配混池、拆层部件/色盘与旧版兜底）+ 手办柜严格仅展示 DLC；`G1` / `CAP` / `RV` R2 / `CR` 全部 `PASS`，已并入真机包。
  - Watch 端 Q 版基础 6 角色模块化装扮 + 16 位 AI 娘 DLC 自动识别/混池开关 + Cover Flow 手办柜已推送至 `origin/main` @ `345b93d`（零 Skill 文件混入），并已安装至 Apple Watch Series 11 真机获用户确认（`user_verified`）。
  - 独立 Skill 仓已拆分为 [1412SamZ/app-delivery-framework-skill](https://github.com/1412SamZ/app-delivery-framework-skill)（`39fff6a`）与 [1412SamZ/art-review-skill](https://github.com/1412SamZ/art-review-skill)（`27cf0ee`）；`vendor/jacobin/` 冻结在 `aa8688f`（Issues `#8/#9/#10` 已标 `do-not-merge`）。
  - `LocalAgentScanner.swift` 已移除 `immutable=1` 并通过 WAL 新帧 + 缺失保留缓存测试及本机 TLS 实测。

## 8. 项目 Todo List
- [x] 完成等宽中文/英文桌位名牌与底部安全边距真机验证
- [x] 修复 `ISO8601DateFormatter` 队列阻塞（`WW-DEF-002`）与 `SecPKCS12Import` 钥匙串阻塞（`WW-DEF-003`）
- [x] 升级 Happy Eyeballs 错峰并发、`ping/pong`、`resume` 持久化与双通道 WatchConnectivity
- [x] 移除 `immutable=1` 活跃 WAL 回退并补单测 + 清理旧 `47821` 调试服务
- [x] 初始化外层 Git 仓库、脱敏公开配置并推送至 GitHub 公开仓库
- [x] 完成 6 位原创模块化 B 角色 + 16 位 AI 娘 DLC（逐角色开关 + `允许非对应模型` 同优先级高优先混池）+ Cover Flow 手办柜与 `CAP` 矩阵门禁（`345b93d`，Watch Series 11 真机 `user_verified`）
- [x] 拆分独立仓 `app-delivery-framework-skill`（`39fff6a`）与 `art-review-skill`（`27cf0ee`），冻结 `jacobin`（`#8/#9/#10` 标 `do-not-merge`）
- [x] 完成 `37×44` 全拆层模块化角色拼装（`ModularCharacterRecipe` 捏人就绪）+ 统一 `pickLeastUsed` 算法 + 手办柜严格隔离 DLC（`G1` / `CAP` / `RV` R2 / `CR` 全 `PASS`）
- [x] 完成交互式 `app-delivery-framework-skill` 全链路接线：`.agents/skills.json` 改挂新独立 Skill 仓、`AGENTS.md` 固化角色非写死约束与 `P0`/`H2`/`P3`/`P4`、`capture-ui-matrix.sh` 实跑复用通用 `compose-matrix.py`（`app-delivery-framework-skill` 空数组修复已推送 `6addb38`）
- [x] 清理 `watchwatch` 本地未提交的旧副本 `docs/art-rubric.md`、`scripts/review-ui-codex.sh`，并更新 `AGENTS.md` 门禁指向新独立 Skill 仓
- [x] 修复 `allowDLCForUnmatched == true` 时仍强制匹配 cloned Gemini 的真机缺陷（Watch Series 11 `user_verified`）
- [x] 完成「下班休息区」`LoungeView` 纯列表、`模式 1/2`、`待处理视同为更新`、可配下班/保留时长、过期删除重随新形象及共享名册（`G1`/`CAP`/`CR` `PASS`，已推真机）
- [x] 在 Watch Series 11 真机验收新版「休息区」列表、规则切换与自动下班（`user_verified`）并合入 `main`
- [x] 完成第 1 档「Watch 反向叫醒 iPhone 按需刷新 + 20s 后台缓冲 + Swift 6 `sendMessage`/`beginBackgroundTask` 隔离沉淀」（`G1` 23/23 / `CAP` 11/11 / `CR` / `Release` 模拟器编译全 `PASS`；`RV` 3 轮止损并补齐最后拒绝后台时间保护）
- [x] 修复真机实测发现的 3 个真实问题：`WCError 7007` 抢跑（新增 `sessionReachabilityDidChange` + 8s 超时 + 单次抬腕仅重试 1 次）、Mac `watchwatch-server` 重连/`resume` 吐旧缓存（新增 `forcePushAfterScan` + `pendingRescanAfterScan`）、Watch `statsPage` 条件插入行导致直推 `DLCSettingsView` 卡死（改为常驻行）；按确认的 `P0/H1` 将单帧断连升级为 **Watch 亮屏 18s 短时实时流 + 20s 续期 + 息屏发 `stop` + Mac `coalesce=2s`**，并同步加固 `../app-delivery-framework-skill` 的 `P0/H1` 与连接语义审查清单
- [x] 按 `P0R` 方案盲审执行 `1 + 2` 简化重构（`watch_session_id` + `req_id` + `RelayWatchSessionGate` + `WatchLeaseState` + 10s 看门狗 + 服务端 `scan_ok`/`last_scan_age_sec` + 脱敏 Debug 断连日志 + 首次解锁前钥匙串防护 + 切表清理）；`G1`（27/27）/ `CAP`（17/17）/ 实时 TLS 帧探针通过，Mac `47822` 已重启
- [x] 构建 Mac Agent 模拟器验证工具（`scripts/agent_sim.py`：`127.0.0.1:47829`，17 个模型按钮 + 一键增删/改状态/冻结扫描 + HTTP/CLI 自动化）+ `watchwatch-server --scenario file --agents-file` + 三端脱敏有界 `FlightLog`（`Documents/flight-log.jsonl`）与拉取合并脚本（`scripts/pull-flight-logs.py`），并已推至双端真机（`iPhone` 已实拉日志，`Watch` 已安装待解锁打开）
- [x] 三端日志实锤抓出“手机后台收得到、手表收不到更新”根因（iOS 后台 `isReachable` 翻 `false` 静默跳过 `wc_skip hb_unreach/snap_unreach`）；已落地漏心跳 Watch→iPhone 轻量 `poll` 补查（Eco 档不动）+ 可达恢复补推 `stream_active`/心跳 + `ctx_rx` 日志（`G1` `30/30` 通过）
- [x] 将 `iPhone ↔ Watch` 从 7 条通路精简为 4 条（删除 3 条后台 0% 送达的被动 `sendMessage`，`refresh`+`poll` 合为 `sync`，`WatchLeaseState` 5→3 态）并修复 iOS 27.2 无头唤醒 `isEffectivelyInBackground`（`G1` R3 无警告通过、`RV` R1–R3 止损并修复 6 项真问题/防御点、双端真机安装 `PASS`、`project.pbxproj` 干净）
- [ ] 待用户在真机保持手表亮屏约 25s 实测新版：验证零 `recv_err`、`sync` 周期续期与 `freeze` 扫描异常橙点（`user_verified` 待测）
- [ ] 按需基于 `ModularCharacterRecipe` + `customRecipes` 钩子开发自定义「捏人」编辑 UI
- [ ] 按需跟进 `rv-modular-r2.txt` 3 条非阻塞备注（调色板重复 ID 防 `Dictionary(uniqueKeysWithValues:)`、`FigurineCoverFlowView` 初始化缓存过滤、混合 `customRecipes` 抢占说明与测试）及 `CR` 提及的既有 `DEMO` 角标与盆栽微重叠
- [ ] 将 iPhone 与 Apple Watch 从 Debug 切换为 `Release` 构建并做 `Power Profiler` 真实耗电（`%/h`）与 30 分钟稳定性测量
- [x] 首次实跑 `app-delivery-framework-skill` 的 `scripts/review-code-codex.sh` 与 `art-review-skill` 的 `scripts/review-visual-codex.sh`（均已跑通并记入 `RV` R2 / `CR` R2）
- [ ] 按需跟进 `rv-codex-final5.txt` 剩余 3 条非阻塞防御性备注（`characters.json` 缺失兜底、`assignCharacters` 校验前置、Cover Flow 同角色跨态差异帧）

## 9. 当前难点与阻塞（Blockers）
- Watch 与 iPhone 仍运行 Debug 构建，真实整机续航（`%/h`）与 30m 稳定性数据尚未采集（`needs_measurement`）。
- 已知 `v0`（30 FPS 基线）vs `v1` 代理基准（46mm `208×248`，6s 活跃）：帧数 `30.0×`（`180 vs 6`）、像素 `75.9×`（`12.79M vs 168K`）、CPU `193.9×`（`371.27ms vs 1.92ms`）；60s 静默 `1800×`；熄屏 `0 FPS`。
- 若需通过本机 `orchestrator.py` 纯后台脚本运行 `antigravity_worker.sh`，注意 `$PATH` 暂未安装 `agy` CLI（当前会回退至 `gemini` CLI）；直接对话调用当前助手或 `/schedule` 则无此限制。

## 10. 项目踩过的坑与已排除路径（Gotchas & Dead Ends）
- **`WW-DEF-002`（TLS 握手超时）**：串行队列反复构造 `ISO8601DateFormatter()` 占满 CPU；通过静态锁复用 + 独立 `scanQueue` + `readyConnections` 门控解决。
- **`WW-DEF-003`（重建后 `SecurityAgent` 卡死）**：`SecPKCS12Import` 未设 `kSecImportToMemoryOnly: true` 导致每次重编触发钥匙串弹窗并增加 `~20ms` 签名 IPC；改内存导入后消除。
- **活跃 WAL SQLite `CANTOPEN (14)`**：曾误用 `mode=ro&immutable=1` 兜底，已排除；现改为重试 1 次 + 校验 `SQLITE_DONE` + `lastGoodAGMeta`。
- **Swift 6 `@MainActor` 回调崩溃**：`NWProtocolTLS` / `NWBrowser` / `NWPathMonitor` 回调必须位于 `nonisolated` 函数内（Gate 4 静态扫描保护）。
- **第三方手机热点阻断伴生设备发现**：直连普通路由器 Wi-Fi 或让 Mac 连目标 iPhone 自身热点 + USB + 蓝牙可恢复。
- **Watch 真机签名覆盖不污染仓库**：直接通过 `xcodebuild` 命令行传入 `CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=... PRODUCT_BUNDLE_IDENTIFIER=... WW_COMPANION_BUNDLE_ID=...` 构建真机包，保持仓库内 `project.pbxproj` 始终匿名默认。
- **调试快照防 `WatchConnectivity` 竞态**：`CAP` 使用 `-wwDemoSnapshot` 时必须停用 `activateWatchConnectivity()`，否则后台 iPhone 推送会覆写测试 fixture 导致不同状态截图完全一致。
- **AI 娘 2 字母关键词防误伤**：`cc` / `cx` / `ag` 仅精确匹配 `sourcePrefix` 或分词，否则 `image-generator` 会误匹配 `ag`（Gemini）。
- **无状态盲审 3 轮止损**：连续跨模型盲审每轮易提出新的假设性防御建议；修复真实阻断缺陷并过门禁后按 3 轮上限止损并记录备注。
- **外部 `review-code-codex.sh` 空数组坑**：在 `set -u` 下未传 `--model` 会触发 `MODEL_ARGS[@]: unbound variable`；调用时显式传 `--model gpt-6.3-astra` 与 `--g1-file`。
- **DLC 匹配字段口径**：`matchesDLC` 读取 `matchKeywords` 而非 `providerHints`。
- **拆层部件视觉占比均衡**：`eyewear`（3 项）与 `headgear`（5 项）若直接等权 `pickLeastUsed`，办公室易出现 67% 眼镜与 80% 帽子/耳机；改用 `pickLeastUsed` 分桶（眼镜 `1/3`、头饰 `1/2`）并让 `recordUsage` 同步计入分桶，既保持未出现优先又让表情和发型层次透气。
- **Swift 6 `WCSession.sendMessage` 回调陷阱**：`@MainActor` 类内直接传闭包给 `session.sendMessage(..., replyHandler:errorHandler:)` 会在 `NSOperationQueue` 后台线程触发 `_swift_task_checkIsolatedSwift` 崩溃（模拟器 `CAP` 抓到实锤 `.ips`）；现已收进 `nonisolated private static func` 并固化到 `scripts/check-watchwatch.sh` Gate 4（同步修复多行 `func` 签名解析与 `.receive(minimumIncompleteLength:` 精确匹配）。
- **UIKit 后台任务过期回调红线**：`beginBackgroundTask` 的 `expirationHandler` 必须同步调用 `endBackgroundTask` 并带 generation 代际防过期误杀新任务，且前台发起刷新后切后台必须补申请独立 `bgRefreshTaskID`；若两任务均为 `.invalid` 则立刻 `.timeout` 回复并收拢传输。
- **`WCError 7007` 抢跑与 `List` 首帧 push 卡死**：Watch 冷启/抬腕瞬间 `session.isReachable` 仍为 `false`（实测 `e7007 r0/0 27ms`），须等 `sessionReachabilityDidChange` 并限制单次抬腕最多自动重试 1 次（配 8s 超时退出）；`statsPage` 条件插入 `同步状态` 行在 `activationDidCompleteWith` 抢跑更新时会导致直推 `DLCSettingsView` 卡菊花，改为常驻行后 `CAP` 立即首轮恢复。
- **Mac `watchwatch-server` 无客户端停扫导致吐旧缓存**：`tick()` 在 `readyConnections.isEmpty` 时跳过扫描，重连/`resume` 直接发 `cachedAgents` 会让 Watch 显示 `已同步` 却仍是旧数据；改为 `.ready`/`.resume` 强制新扫描（`forcePushAfterScan` + `pendingRescanAfterScan`），并将 `coalesce` 调为 `2s`。
- **Watch 重装/重启后 `stream_id` 归零被手机永久拒收**：iPhone `RelayService` 持有 `lastSeenWatchStreamId` 高水位线；Watch 单独重装或被系统重启后若从 `1,2,3…` 重新计数，全部刷新会被判 `.ignored` 永久断联；已于本轮 `1 + 2` 重构彻底替换为每进程随机 `watch_session_id` + 内存递增 `req_id` + 有界退役环（`8` 条）与 `preStoppedReqIds` 预停止水位，消除时间戳种子、`UserDefaults` 水位持久化与时钟回拨锁死风险。
- **iOS 前台 `backgroundTimeRemaining` 为 `DBL_MAX` 导致 `Int(rem.rounded())` 溢出闪退**：IEEE 754 中 `Double.greatestFiniteMagnitude.isFinite == true`，`RelayService.bgRemainSec()` 仅判 `isFinite` 会在前台直接触发 `SIGTRAP`；同时 `refreshWatchFlags()` 在 `WCSession` 未激活时先记录签名，导致激活后误触发“切表清理”。现已抽出 `WatchStreamPolicy.safeBackgroundRemainingSeconds`（限制 `0...3600`）并补单测，且 `refreshWatchFlags()` 仅在 `activationState == .activated` 后比对签名。
- **Watch 后台拉起 iPhone 时 `applicationState` 为 `.inactive`（非 `.background`）导致 7× `recv_err` 僵尸连接**：无界面后台唤醒不跑 SwiftUI `.onChange(of: scenePhase)`，只判 `== .background` 会让 `isAppInBackground` 长期卡 `false`，`watch_stop` 不关连接直到系统冻结。现改为 `init()` 中 `!= .active` 默认后台待命，并直接监听 `UIApplication.didBecomeActiveNotification` / `didEnterBackgroundNotification`。

## 11. 变更记录（倒序排列，最新置于顶部）

### [2026-12-27] 修复模拟端压测命中缺陷（`Int64.max` `SIGTRAP`、64KB 超限、UTF-8 截断丢尾）并证伪永久泄漏
- **变更摘要**：
  - `Fixed`: `Sources/WatchWatchServer/main.swift` 修复两处压测实测缺陷并补 `NWConnection` 生命周期清理：
    1. **序列号防爆/防冻结**：拆出 `maxResumeSeq = 1_000_000_000_000`（拒绝 `last_seq > 1e12`，防止 `Int64.max` 触发 `SIGTRAP`）与 `maxPersistedSeq = Int.max - 1_000_000_000`（加载被污染旧值告警并重置为 `0`，`persistSeqIfConfigured` 允许覆盖），`makeEnvelope` 使用 `seq < Int.max` 防溢出，避免 `1e12` 冻结；
    2. **64KB 下行上限守卫**：`makeEnvelope` 超过 `maxLineBytes - 1024` 时按 `priorityRank` + `stateSinceMs` 二分裁剪 `agents`（`300` 条裁至 `257` 条 `64,510B`）；空快照仍超限则 `prefix(64)` 乃至空 `machineName` 兜底；启动校验 `--session-id <= 256B`；`pushSnapshot` 发送前硬校验 `line.count <= maxLineBytes`；
    3. **连接清理卫生**：`conn.stateUpdateHandler` / `receiveLine` / `pushSnapshot` 改 `[weak self, weak conn]`，`cleanupConnection` 置 `conn.stateUpdateHandler = nil`。
  - `Fixed`: `Sources/WatchWatchCore/LocalAgentScanner.swift` 将 `readHeadLines` / `readTailLines` 从严格 `String(data:encoding:.utf8)` 改为 `String(decoding: data, as: UTF8.self)`，修复含中文 `>256KB`/`>16KB` 日志跨字节截断丢弃整段记录（`utf8SplitLost: 2/3 -> 0/3`）。
  - `Tests`: `Tests/WatchWatchCoreTests/LocalAgentScannerTests.swift` 新增 `testMultibyteUTF8BoundarySplitDoesNotDropHeadOrTailLines`（嵌套 `3×3 = 9` 组 `headShift × tailShift` 对齐）。
- **关键排查结论（修正先前误判）**：通过 `heap -s` 静置 `65s` 实测证伪了“`conn.stateUpdateHandler` 循环引用导致每连接永久漏 `8KB`”的初步推测——原 `4.8→20MB` 曲线系 `Network.framework` 的 `NWConcrete_nw_association.deactivation_timer`（`~60s` 空闲 TTL）：纯 TCP `400` 次短连接 `t=2s` `19,433 nodes (3,265KB) / 400 assoc` → `t=65s` 回落至 `3,028 nodes (389KB) / 0 assoc`（TLS 200 次握手静置 `65s` 同样回稳至 `12,912KB`）。
- **验证情况**：
  - `artifact_verified`: `G1` R3 **`WATCHWATCH_G1=PASS`**（`.test-artifacts/g1-sim-fixes-r3.log`，`31/31` Release 单测 `1.059s`、`HAPPY_EYEBALLS 162.1ms`、zero-reinit/Gate 4/TLS Pin E2E 全过）；`Codex RV` R1–R3 最终 **`APPROVE` / `CODE_REVIEW=PASS`**（`.test-artifacts/rv-sim-fixes-r3.txt`，`0 Blocking / 2 Follow-up` 建议补 `Int.max` 落盘与裁剪兜底单测）。
  - `runtime_verified`: 隔离 `T1` `14/14 PASS`（R1 二进制 `.test-artifacts/stress-t1-after-sim-fixes-r2.json`；R3 仅补 `seq`/兜底/`3×3` 测试，未再重跑 `T1`）、`T1b` R3 **`8/8 PASS` (`findings=0`)**、4 项极端边界探针（`Int.max` `server-seq.json` 重置推进 `1→2→3` 落盘、`1e12+1` 跨重启推进 `1e12+2`、`70KB` `machineName` 截短 `256B`、`>256B` `sessionId` `rc=1`）与 `Core` R3 压测全过（`agTitlesSeen=156`, `utf8SplitLost=0/3`, `10k/10k`）；本机 `47822` 已用新二进制重启（见本次收尾 PID）。
  - `user_verified`: `unverified`（尚未提交/推送；真机 `B3` 短窗已验证 `dup_stops=0 / err=0`，仍待覆盖 `18s` 租约轮换 / Wi-Fi 切换 / `Release` 续航）。

### [2026-12-27] 修复 Watch `B3` 重复 `stop_send` + `didSet` 相等守卫；框架补 `RV` 重审与 `--diff-file`
- **变更摘要**：
  - `Fixed`: `WatchWatchApp/Watch/WatchSessionReceiver.swift` 给 `isSceneActive`（`B3`：`.inactive → .background` 重复赋值 `false` 多发 `stop_send`）及 8 个设置属性 `didSet` 补 `guard oldValue != ... else { return }`（不堆死板正则脚本）。
  - `Skill（独立仓）`: `../app-delivery-framework-skill` 提交 **`31c1a90`**（未 `push`），补 `static_reviewable` 强制 `RV` 重审规则（`SKILL.md` §5、`defect-and-coordination.md`、`reviewer.md` #6、`triage_stress_report.py` `REQUIRED_AFTER_FIX` 盖章）与 `check-review-scope.sh --diff-file`（macOS BSD 兼容 `awk`）。
- **验证情况**：
  - `artifact_verified`: `WATCHWATCH_G1=PASS`（含 Xcode iOS+Watch 模拟器构建，`.test-artifacts/g1-b3-xcode.log`）；`REVIEW_SCOPE files=1 bytes=4223 -> SCOPE_CHECK=PASS`；Codex `RV` **`APPROVE` / `CODE_REVIEW=PASS`**（`.test-artifacts/rv-b3-r1.txt`，`0 Blocking / 1 Low Follow-up`）。框架 `check_skills.py` `G1=PASS`、`39/39 OK`。
  - `runtime_verified`: Mac 隔离 `T1` `14/14 PASS` + 现网 `47822`（`PID 89819`）`seq=1290→1290` + 真机 `freeze` 标橙/回绿与 `3s` `tick_idem` 与 `27ms` 开闭竞态均通过；**`B3` 修复尚未重装进 Watch S11 真机验证**。
  - `user_verified`: `unverified`（剩余 `18s` 租约轮换 / Wi-Fi 物理切换 / 切档待日用自然覆盖）。

### [2026-12-27] 独立压测模块落地 + 压测修复 Mac 服务端双帧竞态与空连 `seq` 膨胀（`RV` R2 `APPROVE`）
- **变更摘要**：
  - `Skill（独立仓）`: 与 Codex 共创并在 `../app-delivery-framework-skill` 提交 **`9385a10`**（未 `push`），新增 `packs/testing/jacobin-stress-test/`（`SKILL.md` / `agents/openai.yaml` / 零依赖 `triage_stress_report.py`）、`pipeline/cards/tester.md`（19 行）与 `tests/test_triage_stress_report.py`（8 项单测）；同步将 `tests/test_pipeline.py:35` 的 `role_cards` 断言由 `2` 更新为 `3`。核心 `SKILL.md` 保持 `28,784B / 35,000B` 零改动；框架 `check_skills.py` `G1=PASS`、`38/38` 单测 `OK`。
  - `Added`: `scripts/stress-connectivity.py`（零依赖、隔离端口 + 临时自签 TLS + 14 项压力与故障注入用例 + 活并发屏障 FD/RSS 采样）。
  - `Fixed`: `Sources/WatchWatchServer/main.swift` 修复两处 T1 实测复现缺陷及 1 处 `RV` R1 阻断项：
    1. **Bug 1（双帧抢跑）**：增加 `queuedSendPerConn` 在 `conn.send` 入队前同步计数（并拦截超额 `hb`），消除 `--inject-disconnect-after 1` 下 `.ready` 推送与 `resume_rx` 竞态导致的双帧及 `POSIXErrorCode 89`；
    2. **Bug 2（空连涨 `seq`）**：拆出 `pendingForceAdvanceClients`（仅在 `resume` 需快进、`seq==0`、定时心跳或视觉变化时推进 `seq`），数据未变的空连/探活重连仅向新客户端发当前快照而不涨 `seq`/不写 `server-seq.json`；
    3. **`RV` R1 阻断项**：补上 `(forceInitial && visualChanged)`，防止合并窗口内状态 `X→Y` 时新客户端把 `Y` 标成旧 `seq`；并补 `coalesce_window_reconnect_seq_consistency` 回归测试。
- **验证情况**：
  - `artifact_verified`: `WATCHWATCH_G1=PASS`（`.test-artifacts/g1-b1b2-r2.log`，`30/30` Release 单测 `0.991s`、`HAPPY_EYEBALLS 160.8ms`、zero-reinit E2E、Gate 4、TLS Pin E2E）；`RV` R2 **`APPROVE` / `CODE_REVIEW=PASS`**（`.test-artifacts/rv-b1b2-r2.txt`，`0 Blocking / 0 Follow-up`）。
  - `runtime_verified`: Mac 隔离 `T1` 由 **`12/13 FAIL`**（`unchanged_seq_delta=+64`、`fault_disconnect_after_1_cycles=9/10`）变为 **`14/14 PASS`**（`.test-artifacts/stress-t1-after-b1b2-r2.json`：`unchanged_seq_delta=+0`、`fault_disconnect_after_1_cycles=10/10`、`coalesce_window_reconnect_seq_consistency: A=(1,1) B=(2,2) A_upd=(2,2)`、`live_peak_fd=36 → final_fd=12`）。**未重启现网 `47822`（`PID 62345` 仍跑旧二进制）**；Watch 基线日志曾见一次无 `scene_inactive` 的重复 `stop_send` 与 6 波风暴 RSS `+592KB`（均留待 T2/T3 观察）。
  - `user_verified`: `unverified`（T2 双端真机协同压测待跑；`watchwatch` 尚未 `commit/push`）。

### [2026-12-27] 方案 1 减法收口：移除心跳协商补丁定时器，手表直接按自选档位发 `sync`
- **变更摘要**：
  - `Removed`: `WatchWatchApp/iOS/RelayService.swift` 删除 `pendingHbAckTask`、`pendingHbAckSummary` 与 `hbMismatch`（`200ms` 补丁定时器），消除为掩盖 Mac 抢跑帧而新增的等待状态；`snap_apply` 后立即完成 `refreshQueue`。
  - `Changed`: `WatchWatchApp/Watch/WatchSessionReceiver.swift` 删除 `negotiatedHeartbeatSec`，周期 `sync` 节奏、`staleThresholdSeconds` 与 `evaluateHUDState` 直接读取用户自选 `syncMode.heartbeatSeconds`（均衡 `6s` / 极客 `3s` / 省电 `nil` 不发），彻底消除“首帧漏带 `hb=3` 误降级成省电档”的根因。
- **已知保留问题（按用户要求留待后续按需处理）**：
  - 若未来直连不支持心跳的老版本 Mac 服务端，手表仍会按 `3s/6s` 查手机内存快照（仅轻量蓝牙查询，不崩溃、不假绿）。
  - `Eco` 档不发周期 `sync`，在下次抬腕前无法感知后续扫描停摆。
  - 既有 `RV` R3 非阻塞备注（单飞保护下的旧 `upstream_gen` 理论竞态、刚进新租约首帧过期后不重置慢重试计数）及 Debug 构建下的真实续航（`%/h`）测量待后续补齐。
- **验证情况**：
  - `artifact_verified`: `G1` **`WATCHWATCH_G1=PASS`**（`.test-artifacts/g1-opt1.log`，`30/30` Release 单测 `0.895s`、`HAPPY_EYEBALLS 157.2ms`、Watch 零密钥/Gate 4/TLS Pin E2E/Xcode 双端模拟器构建通过）。
  - `runtime_verified`: 双端真机安装成功（`INSTALL_WATCH=PASS`、`INSTALL_IPHONE_R2=PASS`、`project.pbxproj` 已还原匿名干净）。4 端对齐实测（`.test-artifacts/flight-opt1.txt`，`65` 条事件）：2 次完整抬腕唤醒（iPhone `bg=True, bg_rem=14–15`）均在 **`1.08–1.18s`** 变绿（`ctx_rx` 仅 `91–168ms`，`n=6 → n=8` 同步准确），落腕 **`13–14ms`** 内完成 `watch_stop → bg_teardown → mac_srv client_disc(cancelled)`，**零 `recv_err`、零 `ready=2` 僵尸连接、零 `wc_skip`、零 `e7007`、零崩溃**；因两次亮屏均 `< 2s`，**`3s` 周期 `sync`、18s 轮换与 `freeze` 扫描卡住橙点本轮未触发**（诚实保留为 `unverified`）。
  - `user_verified`: `unverified`（按用户要求冻结当前版本，保留上述已知未测/备注项）。

### [2026-12-27] 精简 `iPhone ↔ Watch` 为 4 条通路 + 修复 iOS 27.2 无头唤醒僵尸连接
- **变更摘要**：
  - `Changed`: `Sources/WatchWatchCore/Protocol.swift` 将 `WatchLeaseState` 精简为 3 态（`.idle / .waiting / .active`），合并 `refresh`/`poll` 为 `syncAction = "sync"`（增 `relayEpochKey`、`upstreamAgeSec`、`upstreamGen`、`relayEpoch`），删除 `makeHeartbeatPayload` / `makeStreamStatusPayload` 及被动事件常量；`shouldPollOnMissedHeartbeat` 替换为 `isSyncDue`；修复 `FlightLog` `Sendable` 编译警告。
  - `Changed`: `WatchWatchApp/iOS/RelayService.swift` 新增 `isEffectivelyInBackground`（含 `bgRemainSec() != nil` 识别 iOS 27.2 无头唤醒 `applicationState == .active`）并覆盖全部 12+ 处前后台分支与日志；删除 `pushWatchHeartbeat`、`notifyWatchStreamStatus`、`sendWatchPayload` 及 `pushToWatch` 内被动 `sendMessage`；合并 `handleWatchSyncRequest`（复用活跃 `req_id` 零重连回内存快照，租约过期同 ID 回 `.stopped`，`ContinuousClock` 单调时钟算 `upstream_age_sec`，拦截旧心跳参数快照完成新模式请求）。
  - `Changed`: `WatchWatchApp/Watch/WatchSessionReceiver.swift` 删除 `didReceiveMessage` / `handleIncomingMessage` / `poll` 及 18→20s 人为黄点空档，统一为单 `sync` RPC + 单 `10s` 看门狗；`upstream_age_sec` 与 `last_scan_age_sec` 锚定发送时刻 `sentAt` 并计入 RTT；切换模式立即退役旧租约防 `Eco` 误轮询；新 `req_id` 收 `.stopped` 走退避重试；落腕 `stop` 回退携带 `nextReqId`。
  - `Tests`: `Tests/WatchWatchCoreTests/RelayEndpointPlanTests.swift` 更新断言为 `syncAction`、`relayEpochKey`、`WatchLeaseState` 3 态与 `WatchStreamPolicy.isSyncDue`（`Eco` 恒 `false`、`Balanced` 6s、`Turbo` 3s）。
- **验证情况**：
  - `artifact_verified`：`G1` **`WATCHWATCH_G1=PASS`**（`.test-artifacts/g1-7to4-r3.log`，`30/30` Release 单测，零 Swift 6 警告，Xcode iOS+watchOS 模拟器构建通过）。`RV` R1–R3（`.test-artifacts/rv-7to4-*.txt`）按 3 轮止损收口：采纳并修毕 `isEffectivelyInBackground` 漏网、`.cancelled` 统一走 `handleActiveDrop`、`sentAt`/RTT 防假绿、切 `Eco` 立即退役、旧心跳快照拦截、单调时钟与 `stop` 回退 `nextReqId`；驳回/留备注项含前台 20s grace 语义、旧 `Eco` 兼容、单飞下的 `upstream_gen` 理论竞态及 `scanAge` 间隔内本地预测防误报。
  - `runtime_verified`：真机签名构建并安装 `INSTALL_IPHONE=PASS` 与 `INSTALL_WATCH=PASS`，`WatchWatch.xcodeproj/project.pbxproj` 已还原匿名干净（`PBXPROJ_CLEAN=YES`）；尚待真机亮屏 25s 实跑收日志。
  - `user_verified`：`unverified`（`Eco` 档明确不发周期 `sync`，无法在下次抬腕前感知后续扫描停摆）。

### [2026-12-27] 实锤定位并修复 iOS 后台 `isReachable` 跳过推送导致手表断流（新增漏心跳 `poll` 补查）
- **实锤根因（来自真机小红书后台 3 端对齐日志 `.test-artifacts/flight-merged.txt`）**：
  - Watch→iPhone `sendMessage` 在小红书后台 7/7 成功（`120–400ms`），后台任务续期实锤可用（`bg_rem 15→11→7→5→15`）；
  - 但 iPhone→Watch 的 `isReachable` 在请求抵达 `8ms` 后翻 `false`，导致 `pushToWatch` / `pushWatchHeartbeat` / `notifyWatchStreamStatus` 静默跳过全部 `4` 次心跳、`2` 次新快照与 `.stopped` 通知（`wc_skip hb_unreach/snap_unreach/st_unreach`），手表第 6s 即误报橙点 `stale`；另外 `sessionReachabilityDidChange(true)` 补推漏传 `streamActive`，息屏 `stop` 漏刷 HUD 导致下次抬腕闪 `live->syncing`。
- **修复**：
  - `Sources/WatchWatchCore/Protocol.swift` 新增 `WatchRefreshProtocol.pollAction = "poll"` 与 `WatchStreamPolicy.shouldPollOnMissedHeartbeat(...)`（`Eco` 档返回 `false`）。
  - `WatchWatchApp/iOS/RelayService.swift` 新增 `handleWatchPollRequest`（仅校验当前活跃租约直接回内存快照+`scan_ok`，零重连/零写盘），并在 `sessionReachabilityDidChange(true)` 补推带 `streamActive` 的最新快照与心跳。
  - `WatchWatchApp/Watch/WatchSessionReceiver.swift` 在前台 1s tick 中仅当漏收 1 个心跳周期时发起单飞轻量 `poll` 补查（每周期最多 1 次，息屏立即停），息屏立即刷新 HUD，并补齐 `ctx_rx` / `wc_rx_drop` / `poll_tx` / `poll_rx` / `poll_err` 日志。
  - `Tests/WatchWatchCoreTests/RelayEndpointPlanTests.swift` 增 `testShouldPollOnMissedHeartbeatRespectsEcoAndThrottle`（`30/30` 通过）。
- **验证情况**：`G1` **`WATCHWATCH_G1=PASS`**（`.test-artifacts/g1-headless-bg-fix.log`，`30/30` Release 单测 `0.956s`，`HAPPY_EYEBALLS 161.3ms`）；实测三端日志还发现 `updateApplicationContext` (`ctx_rx`) 仅 `171–273ms` 即送达 Watch（甚至快过 `sendMessage`），并修复 `init()` 无界面唤醒 `isAppInBackground` 卡 `false`（消除 7× `recv_err` 与 `ready=2` 僵尸双连接）及 `ctx_rx` 抢先到达导致 `reply_rx` 未重置重连计数。**双端真机均已安装新版**（`project.pbxproj` 已还原匿名干净），待实测确认无 `recv_err` 及 `poll` / `scan_ok=false` 标橙效果。

### [2026-12-27] 修复真机 iPhone 启动闪退（`backgroundTimeRemaining == DBL_MAX` 溢出 + 冷启动误判切表）
- **根因（5 份 `.ips` 实锤）**：`WatchWatchiOS-2026-12-27-{184111,184449,190105,190107,190108}.ips` 全部指向同一堆栈：`session(_:activationDidCompleteWith:)` → `refreshWatchFlags()`（未激活态记录了旧签名）→ `handlePairedWatchChanged()` → `debugLog()` → `bgRemainSec()` 中 `Int(DBL_MAX.rounded())` 触发 `SIGTRAP`。
- **修复**：`Protocol.swift` 新增 `WatchStreamPolicy.safeBackgroundRemainingSeconds(_:)`（过滤非有限值、负数及 `> 3600`）；`RelayService.swift` 改用该 helper 并限制 `refreshWatchFlags()` 仅在 `activationState == .activated` 后比对签名；`RelayEndpointPlanTests.swift` 新增 `DBL_MAX` / `infinity` / `NaN` / 边界单测。
- **验证情况**：`G1` **`WATCHWATCH_G1=PASS`**（`29/29` Release 单测 `1.082s`）；重装启动真机 iPhone 16 Pro 后 `NEW_IPS_AFTER_FIX=NONE`，`0.73s` 内完成 TLS 建连并应用 `seq=1201`（`n=2`, `scan_ok=true`），已拉回对齐日志（发现真机 iPhone 时钟较 Mac 快约 `~45ms`）。

### [2026-12-27] 新增 Mac Agent 模拟器（UI+自动化）、三端脱敏飞行日志与真机推送
- **变更摘要**：
  - `Added`: `Sources/WatchWatchCore/Protocol.swift` 新增共享有界零敏感 `FlightLog`（异步串行写入 JSONL，单文件 ≤`128KB` 自动保留后半段，仅含时间戳/事件名/短会话前缀/`req`/`seq`/`hb`/`scan_ok`/`bg`/`bg_rem`/固定原因码，零 IP/密钥/路径/正文）。
  - `Changed`: `Sources/WatchWatchServer/main.swift` 新增 `--scenario file --agents-file <path>`（复用 `scanQueue` 与 `scan_ok` 链路，支持 `frozen:true` 实测扫描异常标橙）与 `--flight-log <path>`（`mac_srv` 事件流）；`RelayService.swift` 与 `WatchSessionReceiver.swift` 接入 `Documents/flight-log.jsonl` 埋点（含启动首条 `app_launch` 与 `race_fail`）。
  - `Added`: `scripts/agent_sim.py`（零依赖单文件 Mac 本地控制台 `http://127.0.0.1:47829` + HTTP/CLI 自动化接口：读取 16 个 DLC 模型 + `通用未匹配` 共 17 个模型按钮、一键增删/清空/切状态/冻结扫描，原子写 `sim-agents.json` 并记 `mac_sim` 日志）；`scripts/pull-flight-logs.py`（`devicectl` 拉取双端日志并按 `ts_ms` 合并四路事件时间轴）。
- **方法偏差**：系统 Python 缺失 `tkinter`，将“原生 Mac 窗口”收敛为本机回环网页控制台（`127.0.0.1:47829`），免编译零新增依赖，且 UI 与自动化共用同一套接口；不改变验收。
- **验证情况**：
  - `artifact_verified`：`G1` **`WATCHWATCH_G1=PASS`**（`.test-artifacts/g1-sim-flight-r3.log`：`28/28` Release 单测含 `FlightLog` 截断与字段断言、Watch 零密钥、Gate 4、TLS Pin E2E、Xcode 模拟器构建）；`py_compile` 通过；未对本轮验证工具与埋点增量单跑 `RV`。
  - `runtime_verified`：`agent_sim.py`（`PID 62344`）与 `watchwatch-server --scenario file`（`PID 62345`，`47822`，`coalesce=1s`）已上线，CLI 增删/冻结/TLS 探针时间轴对齐通过；双端模拟器实测写入 `Documents/flight-log.jsonl`；**双端真机安装完成**（`project.pbxproj` 已自动还原匿名干净），真机 `iPhone` 已通过 `pull-flight-logs.py --pull` 成功拉回 `ios-flight.jsonl`（`81B` `app_launch`）；真机 `Watch` 因锁屏暂未拉起。
  - `user_verified`：`unverified`（待用户解锁真机并打开 WatchWatch 进行三端协同验证）。

### [2026-12-27] 1+2 连通性简化重构（会话代次收敛、10s 看门狗、扫描活性证明、钥匙串与切表防护）
- **变更摘要**：
  - `Changed`: `Sources/WatchWatchCore/Protocol.swift` 移除旧 `stream_id` / 时间戳种子协议，替换为每进程随机 `watch_session_id` + 内存递增 `req_id` + `RelayWatchSessionGate`（8 条有界退役环 + 跨会话 `preStoppedReqIds` 预停止水位 + 独立 `.preStopped` 返回值）+ `WatchLeaseState` 单枚举；`SnapshotEnvelope` / `HeartbeatMessage` / `WatchRefreshProtocol` 增可选 `last_scan_age_sec` 与 `scan_ok`（缺省兼容旧服务）；`WatchStreamPolicy.evaluateHUDState` 增 `scanHealthy == false` 强制橙点 `.stale`。
  - `Changed`: `Sources/WatchWatchServer/main.swift` 在 `scanQueue` 返回瞬间记录真实 `lastScanCompletedAt`，以浮点秒数比较 `<= 10.0` 下发 `scan_ok` / `last_scan_age_sec`；断连日志补充 `reason/ready/sent/hb/scan_age/uptime_ms` 并校验连接实例归属。
  - `Changed`: `WatchWatchApp/iOS/RelayService.swift` 接入 `RelayWatchSessionGate`（等待确认期间幂等不提前返 `.live`、`.preStopped` 不误伤活跃会话、前台 6s 超时发无心跳 `resume`、无租约时 `streamActive` 传 `nil`、仅 `.applied` 后更新心跳与扫描健康）；`handleActiveDrop` 严格校验 `activeId == expectedConnectionId`；`loadStoredPin()` 区分 `errSecInteractionNotAllowed` 与 `errSecItemNotFound`（锁屏不清空配置、`useTLS` 无指纹且被锁时 fail-closed 返 `.offline`、回前台自动重试）；新增 `sessionWatchStateDidChange` 切表清理（取消 grace 并关闭上游心跳）；Debug 日志全脱敏（不输出主机 IP/误差原文/Watch 目录路径）。
  - `Changed`: `WatchWatchApp/Watch/WatchSessionReceiver.swift` 改用内存 `UUID` `watchSessionId` + `nextReqId` + `WatchLeaseState`（零 `UserDefaults` 水位）；新增 `10s` 代次绑定本地看门狗防 `sendMessage` 吞回调卡死单飞；进入 `.requesting` 清除旧租约计时器与健康状态；计划续租绕过 3s 节流；首帧提前激活后断流亦走 `.terminating`；拒绝半标识快照；延迟 `.live` 回复与去重快照仅允许降级 `scanHealthy`（禁止把 `false` 覆写回 `true`）。
  - `Tests`: `Tests/WatchWatchCoreTests/RelayEndpointPlanTests.swift` 补齐 `RelayWatchSessionGate`（重启、预停止、跨会话隔离、切表、退役环淘汰）、`scan_ok`/`last_scan_age_sec` 编解码与缺省兼容、`scanHealthy == false` 覆盖 Live 测试（`27/27` Release 单测通过）。
- **涉及核心文件**：`Sources/WatchWatchCore/Protocol.swift`、`Sources/WatchWatchServer/main.swift`、`WatchWatchApp/iOS/RelayService.swift`、`WatchWatchApp/Watch/WatchSessionReceiver.swift`、`Tests/WatchWatchCoreTests/RelayEndpointPlanTests.swift`（UI 未改动，`WatchWatch.xcodeproj/project.pbxproj` 保持匿名干净）。
- **验证情况**：
  - `artifact_verified`：最终 `G1` **`WATCHWATCH_G1=PASS`**（`.test-artifacts/g1-1plus2-final.log`：`27/27` Release 单测 `0.965s`、`HAPPY_EYEBALLS 162.9ms`、Watch 零密钥、Gate 4 隔离、TLS Pin E2E、Xcode iOS+Watch 模拟器构建通过；保留既有的 `RelayService.swift:717` `UIApplication.shared` 隔离警告）；`RV` 3 片×3 轮止损（`core+server` R3 **`APPROVE`**；`ios`/`watch` R3 最后 4 处细节已按源码核实修完并过最终 `G1`，未开 R4，未补自动注入 UIKit 前台超时测试）。
  - `runtime_verified`：Mac `watchwatch-server`（`PID 58190`，`*:47822`，TLS，`scenario=local`）已用新二进制重启并经 TLS 帧探针实测验证 `hb` (`last_scan_age_sec:21, scan_ok:false`) → `snapshot` (`last_scan_age_sec:0, scan_ok:true`) 与新断连日志格式；`CAP` 模拟器矩阵见收尾结果（`17/17`）。
  - `user_verified`：`unverified`（用户出门，本次明确要求不做实机测试，待回来后重装双端真机验收）。

### [2026-12-27] Watch 4 态连接 HUD、3 档同步模式、轻心跳 hb 协商与 P1b 规则加固
- **变更摘要**：
  - `Added`: `Sources/WatchWatchCore/Protocol.swift` 新增 `WatchSyncMode`（`eco` / `balanced 6s` 默认 / `turbo 3s` 标高耗电）、`WatchConnectionHUDState`、`WatchStreamPolicy`、`WatchRetryState`（`3s×6 → 20s` 单飞重连，仅新 `snapshot` 重置）、轻量 `HeartbeatMessage`（`{"v":2,"type":"hb",...}`）及零敏感 `stream_id` / `effective_hb_sec` / `stream_active` / `dropped` 契约；`SnapshotEnvelope` 增可选 `effective_hb_sec` 协商确认。
  - `Changed`: `Sources/WatchWatchServer/main.swift` 按连接 opt-in 发轻心跳（`ContinuousClock` 计时、不涨 `seq`、不写 `server-seq.json`、快照后自动抑冗余、上报真实 `seq`），并将 `tick` 改 `1s`（扫描仍 `2s`）；以 `minScanGenPerClient` 修复并发 `resume` 饿死与预连接旧扫描误推送。
  - `Changed`: `WatchWatchApp/iOS/RelayService.swift` 透传 `stream_id` 与 `heartbeat_sec`、轻心跳零写盘/零 `updateApplicationContext`、发送报错仅标 `lastTransientError` 不开第二重连循环、支持 `lastSeenWatchStreamId` 水位线（拒旧 ID/拒无 ID 延迟控制帧/同 ID 幂等/新 ID 淘汰旧波次/前停止推进水位线）、独立 18s 租约任务跨前后台切换保期、断线先按原 ID 完成队列再退役。
  - `Changed`: `WatchWatchApp/Watch/WatchSessionReceiver.swift` 切 `ContinuousClock` 单调时钟、固定 `leaseExpiresAt`（`hb` 不顺延，18→20s 计划空档显黄点）、严格单飞与模式切换排队、预答复终止态与过期 ID 退役、所有带 `stream_id` 帧先校验再应用；`OfficeMainView.swift` 落地 H2 拍板的方案 A 左置 4 态底栏 HUD（`1pt` 竖分隔线 + `9pt .semibold` 等宽秒数 + `.fixedSize()` 修真实裁切 Bug）与第 3 页子菜单 `SyncSettingsView`（`同步与时间` 仅 3 档，2 行脚注）。
  - `Tests / CAP`: `RelayEndpointPlanTests.swift` 增 `hb` 判别/协商夹紧/Echo 兜底/`3s×6 → 20s` 升级断言（`25/25` 通过）；`capture-ui-matrix.sh` 增 `10a..10d` 4 态 HUD 与 `11_sync_settings`（`16/16` 截图、`matrix_sync_hud.png`）。
  - `Skill（独立仓）`: `app-delivery-framework-skill`（`443be36`）将 `P1b` 改为「出 `H2` 预览图即必跑」客观触发并新增 `scripts/check-h2-ready.py`；`art-review-skill`（`e63ac96`）补 `-C "$EMPTY_CWD"` 与 `--skip-git-repo-check` 并透出失败日志。
- **验证情况**：
  - `artifact_verified`：`G1` R5 **`WATCHWATCH_G1=PASS`**（`25/25` Release 单测 `0.883s` + `HAPPY_EYEBALLS 161.8ms` + Watch 零密钥 + Gate 4 + TLS Pin E2E + Xcode 双端模拟器编译）；`P1b` **`VERDICT: PASS`**（`p1b-hud-sync-review.txt`）；`CR` R2 **`VERDICT: PASS`**（`cr-sync-hud-r2.txt`，0 缺陷；R1 误报 `10b` 左移 `16px` 已被实测 `divider_x=164..165` 驳回并经垂直叠图复核撤销）；`RV` R1–R3（3 轮止损：`server` **`APPROVE`**；`ios`/`watch` R3 余下的 8 条边界已修并过 `G1` R5，未开 R4）。
  - `runtime_verified`：`CAP` R2 **`WATCHWATCH_CAP=PASS`**（16/16 截图，首轮发现并修复 `1/3/2` 横裁 Bug）；Mac `47822` 重启与双端真机重装见本次收尾。
  - `user_verified`：待真机实测 4 态指示、3 档切换、`18→20s` 空档与续航（`overall: unverified`）。

### [2026-12-27] 升级为 Watch 亮屏 18s 连续实时流 + 修复 7007 / 服务端旧缓存 / 首帧卡死 + Skill H1 加固
- **变更摘要**：
  - `Changed`: 按用户确认的 `P0/H1` 将 iPhone 后台唤醒从“收 1 帧即断”改为 **18s 有界实时流窗口**（`RelayService.swift`：`watchStreamWindowSeconds = 18.0`，前台切后台有刷新等待者时跳过 grace 直归刷新任务，重叠续期轮换新后台任务 ID；收到 Watch `stop` 立即断连并释放后台任务）。
  - `Changed`: `WatchSessionReceiver.swift` 新增 `sessionReachabilityDidChange`、8s 等待超时、仅新抬腕重置的 `7007` 单次自动重试、息屏重置代际/节流并发 `stop`、亮屏 20s 续期定时器；`OfficeMainView.swift` 将 `同步状态` 改为常驻行修复 `NavigationStack` 首帧卡死；`Protocol.swift` 新增 `stopAction`/`stopped`；`RelayStatusView.swift` 更新说明文案。
  - `Fixed`: `Sources/WatchWatchServer/main.swift` 重连/`resume` 强制新扫描（`forcePushAfterScan` + `pendingRescanAfterScan`），`scripts/run-lan-server.sh` 默认 `COALESCE=2`（本机 `47822` 已切换 `coalesce=2s` 重启）。
  - `Skill（独立仓）`: `../app-delivery-framework-skill` 的 `SKILL.md` 强化 `P0/H1` 高影响默认值必停与 `RV` 核验前置契约；`packs/connectivity/jacobin-connectivity-review/SKILL.md` 增加“单次拉取 vs 持续流式推送”审查项（`check_skills.py` `G1=PASS`）。
- **验证情况**：
  - `artifact_verified`：见本轮 `G1`/`CAP`（11/11）/`CR`（`VERDICT: PASS`，仅记既有 `DEMO` 角标微重叠）/`RV` R1–R3（R3 止损后补齐 `session.isReachable` 主线程二次校验与续期轮换新后台任务 ID，未开 R4；遗留 1 条 Medium Follow-up：服务端持续并发 `resume` 时按客户端跟踪新鲜度防饿死）；`check_skills.py` `G1=PASS`。
  - `runtime_verified`：Mac `47822` `coalesce=2s` 已上线；双端真机安装结果见本次收尾。
  - `user_verified`：待真机实测连续实时流、息屏 `stop` 与 4G+Tailscale。

### [2026-12-27] 第 1 档连接保鲜：Watch 反向叫醒 iPhone + 20s 后台缓冲 + Swift 6 隔离加固
- **变更摘要**：
  - `Added`: `Sources/WatchWatchCore/Protocol.swift` 新增零敏感 `WatchRefreshStatus` / `WatchRefreshProtocol`（无 `errorText`、无 IP/密钥）、`WatchReplyBox`（`NSLock` 单次回复）与 `WatchRefreshQueue`（代际防过期误杀）；`WatchWatchRelayApp.swift` 新增 `RelayAppDelegate` 在 `didFinishLaunchingWithOptions` 预初始化 `RelayService.shared`。
  - `Changed`: `RelayService.swift` 支持后台冷启动识别（`applicationState == .background` 不起常驻连接）、20s `beginBackgroundTask` 宽限缓冲（到期或被拒立即收拢传输）、6s 有界单次刷新（`LAN/USB/Tailscale/同指纹 Bonjour`），修复竞速候选 `.waiting` 立即 kill 误判及宽限期掉线未清 `isConnected`；`WatchSessionReceiver.swift` 在抬腕激活与 `WCSession` 激活完成时触发反向叫醒（3s 节流 + `refreshRequestGeneration` 前置于摘要应用，`-wwDemoSnapshot`/`-wwLoungeDemo` 跳过）；`OfficeMainView.swift` 在 `statsPage` 增加「立即刷新」与状态行；`RelayStatusView.swift` 同步说明文案。
  - `Fixed`: 修复 `WatchSessionReceiver.requestRefreshFromPhone` 闭包继承 `@MainActor` 导致的 Swift 6 `SIGTRAP` 崩溃（`WatchWatchWatch-2026-12-27-064243.ips`），将 `sendMessage` 与 `beginBackgroundTask` 统一收进 `nonisolated` 静态函数并扩展 `scripts/check-watchwatch.sh` Gate 4（同步修多行函数签名与精确 `.receive(minimumIncompleteLength:`）。
  - `Tests`: `Tests/WatchWatchCoreTests/RelayEndpointPlanTests.swift` 新增零敏感往返、单调缓存保护及 `WatchRefreshQueue` / `WatchReplyBox` 代际与单次回复单测（23/23 通过）。
- **验证情况**：
  - `artifact_verified`：`WATCHWATCH_G1=PASS`（23/23 Release 单测 + 服务端 + `zero-reinit` + 扩展 Gate 4 + TLS Pin + Xcode 模拟器编译）；`RELEASE_SIM_BUILD=PASS`；`CR`（`cr-reverse-wake.txt`）`VERDICT: PASS`（0 缺陷）；`RV` 跑满 3 轮止损（R1–R2 4 项阻断与 Watch 顺序项已修，R3 最后 1 项拒绝后台时间保护已补 12 行并重跑 `G1`/`Release` 编译，未开 R4；遗留 1 条 Medium 备注：可注入 UIKit task/timeout 测试替身）。
  - `runtime_verified`：`WATCHWATCH_CAP=PASS`（11/11 模拟器截图首轮全过，零新增 Watch 崩溃）。
  - `user_verified`：待真机实测（锁屏 2 分钟 / 切微信 2 分钟 / 出门 4G+Tailscale 后台挂起抬腕唤醒，以及确认 iOS 后台被唤醒时本地网络与 Tailscale 访问权限/耗时）。
- **下一步**：推真机验收 3 个后台唤醒场景（未按指令不提交/推送）；若未来上 TestFlight 需要强杀/离线提醒，再叠加 APNs / Live Activity。

### [2026-12-27] 下班休息区（纯列表）、工作模式切换、可配阈值与重随外观
- **变更摘要**：
  - `Added`: `Sources/WatchWatchCore/OfficeLifecycle.swift`（`OfficeWorkMode`: `loungeEnabled` 默认 / `workOnly`；`OfficeLifecycleConfig`: `idleToLoungeMinutes` 默认 `30m`、`loungeExpireHours` 默认 `24h`、`treatRequiresActionAsUpdated` 默认 `true`；`AgentLifecycleEntry` 持久化 `generation`、`retiredStateMs`、`lastActiveSeenMs`、`lastIdleStateMs`、`lastRestingSnapshot`；`.running` 常驻工位；一次性 `nextDeadlineMs` 定时器；休眠跨过超期直醒重随；淘汰优先保活 `liveIds`）；`OfficeMainView.swift` 第 3 页新增 `办公室与休息区` → `LoungeView`（纯列表，复用像素头像，不新增 `verticalPage` 页数）。
  - `Changed`: `PixtuoidAssets.swift` 与 `PixelOfficeRenderer.swift` 新增 `seedOverrides`、`assignmentRoster`（active + lounge 统一分配一次，杜绝头像与工位撞脸）与 `renderAvatarThumbnail`；`WatchSessionReceiver.swift` 接入持久化设置与 Demo `initialRecords` 隔离；`generate-xcodeproj.py` 注册 `OfficeLifecycle.swift`；`capture-ui-matrix.sh` 新增 `09_lounge_list`/`09b_lounge_office` 与 `matrix_lounge.png`。
  - `Fixed`: 同步闭环 `allowDLCForUnmatched == true` 跳过 Pass 1 强制匹配（Watch 真机 `user_verified` 仅 1 个 Gemini 娘）；闭环 `RV` R1–R3 共 11 项边界（长任务 `.running` 保护、一次性定时下班、休眠跨超期直醒重随、`expire < idle` 一致性、缓存待处理告警开关恢复、淘汰保活 `liveIds`、`Demo` 记录隔离）。
- **验证情况**：
  - `artifact_verified`：`WATCHWATCH_G1=PASS`（21/21 Release 单测 + Xcode 模拟器双端编译）；`CR`（`cr-lounge-final.txt`）**`VERDICT: PASS`（0 缺陷）**；`RV` 跑满 3 轮止损（R3 后最后 3 项已修并补齐断言 14–17，未开第 4 轮）。
  - `runtime_verified`：`WATCHWATCH_CAP=PASS`（11/11 截图，含 `matrix_lounge.png`）。
  - `user_verified`：Gemini 单席修复、拆层模块化角色与「下班休息区」新版均已获 Apple Watch Series 11 真机确认（“我测试通过”）。

### [2026-12-27] 全拆层模块化角色拼装、统一最少出现优先算法与手办柜 DLC 隔离
- **变更摘要**：
  - `Added`: `scripts/build-modular-parts.py` 与规范化 `37×44` 部件包 `Assets/ChibiSprites/modular_parts.json`（`backHair:6`、`body:1`、`outfit:6`、`blush:4`、`frontHair:6`、`eyewear:3`、`hairAccessory:5`、`headgear:5`、4 组独立色盘、5 种眼型、`5×5` 镜片净空断言、`fullHat`/`headphones` 冲突标签）；`Sources/WatchWatchCore/ModularCharacter.swift`（`Codable` `ModularCharacterRecipe`、`normalized(using:)` 兼容校验、`ModularRecipeGenerator` 与 `AssignedAvatar`，预留 `customRecipes` 钩子备后续「捏人」）。
  - `Changed`: `PixtuoidAssets.swift` 抽出共用 `pickLeastUsed`（`count == 0` 未出现优先，按 `(createdMs, id)` 到达序固定老 Agent，Pass 1 精确匹配优先于 Pass 2 未匹配混池），覆盖 DLC 精确/混池、拆层部件/色盘（含眼镜 `1/3`、头饰 `1/2` 分桶）与旧版底模兜底；`PixelOfficeRenderer.swift` 接入 `decodedModular`（`96` 条缓存淘汰）与 `customModularRecipes`；`generate-xcodeproj.py` 注册并断言 `modular_parts.json`。
  - `Fixed`: `loadShowcaseFromBundle` 兜底改为仅返回 `dlcCharacters`（不再回退 `allCharacters`），`WatchSessionReceiver` / `OfficeMainView` / `FigurineCoverFlowView` 统一过滤 `isDLC`，确保基础/拆层角色绝不进入手办柜；`RV` R1 修复 `recordUsage` 分桶计数、缓存上限、`XCTUnwrap` 渲染测试断言与混合到达回归测试。
- **涉及核心文件**：`scripts/build-modular-parts.py`、`Assets/ChibiSprites/modular_parts.json`、`Sources/WatchWatchCore/ModularCharacter.swift`、`Sources/WatchWatchCore/PixtuoidAssets.swift`、`Sources/WatchWatchCore/PixelOfficeRenderer.swift`、`WatchWatchApp/Watch/WatchSessionReceiver.swift`、`WatchWatchApp/Watch/OfficeMainView.swift`、`WatchWatchApp/Watch/FigurineCoverFlowView.swift`、`scripts/generate-xcodeproj.py`、`WatchWatch.xcodeproj/project.pbxproj`、`Tests/WatchWatchCoreTests/WatchWatchCoreTests.swift`、`.agents/skills.json`、`AGENTS.md`、`scripts/capture-ui-matrix.sh`
- **补充**：`app-delivery-framework-skill` 已提交推送 `6addb38`（空数组修复，已在本次无 `--model` 实跑 `RV` 验证通过）与 `549582a`（`P1a`/`P1b`）；真机反馈修复已落地——`allowDLCForUnmatched == true` 时跳过 Pass 1 强制匹配（6 个全 Gemini + 开 `gemini` 只出 1 席），`G1`/`CAP`/`RV`/`CR` 全 `PASS` 并已重装启动至 Watch Series 11（`user_verified` 待确认）；另记 2 条 `rv-dlc-pool-fix.txt` 新 Low 备注（旧注释清理、回归断言补 non-nil 计数）。
- **验证情况**：
  - `artifact_verified`：`WATCHWATCH_G1=PASS`（20 项 Release 单测全绿 + 服务端 + `zero-reinit` + Swift 6 隔离 + TLS pin + iOS/Watch Xcode 模拟器编译）；`RV` R2 **`APPROVE` / `CODE_REVIEW=PASS`**（0 Blocking，余 3 条非阻塞备注见 Todo）；`CR`（`cr-modular-office-r2.txt` 与 `cr-modular-coverflow.txt`）均 **`VERDICT: PASS`**（仅记 1 条既有 `DEMO` 角标与盆栽微重叠非阻断项）。
  - `runtime_verified`：`WATCHWATCH_CAP=PASS`（9/9 模拟器截图首轮成功，`mean_diff 1.74–41.67`）。
  - `user_verified`：待安装新版至 Watch 真机验收（旧基线 `345b93d` 曾获真机确认）。
- **下一步**：提交改动，按需安装新版 Watch 真机确认；后续可直接基于 `ModularCharacterRecipe` + `customRecipes` 接「捏人」界面，或切 `Release` 测 `Power Profiler` 耗电。

### [2026-12-27] 模块化角色、16 DLC 规则、Cover Flow、真机确认与 Skill 独立拆仓
- **变更摘要**：
  - `Added`: 6 位原创模块化 B 角色（`Assets/ChibiSprites/characters.json`）+ 唯一真源 16 位 AI 娘 DLC（`Assets/ChibiDLC/ai_girls_showcase.json`，移除冗余 `dafeiyu.json`）、iPhone 3GS 风格 Cover Flow 手办柜（`FigurineCoverFlowView.swift`，`2.0×` 整数缩放 + 底部真镜面倒影 + 侧缘渐隐避让绿色表冠条）、确定性 `scripts/capture-ui-matrix.sh`（含闪屏重试、按 ID 解析索引、像素差异断言）。
  - `Changed`: DLC 规则改为逐角色开关（自动识别关键词、2 字母防误伤）+ `允许非对应模型` 同优先级高优先混池开关；名牌按 3 字符短前缀分组并用全局递增固定宽度 `·#N` 后缀；`Assets/ChibiDLC/` 直接进 Release（未 gitignore）；`generate-xcodeproj.py` 断言必备 DLC JSON 存在。
  - `Fixed`: `42mm` `cardW` 保 `2.0×`、`isValidGrid` / `drawHeadgear` 越界防护、`ChibiCharacterPack.init` 隔离校验、空底包不阻断 DLC、`-wwDemoSnapshot` 停用 `WatchConnectivity` 防竞态、合并去重多包 DLC ID。
  - `Chore`: 拆分独立公开 Skill 仓 `app-delivery-framework-skill`（`39fff6a`，含 Mermaid 流程图 + `compose-matrix.py` + `review-code-codex.sh`）与 `art-review-skill`（`27cf0ee`）；`jacobin` 冻结在 `aa8688f`，GitHub Issues `#8/#9/#10` 标 `do-not-merge` 留言备忘。
- **涉及核心文件**：`Sources/WatchWatchCore/PixtuoidAssets.swift`、`Sources/WatchWatchCore/PixelOfficeRenderer.swift`、`WatchWatchApp/Watch/WatchSessionReceiver.swift`、`WatchWatchApp/Watch/OfficeMainView.swift`、`WatchWatchApp/Watch/FigurineCoverFlowView.swift`、`Tests/WatchWatchCoreTests/WatchWatchCoreTests.swift`、`scripts/generate-xcodeproj.py`、`scripts/build-chibi-sprites.py`、`scripts/capture-ui-matrix.sh`、`Assets/ChibiSprites/characters.json`、`Assets/ChibiDLC/ai_girls_showcase.json`、`WatchWatch.xcodeproj/project.pbxproj`
- **验证情况**：
  - `artifact_verified`：`WATCHWATCH_G1=PASS`（含全部新回归单测），隐私扫描通过，已推送 `1412SamZ/watchwatch` @ `345b93d`（零 Skill 文件混入）。
  - `runtime_verified`：`WATCHWATCH_CAP=PASS`（`mean_diff 1.95–41.67`）；三组视觉盲审 `CR-1/CR-2/CR-3` 均 `WATCHWATCH_CR=PASS`（0 缺陷）；`RV` 经 5 轮已无高优真实阻断，余 3 条防御性备注记入 Todo。
  - `user_verified`：已通过命令行签名覆盖推入 Apple Watch Series 11 真机并获用户确认（“手表效果当前看着不错”）；iPhone 16 Pro 当时离线未推（本次未改 iPhone）。
- **下一步**：真机切换 `Release` 测 `Power Profiler` 续航；决定是否清理 `watchwatch` 本地未提交旧副本（`docs/art-rubric.md`、`scripts/review-ui-codex.sh`）并更新 `AGENTS.md` 指向新 Skill 仓；注意 `1412SamZ/watchwatch` 为公开仓库且 16 位 AI 娘属社区二创衍生形象。

### [2026-12-26] 清理过时文档并修正协议退避参数
- **变更摘要**：将 `docs/scope-and-acceptance.md`（滞后的 v1.0 模拟器账本，0 代码引用）中仅存有效的布局规则与 `v0 vs v1` 代理基准迁入本文档后删除；修正 `docs/protocol.md` 过期退避参数以对齐 `Protocol.swift` / `RelayEndpointPlan.swift`。
- **涉及核心文件**：`docs/AI_DEV_LOG.md`、`docs/protocol.md`、已删 `docs/scope-and-acceptance.md`
- **验证情况**：文档引用检查无悬空；纯文档变更，未重跑构建/单测。

### [2026-12-26] 公开仓库脱敏、初始化 Git 与建立 AI 开发文档
- **变更摘要**：
  - `Security`: 移除 `project.pbxproj` 中的个人 Team ID / Bundle ID（恢复 `generate-xcodeproj.py` 无签名默认 `com.local.watchwatch`），`WatchWatchApp/iOS/Info.plist` URL Name 改为 `$(PRODUCT_BUNDLE_IDENTIFIER).pair`，示例 IP 替换为通用内网值 `192.168.1.10` / `169.254.10.20`。
  - `Added`: 新增 `.gitignore`（排除 `.build/`、`.test-artifacts/`、`xcuserdata/`、TLS 物料、`server-seq.json` 及 `vendor/jacobin/`）与 `docs/AI_DEV_LOG.md`。
- **涉及核心文件**：`.gitignore`、`WatchWatch.xcodeproj/project.pbxproj`、`WatchWatchApp/iOS/Info.plist`、`WatchWatchApp/iOS/RelayStatusView.swift`、`Tests/WatchWatchCoreTests/RelayEndpointPlanTests.swift`、`docs/AI_DEV_LOG.md`
- **验证情况**：`./scripts/check-watchwatch.sh` → `WATCHWATCH_G1=PASS`（`17/17` Release 单测、`HAPPY_EYEBALLS_BENCH 158.0ms`、Watch 零密钥/Swift 6 隔离/TLS Pin E2E 全过）；敏感信息全量扫描 `CLEAN_ZERO_PERSONAL_HITS`。
- **下一步**：真机切 `Release` 构建并采集 `Power Profiler` 耗电数据。

### [2026-12-25] 移除 `immutable=1`、清理旧调试服务并同步上游 Jacobin PR #2–#7
- **变更摘要**：
  - `Fixed`: `LocalAgentScanner.swift` 移除 `mode=ro&immutable=1` 回退，改为 `SQLITE_OPEN_READONLY` 重试 1 次 + 校验 `SQLITE_DONE`；补充 `testActiveWALReadSeesFreshRowAndRetainsCacheWhenMissing`。
  - `Changed`: 停止旧 `47821` 调试服务，重启 `47822` 主服务（`seq=47` 单调连续）；`vendor/jacobin/` 同步至 `aa8688f`。
- **涉及核心文件**：`Sources/WatchWatchCore/LocalAgentScanner.swift`、`Tests/WatchWatchCoreTests/LocalAgentScannerTests.swift`
- **验证情况**：`./scripts/check-watchwatch.sh` → `WATCHWATCH_G1=PASS`（`17/17` Release 单测）；实测 `127.0.0.1:47822` `tls=4.5ms`、`seq=47`、`7` 个真实会话名牌正常读取。
