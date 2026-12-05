$ErrorActionPreference = 'Stop'

$root    = 'D:\Users\27263\Downloads\缓存\2026-12-05-14-00-55'
$build   = Join-Path $root 'build'
$dist    = Join-Path $root 'dist'
$work    = Join-Path $env:TEMP 'carebuild'
$csc     = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe'

New-Item -ItemType Directory -Force -Path $dist, $work | Out-Null

# ---- 准备 ASCII 工作目录（规避 csc 对非 ASCII 路径的兼容问题）----
Copy-Item -LiteralPath (Join-Path $root 'CareDisk.ps1') -Destination (Join-Path $work 'CareDisk.ps1') -Force
Copy-Item -LiteralPath (Join-Path $build 'Launcher.cs') -Destination (Join-Path $work 'Launcher.cs') -Force

# ---- 1. 生成图标 ----
& (Join-Path $build 'make-icon.ps1')
if (-not (Test-Path -LiteralPath (Join-Path $work 'app.ico'))) { throw 'icon generation failed' }

# ---- 2. 编译 exe ----
Push-Location $work
try {
    $cscArgs = @(
        '/nologo',
        '/target:winexe',
        '/platform:anycpu',
        '/optimize+',
        '/out:CareDisk.exe',
        '/win32icon:app.ico',
        '/resource:CareDisk.ps1,CareDisk.ps1',
        '/r:System.dll',
        '/r:System.Windows.Forms.dll',
        'Launcher.cs'
    )
    $out = & $csc $cscArgs 2>&1
    if ($out) { $out | ForEach-Object { "csc> $_" } }
}
finally {
    Pop-Location
}

$exe = Join-Path $work 'CareDisk.exe'
if (-not (Test-Path -LiteralPath $exe)) { throw 'compile failed: CareDisk.exe not produced' }
"COMPILED: $exe ($([Math]::Round((Get-Item $exe).Length / 1KB, 1)) KB)"

# ---- 3. 输出到 dist ----
Copy-Item -LiteralPath $exe -Destination (Join-Path $dist 'CareDisk.exe') -Force
"COPIED  : $(Join-Path $dist 'CareDisk.exe')"

# ---- 4. 安装到用户目录 + 桌面快捷方式 ----
$installDir = Join-Path $env:LOCALAPPDATA 'CareDisk'
New-Item -ItemType Directory -Force -Path $installDir | Out-Null
$installed = Join-Path $installDir 'CareDisk.exe'
Copy-Item -LiteralPath $exe -Destination $installed -Force
"INSTALL : $installed"

$desktop = [Environment]::GetFolderPath('Desktop')
$lnkPath = Join-Path $desktop 'C 盘清理.lnk'
try {
    $ws  = New-Object -ComObject WScript.Shell
    $lnk = $ws.CreateShortcut($lnkPath)
    $lnk.TargetPath        = $installed
    $lnk.WorkingDirectory  = $installDir
    $lnk.IconLocation      = "$installed,0"
    $lnk.Description       = 'CareDisk · C 盘安全清理'
    $lnk.WindowStyle       = 1
    $lnk.Save()
    "SHORTCUT: $lnkPath"
}
catch {
    "SHORTCUT FAILED: $($_.Exception.Message)"
}

"--- verify ---"
if (Test-Path -LiteralPath $lnkPath) {
    $sh = New-Object -ComObject WScript.Shell
    $sc = $sh.CreateShortcut($lnkPath)
    "target : $($sc.TargetPath)"
    "icon   : $($sc.IconLocation)"
    "exists : $(Test-Path -LiteralPath $sc.TargetPath)"
}
'DONE'
