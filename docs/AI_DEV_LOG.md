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

## 11. 变更记录（倒序排列，最新置于顶部）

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
