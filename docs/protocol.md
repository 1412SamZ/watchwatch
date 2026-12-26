# WatchWatch 宽容低频零重初始化通信协议（v2）

本协议借鉴 `pixtuoid-core::remote`（`v: 2`、JSON Lines、无固定工位坐标、未知字段兼容），并针对 **Watch 低功耗 + 绝不误触发重连/连接初始化** 进行调整。

## 1. 设计目标与时序参数

| 参数 | Pixtuoid 原值 | WatchWatch 值 | 说明 |
| --- | --- | --- | --- |
| 协议版本 `v` | `2` | `2` | 不兼容版本才显式报错提示升级 |
| 变更合并窗口 `coalesce` | 实时 | `5s`（可配置） | 合并中间态，降低发包与 Watch 唤醒 |
| 服务端心跳 `HEARTBEAT` | `15s` | `60s` | 静默时极稀疏保活，不唤醒 Watch |
| 客户端静默宽容 `SILENCE_LIMIT` | `20s` | `300s` | 5 分钟无数据仍不触发主动断开/重连 |
| 应用层保活 `ping`/`pong` | — | `15s` / `6s` | 探测半开连接；单行上限 `64 KB` |
| Happy Eyeballs 错峰 | — | `+150ms` | 候选地址并发竞速，连接 `4s` / 握手 `8s` 超时 |
| iPhone → Watch 主通道 | — | `WCSession.updateApplicationContext` | 持久化覆盖更新，无“连接初始化”状态机 |

## 2. 零重初始化（Zero-Reinit）状态机规则

1. **单一长寿命逻辑会话**：服务端生成持久化 `session_id`（重启不轻易变更，或仅在显式重置配对时变更）。每条快照带单调递增整数 `seq` 与毫秒时间戳 `now_ms`。
2. **丢包与乱序宽容**：每帧都是幂等全量摘要快照（不含像素帧、不含完整 transcript、不含桌面工位坐标）。丢包自动由下一帧补全；客户端丢弃 `seq <= lastSeq` 或 `(session_id 相同且 now_ms < lastNowMs)` 的旧包，**绝不触发重连**。
3. **底层断链静默续接（Resume）**：若 TCP/TLS socket 因系统挂起、Wi-Fi 切换等物理原因断开，iPhone 后台按指数退避（1s → 2s → 4s → 8s → 15s，±20% 抖动）静默重建 socket 并发送 `{"v":2,"type":"resume","session_id":"...","last_seq":N}`。
   - 保留当前缓存快照与 UI；
   - **不清空 Watch 画面、不重走配对、不弹出“连接中/初始化”页**；
   - 仅在角标显示数据距今多久（如 `42s`、`3m`）。
4. **Watch 零密钥**：TLS 证书指纹、配对 token 与服务端地址只存在于 iPhone 钥匙串/安全存储；`WatchSummary` 仅含脱敏后的统计与 Agent 状态摘要。

## 3. 消息格式（JSON Lines，UTF-8，`\n` 结尾）

### Client → Server（握手 / 续接）
```json
{"v":2,"type":"resume","client_name":"iPhone-Relay","session_id":"ww-local-01","last_seq":12}
```
> 注：生产 LAN 模式下，客户端先通过 `NWProtocolTLS.Options` 校验服务端证书 SHA-256 指纹（`pin`），验证通过后才发送 `resume`。

### Server → Client（幂等快照 / 心跳）
```json
{
  "v": 2,
  "type": "snapshot",
  "session_id": "ww-local-01",
  "seq": 13,
  "now_ms": 1798170000000,
  "machine": {"name": "studio-mac", "os": {"kind": "macos"}},
  "agents": [
    {
      "id": 1001,
      "parent": null,
      "source": "codex",
      "cwd_basename": "api",
      "activity": {"state": "running", "tool": {"kind": "edit"}},
      "state_since_ms": 1798169990000,
      "created_ms": 1798169900000,
      "tool_calls": 14,
      "tokens": 12400
    }
  ],
  "today": {"day": "2026-12-25", "tokens": 182400, "tool_calls": 47}
}
```

### 未知字段与未知枚举降级
- 解码忽略未知 JSON 字段。
- `activity.state` 未知值映射为 `.unknown`（按 idle 视觉兜底，不崩溃）。
- `activity.tool.kind` 未知值映射为 `.other`（使用默认绿光）。
- `machine.os.kind` 未知值映射为 `.other`。
