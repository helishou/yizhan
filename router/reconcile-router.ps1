# Reconcile the long-lived router after a Basalt/engine upgrade or stale state.
# Restarts ONLY the router (:8080) process; the Basalt control servers (:8082 Muse,
# :8098 Qwen4) and the loaded engine/weights stay alive. strata-supervisor.py normally
# re-launches the router within ~15s; a detached uv pythonw is the fallback. Then wait
# for the router to adopt the already-loaded engine and probe a real completion with
# enough output budget.
$ErrorActionPreference = 'Continue'
$uvPyw    = 'C:\Users\wxy\AppData\Roaming\uv\python\cpython-3.11-windows-x86_64-none\pythonw.exe'
$routerPy = 'C:\Users\wxy\Strata\router\model-router.py'
$routerDir = 'C:\Users\wxy\Strata\router'
$statusUrl = 'http://127.0.0.1:8080/status'
$modelsUrl = 'http://127.0.0.1:8080/v1/models'
$chatUrl   = 'http://127.0.0.1:8080/v1/chat/completions'

function Get-RouterPid {
  $p = Get-CimInstance Win32_Process -Filter "Name='pythonw.exe' OR Name='python.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -match 'model-router\.py' -and $_.CommandLine -notmatch 'reconcile-router' } |
    Select-Object -First 1
  if ($p) { return [int]$p.ProcessId } else { return $null }
}
function Wait-Http($url, $seconds) {
  $deadline = (Get-Date).AddSeconds($seconds)
  while ((Get-Date) -lt $deadline) {
    try { return Invoke-RestMethod -Uri $url -TimeoutSec 5 } catch { Start-Sleep -Seconds 3 }
  }
  return $null
}

$old = Get-RouterPid
if ($old) {
  Write-Host "stopping router PID $old (router only; Basalt instances :8082/:8098 and engines stay alive)"
  Stop-Process -Id $old -Force -ErrorAction SilentlyContinue
} else {
  Write-Host "no running router found"
}

$st = Wait-Http $statusUrl 45
if (-not $st) {
  Write-Host "supervisor did not bring router back in 45s; launching detached uv pythonw"
  $out = Join-Path $routerDir 'router.reconcile.out.log'
  $err = Join-Path $routerDir 'router.reconcile.err.log'
  Start-Process -FilePath $uvPyw -ArgumentList "`"$routerPy`"" -WorkingDirectory $routerDir -WindowStyle Hidden -RedirectStandardOutput $out -RedirectStandardError $err
  $st = Wait-Http $statusUrl 45
}
if (-not $st) { Write-Host "ROUTER_DOWN: :8080 did not become healthy"; exit 1 }
Write-Host ("router up. current=" + $st.current + " engine=" + $st.engine + " lease=" + $st.lease)

$deadline = (Get-Date).AddSeconds(90)
while ((Get-Date) -lt $deadline -and -not $st.current) {
  Start-Sleep -Seconds 3
  $st = Wait-Http $statusUrl 10
  if (-not $st.current) {
    $m = Wait-Http $modelsUrl 5
    if ($m) {
      foreach ($d in $m.data) { if ($d.status.value -eq 'loaded') { Start-Sleep -Seconds 3; $st = Wait-Http $statusUrl 10 } }
    }
  }
}
Write-Host ("adopt wait done: current=" + $st.current + " last_load.ok=" + $st.last_load.ok + " detail=" + $st.last_load.detail)

$chatModel = $(if ($st.target) { [string]$st.target } else { 'qwen4-35b-a3b-nvfp4' })
$payload = @{ model=$chatModel; messages=@(@{ role='user'; content='reply with exactly: ok' }); max_tokens=256 } | ConvertTo-Json -Depth 5 -Compress
try {
  $resp = Invoke-RestMethod -Method Post -Uri $chatUrl -ContentType 'application/json' -Body $payload -TimeoutSec 120
  Write-Host ("CHAT_OK finish=" + $resp.choices[0].finish_reason + " content=" + $resp.choices[0].message.content)
} catch {
  Write-Host ("CHAT_FAIL: " + $_.Exception.Message)
}

$engPort = $(if ($st.internal_port) { [int]$st.internal_port } else { 8099 })
$mEng = Wait-Http ("http://127.0.0.1:{0}/v1/models" -f $engPort) 10
if ($mEng) { Write-Host ("engine :$engPort status=" + $mEng.data[0].status.value) }
nvidia-smi --query-gpu=memory.used,memory.free --format=csv
Write-Host "RECONCILE_DONE"
