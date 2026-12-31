#!/usr/bin/env python3
"""Локальный LAN-сервер диагностики для OSINTAddon (строго локальная сеть).

Принимает события от iPhone (`POST /log`, `POST /ping`, `POST /crash`) и выдаёт
одноразовые команды из `debug_cmd.json` (`GET /cmd`).

Эндпоинты:
    POST /ping                 - проверка связи
    POST /log                  - приём событий (один dict или список)
    POST /crash                - приём краш-отчёта (сохранение JSON+TXT в logs/crashes/)
    GET  /cmd                  - выдача следующей команды из debug_cmd.json (204 если пусто)
    GET  /status               - статус моста, число строк лога и крашей
    GET  /recent?n=100&tag=... - последние N строк лога (JSON)
    GET  /tail?n=80            - последние N строк лога (plain text)
    GET  /crashes[?name=...]   - список сохранённых крашей или содержимое одного файла

Запуск сервера (совместимо с существующим режимом):
    python scripts/debug_bridge.py [--host 0.0.0.0] [--port 8765]

Утилитные команды CLI (без запуска сервера):
    python scripts/debug_bridge.py --status
    python scripts/debug_bridge.py --recent 80
    python scripts/debug_bridge.py --crashes
    python scripts/debug_bridge.py --dump-crashes
    python scripts/debug_bridge.py --dump-images
    python scripts/debug_bridge.py --dump-memory
    python scripts/debug_bridge.py --dump-ui-full
    python scripts/debug_bridge.py --dump-notifications
    python scripts/debug_bridge.py --dump-hooks
    python scripts/debug_bridge.py --heartbeat
    python scripts/debug_bridge.py --trace-vc on|off
    python scripts/debug_bridge.py --send-cmd '{"type":"action","action":"dump_state"}'
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

ROOT = Path(__file__).resolve().parent.parent
LOG_FILE = ROOT / "debug_live.log"
CMD_FILE = ROOT / "debug_cmd.json"
CRASH_DIR = ROOT / "logs" / "crashes"

_LOCK = threading.Lock()
_STARTED_AT = time.time()
_STATE: dict[str, object] = {
    "last_ping": None,
    "last_event_ts": None,
    "last_crash_file": None,
}
_SAFE_NAME_RE = re.compile(r"^[A-Za-z0-9._-]+$")


def _append_log(line: str) -> None:
    print(line, flush=True)
    with _LOCK:
        with LOG_FILE.open("a", encoding="utf-8") as fh:
            fh.write(line + "\n")


def _format_event(evt: dict) -> str:
    ts = evt.get("ts") or datetime.now().strftime("%H:%M:%S.%f")[:-3]
    tag = evt.get("tag") or "LOG"
    level = str(evt.get("level") or "info").lower()
    acct = evt.get("account")
    msg = evt.get("msg") or ""
    acct_part = f" [acct={acct}]" if acct else ""
    level_part = ""
    if level in ("error", "fatal", "crash"):
        level_part = " [ERR]"
    elif level in ("warn", "warning"):
        level_part = " [WARN]"
    return f"[{ts}] [{tag}]{level_part}{acct_part} {msg}"


def _read_last_lines(limit: int, tag_filter: str | None = None) -> tuple[int, list[str]]:
    limit = max(1, min(limit, 2000))
    needle = tag_filter.lower() if tag_filter else None
    with _LOCK:
        if not LOG_FILE.exists():
            return 0, []
        with LOG_FILE.open("r", encoding="utf-8", errors="replace") as fh:
            all_lines = [ln.rstrip("\r\n") for ln in fh]
    total = len(all_lines)
    if needle:
        filtered = [ln for ln in all_lines if needle in ln.lower()]
        return total, filtered[-limit:]
    return total, all_lines[-limit:]


def _write_cmd_file_atomic(data: object) -> None:
    tmp = CMD_FILE.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
    os.replace(tmp, CMD_FILE)


def _enqueue_command(cmd: dict) -> str:
    cmd_id = str(cmd.get("cmd_id") or cmd.get("id") or f"cli-{int(time.time() * 1000)}")
    cmd.setdefault("cmd_id", cmd_id)
    with _LOCK:
        existing: list[object] = []
        if CMD_FILE.exists():
            try:
                raw = CMD_FILE.read_text(encoding="utf-8").strip()
                if raw:
                    parsed = json.loads(raw)
                    if isinstance(parsed, list):
                        existing = parsed
                    elif isinstance(parsed, dict):
                        existing = [parsed]
            except Exception:
                existing = []
        existing.append(cmd)
        _write_cmd_file_atomic(existing)
    return cmd_id


def _queued_command_count() -> int:
    with _LOCK:
        if not CMD_FILE.exists():
            return 0
        try:
            raw = CMD_FILE.read_text(encoding="utf-8").strip()
            if not raw:
                return 0
            data = json.loads(raw)
            if isinstance(data, list):
                return len(data)
            if isinstance(data, dict):
                return 1
        except Exception:
            return 0
    return 0


def _pop_commands() -> object | None:
    with _LOCK:
        if not CMD_FILE.exists():
            return None
        try:
            raw = CMD_FILE.read_text(encoding="utf-8").strip()
            if not raw:
                CMD_FILE.unlink(missing_ok=True)
                return None
            data = json.loads(raw)
        except Exception as exc:
            _append_log(f"[{datetime.now().strftime('%H:%M:%S')}] [BRIDGE-ERR] Failed to parse debug_cmd.json: {exc}")
            CMD_FILE.unlink(missing_ok=True)
            return None

        if isinstance(data, list):
            if not data:
                CMD_FILE.unlink(missing_ok=True)
                return None
            cmd = data.pop(0)
            if data:
                _write_cmd_file_atomic(data)
            else:
                CMD_FILE.unlink(missing_ok=True)
            return cmd

        if isinstance(data, dict):
            CMD_FILE.unlink(missing_ok=True)
            return data

        CMD_FILE.unlink(missing_ok=True)
        return None


def _format_crash_txt(report: dict) -> str:
    preformatted = report.get("formattedText")
    if isinstance(preformatted, str) and preformatted.strip():
        return preformatted

    lines: list[str] = []
    ctype = str(report.get("type") or "unknown").upper()
    lines.append(f"=== CRASH REPORT [{ctype}] ===")
    lines.append(f"ID: {report.get('crashId', '-')} | Time: {report.get('timestamp', '-')}")
    if ctype == "SIGNAL":
        lines.append(
            f"Signal: {report.get('signalName', '-')} ({report.get('signal', 0)}) "
            f"code={report.get('signalCodeName', '-')} ({report.get('signalCode', 0)}) "
            f"fault={report.get('faultAddress', '0x0')}"
        )
    elif ctype == "EXCEPTION":
        lines.append(f"Exception: {report.get('exceptionName', '-')}")
        lines.append(f"Reason: {report.get('reason', '-')}")
    else:
        lines.append(f"Reason: {report.get('reason', 'Unclean exit')}")

    lines.append(
        f"Addon: {report.get('addonVersion', '-')} | App: {report.get('appVersion', '-')} ({report.get('appBuild', '-')}) "
        f"| OS: {report.get('osVersion', '-')} | Device: {report.get('deviceModel', '-')}"
    )
    lines.append(
        f"Uptime: {report.get('uptimeSec', 0)}s | BG: {report.get('inBackground', False)} "
        f"| LastVC: {report.get('lastVC', '-')} | LastAction: {report.get('lastAction', '-')}"
    )
    avail_mb = int(report.get("availMemBytes") or 0) // (1024 * 1024)
    foot_mb = int(report.get("physFootprintBytes") or 0) // (1024 * 1024)
    res_mb = int(report.get("residentBytes") or 0) // (1024 * 1024)
    lines.append(
        f"Memory: avail={avail_mb}MB footprint={foot_mb}MB resident={res_mb}MB "
        f"warns={report.get('memWarnings', 0)} thermal={report.get('thermalState', 'unknown')} lpm={report.get('lowPowerMode', False)}"
    )

    regs = report.get("registers")
    if isinstance(regs, dict):
        lines.append("ARM64 Registers:")
        lines.append(
            f"  pc={regs.get('pc', '-')} lr={regs.get('lr', '-')} sp={regs.get('sp', '-')} fp={regs.get('fp', '-')}"
        )
        lines.append(
            f"  x0={regs.get('x0', '-')} x1={regs.get('x1', '-')} x2={regs.get('x2', '-')} x3={regs.get('x3', '-')}"
        )
        lines.append(
            f"  x4={regs.get('x4', '-')} x5={regs.get('x5', '-')} x6={regs.get('x6', '-')} x7={regs.get('x7', '-')}"
        )

    frames = report.get("frames")
    if isinstance(frames, list) and frames:
        lines.append("Backtrace:")
        for fr in frames:
            if not isinstance(fr, dict):
                continue
            lines.append(f"  #{int(fr.get('idx', 0)):02d} {fr.get('addr', '0x0')} {fr.get('sym', '<unknown>')}")

    crumbs = report.get("breadcrumbs")
    if isinstance(crumbs, list) and crumbs:
        lines.append("Breadcrumbs:")
        for cb in crumbs:
            if not isinstance(cb, dict):
                continue
            lines.append(f"  #{cb.get('seq', 0)} [{cb.get('tag', 'EVT')}] {cb.get('detail', '')}")

    return "\n".join(lines) + "\n"


def _save_crash_report(report: dict, client_ip: str) -> dict[str, str]:
    CRASH_DIR.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now().strftime("%Y%m%d_%H%M%S")
    raw_id = str(report.get("crashId") or "r")
    safe_id = re.sub(r"[^A-Za-z0-9_-]", "_", raw_id)[:24] or "r"
    base_name = f"crash_{stamp}_{safe_id}"
    json_path = CRASH_DIR / f"{base_name}.json"
    txt_path = CRASH_DIR / f"{base_name}.txt"

    idx = 1
    while json_path.exists() or txt_path.exists():
        base_name = f"crash_{stamp}_{safe_id}_{idx}"
        json_path = CRASH_DIR / f"{base_name}.json"
        txt_path = CRASH_DIR / f"{base_name}.txt"
        idx += 1

    txt_content = _format_crash_txt(report)
    with _LOCK:
        json_path.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
        txt_path.write_text(txt_content, encoding="utf-8")
        _STATE["last_crash_file"] = str(txt_path.relative_to(ROOT))

    ctype = str(report.get("type") or "unknown").upper()
    headline = str(
        report.get("signalName")
        or report.get("exceptionName")
        or report.get("reason")
        or "crash"
    )[:120]
    top_frame = ""
    frames = report.get("frames")
    if isinstance(frames, list) and frames and isinstance(frames[0], dict):
        top_frame = f" top={frames[0].get('sym', '?')}"
    rel_txt = str(txt_path.relative_to(ROOT)).replace("\\", "/")
    banner = "=" * 68
    _append_log(banner)
    _append_log(
        f"[{datetime.now().strftime('%H:%M:%S')}] [!!! CRASH RECEIVED !!!] "
        f"type={ctype} {headline}{top_frame} from={client_ip} -> {rel_txt}"
    )
    _append_log(banner)
    return {"json": rel_txt.replace(".txt", ".json"), "txt": rel_txt, "name": base_name}


def _list_crashes(limit: int = 20) -> list[dict[str, object]]:
    if not CRASH_DIR.exists():
        return []
    files = sorted(CRASH_DIR.glob("*.json"), key=lambda p: p.stat().st_mtime, reverse=True)
    items: list[dict[str, object]] = []
    for p in files[: max(1, min(limit, 100))]:
        try:
            data = json.loads(p.read_text(encoding="utf-8", errors="replace"))
            frames = data.get("frames") if isinstance(data.get("frames"), list) else []
            top_sym = frames[0].get("sym") if frames and isinstance(frames[0], dict) else None
            items.append(
                {
                    "name": p.name,
                    "txt": p.with_suffix(".txt").name if p.with_suffix(".txt").exists() else None,
                    "type": data.get("type"),
                    "crashId": data.get("crashId"),
                    "timestamp": data.get("timestamp"),
                    "signalName": data.get("signalName"),
                    "exceptionName": data.get("exceptionName"),
                    "reason": str(data.get("reason") or "")[:160],
                    "lastVC": data.get("lastVC"),
                    "topFrame": top_sym,
                    "addonVersion": data.get("addonVersion"),
                    "size": p.stat().st_size,
                }
            )
        except Exception as exc:
            items.append({"name": p.name, "error": str(exc)})
    return items


def _read_crash_file(name: str) -> tuple[str, str] | None:
    if not name or not _SAFE_NAME_RE.match(name) or ".." in name:
        return None
    target = (CRASH_DIR / name).resolve()
    try:
        target.relative_to(CRASH_DIR.resolve())
    except ValueError:
        return None
    if not target.is_file():
        return None
    if target.suffix == ".json":
        return "application/json; charset=utf-8", target.read_text(encoding="utf-8", errors="replace")
    if target.suffix == ".txt":
        return "text/plain; charset=utf-8", target.read_text(encoding="utf-8", errors="replace")
    return None


class DebugBridgeHandler(BaseHTTPRequestHandler):
    def log_message(self, format: str, *args) -> None:  # noqa: A002
        return

    def _send_json(self, code: int, payload: object) -> None:
        raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _send_text(self, code: int, text: str, content_type: str = "text/plain; charset=utf-8") -> None:
        raw = text.encode("utf-8", errors="replace")
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _read_json(self, max_bytes: int = 2 * 1024 * 1024) -> object | None:
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = 0
        if length <= 0 or length > max_bytes:
            return None
        raw = self.rfile.read(length)
        return json.loads(raw.decode("utf-8", errors="replace"))

    def do_POST(self) -> None:  # noqa: N802
        path = urlparse(self.path).path
        client_ip = self.client_address[0]

        if path == "/ping":
            try:
                body = self._read_json() or {}
            except Exception:
                body = {}
            now = datetime.now().strftime("%H:%M:%S")
            acct = body.get("account") if isinstance(body, dict) else None
            ver = body.get("version") if isinstance(body, dict) else None
            with _LOCK:
                _STATE["last_ping"] = f"{now} {client_ip} acct={acct} ver={ver}"
            _append_log(f"[{now}] [PING] Connected from {client_ip} acct={acct} version={ver}")
            self._send_json(200, {"ok": True})
            return

        if path == "/log":
            try:
                length = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                length = 0
            if length <= 0 or length > 2 * 1024 * 1024:
                self._send_json(400, {"ok": False, "error": "invalid content length"})
                return
            raw_text = self.rfile.read(length).decode("utf-8", errors="replace")
            content_type = (self.headers.get("Content-Type") or "").lower()

            now = datetime.now().strftime("%H:%M:%S")
            with _LOCK:
                _STATE["last_event_ts"] = now

            if "text/plain" in content_type or not raw_text.lstrip().startswith(("{", "[")):
                for line in raw_text.splitlines():
                    line = line.strip()
                    if line:
                        _append_log(line)
                self._send_json(200, {"ok": True})
                return

            try:
                payload = json.loads(raw_text)
            except Exception as exc:
                self._send_json(400, {"ok": False, "error": str(exc)})
                return

            if isinstance(payload, dict):
                _append_log(_format_event(payload))
            elif isinstance(payload, list):
                for item in payload:
                    if isinstance(item, dict):
                        _append_log(_format_event(item))
            self._send_json(200, {"ok": True})
            return

        if path == "/crash":
            try:
                payload = self._read_json(max_bytes=10 * 1024 * 1024)
            except Exception as exc:
                self._send_json(400, {"ok": False, "error": str(exc)})
                return
            saved: list[dict[str, str]] = []
            if isinstance(payload, dict):
                saved.append(_save_crash_report(payload, client_ip))
            elif isinstance(payload, list):
                for item in payload:
                    if isinstance(item, dict):
                        saved.append(_save_crash_report(item, client_ip))
            else:
                self._send_json(400, {"ok": False, "error": "expected JSON object or array"})
                return
            self._send_json(200, {"ok": True, "saved": saved})
            return

        self._send_json(404, {"ok": False, "error": "not found"})

    def do_GET(self) -> None:  # noqa: N802
        parsed = urlparse(self.path)
        path = parsed.path
        qs = parse_qs(parsed.query)

        if path == "/status":
            lines = 0
            with _LOCK:
                if LOG_FILE.exists():
                    with LOG_FILE.open("r", encoding="utf-8", errors="replace") as fh:
                        lines = sum(1 for _ in fh)
                last_ping = _STATE["last_ping"]
                last_event = _STATE["last_event_ts"]
                last_crash = _STATE["last_crash_file"]
            crashes = _list_crashes(limit=5)
            self._send_json(
                200,
                {
                    "ok": True,
                    "log_file": str(LOG_FILE),
                    "lines": lines,
                    "crashes_dir": str(CRASH_DIR),
                    "crash_count": len(list(CRASH_DIR.glob("*.json"))) if CRASH_DIR.exists() else 0,
                    "latest_crash": crashes[0] if crashes else None,
                    "last_crash_file": last_crash,
                    "last_ping": last_ping,
                    "last_event_ts": last_event,
                    "queued_commands": _queued_command_count(),
                    "uptime_sec": int(time.time() - _STARTED_AT),
                },
            )
            return

        if path == "/recent":
            try:
                n = int((qs.get("n") or ["100"])[0])
            except ValueError:
                n = 100
            tag = (qs.get("tag") or [None])[0]
            total, lines = _read_last_lines(n, tag_filter=tag)
            self._send_json(200, {"ok": True, "total": total, "count": len(lines), "lines": lines})
            return

        if path == "/tail":
            try:
                n = int((qs.get("n") or ["80"])[0])
            except ValueError:
                n = 80
            tag = (qs.get("tag") or [None])[0]
            _, lines = _read_last_lines(n, tag_filter=tag)
            self._send_text(200, "\n".join(lines) + ("\n" if lines else ""))
            return

        if path == "/crashes":
            name = (qs.get("name") or [None])[0]
            if name:
                result = _read_crash_file(name)
                if not result:
                    self._send_json(404, {"ok": False, "error": "crash file not found"})
                    return
                ctype, content = result
                self._send_text(200, content, content_type=ctype)
                return
            try:
                lim = int((qs.get("limit") or ["20"])[0])
            except ValueError:
                lim = 20
            items = _list_crashes(limit=lim)
            self._send_json(200, {"ok": True, "crashes_dir": str(CRASH_DIR), "count": len(items), "crashes": items})
            return

        if path == "/cmd":
            cmd = _pop_commands()
            if cmd is None:
                self.send_response(204)
                self.end_headers()
                return
            _append_log(
                f"[{datetime.now().strftime('%H:%M:%S')}] [CMD-SENT] "
                f"to {self.client_address[0]}: {json.dumps(cmd, ensure_ascii=False)}"
            )
            self._send_json(200, cmd)
            return

        self._send_json(404, {"ok": False, "error": "not found"})


def _cli_status(port: int) -> int:
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/status", timeout=1.5) as resp:
            print(resp.read().decode("utf-8", errors="replace"))
            return 0
    except (urllib.error.URLError, TimeoutError, OSError):
        pass

    total, _ = _read_last_lines(1)
    crashes = _list_crashes(limit=5)
    summary = {
        "ok": True,
        "server_running": False,
        "log_file": str(LOG_FILE),
        "lines": total,
        "crashes_dir": str(CRASH_DIR),
        "crash_count": len(list(CRASH_DIR.glob("*.json"))) if CRASH_DIR.exists() else 0,
        "latest_crash": crashes[0] if crashes else None,
        "queued_commands": _queued_command_count(),
    }
    print(json.dumps(summary, ensure_ascii=False, indent=2))
    return 0


def main() -> int:
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")

    parser = argparse.ArgumentParser(description="OSINTAddon LAN debug bridge")
    parser.add_argument("--host", default="0.0.0.0", help="Bind address (default: 0.0.0.0)")
    parser.add_argument("--port", type=int, default=8765, help="TCP port (default: 8765)")

    # Read-only CLI helpers
    parser.add_argument("--status", action="store_true", help="Print server or local log/crash status and exit")
    parser.add_argument("--recent", type=int, metavar="N", help="Print last N lines of debug_live.log and exit")
    parser.add_argument("--tag", default=None, help="Optional case-insensitive filter for --recent")
    parser.add_argument("--crashes", action="store_true", help="List saved crash reports in logs/crashes/ and exit")

    # Command-queue shortcuts
    parser.add_argument("--send-cmd", metavar="JSON", help="Queue raw JSON command into debug_cmd.json")
    parser.add_argument("--dump-crashes", action="store_true", help="Queue dump_crashes command")
    parser.add_argument("--dump-images", action="store_true", help="Queue dump_images command")
    parser.add_argument("--dump-memory", action="store_true", help="Queue dump_memory command")
    parser.add_argument("--dump-ui-full", action="store_true", help="Queue dump_ui_full command")
    parser.add_argument("--dump-notifications", action="store_true", help="Queue dump_notifications command")
    parser.add_argument("--dump-hooks", action="store_true", help="Queue dump_hooks command")
    parser.add_argument("--heartbeat", action="store_true", help="Queue heartbeat command")
    parser.add_argument("--trace-vc", choices=["on", "off"], help="Queue trace_vc toggle command")

    args = parser.parse_args()

    if args.status:
        return _cli_status(args.port)
    if args.recent is not None:
        _, lines = _read_last_lines(args.recent, tag_filter=args.tag)
        for ln in lines:
            print(ln)
        return 0
    if args.crashes:
        items = _list_crashes(limit=30)
        print(json.dumps({"crashes_dir": str(CRASH_DIR), "count": len(items), "crashes": items}, ensure_ascii=False, indent=2))
        return 0

    queued: list[str] = []
    if args.send_cmd:
        obj = json.loads(args.send_cmd)
        if not isinstance(obj, dict):
            print("Error: --send-cmd must be a JSON object", file=sys.stderr)
            return 2
        queued.append(_enqueue_command(obj))

    simple_actions = [
        (args.dump_crashes, "dump_crashes"),
        (args.dump_images, "dump_images"),
        (args.dump_memory, "dump_memory"),
        (args.dump_ui_full, "dump_ui_full"),
        (args.dump_notifications, "dump_notifications"),
        (args.dump_hooks, "dump_hooks"),
        (args.heartbeat, "heartbeat"),
    ]
    for enabled, action_name in simple_actions:
        if enabled:
            queued.append(_enqueue_command({"type": "action", "action": action_name}))

    if args.trace_vc:
        queued.append(_enqueue_command({"type": "action", "action": "trace_vc", "enabled": args.trace_vc == "on"}))

    if queued:
        print(f"Queued {len(queued)} command(s) -> {CMD_FILE}: {', '.join(queued)}")
        return 0

    CRASH_DIR.mkdir(parents=True, exist_ok=True)
    server = ThreadingHTTPServer((args.host, args.port), DebugBridgeHandler)
    _append_log(
        f"[{datetime.now().strftime('%H:%M:%S')}] [BRIDGE] Listening on {args.host}:{args.port} "
        f"-> {LOG_FILE} (crashes -> {CRASH_DIR})"
    )
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nStopping debug bridge.", flush=True)
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
