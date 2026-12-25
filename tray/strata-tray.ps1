# Strata 托盘控制器：状态显示 + 聊天/画布模式切换 + GPU 详情
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# Win32：把托盘右键菜单强制置顶，避免被开始菜单盖住
Add-Type -ReferencedAssemblies 'System.Windows.Forms','System.Drawing' -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Windows.Forms;
public class StrataTopMost {
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);
    public static readonly IntPtr HWND_TOPMOST = new IntPtr(-1);
    public const uint SWP_NOMOVE = 0x0002;
    public const uint SWP_NOSIZE = 0x0001;
    public const uint SWP_NOACTIVATE = 0x0010;
}
// 更新提示窗：无边框、置顶、但不抢焦点（WS_EX_NOACTIVATE），像个通知卡片。
public class StrataNotifyForm : Form {
    protected override bool ShowWithoutActivation { get { return true; } }
    protected override CreateParams CreateParams {
        get { CreateParams cp = base.CreateParams; cp.ExStyle |= 0x08000000; return cp; }
    }
}

        // === Strata modern context-menu renderer: dark/light palettes, rounded hover, clean separators/checks ===
        public class StrataMenuPalette {
            public System.Drawing.Color Bg, Hover, Fore, Muted, Sep, Border, Accent, Check, Arrow;
            public static StrataMenuPalette Dark() {
                var p = new StrataMenuPalette();
                p.Bg = System.Drawing.Color.FromArgb(35, 35, 35);
                p.Hover = System.Drawing.Color.FromArgb(58, 58, 58);
                p.Fore = System.Drawing.Color.FromArgb(242, 242, 242);
                p.Muted = System.Drawing.Color.FromArgb(150, 150, 150);
                p.Sep = System.Drawing.Color.FromArgb(66, 66, 66);
                p.Border = System.Drawing.Color.FromArgb(63, 63, 63);
                p.Accent = System.Drawing.Color.FromArgb(59, 130, 246);
                p.Check = System.Drawing.Color.FromArgb(158, 203, 255);
                p.Arrow = System.Drawing.Color.FromArgb(207, 207, 207);
                return p;
            }
            public static StrataMenuPalette Light() {
                var p = new StrataMenuPalette();
                p.Bg = System.Drawing.Color.FromArgb(255, 255, 255);
                p.Hover = System.Drawing.Color.FromArgb(232, 240, 252);
                p.Fore = System.Drawing.Color.FromArgb(31, 31, 31);
                p.Muted = System.Drawing.Color.FromArgb(120, 120, 120);
                p.Sep = System.Drawing.Color.FromArgb(230, 230, 230);
                p.Border = System.Drawing.Color.FromArgb(212, 212, 212);
                p.Accent = System.Drawing.Color.FromArgb(37, 99, 235);
                p.Check = System.Drawing.Color.FromArgb(37, 99, 235);
                p.Arrow = System.Drawing.Color.FromArgb(90, 90, 90);
                return p;
            }
        }

        public class StrataMenuRenderer : System.Windows.Forms.ToolStripProfessionalRenderer {
            readonly StrataMenuPalette P;
            public StrataMenuRenderer(StrataMenuPalette pal) : base() { P = pal; }

            static System.Drawing.Drawing2D.GraphicsPath RoundRect(System.Drawing.Rectangle r, int rad) {
                var path = new System.Drawing.Drawing2D.GraphicsPath();
                int d = rad * 2;
                if (d > r.Width) d = r.Width;
                if (d > r.Height) d = r.Height;
                path.AddArc(r.X, r.Y, d, d, 180, 90);
                path.AddArc(r.Right - d, r.Y, d, d, 270, 90);
                path.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
                path.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
                path.CloseFigure();
                return path;
            }

            protected override void OnRenderToolStripBackground(System.Windows.Forms.ToolStripRenderEventArgs e) {
                var g = e.Graphics;
                using (var b = new System.Drawing.SolidBrush(P.Bg))
                    g.FillRectangle(b, e.AffectedBounds);
            }

            protected override void OnRenderToolStripBorder(System.Windows.Forms.ToolStripRenderEventArgs e) {
                var g = e.Graphics;
                var r = e.ToolStrip.ClientRectangle;
                if (r.Width <= 2 || r.Height <= 2) return;
                using (var pen = new System.Drawing.Pen(P.Border, 1))
                    g.DrawRectangle(pen, 0, 0, r.Width - 1, r.Height - 1);
            }

            protected override void OnRenderMenuItemBackground(System.Windows.Forms.ToolStripItemRenderEventArgs e) {
                var item = e.Item as System.Windows.Forms.ToolStripMenuItem;
                var g = e.Graphics;
                if (item == null) { base.OnRenderMenuItemBackground(e); return; }
                bool hot = item.Selected || item.Pressed || (item.HasDropDownItems && item.DropDown.Visible);
                if (hot && item.Enabled) {
                    var rr = new System.Drawing.Rectangle(4, 0, item.Width - 8, item.Height);
                    if (rr.Width > 4 && rr.Height > 4) {
                        g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
                        using (var path = RoundRect(rr, 6))
                        using (var b = new System.Drawing.SolidBrush(P.Hover))
                            g.FillPath(b, path);
                    }
                }
            }

            protected override void OnRenderItemText(System.Windows.Forms.ToolStripItemTextRenderEventArgs e) {
                if (e.Item != null) e.TextColor = e.Item.Enabled ? P.Fore : P.Muted;
                base.OnRenderItemText(e);
            }

            protected override void OnRenderSeparator(System.Windows.Forms.ToolStripSeparatorRenderEventArgs e) {
                var g = e.Graphics;
                int y = e.Item.Height / 2;
                using (var pen = new System.Drawing.Pen(P.Sep, 1))
                    g.DrawLine(pen, 10, y, e.Item.Width - 10, y);
            }

            protected override void OnRenderImageMargin(System.Windows.Forms.ToolStripRenderEventArgs e) { }

            protected override void OnRenderArrow(System.Windows.Forms.ToolStripArrowRenderEventArgs e) {
                e.ArrowColor = P.Arrow;
                base.OnRenderArrow(e);
            }

            protected override void OnRenderItemCheck(System.Windows.Forms.ToolStripItemImageRenderEventArgs e) {
                var g = e.Graphics;
                g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
                var r = e.ImageRectangle;
                if (r.Width < 10) r = new System.Drawing.Rectangle(7, e.Item.Height / 2 - 7, 14, 14);
                int x = r.X + 1, y = r.Y + 1;
                using (var pen = new System.Drawing.Pen(P.Check, 2f)) {
                    g.DrawLines(pen, new System.Drawing.Point[] {
                        new System.Drawing.Point(x + 2, y + 6),
                        new System.Drawing.Point(x + 5, y + 9),
                        new System.Drawing.Point(x + 11, y + 2)
                    });
                }
            }
        }

        public static class StrataMenuTheme {
            public static readonly System.Drawing.Font MenuFont = new System.Drawing.Font("Microsoft YaHei UI", 9.0f);

            public static void Apply(System.Windows.Forms.ContextMenuStrip menu, bool light) {
                if (menu == null) return;
                var pal = light ? StrataMenuPalette.Light() : StrataMenuPalette.Dark();
                var renderer = new StrataMenuRenderer(pal);
                StyleStrip(menu, renderer, pal);
            }

            static void StyleStrip(System.Windows.Forms.ToolStrip strip, StrataMenuRenderer r, StrataMenuPalette pal) {
                strip.Renderer = r;
                strip.BackColor = pal.Bg;
                strip.ForeColor = pal.Fore;
                strip.Font = MenuFont;
                strip.Padding = new System.Windows.Forms.Padding(4, 3, 4, 3);
                foreach (System.Windows.Forms.ToolStripItem it in strip.Items) StyleItem(it, r, pal);
            }

            static void StyleItem(System.Windows.Forms.ToolStripItem it, StrataMenuRenderer r, StrataMenuPalette pal) {
                it.BackColor = pal.Bg;
                var sep = it as System.Windows.Forms.ToolStripSeparator;
                if (sep != null) {
                    it.ForeColor = pal.Muted;
                    it.Padding = new System.Windows.Forms.Padding(0, 1, 0, 1);
                    it.Margin = new System.Windows.Forms.Padding(4, 1, 4, 1);
                    return;
                }
                it.ForeColor = it.Enabled ? pal.Fore : pal.Muted;
                it.Padding = new System.Windows.Forms.Padding(10, 3, 10, 3);
                var mi = it as System.Windows.Forms.ToolStripMenuItem;
                if (mi != null && mi.HasDropDownItems) {
                    var dd = mi.DropDown;
                    dd.Renderer = r;
                    dd.BackColor = pal.Bg;
                    dd.ForeColor = pal.Fore;
                    dd.Font = MenuFont;
                    dd.Padding = new System.Windows.Forms.Padding(4, 3, 4, 3);
                    foreach (System.Windows.Forms.ToolStripItem sub in dd.Items) StyleItem(sub, r, pal);
                }
            }
        }

'@

# 单实例
$mutex = New-Object System.Threading.Mutex($false, 'Local\StrataTrayHermes')
if (-not $mutex.WaitOne(0)) { exit 0 }

$api     = 'http://127.0.0.1:8080'
$trayDir = 'C:\Users\wxy\Strata\tray'
$runVbs  = Join-Path $trayDir 'strata-tray.vbs'
$runKey  = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$callPs1 = Join-Path $trayDir 'router-call.ps1'
$actLog  = Join-Path $trayDir 'last-action.log'
$routerLog = 'C:\Users\wxy\Strata\router\router.log'

# 状态探测：HTTP /status、CIM 进程、nvidia-smi、WMI、引擎日志全移到隐藏子进程，
# 结果写 status-cache.json；UI 线程只读这个小文件，右键菜单不再排队等 2 秒超时。
$statusProbeScript = Join-Path $trayDir 'status-probe.ps1'
$statusCacheFile   = Join-Path $trayDir 'status-cache.json'
$script:statusProbeProc = $null

function Start-StatusProbe {
  $p = $script:statusProbeProc
  if ($p) { try { if (-not $p.HasExited) { return } } catch { } }
  try {
    $script:statusProbeProc = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
      '-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden',
      '-File', ('"{0}"' -f $statusProbeScript)
    ) -WindowStyle Hidden -PassThru
    Write-ActionLog 'status probe started'
  } catch { Write-ActionLog ('status probe FAILED to start: {0}' -f $_) }
}

# 更新检查：两个隐藏子进程各查一个产品，结果落到 JSON，5 秒的 UI 计时器只读小文件。
$updateCheckScript = Join-Path $trayDir 'update-check.ps1'
$updateRunScript   = Join-Path $trayDir 'update-run.ps1'
$updateCheckOut    = Join-Path $trayDir 'update-check.json'
$updateStateFile   = Join-Path $trayDir 'update-state.json'
$updateRunMarker   = Join-Path $trayDir 'update-last-run.json'
$UPDATE_INTERVAL_HOURS = 6
$script:updateState = $null          # 最近一次检查结果（读 update-state.json / update-check.json）
$script:updateNotified = ''          # 已经提示过的更新签名，避免同一个版本反复弹提示
$script:updatePending = @{ strata = $false; basalt = $false }
$script:updateCheckProc = $null      # 正在运行的检查进程
$script:updateCheckStarted = $null
$script:updateManualCheck = $false
$script:updateRunSeen = [datetime]'2000-01-01'
$script:updateRunStarted = $null
$script:updateRecheckPending = $false   # 更新窗口刚结束，必须再查一次（哪怕此刻已有检查在跑）
$script:updateRunFinishedAt = $null     # 更新结束时间；早于它发出的检查结果不可信
$script:updatePrompt = $null          # 右下角更新提示卡片（不依赖系统通知，Win11 里 PowerShell 的气泡常被静音）
$script:updatePromptTimer = $null
$script:tipCard = $null               # 更新相关的一次性反馈卡片（正在检查 / 已是最新 / 失败）
$script:tipTimer = $null
$script:updateStartupCheck = $true    # 启动时是否补一次检查（结果太旧或有失败时）

# 进程身份：监督进程用「PID 文件里的进程还在」+ 心跳两条判据，避免把
# 已经在跑但定时器还没跑起来的托盘当成死了、反复重启。
try { [IO.File]::WriteAllText((Join-Path $trayDir 'tray-pid.txt'), "$PID") } catch { }

# 可选模型（id = router /status 里 models 的 key）。模型按引擎分组显示：
# Basalt 是独立常驻服务（Muse :8082、Qwen4 :8098），Strata 由 router 用 launch profile 拉起（:8099）。
# 切引擎时 router 负责让另一台（或其它 Basalt 实例）释放显存，托盘只发目标。
$ENGINE_LABEL = [ordered]@{
  'basalt' = 'Basalt'
  'strata' = 'Strata'
}
$MODELS = [ordered]@{
  'qwen4-35b-a3b-nvfp4' = 'Qwen4-35B-A3B NVFP4'
  'muse-uncensored' = 'Muse Glimmer 1.5 30B Uncensored NVFP4'
  'muse-glimmer-q4-sakura' = 'Muse Glimmer 30B Coder393 Sakura Uncensored Q4'
  'qwen3.8-flash-next-gyro-gyro-m' = 'Gyro-M 256K'
}
$MODEL_ENGINE = @{
  'qwen4-35b-a3b-nvfp4' = 'basalt'
  'muse-uncensored' = 'basalt'
  'muse-glimmer-q4-sakura' = 'strata'
  'qwen3.8-flash-next-gyro-gyro-m' = 'strata'
}
$DEFAULT_MODEL = 'qwen4-35b-a3b-nvfp4'
# SWITCH_MODEL_TAG_v1
$modelFile = Join-Path $trayDir 'selected-model.json'
$script:startAt = $null
$script:switchTarget = $null   # 正在等待载入的目标模型；到达或超时后清空
$script:tick = 0
$script:gpuText = $null        # 重探测缓存（每 3 轮刷新一次）
$script:memText = $null

function Read-SelectedModel {
  try {
    if (Test-Path $modelFile) {
      $saved = (Get-Content -LiteralPath $modelFile -Raw -Encoding UTF8 | ConvertFrom-Json).model
      if ($MODELS.Contains($saved)) { return $saved }
    }
  } catch { }
  return $DEFAULT_MODEL
}

function Get-ModelLabel([string]$id) {
  if ($id -and $MODELS.Contains($id)) {
    $eng = $MODEL_ENGINE[$id]
    if ($eng -and $ENGINE_LABEL.Contains($eng)) { return ('{0} · {1}' -f $ENGINE_LABEL[$eng], $MODELS[$id]) }
    return $MODELS[$id]
  }
  if ($id) { return $id }
  return '模型'
}

# router /status 的 models 是模型的唯一清单（router 自己从 launch/*.json 发现）：
# 托盘不再只靠硬编码模型表——清单变了就重建引擎/模型菜单，新 profile 丢进 launch/ 就会出现。
function Update-ModelTableFromStatus($js) {
  try {
    if (-not $js -or -not $js.models) { return $false }
    $newM = [ordered]@{}
    $newE = @{}
    foreach ($p in $js.models.PSObject.Properties) {
      $newM[$p.Name] = $(if ($p.Value.label) { [string]$p.Value.label } else { $p.Name })
      $newE[$p.Name] = [string]$p.Value.engine
    }
    if ($newM.Count -eq 0) { return $false }
    $same = ($newM.Count -eq $MODELS.Count)
    if ($same) {
      foreach ($k in $newM.Keys) {
        if (-not $MODELS.Contains($k) -or [string]$MODELS[$k] -ne [string]$newM[$k] -or [string]$MODEL_ENGINE[$k] -ne [string]$newE[$k]) { $same = $false; break }
      }
    }
    if ($same) { return $false }
    $script:MODELS = $newM
    $script:MODEL_ENGINE = $newE
    Write-ActionLog ('model table updated: {0}' -f (@($newM.Keys) -join ', '))
    return $true
  } catch { Write-ActionLog ('model table update FAILED: {0}' -f $_); return $false }
}

function Rebuild-ModelMenu {
  try {
    foreach ($ei in @($script:engineMenuItems.Values)) {
      try { $menu.Items.Remove($ei); $ei.Dispose() } catch { }
    }
    $script:engineMenuItems = @{}
    $script:modelMenuItems = @{}
    $idx = $menu.Items.IndexOf($script:modelMenuSep)
    if ($idx -lt 0) { $idx = $menu.Items.Count }
    foreach ($eng in $ENGINE_LABEL.Keys) {
      $engModels = @($MODELS.Keys | Where-Object { $MODEL_ENGINE[$_] -eq $eng })
      if ($engModels.Count -eq 0) { continue }
      $engItem = New-Object System.Windows.Forms.ToolStripMenuItem($ENGINE_LABEL[$eng])
      $menu.Items.Insert($idx, $engItem)
      $engItem.Tag = $engModels[0]
      $script:engineMenuItems[$eng] = $engItem
      $idx++
      foreach ($mid in $engModels) { Add-ModelMenuItem $engItem $mid $MODELS[$mid] }
    }
  } catch { Write-ActionLog ('rebuild model menu FAILED: {0}' -f $_) }
}

# 重新载入：即使该模型已是 current 也让 router 停掉引擎、按当前 profile 重新拉起（应用改过的配置）
function Invoke-ForceReload {
  $id = $script:modelId
  $js = Get-StatusJson
  if (-not (Test-RouterUp $js)) {
    $ni.ShowBalloonTip(4000, '重新载入', 'router 不在线，没法重新载入', 'Warning'); return
  }
  $lease = Get-LeaseText $js
  if ($lease) {
    $ni.ShowBalloonTip(6000, '重新载入', "现在不能重载：GPU 正租给 $lease。", 'Warning'); return
  }
  Write-ActionLog ('reload -> {0}' -f (Get-ModelLabel $id))
  $script:startAt = Get-Date
  $script:switchTarget = $id
  Invoke-RouterAction 'reload'
  $ni.ShowBalloonTip(6000, '重新载入', ('已请求重新载入 {0}（应用新配置，约 50 秒）' -f (Get-ModelLabel $id)), 'Info')
}

# 切换模型：写 selected-model.json，并立即让 router 切过去（现在有卡占用时由 router 排队）
function Set-SelectedModel([string]$id) {
  if (-not $MODELS.Contains($id)) { return }
  # 已经在载入这个目标且未超时（5 分钟）：不重复发请求，只提示
  if ($script:switchTarget -eq $id -and $script:startAt -and ((Get-Date) - $script:startAt).TotalSeconds -lt 300) {
    $ni.ShowBalloonTip(4000, '切换模型', ('{0} 正在载入中，请稍候' -f (Get-ModelLabel $id)), 'Info')
    return
  }
  try { [System.IO.File]::WriteAllText($modelFile, ('{"model":"' + $id + '"}'), (New-Object System.Text.UTF8Encoding($false))) } catch { }
  $script:modelId = $id
  Write-ActionLog ('model selected: {0}' -f (Get-ModelLabel $id))
  $js = Get-StatusJson
  if (Test-RouterUp $js) {
    $script:startAt = Get-Date
    $script:switchTarget = $id
    Invoke-RouterAction 'switch'
    $ni.ShowBalloonTip(6000, '切换模型', ('已请求载入 {0}（约 50 秒，完成后弹提示）' -f (Get-ModelLabel $id)), 'Info')
  } else {
    $script:switchTarget = $null
    $ni.ShowBalloonTip(6000, '切换模型', ('已选 {0}，下次载入时生效' -f (Get-ModelLabel $id)), 'Info')
  }
  # 刷新菜单勾选状态
  foreach ($it in $script:modelMenuItems.Keys) { $script:modelMenuItems[$it].Checked = ($it -eq $script:modelId) }
  $menu.Refresh()
}

$script:modelMenuItems = @{}

$script:modelId = Read-SelectedModel

# 只读后台探测写的小快照，绝不在 UI 线程发 HTTP（router 卡住时 /status 要 2+ 秒）。
# 快照超过 90 秒视为过期，宁可显示 router 不在线，也不拿陈旧状态误判。
function Read-StatusCache {
  try {
    $fi = Get-Item -LiteralPath $statusCacheFile -ErrorAction Stop
    if (((Get-Date) - $fi.LastWriteTime).TotalSeconds -gt 90) { return $null }
    return (Get-Content -LiteralPath $statusCacheFile -Raw -Encoding UTF8 | ConvertFrom-Json)
  } catch { return $null }
}

# /status 由后台探测取一次，lease/inflight/switches 都从这份快照读。
function Get-StatusJson {
  try {
    $s = Read-StatusCache
    if ($s -and $s.statusRaw) { return ($s.statusRaw | ConvertFrom-Json) }
  } catch { }
  return $null
}

# 以 router /status 为唯一事实源：current = 正在内部端口服务的模型（Muse :8082 / Qwen4 :8098 / Strata :8099），models.<id>.n_ctx 给上下文。
# 旧版另打一次 /v1/models（每轮多一个 HTTP 请求），且它的 loaded 可能是陈旧值
# （引擎被 idle_unload/OOM 杀掉后仍报 loaded），要靠真实引擎进程兜底。
# $eng 由调用方传入（每轮已查一次 Get-Process），这里不再重复查、不再打 /v1/models。
function Get-StrataStatus($js, $eng) {
  if (-not $js) { return @('stopped', '', '') }
  $cur = $js.current
  if (-not $cur) { return @('idle', '', '') }
  $ctx = ''
  if ($js.models -and $js.models.$cur -and $js.models.$cur.n_ctx) { $ctx = [string]$js.models.$cur.n_ctx }
  if ($eng -and @($eng).Count -gt 0) { return @('running', $cur, $ctx) }
  return @('idle', $cur, $ctx)
}

# 引擎进程由后台探测顺便查好；这里只把 PID 还原成轻量对象，供 .Count / .Id 使用。
function Get-EngineProcs($js) {
  try {
    $s = Read-StatusCache
    if ($s -and $s.engineIds) {
      return @($s.engineIds | ForEach-Object { [pscustomobject]@{ Id = [int]$_ } })
    }
  } catch { }
  return @()
}

# 可达性以后台探测的 /status 结果为准；UI 线程不再补发 HTTP（router 卡住时点击会挂起）。
function Test-RouterUp($js) {
  if ($null -ne $js) { return $true }
  return $false
}

function Get-LeaseText($js) {
  if ($js -and $js.lease -and $js.lease.owner) { return "$($js.lease.owner)（至 $($js.lease.until_at)）" }
  return ''
}

function Write-ActionLog([string]$message) {
  try { Add-Content -LiteralPath $actLog -Value ('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $message) -Encoding UTF8 } catch { }
}

# NotifyIcon.Text is limited to 63 chars by WinForms; longer strings throw
# "cannot bind to parameter Text" every tick (the running-state tooltip is
# easily >70 chars with model label + context + VRAM).
function Set-TrayText([string]$text) {
  if ($null -eq $text) { $text = 'Strata' }
  if ($text.Length -gt 63) { $text = $text.Substring(0, 63) }
  $ni.Text = $text
}

# 载入失败/被抢卡中断时弹提示（router 每次载入把结果写进 /status 的 last_load）
function Note-LoadResult($lastLoad) {
  if (-not $lastLoad) { return }
  $key = '{0}|{1}|{2}' -f $lastLoad.at, $lastLoad.ok, $lastLoad.model
  if ($null -eq $script:lastLoadKey) { $script:lastLoadKey = $key; return }
  if ($key -eq $script:lastLoadKey) { return }
  $script:lastLoadKey = $key
  # GPU 让卡是预期状态，不是载入失败：即便 router 误写了 ok=false 也不弹气泡。
  # 托盘在 idle 分支已经显示"让卡中"，点击时也会提示等释放，无需再报失败。
  if ((-not $lastLoad.ok) -and ([string]$lastLoad.detail -match 'gpu leased to')) {
    Write-ActionLog ('load skipped (gpu leased): {0}' -f $lastLoad.detail)
    return
  }
  if ($lastLoad.ok) {
    $script:lastFail = $null
    Write-ActionLog ('load ok: {0}' -f $lastLoad.model)
  } else {
    $script:lastFail = [string]$lastLoad.detail
    # A finished failure is no longer "loading": clear the pending switch/timer so the
    # menu immediately offers retry instead of spinning until the 5 minute timeout.
    $script:startAt = $null
    $script:switchTarget = $null
    Write-ActionLog ('load failed: {0}' -f $script:lastFail)
    $label = Get-ModelLabel $lastLoad.model
    $ni.ShowBalloonTip(12000, '载入没成功', ('{0}：{1}' -f $label, $script:lastFail), 'Warning')
  }
}

function Invoke-RouterAction([string]$action) {
  if (Test-Path $actLog) { Remove-Item $actLog -Force -ErrorAction SilentlyContinue }
  Start-Process -FilePath 'powershell.exe' -ArgumentList @(
    '-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden',
    '-File', $callPs1, '-Action', $action, '-Model', $script:modelId, '-LogPath', $actLog
  ) -WindowStyle Hidden
}

# ------------------------------------------------------------------ 更新检查
# Strata 读签名 feed 约 8-12 秒、Basalt 查 GitHub 约 2-40 秒，绝不能放在 UI 线程上。
# 所以在隐藏子进程里查，结果写进 update-check.json；托盘每 5 秒顺手看一眼。

function Read-JsonFile([string]$path) {
  try {
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    return (Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json)
  } catch { return $null }
}

function Save-UpdateState {
  if (-not $script:updateState) { return }
  try {
    $data = [ordered]@{
      checked_at = [string]$script:updateState.checked_at
      notified   = [string]$script:updateNotified
      strata     = $script:updateState.strata
      basalt     = $script:updateState.basalt
    }
    $json = $data | ConvertTo-Json -Depth 8
    $tmp = $updateStateFile + '.tmp'
    [IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $updateStateFile -Force
  } catch { }
}

function Get-UpdateSignature($state) {
  if (-not $state) { return '' }
  $parts = @()
  if ($state.strata -and $state.strata.ok -and $state.strata.available) {
    $parts += ('strata:' + (@($state.strata.versions) -join ','))
  }
  if ($state.basalt -and $state.basalt.ok -and $state.basalt.available) {
    $parts += ('basalt:' + [string]$state.basalt.latest)
  }
  return ($parts -join '|')
}

function Update-UpdateMenu {
  $st = $script:updateState
  $script:updatePending = @{ strata = $false; basalt = $false }
  if (-not $st) {
    $updateStrataItem.Text = 'Strata：尚未检查'
    $updateBasaltItem.Text = 'Basalt：尚未检查'
    return
  }

  $s = $st.strata
  if ($s -and $s.ok -and $s.available) {
    $script:updatePending.strata = $true
    $updateStrataItem.Text = ('Strata 有更新：{0}（点击更新）' -f $s.summary)
  } elseif ($s -and -not $s.ok) {
    $updateStrataItem.Text = 'Strata：检查失败（点击重试）'
  } else {
    $e = $(if ($s -and $s.engine -and $s.engine.installed) { [string]$s.engine.installed } else { '—' })
    $c = $(if ($s -and $s.control -and $s.control.installed) { [string]$s.control.installed } else { '—' })
    $updateStrataItem.Text = ('Strata：已是最新（引擎 {0} / 控制层 {1}）' -f $e, $c)
  }

  $b = $st.basalt
  if ($b -and $b.ok -and $b.available) {
    $script:updatePending.basalt = $true
    $updateBasaltItem.Text = ('Basalt 有更新：{0} → {1}（点击更新）' -f $b.current, $b.latest)
  } elseif ($b -and -not $b.ok) {
    $updateBasaltItem.Text = 'Basalt：检查失败（点击重试）'
  } else {
    $v = $(if ($b -and $b.current) { [string]$b.current } else { '—' })
    $updateBasaltItem.Text = ('Basalt：已是最新（{0}）' -f $v)
  }
}

# 更新提示：Win11 里 PowerShell 发出的气泡通知经常被系统静音（通知设置里“Windows PowerShell”
# 被关掉时气泡完全看不到），所以更新提示用自绘的小卡片：右下角浮出、不抢焦点、点“立即更新”即可。
function Close-UpdatePrompt {
  if ($script:updatePromptTimer) {
    try { $script:updatePromptTimer.Stop(); $script:updatePromptTimer.Dispose() } catch { }
    $script:updatePromptTimer = $null
  }
  if ($script:updatePrompt) {
    try { $script:updatePrompt.Close(); $script:updatePrompt.Dispose() } catch { }
    $script:updatePrompt = $null
  }
}

function Show-UpdatePrompt($state) {
  $lines = @()
  if ($script:updatePending.strata) { $lines += ('Strata：{0}' -f $state.strata.summary) }
  if ($script:updatePending.basalt) { $lines += ('Basalt：{0} → {1}' -f $state.basalt.current, $state.basalt.latest) }
  if (-not $lines.Count) { Close-UpdatePrompt; return }

  # 更新说明来自 update-check.ps1 抓的 GitHub Release 正文；抓取失败时只有发布页链接。
  $notesParts = @()
  $linkUrl = $null
  if ($script:updatePending.strata -and $state.strata) {
    $tag = [string]$state.strata.notes_tag
    if ($state.strata.notes) {
      $head = '【Strata' + $(if ($tag) { ' ' + $tag } else { '' }) + '】'
      $notesParts += ($head + "`n" + [string]$state.strata.notes)
    }
    if (-not $linkUrl -and $state.strata.notes_url) { $linkUrl = [string]$state.strata.notes_url }
  }
  if ($script:updatePending.basalt -and $state.basalt) {
    $tag = [string]$state.basalt.notes_tag
    if ($state.basalt.notes) {
      $head = '【Basalt' + $(if ($tag) { ' ' + $tag } else { '' }) + '】'
      $notesParts += ($head + "`n" + [string]$state.basalt.notes)
    }
    if (-not $linkUrl -and $state.basalt.notes_url) { $linkUrl = [string]$state.basalt.notes_url }
  }
  $notesText = ($notesParts -join "`n`n").Trim()
  $hasNotes = [bool]$notesText
  $hasLink  = [bool]$linkUrl

  Close-UpdatePrompt
  try {
    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $w = 430
    if ($hasNotes) { $h = 372 } elseif ($hasLink) { $h = 224 } else { $h = 194 }

    $form = New-Object StrataNotifyForm
    $form.FormBorderStyle = 'None'
    $form.StartPosition = 'Manual'
    $form.ShowInTaskbar = $false
    $form.TopMost = $true
    $form.BackColor = [System.Drawing.Color]::FromArgb(32, 32, 32)
    $form.ForeColor = [System.Drawing.Color]::White
    $form.ClientSize = New-Object System.Drawing.Size($w, $h)
    $form.Location = New-Object System.Drawing.Point(($wa.Right - $w - 18), ($wa.Bottom - $h - 18))

    $accent = New-Object System.Windows.Forms.Panel
    $accent.BackColor = [System.Drawing.Color]::FromArgb(59, 130, 246)
    $accent.SetBounds(0, 0, 5, $h)
    $form.Controls.Add($accent)

    $title = New-Object System.Windows.Forms.Label
    $title.Text = 'Strata 有可用更新'
    $title.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 12, [System.Drawing.FontStyle]::Bold)
    $title.ForeColor = [System.Drawing.Color]::White
    $title.SetBounds(22, 16, ($w - 50), 30)
    $form.Controls.Add($title)

    $body = New-Object System.Windows.Forms.Label
    $body.Text = ($lines -join "`n")
    $body.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5)
    $body.ForeColor = [System.Drawing.Color]::FromArgb(216, 216, 216)
    $body.SetBounds(22, 50, ($w - 44), 40)
    $form.Controls.Add($body)

    $y = 92
    if ($hasNotes) {
      $notesBox = New-Object System.Windows.Forms.TextBox
      $notesBox.Multiline = $true
      $notesBox.ReadOnly = $true
      $notesBox.ScrollBars = 'Vertical'
      $notesBox.BorderStyle = 'None'
      $notesBox.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 24)
      $notesBox.ForeColor = [System.Drawing.Color]::FromArgb(205, 205, 205)
      $notesBox.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
      $notesBox.Text = $notesText
      $notesBox.SetBounds(22, $y, ($w - 44), 158)
      $form.Controls.Add($notesBox)
      $y += 164
    }

    if ($hasLink) {
      $link = New-Object System.Windows.Forms.LinkLabel
      $link.Text = '完整发布说明 ↗'
      $link.LinkColor = [System.Drawing.Color]::FromArgb(96, 165, 250)
      $link.ActiveLinkColor = [System.Drawing.Color]::FromArgb(147, 197, 253)
      $link.VisitedLinkColor = [System.Drawing.Color]::FromArgb(96, 165, 250)
      $link.BackColor = [System.Drawing.Color]::FromArgb(32, 32, 32)
      $link.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
      $link.Cursor = 'Hand'
      $link.Tag = $linkUrl
      $link.SetBounds(22, $y, ($w - 44), 20)
      $link.Add_LinkClicked({ param($s, $e) try { if ($s.Tag) { Start-Process ([string]$s.Tag) } } catch { } })
      $form.Controls.Add($link)
      $y += 24
    }

    if (-not $hasNotes -and -not $hasLink) { $y = 112 }

    $hint = New-Object System.Windows.Forms.Label
    $hint.Text = '更新期间模型会短暂停止，完成后自动恢复。'
    $hint.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $hint.ForeColor = [System.Drawing.Color]::FromArgb(150, 150, 150)
    $hint.SetBounds(22, $y, ($w - 44), 22)
    $form.Controls.Add($hint)

    $go = New-Object System.Windows.Forms.Button
    $go.Text = '立即更新'
    $go.FlatStyle = 'Flat'
    $go.FlatAppearance.BorderSize = 0
    $go.BackColor = [System.Drawing.Color]::FromArgb(59, 130, 246)
    $go.ForeColor = [System.Drawing.Color]::White
    $go.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9.5, [System.Drawing.FontStyle]::Bold)
    $go.Cursor = 'Hand'
    $go.SetBounds(($w - 18 - 96), ($h - 52), 96, 32)
    $go.Add_Click({ try { Close-UpdatePrompt; Start-UpdateRun 'all' } catch { } })
    $form.Controls.Add($go)

    $later = New-Object System.Windows.Forms.Button
    $later.Text = '稍后'
    $later.FlatStyle = 'Flat'
    $later.FlatAppearance.BorderSize = 0
    $later.BackColor = [System.Drawing.Color]::FromArgb(52, 52, 52)
    $later.ForeColor = [System.Drawing.Color]::FromArgb(200, 200, 200)
    $later.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $later.Cursor = 'Hand'
    $later.SetBounds(($w - 18 - 96 - 12 - 70), ($h - 52), 70, 32)
    $later.Add_Click({ try { Close-UpdatePrompt } catch { } })
    $form.Controls.Add($later)

    $timer = New-Object System.Windows.Forms.Timer
    if ($hasNotes) { $timer.Interval = 300000 } else { $timer.Interval = 60000 }
    $timer.Add_Tick({ try { Close-UpdatePrompt } catch { } })
    $timer.Start()
    $script:updatePromptTimer = $timer

    $form.Add_FormClosed({ try { Write-ActionLog 'update prompt closed'; $script:updatePrompt = $null } catch { } })
    $script:updatePrompt = $form
    $form.Show()
    Write-ActionLog ('update prompt shown: handle={0} visible={1} top={2} bounds={3} notes={4}' -f $form.Handle, $form.Visible, $form.TopMost, $form.Bounds, $hasNotes)
  } catch {
    Write-ActionLog ('update prompt FAILED: {0}' -f $_)
  }
}

# 更新相关的一次性反馈（正在检查、已是最新、检查/启动失败）也用自绘卡片，
# 不依赖可能被系统静音的气泡；8 秒自动消失，点一下也能关。

function Close-TipCard {
  if ($script:tipTimer) {
    try { $script:tipTimer.Stop(); $script:tipTimer.Dispose() } catch { }
    $script:tipTimer = $null
  }
  if ($script:tipCard) {
    try { $script:tipCard.Close(); $script:tipCard.Dispose() } catch { }
    $script:tipCard = $null
  }
}

function Show-TipCard([string]$title, [string]$text, [switch]$Warn) {
  Close-TipCard
  try {
    $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $w = 380; $h = 104
    $bottom = $wa.Bottom - 18
    # 更新提示卡片也在右下角时，反馈卡片摞在它上面，别互相遮住。
    if ($script:updatePrompt) {
      try { if ($script:updatePrompt.Visible) { $bottom = $script:updatePrompt.Top - 10 } } catch { }
    }

    $form = New-Object StrataNotifyForm
    $form.FormBorderStyle = 'None'
    $form.StartPosition = 'Manual'
    $form.ShowInTaskbar = $false
    $form.TopMost = $true
    $form.BackColor = [System.Drawing.Color]::FromArgb(40, 40, 40)
    $form.ForeColor = [System.Drawing.Color]::White
    $form.ClientSize = New-Object System.Drawing.Size($w, $h)
    $form.Location = New-Object System.Drawing.Point(($wa.Right - $w - 18), ($bottom - $h))

    $accent = New-Object System.Windows.Forms.Panel
    $accent.BackColor = $(if ($Warn) { [System.Drawing.Color]::FromArgb(245, 158, 11) } else { [System.Drawing.Color]::FromArgb(59, 130, 246) })
    $accent.SetBounds(0, 0, 5, $h)
    $form.Controls.Add($accent)

    $titleLabel = New-Object System.Windows.Forms.Label
    $titleLabel.Text = $title
    $titleLabel.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10.5, [System.Drawing.FontStyle]::Bold)
    $titleLabel.ForeColor = [System.Drawing.Color]::White
    $titleLabel.SetBounds(20, 12, ($w - 38), 26)
    $titleLabel.Add_Click({ try { Close-TipCard } catch { } })
    $form.Controls.Add($titleLabel)

    $bodyLabel = New-Object System.Windows.Forms.Label
    $bodyLabel.Text = $text
    $bodyLabel.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $bodyLabel.ForeColor = [System.Drawing.Color]::FromArgb(200, 200, 200)
    $bodyLabel.SetBounds(20, 42, ($w - 38), 50)
    $bodyLabel.Add_Click({ try { Close-TipCard } catch { } })
    $form.Controls.Add($bodyLabel)

    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 8000
    $timer.Add_Tick({ try { Close-TipCard } catch { } })
    $timer.Start()
    $script:tipTimer = $timer

    $form.Add_FormClosed({ try { $script:tipCard = $null } catch { } })
    $script:tipCard = $form
    $form.Show()
  } catch {
    Write-ActionLog ('tip card FAILED: {0}' -f $_)
  }
}

function Start-UpdateCheck {
  param([switch]$Manual)
  $p = $script:updateCheckProc
  if ($p) {
    try {
      if (-not $p.HasExited) {
        if ($Manual) { Show-TipCard 'Strata 更新' '正在检查更新，请稍候…' }
        return $false
      }
    } catch { }
  }
  if (-not (Test-Path -LiteralPath $updateCheckScript)) {
    Write-ActionLog 'update check script missing'
    if ($Manual) { Show-TipCard 'Strata 更新' ('找不到检查脚本：{0}' -f $updateCheckScript) -Warn }
    return $false
  }
  try {
    $script:updateCheckProc = Start-Process -FilePath 'powershell.exe' -ArgumentList @(
      '-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden',
      '-File', ('"{0}"' -f $updateCheckScript), '-OutFile', ('"{0}"' -f $updateCheckOut)
    ) -WindowStyle Hidden -PassThru
    $script:updateCheckStarted = Get-Date
    $script:updateManualCheck = [bool]$Manual
    # 这次检查发生在更新结束之后，能满足“更新完再查一次”的要求。
    $script:updateRecheckPending = $false
    $checkUpdateItem.Text = '正在检查更新…'
    $checkUpdateItem.Enabled = $false
    Write-ActionLog ('update check started (manual={0})' -f [bool]$Manual)
    return $true
  } catch {
    Write-ActionLog ('update check FAILED to start: {0}' -f $_)
    $checkUpdateItem.Text = '立即检查更新'
    $checkUpdateItem.Enabled = $true
    if ($Manual) { Show-TipCard 'Strata 更新' ('启动检查失败：{0}' -f $_.Exception.Message) -Warn }
    return $false
  }
}

function Complete-UpdateCheck {
  $p = $script:updateCheckProc
  if (-not $p) { return }
  $exited = $false
  try { $exited = $p.HasExited } catch { $exited = $true }

  if (-not $exited) {
    if ($script:updateCheckStarted -and ((Get-Date) - $script:updateCheckStarted).TotalSeconds -gt 180) {
      try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch { }
      $manual = $script:updateManualCheck
      $script:updateCheckProc = $null
      $script:updateCheckStarted = $null
      $script:updateManualCheck = $false
      $checkUpdateItem.Text = '立即检查更新'
      $checkUpdateItem.Enabled = $true
      Write-ActionLog 'update check timed out after 180s'
      if ($manual) { Show-TipCard 'Strata 更新' '检查超时了（网络可能不稳），请稍后再试。' -Warn }
    }
    return
  }

  $manual = $script:updateManualCheck
  $started = $script:updateCheckStarted
  $script:updateCheckProc = $null
  $script:updateCheckStarted = $null
  $script:updateManualCheck = $false
  $checkUpdateItem.Text = '立即检查更新'
  $checkUpdateItem.Enabled = $true

  $state = Read-JsonFile $updateCheckOut
  if (-not $state) {
    Write-ActionLog 'update check produced no result'
    if ($manual) { Show-TipCard 'Strata 更新' '检查没有返回结果，请稍后再试。' -Warn }
    return
  }
  # 检查进程偶尔会一声不响地退出；不能把上一次的旧结果当成本次结果，
  # 否则菜单会永远停在旧的“待更新”上。
  try {
    $mtime = (Get-Item -LiteralPath $updateCheckOut).LastWriteTime
    if ($started -and $mtime -lt $started.AddSeconds(-3)) {
      Write-ActionLog 'update check returned a stale result; ignoring'
      if ($manual) { Show-TipCard 'Strata 更新' '检查没有返回新结果，请稍后再试。' -Warn }
      return
    }
  } catch { }
  # 更新窗口刚关掉时，可能有一个更新前发起的检查刚好结束；那个结果不代表更新后的状态。
  if ($script:updateRunFinishedAt -and $started -and $started -lt $script:updateRunFinishedAt) {
    Write-ActionLog 'update check predates the finished update; ignoring and re-checking'
    $script:updateRecheckPending = $true
    return
  }

  $script:updateState = $state
  Update-UpdateMenu
  $sig = Get-UpdateSignature $state

  if ($sig) {
    if ($sig -ne $script:updateNotified) {
      $script:updateNotified = $sig
      Save-UpdateState
      Show-UpdatePrompt $state
      Write-ActionLog ('update found: {0}' -f $sig)
    }
  } else {
    if ($script:updateNotified) {
      $script:updateNotified = ''
      Save-UpdateState
    }
    if ($manual) {
      if ((-not $state.strata.ok) -or (-not $state.basalt.ok)) {
        $bad = @()
        if (-not $state.strata.ok) { $bad += 'Strata' }
        if (-not $state.basalt.ok) { $bad += 'Basalt' }
        Show-TipCard 'Strata 更新检查' ('{0} 没检查成功；其余已是最新。' -f ($bad -join '、')) -Warn
      } else {
        Show-TipCard 'Strata 更新' '已是最新版本，没有可用更新。'
      }
    }
  }
  Write-ActionLog ('update check done: {0}' -f $(if ($sig) { $sig } else { 'up to date or error' }))
}

function Start-UpdateRun([string]$product) {
  # 更新卡片只有一个“立即更新”按钮，所以点它会把所有有更新的产品一起更新；菜单项则只更新自己。
  if ($product -eq 'all' -and -not ($script:updatePending.strata -and $script:updatePending.basalt)) {
    $product = $(if ($script:updatePending.strata) { 'strata' } elseif ($script:updatePending.basalt) { 'basalt' } else { '' })
  }
  if (-not $product) { Start-UpdateCheck -Manual; return }

  if ($script:updateRunStarted -and ((Get-Date) - $script:updateRunStarted).TotalSeconds -lt 120) {
    Show-TipCard 'Strata 更新' '更新窗口已经打开了，请在弹出的窗口里完成。'
    return
  }
  $m = Read-JsonFile $updateRunMarker
  if ($m -and ([string]$m.state -eq 'running') -and $m.started_at) {
    # 更新进程被杀掉（关窗、Ctrl+C、崩溃）时标记会永远停在 running。
    # 有 pid 就先看进程还在不在；没有 pid 的老标记才退回“两小时内算进行中”。
    $alive = $false
    try {
      if ($m.pid) {
        $alive = [bool](Get-Process -Id ([int]$m.pid) -ErrorAction SilentlyContinue)
      } else {
        $alive = (((Get-Date) - [datetime]$m.started_at).TotalHours -lt 2)
      }
    } catch { }
    if ($alive) {
      Show-TipCard 'Strata 更新' '更新已经在进行中，请在弹出的窗口里完成。'
      return
    }
    Write-ActionLog 'stale update marker cleared (the update process is gone)'
  }
  if (-not (Test-Path -LiteralPath $updateRunScript)) {
    Show-TipCard 'Strata 更新' ('找不到更新脚本：{0}' -f $updateRunScript) -Warn
    return
  }
  try {
    Start-Process -FilePath 'powershell.exe' -ArgumentList @(
      '-NoProfile','-ExecutionPolicy','Bypass',
      '-File', ('"{0}"' -f $updateRunScript), '-Product', $product
    ) | Out-Null
    $script:updateRunStarted = Get-Date
    Write-ActionLog ('update run started: {0}' -f $product)
    Show-TipCard 'Strata 更新' '已打开更新窗口，按窗口提示完成；结束后托盘会自动重新检查。'
  } catch {
    Write-ActionLog ('update run FAILED to start: {0}' -f $_)
    Show-TipCard 'Strata 更新' ('打开更新窗口失败：{0}' -f $_.Exception.Message) -Warn
  }
}

function Note-UpdateRunMarker {
  try {
    if (-not (Test-Path -LiteralPath $updateRunMarker)) { return }
    $mtime = (Get-Item -LiteralPath $updateRunMarker).LastWriteTime
    if ($mtime -le $script:updateRunSeen) { return }
    $script:updateRunSeen = $mtime
    $m = Read-JsonFile $updateRunMarker
    if ($m -and ([string]$m.state -eq 'done')) {
      $script:updateRunStarted = $null
      $script:updateRecheckPending = $true
      $script:updateRunFinishedAt = $(try { [datetime]$m.updated_at } catch { Get-Date })
      $prod = [string]$m.product
      $okAll = (@($m.results | Where-Object { -not $_.ok }).Count -eq 0)
      # 更新完先把对应菜单项置成“复查中”，别让用户以为点击没生效。
      if ($prod -in @('strata', 'all')) {
        $updateStrataItem.Text = $(if ($okAll) { 'Strata：更新完成，正在复查…' } else { 'Strata：更新未成功，正在复查…' })
        if ($okAll) { $script:updatePending.strata = $false }
      }
      if ($prod -in @('basalt', 'all')) {
        $updateBasaltItem.Text = $(if ($okAll) { 'Basalt：更新完成，正在复查…' } else { 'Basalt：更新未成功，正在复查…' })
        if ($okAll) { $script:updatePending.basalt = $false }
      }
      Write-ActionLog 'update run finished; re-checking'
      $null = Start-UpdateCheck
    }
  } catch { }
}

function Test-UpdateCheckDue {
  $st = $script:updateState
  if (-not $st -or -not $st.checked_at) { return $true }
  # 有一边没查成功（GitHub 限流、网络抖动）就半小时后重试，别让一次失败把更新藏 6 小时。
  $hours = $UPDATE_INTERVAL_HOURS
  if (($st.strata -and -not $st.strata.ok) -or ($st.basalt -and -not $st.basalt.ok)) { $hours = 0.5 }
  try { return (((Get-Date) - [datetime]$st.checked_at).TotalHours -ge $hours) } catch { return $true }
}

function Invoke-UpdateTick {
  Note-UpdateRunMarker
  if ($script:updateCheckProc) { Complete-UpdateCheck; return }
  # 更新窗口结束后必须补一次检查；即使上一轮检查刚好在跑也不能把这个要求丢掉。
  if ($script:updateRecheckPending) { $null = Start-UpdateCheck; return }
  if (Test-UpdateCheckDue) { $null = Start-UpdateCheck }
}

# 聊天模式：让 router 把当前选中的引擎拉起（Basalt 实例自己的端口，或 Strata :8099；start 点击与双击共用）
function Start-ChatMode($js) {
  if (-not (Test-RouterUp $js)) {
    Write-ActionLog "start -> start-strata.cmd (router not reachable)"
    Start-Process cmd.exe -ArgumentList '/c','D:\Strata\start-strata.cmd' -WindowStyle Hidden
    return
  }
  $lease = Get-LeaseText $js
  if ($lease) {
    Write-ActionLog "start ignored: gpu leased to $lease"
    $ni.ShowBalloonTip(7000, '本地模型', "现在载入不了：GPU 正租给 $lease。等它释放后再点启动。", 'Warning')
    return
  }
  Write-ActionLog "start -> router switch ($script:modelId)"
  $script:startAt = Get-Date
  $script:switchTarget = $script:modelId
  Invoke-RouterAction 'switch'
  $ni.ShowBalloonTip(6000, '本地模型', ('已请求载入 {0}（约 50 秒，完成后弹提示）' -f (Get-ModelLabel $script:modelId)), 'Info')
}

# 画布模式：卸载让卡
function Stop-ToCanvas($js) {
  if (Test-RouterUp $js) {
    $script:startAt = $null
    Invoke-RouterAction 'unload'
    $ni.ShowBalloonTip(4000, '已卸载', '显存已让给 ComfyUI；聊天请改用云端模型（/model）', 'Info')
  } else {
    Start-Process cmd.exe -ArgumentList '/c','D:\Strata\stop-strata.cmd' -WindowStyle Hidden
  }
}

# GPU/内存实况由后台探测写入快照，这里只读两个字符串。
function Get-GpuText {
  try { $s = Read-StatusCache; if ($s -and $s.gpuText) { return $s.gpuText } } catch { }
  return '显存：取不到'
}
function Get-MemText {
  try { $s = Read-StatusCache; if ($s -and $s.memText) { return $s.memText } } catch { }
  return '内存：取不到'
}

# 速度/命中率由后台探测解析引擎日志后写进快照，UI 只读结果。
function Get-EnginePerf($js, $eng) {
  try {
    $s = Read-StatusCache
    if ($s -and $s.perf) { return $s.perf }
  } catch { }
  return $null
}

$ni = New-Object System.Windows.Forms.NotifyIcon
$ICONS = @{}
foreach ($icn in 'running','idle','loading','stopped') { $ICONS[$icn] = New-Object System.Drawing.Icon((Join-Path $trayDir "strata-$icn.ico")) }
$ni.Icon = $ICONS['idle']
$ni.Visible = $true

$menu = New-Object System.Windows.Forms.ContextMenuStrip
# 第一行是状态（加粗），第二行是灰显指标。原来是"状态：…"一个灰条 + 详情里再重复一遍。
$statusItem = $menu.Items.Add('● 检测中…')
$statusItem.Enabled = $false
try { $statusItem.Font = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold) } catch { }
$metaItem = $menu.Items.Add('—')
$metaItem.Enabled = $false
$menu.Items.Add('-') | Out-Null
# 引擎直接提到一级：原来是「切换引擎/模型 → 引擎 → 模型」三层，现在两层。
function Add-ModelMenuItem($parent, $id, $label) {
  $mi = $parent.DropDownItems.Add($label)
  # GetNewClosure() puts the handler in a fresh dynamic module scope: script-level
  # functions (Set-SelectedModel) are NOT visible there, so the click fired but
  # died with CommandNotFoundException - silently swallowed by WinForms.
  # Store the id on the item and keep the handler in script scope instead.
  $mi.Tag = $id
  $mi.CheckOnClick = $true
  $mi.Checked = ($id -eq $script:modelId)
  $script:modelMenuItems[$id] = $mi
  $mi.add_Click({
    param($sender, $e)
    try { Set-SelectedModel $sender.Tag }
    catch { Write-ActionLog ('model click FAILED: {0}' -f $_) }
  })
}
# 两级：引擎（一级项）-> 模型（子项）。切引擎时 router 会让另一台释放显存。
# 注意：WinForms 里父项的 Enabled=false 会把整棵子菜单一起禁掉（所有模型项变灰点不了），
# 所以引擎行必须保持 Enabled。
$script:engineMenuItems = @{}
foreach ($eng in $ENGINE_LABEL.Keys) {
  $engModels = @($MODELS.Keys | Where-Object { $MODEL_ENGINE[$_] -eq $eng })
  $engItem = $menu.Items.Add($ENGINE_LABEL[$eng])
  $engItem.Tag = $engModels[0]
  $script:engineMenuItems[$eng] = $engItem
  foreach ($mid in $engModels) {
    Add-ModelMenuItem $engItem $mid $MODELS[$mid]
  }
}
$script:modelMenuSep = $menu.Items.Add('-')

$startItem = $menu.Items.Add('载入当前模型')
$reloadItem = $menu.Items.Add('重新载入（应用新配置）')
$stopItem  = $menu.Items.Add('卸载（让卡给 ComfyUI）')
$retryItem = $menu.Items.Add('重试载入（上次失败）'); $retryItem.Visible = $false
$menu.Items.Add('-') | Out-Null
# 更新区：每个产品一条状态/动作，最后一条是手动检查。自动检查在后台跑，不阻塞菜单。
$updateStrataItem = $menu.Items.Add('Strata：尚未检查')
$updateBasaltItem = $menu.Items.Add('Basalt：尚未检查')
$checkUpdateItem  = $menu.Items.Add('立即检查更新')
$menu.Items.Add('-') | Out-Null

$detailItem  = $menu.Items.Add('详情')
$detailVRAM  = $detailItem.DropDownItems.Add('显存：—');      $detailVRAM.Enabled  = $false
$detailMEM   = $detailItem.DropDownItems.Add('内存：—');      $detailMEM.Enabled   = $false
$detailEng   = $detailItem.DropDownItems.Add('引擎进程：—');  $detailEng.Enabled   = $false
$detailSpd   = $detailItem.DropDownItems.Add('速度：—');      $detailSpd.Enabled   = $false
$detailHit   = $detailItem.DropDownItems.Add('专家缓存命中：—'); $detailHit.Enabled = $false
$detailInfl  = $detailItem.DropDownItems.Add('在飞请求：—');  $detailInfl.Enabled  = $false
$detailSw    = $detailItem.DropDownItems.Add('最近切换：—');  $detailSw.Enabled    = $false
$detailLease = $detailItem.DropDownItems.Add('GPU 租约：—');  $detailLease.Enabled = $false

$menu.Items.Add('-') | Out-Null
$openItem   = $menu.Items.Add('打开控制台 (http://127.0.0.1:8080)')
$logRouter  = $menu.Items.Add('打开 router 日志')
$logAction  = $menu.Items.Add('打开操作日志 (last-action.log)')
$autoItem   = $menu.Items.Add('开机自动运行托盘')
$autoItem.Checked = [bool](Get-ItemProperty -Path $runKey -Name 'StrataTray' -ErrorAction SilentlyContinue)
$menu.Items.Add('-') | Out-Null
$exitItem   = $menu.Items.Add('退出托盘')

$startItem.Add_Click({ Start-ChatMode (Get-StatusJson) })
$reloadItem.Add_Click({ try { Invoke-ForceReload } catch { Write-ActionLog ('reload click FAILED: {0}' -f $_) } })
$stopItem.Add_Click({  Stop-ToCanvas (Get-StatusJson) })
$retryItem.Add_Click({ Start-ChatMode (Get-StatusJson) })
# 有更新时点自己那一条 = 只更新这个产品；没有更新（或上次检查失败）时点击 = 重新检查。
$updateStrataItem.Add_Click({
  try {
    if ($script:updatePending.strata) { Start-UpdateRun 'strata' } else { Start-UpdateCheck -Manual }
  } catch { Write-ActionLog ('update strata click FAILED: {0}' -f $_) }
})
$updateBasaltItem.Add_Click({
  try {
    if ($script:updatePending.basalt) { Start-UpdateRun 'basalt' } else { Start-UpdateCheck -Manual }
  } catch { Write-ActionLog ('update basalt click FAILED: {0}' -f $_) }
})
$checkUpdateItem.Add_Click({
  try { Start-UpdateCheck -Manual } catch { Write-ActionLog ('update check click FAILED: {0}' -f $_) }
})
$openItem.Add_Click({  Start-Process 'http://127.0.0.1:8080' })
$logRouter.Add_Click({ Start-Process notepad.exe -ArgumentList ('"{0}"' -f $routerLog) })
$logAction.Add_Click({ Start-Process notepad.exe -ArgumentList ('"{0}"' -f $actLog) })
$autoItem.Add_Click({
  if ($autoItem.Checked) {
    Remove-ItemProperty -Path $runKey -Name 'StrataTray' -ErrorAction SilentlyContinue
    $autoItem.Checked = $false
  } else {
    Set-ItemProperty -Path $runKey -Name 'StrataTray' -Value ('wscript.exe "' + $runVbs + '"')
    $autoItem.Checked = $true
  }
})
$exitItem.Add_Click({
  try { if ($script:statusProbeProc -and -not $script:statusProbeProc.HasExited) { Stop-Process -Id $script:statusProbeProc.Id -Force -ErrorAction SilentlyContinue } } catch { }
  $ni.Visible = $false; $ni.Dispose(); $mutex.ReleaseMutex(); $mutex.Dispose(); [System.Windows.Forms.Application]::Exit()
})

# 强制托盘右键菜单置顶，避免被开始菜单盖住。
# 注意：置顶窗口（HWND_TOPMOST）不会自动失焦关闭，所以置顶后必须自己处理
# 「点菜单外面就收起」：主路径是失焦（Deactivate）立即 Close；再用一个 100ms
# 复查的计时器兜底（连续两次发现前台不在本进程里才关，避免刚弹出时前台
# 还没切过来就误关）。计时器只在菜单可见期间运行。
try { $menu.ShowImageMargin = $false } catch { }
$script:menuBadTicks = 0
$script:menuWatch = New-Object System.Windows.Forms.Timer
$script:menuWatch.Interval = 100
$script:menuWatch.Add_Tick({
    try {
        if (-not $menu.Visible) { $script:menuWatch.Stop(); return }
        $fg = [StrataTopMost]::GetForegroundWindow()
        $fgPid = 0
        [void][StrataTopMost]::GetWindowThreadProcessId($fg, [ref]$fgPid)
        if ($fgPid -ne $PID) {
            $script:menuBadTicks++
            if ($script:menuBadTicks -ge 2) { $menu.Close() }
        } else { $script:menuBadTicks = 0 }
    } catch { }
})
$menu.Add_Opening({
    try {
        $null = $menu.Handle
        [StrataTopMost]::SetForegroundWindow($menu.Handle) | Out-Null
    } catch { }
})
$menu.Add_Opened({
    try {
        [StrataTopMost]::SetWindowPos($menu.Handle, [StrataTopMost]::HWND_TOPMOST, 0, 0, 0, 0, [StrataTopMost]::SWP_NOMOVE -bor [StrataTopMost]::SWP_NOSIZE -bor [StrataTopMost]::SWP_NOACTIVATE) | Out-Null
        $script:menuBadTicks = 0
        $script:menuWatch.Start()
    } catch { }
})
$menu.Add_Closed({ try { $script:menuWatch.Stop() } catch { } })
try { $menu.Add_LostFocus({ try { $menu.Close() } catch { } }) } catch { }


# 菜单跟随系统深浅色：每次右键打开前按当前主题重绘主菜单与所有子菜单（渲染器见 Add-Type StrataMenuTheme）。
function Get-StrataLightTheme {
    try {
        $k = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name AppsUseLightTheme -ErrorAction Stop
        return ([int]$k.AppsUseLightTheme -ne 0)
    } catch { return $false }
}
try {
    $menu.Add_Opening({
        try { [StrataMenuTheme]::Apply($menu, [bool](Get-StrataLightTheme)) }
        catch { Write-ActionLog ('menu theme FAILED: {0}' -f $_) }
    })
} catch { }

$ni.ContextMenuStrip = $menu
# 双击 = 模式一键切换：运行中→让卡；空闲无租约→载入；其余→开控制台
$ni.Add_MouseDoubleClick({
  $js = Get-StatusJson
  $eng = Get-EngineProcs $js
  $s = Get-StrataStatus $js $eng
  if ($s[0] -eq 'running') { Stop-ToCanvas $js }
  elseif ((Test-RouterUp $js) -and (-not (Get-LeaseText $js))) { Start-ChatMode $js }
  else { Start-Process 'http://127.0.0.1:8080' }
})

function Update-Tray {
  $script:tick++
  # 心跳：监督进程靠它判断托盘是否还活着（进程命令行探测在分离进程里不可靠）
  try {
    [IO.File]::WriteAllText((Join-Path $trayDir 'tray-heartbeat.txt'), [DateTime]::Now.ToString('o'))
  } catch { }
  # 更新检查只在这里推进：到期才起后台检查、检查结束才读结果，UI 线程始终不等网络。
  Invoke-UpdateTick
  # 探测进程看门狗：死了就拉起（探测脚本自带单实例锁，不会重复跑）
  try {
    if (-not $script:statusProbeProc -or $script:statusProbeProc.HasExited) { Start-StatusProbe }
  } catch { Start-StatusProbe }

  $js = Get-StatusJson
  if ($js) { Note-LoadResult $js.last_load }
  # 模型表跟着 router /status 的 models 走：新 profile 丢进 launch/，菜单里就会出现
  if ($js -and (Update-ModelTableFromStatus $js)) { Rebuild-ModelMenu }

  # 引擎进程 ID 来自同一份快照，状态判定/详情/速度共用
  $eng = Get-EngineProcs $js

  # 这些都是读小文件，不再有 nvidia-smi / CIM 阻塞 UI 线程
  $script:gpuText = Get-GpuText
  $script:memText = Get-MemText
  $detailVRAM.Text  = $script:gpuText
  $detailMEM.Text   = $script:memText
  $detailEng.Text   = ('引擎进程：{0} 个{1}' -f $eng.Count, $(if ($eng.Count) { '（PID ' + ($eng.Id -join ', ') + '）' } else { '' }))
  if ($js) {
    $detailInfl.Text = ('在飞请求：{0}' -f $js.inflight)
    # 引擎没了就清缓存，避免显示上一个模型的旧速度
    $perf = Get-EnginePerf $js $eng
    if ($perf) { $script:perfText = $perf }
    elseif (-not $eng.Count) { $script:perfText = $null }
    if ($script:perfText) {
      $detailSpd.Text = ('速度：{0}' -f $script:perfText.spd)
      $hl = $(if ($script:perfText.hitLabel) { $script:perfText.hitLabel } else { '专家缓存命中' })
      $detailHit.Text = ('{0}：{1}' -f $hl, $script:perfText.hit)
    } else {
      $detailSpd.Text = '速度：—'
      # 标签跟着引擎走：Basalt 全专家常驻，没有缓存命中率可报，报的是草稿接受率
      $detailHit.Text = $(if ($js.engine -eq 'basalt') { '草稿接受：—' } else { '专家缓存命中：—' })
    }
    if ($js.switches -and $js.switches.Count) {
      $last = $js.switches[$js.switches.Count-1]
      $detailSw.Text = ('最近切换：{0} → {1}（{2}s，{3}）' -f (Get-ModelLabel $last.from), (Get-ModelLabel $last.to), $last.seconds, $last.at)
    } else { $detailSw.Text = '最近切换：无（本次 router 启动后还没切过）' }
    $detailLease.Text = ('GPU 租约：{0}' -f $(if ($js.lease -and $js.lease.owner) { "$($js.lease.owner) 至 $($js.lease.until_at)" } else { '无（卡空闲）' }))
  } else {
    $detailInfl.Text = '在飞请求：router 不在线'
    $detailSpd.Text = '速度：router 不在线'
    $detailHit.Text = '专家缓存命中：—'
    $detailSw.Text = '最近切换：router 不在线'
    $detailLease.Text = 'GPU 租约：router 不在线'
  }

  $s = Get-StrataStatus $js $eng

  # 切换收尾：目标模型真的在跑了 → 清目标、弹完成提示、记日志
  if ($script:switchTarget -and $s[0] -eq 'running' -and $s[1] -eq $script:switchTarget) {
    $ni.ShowBalloonTip(5000, '切换模型', ('{0} 已载入完成' -f (Get-ModelLabel $script:switchTarget)), 'Info')
    Write-ActionLog ('switch done: {0}' -f $script:switchTarget)
    $script:switchTarget = $null
    $script:startAt = $null
  }
  # 切换超过 5 分钟还没到位 → 清掉目标，让"重复点击只提示"的门禁失效、失败提示接管
  if ($script:switchTarget -and $script:startAt -and ((Get-Date) - $script:startAt).TotalSeconds -gt 300) {
    $script:switchTarget = $null
  }

  switch ($s[0]) {
    'running' {
      if (-not $script:switchTarget) { $script:startAt = $null }
      $label = Get-ModelLabel $s[1]
      Set-TrayText ('运行中：{0}（{1} 上下文，{2}）' -f $label, $s[2], $detailVRAM.Text)
      $ni.Icon = $ICONS['running']
      if ($s[1] -ne $script:modelId) {
        $startItem.Text = ('切换到 {0}' -f (Get-ModelLabel $script:modelId))
        $startItem.Enabled = $true
      } else {
        $startItem.Text = ('{0} 已在运行' -f $label)
        $startItem.Enabled = $false
      }
      $stopItem.Enabled = $true
      $retryItem.Visible = $false
    }
    'idle' {
      # router 常驻 :8080、模型未载入。启动 = 让 router 拉起目标引擎（Basalt 走自己的端口，Strata 走 :8099，不是再起一份 8080）。
      # 引擎进程在、但还没报出 current，就是权重正在加载（加载期间 /v1/models 不报 loaded）。
      # 这种状态必须算"载入中"：否则托盘显示"未载入"，用户一点载入就去撞还没加载完的引擎，
      # 拿到 "basalt did not answer on :<port>" 的失败气泡。
      $elapsed = if ($script:startAt) { ((Get-Date) - $script:startAt).TotalSeconds } else { 9999 }
      $pending = ($eng.Count -gt 0) -or ($script:startAt -and $elapsed -lt 360 -and $elapsed -lt 20)
      if ($pending) {
        Set-TrayText '载入中（约 50 秒）'
        $ni.Icon = $ICONS['loading']
        $statusItem.Text = ('◐ 载入中 · {0}' -f (Get-ModelLabel $script:modelId))
        $metaItem.Text = $(if ($script:startAt) { '已过 {0:N0} 秒，约 50 秒' -f $elapsed } else { $detailVRAM.Text })
        $startItem.Enabled = $false; $stopItem.Enabled = $true
        $retryItem.Visible = $false
      } else {
        $lease = Get-LeaseText $js
        $engineExited = (-not $lease) -and $js -and ([string]$js.engine -eq 'basalt') -and @($eng).Count -eq 0
        $ni.Icon = $ICONS['idle']
        if ($lease) {
          Set-TrayText '让卡中'
          $statusItem.Text = "○ 让卡中 · GPU 租给 $lease"
          $metaItem.Text = '聊天请改用云端模型'
        } elseif ($engineExited) {
          Set-TrayText '引擎未载入或已退出'
          $startItem.Text = ('重新载入 {0}' -f (Get-ModelLabel $script:modelId))
          $statusItem.Text = ('○ 引擎未运行 · 已选 {0}' -f (Get-ModelLabel $script:modelId))
          $metaItem.Text = '控制层可能仍常驻；点“载入当前模型”重新拉起引擎'
        } else {
          Set-TrayText '未载入（router 常驻）'
          $startItem.Text = ('载入 {0}' -f (Get-ModelLabel $script:modelId))
          $statusItem.Text = ('○ 未载入 · 已选 {0}' -f (Get-ModelLabel $script:modelId))
          $metaItem.Text = '从上面引擎里选一个模型，或点“载入当前模型”'
        }
        if ($script:lastFail) {
          $metaItem.Text = ('上次载入没成功：{0}' -f $script:lastFail)
        }
        $startItem.Enabled = $true; $stopItem.Enabled = $false
        $retryItem.Visible = [bool]$script:lastFail
      }
    }
    default {
      $script:startAt = $null
      Set-TrayText '已停止'
      $ni.Icon = $ICONS['stopped']
      $statusItem.Text = '● 已停止'
      $metaItem.Text = 'router 未运行（:8080 无响应）'
      $startItem.Enabled = $true; $stopItem.Enabled = $false
      $retryItem.Visible = $false
    }
  }

  # 状态行（加粗）与指标行在这里统一收口，不再有第三个"当前运行"的重复行。
  if ($s[0] -eq 'running') {
    $statusItem.Text = ('● 运行中 · {0}' -f (Get-ModelLabel $s[1]))
    $metaItem.Text = ('{0} ctx · {1}' -f $s[2], $detailVRAM.Text)
  } elseif ($s[0] -eq 'loading') {
    $statusItem.Text = ('◐ 载入中 · {0}' -f (Get-ModelLabel $script:modelId))
  }
  # 勾选跟着"实际在跑的"走；未载入时才回到已选的那个
  $checkedId = if ($s[0] -eq 'running' -and $MODELS.Contains($s[1])) { $s[1] } else { $script:modelId }
  foreach ($it in $script:modelMenuItems.Keys) { $script:modelMenuItems[$it].Checked = ($it -eq $checkedId) }
  # 引擎一级项：当前引擎前加 ●，括号里是它的模型数
  $checkedEng = if ($checkedId -and $MODEL_ENGINE.ContainsKey($checkedId)) { $MODEL_ENGINE[$checkedId] } else { $null }
  foreach ($eng in $script:engineMenuItems.Keys) {
    $n = @($MODELS.Keys | Where-Object { $MODEL_ENGINE[$_] -eq $eng }).Count
    $mark = if ($eng -eq $checkedEng) { '● ' } else { '     ' }
    $script:engineMenuItems[$eng].Text = ('{0}{1}（{2}）' -f $mark, $ENGINE_LABEL[$eng], $n)
  }
}

# 先把探测进程拉起来，等第一份快照落盘（最多 3 秒）再取基线；
# 否则基线的 lastLoadKey='none' 会把上次的成功/失败当成新事件误弹提示。
try {
  # 托盘重启时上一个探测进程可能还活着（单实例锁会让新的立即退出），先清掉
  Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and ($_.CommandLine -match 'status-probe\.ps1') } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
} catch { }
Start-StatusProbe
for ($i = 0; $i -lt 15 -and -not (Test-Path -LiteralPath $statusCacheFile); $i++) { Start-Sleep -Milliseconds 200 }

# 启动时先取一次基线：之后只有"新的"载入结果才弹提示，不会补弹启动前的旧失败
try {
  $js0 = Get-StatusJson
  if ($js0 -and $js0.last_load) { $script:lastLoadKey = '{0}|{1}|{2}' -f $js0.last_load.at, $js0.last_load.ok, $js0.last_load.model }
  else { $script:lastLoadKey = 'none' }
} catch { }
$script:lastFail = $null

# 启动时先接上上次的检查结果：结果还新鲜就不重复联网，过期了 Invoke-UpdateTick 会自动查。
# 上次有失败或结果超过 10 分钟，启动后再补一次（换了网络 / 限流恢复时能马上发现更新）。
try {
  $prev = Read-JsonFile $updateCheckOut
  if ($prev) {
    $script:updateState = $prev
    $healthy = ($prev.strata -and $prev.strata.ok -and $prev.basalt -and $prev.basalt.ok)
    $ageMin = 9999
    try { $ageMin = ((Get-Date) - [datetime]$prev.checked_at).TotalMinutes } catch { }
    $script:updateStartupCheck = (-not $healthy) -or ($ageMin -ge 10)
    Update-UpdateMenu
  }
  $prevState = Read-JsonFile $updateStateFile
  if ($prevState -and $prevState.notified) { $script:updateNotified = [string]$prevState.notified }
  # 上次的更新结果已经落盘，但新的检查没来得及跑（比如更新完就重启了托盘）：
  # 启动时补一次，别让菜单继续停在“待更新”。
  $lastRun = Read-JsonFile $updateRunMarker
  if ($lastRun -and ([string]$lastRun.state -eq 'done') -and $lastRun.updated_at -and $prev -and $prev.checked_at) {
    try {
      if ([datetime]$lastRun.updated_at -gt [datetime]$prev.checked_at) { $script:updateStartupCheck = $true }
    } catch { }
  }
  # 旧的 done 标记不要被当成“刚刚更新完”，否则每次启动都会白查一遍。
  try { $script:updateRunSeen = (Get-Item -LiteralPath $updateRunMarker).LastWriteTime } catch { }
} catch { }

Update-Tray
if ($script:updateStartupCheck) { $null = Start-UpdateCheck }

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 5000
$timer.Add_Tick({ Update-Tray })
$timer.Start()
[System.Windows.Forms.Application]::Run()
