#!/usr/bin/env python3
"""Minimal zero-dependency Mac Agent Simulator for WatchWatch verification.

Provides BOTH:
  1) Local loopback web UI (`http://127.0.0.1:47829`) with:
     - One-click Add agent, Delete last / per-row Delete, Clear all
     - One button per model (loaded from Assets/ChibiDLC/ai_girls_showcase.json + generic)
     - State switcher (running / requires_action / idle) & Freeze-scan toggle (to test scan_ok=false)
  2) Automation HTTP JSON API (`/api/state`, `/api/add`, `/api/del`, `/api/clear`,
     `/api/set-state`, `/api/freeze`) and CLI subcommands (`cli add|del|clear|state|freeze|list`).

Atomically writes `--agents-file` for `watchwatch-server --scenario file` and appends
every action to `--flight-log` (JSONL with epoch `ts_ms`) for 3-end log correlation.
"""
from __future__ import annotations

import argparse
import http.server
import json
import os
import pathlib
import random
import sys
import threading
import time
import urllib.request
from datetime import datetime

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
DLC_JSON = REPO_ROOT / "Assets" / "ChibiDLC" / "ai_girls_showcase.json"
DEFAULT_PORT = 47829
DEFAULT_AGENTS_FILE = REPO_ROOT / ".test-artifacts" / "sim-agents.json"
DEFAULT_FLIGHT_LOG = REPO_ROOT / ".test-artifacts" / "flight-mac-sim.jsonl"

SOURCE_MAP = {
    "gpt": "codex",
    "claude": "claude-code",
    "gemini": "antigravity",
}


def load_models() -> list[dict]:
    models = []
    if DLC_JSON.exists():
        raw = json.loads(DLC_JSON.read_text(encoding="utf-8"))
        for c in raw.get("characters", []):
            mid = str(c["id"])
            kws = c.get("matchKeywords") or [mid]
            source = SOURCE_MAP.get(mid, str(kws[0]))
            models.append({"id": mid, "name": str(c.get("displayName") or mid), "source": source})
    models.append({"id": "generic", "name": "通用未匹配", "source": "local-agent"})
    return models


MODELS = load_models()
MODEL_BY_ID = {m["id"]: m for m in MODELS}
TOOLS = ["edit", "read", "bash", "search", "task"]
STATES = ["running", "requires_action", "idle"]


def now_ms() -> int:
    return int(time.time() * 1000)


class SimStore:
    def __init__(self, agents_file: pathlib.Path, flight_log: pathlib.Path) -> None:
        self.agents_file = agents_file
        self.flight_log = flight_log
        self.lock = threading.Lock()
        self.agents: list[dict] = []
        self.frozen = False
        self.next_seq_id = 0x1001
        self.recent_events: list[dict] = []
        self.agents_file.parent.mkdir(parents=True, exist_ok=True)
        self.flight_log.parent.mkdir(parents=True, exist_ok=True)
        if self.agents_file.exists():
            try:
                old = json.loads(self.agents_file.read_text(encoding="utf-8"))
                self.agents = list(old.get("agents", []))
                self.frozen = bool(old.get("frozen", False))
                if self.agents:
                    self.next_seq_id = max(int(a["id"]) for a in self.agents) + 1
            except Exception:
                pass
        self._flush_agents_locked()

    def _flush_agents_locked(self) -> None:
        tmp = self.agents_file.with_suffix(".tmp")
        payload = json.dumps({"frozen": self.frozen, "agents": self.agents}, ensure_ascii=False)
        tmp.write_text(payload, encoding="utf-8")
        os.replace(tmp, self.agents_file)

    def _log_locked(self, ev: str, via: str, agent: dict | None = None, extra: str = "") -> None:
        ts = now_ms()
        rec: dict = {"ts_ms": ts, "end": "mac_sim", "ev": ev, "reason": via}
        if agent is not None:
            rec["extra"] = f"{agent['source']}#{int(agent['id']) & 0xFFFF:04x} st={agent['activity']['state']} n={len(self.agents)}"
        else:
            rec["extra"] = f"{extra} n={len(self.agents)}".strip()
        line = json.dumps(rec, ensure_ascii=False, sort_keys=True) + "\n"
        with self.flight_log.open("a", encoding="utf-8") as fh:
            fh.write(line)
        stamp = datetime.fromtimestamp(ts / 1000).strftime("%H:%M:%S.%f")[:-3]
        self.recent_events.append({"t": stamp, "ev": ev, "via": via, "detail": rec.get("extra", "")})
        self.recent_events = self.recent_events[-16:]

    def snapshot(self) -> dict:
        with self.lock:
            return {
                "frozen": self.frozen,
                "count": len(self.agents),
                "agents": list(self.agents),
                "models": MODELS,
                "events": list(reversed(self.recent_events)),
            }

    def add(self, model_id: str | None = None, state: str = "running", via: str = "ui", label: str | None = None) -> dict:
        with self.lock:
            if state not in STATES:
                state = "running"
            m = MODEL_BY_ID.get(model_id or "") or random.choice(MODELS)
            ts = now_ms()
            aid = self.next_seq_id
            self.next_seq_id += 1
            short = f"{aid & 0xFFFF:04x}"
            tool = {"kind": random.choice(TOOLS)} if state == "running" else None
            agent = {
                "id": aid,
                "source": m["source"],
                "cwd_basename": m["id"],
                "label": label or f"{m['id']}-{short}",
                "activity": {"state": state, **({"tool": tool} if tool else {})},
                "state_since_ms": ts,
                "created_ms": ts,
                "tool_calls": 1,
                "tokens": 1200,
            }
            self.agents.append(agent)
            self._flush_agents_locked()
            self._log_locked("add", via, agent)
            return agent

    def delete(self, agent_id: int | None = None, via: str = "ui") -> dict | None:
        with self.lock:
            if not self.agents:
                return None
            if agent_id is None:
                removed = self.agents.pop()
            else:
                idx = next((i for i, a in enumerate(self.agents) if int(a["id"]) == int(agent_id)), None)
                if idx is None:
                    return None
                removed = self.agents.pop(idx)
            self._flush_agents_locked()
            self._log_locked("del", via, removed)
            return removed

    def clear(self, via: str = "ui") -> int:
        with self.lock:
            cnt = len(self.agents)
            self.agents.clear()
            self._flush_agents_locked()
            self._log_locked("clear", via, extra=f"removed={cnt}")
            return cnt

    def set_state(self, agent_id: int, state: str, via: str = "ui") -> dict | None:
        with self.lock:
            if state not in STATES:
                return None
            target = next((a for a in self.agents if int(a["id"]) == int(agent_id)), None)
            if not target:
                return None
            target["activity"] = {"state": state, **({"tool": {"kind": random.choice(TOOLS)}} if state == "running" else {})}
            target["state_since_ms"] = now_ms()
            target["tool_calls"] = int(target.get("tool_calls", 0)) + 1
            target["tokens"] = int(target.get("tokens", 0)) + 400
            self._flush_agents_locked()
            self._log_locked("set_state", via, target)
            return target

    def set_frozen(self, frozen: bool, via: str = "ui") -> bool:
        with self.lock:
            self.frozen = bool(frozen)
            self._flush_agents_locked()
            self._log_locked("freeze" if self.frozen else "unfreeze", via, extra=f"frozen={int(self.frozen)}")
            return self.frozen


HTML = """<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><title>WatchWatch Agent 模拟器</title>
<style>
body{margin:0;padding:16px;font:13px/1.4 -apple-system,BlinkMacSystemFont,sans-serif;background:#111318;color:#eef1f6}
h1{font-size:16px;margin:0 0 12px;display:flex;justify-content:space-between;align-items:center}
.bar,.grid{display:flex;flex-wrap:wrap;gap:6px;margin-bottom:12px}
button,select{background:#1f2430;color:#eef1f6;border:1px solid #353c4f;border-radius:6px;padding:6px 10px;cursor:pointer;font-size:12px}
button:hover{background:#2d3446}
.pri{background:#21573a;border-color:#2f7a52}.dan{background:#5a2428;border-color:#8a363c}.warn{background:#664915;border-color:#a17322}
.models button{min-width:104px;text-align:center}
.panel{background:#171a22;border:1px solid #262b38;border-radius:8px;padding:10px;margin-bottom:12px}
table{width:100%;border-collapse:collapse}td,th{padding:5px 6px;border-bottom:1px solid #222735;text-align:left;font-size:12px}
.mono{font-family:ui-monospace,SFMono-Regular,monospace;font-size:11px;color:#aeb7c9}
</style></head><body>
<h1><span>WatchWatch Agent 模拟器（仅验证用）</span><span id="meta" class="mono">0 个</span></h1>
<div class="bar">
  <select id="st"><option value="running">工作中 (running)</option><option value="requires_action">待处理 (requires_action)</option><option value="idle">空闲 (idle)</option></select>
  <button class="pri" onclick="post('/api/add',{state:st.value,via:'ui'})">+ 一键添加</button>
  <button class="dan" onclick="post('/api/del',{via:'ui'})">− 删除最后</button>
  <button onclick="post('/api/clear',{via:'ui'})">清空全部</button>
  <button id="frz" onclick="toggleFreeze()">冻结扫描（测标橙）</button>
</div>
<div class="panel"><div style="margin-bottom:6px;color:#aeb7c9">点击模型按钮直接添加一个对应 Agent：</div><div id="models" class="grid models"></div></div>
<div class="panel"><table><thead><tr><th>ID</th><th>模型/来源</th><th>状态</th><th>操作</th></tr></thead><tbody id="rows"></tbody></table></div>
<div class="panel"><div style="margin-bottom:4px;color:#aeb7c9">最近动作（已写入 mac_sim 日志）：</div><div id="log" class="mono"></div></div>
<script>
const st=document.getElementById('st');let frozen=false;
async function post(url,body){await fetch(url,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(body||{})});refresh();}
function toggleFreeze(){post('/api/freeze',{frozen:!frozen,via:'ui'});}
async function refresh(){
  const d=await (await fetch('/api/state')).json();frozen=d.frozen;
  document.getElementById('meta').textContent=`${d.count} 个 · 扫描=${frozen?'冻结':'正常'}`;
  const fb=document.getElementById('frz');fb.className=frozen?'warn':'';fb.textContent=frozen?'恢复扫描（当前已冻结）':'冻结扫描（测标橙）';
  const mb=document.getElementById('models');
  if(!mb.dataset.init){mb.dataset.init='1';mb.innerHTML=d.models.map(m=>`<button onclick="post('/api/add',{model:'${m.id}',state:st.value,via:'ui'})">+ ${m.name}</button>`).join('');}
  document.getElementById('rows').innerHTML=d.agents.map(a=>`<tr><td class="mono">#${(a.id&0xffff).toString(16).padStart(4,'0')}</td><td>${a.label} <span class="mono">(${a.source})</span></td><td>${a.activity.state}</td><td><button onclick="post('/api/set-state',{id:${a.id},state:'running',via:'ui'})">工作</button> <button onclick="post('/api/set-state',{id:${a.id},state:'requires_action',via:'ui'})">待处理</button> <button onclick="post('/api/set-state',{id:${a.id},state:'idle',via:'ui'})">空闲</button> <button class="dan" onclick="post('/api/del',{id:${a.id},via:'ui'})">删除</button></td></tr>`).join('')||'<tr><td colspan="4" class="mono">暂无 Agent</td></tr>';
  document.getElementById('log').innerHTML=d.events.map(e=>`${e.t} [${e.via}] ${e.ev} ${e.detail}`).join('<br>')||'暂无操作';
}
refresh();setInterval(refresh,1500);
</script></body></html>"""


def make_handler(store: SimStore):
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format: str, *args) -> None:
            return

        def _json(self, code: int, obj: dict) -> None:
            body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self) -> None:
            if self.path == "/" or self.path.startswith("/index"):
                body = HTML.encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            if self.path == "/api/state":
                self._json(200, store.snapshot())
                return
            self._json(404, {"error": "not_found"})

        def do_POST(self) -> None:
            length = int(self.headers.get("Content-Length") or "0")
            raw = self.rfile.read(length) if length > 0 else b"{}"
            try:
                body = json.loads(raw.decode("utf-8")) if raw else {}
            except Exception:
                return self._json(400, {"error": "bad_json"})
            via = str(body.get("via") or "api")
            if self.path == "/api/add":
                ag = store.add(body.get("model"), str(body.get("state") or "running"), via=via, label=body.get("label"))
                return self._json(200, {"ok": True, "agent": ag})
            if self.path == "/api/del":
                aid = body.get("id")
                rem = store.delete(int(aid) if aid is not None else None, via=via)
                return self._json(200, {"ok": rem is not None, "removed": rem})
            if self.path == "/api/clear":
                return self._json(200, {"ok": True, "removed": store.clear(via=via)})
            if self.path == "/api/set-state":
                aid = body.get("id")
                st = str(body.get("state") or "")
                upd = store.set_state(int(aid), st, via=via) if aid is not None else None
                return self._json(200 if upd else 404, {"ok": upd is not None, "agent": upd})
            if self.path == "/api/freeze":
                return self._json(200, {"ok": True, "frozen": store.set_frozen(bool(body.get("frozen")), via=via)})
            self._json(404, {"error": "not_found"})

    return Handler


def cli_post(port: int, path: str, payload: dict) -> dict:
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}{path}",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=5) as resp:
        return json.loads(resp.read().decode("utf-8"))


def cli_get(port: int, path: str) -> dict:
    with urllib.request.urlopen(f"http://127.0.0.1:{port}{path}", timeout=5) as resp:
        return json.loads(resp.read().decode("utf-8"))


def main() -> int:
    ap = argparse.ArgumentParser(description="WatchWatch Mac Agent Simulator")
    ap.add_argument("--port", type=int, default=DEFAULT_PORT)
    ap.add_argument("--agents-file", type=pathlib.Path, default=DEFAULT_AGENTS_FILE)
    ap.add_argument("--flight-log", type=pathlib.Path, default=DEFAULT_FLIGHT_LOG)
    sub = ap.add_subparsers(dest="cmd")

    c_add = sub.add_parser("add", help="Add one agent via running simulator")
    c_add.add_argument("--model", default=None)
    c_add.add_argument("--state", choices=STATES, default="running")
    c_add.add_argument("--label", default=None)

    c_del = sub.add_parser("del", help="Delete last or specific agent")
    c_del.add_argument("--id", type=int, default=None)

    sub.add_parser("clear", help="Clear all agents")
    sub.add_parser("list", help="Print current state")

    c_st = sub.add_parser("state", help="Set state of an agent")
    c_st.add_argument("--id", type=int, required=True)
    c_st.add_argument("--state", choices=STATES, required=True)

    c_frz = sub.add_parser("freeze", help="Freeze/unfreeze server scan completion")
    c_frz.add_argument("flag", choices=["on", "off"])

    args = ap.parse_args()
    if args.cmd == "add":
        print(json.dumps(cli_post(args.port, "/api/add", {"model": args.model, "state": args.state, "label": args.label, "via": "cli"}), ensure_ascii=False))
        return 0
    if args.cmd == "del":
        print(json.dumps(cli_post(args.port, "/api/del", {"id": args.id, "via": "cli"}), ensure_ascii=False))
        return 0
    if args.cmd == "clear":
        print(json.dumps(cli_post(args.port, "/api/clear", {"via": "cli"}), ensure_ascii=False))
        return 0
    if args.cmd == "list":
        print(json.dumps(cli_get(args.port, "/api/state"), ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "state":
        print(json.dumps(cli_post(args.port, "/api/set-state", {"id": args.id, "state": args.state, "via": "cli"}), ensure_ascii=False))
        return 0
    if args.cmd == "freeze":
        print(json.dumps(cli_post(args.port, "/api/freeze", {"frozen": args.flag == "on", "via": "cli"}), ensure_ascii=False))
        return 0

    store = SimStore(args.agents_file, args.flight_log)
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", args.port), make_handler(store))
    print(f"agent_sim READY http://127.0.0.1:{args.port} models={len(MODELS)} agents_file={args.agents_file} flight_log={args.flight_log}", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        return 0
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
