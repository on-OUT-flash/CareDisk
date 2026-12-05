#Requires -Version 5.1
<#
  publish.ps1 · 不依赖 git / gh，直接用 GitHub REST API 建库 + 推文件 + 发 Release
  ------------------------------------------------------------
  用法：
    $env:GH_TOKEN = 'ghp_xxx'          # 或 -Token 'ghp_xxx'
    powershell -ExecutionPolicy Bypass -File publish.ps1

    powershell -ExecutionPolicy Bypass -File publish.ps1 -Token ghp_xxx -Repo CareDisk -Tag v1.0.0
    powershell -ExecutionPolicy Bypass -File publish.ps1 -Token ghp_xxx -DryRun   # 只看会做什么

  Token 权限（classic PAT 勾 repo；fine-grained PAT 需要 Contents: RW + Administration: RW）
#>
[CmdletBinding()]
param(
    [string]$Token = $env:GH_TOKEN,
    [string]$Repo = 'CareDisk',
    [string]$Owner,
    [string]$Tag = 'v1.0.0',
    [string]$Description = 'CareDisk — Apple 风格的 Windows C 盘安全清理工具，白名单清理 + 二次确认 + 全程日志',
    [string]$ExePath,
    [switch]$SkipRelease,
    [switch]$DryRun
)

# $PSScriptRoot 在某些调用方式下为空，三级兜底定位脚本目录
$scriptDir = $PSScriptRoot
if (-not $scriptDir) { $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $scriptDir) { $scriptDir = (Get-Location).Path }
if (-not $ExePath) { $ExePath = Join-Path $scriptDir 'dist\CareDisk.exe' }

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

if (-not $Token -and -not $DryRun) {
    Write-Host '缺少 Token。请先设置 $env:GH_TOKEN 或用 -Token 传入。' -ForegroundColor Red
    Write-Host '生成地址：https://github.com/settings/tokens （classic PAT，勾选 repo 权限）' -ForegroundColor Yellow
    exit 1
}

$api = 'https://api.github.com'
$headers = @{
    Authorization          = "token $Token"
    Accept                 = 'application/vnd.github+json'
    'User-Agent'           = 'CareDisk-Publisher'
    'X-GitHub-Api-Version' = '2022-11-28'
}

function Invoke-GitHub {
    param(
        [string]$Method,
        [string]$Uri,
        $Body,
        [string]$ContentType = 'application/json; charset=utf-8',
        [string]$InFile
    )
    $req = @{
        Method      = $Method
        Uri         = $Uri
        Headers     = $headers
        ContentType = $ContentType
        ErrorAction = 'Stop'
    }
    if ($null -ne $Body) {
        # 显式转 UTF-8 字节，避免中文被按 ASCII 编码破坏
        $req.Body = [Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 6))
    }
    if ($InFile) { $req.InFile = $InFile }
    return Invoke-RestMethod @req
}

function Get-ApiError($err) {
    try {
        $resp = $err.Exception.Response
        if (-not $resp) { return $err.Exception.Message }
        $stream = $resp.GetResponseStream()
        $reader = New-Object IO.StreamReader($stream)
        $text = $reader.ReadToEnd()
        $reader.Dispose()
        $json = $text | ConvertFrom-Json -ErrorAction SilentlyContinue
        if ($json.message) { return "$($json.message) (HTTP $([int]$resp.StatusCode))" }
        return "$text (HTTP $([int]$resp.StatusCode))"
    } catch { return $err.Exception.Message }
}

# ---------------------------------------------------------------- 1. 校验身份
Write-Host '[1/5] 校验 Token…' -ForegroundColor Cyan
if (-not $Token) {
    if (-not $Owner) { $Owner = '<your-account>' }
    Write-Host '  未提供 Token（DryRun 模式），跳过身份校验' -ForegroundColor Yellow
} else {
    try {
        $me = Invoke-GitHub -Method Get -Uri "$api/user"
    } catch {
        Write-Host "  Token 无效：$(Get-ApiError $_)" -ForegroundColor Red
        exit 1
    }
    if (-not $Owner) { $Owner = $me.login }
    Write-Host "  登录为 $($me.login)  →  目标仓库 $Owner/$Repo" -ForegroundColor Green
}

# ---------------------------------------------------------------- 2. 收集文件
$files = @(
    'README.md', 'LICENSE', '.gitignore',
    'CareDisk.ps1', 'CareDisk.bat',
    'publish.ps1', 'publish.bat',
    'build/Launcher.cs', 'build/make-icon.ps1', 'build/build.ps1',
    'docs/screenshot.png'
) | Where-Object { Test-Path -LiteralPath (Join-Path $scriptDir $_) }

Write-Host "[2/5] 待上传 $($files.Count) 个文件：" -ForegroundColor Cyan
$files | ForEach-Object { Write-Host "  · $_" }
$exeOk = Test-Path -LiteralPath $ExePath
Write-Host ("  · Release 附件: {0} ({1})" -f (Split-Path $ExePath -Leaf), $(if ($exeOk) { "$([Math]::Round((Get-Item $ExePath).Length/1KB,1)) KB" } else { '未找到，跳过' }))

if ($DryRun) {
    Write-Host 'DryRun：不做任何写操作，结束。' -ForegroundColor Yellow
    exit 0
}

# ---------------------------------------------------------------- 3. 建库
Write-Host '[3/5] 创建仓库…' -ForegroundColor Cyan
$repoUrl = "$api/repos/$Owner/$Repo"
$branch = 'main'
try {
    $existing = Invoke-GitHub -Method Get -Uri $repoUrl
    $branch = if ($existing.default_branch) { $existing.default_branch } else { 'main' }
    Write-Host "  仓库已存在，直接推送（默认分支 $branch）" -ForegroundColor Yellow
} catch {
    $msg = Get-ApiError $_
    if ($msg -notmatch '404') { Write-Host "  查询仓库失败：$msg" -ForegroundColor Red; exit 1 }
    $created = Invoke-GitHub -Method Post -Uri "$api/user/repos" -Body @{
        name        = $Repo
        description = $Description
        private     = $false
        has_issues  = $true
        has_wiki    = $false
        auto_init   = $false
    }
    $branch = if ($created.default_branch) { $created.default_branch } else { 'main' }
    Write-Host "  已创建 https://github.com/$Owner/$Repo" -ForegroundColor Green
}

# ---------------------------------------------------------------- 4. 上传文件
Write-Host '[4/5] 上传文件（每个文件一个 commit）…' -ForegroundColor Cyan
foreach ($rel in $files) {
    $full = Join-Path $scriptDir $rel
    $urlPath = ($rel -split '\\') -join '/'
    $content = [Convert]::ToBase64String([IO.File]::ReadAllBytes($full))
    $uri = "$repoUrl/contents/$urlPath"

    $sha = $null
    try {
        $head = Invoke-GitHub -Method Get -Uri $uri
        if ($head -and $head.sha) { $sha = $head.sha }
    } catch { }

    $body = @{
        message = "add: $urlPath"
        content = $content
        branch  = $branch
    }
    if ($sha) { $body.sha = $sha }

    try {
        $null = Invoke-GitHub -Method Put -Uri $uri -Body $body
        Write-Host "  ✓ $urlPath" -ForegroundColor Green
    } catch {
        Write-Host "  ✗ $urlPath — $(Get-ApiError $_)" -ForegroundColor Red
    }
}

# ---------------------------------------------------------------- 5. Release
if (-not $SkipRelease) {
    Write-Host '[5/5] 发布 Release…' -ForegroundColor Cyan
    $release = $null
    try {
        $release = Invoke-GitHub -Method Get -Uri "$repoUrl/releases/tags/$Tag"
        Write-Host "  已有 $Tag，复用该 Release" -ForegroundColor Yellow
    } catch {
        $release = Invoke-GitHub -Method Post -Uri "$repoUrl/releases" -Body @{
            tag_name         = $Tag
            target_commitish = $branch
            name             = "CareDisk $Tag"
            body             = "首个公开版本。`n`n- 7 项白名单缓存清理`n- 删除前路径校验 + 二次确认`n- Apple 风格 WPF 界面`n- 单文件 exe，无需安装运行库`n`n下载下方 CareDisk.exe 直接运行。"
            draft            = $false
            prerelease       = $false
        }
        Write-Host "  已创建 Release $Tag" -ForegroundColor Green
    }

    if ($exeOk -and $release) {
        try {
            $uploadUri = "https://uploads.github.com/repos/$Owner/$Repo/releases/$($release.id)/assets?name=CareDisk.exe"
            $asset = Invoke-GitHub -Method Post -Uri $uploadUri -InFile $ExePath -ContentType 'application/octet-stream'
            Write-Host "  ✓ 已上传附件 $($asset.name) ($([Math]::Round($asset.size/1KB,1)) KB)" -ForegroundColor Green
        } catch {
            Write-Host "  ✗ 附件上传失败：$(Get-ApiError $_)" -ForegroundColor Red
        }
    }
}

Write-Host ''
Write-Host '完成。' -ForegroundColor Green
Write-Host "仓库   : https://github.com/$Owner/$Repo"
if (-not $SkipRelease) { Write-Host "发布页 : https://github.com/$Owner/$Repo/releases/tag/$Tag" }
