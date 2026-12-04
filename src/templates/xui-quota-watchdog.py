#!/usr/bin/env python3
"""Lightweight 3x-ui disabled-client lingering TCP watchdog (ss -K + TG alert)."""

import fcntl
import ipaddress
import json
import os
from pathlib import Path
import shlex
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.request

DB_PATH = "@@XUI_DB@@"
NOTIFY_CONF = "@@NOTIFY_CONF@@"
STATE_FILE = os.environ.get("XUI_WATCHDOG_STATE", "/run/xui-quota-watchdog.json")
LOCK_FILE = os.environ.get("XUI_WATCHDOG_LOCK", "/run/xui-quota-watchdog.lock")
ALERT_DIR = Path(os.environ.get("XUI_WATCHDOG_ALERT_DIR", "/run/xui-watchdog-alerts"))

ALERT_COOLDOWN = 600  # 10 min per client alert cooldown


def parse_shell_value(raw):
    raw = raw.strip()
    if not raw:
        return ""
    try:
        parts = shlex.split(raw)
        if len(parts) == 1:
            return parts[0]
    except ValueError:
        pass
    return raw.strip('"').strip("'")


def load_notify_conf():
    conf = {}
    if not os.path.exists(NOTIFY_CONF):
        return conf
    with open(NOTIFY_CONF, "r", encoding="utf-8", errors="ignore") as f:
        for raw in f:
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            conf[k.strip()] = parse_shell_value(v)
    return conf


def send_tg(conf, text):
    token = conf.get("TG_TOKEN", "")
    chat_id = conf.get("TG_CHAT", "")
    if not token or not chat_id:
        return False
    payload = json.dumps({
        "chat_id": chat_id,
        "text": text,
        "disable_web_page_preview": True,
    }).encode("utf-8")
    req = urllib.request.Request(
        f"https://api.telegram.org/bot{token}/sendMessage",
        data=payload,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=6) as resp:
            return 200 <= resp.status < 300
    except Exception as e:
        print(f"[warn] TG send failed: {e}", flush=True)
        return False


def load_state():
    try:
        with open(STATE_FILE, "r", encoding="utf-8") as f:
            data = json.load(f)
            if isinstance(data, dict):
                data.setdefault("last_alert", {})
                return data
    except Exception:
        pass
    return {"handled": [], "last_alert": {}}


def save_state(state):
    tmp = f"{STATE_FILE}.tmp.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(state, f)
    os.replace(tmp, STATE_FILE)


def parse_ips(raw_json, email):
    if not raw_json:
        return []
    try:
        arr = json.loads(raw_json)
        if not isinstance(arr, list):
            return []
    except Exception as e:
        print(f"[warn] bad ips JSON for {email}: {e}", flush=True)
        return []
    seen = set()
    uniq = []
    for item in arr:
        ip = ""
        if isinstance(item, dict):
            ip = str(item.get("ip", "")).strip()
        elif isinstance(item, str):
            ip = item.strip()
        if not ip:
            continue
        try:
            norm = str(ipaddress.ip_address(ip))
        except ValueError:
            continue
        if norm not in seen:
            seen.add(norm)
            uniq.append(norm)
    return uniq


def kill_ip_on_ports(ip, ports):
    ip_obj = ipaddress.ip_address(ip)
    dst_exprs = [f"[{ip}]"] if ip_obj.version == 6 else [ip, f"[::ffff:{ip}]"]
    complete = True
    killed = 0
    for port in ports:
        for dst_expr in dst_exprs:
            cmd = [
                "ss", "-H", "-t", "-K",
                "state", "established",
                "src", f":{port}",
                "dst", dst_expr,
            ]
            try:
                p = subprocess.run(cmd, capture_output=True, text=True, timeout=5)
            except (OSError, subprocess.TimeoutExpired) as e:
                print(f"[error] ss port={port}: {type(e).__name__}", flush=True)
                complete = False
                continue
            if p.returncode != 0:
                print(f"[error] ss rc={p.returncode} port={port}", flush=True)
                complete = False
                continue
            if p.stdout.strip():
                killed += len([ln for ln in p.stdout.splitlines() if ln.strip()])
    return killed, complete


def fmt_mb(b):
    return f"{b / 1048576:.1f} MB"


def query_disabled_clients(cur):
    tables = {
        r[0]
        for r in cur.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()
    }
    inb_cols = {r[1] for r in cur.execute("PRAGMA table_info(inbounds)").fetchall()}
    local_node = "AND (i.node_id IS NULL OR i.node_id = 0)" if "node_id" in inb_cols else ""

    global_check = ""
    params = ()
    if "client_global_traffics" in tables:
        global_check = """OR EXISTS (SELECT 1 FROM client_global_traffics g
            WHERE g.email = t.email AND g.updated_at >= ? AND g.up + g.down >= t.total)"""
        params = (int(time.time() * 1000) - 86400000,)

    if {"clients", "client_inbounds", "inbounds"}.issubset(tables):
        joins = """JOIN clients c ON c.email = t.email
                   JOIN client_inbounds ci ON ci.client_id = c.id
                   JOIN inbounds i ON i.id = ci.inbound_id"""
        disabled = "c.enable = 0"
    elif {"client_traffics", "inbounds"}.issubset(tables):
        joins = "JOIN inbounds i ON i.id = t.inbound_id"
        disabled = "t.enable = 0"
    else:
        return []

    cur.execute(f"""
        SELECT t.email, t.total, GROUP_CONCAT(DISTINCT i.port), t.up + t.down
        FROM client_traffics t {joins}
        WHERE {disabled} AND t.total > 0 AND (t.up + t.down >= t.total {global_check})
          AND i.enable = 1 AND i.port > 0 {local_node}
        GROUP BY t.email
    """, params)
    return cur.fetchall()


def run():
    if not os.path.exists(DB_PATH):
        return
    now = int(time.time())
    state = load_state()
    before = json.dumps(state, sort_keys=True)
    handled = set(state.get("handled", []))
    state.pop("targets", None)
    last_alert = state["last_alert"]

    conn = sqlite3.connect(f"file:{DB_PATH}?mode=ro", uri=True, timeout=2.0)
    try:
        cur = conn.cursor()
        disabled_rows = query_disabled_clients(cur)
        disabled_emails = {r[0] for r in disabled_rows}

        handled.intersection_update(disabled_emails)
        pending = [row for row in disabled_rows if row[0] not in handled]
        ip_map = {}
        if pending:
            placeholders = ",".join("?" for _ in pending)
            cur.execute(
                f"SELECT client_email, ips FROM inbound_client_ips WHERE client_email IN ({placeholders})",
                [r[0] for r in pending],
            )
            ip_map = {email: parse_ips(raw, email) for email, raw in cur.fetchall()}
    finally:
        conn.close()

    for email, total_gb, ports_str, used in pending:
        total_gb = int(total_gb or 0)
        used = int(used or 0)
        ports = sorted({int(p) for p in str(ports_str).split(",") if p.isdigit()})
        ips = ip_map.get(email, [])

        if not ips:
            continue
        results = [kill_ip_on_ports(ip, ports) for ip in ips]
        total_killed = sum(count for count, _ in results)
        if total_killed > 0 and all(complete for _, complete in results):
            handled.add(email)
            state["handled"] = sorted(handled)
            save_state(state)
        if total_killed > 0:
            ports_lbl = ",".join(str(p) for p in ports)
            print(
                f"[kick] email={email} ports={ports_lbl} used={fmt_mb(used)}/{fmt_mb(total_gb)} killed={total_killed}",
                flush=True,
            )
            if now - int(last_alert.get(email, 0)) >= ALERT_COOLDOWN:
                conf = load_notify_conf()
                if conf.get("TG_TOKEN") and conf.get("TG_CHAT"):
                    host_alias = conf.get("TG_ALIAS") or socket.gethostname()
                    lines = [
                        f"⚠️ [{host_alias}] 禁用账号残留连接已截断",
                        f"用户：{email}",
                        f"入站端口：{ports_lbl}",
                        f"本机用量：{fmt_mb(used)} / 上限 {fmt_mb(total_gb)}",
                        f"已截断连接：{total_killed}",
                    ]
                    ALERT_DIR.mkdir(mode=0o700, exist_ok=True)
                    with tempfile.NamedTemporaryFile(dir=ALERT_DIR, delete=False, mode="w", encoding="utf-8") as msg:
                        msg.write("\n".join(lines))
                    os.rename(msg.name, msg.name + ".ready")
                    last_alert[email] = now

    state["handled"] = sorted(handled)
    if json.dumps(state, sort_keys=True) != before:
        save_state(state)


def deliver():
    if not ALERT_DIR.exists():
        return
    conf = load_notify_conf()
    if not conf.get("TG_TOKEN") or not conf.get("TG_CHAT"):
        return
    for path in sorted(ALERT_DIR.glob("*.ready")):
        if not send_tg(conf, path.read_text(encoding="utf-8")):
            return
        path.unlink()


def main():
    with open(LOCK_FILE, "w", encoding="utf-8") as lf:
        try:
            fcntl.flock(lf.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        run()


if __name__ == "__main__":
    if sys.argv[1:] == ["alerts"]:
        deliver()
    else:
        main()
