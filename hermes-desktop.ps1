# Hermes Desktop 安装 / 更新器（自用，国内多源回退）
# 用法：
#   .\hermes-desktop.ps1 -Check              看有没有新版
#   .\hermes-desktop.ps1 -Install            首次安装（默认自包含版）
#   .\hermes-desktop.ps1 -Update             检查并更新
#   .\hermes-desktop.ps1 -Install -Unpacked  改用壳版（体积小，需本机已装 Hermes）

[CmdletBinding()]
param(
    [switch]$Install,
    [switch]$Update,
    [switch]$Check,
    [switch]$Unpacked
)

$ErrorActionPreference = 'Stop'
$Repo    = 'sfy2022/hermes-win-build'
$Target  = Join-Path $env:LOCALAPPDATA 'Programs\HermesDesktop'
$State   = Join-Path $Target 'version.json'
$ExeName = 'Hermes.exe'

# 国内加速镜像：按顺序在前缀后拼上 GitHub 原始下载地址
$Mirrors = @(
    '',
    'https://ghfast.top/',
    'https://gh-proxy.com/',
    'https://ghproxy.net/'
)

function Get-LatestRelease {
    # 国内访问 api.github.com 偶尔 TLS 中断，统一走 curl 并多重试
    $api = "https://api.github.com/repos/$Repo/releases?per_page=20"
    $raw = & curl.exe -s --fail --retry 5 --retry-all-errors --retry-delay 3 --connect-timeout 20 `
        -H "User-Agent: hermes-desktop-updater" -H "Accept: application/vnd.github+json" $api
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($raw)) {
        throw "无法获取版本列表（GitHub API 连接失败），请检查网络后重试"
    }
    return ($raw | ConvertFrom-Json)
}

function Select-Asset {
    param($Releases)
    $want = if ($Unpacked) { 'unpacked' } else { 'bundled' }
    $preferred = @()
    $fallback  = @()
    foreach ($rel in $Releases) {
        foreach ($a in $rel.assets) {
            if ($a.name -notlike '*.zip') { continue }
            $item = [pscustomobject]@{ Release = $rel; Asset = $a }
            if ($a.name -like "*-$want.zip") { $preferred += $item } else { $fallback += $item }
        }
    }
    if ($preferred.Count -gt 0) { return $preferred[0] }
    if ($fallback.Count -gt 0) { return $fallback[0] }
    throw "没有找到可用的 zip 资产"
}

function Get-InstalledVersion {
    if (Test-Path $State) {
        try { return (Get-Content $State -Raw | ConvertFrom-Json) } catch { return $null }
    }
    return $null
}

function Stop-Running {
    Get-Process -Name ($ExeName -replace '\.exe$', '') -ErrorAction SilentlyContinue | ForEach-Object {
        Write-Host "  关闭正在运行的 $($_.ProcessName) (PID $($_.Id))"
        $_ | Stop-Process -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Milliseconds 600
}

function Save-Asset {
    param($Asset, [string]$OutFile)
    $tmp = "$OutFile.part"
    $lastErr = $null
    foreach ($m in $Mirrors) {
        $url = $m + $Asset.browser_download_url
        $label = if ($m) { "镜像 $m" } else { 'GitHub 直连' }
        Write-Host "  下载 $($Asset.name) ($([math]::Round($Asset.size/1MB,1)) MB) via $label ..."
        & curl.exe -L --fail --retry 3 --retry-all-errors --retry-delay 2 --connect-timeout 15 -o $tmp $url
        if ($LASTEXITCODE -eq 0 -and (Test-Path $tmp) -and (Get-Item $tmp).Length -gt 0) {
            Move-Item -LiteralPath $tmp -Destination $OutFile -Force
            Write-Host "  OK"
            return
        }
        $lastErr = "code=$LASTEXITCODE"
        Write-Host "  失败 ($lastErr)，换下一个源"
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
    throw "所有下载源都失败（$lastErr）。可挂代理后重试。"
}

function Install-FromRelease {
    param($Release, $Asset)

    Stop-Running

    $stage = Join-Path $env:TEMP ("hermes-stage-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $stage -Force | Out-Null
    $zip = Join-Path $stage 'pkg.zip'

    Save-Asset -Asset $Asset -OutFile $zip

    Write-Host "  校验 SHA256 ..."
    $sha = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLower()
    $expected = $null
    if ($Release.body -match 'SHA256:\s*([0-9a-fA-F]{64})') { $expected = $Matches[1].ToLower() }
    if ($expected -and $expected -ne $sha) { throw "SHA256 不匹配，包可能损坏或被篡改" }
    Write-Host "  sha256=$sha"

    Write-Host "  解包 ..."
    $extracted = Join-Path $stage 'x'
    New-Item -ItemType Directory -Path $extracted -Force | Out-Null
    & tar -xf $zip -C $extracted
    if ($LASTEXITCODE -ne 0) { throw "解包失败" }

    Write-Host "  写入 $Target ..."
    if (Test-Path $Target) {
        $backup = "$Target.bak"
        Remove-Item $backup -Recurse -Force -ErrorAction SilentlyContinue
        Move-Item -LiteralPath $Target -Destination $backup
    }
    New-Item -ItemType Directory -Path $Target -Force | Out-Null
    Copy-Item -Path "$extracted\*" -Destination $Target -Recurse -Force

    @{
        tag         = $Release.tag_name
        name        = $Release.name
        variant     = if ($Asset.name -like '*-bundled.zip') { 'bundled' } elseif ($Asset.name -like '*-unpacked.zip') { 'unpacked' } else { 'unknown' }
        asset       = $Asset.name
        sha256      = $sha
        installedAt = (Get-Date).ToString('s')
    } | ConvertTo-Json | Set-Content -Path $State -Encoding UTF8

    Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue

    $exe = Join-Path $Target $ExeName
    if (Test-Path $exe) { New-DesktopShortcut -Exe $exe }
    return $exe
}

function New-DesktopShortcut {
    param([string]$Exe)
    try {
        $desktop = [Environment]::GetFolderPath('Desktop')
        $lnk = Join-Path $desktop 'Hermes Desktop.lnk'
        $ws = New-Object -ComObject WScript.Shell
        $s = $ws.CreateShortcut($lnk)
        $s.TargetPath = $Exe
        $s.WorkingDirectory = Split-Path $Exe -Parent
        $s.Save()
    } catch { Write-Host "  (快捷方式创建失败，忽略)" }
}

# ---------- main ----------

if (-not ($Install -or $Update -or $Check)) {
    Write-Host "用法: .\hermes-desktop.ps1 -Check | -Install | -Update [-Unpacked]"
    exit 1
}

Write-Host "查询版本列表 ($Repo) ..."
$releases = Get-LatestRelease
$pick     = Select-Asset -Releases $releases
$latest   = $pick.Release
$asset    = $pick.Asset
$state    = Get-InstalledVersion
$current  = if ($state) { $state.tag } else { '未安装' }

Write-Host "  最新: $($latest.tag_name)  [$($asset.name)]"
Write-Host "  已装: $current$(if($state.variant){" ($($state.variant))"}else{''})"

if ($Check) {
    if ($latest.tag_name -eq $current -and $state -and $asset.name -eq $state.asset) {
        Write-Host "已是最新。"
    } else {
        Write-Host "有新版可用。"
    }
    exit 0
}

if ($Update -and $state -and $latest.tag_name -eq $current -and $asset.name -eq $state.asset) {
    Write-Host "已是最新，无需更新。"
    exit 0
}

$exe = Install-FromRelease -Release $latest -Asset $asset
Write-Host ""
Write-Host "完成。可执行文件: $exe"
if ($Install) { Write-Host "启动: & '$exe'" }
