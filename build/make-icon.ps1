$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$outIco = Join-Path $env:TEMP 'carebuild\app.ico'
$preview = Join-Path $env:TEMP 'carebuild\icon-preview.png'

function New-IconPng([int]$size) {
    $bmp = New-Object System.Drawing.Bitmap($size, $size, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.Clear([System.Drawing.Color]::Transparent)

    $pad = [single]($size * 0.055)
    $side = [single]($size - 2 * $pad)
    $r = [single]($size * 0.225)
    $rect = New-Object System.Drawing.RectangleF($pad, $pad, $side, $side)

    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = [single]($r * 2)
    $path.AddArc($rect.X, $rect.Y, $d, $d, 180, 90)
    $path.AddArc($rect.Right - $d, $rect.Y, $d, $d, 270, 90)
    $path.AddArc($rect.Right - $d, $rect.Bottom - $d, $d, $d, 0, 90)
    $path.AddArc($rect.X, $rect.Bottom - $d, $d, $d, 90, 90)
    $path.CloseFigure()

    $c1 = [System.Drawing.Color]::FromArgb(255, 66, 165, 255)
    $c2 = [System.Drawing.Color]::FromArgb(255, 0, 88, 198)
    $brush = New-Object System.Drawing.Drawing2D.LinearGradientBrush($rect, $c1, $c2, 60.0)
    $g.FillPath($brush, $path)

    # 顶部柔光，做出玻璃质感
    $glowRect = New-Object System.Drawing.RectangleF($rect.X, $rect.Y, $rect.Width, [single]($rect.Height * 0.52))
    $glowPath = New-Object System.Drawing.Drawing2D.GraphicsPath
    $glowPath.AddArc($glowRect.X, $glowRect.Y, $d, $d, 180, 90)
    $glowPath.AddArc($glowRect.Right - $d, $glowRect.Y, $d, $d, 270, 90)
    $glowPath.AddLine($glowRect.Right, $glowRect.Bottom, $glowRect.X, $glowRect.Bottom)
    $glowPath.CloseFigure()
    $glowBrush = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
        $glowRect,
        [System.Drawing.Color]::FromArgb(70, 255, 255, 255),
        [System.Drawing.Color]::FromArgb(0, 255, 255, 255),
        90.0)
    $g.FillPath($glowBrush, $glowPath)

    # 白色仪表环，留一个缺口
    $ringW = [single][Math]::Max(1.4, $size * 0.098)
    $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::White, $ringW)
    $pen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
    $pen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
    $inset = [single]($size * 0.285)
    $ringRect = New-Object System.Drawing.RectangleF($inset, $inset, [single]($size - 2 * $inset), [single]($size - 2 * $inset))
    $g.DrawArc($pen, $ringRect, -90, 286)

    $g.Dispose()
    $pen.Dispose()
    $brush.Dispose()
    $glowBrush.Dispose()
    $path.Dispose()
    $glowPath.Dispose()
    return $bmp
}

$sizes = @(16, 24, 32, 48, 64, 128, 256)
$pngs = @()
foreach ($s in $sizes) {
    $bmp = New-IconPng $s
    $ms = New-Object System.IO.MemoryStream
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    $pngs += , $ms.ToArray()
    if ($s -eq 256) { $bmp.Save($preview, [System.Drawing.Imaging.ImageFormat]::Png) }
    $bmp.Dispose()
    $ms.Dispose()
}

# 组装 ICO（PNG 载荷，Vista+ 支持）
$fs = [System.IO.File]::Create($outIco)
$bw = New-Object System.IO.BinaryWriter($fs)
$bw.Write([uint16]0)                # reserved
$bw.Write([uint16]1)                # type = icon
$bw.Write([uint16]$sizes.Count)
$offset = 6 + 16 * $sizes.Count
for ($i = 0; $i -lt $sizes.Count; $i++) {
    $s = $sizes[$i]
    $b = if ($s -ge 256) { 0 } else { $s }
    $bw.Write([byte]$b)             # width
    $bw.Write([byte]$b)             # height
    $bw.Write([byte]0)              # colors
    $bw.Write([byte]0)              # reserved
    $bw.Write([uint16]1)            # planes
    $bw.Write([uint16]32)           # bpp
    $bw.Write([uint32]$pngs[$i].Length)
    $bw.Write([uint32]$offset)
    $offset += $pngs[$i].Length
}
foreach ($p in $pngs) { $bw.Write($p) }
$bw.Flush(); $bw.Close(); $fs.Close()

"ICO: $outIco  ($((Get-Item $outIco).Length) bytes, $($sizes.Count) sizes)"
"PREVIEW: $preview"
