# Strata 状态探测：所有会阻塞的重活都在这个隐藏进程里做，结果写 status-cache.json。
# 托盘 UI 线程只读这个小文件，右键菜单不再排队等 /status 的 2 秒超时。
$ErrorActionPreference = 'SilentlyContinue'

$mutex = New-Object System.Threading.Mutex($false, 'Local\StrataStatusProbe')
if (-not $mutex.WaitOne(0)) { exit 0 }

$api     = 'http://127.0.0.1:8080'
$trayDir = 'C:\Users\wxy\Strata\tray'
$outFile = Join-Path $trayDir 'status-cache.json'
$tmpFile = $outFile + '.tmp'
$script:totalMemGB = $null

function Get-StatusRaw {
  try { return (Invoke-WebRequest -Uri "$api/status" -TimeoutSec 6 -UseBasicParsing).Content }
  catch { return $null }
}

function Get-EngineIds($js) {
  $engine = $null
  $port = 0
  if ($js) {
    if ($js.engine) { $engine = [string]$js.engine }
    elseif ($js.target -and $js.models -and $js.models.($js.target)) {
      $engine = [string]$js.models.($js.target).engine
    } elseif ($js.current -and $js.models) {
      $p = $js.models.PSObject.Properties | Where-Object { $_.Name -eq $js.current } | Select-Object -First 1
      if ($p -and $p.Value) { $engine = [string]$p.Value.engine }
    }
    if ($js.internal_port) { $port = [int]$js.internal_port }
  }
  if ($port -le 0) { return @() }
  # 只认监听该模型端口（Muse :8082 / Qwen4 :8098 / Strata :8099）的进程子树里的引擎，
  # 别的 Basalt 实例或其它端口上的引擎不能算进当前目标的 engineIds。
  $listener = 0
  try {
    $conn = Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($conn) { $listener = [int]$conn.OwningProcess }
  } catch { }
  if ($listener -le 0) { return @() }
  if ($engine -eq 'basalt') {
    $cmdPat = '--serve'
    $procFilter = "Name='basalt.exe'"
  } else {
    # Strata 的引擎程序按 shape 分名：strata.exe / strata-vision.exe / strata-glimmer.exe …
    # 只认 strata.exe 会把 glimmer 引擎漏掉，engineIds 为空，托盘就一直卡在"载入中"。
    $cmdPat = $null
    $procFilter = "Name LIKE 'strata%.exe'"
  }
  $parentCache = @{}
  $ids = @()
  try {
    $procs = @(Get-CimInstance Win32_Process -Filter $procFilter -ErrorAction SilentlyContinue)
  } catch { $procs = @() }
  foreach ($p in $procs) {
    $cmd = [string]$p.CommandLine
    if ($cmdPat -and ($cmd -notmatch $cmdPat)) { continue }
    $ppid = [int]$p.ParentProcessId
    $ok = ([int]$p.ProcessId -eq $listener) -or ($ppid -eq $listener)
    $cur = $ppid
    $guard = 0
    while (-not $ok -and $cur -gt 0 -and $guard -lt 8) {
      $guard++
      if (-not $parentCache.ContainsKey($cur)) {
        $anc = Get-CimInstance Win32_Process -Filter "ProcessId=$cur" -ErrorAction SilentlyContinue | Select-Object -First 1
        $parentCache[$cur] = $(if ($anc) { [int]$anc.ParentProcessId } else { 0 })
      }
      $cur = [int]$parentCache[$cur]
      if ($cur -eq $listener) { $ok = $true }
    }
    if ($ok) { $ids += [int]$p.ProcessId }
  }
  return $ids
}

function Get-GpuText {
  try {
    $csv = (nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader,nounits 2>$null) -join ''
    $parts = $csv -split ','
    if ($parts.Count -ge 2) { return ('显存 {0}/{1} MiB' -f $parts[0].Trim(), $parts[1].Trim()) }
  } catch { }
  return '显存：取不到'
}

function Get-MemText {
  try {
    $freeKB = (Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory
    if ($null -eq $script:totalMemGB) { $script:totalMemGB = (Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB }
    return ('内存空闲 {0:N1}/{1:N1} GiB' -f ($freeKB/1MB), $script:totalMemGB)
  } catch { }
  return '内存：取不到'
}

function Get-EnginePerf($js, $engineIds) {
  if (-not $js -or -not $js.current -or -not $engineIds -or @($engineIds).Count -eq 0) { return $null }
  try {
    $cfg = $null
    if ($js.models) { $cfg = $js.models.($js.current) }
    if (-not $cfg) { return $null }
    $logPath = $null
    if ($cfg.engine -eq 'basalt') {
      if ($cfg.log) { $logPath = $cfg.log }
    } else {
      $prof = $cfg.profile
      if (-not $prof) { return $null }
      $pj = "C:\Users\wxy\AppData\Local\Strata\launch\$prof.json"
      if (-not (Test-Path -LiteralPath $pj)) { return $null }
      $logPath = (Get-Content -LiteralPath $pj -Raw -Encoding UTF8 | ConvertFrom-Json).log
    }
    if (-not $logPath -or -not (Test-Path -LiteralPath $logPath)) { return $null }
    $spd = $null; $hit = $null; $hitLabel = '专家缓存命中'
    if ($cfg.engine -eq 'basalt') {
      $hitLabel = '草稿接受'
      foreach ($line in (Get-Content -LiteralPath $logPath -Tail 300 -ErrorAction SilentlyContinue)) {
        if ($line -match 'done\s+pp=\S+\s+\S+\s+tg=\d+\s+([\d.]+)t/s\s+acc=(\d+)%\s+dl=([\d.]+)') {
          $spd = $Matches[1]
          $hit = ('{0}% · 每窗 {1} 个' -f $Matches[2], $Matches[3])
        }
      }
    } else {
      foreach ($line in (Get-Content -LiteralPath $logPath -Tail 400 -ErrorAction SilentlyContinue)) {
        if ($line -match 'generated in \d+ ms \(([\d.]+) tok/s\)') { $spd = $Matches[1] }
        if ($line -match 'expert cache hit rate: ([\d.]+)%') { $hit = $Matches[1] + '%' }
        if ($line -match '\[strata\] done: \d+ tokens in \d+ s \(([\d.]+) tok/s\)') { $spd = $Matches[1] }
      }
      # Muse Glimmer（strata-glimmer）的日志里没有草稿统计：/metrics 上一次请求有 tok/s 和草稿接受
      if ($js.internal_port) {
        try {
          $m = (Invoke-WebRequest -Uri ("http://127.0.0.1:{0}/metrics" -f $js.internal_port) -TimeoutSec 4 -UseBasicParsing).Content | ConvertFrom-Json
          $r0 = @($m.requests) | Select-Object -First 1
          if ($r0 -and $r0.drafts_offered -gt 0) {
            $hitLabel = '草稿接受'
            $hit = ('{0}% ({1}/{2})' -f ([math]::Round(100 * [double]$r0.drafts_accepted / [double]$r0.drafts_offered, 1)), $r0.drafts_accepted, $r0.drafts_offered)
            if (-not $spd -and $r0.decode_tok_s) { $spd = [string]([math]::Round([double]$r0.decode_tok_s, 1)) }
          }
        } catch { }
      }
    }
    if (-not $spd -and -not $hit) { return $null }
    return @{
      spd = $(if ($spd) { "$spd tok/s" } else { '—' })
      hit = $(if ($hit) { $hit } else { '—' })
      hitLabel = $hitLabel
    }
  } catch { return $null }
}

while ($true) {
  $raw = Get-StatusRaw
  $js = $null
  if ($raw) { try { $js = $raw | ConvertFrom-Json } catch { $js = $null } }
  $ids  = @(Get-EngineIds $js)
  $gpu  = Get-GpuText
  $mem  = Get-MemText
  $perf = Get-EnginePerf $js $ids

  $snap = [ordered]@{
    at        = [DateTime]::Now.ToString('o')
    statusRaw = $raw
    engineIds = @($ids)
    gpuText   = $gpu
    memText   = $mem
    perf      = $perf
  }
  try {
    $json = $snap | ConvertTo-Json -Depth 8 -Compress
    [IO.File]::WriteAllText($tmpFile, $json, (New-Object Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmpFile -Destination $outFile -Force
  } catch { }
  Start-Sleep -Seconds 2
}
