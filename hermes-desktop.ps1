# Hermes Desktop 安装 / 更新器（自用）
# 用法：
#   .\hermes-desktop.ps1 -Install     首次安装
#   .\hermes-desktop.ps1 -Update      检查并更新
#   .\hermes-desktop.ps1 -Check       只看有没有新版

[CmdletBinding()]
param(
    [switch]$Install,
    [switch]$Update,
    [switch]$Check
)

$ErrorActionPreference = 'Stop'
$Repo   = 'sfy2022/hermes-win-build'
$Target = Join-Path $env:LOCALAPPDATA 'Programs\HermesDesktop'
$State  = Join-Path $Target 'version.json'
$ExeName = 'hermes.exe'

function Get-LatestRelease {
    $h = @{ 'User-Agent' = 'hermes-desktop-updater'; 'Accept' = 'application/vnd.github+json' }
    Invoke-RestMethod "https://api.github.com/repos/$Repo/releases/latest" -Headers $h -TimeoutSec 30
}

function Get-InstalledVersion {
    if (Test-Path $State) {
        try { return (Get-Content $State -Raw | ConvertFrom-Json).tag } catch { return $null }
    }
    return $null
}

function Stop-Running {
    Get-Process -Name ($ExeName -replace '\.exe$', '') -ErrorAction SilentlyContinue | ForEach-Object {
        Write-Host "  关闭正在运行的 $($_.ProcessName) (PID $($_.Id))"
        $_ | Stop-Process -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Milliseconds 500
}

function Save-Asset {
    param($Asset, [string]$OutFile)
    Write-Host "  下载 $($Asset.name) ($([math]::Round($Asset.size/1MB,1)) MB) ..."
    $tmp = "$OutFile.part"
    # GitHub 的 release-assets 主机在国内会间歇性连不上，多重试几次
    & curl.exe -L --fail --retry 6 --retry-all-errors --retry-delay 3 --connect-timeout 20 -o $tmp $Asset.browser_download_url
    if ($LASTEXITCODE -ne 0) {
        Write-Host "  curl 直连失败，改用 Invoke-WebRequest 再试"
        try {
            Invoke-WebRequest $Asset.browser_download_url -OutFile $tmp -TimeoutSec 1800
        } catch {
            throw "下载失败（GitHub 资源域名在国内不稳定）。可挂代理后重试，或改用镜像地址：$($Asset.browser_download_url)"
        }
    }
    Move-Item -LiteralPath $tmp -Destination $OutFile -Force
}

function Install-FromRelease {
    param($Release)

    $asset = $Release.assets | Where-Object { $_.name -like '*.zip' } | Select-Object -First 1
    if (-not $asset) { throw "该 Release 没有 zip 资产: $($Release.tag_name)" }

    Stop-Running

    $stage = Join-Path $env:TEMP ("hermes-stage-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $stage -Force | Out-Null
    $zip = Join-Path $stage 'pkg.zip'

    Save-Asset -Asset $asset -OutFile $zip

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
        sha256      = $sha
        installedAt = (Get-Date).ToString('s')
        asset       = $asset.name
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
    Write-Host "用法: .\hermes-desktop.ps1 -Install | -Update | -Check"
    exit 1
}

Write-Host "查询最新版本 ($Repo) ..."
$latest = Get-LatestRelease
$current = Get-InstalledVersion
Write-Host "  最新: $($latest.tag_name)  已装: $(if($current){$current}else{'未安装'})"

if ($Check) {
    if ($latest.tag_name -eq $current) { Write-Host "已是最新。" } else { Write-Host "有新版可用。" }
    $latest.assets | ForEach-Object { Write-Host "  - $($_.name)  $([math]::Round($_.size/1MB,1)) MB" }
    exit 0
}

if ($Update -and $latest.tag_name -eq $current) {
    Write-Host "已是最新，无需更新。"
    exit 0
}

$exe = Install-FromRelease -Release $latest
Write-Host ""
Write-Host "完成。可执行文件: $exe"
if ($Install) { Write-Host "启动: & '$exe'" }
