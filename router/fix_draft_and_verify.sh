#!/bin/bash
# One-shot: restart router so sync_control_link() repoints junction to active 0.1.65,
# then reload gyro-s and verify DFlash2 args. Self-contained; do not poll externally.
PY="C:/Users/wxy/AppData/Roaming/uv/python/cpython-3.11-windows-x86_64-none/python.exe"
ROUTER="C:/Users/wxy/Strata/router/model-router.py"
LOG="C:/Users/wxy/Strata/router/fix_draft_verify.log"
: > "$LOG"
say(){ echo "$(date +%H:%M:%S) $*" | tee -a "$LOG"; }

say "STEP1 kill old router processes"
powershell.exe -NoProfile -Command "Get-CimInstance Win32_Process | Where-Object { \$_.CommandLine -like '*model-router.py*' } | ForEach-Object { Stop-Process -Id \$_.ProcessId -Force }" >>"$LOG" 2>&1
sleep 3

say "STEP2 verify port 8080 free"
netstat -ano | grep ':8080' | grep LISTENING >>"$LOG" 2>&1 || say "8080 free"

say "STEP3 start router with uv python (sync_control_link runs at startup)"
"$PY" "$ROUTER" >>"$LOG" 2>&1 &
NEWPID=$!
say "new router shell pid=$NEWPID"
sleep 8

say "STEP4 junction target after router start"
powershell.exe -NoProfile -Command "\$i=Get-Item 'C:\Users\wxy\AppData\Local\Strata\components\control\current' -Force; \$i.Target" >>"$LOG" 2>&1
say "active.json:"
cat "C:/Users/wxy/AppData/Local/Strata/components/control/active.json" >>"$LOG" 2>&1
echo >>"$LOG"

say "STEP5 router /status"
curl -s --max-time 8 http://127.0.0.1:8080/status | python3 -c "import json,sys;d=json.load(sys.stdin);print('current',d.get('current'))" >>"$LOG" 2>&1

say "STEP6 unload (if any) + switch to gyro-s"
curl -s --max-time 60 -X POST http://127.0.0.1:8080/router/unload -H 'Content-Type: application/json' -d '{}' >>"$LOG" 2>&1; echo >>"$LOG"
curl -s --max-time 280 -X POST http://127.0.0.1:8080/router/switch -H 'Content-Type: application/json' -d '{"model":"qwen3.8-flash-next-gyro-gyro-s"}' >>"$LOG" 2>&1; echo >>"$LOG"

say "STEP7 live engine draft args"
powershell.exe -NoProfile -Command "(Get-CimInstance Win32_Process -Filter \"Name='strata.exe'\").CommandLine" >>"$LOG" 2>&1
echo >>"$LOG"

say "STEP8 real drafting decision from engine.log"
tail -150 "C:/Users/wxy/AppData/Local/Strata/launch/gyro-s-512k-dflash2.engine.log" 2>/dev/null | grep -iE "\[strata\] Drafting|DFlash2 drafter|DFlash2 drafter isn|no MTP layer|MTP windows" | tail -6 >>"$LOG" 2>&1

say "DONE"
