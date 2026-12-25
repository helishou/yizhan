# Strata 托盘的“点击更新”执行器：在可见的控制台窗口里下载并安装。
#   -Product strata : 只更新 Strata 引擎 / 控制层
#   -Product basalt : 只更新 Basalt
#   -Product all    : 先 Strata 后 Basalt（托盘气泡点击时用）
# 更新前如果 Strata 模型正在跑，先请 router 卸载；全部结束后再按原样载回。
param(
    [ValidateSet('strata', 'basalt', 'all')][string]$Product = 'all'
)

$ErrorActionPreference = 'Continue'
$trayDir      = Split-Path -Parent $PSCommandPath
$marker       = Join-Path $trayDir 'update-last-run.json'
$logFile      = Join-Path $trayDir 'update-run.log'
$api          = 'http://127.0.0.1:8080'
$strataCmd    = 'D:\Strata\terminal\current\bin\strata.cmd'
$basaltScript = 'D:\Basalt\update-basalt.ps1'
$Pwsh         = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

try { $Host.UI.RawUI.WindowTitle = 'Strata 更新' } catch { }

function Write-Log([string]$message) {
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $message
    try { Add-Content -LiteralPath $logFile -Value $line -Encoding UTF8 } catch { }
    Write-Host $message
}

function Save-Marker([string]$state, [array]$results) {
    try {
        $data = [ordered]@{
            state      = $state
            product    = $Product
            pid        = $PID
            started_at = $script:startedAt
            updated_at = (Get-Date).ToString('o')
            results    = @($results)
        }
        $json = $data | ConvertTo-Json -Depth 6
        $tmp = $marker + '.tmp'
        [IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $marker -Force
    } catch { }
}

function Get-RouterStatus {
    try {
        return (Invoke-WebRequest -Uri "$api/status" -TimeoutSec 5 -UseBasicParsing).Content | ConvertFrom-Json
    } catch { return $null }
}

function Stop-RouterModel {
    Write-Log '请 router 卸载当前模型，给更新让出显存…'
    try {
        $r = Invoke-RestMethod -Method Post -Uri "$api/router/unload" -ContentType 'application/json' `
            -Body '{}' -TimeoutSec 180
        Write-Log ('router unload: ok={0} stopped={1}' -f $r.ok, (@($r.stopped) -join ','))
    } catch {
        Write-Log ('router unload 失败（继续尝试更新）：{0}' -f $_.Exception.Message)
    }
    # 引擎释放显存/租约需要一点时间；最多等 90 秒。
    for ($i = 0; $i -lt 30; $i++) {
        Start-Sleep -Seconds 3
        $st = Get-RouterStatus
        if (-not $st -or -not $st.current) { return }
    }
}

function Restore-Model([string]$model) {
    if (-not $model) { return }
    Write-Log "更新结束，重新载入 $model …"
    try {
        $body = @{ model = $model } | ConvertTo-Json -Compress
        $r = Invoke-RestMethod -Method Post -Uri "$api/router/switch" -ContentType 'application/json' `
            -Body $body -TimeoutSec 420
        Write-Log ('router switch: ok={0} model={1} detail={2}' -f $r.ok, $r.model, $r.detail)
    } catch {
        Write-Log ('重新载入失败：{0}（可从托盘菜单手动载入）' -f $_.Exception.Message)
    }
}

function Invoke-StrataUpdate {
    Write-Host ''
    Write-Host '=== 更新 Strata（引擎 / 控制层）===' -ForegroundColor Cyan
    Write-Host '下载时会显示进度；控制层更新在下次启动时生效。'
    if (-not (Test-Path -LiteralPath $strataCmd)) {
        Write-Log "找不到 $strataCmd"
        return 1
    }
    # 管道给 Out-Host：命令输出只进窗口，不混进函数返回值，$LASTEXITCODE 才是真正的退出码。
    & $strataCmd update --yes --stop-model --start-again *>&1 | Out-Host
    $code = $LASTEXITCODE
    Write-Log "strata update exit=$code"
    return [int]$code
}

function Invoke-BasaltUpdate {
    Write-Host ''
    Write-Host '=== 更新 Basalt ===' -ForegroundColor Cyan
    Write-Host '会先停止正在运行的 Basalt，校验 sha256 后切换版本并重新启动。'
    if (-not (Test-Path -LiteralPath $basaltScript)) {
        Write-Log "找不到 $basaltScript"
        return 1
    }
    & $Pwsh -NoProfile -ExecutionPolicy Bypass -File $basaltScript -AllowStop *>&1 | Out-Host
    $code = $LASTEXITCODE
    Write-Log "basalt update exit=$code"
    return [int]$code
}

$script:startedAt = (Get-Date).ToString('o')
$results = @()
Save-Marker 'running' $results

$wantStrata = ($Product -in @('strata', 'all'))
$wantBasalt = ($Product -in @('basalt', 'all'))

# 只有 Strata 自己要更新、且当前正在服务的是 Strata 时才需要卸载模型。
# 如果当前跑的是 Basalt，Strata 更新不碰它（两者组件目录不同）。
$unloaded = $null
if ($wantStrata) {
    $st = Get-RouterStatus
    if ($st -and ([string]$st.engine -eq 'strata') -and $st.current) {
        $unloaded = [string]$st.current
        Stop-RouterModel
    }
}

if ($wantStrata) {
    $code = Invoke-StrataUpdate
    $results += @{ product = 'strata'; exit_code = $code; ok = ($code -eq 0) }
}

if ($wantBasalt) {
    $code = Invoke-BasaltUpdate
    $results += @{ product = 'basalt'; exit_code = $code; ok = ($code -eq 0) }
}

# 被我们卸掉的模型，不管更新成功与否都载回来，避免用户更新完发现模型没了。
if ($unloaded) { Restore-Model $unloaded }

Save-Marker 'done' $results

Write-Host ''
$failed = @($results | Where-Object { -not $_.ok })
if ($failed.Count -eq 0) {
    Write-Host '更新流程结束。可以关闭这个窗口，托盘会自动重新检查版本。' -ForegroundColor Green
} else {
    Write-Host ('更新流程结束，但有 {0} 项没有成功（详见上面输出和 update-run.log）。' -f $failed.Count) -ForegroundColor Yellow
}
Read-Host '按回车关闭'
