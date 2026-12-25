# generate a 32x32 cat-face icon -> strata.ico
Add-Type -AssemblyName System.Drawing
$bmp = New-Object System.Drawing.Bitmap(32,32)
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.SmoothingMode = 'AntiAlias'
$g.Clear([System.Drawing.Color]::Transparent)
$amber  = [System.Drawing.Color]::FromArgb(255,196,110)
$dark   = [System.Drawing.Color]::FromArgb(60,40,20)
$brush  = New-Object System.Drawing.SolidBrush($amber)
$pen    = New-Object System.Drawing.Pen($dark,2)
# ears
$g.FillPolygon($brush, @([System.Drawing.Point]::new(6,4),[System.Drawing.Point]::new(13,14),[System.Drawing.Point]::new(4,16)))
$g.FillPolygon($brush, @([System.Drawing.Point]::new(26,4),[System.Drawing.Point]::new(19,14),[System.Drawing.Point]::new(28,16)))
# face
$g.FillEllipse($brush, 3, 8, 26, 22)
# eyes
$eb = New-Object System.Drawing.SolidBrush($dark)
$g.FillEllipse($eb, 10, 15, 4, 5)
$g.FillEllipse($eb, 18, 15, 4, 5)
# nose + whiskers
$g.FillEllipse($eb, 15, 21, 2, 2)
$g.DrawLine($pen, 6, 23, 13, 24); $g.DrawLine($pen, 26, 23, 19, 24)
$hicon = $bmp.GetHicon()
$icon = [System.Drawing.Icon]::FromHandle($hicon)
$fs = [System.IO.File]::Create('C:\Users\wxy\Strata\tray\strata.ico')
$icon.Save($fs); $fs.Close()
Write-Output 'ico written'
