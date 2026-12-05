#Requires -Version 5.1
<#
  CareDisk · C 盘安全清理（Apple 风格 UI）
  ------------------------------------------------------------
  安全设计：
    1. 只清理下方 8 个白名单缓存目录，绝不触碰用户文档 / Windows 系统目录 / 注册表
    2. 每次删除前逐项做路径校验（必须在白名单根内，且不得等于受保护目录）
    3. 跳过符号链接（junction / symlink），不会顺着链接删到别处
    4. 被占用、无权限的文件自动跳过，不中断、不报错弹窗
    5. 永久删除前必须二次确认；每次清理写日志，可追溯
  用法：
    powershell -ExecutionPolicy Bypass -File CareDisk.ps1
    powershell -ExecutionPolicy Bypass -File CareDisk.ps1 -SelfTest
#>
param([switch]$SelfTest)

$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

# ============================================================
# 基础工具
# ============================================================
function New-Brush([string]$hex) {
    return [System.Windows.Media.BrushConverter]::new().ConvertFromString($hex)
}

function Format-Size([double]$bytes) {
    if ($bytes -ge 1GB) { return ('{0:N2} GB' -f ($bytes / 1GB)) }
    if ($bytes -ge 1MB) { return ('{0:N1} MB' -f ($bytes / 1MB)) }
    if ($bytes -ge 1KB) { return ('{0:N0} KB' -f ($bytes / 1KB)) }
    return ('{0:N0} B' -f $bytes)
}

function Test-IsAdmin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $pr = [Security.Principal.WindowsPrincipal]::new($id)
        return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

# 不用 Test-Path：受限目录会抛「拒绝访问」，这里只想知道存不存在
function Test-Exists([string]$p) {
    if ([string]::IsNullOrWhiteSpace($p)) { return $false }
    try {
        if ([IO.Directory]::Exists($p)) { return $true }
        return [IO.File]::Exists($p)
    } catch { return $false }
}

$script:ScriptPath = $PSCommandPath
$script:IsAdmin    = Test-IsAdmin

# ============================================================
# 目标定义（唯一允许删除的白名单）
# ============================================================
function Get-BrowserCachePaths {
    $paths = New-Object System.Collections.ArrayList
    $roots = @(
        (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\User Data'),
        (Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data')
    )
    foreach ($root in $roots) {
        if (-not (Test-Exists $root)) { continue }
        $profiles = Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction SilentlyContinue
        foreach ($prof in $profiles) {
            foreach ($sub in @('Cache', 'Code Cache', 'GPUCache', 'Service Worker\CacheStorage')) {
                $p = Join-Path $prof.FullName $sub
                if (Test-Exists $p) { [void]$paths.Add($p) }
            }
        }
    }
    return @($paths)
}

function Get-CleanTargets {
    $tempPath = $env:TEMP
    if ([string]::IsNullOrWhiteSpace($tempPath)) { $tempPath = [IO.Path]::GetTempPath() }
    $tempPath = $tempPath.TrimEnd('\')
    $la  = $env:LOCALAPPDATA
    $win = $env:SystemRoot
    if ([string]::IsNullOrWhiteSpace($win)) { $win = 'C:\Windows' }

    $defs = @(
        @{ Id = 'user-temp';   Name = '用户临时文件';      Desc = '应用运行时产生的临时数据';                     Paths = @($tempPath);                                                Mode = 'contents'; Filter = $null;   Admin = $false }
        @{ Id = 'sys-temp';    Name = '系统临时文件';      Desc = 'Windows 临时目录';                             Paths = @((Join-Path $win 'Temp'));                                  Mode = 'contents'; Filter = $null;   Admin = $true  }
        @{ Id = 'recycle';     Name = '回收站';            Desc = '已删除但仍占用磁盘空间的文件';                 Paths = @();                                                         Mode = 'recycle';  Filter = $null;   Admin = $false }
        @{ Id = 'wu-download'; Name = 'Windows 更新缓存';  Desc = '已安装更新的下载残留与分发缓存';               Paths = @((Join-Path $win 'SoftwareDistribution\Download'), (Join-Path $win 'ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization')); Mode = 'contents'; Filter = $null; Admin = $true }
        @{ Id = 'browser';     Name = '浏览器缓存';        Desc = 'Edge / Chrome 网页缓存（建议先关闭浏览器）';   Paths = @(Get-BrowserCachePaths);                                    Mode = 'contents'; Filter = $null;   Admin = $false }
        @{ Id = 'crash';       Name = '崩溃转储文件';      Desc = '程序崩溃时生成的内存转储';                     Paths = @((Join-Path $win 'Minidump'), (Join-Path $la 'CrashDumps')); Mode = 'contents'; Filter = $null;   Admin = $true  }
        @{ Id = 'prefetch';    Name = '预读取缓存';        Desc = 'Windows 启动加速记录（会自动重建）';           Paths = @((Join-Path $win 'Prefetch'));                              Mode = 'files';    Filter = '*.pf'; Admin = $true  }
    )

    $out = New-Object System.Collections.ArrayList
    foreach ($d in $defs) { [void]$out.Add([pscustomobject]$d) }
    return @($out)
}

$script:Targets     = Get-CleanTargets
$script:AllowedRoots = @()
foreach ($t in $script:Targets) {
    foreach ($p in $t.Paths) {
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        try { $script:AllowedRoots += [IO.Path]::GetFullPath($p).TrimEnd('\').ToLowerInvariant() } catch { }
    }
}
$script:AllowedRoots = @($script:AllowedRoots | Select-Object -Unique)

$script:Forbidden = @(
    'C:', 'C:\', 'C:\Windows', 'C:\Windows\System32', 'C:\Windows\SysWOW64',
    'C:\Windows\WinSxS', 'C:\Program Files', 'C:\Program Files (x86)',
    'C:\ProgramData', 'C:\Users', $env:USERPROFILE,
    'C:\Users\Public', "$env:USERPROFILE\Desktop", "$env:USERPROFILE\Documents",
    "$env:USERPROFILE\Downloads", "$env:USERPROFILE\Pictures", "$env:USERPROFILE\Videos"
) | Where-Object { $_ } | ForEach-Object { ([IO.Path]::GetFullPath($_)).TrimEnd('\').ToLowerInvariant() }

function Test-SafePath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    try { $full = [IO.Path]::GetFullPath($Path).TrimEnd('\').ToLowerInvariant() } catch { return $false }
    if ($full.Length -lt 10) { return $false }
    if ($script:Forbidden -contains $full) { return $false }
    foreach ($root in $script:AllowedRoots) {
        if ($full -eq $root -or $full.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

# ============================================================
# 扫描 / 清理引擎
# ============================================================
function Get-RecycleBinSize {
    # 直接量 C:\$Recycle.Bin 的实际占用，避免 Shell COM 在受限环境下不可用
    $root = 'C:\$Recycle.Bin'
    if (-not (Test-Exists $root)) { return [int64]0 }
    try {
        $m = Get-ChildItem -LiteralPath $root -Recurse -Force -File -ErrorAction SilentlyContinue |
             Measure-Object -Property Length -Sum
        if ($m -and $null -ne $m.Sum) { return [int64]$m.Sum }
    } catch { }
    return [int64]0
}

function Get-TargetSize($Target) {
    if ($Target.Mode -eq 'recycle') { return (Get-RecycleBinSize) }
    $total = [double]0
    foreach ($p in $Target.Paths) {
        if (-not (Test-Exists $p)) { continue }
        try {
            if ($Target.Mode -eq 'files') {
                $m = Get-ChildItem -LiteralPath $p -Filter $Target.Filter -File -Force -ErrorAction SilentlyContinue |
                     Measure-Object -Property Length -Sum
            } else {
                $m = Get-ChildItem -LiteralPath $p -Recurse -Force -File -ErrorAction SilentlyContinue |
                     Measure-Object -Property Length -Sum
            }
            if ($m -and $null -ne $m.Sum) { $total += $m.Sum }
        } catch { }
    }
    return [int64]$total
}

function Clear-Target($Target) {
    $before = Get-TargetSize -Target $Target
    if ($before -le 0) {
        return [pscustomobject]@{ Freed = [int64]0; Remaining = [int64]0; Paths = 0 }
    }

    if ($Target.Mode -eq 'recycle') {
        try { Clear-RecycleBin -DriveLetter C -Force -ErrorAction Stop } catch { }
        $after = Get-RecycleBinSize
        $freed = [int64]($before - $after)
        if ($freed -lt 0) { $freed = [int64]0 }
        return [pscustomobject]@{ Freed = $freed; Remaining = $after; Paths = 1 }
    }

    $touched = 0
    foreach ($p in $Target.Paths) {
        if (-not (Test-Exists $p)) { continue }
        if (-not (Test-SafePath $p)) { continue }
        $touched++

        if ($Target.Mode -eq 'files') {
            $items = Get-ChildItem -LiteralPath $p -Filter $Target.Filter -File -Force -ErrorAction SilentlyContinue
            foreach ($f in $items) {
                if (($f.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                try { [IO.File]::Delete($f.FullName) } catch { }
            }
        } else {
            $items = Get-ChildItem -LiteralPath $p -Force -ErrorAction SilentlyContinue
            foreach ($it in $items) {
                if (($it.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                try { Remove-Item -LiteralPath $it.FullName -Recurse -Force -ErrorAction Stop } catch { }
            }
        }
    }

    $after = Get-TargetSize -Target $Target
    $freed = [int64]($before - $after)
    if ($freed -lt 0) { $freed = [int64]0 }
    return [pscustomobject]@{ Freed = $freed; Remaining = $after; Paths = $touched }
}

# ============================================================
# 日志
# ============================================================
$script:LogDir  = Join-Path $env:LOCALAPPDATA 'CareDisk\logs'
$script:LogFile = Join-Path $script:LogDir ('clean-{0}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
if (-not (Test-Exists $script:LogDir)) { New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null }

function Write-Log([string]$Text) {
    try {
        $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Text
        Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch { }
}

Write-Log ('启动 | 管理员={0} | 白名单={1} 项' -f $script:IsAdmin, $script:Targets.Count)

# ============================================================
# 自检模式（不开窗口，只跑引擎）
# ============================================================
if ($SelfTest) {
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add('=== CareDisk SelfTest ===')
    [void]$lines.Add(('Admin   : {0}' -f $script:IsAdmin))
    [void]$lines.Add(('LogFile : {0}' -f $script:LogFile))
    [void]$lines.Add('')
    [void]$lines.Add(('{0,-12} {1,12}  {2}' -f 'ID', 'SIZE', 'PATH'))
    [void]$lines.Add('-' * 78)
    foreach ($t in $script:Targets) {
        $s = Get-TargetSize -Target $t
        $p = if ($t.Paths.Count -gt 0) { $t.Paths -join ' | ' } else { '(回收站)' }
        [void]$lines.Add(('{0,-12} {1,12}  {2}' -f $t.Id, (Format-Size $s), $p))
    }
    [void]$lines.Add('')
    [void]$lines.Add(('SafePath C:\Windows                : {0}' -f (Test-SafePath 'C:\Windows')))
    [void]$lines.Add(('SafePath C:\Windows\System32       : {0}' -f (Test-SafePath 'C:\Windows\System32')))
    [void]$lines.Add(('SafePath C:\Users\Public           : {0}' -f (Test-SafePath 'C:\Users\Public')))
    [void]$lines.Add(('SafePath USERPROFILE               : {0}' -f (Test-SafePath $env:USERPROFILE)))
    [void]$lines.Add(('SafePath user-temp child           : {0}' -f (Test-SafePath (Join-Path $env:TEMP 'cd_probe'))))
    [void]$lines.Add(('SafePath win-temp child            : {0}' -f (Test-SafePath (Join-Path $env:SystemRoot 'Temp\probe'))))
    [void]$lines.Add(('SafePath 越权路径 C:\Windows\x      : {0}' -f (Test-SafePath 'C:\Windows\x')))
    [void]$lines.Add('')
    [void]$lines.Add('DONE')
    Write-Output ($lines -join "`r`n")
    exit
}

# ============================================================
# 界面
# ============================================================
# 隐藏后台控制台窗口，只留 WPF 窗口
try {
    $sig = '[DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow(); [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);'
    $cui = Add-Type -MemberDefinition $sig -Name 'ConsoleHide' -Namespace 'CareDisk' -PassThru -ErrorAction Stop
    [void]$cui::ShowWindow($cui::GetConsoleWindow(), 0)
} catch { }

$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="CareDisk" Width="980" Height="684"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        ResizeMode="NoResize" WindowStartupLocation="CenterScreen"
        FontFamily="Segoe UI" UseLayoutRounding="True" SnapsToDevicePixels="True"
        TextOptions.TextFormattingMode="Ideal">

  <Window.Resources>
    <SolidColorBrush x:Key="Ink"    Color="#1D1D1F"/>
    <SolidColorBrush x:Key="Sub"    Color="#86868B"/>
    <SolidColorBrush x:Key="Accent" Color="#0071E3"/>
    <SolidColorBrush x:Key="Hair"   Color="#E8E8ED"/>

    <Style x:Key="Check" TargetType="CheckBox">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <Border x:Name="box" Width="20" Height="20" CornerRadius="6"
                    BorderThickness="1.5" BorderBrush="#C7C7CC" Background="#FFFFFF">
              <TextBlock x:Name="tick" Text="&#x2713;" FontSize="12" FontWeight="Bold"
                         Foreground="#FFFFFF" HorizontalAlignment="Center" VerticalAlignment="Center"
                         Visibility="Collapsed" Margin="0,-1,0,0"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="box"  Property="Background"  Value="#0071E3"/>
                <Setter TargetName="box"  Property="BorderBrush" Value="#0071E3"/>
                <Setter TargetName="tick" Property="Visibility"  Value="Visible"/>
              </Trigger>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="box" Property="BorderBrush" Value="#0071E3"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="BtnPrimary" TargetType="Button">
      <Setter Property="Foreground" Value="#FFFFFF"/>
      <Setter Property="Background" Value="#0071E3"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Padding" Value="20,9"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" CornerRadius="11" Background="{TemplateBinding Background}"
                    Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#0A7AEA"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#0062C4"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="bd" Property="Background" Value="#BFD9F5"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="BtnGhost" TargetType="Button">
      <Setter Property="Foreground" Value="#1D1D1F"/>
      <Setter Property="Background" Value="#FFFFFF"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Padding" Value="16,9"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" CornerRadius="11" Background="{TemplateBinding Background}"
                    BorderBrush="#DCDCE1" BorderThickness="1" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#F2F2F7"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#E8E8ED"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="bd" Property="Opacity" Value="0.45"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="BtnDot" TargetType="Button">
      <Setter Property="Width" Value="12"/>
      <Setter Property="Height" Value="12"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid Width="12" Height="12" Background="Transparent">
              <Ellipse x:Name="e" Fill="{TemplateBinding Background}" Width="12" Height="12"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="e" Property="Opacity" Value="0.7"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="6"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" IsDirectionReversed="True">
                <Track.Thumb>
                  <Thumb>
                    <Thumb.Template>
                      <ControlTemplate TargetType="Thumb">
                        <Border CornerRadius="3" Background="#CFCFD6" Margin="1,0,0,0"/>
                      </ControlTemplate>
                    </Thumb.Template>
                  </Thumb>
                </Track.Thumb>
              </Track>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>

  <Grid Margin="18">
    <Border x:Name="Shell" CornerRadius="20" Background="#F5F5F7"
            BorderBrush="#DCDCE1" BorderThickness="1">
      <Border.Effect>
        <DropShadowEffect BlurRadius="34" ShadowDepth="10" Direction="270" Opacity="0.24" Color="#000000"/>
      </Border.Effect>

      <Grid>
        <Grid.RowDefinitions>
          <RowDefinition Height="46"/>
          <RowDefinition Height="*"/>
          <RowDefinition Height="84"/>
        </Grid.RowDefinitions>

        <!-- 标题栏 -->
        <Grid x:Name="TitleBar" Grid.Row="0">
          <StackPanel Orientation="Horizontal" VerticalAlignment="Center" Margin="16,0,0,0">
            <Button x:Name="DotRed"    Style="{StaticResource BtnDot}" Background="#FF5F57" Margin="0,0,8,0"/>
            <Button x:Name="DotYellow" Style="{StaticResource BtnDot}" Background="#FEBC2E" Margin="0,0,8,0" IsEnabled="False"/>
            <Button x:Name="DotGreen"  Style="{StaticResource BtnDot}" Background="#28C840" IsEnabled="False"/>
            <TextBlock Text="CareDisk" FontSize="13" FontWeight="SemiBold" Foreground="#1D1D1F"
                       VerticalAlignment="Center" Margin="14,0,0,0"/>
            <TextBlock Text="C 盘清理" FontSize="12" Foreground="#98989D"
                       VerticalAlignment="Center" Margin="8,1,0,0"/>
          </StackPanel>

          <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,16,0">
            <Border x:Name="AdminTag" Background="#E7F9EC" CornerRadius="8" Padding="10,4"
                    Visibility="Collapsed" Margin="0,0,8,0">
              <TextBlock Text="已获管理员权限" FontSize="11.5" Foreground="#1B8E3C"/>
            </Border>
            <Button x:Name="AdminBtn" Style="{StaticResource BtnGhost}" Content="以管理员身份重启"
                    FontSize="11.5" Padding="12,5" Visibility="Collapsed"/>
          </StackPanel>
        </Grid>

        <!-- 内容区 -->
        <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled"
                      Padding="0,0,10,0" Margin="0,0,6,0">
          <StackPanel Margin="22,4,14,6">

            <!-- 磁盘卡片 -->
            <Border Background="#FFFFFF" CornerRadius="16" BorderBrush="#E8E8ED" BorderThickness="1"
                    Padding="22,18" Margin="0,0,0,12">
              <Grid>
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="*"/>
                  <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>

                <StackPanel VerticalAlignment="Center">
                  <TextBlock Text="C: 系统盘" FontSize="12.5" Foreground="#86868B"/>
                  <TextBlock x:Name="DiskUsed" Text="—" FontSize="30" FontWeight="SemiBold"
                             Foreground="#1D1D1F" Margin="0,2,0,0"/>
                  <TextBlock x:Name="DiskSub" Text="正在读取磁盘信息…" FontSize="12"
                             Foreground="#86868B" Margin="0,4,0,0"/>
                  <Border x:Name="DiskTrack" Height="6" Background="#EDEDF2" CornerRadius="3"
                          Margin="0,14,0,0" MaxWidth="520">
                    <Border x:Name="DiskBar" Width="0" Background="#0071E3" CornerRadius="3"
                            HorizontalAlignment="Left"/>
                  </Border>
                </StackPanel>

                <Grid Grid.Column="1" Width="96" Height="96" Margin="20,0,0,0">
                  <Ellipse Width="82" Height="82" Stroke="#E9E9EE" StrokeThickness="10"
                           HorizontalAlignment="Center" VerticalAlignment="Center"/>
                  <Path x:Name="RingArc" Stroke="#0071E3" StrokeThickness="10"
                        StrokeStartLineCap="Round" StrokeEndLineCap="Round"
                        HorizontalAlignment="Left" VerticalAlignment="Top"/>
                  <TextBlock x:Name="RingPct" Text="—" FontSize="16" FontWeight="SemiBold"
                             Foreground="#1D1D1F" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                </Grid>
              </Grid>
            </Border>

            <!-- 可清理项目 -->
            <Border Background="#FFFFFF" CornerRadius="16" BorderBrush="#E8E8ED" BorderThickness="1"
                    Padding="10,10,10,10">
              <Grid>
                <Grid.RowDefinitions>
                  <RowDefinition Height="Auto"/>
                  <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>

                <Grid Margin="10,4,10,6">
                  <TextBlock Text="可清理项目" FontSize="13" FontWeight="SemiBold" Foreground="#1D1D1F"/>
                  <TextBlock x:Name="ListHint" Text="勾选后点击「立即清理」" FontSize="11.5"
                             Foreground="#86868B" HorizontalAlignment="Right" VerticalAlignment="Center"/>
                </Grid>

                <ScrollViewer x:Name="ListScroll" Grid.Row="1" VerticalScrollBarVisibility="Auto"
                              HorizontalScrollBarVisibility="Disabled" MaxHeight="378">
                  <StackPanel x:Name="TargetList" Margin="0,0,4,0"/>
                </ScrollViewer>
              </Grid>
            </Border>

            <TextBlock Text="仅清理缓存与临时文件，不会改动个人文档、程序与系统设置。被占用的文件会自动跳过。"
                       FontSize="11" Foreground="#86868B" Margin="6,12,0,0" TextWrapping="Wrap"/>
          </StackPanel>
        </ScrollViewer>

        <!-- 底部操作栏 -->
        <Grid Grid.Row="2" Margin="22,0,22,18">
          <StackPanel VerticalAlignment="Center">
            <TextBlock x:Name="Status" Text="就绪" FontSize="12.5" Foreground="#6E6E73"/>
            <Border Height="4" Width="260" Background="#E9E9EE" CornerRadius="2"
                    HorizontalAlignment="Left" Margin="0,9,0,0">
              <Border x:Name="ProgBar" Width="0" Background="#0071E3" CornerRadius="2"
                      HorizontalAlignment="Left"/>
            </Border>
          </StackPanel>

          <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
            <Button x:Name="BtnLog"   Style="{StaticResource BtnGhost}" Content="清理记录" Margin="0,0,8,0"/>
            <Button x:Name="BtnAll"   Style="{StaticResource BtnGhost}" Content="全选" Margin="0,0,8,0"/>
            <Button x:Name="BtnScan"  Style="{StaticResource BtnGhost}" Content="重新扫描" Margin="0,0,8,0"/>
            <Button x:Name="BtnClean" Style="{StaticResource BtnPrimary}" Content="立即清理" IsEnabled="False"/>
          </StackPanel>
        </Grid>

        <!-- 确认遮罩 -->
        <Border x:Name="Overlay" Grid.RowSpan="3" CornerRadius="20" Background="#66000000"
                Visibility="Collapsed">
          <Border Background="#FFFFFF" CornerRadius="18" Width="400" Padding="24"
                  HorizontalAlignment="Center" VerticalAlignment="Center">
            <Border.Effect>
              <DropShadowEffect BlurRadius="30" ShadowDepth="8" Direction="270" Opacity="0.22" Color="#000000"/>
            </Border.Effect>
            <StackPanel>
              <TextBlock Text="确认清理？" FontSize="17" FontWeight="SemiBold" Foreground="#1D1D1F"/>
              <TextBlock x:Name="ConfirmText" Text="" FontSize="12.5" Foreground="#86868B"
                         Margin="0,10,0,0" TextWrapping="Wrap" LineHeight="19"/>
              <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,22,0,0">
                <Button x:Name="BtnCancel"  Style="{StaticResource BtnGhost}" Content="取消" Margin="0,0,8,0"/>
                <Button x:Name="BtnConfirm" Style="{StaticResource BtnPrimary}" Content="清理"
                        Background="#FF3B30"/>
              </StackPanel>
            </StackPanel>
          </Border>
        </Border>

      </Grid>
    </Border>
  </Grid>
</Window>
'@

$reader = [System.Xml.XmlReader]::Create([System.IO.StringReader]::new($xaml))
$window = [System.Windows.Markup.XamlReader]::Load($reader)
$window.Topmost = $false

# ---- 控件引用 ----
$ui = @{}
foreach ($n in 'Shell','TitleBar','DotRed','DotYellow','DotGreen','AdminTag','AdminBtn',
               'DiskUsed','DiskSub','DiskTrack','DiskBar','RingArc','RingPct',
               'TargetList','ListScroll','ListHint','Status','ProgBar',
               'BtnLog','BtnAll','BtnScan','BtnClean',
               'Overlay','ConfirmText','BtnCancel','BtnConfirm') {
    $ui[$n] = $window.FindName($n)
}

# 窗口高度 = 固定区域 + 列表完整高度，按屏幕可用高度封顶
$wa   = [System.Windows.SystemParameters]::WorkArea
$cap  = [double]$wa.Height - 60
$need = [double]($script:Targets.Count * 56 + 6)
$winH = [Math]::Min(404 + $need, $cap)
if ($winH -lt 560) { $winH = 560 }
$window.Height = $winH
if ($ui['ListScroll']) { $ui['ListScroll'].MaxHeight = [Math]::Max(150, $winH - 404) }

$script:Window    = $window
$script:Ui        = $ui
$script:Checks    = @{}
$script:SizeLabel = @{}
$script:Sizes     = @{}
$script:UiReady   = $false
$script:Busy      = $false
$script:ScanIndex = 0
$script:CleanQueue = @()
$script:CleanIndex = 0
$script:FreedTotal = [int64]0

$cInk   = New-Brush '#1D1D1F'
$cSub   = New-Brush '#86868B'
$cAcc   = New-Brush '#0071E3'
$cWarn  = New-Brush '#FF9F0A'
$cBad   = New-Brush '#FF3B30'
$cHover = New-Brush '#F5F5F7'
$cNone  = [System.Windows.Media.Brushes]::Transparent

# ============================================================
# 环形进度
# ============================================================
function Set-Ring([double]$frac) {
    $c = 48.0
    $r = 41.0
    if ($frac -lt 0.002) { $frac = 0.002 }
    if ($frac -gt 0.999) { $frac = 0.999 }
    $a1 = (-90.0) * [Math]::PI / 180
    $a2 = (-90.0 + 360.0 * $frac) * [Math]::PI / 180
    $x1 = [Math]::Round($c + $r * [Math]::Cos($a1), 2)
    $y1 = [Math]::Round($c + $r * [Math]::Sin($a1), 2)
    $x2 = [Math]::Round($c + $r * [Math]::Cos($a2), 2)
    $y2 = [Math]::Round($c + $r * [Math]::Sin($a2), 2)
    $large = 0
    if ($frac -gt 0.5) { $large = 1 }
    $geo = 'M {0},{1} A {2},{2} 0 {3} 1 {4},{5}' -f $x1, $y1, $r, $large, $x2, $y2
    $ui['RingArc'].Data = [System.Windows.Media.Geometry]::Parse($geo)
    if ($frac -ge 0.9)      { $ui['RingArc'].Stroke = $cBad }
    elseif ($frac -ge 0.78) { $ui['RingArc'].Stroke = $cWarn }
    else                    { $ui['RingArc'].Stroke = $cAcc }
}

function Update-DiskInfo {
    try {
        $d = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='C:'" -ErrorAction Stop
        $total = [double]$d.Size
        $free  = [double]$d.FreeSpace
        if ($total -le 0) { return }
        $used = $total - $free
        $frac = $used / $total
        $ui['DiskUsed'].Text = '已用 ' + (Format-Size $used)
        $ui['DiskSub'].Text  = '共 {0}   ·   可用 {1}' -f (Format-Size $total), (Format-Size $free)
        $ui['RingPct'].Text  = '{0:N0}%' -f ($frac * 100)
        Set-Ring $frac
        $w = $ui['DiskTrack'].ActualWidth
        if ($w -le 0) { $w = 420 }
        $ui['DiskBar'].Width = [Math]::Max(0, [Math]::Round($w * $frac, 1))
    } catch { }
}

# ============================================================
# 列表行
# ============================================================
function Add-TargetRow($Target) {
    $row = [System.Windows.Controls.Border]::new()
    $row.CornerRadius = [System.Windows.CornerRadius]::new(10)
    $row.Padding      = [System.Windows.Thickness]::new(10, 7, 12, 7)
    $row.Margin       = [System.Windows.Thickness]::new(0, 1, 0, 1)
    $row.Height       = 54
    $row.Background   = $cNone
    $row.Cursor       = [System.Windows.Input.Cursors]::Hand

    $grid = [System.Windows.Controls.Grid]::new()
    $c0 = [System.Windows.Controls.ColumnDefinition]::new(); $c0.Width = [System.Windows.GridLength]::new(0, [System.Windows.GridUnitType]::Auto)
    $c1 = [System.Windows.Controls.ColumnDefinition]::new(); $c1.Width = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)
    $c2 = [System.Windows.Controls.ColumnDefinition]::new(); $c2.Width = [System.Windows.GridLength]::new(0, [System.Windows.GridUnitType]::Auto)
    [void]$grid.ColumnDefinitions.Add($c0)
    [void]$grid.ColumnDefinitions.Add($c1)
    [void]$grid.ColumnDefinitions.Add($c2)

    $cb = [System.Windows.Controls.CheckBox]::new()
    $cb.Style    = $window.FindResource('Check')
    $cb.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
    $cb.Margin   = [System.Windows.Thickness]::new(2, 0, 12, 0)
    [System.Windows.Controls.Grid]::SetColumn($cb, 0)

    $sp = [System.Windows.Controls.StackPanel]::new()
    $sp.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
    [System.Windows.Controls.Grid]::SetColumn($sp, 1)

    $tName = [System.Windows.Controls.TextBlock]::new()
    $tName.Text = $Target.Name
    $tName.FontSize = 14
    $tName.Foreground = $cInk

    $desc = $Target.Desc
    if ($Target.Admin -and (-not $script:IsAdmin)) { $desc = $desc + '  ·  需管理员权限' }

    $tDesc = [System.Windows.Controls.TextBlock]::new()
    $tDesc.Text = $desc
    $tDesc.FontSize = 11.5
    $tDesc.Foreground = $cSub
    $tDesc.Margin = [System.Windows.Thickness]::new(0, 2, 0, 0)

    [void]$sp.Children.Add($tName)
    [void]$sp.Children.Add($tDesc)

    $tSize = [System.Windows.Controls.TextBlock]::new()
    $tSize.Text = '待扫描'
    $tSize.FontSize = 13
    $tSize.Foreground = $cSub
    $tSize.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
    $tSize.Margin = [System.Windows.Thickness]::new(12, 0, 4, 0)
    [System.Windows.Controls.Grid]::SetColumn($tSize, 2)

    [void]$grid.Children.Add($cb)
    [void]$grid.Children.Add($sp)
    [void]$grid.Children.Add($tSize)
    $row.Child = $grid

    $row.Add_MouseEnter({ param($s, $e) $s.Background = $cHover })
    $row.Add_MouseLeave({ param($s, $e) $s.Background = $cNone })
    $row.Add_MouseLeftButtonUp({ param($s, $e) $cb.IsChecked = -not $cb.IsChecked }.GetNewClosure())

    $cb.Add_Checked({ if ($script:UiReady) { Update-Selection } })
    $cb.Add_Unchecked({ if ($script:UiReady) { Update-Selection } })

    $script:Checks[$Target.Id]    = $cb
    $script:SizeLabel[$Target.Id] = $tSize
    [void]$ui['TargetList'].Children.Add($row)
}

function Update-Selection {
    $sum = [int64]0
    $n = 0
    foreach ($t in $script:Targets) {
        if ($script:Checks[$t.Id].IsChecked) {
            $n++
            if ($script:Sizes.ContainsKey($t.Id)) { $sum += [int64]$script:Sizes[$t.Id] }
        }
    }
    if ($n -gt 0) {
        $ui['ListHint'].Text = '已选 {0} 项  ·  约 {1}' -f $n, (Format-Size $sum)
    } else {
        $ui['ListHint'].Text = '勾选后点击「立即清理」'
    }
    $ui['BtnClean'].Content  = if ($n -gt 0) { '清理 {0} 项' -f $n } else { '立即清理' }
    $ui['BtnClean'].IsEnabled = ($n -gt 0 -and -not $script:Busy)
}

# ============================================================
# 扫描流程（逐项推进，界面不冻结）
# ============================================================
$script:ScanTimer = [System.Windows.Threading.DispatcherTimer]::new()
$script:ScanTimer.Interval = [TimeSpan]::FromMilliseconds(40)

function Step-Scan {
    if ($script:ScanIndex -ge $script:Targets.Count) {
        $script:ScanTimer.Stop()
        $script:Scanning = $false
        $script:Busy = $false
        $ui['ProgBar'].Width = 260
        $ui['BtnScan'].IsEnabled = $true
        $ui['BtnAll'].IsEnabled  = $true
        Update-Selection
        $total = [int64]0
        foreach ($t in $script:Targets) { if ($script:Sizes.ContainsKey($t.Id)) { $total += $script:Sizes[$t.Id] } }
        $ui['Status'].Text = '扫描完成  ·  可释放约 {0}' -f (Format-Size $total)
        Write-Log ('扫描完成 | 合计 {0}' -f (Format-Size $total))
        return
    }

    $t = $script:Targets[$script:ScanIndex]
    $sz = [int64]0
    try { $sz = Get-TargetSize -Target $t } catch { $sz = [int64]0 }
    $script:Sizes[$t.Id] = $sz
    $label = $script:SizeLabel[$t.Id]
    $label.Text = Format-Size $sz
    if ($sz -gt 0) { $label.Foreground = $cInk } else { $label.Foreground = $cSub }

    $script:ScanIndex++
    $ui['Status'].Text = '正在扫描 {0}/{1}  ·  {2}' -f $script:ScanIndex, $script:Targets.Count, $t.Name
    $ui['ProgBar'].Width = [Math]::Max(8, 260 * ($script:ScanIndex / [double]$script:Targets.Count))
}

function Start-Scan {
    if ($script:Busy) { return }
    $script:Busy = $true
    $script:Scanning = $true
    $script:ScanIndex = 0
    $script:Sizes = @{}
    foreach ($t in $script:Targets) { $script:SizeLabel[$t.Id].Text = '扫描中…'; $script:SizeLabel[$t.Id].Foreground = $cSub }
    $ui['BtnScan'].IsEnabled = $false
    $ui['BtnClean'].IsEnabled = $false
    $ui['BtnAll'].IsEnabled = $false
    $ui['ProgBar'].Width = 0
    $ui['Status'].Text = '正在扫描…'
    Update-DiskInfo
    $script:ScanTimer.Start()
}

$script:ScanTimer.Add_Tick({ Step-Scan })

# ============================================================
# 清理流程
# ============================================================
$script:CleanTimer = [System.Windows.Threading.DispatcherTimer]::new()
$script:CleanTimer.Interval = [TimeSpan]::FromMilliseconds(40)

function Step-Clean {
    if ($script:CleanIndex -ge $script:CleanQueue.Count) {
        $script:CleanTimer.Stop()
        $script:Busy = $false
        $ui['BtnScan'].IsEnabled = $true
        $ui['BtnAll'].IsEnabled  = $true
        $ui['ProgBar'].Width = 260
        $ui['Status'].Text = '清理完成  ·  释放 {0}' -f (Format-Size $script:FreedTotal)
        Write-Log ('清理完成 | 合计释放 {0}' -f (Format-Size $script:FreedTotal))
        Update-DiskInfo
        Start-Scan
        return
    }

    $t = $script:CleanQueue[$script:CleanIndex]
    $r = $null
    try {
        $r = Clear-Target -Target $t
    } catch {
        Write-Log ('清理异常 | {0} | {1}' -f $t.Id, $_.Exception.Message)
    }
    if ($null -eq $r) { $r = [pscustomobject]@{ Freed = [int64]0; Remaining = [int64]0; Paths = 0 } }

    $script:FreedTotal += [int64]$r.Freed
    Write-Log ('清理 | {0} | 释放 {1} | 残留 {2} | 路径 {3}' -f $t.Id, (Format-Size $r.Freed), (Format-Size $r.Remaining), ($t.Paths -join '; '))
    $script:SizeLabel[$t.Id].Text = '已释放 ' + (Format-Size $r.Freed)
    $script:SizeLabel[$t.Id].Foreground = New-Brush '#34C759'

    $script:CleanIndex++
    $ui['Status'].Text = '正在清理 {0}/{1}  ·  {2}' -f $script:CleanIndex, $script:CleanQueue.Count, $t.Name
    $ui['ProgBar'].Width = [Math]::Max(8, 260 * ($script:CleanIndex / [double]$script:CleanQueue.Count))
}

$script:CleanTimer.Add_Tick({ Step-Clean })

function Start-Clean {
    $queue = @()
    foreach ($t in $script:Targets) { if ($script:Checks[$t.Id].IsChecked) { $queue += $t } }
    if ($queue.Count -eq 0) { return }

    $script:CleanQueue = $queue
    $script:CleanIndex = 0
    $script:FreedTotal = [int64]0
    $script:Busy = $true
    $ui['BtnScan'].IsEnabled = $false
    $ui['BtnClean'].IsEnabled = $false
    $ui['BtnAll'].IsEnabled = $false
    $ui['ProgBar'].Width = 0
    $ui['Status'].Text = '准备清理…'
    Write-Log ('开始清理 | {0} 项' -f $queue.Count)
    $script:CleanTimer.Start()
}

# ============================================================
# 事件绑定
# ============================================================
$ui['DotRed'].Add_Click({ [void]$script:ScanTimer.Stop(); [void]$script:CleanTimer.Stop(); $script:Window.Close() })
$ui['TitleBar'].Add_MouseLeftButtonDown({ param($s, $e) try { $script:Window.DragMove() } catch { } })

$ui['BtnScan'].Add_Click({ Start-Scan })
$ui['BtnAll'].Add_Click({
    if ($script:Busy) { return }
    $all = $true
    foreach ($t in $script:Targets) { if (-not $script:Checks[$t.Id].IsChecked) { $all = $false } }
    foreach ($t in $script:Targets) { $script:Checks[$t.Id].IsChecked = (-not $all) }
    $ui['BtnAll'].Content = if ($all) { '全选' } else { '全不选' }
    Update-Selection
})

$ui['BtnClean'].Add_Click({
    if ($script:Busy) { return }
    $sel = @()
    $sum = [int64]0
    foreach ($t in $script:Targets) {
        if ($script:Checks[$t.Id].IsChecked) {
            $sel += $t
            if ($script:Sizes.ContainsKey($t.Id)) { $sum += [int64]$script:Sizes[$t.Id] }
        }
    }
    if ($sel.Count -eq 0) { return }
    $names = ($sel | ForEach-Object { $_.Name }) -join '、'
    $ui['ConfirmText'].Text = ("将永久删除 {0} 项（约 {1}）：`n{2}`n`n被占用的文件会自动跳过，此操作不可撤销。" -f $sel.Count, (Format-Size $sum), $names)
    $ui['Overlay'].Visibility = [System.Windows.Visibility]::Visible
})

$ui['BtnCancel'].Add_Click({ $ui['Overlay'].Visibility = [System.Windows.Visibility]::Collapsed })
$ui['BtnConfirm'].Add_Click({ $ui['Overlay'].Visibility = [System.Windows.Visibility]::Collapsed; Start-Clean })

$ui['BtnLog'].Add_Click({
    try { Start-Process -FilePath 'explorer.exe' -ArgumentList ('"{0}"' -f $script:LogDir) } catch { }
})

$ui['AdminBtn'].Add_Click({
    try {
        Start-Process -FilePath 'powershell.exe' `
            -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $script:ScriptPath) -Verb RunAs
        $script:Window.Close()
    } catch { }
})

$window.Add_KeyDown({
    param($s, $e)
    if ($e.Key -eq [System.Windows.Input.Key]::Escape) {
        if ($ui['Overlay'].Visibility -eq [System.Windows.Visibility]::Visible) {
            $ui['Overlay'].Visibility = [System.Windows.Visibility]::Collapsed
        } else {
            $script:Window.Close()
        }
    }
})

# ============================================================
# 初始化
# ============================================================
foreach ($t in $script:Targets) { Add-TargetRow -Target $t }
$script:UiReady = $true
foreach ($t in $script:Targets) { $script:Checks[$t.Id].IsChecked = $true }
$ui['BtnAll'].Content = '全不选'

if ($script:IsAdmin) {
    $ui['AdminTag'].Visibility = [System.Windows.Visibility]::Visible
} else {
    $ui['AdminBtn'].Visibility = [System.Windows.Visibility]::Visible
}

$shift = [System.Windows.Media.TranslateTransform]::new()
$shift.Y = 10
$ui['Shell'].RenderTransform = $shift
$ui['Shell'].Opacity = 0

$window.Add_Loaded({
    $dur = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(320))
    $ease = [System.Windows.Media.Animation.CubicEase]::new()
    $ease.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut

    $a = [System.Windows.Media.Animation.DoubleAnimation]::new(0, 1, $dur)
    $a.EasingFunction = $ease
    $ui['Shell'].BeginAnimation([System.Windows.UIElement]::OpacityProperty, $a)

    $b = [System.Windows.Media.Animation.DoubleAnimation]::new(10, 0, $dur)
    $b.EasingFunction = $ease
    $shift.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $b)

    Update-DiskInfo
    Update-Selection
    Start-Scan
})

[void]$window.ShowDialog()

Write-Log ('退出')
