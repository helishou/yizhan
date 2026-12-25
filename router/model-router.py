"""One-port multi-model front for Strata.

Public:  http://127.0.0.1:8080   (this process; OpenAI/Anthropic compatible passthrough)
Internal: http://127.0.0.1:8099  (whichever Strata model is currently loaded)

The model named in each request body picks the profile. If another model is
loaded, it is stopped first (VRAM is one card), then the wanted profile is
launched on the internal port and the request is forwarded once it reports
"loaded". Streaming responses are passed through byte for byte.

Endpoints of its own:
    GET  /status              which model is loaded, switch history, inflight
    GET  /v1/models           both model ids (so a client can discover them)
    POST /router/switch       {"model": "..."} -> switch without sending a request
    POST /router/unload       stop the loaded model, free VRAM
    POST /router/pause|resume block/unblock switching

Usage:
    python model-router.py            # serve on 8080, internal 8099
    python model-router.py --dry-run  # never start/stop anything, only report
"""
from __future__ import annotations

import argparse
import http.client
import json
import os
import re
import socket
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# The router runs under pythonw.exe with no console, but tasklist/netstat/
# nvidia-smi/powershell children each get a fresh console window unless told
# otherwise - that was the black window flashing every few seconds. Always
# spawn console tools without one.
NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)

# pythonw.exe (the hidden launcher used at logon) has no console: sys.stdout and
# sys.stderr are None there, so the first print() in log() raised AttributeError and
# the router died silently before writing router.log. Point them at a file instead.
if sys.stdout is None or sys.stderr is None:
    try:
        _boot = open(
            os.path.join(os.path.dirname(os.path.abspath(__file__)), "router.boot.log"),
            "a", encoding="utf-8", buffering=1,
        )
    except OSError:
        _boot = None
    if _boot is not None:
        if sys.stdout is None:
            sys.stdout = _boot
        if sys.stderr is None:
            sys.stderr = _boot

PUBLIC_PORT = 8080
BASALT_PORT = 8098          # old Qwen4 Basalt long-lived service
MUSE_PORT = 8082            # Muse Glimmer Basalt service
STRATA_PORT = 8099          # the port the router launches Strata profiles on

# The only model name clients see. Whatever they send (this id, an old alias, or nothing)
# resolves to the target the tray picked, so a client never has to know which engine runs.
PUBLIC_MODEL_ID = "local"
# A request that names no max_tokens gets the whole remaining context as its output cap, and the
# engine then splits that into a thinking budget plus answer room (--answer-room auto). With a 1M
# context that is a ~770k-token thinking budget: one such request holds the card for hours and
# queues every other client behind it. Fill a sane default when the field is absent; an explicit
# max_tokens from the client is always passed through untouched.
DEFAULT_MAX_TOKENS = int(os.environ.get("ROUTER_DEFAULT_MAX_TOKENS", "16384"))
# Stable "created" for /v1/models: the API needs one, and it should not change per request.
MODEL_CREATED_AT = int(time.time())

CTRL_ROOT = r"C:/Users/wxy/AppData/Local/Strata/components/control"
CTRL_DIR = CTRL_ROOT + "/current"          # stable junction -> active version; synced at startup
ENGINE_ROOT = r"C:/Users/wxy/AppData/Local/Strata/components/engine"
ENGINE_DIR = ENGINE_ROOT + "/current"      # stable junction -> active engine; synced at startup
CTRL_PY = CTRL_DIR + "/python/python.exe"
PROFILE_DIR = r"C:/Users/wxy/AppData/Local/Strata/launch"
HERE = os.path.dirname(os.path.abspath(__file__))
LOG = r"C:/Users/wxy/Strata/router/router.log"
# Strata has no wall-clock timeout for a generation that stops producing tokens (a window the
# driver is paging can hang forever). Without a guard here the passthrough waits on it for ever
# and the client just sits "pending", so drop a request after this long with no bytes upstream.
STALL_TIMEOUT = float(os.environ.get("ROUTER_STALL_TIMEOUT", "180"))

# engine="basalt": served by a Basalt service on its own port. The router probes it,
# can start/stop that specific instance, and hands the GPU over by stopping the others;
# it never launches a Strata profile for it. Two Basalt models use separate ports:
#   qwen4-35b-a3b-nvfp4 -> :8098 (D:\Basalt legacy layout)
#   muse-uncensored     -> :8082 (C:\Users\wxy\basalt)
# engine="strata": the router launches the `profile` on :8099 as before.
BASALT_LAUNCHER = r"D:\Basalt\basalt-launch-detached.py"
BASALT_PYW = r"C:\Users\wxy\AppData\Roaming\uv\python\cpython-3.11-windows-x86_64-none\pythonw.exe"
BASALT_START_HINT = r"powershell -NoProfile -ExecutionPolicy Bypass -File D:\Basalt\basalt-start.ps1"
MUSE_ROOT = r"C:\Users\wxy\basalt"
MUSE_VERSION_DIR = MUSE_ROOT + r"\basalt-v0.10.0-windows-x64"
MUSE_START_SCRIPT = MUSE_VERSION_DIR + r"\start-basalt.ps1"
MUSE_START_VBS = MUSE_VERSION_DIR + r"\start-basalt-hidden.vbs"
MUSE_STOP_SCRIPT = MUSE_VERSION_DIR + r"\stop-basalt.ps1"
MUSE_PID_FILE = MUSE_ROOT + r"\basalt-serve.pid"
# Keep a Basalt control server alive across a switch: POST /pause {"unload": true} frees its
# VRAM, POST /wake {} brings the weights back without paying the ~23 s python/torch start
# again (its own "external GPU ownership" route, docs/running.md). 0 = old taskkill behaviour.
BASALT_KEEPALIVE = os.environ.get("ROUTER_BASALT_KEEPALIVE", "1").strip().lower() not in ("0", "false", "no", "off")

# ---- the model table ----------------------------------------------------------------
# engine="basalt": two independent long-lived services registered by hand (they are not
# Strata launch profiles and the router never launches them itself).
# engine="strata": discovered from C:/Users/wxy/AppData/Local/Strata/launch/*.json — see
# discover_strata_models() below. Adding a model = dropping its profile there; nothing in
# this file needs editing for it.
BASALT_MODELS_DEF = {
    "qwen4-35b-a3b-nvfp4": {
        "engine": "basalt", "profile": "basalt-external", "port": BASALT_PORT,
        "label": "Qwen4-35B-A3B NVFP4", "n_ctx": 1048576, "vision": True,
        # The engine's own alias (basalt_config.json "alias"), which is what its /v1/models reports
        # and what its replies name. Kept equal to PUBLIC_MODEL_ID so a client sees the id it asked
        # for; served_model() maps it back to this key so the rest of the router stays unchanged.
        "served_as": "local",
        # Basalt keeps its own serve log; the tray reads speed/acceptance from it (there is no
        # Strata launch profile for an external engine, so the profile->log lookup cannot work).
        "log": r"D:\Basalt\serve.log",
        # Only processes whose executable lives under this installation belong to this instance.
        # Stopping follows the port listener's process tree and this root; never a global image kill.
        "process_root": r"D:\Basalt",
    },
    "muse-uncensored": {
        "engine": "basalt", "profile": "basalt-muse", "port": MUSE_PORT,
        "label": "Muse Glimmer 1.5 30B Uncensored NVFP4", "n_ctx": 262144, "vision": True,
        "served_as": "muse-uncensored",
        "log": r"C:\Users\wxy\basalt\basalt-serve.out.log",
        "start_script": MUSE_START_SCRIPT,
        # The router is a console-less pythonw; powershell.exe spawned straight from it dies
        # silently, so the start script is reached through a hidden ShellExecute VBS launcher.
        "start_vbs": MUSE_START_VBS,
        "stop_script": MUSE_STOP_SCRIPT,
        "pid_file": MUSE_PID_FILE,
        "workdir": MUSE_VERSION_DIR,
        "process_root": MUSE_VERSION_DIR,
        "config_path": MUSE_VERSION_DIR + r"\basalt_config.json",
        "start_hint": r"powershell -NoProfile -ExecutionPolicy Bypass -File " + MUSE_START_SCRIPT,
    },
}
#: only the pretty name for the tray; a discovered model without one is labelled by its id.
STRATA_LABELS = {
    "qwen3.8-flash-next-gyro-gyro-m": "Gyro-M 256K",
    "muse-glimmer-q4-sakura": "Muse Glimmer 30B Coder393 Sakura Uncensored Q4",
}
DEFAULT_MODEL = "qwen4-35b-a3b-nvfp4"
BASALT_MODELS = set(BASALT_MODELS_DEF)
#: hand-written aliases only; resolve_model ignores an id that is not in MODELS, so this
#: table never has to change when a profile is added or removed.
ALIASES_BASE = {
    "local": DEFAULT_MODEL,
    "qwen4": "qwen4-35b-a3b-nvfp4",
    "qwen4-nvfp4": "qwen4-35b-a3b-nvfp4",
    "basalt": "qwen4-35b-a3b-nvfp4",
    "muse": "muse-uncensored",
    "muse-uncensored": "muse-uncensored",
    "muse-glimmer": "muse-uncensored",
    "muse-glimmer-1.5": "muse-uncensored",
    "uncensored": "muse-uncensored",
    "muse-q4": "muse-glimmer-q4-sakura",
    "muse-glimmer-q4": "muse-glimmer-q4-sakura",
    "sakura": "muse-glimmer-q4-sakura",
    "sakura-q4": "muse-glimmer-q4-sakura",
    "muse-glimmer-30b": "muse-glimmer-q4-sakura",
    "gyro-m": "qwen3.8-flash-next-gyro-gyro-m",
    "strata": "qwen3.8-flash-next-gyro-gyro-m",
    "qwen4-ablit": "qwen4-35b-a3b-nvfp4",
    "qwen4-q4-xl": "qwen4-35b-a3b-nvfp4",
    "qwen4-35b-a3b": "qwen4-35b-a3b-nvfp4",
}


def _profile_args_merged(cfg: dict) -> list[str]:
    """The profile's own `args` with `user_args` on top (same order serve.server runs them)."""
    args = [str(a) for a in (cfg.get("args") or [])]
    user = [str(a) for a in (cfg.get("user_args") or [])]
    if not user:
        return args
    uflags = {a for a in user if a.startswith("--")}
    kept: list[str] = []
    i = 0
    while i < len(args):
        a = args[i]
        if a.startswith("--"):
            j = i + 1
            while j < len(args) and not args[j].startswith("--"):
                j += 1
            if a not in uflags:
                kept.extend(args[i:j])
            i = j
        else:
            kept.append(a)
            i += 1
    return kept + user


def _profile_n_ctx(args: list[str]) -> int:
    """The context the profile will really run: --ctx (glimmer) / --max-context (gyro) / --capacity."""
    val = 0
    for flag in ("--max-context", "--ctx", "--capacity"):
        for i in range(len(args) - 1):
            if args[i] == flag:
                try:
                    val = max(val, int(args[i + 1]))
                except ValueError:
                    pass
    return val


def _profile_vision(cfg: dict, args: list[str]) -> bool:
    if "--vision" in args or "--mmproj" in args:
        return True
    v = cfg.get("vision")
    return bool(isinstance(v, dict) and (v.get("mmproj") or v.get("exe")))


def discover_strata_models() -> dict:
    """Every Strata launch profile in PROFILE_DIR becomes a model (engine="strata").

    id = the profile's `model_name`; context = its --ctx/--max-context; vision = --vision
    or --mmproj. One model_name can own several profiles (e.g. gyro-m-128k + gyro-m-256k):
    the one with the largest context wins. `*.choices.json` and `*.bak*` are skipped.
    """
    found: dict = {}
    try:
        names = sorted(os.listdir(PROFILE_DIR))
    except OSError as exc:
        print(f"[router] profile scan failed: {exc}", flush=True)
        return found
    for fn in names:
        low = fn.lower()
        if not low.endswith(".json") or low.endswith(".choices.json") or ".bak" in low:
            continue
        path = os.path.join(PROFILE_DIR, fn)
        try:
            with open(path, encoding="utf-8") as fh:
                cfg = json.load(fh)
        except (OSError, ValueError):
            continue
        if not isinstance(cfg, dict):
            continue
        mid = str(cfg.get("model_name") or "").strip()
        if not mid:
            continue
        args = _profile_args_merged(cfg)
        entry = {
            "engine": "strata", "profile": fn[:-5],
            "label": STRATA_LABELS.get(mid, mid),
            "n_ctx": _profile_n_ctx(args) or 131072,
            "vision": _profile_vision(cfg, args),
            "log": cfg.get("log"),
        }
        old = found.get(mid)
        if old is None or entry["n_ctx"] > old["n_ctx"]:
            found[mid] = entry
    return found


def build_aliases(models: dict) -> dict:
    out = dict(ALIASES_BASE)
    for mid, cfg in models.items():
        out.setdefault(str(mid).lower(), mid)
        prof = str(cfg.get("profile") or "").strip().lower()
        if prof and prof not in ("basalt-external", "basalt-muse"):
            out.setdefault(prof, mid)
    return out


def load_models() -> dict:
    """Hand-registered Basalt instances + the Strata profiles discovered on disk."""
    m = dict(BASALT_MODELS_DEF)
    m.update(discover_strata_models())
    return m


MODELS = load_models()
ALIASES = build_aliases(MODELS)


def refresh_models() -> bool:
    """Re-scan the launch profiles and swap the table when it changed, so a new/edited
    profile shows up without restarting the router (called from /status, /v1/models and the
    router/switch|load handlers)."""
    global MODELS, ALIASES
    new = load_models()
    if new == MODELS:
        return False
    added = sorted(set(new) - set(MODELS))
    removed = sorted(set(MODELS) - set(new))
    changed = sorted(k for k in (set(new) & set(MODELS)) if new[k] != MODELS[k])
    MODELS = new
    ALIASES = build_aliases(new)
    log(f"models refreshed from profiles: +{added} -{removed} ~{changed}")
    return True



def model_port(model_id: str | None = None) -> int:
    """Port that serves `model_id` (default: the current target's model)."""
    if not model_id:
        with STATE_LOCK:
            model_id = STATE.get("target") or STATE.get("current") or DEFAULT_MODEL
    cfg = MODELS.get(model_id) or {}
    if cfg.get("engine") == "basalt":
        return int(cfg.get("port") or BASALT_PORT)
    return STRATA_PORT


def model_hint(model_id: str | None) -> str:
    """How to start that Basalt instance by hand when the router could not."""
    cfg = MODELS.get(model_id or "") or {}
    return cfg.get("start_hint") or BASALT_START_HINT

STATE_LOCK = threading.RLock()
DRAIN = threading.Condition(STATE_LOCK)
STATE = {
    "current": None,          # model id currently served on the internal port
    "target": DEFAULT_MODEL,  # model the tray picked; decides engine and port
    "inflight": 0,            # requests being streamed right now
    "switches": [],           # recent switch records
    "paused": False,
    "dry_run": False,
    "lease": None,            # {"owner", "since", "until", "gave_up"}: someone else owns the GPU
    "load_seq": 0,            # bumped whenever a load must be abandoned (lease taken / manual unload)
    "last_load": None,        # {"at","model","ok","detail"}: outcome of the last load attempt
}
SWITCH_LOCK = threading.Lock()


def internal_port() -> int:
    """The port serving the current target's engine (Basalt per-model port, 8099 for Strata)."""
    with STATE_LOCK:
        tgt = STATE.get("target") or STATE.get("current") or DEFAULT_MODEL
    return model_port(tgt)


def target_engine() -> str:
    with STATE_LOCK:
        tgt = STATE.get("target") or STATE.get("current") or DEFAULT_MODEL
    return (MODELS.get(tgt) or {}).get("engine") or "strata"


def log(msg: str) -> None:
    line = f"{time.strftime('%Y-%m-%d %H:%M:%S')} {msg}"
    print(line, flush=True)
    try:
        os.makedirs(os.path.dirname(LOG), exist_ok=True)
        with open(LOG, "a", encoding="utf-8") as fh:
            fh.write(line + "\n")
    except OSError:
        pass


def resolve_model(name: str | None) -> str:
    """Map whatever a client or the tray sends to a model id in MODELS.

    Clients only ever send PUBLIC_MODEL_ID ("local") — or an old alias, or nothing at
    all — and get back the target the tray picked. The tray itself sends a concrete id
    (or "engine/model"). An unknown name therefore falls back to the target instead of
    erroring: the routing decision belongs to the tray, not to the caller.
    """
    if name:
        n = name.strip()
        if n in MODELS:
            return n
        if "/" in n:                      # "basalt/qwen4-35b-a3b-nvfp4"
            tail = n.split("/", 1)[1]
            if tail in MODELS:
                return tail
        hit = ALIASES.get(n.lower())
        if hit and hit in MODELS:
            return hit
    with STATE_LOCK:
        return STATE.get("target") or DEFAULT_MODEL


def rewrite_model_field(body: bytes, model_id: str) -> bytes:
    """Put the engine's own model id in the request before forwarding it.

    Clients send PUBLIC_MODEL_ID; Basalt and Strata only accept their own names, so the
    passthrough would otherwise 400 on "local".
    """
    if not body:
        return body
    try:
        req = json.loads(body)
    except Exception:
        return body
    if not isinstance(req, dict):
        return body
    req["model"] = model_id
    if req.get("max_tokens") is None and req.get("max_completion_tokens") is None:
        req["max_tokens"] = DEFAULT_MAX_TOKENS
    try:
        return json.dumps(req, ensure_ascii=False).encode("utf-8")
    except Exception:
        return body


def http_json(url: str, timeout: float = 5.0, port: int | None = None) -> dict | None:
    try:
        conn = http.client.HTTPConnection("127.0.0.1", port or internal_port(), timeout=timeout)
        conn.request("GET", url)
        resp = conn.getresponse()
        raw = resp.read()
        conn.close()
        return json.loads(raw.decode("utf-8", "replace"))
    except Exception:
        return None


# Keyed by port so a failed/stale probe of the old engine can never pollute the new target.
SERVED_CACHE: dict[int, dict] = {}
SERVED_TTL = 2.0          # a dead internal port answers after ~2 s here, so cache the probe
# 0.6 s was too short: while the engine prefills a long prompt /v1/models can take
# seconds, the probe timed out, `current` was wiped and the tray reported "not
# loaded" on a model that was busy — clicking load then raced a live engine.
SERVED_PROBE_TIMEOUT = 3.0


def served_model(fresh: bool = False) -> str | None:
    """Model the engine is really serving.

    The probe must stay cheap: it is called from /status and /v1/models, and a
    connect to a closed internal port on this host costs ~2 s before the RST
    arrives (measured). Probing per request serialised the global lock and made
    the tray's 2 s health check time out, so every click on "启动" was treated as
    "router is down". Cache the answer for a couple of seconds instead.
    """
    port = internal_port()
    now = time.time()
    with STATE_LOCK:
        tgt = STATE.get("target") or DEFAULT_MODEL
        cache = dict(SERVED_CACHE.get(port) or {})
    if not fresh and cache and now - float(cache.get("at") or 0) < SERVED_TTL:
        return cache.get("id")
    d = http_json("/v1/models", SERVED_PROBE_TIMEOUT, port=port)
    if d is None:
        # A timeout under a long prefill is NOT the same as "no model resident":
        # a busy engine can take seconds to answer. Keep the last known answer while
        # the target port still has a listener. If the port is gone, drop the stale
        # cache/current, otherwise /status and /v1/models keep reporting a model that
        # crashed or was explicitly unloaded.
        if _engine_alive(port):
            with STATE_LOCK:
                return (SERVED_CACHE.get(port) or {}).get("id")
        with STATE_LOCK:
            if port == model_port(tgt):
                STATE["current"] = None
            SERVED_CACHE[port] = {"at": now, "id": None}
        return None
    found = None
    if d and d.get("data"):
        entry = d["data"][0]
        if (entry.get("status") or {}).get("value") == "loaded":
            found = entry.get("id")
            # An external engine reports its own alias ("local" or "muse-uncensored"), which is
            # not always this router's key. Map it back so callers keep seeing the target key.
            for _mid, _cfg in MODELS.items():
                if _cfg.get("served_as") and _cfg["served_as"] == found:
                    found = _mid
                    break
    with STATE_LOCK:
        # `current` is the model actually resident on the target's port, not the tray's target.
        # A definitive probe that says "unloaded" must clear it: Basalt's control server stays up
        # after its engine child crashes and reports status=unloaded. A loaded external engine is
        # adopted even after a router restart or manual launch. Never starts anything.
        if port == model_port(tgt):
            STATE["current"] = found
        SERVED_CACHE[port] = {"at": now, "id": found}
    return found


def _engine_alive(port: int | None = None) -> bool:
    """True if something is listening on `port` (default: the target's port).

    Deliberately NOT a global tasklist scan: a basalt.exe/strata.exe running for another
    model (or an unrelated leftover) must not make this target look resident.
    """
    port = port or internal_port()
    try:
        return _port_owner(port) is not None
    except Exception:
        return True  # cannot query: don't block on an unknown; fall back to /v1/models


def serving_model(port: int | None = None) -> str | None:
    """The model actually loaded behind `port` (default: the target's port), or None.

    The control server can keep answering after its engine child exits. In that state
    Basalt reports status=unloaded and its alias; neither means a model is resident.
    Map the alias back to this router's id so startup/switch state cannot stick on the
    engine alias or a stale model.
    """
    port = port or internal_port()
    if not _engine_alive(port):
        return None
    d = http_json("/v1/models", 3.0, port=port)
    if not d or not d.get("data"):
        return None
    entry = d["data"][0]
    if (entry.get("status") or {}).get("value") != "loaded":
        return None
    found = entry.get("id")
    for mid, cfg in MODELS.items():
        if cfg.get("served_as") and cfg["served_as"] == found:
            return mid
    return found


def _resident_model() -> str | None:
    """Whichever configured engine currently has a model loaded (for lease bookkeeping)."""
    with STATE_LOCK:
        cur = STATE.get("current")
    if cur:
        return cur
    # Probe each configured engine; a switch normally leaves only one resident, but be
    # thorough so a lease taken mid-handoff still records what was actually given up.
    served = served_model(fresh=True)
    if served:
        return served
    for mid in MODELS:
        if MODELS[mid].get("engine") != "basalt":
            continue
        found = serving_model(model_port(mid))
        if found:
            return found
    return None


def already_served(model_id: str, tries: int = 8, gap: float = 2.5) -> bool:
    """Is `model_id` the model being served right now?

    A live engine that is busy (a long reply, a parked conversation, the vision encoder
    starting) answers /v1/models late, and one slow 3 s probe used to be read as "nothing
    is loaded": the router then stopped a working engine and paid a 30 s reload in the
    middle of a request - the web UI's session.create timed out at exactly that moment.
    Probe a few times, and only give up at once when the internal port is empty.
    """
    for i in range(max(1, tries)):
        if served_model(fresh=True) == model_id:
            return True
        if i == 0 and _port_owner() is None:
            return False
        time.sleep(gap)
    return False


def profile_min_free_vram(profile: str) -> int:
    """``min_free_vram_mib`` of a launch profile (0 = no guard)."""
    try:
        with open(os.path.join(PROFILE_DIR, profile + ".json"), encoding="utf-8") as f:
            return int(json.load(f).get("min_free_vram_mib") or 0)
    except Exception:
        return 0


def free_vram_mib() -> int | None:
    """Free VRAM in MiB, from nvidia-smi (None when it cannot be read)."""
    try:
        out = subprocess.run(["nvidia-smi", "--query-gpu=memory.free", "--format=csv,noheader,nounits"],
                             capture_output=True, timeout=15, check=False,
                             creationflags=NO_WINDOW).stdout.decode("utf-8", "replace")
    except Exception:
        return None
    values = [int(t) for t in re.findall(r"\d+", out)]
    return max(values) if values else None


def wait_free_vram(need: int, timeout: float = 25.0) -> int | None:
    """Wait for the other program (ComfyUI) to hand its VRAM back; returns the last reading."""
    deadline = time.time() + timeout
    free = free_vram_mib()
    while free is not None and free < need and time.time() < deadline:
        time.sleep(1.0)
        free = free_vram_mib()
    return free


def _port_answers(port: int, timeout: float = 2.0) -> bool:
    """Is a live router already answering /status on `port`?

    A bind failure alone proves nothing on Windows: force-killed sockets linger in
    TIME_WAIT for about a minute. Only a real HTTP answer means another copy runs.
    """
    try:
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
        conn.request("GET", "/status")
        resp = conn.getresponse()
        ok = resp.status == 200
        resp.read()
        conn.close()
        return ok
    except Exception:
        return False


def _port_owner(port: int | None = None) -> int | None:
    """PID listening on `port` (default: the target's internal port), if any."""
    port = port or internal_port()
    try:
        out = subprocess.run(["netstat", "-ano"], capture_output=True, timeout=20,
                             check=False, creationflags=NO_WINDOW).stdout.decode("utf-8", "replace")
    except Exception:
        return None
    for line in out.splitlines():
        if f":{port} " in line and "LISTENING" in line:
            parts = line.split()
            if parts and parts[-1].isdigit():
                return int(parts[-1])
    return None


PROCS: dict[str, subprocess.Popen] = {}


def _process_table() -> dict[int, dict]:
    """PID -> process info used for instance-targeted stop decisions.

    The router never runs a global ``taskkill /IM basalt.exe``: two Basalt models
    (Muse on :8082 and Qwen4 on :8098) are separate installations and only the
    target instance's own process tree / PID file / installation root may be stopped.
    """
    ps = (
        "[Console]::OutputEncoding=[Text.Encoding]::UTF8; $ErrorActionPreference='SilentlyContinue'; "
        "@(Get-CimInstance Win32_Process | Select-Object ProcessId,ParentProcessId,Name,ExecutablePath,CommandLine) "
        "| ConvertTo-Json -Compress -Depth 3"
    )
    try:
        out = subprocess.run(
            ["powershell", "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", ps],
            capture_output=True, timeout=25, check=False, creationflags=NO_WINDOW,
        ).stdout.decode("utf-8", "replace").lstrip("\ufeff \r\n\t")
        data = json.loads(out) if out else []
    except Exception as exc:
        log(f"process table unavailable: {exc}")
        return {}
    if isinstance(data, dict):
        data = [data]
    table: dict[int, dict] = {}
    for item in data or []:
        try:
            pid = int(item.get("ProcessId"))
        except (TypeError, ValueError):
            continue
        table[pid] = {
            "ppid": int(item.get("ParentProcessId") or 0),
            "name": (item.get("Name") or "").lower(),
            "exe": item.get("ExecutablePath") or "",
            "cmd": item.get("CommandLine") or "",
        }
    return table


def _win_norm(path: str) -> str:
    if not path:
        return ""
    try:
        return os.path.normcase(os.path.normpath(path))
    except Exception:
        return path.lower()


def _under_root(path: str, root: str) -> bool:
    p = _win_norm(path)
    r = _win_norm(root).rstrip("\\/")
    return bool(p and r and (p == r or p.startswith(r + os.sep)))


def _cmd_has_root(cmd: str, root: str) -> bool:
    c = (cmd or "").replace("/", "\\").lower()
    r = _win_norm(root).rstrip("\\/")
    return bool(c and r and r in c)


def _read_pid_file(path: str | None) -> int | None:
    if not path:
        return None
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            first = (fh.read().strip().splitlines() or [""])[0].strip()
        return int(first) if first.isdigit() else None
    except OSError:
        return None


def _pid_exists(pid: int) -> bool:
    try:
        out = subprocess.run(["tasklist", "/FI", f"PID eq {pid}", "/NH"],
                             capture_output=True, timeout=10, check=False,
                             creationflags=NO_WINDOW).stdout or b""
    except Exception:
        return False
    for line in out.decode("utf-8", "replace").splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[1].isdigit() and int(parts[1]) == pid:
            return True
    return False


def _basalt_proc_matches(model_id: str, info: dict) -> bool:
    if (info.get("name") or "").lower() != "basalt.exe":
        return False
    root = (MODELS.get(model_id) or {}).get("process_root") or ""
    return _under_root(info.get("exe") or "", root) or _cmd_has_root(info.get("cmd") or "", root)


def _topmost_pids(pids: set[int], table: dict[int, dict]) -> set[int]:
    top: set[int] = set()
    for pid in pids:
        cur = (table.get(pid) or {}).get("ppid") or 0
        seen: set[int] = set()
        has_ancestor = False
        while cur and cur not in seen:
            if cur in pids:
                has_ancestor = True
                break
            seen.add(cur)
            cur = (table.get(cur) or {}).get("ppid") or 0
        if not has_ancestor:
            top.add(pid)
    return top


def _basalt_listener_targets(model_id: str, port: int, table: dict[int, dict]) -> set[int]:
    """Topmost process to kill for whatever listens on `port`, if it is this Basalt instance."""
    pid = _port_owner(port)
    if pid is None:
        return set()
    if not table:
        return {pid} if basalt_ready(port, timeout=2.0) else set()
    if pid not in table:
        return set()
    chain: list[int] = []
    seen: set[int] = set()
    cur = pid
    while cur and cur in table and cur not in seen:
        seen.add(cur)
        chain.append(cur)
        cur = table[cur].get("ppid") or 0
    # Muse: basalt.exe serve -> python -> python (listener) -> basalt.exe --serve.
    # The topmost basalt.exe in the ancestor chain owns the whole instance tree.
    basalt_chain = [p for p in chain if (table.get(p, {}).get("name") or "").lower() == "basalt.exe"]
    if basalt_chain:
        return {basalt_chain[-1]}
    info = table.get(pid) or {}
    root = (MODELS.get(model_id) or {}).get("process_root") or ""
    if (info.get("name") or "").lower().startswith("python") and _cmd_has_root(info.get("cmd") or "", root):
        return {pid}
    return set()


def _basalt_targets(model_id: str, table: dict[int, dict]) -> set[int]:
    """Every live process root that belongs to `model_id`'s Basalt installation."""
    port = model_port(model_id)
    cfg = MODELS.get(model_id) or {}
    targets = _basalt_listener_targets(model_id, port, table)
    if not table:
        pid = _read_pid_file(cfg.get("pid_file"))
        if pid and _pid_exists(pid):
            targets.add(pid)
        return targets
    pid = _read_pid_file(cfg.get("pid_file"))
    if pid and pid in table:
        info = table[pid]
        if (info.get("name") or "").lower() == "basalt.exe" and _basalt_proc_matches(model_id, info):
            targets.add(pid)
    for p, info in table.items():
        if _basalt_proc_matches(model_id, info):
            targets.add(p)
    return _topmost_pids(targets, table)


def _basalt_instance_alive(model_id: str) -> bool:
    port = model_port(model_id)
    if _port_owner(port) is not None:
        return True
    cfg = MODELS.get(model_id) or {}
    pid = _read_pid_file(cfg.get("pid_file"))
    if pid and _pid_exists(pid):
        return True
    table = _process_table()
    return any(_basalt_proc_matches(model_id, info) for info in table.values())


def stop_server(port: int | None = None) -> None:
    """Stop whatever serves `port` (default: the target's port), engine child included."""
    port = port or internal_port()
    proc = PROCS.pop("current", None) if port == STRATA_PORT else None
    pid = (proc.pid if proc is not None and proc.poll() is None else None) or _port_owner(port)
    if not pid:
        log(f"stop: nothing serving :{port}")
        SERVED_CACHE.pop(port, None)
        return
    log(f"stop: killing tree of pid {pid} on :{port}")
    try:
        subprocess.run(["taskkill", "/F", "/T", "/PID", str(pid)], capture_output=True, timeout=60, check=False,
                       creationflags=NO_WINDOW)
    except Exception as exc:
        log(f"taskkill failed for {pid}: {exc}")
    deadline = time.time() + 60
    while time.time() < deadline:
        if _port_owner(port) is None:
            log(f"stop: :{port} free")
            SERVED_CACHE.pop(port, None)
            return
        time.sleep(1.5)
    log(f"stop: :{port} still busy after 60s")


# ---------- Basalt (one long-lived service per Basalt model: :8098 Qwen4, :8082 Muse) ----------

def _basalt_ctl(port: int, path: str, body: bytes | None = None, timeout: float = 30.0) -> tuple[int, dict]:
    """POST a Basalt control route (JSON body). Returns (http_code, parsed json); code 0 on transport error."""
    payload = body if body is not None else b"{}"
    try:
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
        conn.request("POST", path, body=payload, headers={
            "Content-Type": "application/json",
            "Content-Length": str(len(payload)),
        })
        resp = conn.getresponse()
        raw = resp.read().decode("utf-8", "replace")
        code = resp.status
        conn.close()
        try:
            parsed = json.loads(raw)
        except Exception:
            parsed = {"raw": raw[:200]}
        return code, (parsed if isinstance(parsed, dict) else {"raw": parsed})
    except Exception as exc:
        return 0, {"error": f"{type(exc).__name__}: {exc}"}


def basalt_pause(model_id: str) -> bool:
    """Release `model_id`'s VRAM but keep its Basalt control server process alive.

    POST /pause {"unload": true} refuses new requests (503) and unloads every loaded model
    through the regular unload path: the engine child exits (weights, KV, vision sidecar all
    go), the server (python + torch) stays. "busy" means a request is still draining: the
    pause already stands, retry until "unloaded"/"not loaded".
    """
    port = model_port(model_id)
    deadline = time.time() + 25.0
    last = None
    while time.time() < deadline:
        code, resp = _basalt_ctl(port, "/pause", b'{"unload": true}', timeout=30.0)
        if code != 200:
            log(f"pause basalt {model_id}: /pause -> {code} {str(resp)[:200]}; will kill instead")
            return False
        last = resp.get("unload")
        if last in ("unloaded", "not loaded"):
            log(f"pause basalt {model_id}: kept control server on :{port} (unload={last}); VRAM released")
            SERVED_CACHE.pop(port, None)
            return True
        if last != "busy":
            log(f"pause basalt {model_id}: /pause answered unload={last!r}; will kill instead")
            return False
        time.sleep(1.0)                      # an admitted request is still finishing
    log(f"pause basalt {model_id}: still busy after 25 s (unload={last!r}); will kill instead")
    return False


def basalt_wake(model_id: str, timeout: float = 240.0) -> bool:
    """POST /wake {} to a paused (or sleeping) Basalt server: admission resumes and the model reloads.

    For a single-model server the wake itself loads the weights (Service.wake -> ensure_loaded),
    so the request can block for the whole load; the caller still confirms via served_model().
    Retries while the server reports 409 busy (a swap/unload still in flight).
    """
    port = model_port(model_id)
    deadline = time.time() + timeout
    while time.time() < deadline:
        code, resp = _basalt_ctl(port, "/wake", b"{}", timeout=min(240.0, max(30.0, timeout)))
        status = resp.get("status") if isinstance(resp, dict) else None
        if code == 200 and status in ("awake", "not loaded"):
            log(f"basalt /wake {model_id} -> {status}")
            return True
        if code == 409:
            log(f"basalt /wake {model_id} busy ({str(resp)[:120]}); retrying")
            time.sleep(1.5)
            continue
        log(f"basalt /wake {model_id} -> {code} {str(resp)[:200]}; falling back to /load")
        return False
    log(f"basalt /wake {model_id} timed out after {timeout:.0f}s")
    return False


def _stop_basalt_instance(model_id: str) -> None:
    cfg = MODELS.get(model_id) or {}
    port = model_port(model_id)
    table = _process_table()
    targets = _basalt_targets(model_id, table)
    if not targets:
        owner = _port_owner(port)
        if owner is not None:
            log(f"stop basalt {model_id}: :{port} is held by a non-Basalt process (pid {owner}); leaving it alone")
        pid_file = cfg.get("pid_file")
        if pid_file and os.path.isfile(pid_file):
            pid = _read_pid_file(pid_file)
            if pid is None or not _pid_exists(pid):
                try:
                    os.remove(pid_file)
                except OSError:
                    pass
        SERVED_CACHE.pop(port, None)
        return
    # Keep-alive first: pause + unload gives the card back and keeps the server for a fast
    # /wake. Any refusal falls through to the old taskkill tree below.
    if BASALT_KEEPALIVE and basalt_pause(model_id):
        return
    log(f"stop basalt {model_id}: taskkill tree pids {sorted(targets)} on :{port}")
    for pid in sorted(targets):
        try:
            subprocess.run(["taskkill", "/F", "/T", "/PID", str(pid)], capture_output=True, timeout=60, check=False,
                           creationflags=NO_WINDOW)
        except Exception as exc:
            log(f"stop basalt {model_id}: taskkill {pid} failed: {exc}")
    deadline = time.time() + 45
    remaining: list[int] = []
    freed = False
    while time.time() < deadline:
        if _port_owner(port) is None:
            table = _process_table()
            remaining = sorted(p for p, info in table.items() if _basalt_proc_matches(model_id, info))
            if not remaining:
                freed = True
                break
        time.sleep(1.5)
    if not freed:
        table = _process_table() if table is None else table
        remaining = sorted(p for p, info in table.items() if _basalt_proc_matches(model_id, info))
        log(f"stop basalt {model_id}: still not fully gone (pids {remaining}, port owner {_port_owner(port)})")
    else:
        log(f"stop basalt {model_id}: :{port} free")
    pid_file = cfg.get("pid_file")
    if freed and pid_file and os.path.isfile(pid_file):
        try:
            os.remove(pid_file)
        except OSError:
            pass
    SERVED_CACHE.pop(port, None)


def stop_basalt(model_id: str | None = None) -> None:
    """Give the GPU back: stop one Basalt model, or (default) every configured Basalt service.

    Each model's stop is scoped to its own port, PID file and installation root. Never a
    global image-name kill: stopping Qwen4 must not kill Muse, and vice versa.
    """
    if model_id:
        _stop_basalt_instance(model_id)
        return
    for mid in [m for m, c in MODELS.items() if c.get("engine") == "basalt"]:
        _stop_basalt_instance(mid)


def basalt_ready(port: int | None = None, timeout: float = 5.0) -> bool:
    """Is Basalt answering /v1/models on `port` (default: the target's port)?

    Probes /v1/models, NOT /status: /status is this router's own endpoint and Basalt
    does not serve it, so probing it always read "not up" and restarted the service.
    """
    port = port or internal_port()
    try:
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
        conn.request("GET", "/v1/models")
        resp = conn.getresponse()
        ok = resp.status == 200
        resp.read()
        conn.close()
        return ok
    except Exception:
        return False


def basalt_engine_status(port: int | None = None, timeout: float = 5.0):
    """Raw Basalt engine status.value from `port`/v1/models, or None when unreachable."""
    port = port or internal_port()
    try:
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
        conn.request("GET", "/v1/models")
        resp = conn.getresponse()
        raw = resp.read().decode("utf-8", "replace")
        conn.close()
        if resp.status != 200:
            return None
        data = (json.loads(raw) or {}).get("data") or []
        if not data:
            return None
        return (data[0].get("status") or {}).get("value")
    except Exception:
        return None


def start_basalt(model_id: str) -> bool:
    """Launch `model_id`'s Basalt service detached (idempotent: probe port, then instance)."""
    cfg = MODELS.get(model_id) or {}
    port = model_port(model_id)
    if basalt_ready(port):
        return True
    if _basalt_instance_alive(model_id):
        # Alive but not answering yet (still loading weights, or mid-prefill).
        # Report success: the caller waits for readiness instead of double-launching.
        log(f"start basalt {model_id}: instance already running, waiting for :{port}")
        return True
    start_vbs = cfg.get("start_vbs")
    if start_vbs:
        if not os.path.isfile(start_vbs):
            log(f"start basalt {model_id}: launcher VBS missing ({start_vbs})")
            return False
        log(f"start basalt {model_id}: {start_vbs} -> {cfg.get('start_script')}")
        try:
            os.startfile(start_vbs)  # ShellExecute: survives a console-less pythonw parent
        except Exception as exc:
            log(f"start basalt {model_id}: ShellExecute failed ({exc}); trying wscript.exe")
            try:
                subprocess.Popen(["wscript.exe", start_vbs], cwd=cfg.get("workdir") or os.path.dirname(start_vbs),
                                 stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                 creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
            except Exception as exc2:
                log(f"start basalt {model_id}: wscript fallback failed ({exc2})")
                return False
        return True
    start_script = cfg.get("start_script")
    if start_script:
        if not os.path.isfile(start_script):
            log(f"start basalt {model_id}: start script missing ({start_script})")
            return False
        cmd = ["powershell", "-NoLogo", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", start_script]
        cwd = cfg.get("workdir") or os.path.dirname(start_script)
        log(f"start basalt {model_id}: {start_script}")
        try:
            subprocess.Popen(cmd, cwd=cwd, stdin=subprocess.DEVNULL,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                             creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        except Exception as exc:
            log(f"start basalt {model_id} failed: {exc}")
            return False
        return True
    if not os.path.isfile(BASALT_LAUNCHER):
        log(f"start basalt {model_id}: launcher missing ({BASALT_LAUNCHER})")
        return False
    log(f"start basalt {model_id}: {BASALT_LAUNCHER}")
    try:
        subprocess.Popen([BASALT_PYW, BASALT_LAUNCHER],
                         cwd=r"D:\Basalt", stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    except Exception as exc:
        log(f"start basalt {model_id} failed: {exc}")
        return False
    return True


COMFY = ("127.0.0.1", int(os.environ.get("COMFY_PORT", "8188")))


def free_comfy() -> None:
    """Ask ComfyUI to release VRAM before Strata loads — the handoff is two-way."""
    body = json.dumps({"unload_models": True, "free_memory": True}).encode()
    try:
        conn = http.client.HTTPConnection(COMFY[0], COMFY[1], timeout=15)
        conn.request("POST", "/free", body=body, headers={"Content-Type": "application/json"})
        resp = conn.getresponse()
        raw = resp.read().decode("utf-8", "replace").strip()
        # ComfyUI answers /free with an empty 200; only the status is meaningful.
        log(f"comfy /free -> {resp.status}{'' if not raw else ' ' + raw[:60]}")
        conn.close()
    except Exception as exc:
        log(f"comfy /free skipped ({COMFY[0]}:{COMFY[1]} unreachable): {exc}")


def lease_now() -> dict | None:
    """The active GPU lease, dropped as soon as its ttl ran out."""
    expired = None
    with STATE_LOCK:
        lease = STATE["lease"]
        if lease and time.time() > lease["until"]:
            expired = dict(lease)
            STATE["lease"] = None
            lease = None
    if expired:
        log(f"lease expired: {expired['owner']}")
        schedule_restore(f"lease of {expired['owner']} expired")   # no-op unless AUTO_RESTORE
    return dict(lease) if lease else None


# The model is loaded by an explicit request (or POST /router/switch); it is NOT pulled
# back on its own after ComfyUI gives the card back. Set ROUTER_AUTO_RESTORE=1 (or send
# {"restore": true} with /router/release) to get the old behaviour back.
AUTO_RESTORE = os.environ.get("ROUTER_AUTO_RESTORE", "0") == "1"
RESTORE_MODEL = os.environ.get("ROUTER_RESTORE_MODEL", "qwen4-35b-a3b-nvfp4")
RESTORE_DELAY_S = float(os.environ.get("ROUTER_RESTORE_DELAY", "10"))
RESTORE = {"thread": None}

# /router/load 的内存闸门：strata 侧自己保证载入余量（引擎侧不做任何 RAM 轮询）。
# 余量不足立即回 busy、不等待不重试，由用户点托盘「聊天模式」自行恢复。
# 手动 /router/switch 不受此限——人来点托盘时以人的判断优先。
MIN_FREE_RAM_GB = float(os.environ.get("ROUTER_LOAD_MIN_FREE_RAM_GB", "30"))


def free_ram_gb() -> float | None:
    """可用物理内存（GiB）；探测失败返回 None（闸门放行并记日志，VRAM/租约检查仍在）。"""
    try:
        import ctypes

        class MEMORYSTATUSEX(ctypes.Structure):
            _fields_ = [("dwLength", ctypes.c_ulong), ("dwMemoryLoad", ctypes.c_ulong),
                        ("ullTotalPhys", ctypes.c_ulonglong), ("ullAvailPhys", ctypes.c_ulonglong),
                        ("ullTotalPageFile", ctypes.c_ulonglong), ("ullAvailPageFile", ctypes.c_ulonglong),
                        ("ullTotalVirtual", ctypes.c_ulonglong), ("ullAvailVirtual", ctypes.c_ulonglong),
                        ("ullAvailExtendedVirtual", ctypes.c_ulonglong)]

        stat = MEMORYSTATUSEX()
        stat.dwLength = ctypes.sizeof(MEMORYSTATUSEX)
        ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(stat))
        return stat.ullAvailPhys / 2 ** 30
    except Exception:
        return None


def comfy_queue() -> tuple[int, int] | None:
    try:
        conn = http.client.HTTPConnection(COMFY[0], COMFY[1], timeout=5)
        conn.request("GET", "/api/queue")
        resp = conn.getresponse()
        d = json.loads(resp.read().decode("utf-8", "replace") or "{}")
        conn.close()
        return len(d.get("queue_running") or []), len(d.get("queue_pending") or [])
    except Exception:
        return None


def schedule_restore(reason: str, force: bool = False) -> None:
    """Reload the default model once ComfyUI is idle (only when auto-restore is on)."""
    if not RESTORE_MODEL or RESTORE_MODEL not in MODELS:
        return
    if not (AUTO_RESTORE or force):
        log(f"restore skipped ({reason}): auto-restore is off - the next request loads the model")
        return
    with STATE_LOCK:
        if RESTORE["thread"] and RESTORE["thread"].is_alive():
            return
    RESTORE["thread"] = threading.Thread(target=_restore_loop, args=(reason,), daemon=True)
    RESTORE["thread"].start()


def _restore_loop(reason: str) -> None:
    def idle() -> bool:
        q = comfy_queue()
        if q is None:
            return True
        return q == (0, 0)

    deadline = time.time() + 900
    while time.time() < deadline:
        if lease_now_raw():
            log(f"restore skipped: lease held by {lease_now_raw()['owner']}")
            return
        if idle():
            break
        time.sleep(5)
    else:
        log("restore gave up: ComfyUI stayed busy for 900 s")
        return
    time.sleep(RESTORE_DELAY_S)
    if lease_now_raw():
        return
    log(f"auto-restore {RESTORE_MODEL} ({reason})")
    ok, msg = ensure_loaded(RESTORE_MODEL, "restore")
    log(f"auto-restore done: ok={ok} {msg}")


def lease_now_raw() -> dict | None:
    with STATE_LOCK:
        lease = STATE["lease"]
        return dict(lease) if lease else None


def release_lease(owner: str, drop_comfy: bool, restore: bool | None = None) -> tuple[bool, str]:
    with STATE_LOCK:
        held = STATE["lease"]
        if held and held["owner"] != owner:
            return False, f"held by {held['owner']}"
        STATE["lease"] = None
        STATE["last_free_at"] = time.time()
    if drop_comfy:
        free_comfy()
    want = AUTO_RESTORE if restore is None else restore
    log(f"lease released by {owner}{'' if want else ' (no auto-restore)'}")
    if want:
        schedule_restore(f"released by {owner}", force=True)
    return True, "released" + ("" if want else ", no restore")


def acquire_lease(owner: str, ttl: float, also_free_comfy: bool) -> tuple[bool, str]:
    """Hand the card to another program: stop Strata (VRAM *and* RAM), refuse chat until released."""
    held = lease_now()
    if held and held["owner"] != owner:
        until = time.strftime("%H:%M:%S", time.localtime(held["until"]))
        return False, f"leased to {held['owner']} until {until}"
    t0 = time.time()
    deadline = t0 + 30
    while STATE["inflight"] > 0 and time.time() < deadline:   # let a running answer finish first
        time.sleep(0.5)
    gave_up = _resident_model()
    stop_server(STRATA_PORT)        # hand the card over fully: Strata holds VRAM too
    stop_basalt()                  # ... and every Basalt instance (Muse :8082, Qwen4 :8098)
    with STATE_LOCK:
        STATE["current"] = None
        STATE["lease"] = {"owner": owner, "since": t0, "until": time.time() + ttl, "gave_up": gave_up}
        # Whatever was loading just had its engine killed: release the waiter now instead of
        # letting it spin for the full 300 s while holding SWITCH_LOCK (that made every later
        # switch -- e.g. the tray's 启动 -- queue behind it for minutes).
        STATE["load_seq"] += 1
    if also_free_comfy:
        free_comfy()
    took = time.time() - t0
    log(f"lease -> {owner} in {took:.1f}s (gave up {gave_up})")
    return True, f"granted in {took:.1f}s"


def start_server(profile: str) -> bool:
    cfg = os.path.join(PROFILE_DIR, profile + ".json")
    if not os.path.exists(cfg):
        log(f"start: missing profile {cfg}")
        return False
    # A serve that outlived its stop (a killed parent whose engine child kept the socket) makes the
    # new one exit at once with nothing on the console: clear the port first, whoever holds it.
    squatter = _port_owner()
    if squatter:
        log(f"start: clearing {squatter}, which still holds :{internal_port()}")
        try:
            subprocess.run(["taskkill", "/F", "/T", "/PID", str(squatter)], capture_output=True, timeout=60, check=False,
                           creationflags=NO_WINDOW)
        except Exception as exc:
            log(f"start: taskkill failed for {squatter}: {exc}")
        for _ in range(20):
            if _port_owner() is None:
                break
            time.sleep(1.5)
        if _port_owner() is not None:
            log(f"start: :{internal_port()} is still taken; not starting {profile}")
            return False
    cmd = [CTRL_PY, "-m", "serve.server", "--engine", "strata", "--config", cfg,
           "--port", str(internal_port()), "--no-api-key"]
    log(f"start: {profile} on :{internal_port()}")
    env = dict(os.environ)
    env["STRATA_NO_AUTOSTART"] = "1"
    # backend guard: inference requests must not start the engine
    try:
        child_log = open(os.path.join(HERE, "router.child.log"), "ab")
        proc = subprocess.Popen(
            cmd, cwd=CTRL_DIR, env=env, stdout=child_log, stderr=subprocess.STDOUT,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
    except Exception as exc:
        log(f"start failed: {exc}")
        return False
    PROCS["current"] = proc
    return True


def basalt_load(model_id: str, timeout: float = 360.0) -> tuple[bool, str]:
    """Ask `model_id`'s Basalt control server to load or restart its engine.

    GET /v1/models only reports status; after an engine child exits Basalt logs that
    "the next request restarts it". The explicit control route POST /load is that
    request and is idempotent when the model is already loaded.

    Basalt answers 503 "the server is starting: N of M models checked; try again
    shortly" while its control socket is up but the engine is still initializing.
    That is a retry signal, not a failure. Waiting it out prevents a false
    "载入没成功" bubble when the tray asks to load right after basalt starts.
    """
    port = model_port(model_id)
    cfg = MODELS.get(model_id) or {}
    hint = model_hint(model_id)
    body = b"{}"
    deadline = time.time() + timeout
    # POST /load is only the trigger. Basalt loads/restarts the engine synchronously and can run
    # past the HTTP socket timeout while VRAM/RAM settle (watchdog kill, driver reclamation,
    # expert-cache planning). A read timeout or 503 here is NOT a failure: the control server keeps
    # loading in the background, so poll /v1/models for the real state. /load is idempotent.
    try:
        # Basalt loads weights synchronously on POST /load. Qwen4 needs 20.5 s just
        # to place 31.5 GiB plus planning/warm-up; a 30 s socket timeout fired on
        # every cold start and logged a misleading "did not return (timed out)".
        # 120 s covers a slow first load; the poll loop below is the real judge.
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=120.0)
        conn.request("POST", "/load", body=body, headers={
            "Content-Type": "application/json",
            "Content-Length": str(len(body)),
        })
        resp = conn.getresponse()
        raw = resp.read().decode("utf-8", "replace")
        code = resp.status
        conn.close()
        if code == 200:
            log("basalt /load trigger accepted (200); confirming loaded via poll")
        elif code == 503:
            log("basalt /load 503 (server starting); polling until loaded")
        else:
            log(f"basalt /load trigger returned {code}: {raw[:200]}; polling engine state")
    except Exception as exc:
        log(f"basalt /load trigger did not return ({exc}); polling engine state anyway")

    last_status = "no response"
    while time.time() < deadline:
        st = basalt_engine_status(port)
        if st == "loaded":
            return True, "basalt loaded"
        last_status = st or "no response"
        # Only declare the control layer dead near the end of the window; it also restarts.
        if st is None and not basalt_ready(port, timeout=3.0) and time.time() > deadline - 60:
            return False, (f"basalt control server on :{port} is not answering; "
                           f"start it with: {hint}")
        time.sleep(3.0)
    return False, (f"basalt did not report loaded within {timeout:.0f}s (last status: {last_status}); "
                   f"check {cfg.get('log') or hint} or start it with: {hint}")


def ensure_loaded(model_id: str, request_tag: str = "", force: bool = False) -> tuple[bool, str]:
    """Make `model_id` the served model, remembering how the attempt ended.

    The outcome lands in STATE["last_load"] so the tray can tell the user "载入被抢卡
    中断" instead of silently going back to 未载入.
    """
    ok, msg = _ensure_loaded(model_id, request_tag, force)
    with STATE_LOCK:
        # A live GPU lease is an expected hand-off to ComfyUI, not a failed load.
        # The tray already shows "让卡中" from /status.lease and warns on click
        # (strata-tray.ps1). Writing ok=false here made it pop a false
        # "载入没成功" balloon every time the card was rented out. Leave the last
        # real load outcome untouched so no spurious failure event is emitted.
        if not (not ok and msg.startswith("gpu leased to")):
            STATE["last_load"] = {"at": time.strftime("%H:%M:%S"), "model": model_id,
                                  "ok": ok, "detail": msg}
    return ok, msg


def _ensure_loaded(model_id: str, request_tag: str = "", force: bool = False) -> tuple[bool, str]:
    """Make `model_id` the served model. Returns (ok, message).

    Switching engines hands the single GPU over: Strata and Basalt never run together.
    The target is set first so internal_port() already points at the new engine's port.
    """
    if STATE["dry_run"]:
        # dry-run 只报告：在任何进程操作（basalt_load / stop_basalt / start）之前返回。
        with STATE_LOCK:
            prev = STATE["current"] or serving_model()
        tag = f"[{request_tag}] " if request_tag else ""
        log(f"{tag}DRY-RUN would switch {prev} -> {model_id}")
        return False, "dry-run"
    cfg = MODELS[model_id]
    engine = cfg.get("engine")
    # A lease hands the whole card to another program (ComfyUI etc.). No engine --
    # Strata or Basalt -- may be started while it is held; only /router/release frees it.
    lease = lease_now()
    if lease:
        return False, f"gpu leased to {lease['owner']}"
    with STATE_LOCK:
        STATE["target"] = model_id
    if engine == "basalt":
        port = model_port(model_id)
        stop_server(STRATA_PORT)                 # Strata gives the card back
        # Every Basalt model is its own service on its own port; the card is single-tenant,
        # so the *other* Basalt instance (Qwen4 :8098 vs Muse :8082) must be stopped first.
        # Otherwise the new engine starts beside it and dies with "only N MiB available".
        # Scoped per model/port/root: stopping Qwen4 never touches Muse and vice versa.
        for other in sorted(BASALT_MODELS):
            if other != model_id:
                _stop_basalt_instance(other)
        free_comfy()
        time.sleep(1.5)                          # let the driver finish reclaiming VRAM
        # 1) This model's own Basalt control server must be up. It can stay alive after its
        # engine child dies, so basalt_ready()/port ownership and engine-process presence are
        # different checks. Never launch a second control server on top of a listener; and
        # check only this model's port/installation (Muse :8082 vs Qwen4 :8098).
        if not basalt_ready(port):
            if _port_owner(port) is None and not _basalt_instance_alive(model_id):
                if not start_basalt(model_id):
                    return False, f"basalt could not be started; run it by hand: {model_hint(model_id)}"
            deadline = time.time() + 240
            while time.time() < deadline and not basalt_ready(port, timeout=3.0):
                time.sleep(2.0)
            if not basalt_ready(port):
                return False, f"basalt did not answer on :{port}; start it by hand: {model_hint(model_id)}"
        # 2) Control is up. If the engine is unloaded/exited, explicitly ask Basalt to
        # load/restart it. Merely probing /v1/models does not start the dead engine.
        # A server our keep-alive paused refuses /load (503 ServerPaused) until POST /wake;
        # waking reloads the weights itself, so try that first and keep /load as the fallback.
        if served_model(fresh=True) != model_id:
            basalt_wake(model_id)
        if served_model(fresh=True) != model_id:
            ok, detail = basalt_load(model_id)
            if not ok:
                return False, detail
        # 3) Verify the loaded alias maps back to this router model id.
        if already_served(model_id, tries=8, gap=2.0):
            with STATE_LOCK:
                STATE["current"] = model_id
            return True, "basalt loaded"
        return False, (f"basalt load was requested but the model did not become ready; "
                       f"check {cfg.get('log') or model_hint(model_id)}")
    # Strata: Basalt must let go of the VRAM first.
    stop_basalt()
    profile = cfg["profile"]
    with STATE_LOCK:
        if STATE["paused"]:
            return False, "router is paused"
        same_model = STATE["current"] == model_id
    if same_model and already_served(model_id) and not force:
        return True, "already loaded"
    # Wait for in-flight streams to finish before touching the engine.
    deadline = time.time() + 120
    while STATE["inflight"] > 0 and time.time() < deadline:
        DRAIN.wait(1.0)

    with SWITCH_LOCK:
        with STATE_LOCK:
            same_model = STATE["current"] == model_id
        if same_model and already_served(model_id) and not force:
            return True, "already loaded"
        with STATE_LOCK:
            previous = STATE["current"] or serving_model()
        t0 = time.time()
        tag = f"[{request_tag}] " if request_tag else ""
        if previous is None and _engine_alive() and _port_owner() and already_served(model_id, tries=3, gap=2.0):
            # Nothing recorded it (a router restart clears STATE["current"]) but the engine on the
            # port is already this very model: adopt it instead of stopping and reloading 30 s.
            log(f"{tag}adopted the running engine: {model_id} was already served")
            with STATE_LOCK:
                STATE["current"] = model_id
            return True, "already loaded (adopted)"
        if previous or _port_owner():
            stop_server()
        free_comfy()
        # Our own model and ComfyUI have given the card back; if another program still holds it
        # (a game, a second ComfyUI, a video job), do not start a 58 GB engine into it: the
        # profile's min_free_vram_mib is the same number the server would check, only here it is
        # checked before the engine is spawned at all (the server's own check runs on requests,
        # not on its eager start-up load).
        need = profile_min_free_vram(profile)
        if need:
            free = wait_free_vram(need)
            if free is not None and free < need:
                log(f"refused: {free} MiB of VRAM free, {profile} needs {need} (min_free_vram_mib) - nothing started")
                with STATE_LOCK:
                    STATE["current"] = None
                return False, (f"the GPU is in use by another program: {free} MiB of VRAM free, "
                               f"the model needs {need}; nothing was started")
        if not start_server(profile):
            with STATE_LOCK:
                STATE["current"] = None
            return False, f"failed to start {profile}"
        with STATE_LOCK:
            my_seq = STATE["load_seq"]
        attempts = 0
        deadline = time.time() + 300
        while time.time() < deadline:
            if served_model(fresh=True) == model_id:
                took = time.time() - t0
                with STATE_LOCK:
                    STATE["current"] = model_id
                    STATE["switches"].append(
                        {"at": time.strftime("%H:%M:%S"), "from": previous, "to": model_id, "seconds": round(took, 1)}
                    )
                    STATE["switches"] = STATE["switches"][-20:]
                log(f"{tag}switched {previous} -> {model_id} in {took:.1f}s")
                return True, f"switched in {took:.1f}s"
            with STATE_LOCK:
                aborted = STATE["load_seq"] != my_seq
                holder = (STATE["lease"] or {}).get("owner")
            if aborted:
                log(f"{tag}load aborted: the card went to {holder or 'someone else'} "
                    f"{(time.time() - t0):.0f}s into loading {model_id}")
                with STATE_LOCK:
                    STATE["current"] = None
                return False, (f"the card was taken by {holder or 'another program'} while {model_id} "
                               f"was loading; it has to start over")
            proc = PROCS.get("current")
            if proc is not None and proc.poll() is not None:
                took = time.time() - t0
                log(f"{tag}load aborted: engine exited (code {proc.returncode}) after "
                    f"{took:.0f}s")
                PROCS.pop("current", None)
                if took < 12 and attempts < 1:
                    # The card it was just given is often still being released by the engine that
                    # was stopped a second ago (VRAM and port both settle late), and the start dies
                    # before it says anything.  One retry after the card settles.
                    attempts += 1
                    log(f"{tag}retrying: waiting for the card to settle, then starting {profile} again")
                    time.sleep(8)
                    if _port_owner():
                        stop_server()
                    if not start_server(profile):
                        with STATE_LOCK:
                            STATE["current"] = None
                        return False, f"failed to start {profile}"
                    with STATE_LOCK:
                        my_seq = STATE["load_seq"]
                    t0 = time.time()
                    continue
                with STATE_LOCK:
                    STATE["current"] = None
                return False, f"the engine for {profile} exited before it reported loaded"
            time.sleep(2.0)
        with STATE_LOCK:
            STATE["current"] = None
        return False, f"{profile} did not report loaded within 300s"


class ExclusiveHTTPServer(ThreadingHTTPServer):
    """A second copy must not bind :8080.  Windows honours SO_REUSEADDR by letting
    another process take a port that is already listening, which silently gave us
    three routers that each believed they owned the model state."""

    allow_reuse_address = False
    daemon_threads = True


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "strata-model-router/1.0"

    def log_message(self, fmt: str, *args) -> None:  # quieter default logging
        if os.environ.get("ROUTER_VERBOSE"):
            log("http " + (fmt % args))

    # ---------- helpers ----------
    def _send_json(self, code: int, payload: dict, headers: dict | None = None) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    def _read_body(self) -> bytes:
        n = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(n) if n else b""

    # ---------- routes ----------
    def do_GET(self) -> None:
        path = self.path.split("?")[0]
        if path == "/status":
            refresh_models()               # a profile dropped in launch/ shows up within one probe
            # served_model() must NOT run while holding the lock: the probe can
            # block for ~0.6 s and every other request queues behind it.
            served = served_model()
            with STATE_LOCK:
                payload = {
                    "public_port": PUBLIC_PORT,
                    "internal_port": internal_port(),
                    "current": STATE["current"],
                    "ok": served,
                    "inflight": STATE["inflight"],
                    "paused": STATE["paused"],
                    "dry_run": STATE["dry_run"],
                    "restore_model": RESTORE_MODEL,
                    "load_min_free_ram_gb": MIN_FREE_RAM_GB,
                    "auto_restore": AUTO_RESTORE,
                    "lease": ({**STATE["lease"],
                              "until_at": time.strftime("%H:%M:%S", time.localtime(STATE["lease"]["until"]))}
                              if STATE["lease"] and time.time() <= STATE["lease"]["until"] else None),
                    "switches": STATE["switches"][-5:],
                    "last_load": STATE["last_load"],
                    "target": STATE["target"],
                    "public_model": PUBLIC_MODEL_ID,
                    "engine": (MODELS.get(STATE["target"]) or {}).get("engine"),
                    "models": {m: {"engine": c.get("engine"), "profile": c["profile"],
                                   "label": c.get("label") or m, "log": c.get("log"),
                                   "vision": c["vision"], "n_ctx": c["n_ctx"]}
                               for m, c in MODELS.items()},
                }
            self._send_json(200, payload)
            return
        if path == "/v1/models":
            refresh_models()
            # Always probe/reconcile first. Reading STATE["current"] directly keeps reporting
            # "loaded" after Basalt's engine child has exited and its control server reports
            # status=unloaded. served_model() preserves the last id only on a live-engine timeout.
            served = served_model()
            with STATE_LOCK:
                tgt = STATE["target"]
                state_cur = STATE["current"]
            cur = served if served is not None else state_cur
            cfg = MODELS.get(tgt) or {}
            # One id, always: the tray decides what actually runs behind it.
            data = [{
                "id": PUBLIC_MODEL_ID,
                "object": "model",
                # created / owned_by are required by the strict OpenAI schema some clients validate
                # against; without them a model picker can show nothing even for a working server.
                "created": MODEL_CREATED_AT,
                "owned_by": "local",
                "status": {"value": "loaded" if cur == tgt else "available"},
                "meta": {"n_ctx": cfg.get("n_ctx"), "engine": cfg.get("engine"),
                         "target": tgt, "label": cfg.get("label")},
                "architecture": {"input_modalities": ["text", "image"] if cfg.get("vision") else ["text"],
                                 "output_modalities": ["text"]},
            }]
            self._send_json(200, {"object": "list", "data": data})
            return
        self._proxy("GET")

    def do_POST(self) -> None:
        path = self.path.split("?")[0]
        body = self._read_body()
        if path == "/router/switch":
            refresh_models()
            try:
                req = json.loads(body or b"{}")
            except Exception:
                req = {}
            # Accept {"model": "..."} (old), {"engine": "...", "model": "..."} (tray),
            # {"target": "engine/model"} and {"model": "local"} (= leave the target alone).
            raw = req.get("target") or req.get("model") or ""
            if req.get("engine") and "/" not in str(raw):
                raw = f"{req['engine']}/{raw}" if raw else req["engine"]
            want = resolve_model(raw)
            if not want:
                self._send_json(400, {"error": {"message": "unknown model", "known": list(MODELS)}})
                return
            # force=true: reload even when this model is already served — that is how a
            # changed launch profile (new --kv/--draft/--ctx) reaches a running engine.
            ok, msg = ensure_loaded(want, "manual", force=bool(req.get("force")))
            self._send_json(200 if ok else 503,
                            {"ok": ok, "target": want, "engine": (MODELS.get(want) or {}).get("engine"),
                             "detail": msg})
            return
        if path == "/router/load":
            refresh_models()
            try:
                req = json.loads(body or b"{}")
            except Exception:
                req = {}
            # 与 /router/switch 同一套模型解析；空 body = 载入托盘选中的模型（STATE["target"]）。
            raw = req.get("target") or req.get("model") or ""
            if req.get("engine") and "/" not in str(raw):
                raw = f"{req['engine']}/{raw}" if raw else req["engine"]
            want = resolve_model(raw)
            if not want:
                self._send_json(400, {"error": {"message": "unknown model", "known": list(MODELS)}})
                return
            # strata 侧自保内存余量：不足立即回 busy（不等待、不重试）。
            free = free_ram_gb()
            if free is None:
                log("load gate: free RAM unreadable - proceeding")
            elif free < MIN_FREE_RAM_GB:
                self._send_json(503, {"ok": False, "target": want,
                                      "detail": f"free RAM {free:.1f} GiB < {MIN_FREE_RAM_GB:.0f} GiB needed to load; "
                                                f"click chat mode in the tray once the engine has released memory"})
                return
            ok, msg = ensure_loaded(want, "manual", force=bool(req.get("force")))
            self._send_json(200 if ok else 503,
                            {"ok": ok, "target": want, "engine": (MODELS.get(want) or {}).get("engine"),
                             "detail": msg})
            return
        if path == "/router/lease":
            try:
                req = json.loads(body or b"{}")
            except Exception:
                req = {}
            ok, msg = acquire_lease(str(req.get("owner") or "comfy"),
                                    float(req.get("ttl") or 1800),
                                    bool(req.get("free_comfy", False)))
            self._send_json(200 if ok else 409, {"ok": ok, "owner": req.get("owner") or "comfy", "detail": msg})
            return
        if path == "/router/release":
            try:
                req = json.loads(body or b"{}")
            except Exception:
                req = {}
            restore = req.get("restore")
            ok, msg = release_lease(str(req.get("owner") or "comfy"), bool(req.get("free_comfy", False)),
                                    None if restore is None else bool(restore))
            self._send_json(200 if ok else 409, {"ok": ok, "detail": msg})
            return
        if path == "/router/unload":
            with STATE_LOCK:
                prev = STATE["current"]
                dry = STATE["dry_run"]
            if dry:
                # dry-run 只报告：不碰任何进程、不改状态。
                log(f"DRY-RUN would unload {prev or '(nothing loaded)'}")
                if prev is None:
                    self._send_json(409, {"ok": False, "detail": "没有已载入的模型，无需卸载", "dry_run": True})
                else:
                    self._send_json(200, {"ok": True, "stopped": prev, "dry_run": True})
                return
            with STATE_LOCK:
                STATE["load_seq"] += 1        # abort a load that is waiting, if any
            stop_server(STRATA_PORT)
            stop_basalt()                  # every Basalt instance is a separate long-lived engine: free its VRAM too
            with STATE_LOCK:
                STATE["current"] = None
            if prev is None:
                # 没载入过任何东西：给非 2xx，让生命周期调用方（comfyui2api 自定义调用）
                # 知道这轮并没有「卸掉」东西，就不会再配对触发 /router/load 强行载回。
                # 上面的 stop 清理照跑（可能收拾残留的 control server）。
                self._send_json(409, {"ok": False, "detail": "没有已载入的模型，无需卸载"})
            else:
                self._send_json(200, {"ok": True, "stopped": prev})
            return
        if path == "/router/pause":
            with STATE_LOCK:
                STATE["paused"] = True
            self._send_json(200, {"ok": True, "paused": True})
            return
        if path == "/router/resume":
            with STATE_LOCK:
                STATE["paused"] = False
            self._send_json(200, {"ok": True, "paused": False})
            return

        is_inference = bool(body) and (path.startswith("/v1/chat/completions")
                                       or path.startswith("/v1/completions")
                                       or path.startswith("/v1/messages"))
        if is_inference:
            with STATE_LOCK:
                target = STATE["target"]
            lease = lease_now()
            if lease:
                until = time.strftime("%H:%M:%S", time.localtime(lease["until"]))
                self._send_json(503, {"error": {
                    "message": f"GPU leased to {lease['owner']} until {until}; the local model is not available",
                    "type": "gpu_leased", "owner": lease["owner"]}}, headers={"Retry-After": "20"})
                return
            # Requests never start or switch a model — that is explicit-only (the tray).
            # The target is the tray's choice, not the client's; the client's model name
            # is only cosmetic (PUBLIC_MODEL_ID).
            served = served_model(fresh=True)
            if served != target:
                cur = served or "none"
                self._send_json(503, {"error": {
                    "message": f"{PUBLIC_MODEL_ID} is not ready (target {target}, resident {cur}); "
                               f"switch or start it from the tray",
                    "type": "model_not_loaded", "target": target, "resident": cur}},
                    headers={"Retry-After": "20"})
                return
            body = rewrite_model_field(body, target)
            # 留痕：basalt 自己的日志只有 token 数，没有客户端标识，出事后无法回溯是谁发的。
            # body 字节数就够判断量级（约 44 万 token ≈ 1.2 MB JSON）。
            ua = (self.headers.get("User-Agent") or "-")[:70]
            log(f"req {self.path} client={self.client_address[1]} body={len(body)}B ua={ua!r}")
        self._proxy("POST", body)

    # ---------- passthrough ----------
    def _proxy(self, method: str, body: bytes = b"") -> None:
        headers = {k: v for k, v in self.headers.items()
                   if k.lower() not in ("host", "content-length", "connection", "transfer-encoding")}
        t0 = time.time()
        try:
            conn = http.client.HTTPConnection("127.0.0.1", internal_port(), timeout=STALL_TIMEOUT)
            conn.request(method, self.path, body=body or None, headers=headers)
            resp = conn.getresponse()
        except (socket.timeout, TimeoutError):
            log(f"proxy: :{internal_port()} sent nothing for {STALL_TIMEOUT:.0f}s - 504 to the client")
            self._send_json(504, {"error": {
                "message": f"the local model sent nothing for {STALL_TIMEOUT:.0f}s "
                           f"(stalled or still loading); the request was dropped",
                "type": "upstream_timeout"}})
            return
        except Exception as exc:
            self._send_json(503, {"error": {"message": f"backend unreachable: {exc}"}})
            return

        with STATE_LOCK:
            STATE["inflight"] += 1
        stalled = False
        try:
            self.send_response(resp.status)
            for key, value in resp.getheaders():
                if key.lower() in ("transfer-encoding", "connection", "content-length"):
                    continue
                self.send_header(key, value)
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            while True:
                try:
                    # read1 returns as soon as any bytes are there: read(n) waits for n bytes or
                    # EOF, which held a finished SSE answer back until the engine closed.
                    reader = getattr(resp, "read1", None) or resp.read
                    chunk = reader(65536)
                except (socket.timeout, TimeoutError):
                    stalled = True
                    break
                if not chunk:
                    break
                self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                self.wfile.flush()
            if stalled:
                # Headers are already out, so there is no status left to change: end the chunked
                # body early so the client sees a broken/incomplete response instead of waiting.
                log(f"proxy: :{internal_port()} stalled for {STALL_TIMEOUT:.0f}s after "
                    f"{time.time() - t0:.0f}s - closing the client connection")
                self.close_connection = True
                return
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
            try:
                self.close_connection = True
            except Exception:
                pass
        finally:
            try:
                conn.close()
            except Exception:
                pass
            with STATE_LOCK:
                STATE["inflight"] -= 1
                DRAIN.notify_all()


def sync_control_link() -> None:
    """Point the stable `current` junction at the version active.json names.

    Control updates write a new version folder and flip active.json; every path that
    hardcoded a version number used to break on each update. Profiles and this router
    now reference `control/current`, so repointing that one junction at startup keeps
    them valid across upgrades with no code edits.
    """
    try:
        active = json.load(open(CTRL_ROOT + "/active.json", encoding="utf-8-sig"))
        ver = active.get("version") or active.get("folder")
        target = CTRL_ROOT + "/" + ver
        if not ver or not os.path.isdir(target):
            log(f"control link: active version missing ({ver}) - keeping current junction")
            return
        link = CTRL_DIR
        # Read the junction's current target via PowerShell (junction, not symlink).
        ps = (
            "$i=Get-Item -LiteralPath '" + link.replace("/", "\\") + "' -Force -ErrorAction SilentlyContinue; "
            "if($i -and $i.LinkType){$i.Target}else{'NONE'}"
        )
        out = subprocess.run(["powershell", "-NoProfile", "-Command", ps],
                             capture_output=True, text=True, timeout=15,
                             creationflags=NO_WINDOW).stdout.strip()
        want = target.replace("/", "\\")
        if out and out != "NONE" and os.path.normcase(out) == os.path.normcase(want):
            return
        # Repoint: remove old junction (not its target), create new one.
        if out and out != "NONE":
            subprocess.run(["powershell", "-NoProfile", "-Command",
                            f"(Get-Item -LiteralPath '{link.replace(chr(47), chr(92))}' -Force).Delete()"],
                           capture_output=True, text=True, timeout=15,
                           creationflags=NO_WINDOW)
        mk = ("New-Item -ItemType Junction -Path '" + link.replace("/", "\\") +
              "' -Target '" + want + "' | Out-Null")
        r = subprocess.run(["powershell", "-NoProfile", "-Command", mk],
                           capture_output=True, text=True, timeout=15,
                           creationflags=NO_WINDOW)
        log(f"control link: repointed current -> {ver} (rc={r.returncode})")
    except Exception as exc:
        log(f"control link: sync failed: {exc}")


def sync_engine_link() -> None:
    """Point `engine/current` at the engine package resolve() picks for this PC.

    Engine updates write a new version folder (0.1.xx-windows-x86_64-cuda-cuda13);
    profiles that hardcode a version path (the vision exe used to point at 0.1.59)
    broke silently on every upgrade. Profiles now reference `engine/current`, and
    the authoritative active engine is asked from control's engine_component at
    startup - resolve() is the same logic serve.server uses, so the junction and
    the served engine always agree (rollback included).
    """
    try:
        out = subprocess.run(
            [CTRL_PY, "-c",
             "import strata_control.engine_component as e; print(e.resolve(full=False).exe)"],
            cwd=CTRL_DIR, capture_output=True, text=True, timeout=40,
            creationflags=NO_WINDOW).stdout.strip()
        folder = os.path.dirname(out) if out else ""
        if not folder or not os.path.isdir(folder):
            log("engine link: active engine not resolvable - keeping current junction")
            return
        # Read the junction's current target via PowerShell (junction, not symlink).
        ps = (
            "$i=Get-Item -LiteralPath '" + ENGINE_DIR.replace("/", "\\") + "' -Force -ErrorAction SilentlyContinue; "
            "if($i -and $i.LinkType){$i.Target}else{'NONE'}"
        )
        cur = subprocess.run(["powershell", "-NoProfile", "-Command", ps],
                             capture_output=True, text=True, timeout=15,
                             creationflags=NO_WINDOW).stdout.strip()
        want = folder.replace("/", "\\")
        if cur and cur != "NONE" and os.path.normcase(cur) == os.path.normcase(want):
            return
        if cur and cur != "NONE":
            subprocess.run(["powershell", "-NoProfile", "-Command",
                            f"(Get-Item -LiteralPath '{ENGINE_DIR.replace(chr(47), chr(92))}' -Force).Delete()"],
                           capture_output=True, text=True, timeout=15,
                           creationflags=NO_WINDOW)
        mk = ("New-Item -ItemType Junction -Path '" + ENGINE_DIR.replace("/", "\\") +
              "' -Target '" + want + "' | Out-Null")
        r = subprocess.run(["powershell", "-NoProfile", "-Command", mk],
                           capture_output=True, text=True, timeout=15,
                           creationflags=NO_WINDOW)
        log(f"engine link: repointed current -> {os.path.basename(folder)} (rc={r.returncode})")
    except Exception as exc:
        log(f"engine link: sync failed: {exc}")


def patch_backend_no_autostart() -> None:
    """Re-apply the [no-autostart] guard to serve.server after a control upgrade.

    Control upgrades replace the versioned server.py under components/control, so a manual
    edit is lost. The router is the only launcher of that server, so it re-applies the tiny
    guard at every startup. Idempotent: does nothing if the marker is already present.
    """
    import os as _os
    server = _os.path.join(CTRL_DIR, "serve", "server.py")
    try:
        with open(server, encoding="utf-8") as f:
            src = f.read()
    except OSError as exc:
        log(f"no-autostart patch: cannot read {server}: {exc}")
        return
    if "[no-autostart]" in src and "ensure_loaded(explicit=True)" in src:
        return
    sig_old = ("    def ensure_loaded(self):\n"
               "        \"\"\"Start the engine if it is not running (unloaded, or it died - issue #27), after the before_load hook and\n"
               "        the free-VRAM check.  The caller holds self.fifo.\"\"\"\n"
               "        if self.loaded() and not self._vision_down():\n"
               "            return")
    sig_new = ("    def ensure_loaded(self, explicit=False):\n"
               "        \"\"\"Start the engine if it is not running (unloaded, or it died - issue #27), after the before_load hook and\n"
               "        the free-VRAM check.  The caller holds self.fifo.\"\"\"\n"
               "        # [no-autostart] injected by model-router.py: an inference request must never start the\n"
               "        # engine on its own. Only an explicit load (/router/switch start, POST /load) may.\n"
               "        if not explicit and os.environ.get(\"STRATA_NO_AUTOSTART\") == \"1\" and not self.loaded():\n"
               "            raise GpuBusy(\"the model is not loaded and request auto-start is disabled; \"\n"
               "                          \"start it explicitly with POST /router/switch\", retry_after=20)\n"
               "        if self.loaded() and not self._vision_down():\n"
               "            return")
    explicit_old = "                            svc.ensure_loaded()\n                            svc.last_request_at = time.time()"
    explicit_new = "                            svc.ensure_loaded(explicit=True)\n                            svc.last_request_at = time.time()"
    if sig_old not in src:
        log(f"no-autostart patch: signature anchor changed in {server} - patch skipped")
        return
    src = src.replace(sig_old, sig_new, 1)
    if explicit_old in src:
        src = src.replace(explicit_old, explicit_new, 1)
    else:
        log(f"no-autostart patch: /v1/load anchor changed in {server} - explicit load left unguarded")
    try:
        with open(server, "w", encoding="utf-8") as f:
            f.write(src)
        log(f"no-autostart patch: applied to {server}")
    except OSError as exc:
        log(f"no-autostart patch: write failed: {exc}")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=PUBLIC_PORT)
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--unload-on-exit", action="store_true")
    args = ap.parse_args()

    sync_control_link()
    sync_engine_link()
    patch_backend_no_autostart()
    STATE["dry_run"] = args.dry_run
    # A busy engine answers /v1/models late; adopting it beats reporting "nothing loaded" and
    # then reloading it on the first request (30 s of dead air).
    current = serving_model()
    for _ in range(4):
        if current:
            break
        time.sleep(2.0)
        current = serving_model()
    with STATE_LOCK:
        STATE["current"] = current
    # A force-killed router leaves established sockets on :8080 in TIME_WAIT, and with
    # SO_REUSEADDR off (needed so a second copy cannot silently steal a live port) the
    # new bind fails for ~40-60 s. Retry instead of dying: only a port that actually
    # answers /status belongs to another router.
    srv = None
    deadline = time.time() + 120
    attempt = 0
    while srv is None:
        attempt += 1
        try:
            srv = ExclusiveHTTPServer(("127.0.0.1", args.port), Handler)
        except OSError as exc:
            if _port_answers(args.port):
                log(f"another router already owns :{args.port} ({exc}); this copy exits")
                return 1
            if time.time() >= deadline:
                log(f"port :{args.port} still unbindable after {attempt} tries ({exc}); giving up")
                return 1
            log(f"bind :{args.port} busy (TIME_WAIT?), retry {attempt} in 3s ({exc})")
            time.sleep(3.0)
    srv.daemon_threads = True
    log(f"router up on :{args.port} -> internal :{internal_port()}; "
        f"current={STATE['current']} dry_run={args.dry_run}")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        log("router stopping")
    finally:
        if args.unload_on_exit and not args.dry_run:
            with STATE_LOCK:
                prev = STATE["current"]
            if prev:
                stop_server(STRATA_PORT)
                stop_basalt()
    return 0


if __name__ == "__main__":
    sys.exit(main())
