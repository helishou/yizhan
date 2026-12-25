# Helper for the Strata tray: ask the resident router to load/unload the target engine.
# The router owns :8080; Strata profiles are spawned on :8099, Basalt models use their
# own long-lived instances (Muse :8082, Qwen4 :8098) and are started/stopped per target.
param(
    [Parameter(Mandatory = $true)][ValidateSet('switch', 'reload', 'unload')][string]$Action,
    [string]$Model = 'qwen4-35b-a3b-nvfp4',
    [string]$LogPath = ''
)

$api = 'http://127.0.0.1:8080'

function Log([string]$message) {
    $line = '[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $message
    if ($LogPath) {
        Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
    }
}

try {
    if ($Action -eq 'switch' -or $Action -eq 'reload') {
        $verb = $(if ($Action -eq 'reload') { 'reload' } else { 'switch' })
        Log "$verb -> $Model"
        $body = @{ model = $Model }
        # reload = force: router 即使该模型已是 current 也停掉重起（应用改过的 profile）
        if ($Action -eq 'reload') { $body['force'] = $true }
        $body = $body | ConvertTo-Json -Compress
        $r = Invoke-RestMethod -Method Post -Uri "$api/router/switch" `
            -ContentType 'application/json' -Body $body -TimeoutSec 420
        $m = $r.model
        if (-not $m) { $m = $r.target }
        Log ('result: ok={0} model={1} detail={2}' -f $r.ok, $m, $r.detail)
    }
    else {
        Log 'unload'
        $r = Invoke-RestMethod -Method Post -Uri "$api/router/unload" `
            -ContentType 'application/json' -Body '{}' -TimeoutSec 180
        Log ('result: ok={0} stopped={1}' -f $r.ok, $r.stopped)
    }
}
catch {
    $detail = $_.Exception.Message
    if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $detail = $_.ErrorDetails.Message }
    Log "FAILED: $detail"
}
