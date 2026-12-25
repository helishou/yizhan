"""Strata supervisor: keeps the model router (:8080) and the tray alive.

Why Python: the previous VBS supervisor could sit "alive but not ticking" with no
way to see why. This one writes one heartbeat line per tick, records the pid it
spawned, and reports the exit code when that child disappears - so a silent stall
is impossible to miss.

Run:  pythonw strata-supervisor.py            (silent, normal mode)
      python  strata-supervisor.py --once     (single tick, prints state)
      python  strata-supervisor.py --verbose  (heartbeat to console too)

Pause the watchdog by creating supervisor-off.flag next to this file.
"""
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime

HERE = os.path.dirname(os.path.abspath(__file__))
STRATA = r"C:\Users\wxy\Strata"
PYW = r"C:\Users\wxy\AppData\Roaming\uv\python\cpython-3.11-windows-x86_64-none\pythonw.exe"
ROUTER = os.path.join(STRATA, "router", "model-router.py")
ROUTER_CWD = os.path.join(STRATA, "router")
TRAY_PS1 = os.path.join(HERE, "strata-tray.ps1")
LOG = os.path.join(HERE, "supervisor.log")
FLAG = os.path.join(HERE, "supervisor-off.flag")
STATUS_URL = "http://127.0.0.1:8080/status"
TICK = 20.0

CREATE_NO_WINDOW = 0x08000000
# DETACHED_PROCESS and CREATE_NO_WINDOW contradict each other: one asks for no console
# at all, the other for a hidden one. Windows answers ERROR_ACCESS_DENIED (exit code 5)
# and the child dies before it can log anything - exactly the "starts, then vanishes"
# pattern this supervisor was written to catch.
DETACHED_PROCESS = 0x00000008
CREATE_NEW_PROCESS_GROUP = 0x00000200
SPAWN_FLAGS = DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP
# powershell.exe children spawned directly from this console-less pythonw die
# silently with any flag combination (measured 2026-12-07). Only the WMI probe
# still uses PS_SPAWN_FLAGS as a last-resort fallback; tray startup goes through
# os.startfile(strata-tray-launch.vbs) instead. pythonw children are unaffected,
# so the router keeps SPAWN_FLAGS.
PS_SPAWN_FLAGS = 0


def log(msg: str, echo: bool = False) -> None:
    line = f"{datetime.now():%Y-%m-%d %H:%M:%S}  {msg}"
    try:
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except Exception:
        pass
    if echo:
        print(line, flush=True)


def router_state(timeout: float = 3.0) -> tuple[bool, str]:
    """(up, current-model) - a live engine answering 200 means the router is up."""
    try:
        with urllib.request.urlopen(STATUS_URL, timeout=timeout) as r:
            if r.status != 200:
                return False, f"http {r.status}"
            data = json.loads(r.read().decode("utf-8", "replace"))
            return True, str(data.get("current") or "-")
    except urllib.error.URLError as exc:
        return False, f"down ({getattr(exc, 'reason', exc)})"
    except Exception as exc:  # timeouts, JSON errors
        return False, f"down ({type(exc).__name__})"


def process_list() -> dict[int, str]:
    """pid -> image name, from tasklist (no psutil dependency)."""
    out = {}
    try:
        raw = subprocess.run(
            ["tasklist", "/fo", "csv", "/nh"],
            capture_output=True, text=True, timeout=20,
            # tasklist uses the Windows ANSI code page (cp936 here). text=True
            # alone lets the child's locale pick a codec that may be utf-8 and
            # crash on Chinese process names with UnicodeDecodeError.
            encoding="mbcs", errors="replace",
            stdin=subprocess.DEVNULL, creationflags=SPAWN_FLAGS,
        ).stdout
    except Exception as exc:
        log(f"process_list failed: {type(exc).__name__}: {exc}")
        return out
    for row in raw.splitlines():
        parts = [p.strip('"') for p in row.split('","')]
        if len(parts) >= 2 and parts[1].isdigit():
            out[int(parts[1])] = parts[0]
    return out


def tray_running() -> bool:
    """Is the tray alive?

    Primary signal is its heartbeat file (the tray writes one every 5 s from its own
    UI timer). Command-line probing is only the fallback: this supervisor runs
    detached, and a command-line probe from a console-less parent has proven
    unreliable - it reported "tray missing" every tick and would have stacked
    a new tray each time.
    """
    hb = os.path.join(HERE, "tray-heartbeat.txt")
    try:
        if time.time() - os.path.getmtime(hb) < 90:
            return True
    except OSError:
        pass
    # Second signal: the pid the tray wrote about itself. A tray started outside an
    # interactive desktop can be alive with its WinForms timer never firing, and
    # restarting it every tick would only stack processes.
    pid_file = os.path.join(HERE, "tray-pid.txt")
    try:
        pid = int(open(pid_file, encoding="utf-8").read().strip())
    except Exception:
        pid = 0
    if pid and pid in process_list():
        return True
    cmd = ("Get-CimInstance Win32_Process -Filter \"Name='powershell.exe'\" | "
           "Where-Object { $_.CommandLine -like '*strata-tray.ps1*' } | "
           "Where-Object { $_.ProcessId -ne $PID } | "
           "Select-Object -First 1 -ExpandProperty ProcessId")
    try:
        res = subprocess.run(
            ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", cmd],
            capture_output=True, text=True, timeout=30,
            encoding="mbcs", errors="replace",
            stdin=subprocess.DEVNULL, creationflags=PS_SPAWN_FLAGS,
        )
    except Exception as exc:
        log(f"tray probe failed: {type(exc).__name__}: {exc}")
        return False
    pid = (res.stdout or "").strip().splitlines()
    if pid and pid[-1].strip().isdigit():
        return True
    if res.returncode != 0:
        log(f"tray probe rc={res.returncode} err={(res.stderr or '').strip()[:160]}")
    return False


def start_router() -> subprocess.Popen | None:
    if not (os.path.isfile(PYW) and os.path.isfile(ROUTER)):
        log("router start skipped: pythonw or model-router.py missing")
        return None
    try:
        # Keep the child's own output: a spawn that dies before it can log must still
        # leave a trace, otherwise "exit 5, no log" is all there is to debug.
        err_path = os.path.join(HERE, "router-spawn.err.log")
        out_path = os.path.join(HERE, "router-spawn.out.log")
        err = open(err_path, "ab", buffering=0)
        out = open(out_path, "ab", buffering=0)
        proc = subprocess.Popen(
            [PYW, ROUTER], cwd=ROUTER_CWD,
            creationflags=SPAWN_FLAGS,
            stdin=subprocess.DEVNULL, stdout=out, stderr=err,
            close_fds=True,
        )
        log(f"started router pid={proc.pid}")
        return proc
    except Exception as exc:
        log(f"router start failed: {type(exc).__name__}: {exc}")
        return None


def start_tray() -> None:
    """Start the tray through ShellExecute.

    A powershell.exe child spawned directly by this console-less pythonw exits
    silently whatever creation flags are used (measured 2026-12-07: DETACHED,
    CREATE_NO_WINDOW and flags=0 all produce no heartbeat and no output).
    os.startfile() hands the VBS launcher to the interactive shell, which starts
    PowerShell normally; verified with a detached pythonw parent.
    """
    launcher = os.path.join(HERE, "strata-tray-launch.vbs")
    if not os.path.isfile(launcher):
        log("tray start skipped: strata-tray-launch.vbs missing")
        return
    try:
        os.startfile(launcher)  # type: ignore[attr-defined]  (Windows only)
        log("started tray via ShellExecute")
    except Exception as exc:
        log(f"tray start failed: {type(exc).__name__}: {exc}")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--once", action="store_true", help="one tick, then exit")
    ap.add_argument("--verbose", action="store_true", help="echo the heartbeat")
    ap.add_argument("--interval", type=float, default=TICK)
    args = ap.parse_args()

    # Single instance: the launcher may be fired twice (Startup folder + Run key, or a
    # tray menu restart). Two supervisors would double every restart decision.
    pid_file = os.path.join(HERE, "supervisor-pid.txt")
    try:
        other = int(open(pid_file, encoding="utf-8").read().strip())
    except Exception:
        other = 0
    if other and other != os.getpid() and other in process_list():
        log(f"supervisor already running as pid={other}; this copy exits")
        return 0
    try:
        with open(pid_file, "w", encoding="utf-8") as f:
            f.write(str(os.getpid()))
    except Exception:
        pass

    log(f"supervisor start pid={os.getpid()} interval={args.interval:g}s", echo=args.verbose)
    child: subprocess.Popen | None = None
    ticks = 0

    while True:
        ticks += 1
        up, detail = router_state()
        if child is not None and child.poll() is not None:
            log(f"router pid={child.pid} exited with code {child.returncode} ({detail})",
                echo=args.verbose)
            child = None
        if up:
            # Healthy ticks are logged every 5 minutes only: a stall shows up as a gap,
            # while a 20 s heartbeat would bury the interesting lines in the log.
            if ticks == 1 or ticks % 15 == 0:
                log(f"tick {ticks}: router up, current={detail}", echo=args.verbose)
        elif os.path.exists(FLAG):
            log(f"tick {ticks}: router down but supervisor-off.flag set, leaving it alone",
                echo=args.verbose)
        elif child is not None and child.poll() is None:
            # A router that is still starting (bind retry after TIME_WAIT) must not be
            # doubled: it would race for the same port and one copy would be wasted.
            log(f"tick {ticks}: router down but pid={child.pid} still starting", echo=args.verbose)
        else:
            log(f"tick {ticks}: router down ({detail}) -> restarting", echo=args.verbose)
            child = start_router()
            time.sleep(8)
            up2, detail2 = router_state()
            log(f"tick {ticks}: after restart router {'up' if up2 else 'still down'} ({detail2})",
                echo=args.verbose)

        if not tray_running():
            if os.path.exists(FLAG):
                log(f"tick {ticks}: tray missing but supervisor-off.flag set", echo=args.verbose)
            else:
                start_tray()

        if args.once:
            return 0 if up else 1
        time.sleep(args.interval)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(0)
