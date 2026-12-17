# Mihomo 管理工具 Windows 一行安装脚本 v2.0
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -Command "irm https://raw.githubusercontent.com/pursork/mihomo-manage/main/install.ps1 | iex"
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

if ($PSVersionTable.PSVersion.Major -lt 5) {
    Write-Host '  [错误] 需要 PowerShell 5.1 或更高版本。' -ForegroundColor Red
    exit 1
}

$RepoRef = 'v2.1.0'
$RepoRaw = 'https://raw.githubusercontent.com/pursork/mihomo-manage/' + $RepoRef
$GhProxy = if ($null -ne $env:MIHOMO_GH_PROXY) { $env:MIHOMO_GH_PROXY } else { 'https://gh-proxy.com/' }
$script:PreferProxy = $false

function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-FetchTextFile {
    param([string]$Url, [string]$OutFile)
    $candidates = New-Object System.Collections.Generic.List[string]
    if ($script:PreferProxy -and $GhProxy) { $candidates.Add($GhProxy.TrimEnd('/') + '/' + $Url) }
    $candidates.Add($Url)
    if (-not $script:PreferProxy -and $GhProxy) { $candidates.Add($GhProxy.TrimEnd('/') + '/' + $Url) }
    $lastErr = ''
    $tmp = $OutFile + '.download'
    foreach ($u in $candidates) {
        try {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
            # 先落盘为原始字节，再以 UTF-8 读取并统一写为“UTF-8 + BOM”，供 Windows PowerShell 5.1 -File 正确解析中文
            Invoke-WebRequest -Uri $u -OutFile $tmp -UseBasicParsing -TimeoutSec 120
            if ((Test-Path -LiteralPath $tmp) -and ((Get-Item -LiteralPath $tmp).Length -gt 0)) {
                $text = [IO.File]::ReadAllText($tmp, [Text.Encoding]::UTF8)
                if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }
                [IO.File]::WriteAllText($OutFile, $text, (New-Object Text.UTF8Encoding($true)))
                Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
                if ($u -ne $Url) { $script:PreferProxy = $true }
                return
            }
        } catch {
            $lastErr = $_.Exception.Message
        }
    }
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    throw "下载失败：$Url（$lastErr）"
}

# ── 普通用户自动提权 ──────────────────────────────────────────────────────────
if (-not (Test-IsAdmin)) {
    Write-Host '  需要管理员权限，正在请求提权...' -ForegroundColor Yellow
    $self = $PSCommandPath
    if (-not $self -or -not (Test-Path -LiteralPath $self)) {
        $self = Join-Path $env:TEMP ('mihomo-install-' + [guid]::NewGuid().ToString('N') + '.ps1')
        Invoke-FetchTextFile -Url ($RepoRaw + '/install.ps1') -OutFile $self
    }
    Start-Process powershell.exe -Verb RunAs -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "' + $self + '"')
    exit 0
}

$ManagerDir = Join-Path $env:ProgramData 'mihomo-manage'
$ManagerScript = Join-Path $ManagerDir 'mihomo-manage.ps1'
$ManagerCmd = Join-Path $ManagerDir 'mihomo-manage.cmd'

Write-Host '================================================' -ForegroundColor Cyan
Write-Host '    Mihomo 管理工具安装程序 v2.0' -ForegroundColor Cyan
Write-Host '================================================' -ForegroundColor Cyan

try {
    New-Item -ItemType Directory -Force -Path $ManagerDir | Out-Null
    Write-Host '  [*] 正在获取 mihomo-manage 管理器...' -ForegroundColor Cyan
    Invoke-FetchTextFile -Url ($RepoRaw + '/mihomo-manage.ps1') -OutFile $ManagerScript

    $cmdContent = "@echo off`r`npowershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$ManagerScript`" %*`r`n"
    [IO.File]::WriteAllText($ManagerCmd, $cmdContent, [Text.Encoding]::ASCII)
    Write-Host '  [OK] 管理器已安装。' -ForegroundColor Green

    # 将管理器目录加入系统 PATH（精确匹配，避免子串误判）
    $sysPath = [Environment]::GetEnvironmentVariable('PATH', 'Machine')
    $parts = @()
    if (-not [string]::IsNullOrWhiteSpace($sysPath)) { $parts = @($sysPath.Split(';')) }
    $normTarget = $ManagerDir.TrimEnd('\').ToLowerInvariant()
    $exists = $false
    foreach ($p in $parts) {
        if ($p.Trim().TrimEnd('\').ToLowerInvariant() -eq $normTarget) { $exists = $true; break }
    }
    if (-not $exists) {
        $newParts = @($parts | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        $newParts += $ManagerDir
        [Environment]::SetEnvironmentVariable('PATH', ($newParts -join ';'), 'Machine')
        Write-Host '  [OK] 已将管理器目录加入系统 PATH。' -ForegroundColor Green
    }
} catch {
    Write-Host ("`n  [错误] " + $_.Exception.Message) -ForegroundColor Red
    Read-Host "`n  按 Enter 退出" | Out-Null
    exit 1
}

# 进入交互式安装流程（无论成功、失败或子进程异常退出，都在此窗口等待，避免闪退）
$childExit = 0
try {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $ManagerScript -BootstrapInstall
    $childExit = $LASTEXITCODE
} catch {
    Write-Host ("`n  [错误] 启动管理器失败：" + $_.Exception.Message) -ForegroundColor Red
    $childExit = 1
}
if ($childExit -ne 0) {
    Write-Host ''
    Write-Host '  安装未完成，详细错误已写入日志。' -ForegroundColor Yellow
    Write-Host ('  日志文件：' + (Join-Path $ManagerDir 'logs\install.log')) -ForegroundColor Yellow
}
Write-Host ''
Read-Host '  按 Enter 退出' | Out-Null
exit $childExit
