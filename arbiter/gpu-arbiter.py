#!/usr/bin/env python
"""GPU arbiter v2: Strata (:8080) <-> ComfyUI (:8188) handoff on one 32 GB card.

usage: gpu-arbiter.py [--dry-run] [--idle 30] [--poll 5] [--port 8090]

Fixes over v1 (self-review 2026-11-12):
  1. ComfyUI /free REQUIRES a JSON body (server: `await request.json()`) -> send flags.
  2. Strata /unload answers {"status":"unloaded"|...} (measured) -> parse JSON, fall back to raw.
  3. unload/load run in worker threads; the poll loop never blocks on wait=300.
  4. Phase flips only on real success; "busy" after wait -> stay LLM_RESIDENT, retry next tick.
  5. Re-unload if Strata auto-reloaded mid-window (ensure_loaded reloads on any stray request).
  6. /load read timeout 600 s (gyro-m expert streaming beats 30 s).
  7. Absolute log path; all STATE access under one lock.
  8. Strata auto-load caveat: any local request during the window reloads the model
     (GpuBusy while ComfyUI holds VRAM). Long-window agent turns must run on :3050 / LAN peer.
"""
import json
import os
import sys
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
LOG_PATH = os.path.join(HERE, "arbiter.log")
STRATA = "http://127.0.0.1:8080"
COMFY = "http://127.0.0.1:8188"
UNLOAD_WAIT_S = 300.0

DRY = "--dry-run" in sys.argv
IDLE_S = 30.0
POLL_S = 5.0
PORT = 8090
for i, a in enumerate(sys.argv):
    if a == "--idle" and i + 1 < len(sys.argv): IDLE_S = float(sys.argv[i + 1])
    if a == "--poll" and i + 1 < len(sys.argv): POLL_S = float(sys.argv[i + 1])
    if a == "--port" and i + 1 < len(sys.argv): PORT = int(sys.argv[i + 1])

LOCK = threading.Lock()
BUSY = {"unload": False, "load": False}
STATE = {
    "phase": "LLM_RESIDENT",
    "paused": DRY,
    "strata_loaded": None, "strata_busy": None,
    "comfy_up": None, "comfy_running": 0, "comfy_pending": 0,
    "comfy_idle_since": None,
    "last_action": None, "last_error": None,
}


def log(msg):
    line = time.strftime("%Y-%m-%d %H:%M:%S ") + msg
    print(line, flush=True)
    try:
        with open(LOG_PATH, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except OSError:
        pass


def http(method, url, body=None, timeout=10):
    data = json.dumps(body if body is not None else {}).encode() if method == "POST" else None
    req = urllib.request.Request(url, data=data, method=method,
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        raw = r.read()
    return json.loads(raw) if raw.strip() else {}


def set_state(**kw):
    with LOCK:
        STATE.update(kw)


def probe():
    err = None
    try:
        models = http("GET", STRATA + "/v1/models", timeout=8)
        loaded = bool(models.get("data")) and models["data"][0]["status"]["value"] == "loaded"
        st = http("GET", STRATA + "/status", timeout=8)
        set_state(strata_loaded=loaded, strata_busy=bool(st.get("busy")))
    except Exception as e:
        err = "strata: %s" % e
        set_state(strata_loaded=None)
    try:
        q = http("GET", COMFY + "/queue", timeout=8)
        set_state(comfy_up=True, comfy_running=len(q.get("queue_running") or []),
                  comfy_pending=len(q.get("queue_pending") or []))
    except Exception as e:
        err = "comfy: %s" % e
        set_state(comfy_up=False, comfy_running=0, comfy_pending=0)
    if err:
        set_state(last_error=err)


def worker(kind, fn):
    with LOCK:
        if BUSY[kind] or STATE["paused"]:
            return
        BUSY[kind] = True

    def run():
        try:
            fn()
        finally:
            with LOCK:
                BUSY[kind] = False
    threading.Thread(target=run, daemon=True).start()


def do_unload():
    def fn():
        if DRY:
            log("DRY-RUN: would POST /unload?wait=%d" % UNLOAD_WAIT_S)
            set_state(phase="GPU_FOR_COMFY", comfy_idle_since=None,
                      last_action="dry unload (intended)")
            return
        url = STRATA + "/unload?wait=%d" % UNLOAD_WAIT_S
        try:
            req = urllib.request.Request(url, data=b"{}", method="POST",
                                         headers={"Content-Type": "application/json"})
            with urllib.request.urlopen(req, timeout=UNLOAD_WAIT_S + 30) as r:
                raw = r.read().decode(errors="replace").strip()
            try:
                result = str(json.loads(raw).get("status", raw))
            except Exception:
                result = raw
        except Exception as e:
            set_state(last_error="unload: %s" % e)
            log("unload failed: %s (stay %s, retry next tick)" % (e, STATE["phase"]))
            return
        if result in ("unloaded", "not loaded"):
            set_state(phase="GPU_FOR_COMFY", comfy_idle_since=None,
                      last_action="unload -> %s" % result, strata_loaded=False)
            log("unloaded (%s); window=GPU_FOR_COMFY" % result)
        else:  # busy / unsupported
            set_state(last_action="unload -> %s (no phase flip)" % result,
                      last_error="unload still %s" % result)
            log("unload answered %s; stay LLM_RESIDENT, retry next tick" % result)
    worker("unload", fn)


def do_restore():
    def fn():
        if DRY:
            log("DRY-RUN: would POST :8188/free {unload_models,free_memory} then POST /load")
            set_state(phase="LLM_RESIDENT", last_action="dry restore (intended)")
            return
        try:
            http("POST", COMFY + "/free", body={"unload_models": True, "free_memory": True}, timeout=30)
        except Exception as e:
            log("comfy /free failed (ignored): %s" % e)
        try:
            req = urllib.request.Request(STRATA + "/load", data=b"{}", method="POST",
                                         headers={"Content-Type": "application/json"})
            with urllib.request.urlopen(req, timeout=600) as r:
                raw = r.read().decode(errors="replace").strip()
            try:
                parsed = json.loads(raw) if raw else {}
            except Exception:
                parsed = {"raw": raw}
            set_state(phase="LLM_RESIDENT", last_action="load -> %s" % json.dumps(parsed)[:120],
                      strata_loaded=True)
            log("reloaded Strata; window=LLM_RESIDENT")
        except Exception as e:
            set_state(last_error="load: %s" % e)
            log("load failed: %s (stay GPU_FOR_COMFY, retry next tick)" % e)
    worker("load", fn)


def loop():
    while True:
        probe()
        with LOCK:
            busy = STATE["comfy_running"] > 0 or STATE["comfy_pending"] > 0
            up = bool(STATE["comfy_up"])
            loaded = STATE["strata_loaded"]
            phase = STATE["phase"]
            idle_since = STATE["comfy_idle_since"]
            paused = STATE["paused"]
        now = time.time()
        if up and not busy:
            idle_since = idle_since or now
            set_state(comfy_idle_since=idle_since)
        elif busy:
            idle_since = None
            set_state(comfy_idle_since=None)
        if not paused:
            if busy and loaded:                       # rule 1 + mid-window reload backstop
                do_unload()
            elif phase == "GPU_FOR_COMFY" and loaded is False:
                idle_ok = idle_since is not None and (now - idle_since) >= IDLE_S
                if idle_ok or not up:                # crash recovery: comfy gone -> restore
                    do_restore()
        time.sleep(POLL_S)


class Handler(BaseHTTPRequestHandler):
    def _reply(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        with LOCK:
            self._reply(200, dict(STATE, dry_run=DRY, busy_worker=BUSY.copy()))

    def do_POST(self):
        p = self.path.split("?")[0]
        if p == "/free":
            do_unload()
        elif p == "/restore":
            do_restore()
        elif p == "/pause":
            set_state(paused=True)
        elif p == "/resume":
            set_state(paused=False)
        else:
            self._reply(404, {"error": "unknown"})
            return
        with LOCK:
            self._reply(200, dict(STATE, dry_run=DRY, busy_worker=BUSY.copy()))

    def log_message(self, *a):
        pass


if __name__ == "__main__":
    threading.Thread(target=loop, daemon=True).start()
    log("arbiter v2 up on :%d (dry_run=%s idle=%.0fs poll=%.0fs)" % (PORT, DRY, IDLE_S, POLL_S))
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
