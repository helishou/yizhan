# 4-state tray icons: rounded square in a status colour + a white stacked-bars glyph.
# Replaces the old set, where running/idle/loading all looked like the same white bars.
# ASCII only on purpose: PowerShell 5.1 reads a BOM-less UTF-8 file as the local code page.
Add-Type -AssemblyName System.Drawing

$dir = 'C:\Users\wxy\Strata\tray'

$STATES = [ordered]@{
    'running' = '#2EA043'
    'idle'    = '#1F6FEB'
    'loading' = '#D29922'
    'stopped' = '#DA3633'
}

function New-RoundPath([int]$x, [int]$y, [int]$w, [int]$h, [int]$r) {
    $d = $r * 2
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $p.AddArc($x, $y, $d, $d, 180, 90)
    $p.AddArc(($x + $w - $d), $y, $d, $d, 270, 90)
    $p.AddArc(($x + $w - $d), ($y + $h - $d), $d, $d, 0, 90)
    $p.AddArc($x, ($y + $h - $d), $d, $d, 90, 90)
    $p.CloseFigure()
    return $p
}

foreach ($state in $STATES.Keys) {
    $size = 64
    $bmp = New-Object System.Drawing.Bitmap($size, $size)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear([System.Drawing.Color]::Transparent)

    $col = [System.Drawing.ColorTranslator]::FromHtml($STATES[$state])
    $bgBrush = New-Object System.Drawing.SolidBrush($col)
    $bgPath = New-RoundPath 3 3 57 57 15
    $g.FillPath($bgBrush, $bgPath)

    $wb = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::White)
    $bars = @(
        @{ x = 25; y = 17; w = 14; h = 7 },
        @{ x = 20; y = 28; w = 24; h = 7 },
        @{ x = 15; y = 39; w = 34; h = 7 }
    )
    foreach ($b in $bars) {
        $bp = New-RoundPath $b.x $b.y $b.w $b.h 3
        $g.FillPath($wb, $bp)
    }

    $hicon = $bmp.GetHicon()
    $icon = [System.Drawing.Icon]::FromHandle($hicon)
    $fs = [System.IO.File]::Create((Join-Path $dir "strata-$state.ico"))
    $icon.Save($fs)
    $fs.Close()

    $g.Dispose(); $bmp.Dispose(); $bgBrush.Dispose(); $wb.Dispose()
    Write-Output ("ok strata-{0}.ico {1}" -f $state, $STATES[$state])
}
