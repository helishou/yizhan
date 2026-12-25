# Strata 托盘的后台更新检查器：查 Strata 签名 feed + Basalt 的 GitHub release。
# 由托盘以隐藏子进程启动，结果写到 -OutFile（JSON）。它自己永不弹窗、不更新任何东西。
param(
    [Parameter(Mandatory = $true)][string]$OutFile,
    [string]$StrataCmd   = 'D:\Strata\terminal\current\bin\strata.cmd',
    [string]$BasaltScript = 'D:\Basalt\update-basalt.ps1'
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'
$Pwsh = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

function ConvertTo-VersionText($value) {
    if ($null -eq $value) { return $null }
    if ($value -is [string]) { return $value }
    if ($value.PSObject.Properties['version']) { return [string]$value.version }
    return [string]$value
}

# 用 ProcessStartInfo 拿回 UTF-8 输出，并带超时（GitHub 在这里时不时 30-60 秒才回）。
function Invoke-Captured {
    param(
        [string]$FileName,
        [string]$Arguments,
        [int]$TimeoutMs = 90000
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FileName
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $proc = [System.Diagnostics.Process]::Start($psi)
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    if (-not $proc.WaitForExit($TimeoutMs)) {
        try { $proc.Kill() } catch { }
        return @{ ok = $false; timeout = $true; exit = -1; out = ''; err = ('timeout after {0}s' -f [int]($TimeoutMs / 1000)) }
    }
    return @{ ok = $true; timeout = $false; exit = $proc.ExitCode; out = $outTask.Result; err = $errTask.Result }
}

# ---------------------------------------------------------------- Strata
$strata = [ordered]@{
    ok = $false; available = $false; summary = ''; versions = @(); error = $null
    engine = $null; control = $null; shapes = @()
}
try {
    if (-not (Test-Path -LiteralPath $StrataCmd)) { throw "找不到 $StrataCmd" }
    $r = Invoke-Captured -FileName $env:ComSpec -TimeoutMs 120000 `
        -Arguments ('/d /c ""{0}" update --check --output json"' -f $StrataCmd)
    $raw = [string]$r.out
    $json = $null
    try { $json = $raw | ConvertFrom-Json } catch {
        $m = [regex]::Match($raw, '(?s)\{.*\}')
        if ($m.Success) { try { $json = $m.Value | ConvertFrom-Json } catch { } }
    }
    if ($null -eq $json) {
        $detail = (@($r.err, $raw) | Where-Object { $_ -and ([string]$_).Trim() } | ForEach-Object { ([string]$_).Trim() }) -join ' '
        if ($detail.Length -gt 400) { $detail = $detail.Substring(0, 400) }
        throw $(if ($detail) { $detail } else { 'strata update --check 没有返回 JSON' })
    }
    $engine   = $json.engine
    $control  = $json.control
    $dsv41    = $null
    if ($json.PSObject.Properties['dsv41']) { $dsv41 = $json.dsv41 }

    $versions = @()
    $sentences = @()
    if ($engine -and ([string]$engine.status -in @('available', 'install'))) {
        $have = ConvertTo-VersionText $engine.installed
        $want = ConvertTo-VersionText $engine.offered
        if (-not $have) { $have = '未安装' }
        $versions += ('engine {0}->{1}' -f $have, $want)
        $sentences += ('引擎 {0} → {1}' -f $have, $want)
    }
    if ($dsv41 -and ([string]$dsv41.status -eq 'available')) {
        $versions += ('dsv41 {0}->{1}' -f $dsv41.installed, $dsv41.offered)
        $sentences += ('DeepSeek 引擎 {0} → {1}' -f $dsv41.installed, $dsv41.offered)
    }
    if ($control -and ([string]$control.status -eq 'available')) {
        $versions += ('control {0}->{1}' -f $control.installed, $control.offered)
        $sentences += ('控制层 {0} → {1}' -f $control.installed, $control.offered)
    }
    # 形状引擎（q4_lite 之类）各自一条；status 为 install 表示本地还没装过。
    $shapes = @()
    foreach ($sh in @($json.shape_engines)) {
        if (-not $sh) { continue }
        $name = [string]$sh.title
        if (-not $name) { $name = [string]$sh.shape }
        $have = ConvertTo-VersionText $sh.installed
        $want = ConvertTo-VersionText $sh.offered
        $shapes += [ordered]@{ name = $name; installed = $have; offered = $want; status = [string]$sh.status }
        if ([string]$sh.status -in @('available', 'install')) {
            $versions += ('shape {0} {1}->{2}' -f $name, $(if ($have) { $have } else { '未安装' }), $want)
            $sentences += ('形状 {0} {1} → {2}' -f $name, $(if ($have) { $have } else { '未安装' }), $want)
        }
    }

    $strata.ok = [bool]$json.ok
    $strata.available = ($versions.Count -gt 0)
    $strata.versions = $versions
    $strata.summary = ($sentences -join '；')
    $strata.shapes = $shapes
    $strata.engine = @{
        installed = (ConvertTo-VersionText $engine.installed)
        offered   = (ConvertTo-VersionText $engine.offered)
        status    = $(if ($engine) { [string]$engine.status } else { $null })
    }
    if ($control) {
        $strata.control = @{
            installed = [string]$control.installed
            offered   = [string]$control.offered
            status    = [string]$control.status
        }
    }
    if (-not $strata.ok) {
        $msg = 'Strata 检查失败'
        if ($json.error -and $json.error.message) { $msg = [string]$json.error.message }
        $strata.error = $msg
    }
} catch {
    $strata.ok = $false
    $strata.error = $_.Exception.Message
}

# ---------------------------------------------------------------- Basalt
$basalt = [ordered]@{
    ok = $false; available = $false; current = $null; latest = $null; summary = ''; error = $null
}

function ConvertTo-BasaltTag([string]$text) {
    if (-not $text) { return $null }
    $m = [regex]::Match($text, '(?i)v?(\d+\.\d+\.\d+)')
    if ($m.Success) { return ('v' + $m.Groups[1].Value) }
    return $null
}

# 真正在跑的 basalt.exe 所在版本目录最可信。更新失败回滚时，磁盘上会留着一个
# 更高版本的坏目录；只看目录名会把“正在跑旧版”误报成“已是最新”。
function Get-BasaltRunningVersion {
    try {
        $proc = Get-Process -Name basalt -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $proc -or -not $proc.Path) { return $null }
        $verDir = Split-Path -Parent (Split-Path -Parent $proc.Path)
        $leaf = Split-Path $verDir -Leaf
        if ($leaf -match '(?i)^basalt-(v\d+\.\d+\.\d+)-windows-x64$') { return $Matches[1].ToLower() }
    } catch { }
    return $null
}

# 没在跑时，看最新那个 basalt-vX.Y.Z-windows-x64 目录（basalt-start.ps1 也挑它）。
function Get-BasaltCurrentVersion {
    $running = Get-BasaltRunningVersion
    if ($running) { return $running }
    $best = $null; $bestVer = $null
    foreach ($d in @(Get-ChildItem -LiteralPath 'D:\Basalt' -Directory -Filter 'basalt-v*-windows-x64' -ErrorAction SilentlyContinue)) {
        if (-not (Test-Path -LiteralPath (Join-Path $d.FullName 'bin\basalt.exe'))) { continue }
        if ($d.Name -match '^basalt-(v\d+\.\d+\.\d+)-windows-x64$') {
            $tag = $matches[1]
            $ver = [version]$tag.TrimStart('v')
            if (-not $bestVer -or $ver -gt $bestVer) { $bestVer = $ver; $best = $tag }
        }
    }
    return $best
}

# releases/latest 的 302 跳转不需要 GitHub API 配额，限流时仍能知道最新 tag。
function Get-BasaltLatestTag {
    $req = [System.Net.HttpWebRequest]::Create('https://github.com/jesdga95/basalt/releases/latest')
    $req.AllowAutoRedirect = $false
    $req.Method = 'Head'
    $req.UserAgent = 'strata-tray-update-check'
    $req.Timeout = 30000
    try { $resp = $req.GetResponse() } catch [System.Net.WebException] { $resp = $_.Exception.Response }
    if (-not $resp) { return $null }
    try {
        $code = [int]$resp.StatusCode
        if ($code -lt 300 -or $code -ge 400) { return $null }
        $loc = [string]$resp.Headers['Location']
        $m = [regex]::Match($loc, '/releases/tag/([^/?#]+)')
        if ($m.Success) { return $m.Groups[1].Value }
        return $null
    } finally { try { $resp.Close() } catch { } }
}

function Get-BasaltErrorText([string]$text) {
    $m = [regex]::Match($text, '"message"\s*:\s*"([^"]+)"')
    if ($m.Success) {
        $msg = $m.Groups[1].Value
        if ($msg -match 'rate limit') { return 'GitHub API 限流（稍后自动重试）' }
        return $msg
    }
    $lines = @($text -split "`n" | ForEach-Object { $_.Trim() } |
        Where-Object { $_ -and $_ -notmatch '^\+' -and $_ -notmatch '^(At |所在位置|CategoryInfo|FullyQualifiedErrorId)' })
    if ($lines.Count) {
        $last = $lines[$lines.Count - 1]
        if ($last.Length -gt 300) { $last = $last.Substring(0, 300) }
        return $last
    }
    return 'update-basalt.ps1 执行失败'
}

$basaltText = ''
try {
    if (-not (Test-Path -LiteralPath $BasaltScript)) { throw "找不到 $BasaltScript" }
    $r = Invoke-Captured -FileName $Pwsh -TimeoutMs 90000 `
        -Arguments ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -Check' -f $BasaltScript)
    $basaltText = (@($r.out, $r.err) | ForEach-Object { [string]$_ }) -join "`n"

    $m = [regex]::Match($basaltText, 'CHECK:\s*update available:\s*(\S+)\s*->\s*(\S+)')
    $cur = [regex]::Match($basaltText, 'current ver\s*:\s*(\S+)')
    $tag = [regex]::Match($basaltText, 'latest tag\s*:\s*(\S+)')
    $running = Get-BasaltRunningVersion
    $latest = $(if ($tag.Success) { ConvertTo-BasaltTag $tag.Groups[1].Value } else { $null })
    if ($running) { $basalt.current = $running }
    elseif ($cur.Success) { $basalt.current = ConvertTo-BasaltTag $cur.Groups[1].Value }
    if ($m.Success) {
        $basalt.ok = $true
        $basalt.available = $true
        if (-not $basalt.current) { $basalt.current = ConvertTo-BasaltTag $m.Groups[1].Value }
        $basalt.latest = $(if ($latest) { $latest } else { ConvertTo-BasaltTag $m.Groups[2].Value })
        $basalt.summary = ('{0} → {1}' -f $basalt.current, $basalt.latest)
    } elseif ($basaltText -match 'CHECK:\s*already on latest') {
        $basalt.ok = $true
        $basalt.latest = $(if ($latest) { $latest } else { $basalt.current })
        # update-basalt 是按目录名判断的；如果真正在跑的是旧版本（上次更新失败回滚），
        # 这里必须继续报“有更新”，别被那个没跑起来的坏目录骗过去。
        $basalt.available = [bool]($basalt.current -and $basalt.latest -and ($basalt.current -ne $basalt.latest))
        $basalt.summary = $(if ($basalt.available) { '{0} → {1}' -f $basalt.current, $basalt.latest } else { '{0} 已是最新' -f $basalt.current })
    } else {
        throw ('update-basalt.ps1 没有给出可识别的结果（exit {0}）' -f $r.exit)
    }
} catch {
    $why = $_.Exception.Message
    $detailed = Get-BasaltErrorText $basaltText
    if ($detailed -and $detailed -ne 'update-basalt.ps1 执行失败') { $why = $detailed }
    # API 限流 / 网络抖动时退到 302 跳转 + 本地目录名，至少还能知道有没有新版本。
    $latest = $null
    try { $latest = ConvertTo-BasaltTag (Get-BasaltLatestTag) } catch { }
    $current = Get-BasaltCurrentVersion
    if ($latest -and $current) {
        $basalt.ok = $true
        $basalt.available = ((ConvertTo-BasaltTag $current) -ne (ConvertTo-BasaltTag $latest))
        $basalt.current = $current
        $basalt.latest = $latest
        $basalt.summary = $(if ($basalt.available) { '{0} → {1}' -f $current, $latest } else { '{0} 已是最新' -f $current })
        $basalt.error = $null
    } else {
        $basalt.ok = $false
        $basalt.error = $why
    }
}

# ---------------------------------------------------------------- 写结果
# ---------------------------------------------------------------- Release notes
# 签名 feed 不带更新说明（app.notes 为空、control/engine 无 notes），更新内容取
# GitHub Release 正文。抓不到就降级成只给发布页链接，绝不影响版本检查主结果。
function ConvertFrom-ReleaseMarkdown {
    param([string]$Text, [int]$MaxChars = 1800)
    if (-not $Text) { return '' }
    $t = $Text -replace "`r`n", "`n"
    $t = [regex]::Replace($t, '(?m)^\s*```[^\n]*\n?', '')
    $t = [regex]::Replace($t, '!\[([^\]]*)\]\([^)]*\)', '$1')
    $t = [regex]::Replace($t, '\[([^\]]+)\]\([^)]*\)', '$1')
    $t = [regex]::Replace($t, '<[^>]+>', '')
    $t = [regex]::Replace($t, '(?m)^\s{0,3}#{1,6}\s*', '')
    $t = $t -replace '\*\*([^*]+)\*\*', '$1'
    $t = $t -replace '__([^_]+)__', '$1'
    $t = $t -replace '(?<!\*)\*([^*\n]+)\*(?!\*)', '$1'
    $t = $t -replace '`([^`]+)`', '$1'
    $t = [regex]::Replace($t, '(?m)^\s*[-*+]\s+', [char]0x00B7 + ' ')
    $t = [regex]::Replace($t, '[ \t]+\n', "`n")
    $t = [regex]::Replace($t, '\n{3,}', "`n`n")
    $t = $t.Trim()
    if ($t.Length -gt $MaxChars) {
        $cut = $t.LastIndexOf("`n", $MaxChars)
        if ($cut -lt [int]($MaxChars * 0.6)) { $cut = $MaxChars }
        $t = $t.Substring(0, $cut).TrimEnd() + ' ...'
    }
    return $t
}

function Get-GitHubReleaseInfo {
    param([string]$Repo)
    $info = [ordered]@{ notes = ''; url = ('https://github.com/' + $Repo + '/releases/latest'); tag = $null; ok = $false }
    try {
        $req = [System.Net.HttpWebRequest]::Create('https://api.github.com/repos/' + $Repo + '/releases/latest')
        $req.Method = 'GET'
        $req.UserAgent = 'strata-tray-update-check'
        $req.Accept = 'application/vnd.github+json'
        $req.Timeout = 25000
        $req.ReadWriteTimeout = 25000
        try { $resp = $req.GetResponse() } catch [System.Net.WebException] { $resp = $_.Exception.Response }
        if (-not $resp) { return $info }
        $code = 0
        try { $code = [int]$resp.StatusCode } catch { $code = 0 }
        if ($code -lt 200 -or $code -ge 300) { try { $resp.Close() } catch { } ; return $info }
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $raw = $sr.ReadToEnd()
        $sr.Close()
        $resp.Close()
        $j = $raw | ConvertFrom-Json
        if (-not $j) { return $info }
        if ($j.html_url) { $info.url = [string]$j.html_url }
        if ($j.tag_name) { $info.tag = [string]$j.tag_name }
        if ($j.body) { $info.notes = (ConvertFrom-ReleaseMarkdown ([string]$j.body) 1800) }
        $info.ok = $true
    } catch { }
    return $info
}

# 填充更新说明：仅在该产品检查成功时；任何失败都留空 notes + 发布页链接，不阻断检查。
try {
    if ($strata -and $strata.ok) {
        $ri = Get-GitHubReleaseInfo 'Niko1221/Strata'
        $strata['notes'] = [string]$ri.notes
        $strata['notes_url'] = [string]$ri.url
        $strata['notes_tag'] = [string]$ri.tag
    }
} catch { }
try {
    if ($basalt -and $basalt.ok) {
        $ri = Get-GitHubReleaseInfo 'jesdga95/basalt'
        $basalt['notes'] = [string]$ri.notes
        $basalt['notes_url'] = [string]$ri.url
        $basalt['notes_tag'] = [string]$ri.tag
    }
} catch { }

$result = [ordered]@{
    checked_at = (Get-Date).ToString('o')
    strata     = $strata
    basalt     = $basalt
}
$tmp = $OutFile + '.tmp'
try {
    $json = $result | ConvertTo-Json -Depth 8
    [IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $OutFile -Force
} catch {
    try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch { }
    exit 1
}
exit 0
