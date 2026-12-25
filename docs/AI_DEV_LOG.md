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
- **视觉约定**：桌位名牌必须保持**等宽 Retina SwiftUI 名牌**，底部排布需避开左侧花盆与右侧猫毯。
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
- `docs/`：`protocol.md`、`scope-and-acceptance.md` 与本文档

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
  - 上游 Jacobin `v0.6.0`（PR #2–#7）已全部合入并同步至 `vendor/jacobin/` @ `aa8688f`。
  - `LocalAgentScanner.swift` 已移除 `immutable=1` 并通过 WAL 新帧 + 缺失保留缓存测试及本机 TLS 实测。

## 8. 项目 Todo List
- [x] 完成等宽中文/英文桌位名牌与底部安全边距真机验证
- [x] 修复 `ISO8601DateFormatter` 队列阻塞（`WW-DEF-002`）与 `SecPKCS12Import` 钥匙串阻塞（`WW-DEF-003`）
- [x] 升级 Happy Eyeballs 错峰并发、`ping/pong`、`resume` 持久化与双通道 WatchConnectivity
- [x] 移除 `immutable=1` 活跃 WAL 回退并补单测 + 清理旧 `47821` 调试服务
- [x] 初始化外层 Git 仓库、脱敏公开配置并推送至 GitHub 公开仓库
- [ ] 将 iPhone 与 Apple Watch 从 Debug 切换为 `Release` 构建并做 `Power Profiler` 真实耗电测量
- [ ] 视需要为 `watchwatch` 接入 Jacobin `poll-gh` / `retro-check` 自动化流程

## 9. 当前难点与阻塞（Blockers）
- Watch 与 iPhone 仍运行 Debug 构建，真实续航对比数据尚未采集（`needs_measurement`）。
- 若需通过本机 `orchestrator.py` 纯后台脚本运行 `antigravity_worker.sh`，注意 `$PATH` 暂未安装 `agy` CLI（当前会回退至 `gemini` CLI）；直接对话调用当前助手或 `/schedule` 则无此限制。

## 10. 项目踩过的坑与已排除路径（Gotchas & Dead Ends）
- **`WW-DEF-002`（TLS 握手超时）**：串行队列反复构造 `ISO8601DateFormatter()` 占满 CPU；通过静态锁复用 + 独立 `scanQueue` + `readyConnections` 门控解决。
- **`WW-DEF-003`（重建后 `SecurityAgent` 卡死）**：`SecPKCS12Import` 未设 `kSecImportToMemoryOnly: true` 导致每次重编触发钥匙串弹窗并增加 `~20ms` 签名 IPC；改内存导入后消除。
- **活跃 WAL SQLite `CANTOPEN (14)`**：曾误用 `mode=ro&immutable=1` 兜底，已排除；现改为重试 1 次 + 校验 `SQLITE_DONE` + `lastGoodAGMeta`。
- **Swift 6 `@MainActor` 回调崩溃**：`NWProtocolTLS` / `NWBrowser` / `NWPathMonitor` 回调必须位于 `nonisolated` 函数内（Gate 4 静态扫描保护）。
- **第三方手机热点阻断伴生设备发现**：直连普通路由器 Wi-Fi 或让 Mac 连目标 iPhone 自身热点 + USB + 蓝牙可恢复。

## 11. 变更记录（倒序排列，最新置于顶部）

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
