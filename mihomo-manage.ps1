# Mihomo 管理工具 Windows v2.0
param(
    [switch]$BootstrapInstall,
    [switch]$AutoUpdateSub
)

if ($PSVersionTable.PSVersion.Major -lt 5) {
    Write-Host '  [错误] 需要 PowerShell 5.1 或更高版本。' -ForegroundColor Red
    exit 1
}

# ── 管理员权限检查与自动提权 ──────────────────────────────────────────────────
function Test-IsAdmin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not (Test-IsAdmin)) {
    if ($AutoUpdateSub) { exit 1 }
    $argList = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '"'
    if ($BootstrapInstall) { $argList += ' -BootstrapInstall' }
    Start-Process powershell.exe -Verb RunAs -ArgumentList $argList
    exit 0
}

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$global:LASTEXITCODE = 0
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

# ── 常量与路径 ────────────────────────────────────────────────────────────────
$RepoRaw = 'https://raw.githubusercontent.com/pursork/mihomo-manage/main'
$GhProxy = if ($null -ne $env:MIHOMO_GH_PROXY) { $env:MIHOMO_GH_PROXY } else { 'https://gh-proxy.com/' }
$MihomoVersion = if ($env:MIHOMO_VERSION) { $env:MIHOMO_VERSION } else { 'v1.19.35' }
$ManagerDir = Join-Path $env:ProgramData 'mihomo-manage'
$ManagerScript = Join-Path $ManagerDir 'mihomo-manage.ps1'
$ManagerCmd = Join-Path $ManagerDir 'mihomo-manage.cmd'
$StateFile = Join-Path $ManagerDir 'state.json'
$LogDir = Join-Path $ManagerDir 'logs'
$LogFile = Join-Path $LogDir 'sub-update.log'
$TaskName = 'MihomoManageAutoUpdate'

$script:PreferProxy = $false
$script:AutoMode = $false
$script:LastValidationError = ''
$script:LoadedController = ''
$script:ServiceName = 'System-Secure'
$script:TargetDir = 'C:\mihomo'

$script:ConfDir = ''
$script:MihomoExe = ''
$script:NssmExe = ''
$script:SettingsFile = ''
$script:SubscriptionFile = ''
$script:ConfigFile = ''
$script:BackupRoot = ''

function Update-DerivedPaths {
    $script:ConfDir = Join-Path $script:TargetDir 'conf'
    $script:MihomoExe = Join-Path $script:TargetDir 'mihomo-windows-amd64.exe'
    $script:NssmExe = Join-Path $script:TargetDir 'nssm.exe'
    $script:SettingsFile = Join-Path $script:ConfDir 'user-settings.json'
    $script:SubscriptionFile = Join-Path $script:ConfDir 'subscription.yaml'
    $script:ConfigFile = Join-Path $script:ConfDir 'config.yaml'
    $script:BackupRoot = Join-Path $script:ConfDir 'backups'
}

function Load-State {
    $script:ServiceName = 'System-Secure'
    $script:TargetDir = 'C:\mihomo'
    if (Test-Path -LiteralPath $StateFile) {
        try {
            $j = [IO.File]::ReadAllText($StateFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
            $p = $j.PSObject.Properties['service_name']
            if ($p -and -not [string]::IsNullOrWhiteSpace([string]$p.Value)) { $script:ServiceName = [string]$p.Value }
            $p = $j.PSObject.Properties['target_dir']
            if ($p -and -not [string]::IsNullOrWhiteSpace([string]$p.Value)) { $script:TargetDir = [string]$p.Value }
        } catch { }
    }
    if ($env:MIHOMO_SERVICE_NAME) { $script:ServiceName = $env:MIHOMO_SERVICE_NAME }
    if ($env:MIHOMO_TARGET_DIR) { $script:TargetDir = $env:MIHOMO_TARGET_DIR }
    Update-DerivedPaths
}

function Save-State {
    New-Item -ItemType Directory -Force -Path $ManagerDir | Out-Null
    $obj = [ordered]@{
        service_name = $script:ServiceName
        target_dir   = $script:TargetDir
    }
    $json = $obj | ConvertTo-Json
    Clear-FileHidden $StateFile
    [IO.File]::WriteAllText($StateFile, $json, (New-Object Text.UTF8Encoding($false)))
    Restrict-FileAcl $StateFile
}

# ── 输出函数（自动更新模式下写入日志）─────────────────────────────────────────
function Add-AutoLog {
    param([string]$Message)
    try {
        if (-not (Test-Path -LiteralPath $LogDir)) {
            New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
        }
        $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        Add-Content -LiteralPath $LogFile -Value ("[" + $ts + "] " + $Message) -Encoding UTF8
    } catch { }
}

function Add-InstallLog {
    param([string]$Message)
    try {
        if (-not (Test-Path -LiteralPath $LogDir)) {
            New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
        }
        $logPath = Join-Path $LogDir 'install.log'
        $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        Add-Content -LiteralPath $logPath -Value ("[" + $ts + "] " + $Message) -Encoding UTF8
    } catch { }
}

function Write-Step {
    param([string]$Message)
    if ($script:AutoMode) { Add-AutoLog $Message; return }
    Write-Host "`n[步骤] $Message" -ForegroundColor Cyan
}
function Write-OK {
    param([string]$Message)
    if ($script:AutoMode) { Add-AutoLog $Message; return }
    Write-Host "  [OK] $Message" -ForegroundColor Green
}
function Write-Fail {
    param([string]$Message)
    if ($script:AutoMode) { Add-AutoLog ("失败：" + $Message); return }
    Write-Host "`n  [错误] $Message" -ForegroundColor Red
}
function Write-Warn {
    param([string]$Message)
    if ($script:AutoMode) { Add-AutoLog ("警告：" + $Message); return }
    Write-Host "  [警告] $Message" -ForegroundColor Yellow
}
function Write-Info {
    param([string]$Message)
    if ($script:AutoMode) { Add-AutoLog $Message; return }
    Write-Host "  [*] $Message" -ForegroundColor Cyan
}
function Pause-Return {
    param([string]$Text = "`n  按 Enter 返回")
    if ($script:AutoMode) { return }
    Read-Host $Text | Out-Null
}

# ── 下载（GitHub 直连失败自动切换 gh-proxy）─────────────────────────────────
function Invoke-DownloadFile {
    param(
        [string]$Url,
        [string]$OutFile,
        [string]$Desc = '资源'
    )
    $candidates = New-Object System.Collections.Generic.List[string]
    if ($script:PreferProxy -and $GhProxy) {
        $candidates.Add($GhProxy.TrimEnd('/') + '/' + $Url)
    }
    $candidates.Add($Url)
    if (-not $script:PreferProxy -and $GhProxy) {
        $candidates.Add($GhProxy.TrimEnd('/') + '/' + $Url)
    }
    $lastErr = ''
    foreach ($u in $candidates) {
        try {
            if (Test-Path -LiteralPath $OutFile) { Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue }
            Invoke-WebRequest -Uri $u -OutFile $OutFile -UseBasicParsing -TimeoutSec 300
            if ((Test-Path -LiteralPath $OutFile) -and ((Get-Item -LiteralPath $OutFile).Length -gt 0)) {
                if ($u -ne $Url) {
                    $script:PreferProxy = $true
                    Write-Info "$Desc 通过备用代理（gh-proxy）下载成功。"
                }
                return
            }
        } catch {
            $lastErr = $_.Exception.Message
        }
    }
    throw "下载 $Desc 失败：$Url（$lastErr）"
}

# ── ACL / 隐藏属性 ────────────────────────────────────────────────────────────
function Restrict-FileAcl {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    try {
        & icacls.exe $Path /inheritance:r /grant:r '*S-1-5-18:F' '*S-1-5-32-544:F' /C /Q | Out-Null
    } catch { }
}

function Restrict-DirAcl {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    try {
        # 先仅对根目录移除继承并授予 SYSTEM / Administrators（带继承标志给子项使用）
        & icacls.exe $Path /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' /C /Q | Out-Null
        # 再将所有子项重置为继承父目录权限；不能对文件直接使用 (OI)(CI) 的 /grant:r，
        # 否则旧版 icacls /T 会把文件 DACL 清空，导致之后连管理员也无法访问。
        $children = Join-Path $Path '*'
        & icacls.exe $children /reset /T /C /Q | Out-Null
    } catch { }
}

function Repair-DirectoryAcl {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    try {
        # 修复历史版本遗留的空 DACL：先接管所有权，再为目录授予 SYSTEM/Administrators，最后让子项继承
        & takeown.exe /F $Path /A /R /D Y | Out-Null
        & icacls.exe $Path /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' /C /Q | Out-Null
        $children = Join-Path $Path '*'
        & icacls.exe $children /reset /T /C /Q | Out-Null
    } catch { }
}

function Set-FileHidden {
    param([string]$Path)
    if (Test-Path -LiteralPath $Path) {
        try { & attrib.exe +H +S $Path | Out-Null } catch { }
    }
}
function Clear-FileHidden {
    param([string]$Path)
    if (Test-Path -LiteralPath $Path) {
        try { & attrib.exe -H -S $Path | Out-Null } catch { }
    }
}

function Clear-TreeAttributes {
    param([string]$Path)
    if (Test-Path -LiteralPath $Path) {
        try { & attrib.exe -H -S -R (Join-Path $Path '*') /S /D | Out-Null } catch { }
        try { & attrib.exe -H -S -R $Path | Out-Null } catch { }
    }
}

function Get-ServiceImagePath {
    param([string]$Name)
    $reg = 'HKLM:\SYSTEM\CurrentControlSet\Services\' + $Name
    try {
        $item = Get-ItemProperty -LiteralPath $reg -Name ImagePath -ErrorAction Stop
        $img = [string]$item.ImagePath
        if ([string]::IsNullOrWhiteSpace($img)) { return '' }
        $img = $img.Trim()
        if ($img.StartsWith('\??\')) { $img = $img.Substring(4) }
        if ($img.StartsWith('"')) {
            $end = $img.IndexOf('"', 1)
            if ($end -gt 1) { $img = $img.Substring(1, $end - 1) } else { $img = $img.Trim('"') }
        } else {
            $m = [regex]::Match($img, '^(.*?\.exe)(?:\s|$)', 'IgnoreCase')
            if ($m.Success) { $img = $m.Groups[1].Value }
        }
        return $img
    } catch { return '' }
}

# ── 用户配置 JSON ─────────────────────────────────────────────────────────────
function Get-UiFolderPath {
    param([string]$Base, [string]$Name)
    if ([string]::IsNullOrWhiteSpace($Base)) { $Base = 'ui' }
    if ([string]::IsNullOrWhiteSpace($Name)) { $Name = 'Default' }
    $baseNorm = $Base.Trim().Replace('\', '/').TrimEnd('/')
    if ([string]::IsNullOrWhiteSpace($baseNorm)) { $baseNorm = 'ui' }
    $rel = ($baseNorm + '/' + $Name).Replace('/', '\')
    return (Join-Path $script:ConfDir $rel)
}

function New-SettingsDefaults {
    return [ordered]@{
        secret                    = ''
        auth                      = ''
        external_ui_name          = 'Default'
        external_controller       = '127.0.0.1:9090'
        external_ui               = 'ui'
        subscription_url          = ''
        mixed_port                = ''
        allow_lan                 = ''
        ipv6                      = ''
        tun_enable                = 'true'
        tun_stack                 = 'mixed'
        tun_device                = 'utun10123'
        tun_auto_route            = 'true'
        tun_auto_detect_interface = 'true'
        tun_strict_route          = 'true'
        dns_enable                = ''
        dns_listen                = ''
        dns_nameserver            = ''
        dns_fallback              = ''
        auto_update_sub           = 'off'
        hwid_enabled              = 'false'
        hwid_override             = ''
        subscription_user_agent   = 'FlClashX/0.5.12'
    }
}

function Read-UserSettings {
    $settings = New-SettingsDefaults
    if (Test-Path -LiteralPath $script:SettingsFile) {
        try {
            $j = [IO.File]::ReadAllText($script:SettingsFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
            foreach ($key in @($settings.Keys)) {
                $p = $j.PSObject.Properties[$key]
                if ($p -and $null -ne $p.Value) {
                    $v = $p.Value
                    if ($v -is [bool]) { $v = if ($v) { 'true' } else { 'false' } }
                    $settings[$key] = [string]$v
                }
            }
        } catch { }
    }
    $script:LoadedController = [string]$settings['external_controller']
    return $settings
}

function Write-UserSettings {
    param([System.Collections.IDictionary]$Settings)
    New-Item -ItemType Directory -Force -Path $script:ConfDir | Out-Null
    $obj = [ordered]@{}
    foreach ($key in $Settings.Keys) { $obj[$key] = [string]$Settings[$key] }
    $json = $obj | ConvertTo-Json
    $tmp = $script:SettingsFile + '.tmp'
    Clear-FileHidden $script:SettingsFile
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $script:SettingsFile -Force
    Set-FileHidden $script:SettingsFile
    Restrict-FileAcl $script:SettingsFile
}

# ── 配置控制块 ────────────────────────────────────────────────────────────────
function ConvertTo-YamlEscaped {
    param([string]$Value)
    return $Value.Replace('\', '\\').Replace('"', '\"')
}

function New-ControlBlock {
    param([System.Collections.IDictionary]$Settings)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('# ── Managed by mihomo-manage ──────────────────────')
    $secret = [string]$Settings['secret']
    if (-not [string]::IsNullOrWhiteSpace($secret)) {
        $lines.Add('secret: "' + (ConvertTo-YamlEscaped $secret) + '"')
    }
    $auth = [string]$Settings['auth']
    if (-not [string]::IsNullOrWhiteSpace($auth)) {
        $lines.Add('authentication:')
        $lines.Add('  - "' + (ConvertTo-YamlEscaped $auth) + '"')
    }
    $ui = [string]$Settings['external_ui_name']
    if ([string]::IsNullOrWhiteSpace($ui)) { $ui = 'Default' }
    # mihomo 的 HTTP UI 路由固定为 /ui，只按 external-ui 指向的目录提供文件；
    # 这里写入“基础目录/UI 子目录名”，不再单独写 external-ui-name（否则下载路径会二次拼接）。
    $uiBase = [string]$Settings['external_ui']
    if (-not [string]::IsNullOrWhiteSpace($uiBase)) {
        $uiBase = $uiBase.Trim().TrimEnd('/')
        $lines.Add('external-ui: "' + (ConvertTo-YamlEscaped ($uiBase + '/' + $ui)) + '"')
    }
    $lines.Add('external-ui-url: "https://codeload.github.com/MetaCubeX/metacubexd/zip/refs/heads/gh-pages"')
    $controller = [string]$Settings['external_controller']
    if (-not [string]::IsNullOrWhiteSpace($controller)) {
        $lines.Add('external-controller: "' + (ConvertTo-YamlEscaped $controller.Trim()) + '"')
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$Settings['mixed_port'])) {
        $lines.Add('mixed-port: ' + [string]$Settings['mixed_port'])
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$Settings['allow_lan'])) {
        $lines.Add('allow-lan: ' + [string]$Settings['allow_lan'])
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$Settings['ipv6'])) {
        $lines.Add('ipv6: ' + [string]$Settings['ipv6'])
    }
    $tunEnable = [string]$Settings['tun_enable']; if ([string]::IsNullOrWhiteSpace($tunEnable)) { $tunEnable = 'true' }
    $tunStack = [string]$Settings['tun_stack']; if ([string]::IsNullOrWhiteSpace($tunStack)) { $tunStack = 'mixed' }
    $tunDevice = [string]$Settings['tun_device']; if ([string]::IsNullOrWhiteSpace($tunDevice)) { $tunDevice = 'utun10123' }
    $tunAutoRoute = [string]$Settings['tun_auto_route']; if ([string]::IsNullOrWhiteSpace($tunAutoRoute)) { $tunAutoRoute = 'true' }
    $tunAutoDetect = [string]$Settings['tun_auto_detect_interface']; if ([string]::IsNullOrWhiteSpace($tunAutoDetect)) { $tunAutoDetect = 'true' }
    $tunStrict = [string]$Settings['tun_strict_route']; if ([string]::IsNullOrWhiteSpace($tunStrict)) { $tunStrict = 'true' }
    $lines.Add('tun:')
    $lines.Add('  enable: ' + $tunEnable)
    $lines.Add('  stack: ' + $tunStack)
    $lines.Add('  device: "' + (ConvertTo-YamlEscaped $tunDevice) + '"')
    $lines.Add('  auto-route: ' + $tunAutoRoute)
    $lines.Add('  auto-detect-interface: ' + $tunAutoDetect)
    $lines.Add('  strict-route: ' + $tunStrict)
    $lines.Add('  dns-hijack:')
    $lines.Add('    - any:53')
    $lines.Add('    - tcp://any:53')

    $dnsEnable = [string]$Settings['dns_enable']
    $dnsListen = [string]$Settings['dns_listen']
    $dnsNs = [string]$Settings['dns_nameserver']
    $dnsFallback = [string]$Settings['dns_fallback']
    if (-not [string]::IsNullOrWhiteSpace($dnsEnable + $dnsListen + $dnsNs + $dnsFallback)) {
        $lines.Add('dns:')
        if (-not [string]::IsNullOrWhiteSpace($dnsEnable)) { $lines.Add('  enable: ' + $dnsEnable) }
        if (-not [string]::IsNullOrWhiteSpace($dnsListen)) { $lines.Add('  listen: "' + (ConvertTo-YamlEscaped $dnsListen) + '"') }
        if (-not [string]::IsNullOrWhiteSpace($dnsNs)) {
            $lines.Add('  nameserver:')
            foreach ($item in ($dnsNs -split ',')) {
                $x = $item.Trim()
                if ($x) { $lines.Add('    - "' + (ConvertTo-YamlEscaped $x) + '"') }
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($dnsFallback)) {
            $lines.Add('  fallback:')
            foreach ($item in ($dnsFallback -split ',')) {
                $x = $item.Trim()
                if ($x) { $lines.Add('    - "' + (ConvertTo-YamlEscaped $x) + '"') }
            }
        }
    }
    $lines.Add('# ─────────────────────────────────────────────────')
    return ($lines -join "`r`n") + "`r`n"
}

function Merge-ConfigContent {
    param([System.Collections.IDictionary]$Settings, [string]$SubContent)
    $controlBlock = New-ControlBlock $Settings
    $controlled = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($line in ($controlBlock -split "`r?`n")) {
        if ($line -match '^([A-Za-z0-9_-]+):') { [void]$controlled.Add($Matches[1]) }
    }
    $outLines = New-Object System.Collections.Generic.List[string]
    $skipping = $false
    foreach ($line in ($SubContent -split "`r?`n")) {
        $isTop = ($line.Length -gt 0 -and -not [char]::IsWhiteSpace($line[0]) -and $line[0] -ne '#' -and $line[0] -ne '-')
        if ($isTop) {
            if ($line -match '^([A-Za-z0-9_-]+):') {
                if ($controlled.Contains($Matches[1])) {
                    $skipping = $true
                    continue
                }
                $skipping = $false
            } else {
                $skipping = $false
            }
        }
        if ($skipping) {
            if ([string]::IsNullOrWhiteSpace($line) -or $line.StartsWith(' ') -or $line.StartsWith("`t") -or $line.StartsWith('#')) {
                continue
            }
            $skipping = $false
        }
        $outLines.Add($line)
    }
    $tail = ''
    if ($outLines.Count -gt 0) { $tail = ($outLines -join "`r`n") + "`r`n" }
    return $controlBlock + $tail
}

function Get-NormalizedBool {
    param([string]$Value, [bool]$AllowEmpty = $true)
    $v = ([string]$Value).Trim().ToLowerInvariant()
    if ($v -eq '') { if ($AllowEmpty) { return '' } else { return $null } }
    switch ($v) {
        'true'  { return 'true' }
        'yes'   { return 'true' }
        'y'     { return 'true' }
        '1'     { return 'true' }
        'false' { return 'false' }
        'no'    { return 'false' }
        'n'     { return 'false' }
        '0'     { return 'false' }
        default { return $null }
    }
}

function Get-DeviceOsVersion {
    $ver = ''
    try {
        $p = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        if ($p.PSObject.Properties['DisplayVersion'] -and -not [string]::IsNullOrWhiteSpace([string]$p.DisplayVersion)) {
            $ver = [string]$p.DisplayVersion
        }
    } catch { }
    if ([string]::IsNullOrWhiteSpace($ver)) { $ver = [Environment]::OSVersion.Version.ToString() }
    return $ver
}

function Get-DeviceModelName {
    $name = ''
    try {
        $p = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        if ($p.PSObject.Properties['ProductName'] -and -not [string]::IsNullOrWhiteSpace([string]$p.ProductName)) {
            $name = [string]$p.ProductName
        }
    } catch { }
    if ([string]::IsNullOrWhiteSpace($name)) { $name = 'Windows' }
    return $name
}

function Get-CompactHwidHash {
    param([string]$Source)
    if ([string]::IsNullOrEmpty($Source)) { $Source = 'unknown' }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Source))
    } finally {
        $sha.Dispose()
    }
    $hex = -join ($bytes | ForEach-Object { $_.ToString('X2') })
    return $hex.Substring(0, 16).ToUpperInvariant()
}

function Get-PlatformHwidAuto {
    $guid = ''
    try {
        $p = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Cryptography' -Name MachineGuid -ErrorAction Stop
        if ($p.PSObject.Properties['MachineGuid'] -and $p.MachineGuid) { $guid = [string]$p.MachineGuid }
    } catch { }
    if (-not [string]::IsNullOrWhiteSpace($guid)) {
        # 与 FlClashX 完全一致：对 "StringValue(MachineGuid, <guid>)" 做 SHA-256，取前 16 位大写
        return (Get-CompactHwidHash ('StringValue(MachineGuid, ' + $guid + ')'))
    }
    $productId = ''
    try {
        $v = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
        if ($v -and $v.PSObject.Properties['ProductId'] -and $v.ProductId) { $productId = [string]$v.ProductId }
    } catch { }
    return (Get-CompactHwidHash ($env:COMPUTERNAME + '-' + $productId + '-' + $env:PROCESSOR_ARCHITECTURE))
}

function Get-EffectiveHwid {
    param([System.Collections.IDictionary]$Settings)
    $manual = ''
    if ($Settings.Contains('hwid_override')) { $manual = ([string]$Settings['hwid_override']).Trim() }
    if (-not [string]::IsNullOrWhiteSpace($manual)) { return $manual }
    return (Get-PlatformHwidAuto)
}

function Normalize-SubscriptionRequestSettings {
    param([System.Collections.IDictionary]$Settings)
    $hw = Get-NormalizedBool ([string]$Settings['hwid_enabled']) $false
    if ($null -eq $hw) { Write-Fail 'hwid_enabled 只能是 true 或 false。'; return $false }
    $Settings['hwid_enabled'] = $hw
    $ov = ([string]$Settings['hwid_override']).Trim()
    if ($ov -and $ov -notmatch '^[a-zA-Z0-9=-]{10,64}$') {
        Write-Fail '手动 HWID 必须为 10-64 位，仅允许字母、数字、= 和 -。'
        return $false
    }
    $Settings['hwid_override'] = $ov
    $ua = ([string]$Settings['subscription_user_agent']).Trim()
    if ([string]::IsNullOrWhiteSpace($ua)) { $ua = 'FlClashX/0.5.12' }
    if ($ua.Contains("`r") -or $ua.Contains("`n") -or $ua.Length -gt 255) {
        Write-Fail 'User-Agent 不能包含换行且长度不能超过 255。'
        return $false
    }
    $Settings['subscription_user_agent'] = $ua
    return $true
}

function Get-SubscriptionResponse {
    param([string]$Url, [System.Collections.IDictionary]$Settings)
    $result = [ordered]@{
        Success          = $false
        Code             = 0
        Content          = ''
        Error            = ''
        HwidActive       = $false
        HwidNotSupported = $false
        HwidMaxDevices   = $false
        HwidLimit        = $false
    }
    if (-not (Normalize-SubscriptionRequestSettings $Settings)) {
        $result.Error = '订阅请求设置无效。'
        return $result
    }
    $ua = [string]$Settings['subscription_user_agent']
    $hwidEnabled = ([string]$Settings['hwid_enabled'] -eq 'true')
    $effectiveHwid = ''
    if ($hwidEnabled) {
        $effectiveHwid = Get-EffectiveHwid $Settings
        if ($effectiveHwid -notmatch '^[a-zA-Z0-9=-]{10,64}$') {
            $result.Error = '当前 HWID 无效（需 10-64 位字母、数字、= 或 -），请检查手动 HWID 设置。'
            return $result
        }
    }
    try {
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Method = 'GET'
        $req.Timeout = 60000
        $req.ReadWriteTimeout = 60000
        $req.AllowAutoRedirect = $true
        $req.MaximumAutomaticRedirections = 10
        $req.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
        $req.UserAgent = $ua
        if ($hwidEnabled) {
            $req.Headers.Add('x-hwid', $effectiveHwid)
            $req.Headers.Add('x-device-os', 'Windows')
            $req.Headers.Add('x-ver-os', (Get-DeviceOsVersion))
            $req.Headers.Add('x-device-model', (Get-DeviceModelName))
        }
    } catch {
        $result.Error = '创建订阅请求失败：' + $_.Exception.Message
        return $result
    }

    $resp = $null
    try {
        try {
            $resp = [System.Net.HttpWebResponse]$req.GetResponse()
        } catch [System.Net.WebException] {
            $we = $_.Exception
            if ($we.Response) {
                $resp = [System.Net.HttpWebResponse]$we.Response
            } else {
                $result.Error = '网络请求失败，请检查订阅链接和网络连接：' + $we.Message
                return $result
            }
        }
        $result.Code = [int]$resp.StatusCode
        $hdrs = @{}
        foreach ($k in $resp.Headers.AllKeys) {
            $hdrs[([string]$k).ToLowerInvariant()] = [string]$resp.Headers[$k]
        }
        $stream = $resp.GetResponseStream()
        if ($stream) {
            $reader = New-Object System.IO.StreamReader($stream, [Text.Encoding]::UTF8, $true)
            try { $result.Content = $reader.ReadToEnd() } finally { $reader.Dispose() }
        }
        $boolOf = {
            param([string]$Name)
            if ($hdrs.ContainsKey($Name)) {
                $v = ([string]$hdrs[$Name]).Trim().ToLowerInvariant()
                return (@('true', '1', 'yes', 'y', 'on') -contains $v)
            }
            return $false
        }
        $result.HwidActive = & $boolOf 'x-hwid-active'
        $result.HwidNotSupported = & $boolOf 'x-hwid-not-supported'
        $result.HwidMaxDevices = & $boolOf 'x-hwid-max-devices-reached'
        $result.HwidLimit = & $boolOf 'x-hwid-limit'
        $currentHwid = if ($hwidEnabled) { $effectiveHwid } else { '[未启用]' }

        if ($result.HwidMaxDevices -or $result.HwidLimit) {
            $result.Error = '设备数量已达服务端上限（当前 HWID: ' + $currentHwid + '）。请在服务商面板删除旧设备或联系客服后重试。'
            return $result
        }
        if ($result.HwidNotSupported) {
            $result.Error = '服务端提示不支持当前 HWID 格式（当前 HWID: ' + $currentHwid + '）。请检查手动 HWID 或使用 FlClashX 兼容模式。'
            return $result
        }
        if ($result.Code -eq 404 -or $result.Code -eq 403) {
            if ($hwidEnabled) {
                $result.Error = '订阅拉取失败（HTTP ' + $result.Code + '）。服务端可能拒绝了当前设备的 HWID（' + $currentHwid + '）或订阅链接已失效。'
            } else {
                $result.Error = '订阅拉取失败（HTTP ' + $result.Code + '）。该面板可能启用了 HWID 设备限制，请在 mihomo-manage 的“7. 订阅请求设置”中开启 HWID 后重试。'
            }
            return $result
        }
        if ($result.Code -lt 200 -or $result.Code -ge 300) {
            $result.Error = '订阅拉取失败（HTTP ' + $result.Code + '）。'
            return $result
        }
        $result.Success = $true
        return $result
    } catch {
        $result.Error = '读取订阅响应失败：' + $_.Exception.Message
        return $result
    } finally {
        if ($resp) { try { $resp.Close() } catch { } }
    }
}

function Normalize-ExternalController {
    param([string]$Value)
    $v = ([string]$Value).Trim()
    $lower = $v.ToLowerInvariant()
    if ($v -eq '' -or $v -eq '-' -or @('off', 'none', 'disabled', 'false', '关闭') -contains $lower) { return '' }
    if ($v -match '^\d+$') { $v = '127.0.0.1:' + $v }
    elseif ($v -match '^:(\d+)$') { $v = '0.0.0.0:' + $Matches[1] }
    $hostPart = ''
    $portStr = ''
    if ($v -match '^\[([0-9A-Fa-f:]+)\]:(\d+)$') {
        $hostPart = '[' + $Matches[1] + ']'
        $portStr = $Matches[2]
    } elseif ($v -match '^([A-Za-z0-9._-]+):(\d+)$') {
        $hostPart = $Matches[1]
        $portStr = $Matches[2]
    } else {
        Write-Fail ('external-controller 格式无效：' + $v + '（示例：127.0.0.1:9090 或仅端口 9090）')
        return $null
    }
    $num = 0
    if (-not [int]::TryParse($portStr, [ref]$num) -or $num -lt 1 -or $num -gt 65535) {
        Write-Fail 'external-controller 端口必须是 1-65535 的整数。'
        return $null
    }
    return ($hostPart + ':' + $num)
}

function Get-CurrentMihomoPids {
    $ids = New-Object System.Collections.Generic.List[int]
    try {
        $filter = "Name='" + $script:ServiceName.Replace("'", "''") + "'"
        $svc = Get-CimInstance -ClassName Win32_Service -Filter $filter -ErrorAction Stop
        if ($svc -and $svc.ProcessId -gt 0) {
            $children = Get-CimInstance -ClassName Win32_Process -Filter ('ParentProcessId=' + [int]$svc.ProcessId) -ErrorAction SilentlyContinue
            foreach ($c in @($children)) {
                if ($c -and $c.Name -like 'mihomo*') { $ids.Add([int]$c.ProcessId) }
            }
        }
    } catch { }
    if ($ids.Count -eq 0) {
        try {
            $procs = Get-CimInstance -ClassName Win32_Process -Filter "Name='mihomo-windows-amd64.exe'" -ErrorAction SilentlyContinue
            foreach ($pr in @($procs)) {
                if ($pr -and $pr.ExecutablePath) {
                    try {
                        if ([IO.Path]::GetFullPath($pr.ExecutablePath) -ieq [IO.Path]::GetFullPath($script:MihomoExe)) {
                            $ids.Add([int]$pr.ProcessId)
                        }
                    } catch { }
                }
            }
        } catch { }
    }
    return @($ids)
}

function Test-ControllerPortAvailable {
    param([int]$Port, [string]$PreviousController = '')
    $listeners = @()
    $checked = $false
    try {
        $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction Stop)
        $checked = $true
    } catch { $checked = $false }
    if (-not $checked) {
        try {
            $lines = & netstat.exe -ano -p tcp 2>$null
            foreach ($line in @($lines)) {
                if ([string]$line -match '^\s*TCP\s+\S+:(\d+)\s+\S+\s+LISTENING\s+(\d+)\s*$') {
                    if ([int]$Matches[1] -eq $Port) {
                        $listeners += [pscustomobject]@{ OwningProcess = [int]$Matches[2] }
                    }
                }
            }
        } catch { }
    }
    if ($listeners.Count -eq 0) { return $true }
    $allowed = @(Get-CurrentMihomoPids)
    $prevPort = 0
    if ($PreviousController -match ':(\d+)$') { [void][int]::TryParse($Matches[1], [ref]$prevPort) }
    foreach ($l in $listeners) {
        $lpid = [int]$l.OwningProcess
        # 仅允许当前 mihomo 服务占用其原先已配置的 external-controller 端口（用于更新其他配置时校验通过）
        if (($allowed -contains $lpid) -and ($prevPort -eq $Port)) { continue }
        if ($allowed -notcontains $lpid -or $prevPort -ne $Port) {
            $pname = ''
            try { $p = Get-Process -Id $lpid -ErrorAction Stop; $pname = $p.ProcessName } catch { }
            if ($pname) {
                Write-Fail ('Web 管理端口 ' + $Port + ' 已被占用（PID=' + $lpid + '，进程=' + $pname + '），请更换端口后重试。')
            } else {
                Write-Fail ('Web 管理端口 ' + $Port + ' 已被占用（PID=' + $lpid + '），请更换端口后重试。')
            }
            return $false
        }
    }
    return $true
}

function Test-SettingsValues {
    param([System.Collections.IDictionary]$Settings)
    if (-not (Normalize-SubscriptionRequestSettings $Settings)) { return $false }
    if ([string]::IsNullOrWhiteSpace([string]$Settings['external_ui_name'])) { $Settings['external_ui_name'] = 'Default' }
    $ui = [string]$Settings['external_ui_name']
    if ($ui -notmatch '^[A-Za-z0-9._-]+$' -or $ui -eq '.' -or $ui -eq '..') {
        Write-Fail 'UI 目录名称不合法：只能是字母、数字、点、下划线和连字符。'
        return $false
    }
    $port = ([string]$Settings['mixed_port']).Trim()
    if ($port) {
        $num = 0
        if (($port -notmatch '^[0-9]+$') -or (-not [int]::TryParse($port, [ref]$num)) -or $num -lt 1 -or $num -gt 65535) {
            Write-Fail 'mixed-port 必须是 1-65535 的整数。'
            return $false
        }
    }
    foreach ($key in @('allow_lan', 'ipv6')) {
        $norm = Get-NormalizedBool ([string]$Settings[$key]) $true
        if ($null -eq $norm) { Write-Fail ($key + ' 只能是 true 或 false。'); return $false }
        $Settings[$key] = $norm
    }
    $norm = Get-NormalizedBool ([string]$Settings['tun_enable']) $false
    if ($null -eq $norm) { Write-Fail 'tun_enable 只能是 true 或 false。'; return $false }
    $Settings['tun_enable'] = $norm
    $controller = Normalize-ExternalController ([string]$Settings['external_controller'])
    if ($null -eq $controller) { return $false }
    $Settings['external_controller'] = $controller
    $extUi = ([string]$Settings['external_ui']).Trim()
    if ($extUi -eq '-') { $extUi = '' }
    $extUi = $extUi.Replace('\', '/')
    if ($extUi) {
        $segments = @($extUi -split '/')
        if ($extUi.StartsWith('/') -or $extUi -match '^[A-Za-z]:' -or
            $extUi -notmatch '^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$' -or
            $segments -contains '..' -or $segments -contains '.') {
            Write-Fail 'external-ui 必须是相对 conf 目录的安全子路径，例如 ui。'
            return $false
        }
    }
    $Settings['external_ui'] = $extUi
    if ($controller) {
        $portPart = $controller.Substring($controller.LastIndexOf(':') + 1)
        $ctrlPort = 0
        if (-not [int]::TryParse($portPart, [ref]$ctrlPort)) { Write-Fail 'external-controller 端口无效。'; return $false }
        if (-not (Test-ControllerPortAvailable -Port $ctrlPort -PreviousController $script:LoadedController)) { return $false }
    }
    if ([string]::IsNullOrWhiteSpace([string]$Settings['tun_stack'])) { $Settings['tun_stack'] = 'mixed' }
    if (@('mixed', 'system', 'gvisor') -notcontains ([string]$Settings['tun_stack'])) {
        Write-Fail 'tun stack 只能是 mixed、system 或 gvisor。'
        return $false
    }
    if ([string]::IsNullOrWhiteSpace([string]$Settings['tun_device'])) { $Settings['tun_device'] = 'utun10123' }
    $norm = Get-NormalizedBool ([string]$Settings['tun_auto_route']) $false
    if ($null -eq $norm) { Write-Fail 'tun auto-route 只能是 true 或 false。'; return $false }
    $Settings['tun_auto_route'] = $norm
    $norm = Get-NormalizedBool ([string]$Settings['tun_auto_detect_interface']) $false
    if ($null -eq $norm) { $Settings['tun_auto_detect_interface'] = 'true' } else { $Settings['tun_auto_detect_interface'] = $norm }
    $norm = Get-NormalizedBool ([string]$Settings['tun_strict_route']) $false
    if ($null -eq $norm) { $Settings['tun_strict_route'] = 'true' } else { $Settings['tun_strict_route'] = $norm }
    $norm = Get-NormalizedBool ([string]$Settings['dns_enable']) $true
    if ($null -eq $norm) { Write-Fail 'dns enable 只能是 true 或 false。'; return $false }
    $Settings['dns_enable'] = $norm
    return $true
}

# ── 交互输入 ──────────────────────────────────────────────────────────────────
function Read-KeepValue {
    param([string]$Label, [string]$Current, [switch]$AllowClear)
    $display = if ([string]::IsNullOrWhiteSpace($Current)) { '空' } else { $Current }
    $input = (Read-Host "  $Label [当前: $display]").Trim()
    if ($input -eq '') { return $Current }
    if ($input -eq '-' -and $AllowClear) { return '' }
    return $input
}

function Read-ExtendedSettings {
    param([System.Collections.IDictionary]$Settings)
    Write-Host '  留空（Enter）保留当前值；输入 - 可清空可选项。'
    $Settings['mixed_port'] = Read-KeepValue 'mixed-port（留空沿用订阅）' ([string]$Settings['mixed_port']) -AllowClear
    $Settings['allow_lan'] = Read-KeepValue 'allow-lan (true/false，留空沿用订阅)' ([string]$Settings['allow_lan']) -AllowClear
    $Settings['ipv6'] = Read-KeepValue 'ipv6 (true/false，留空沿用订阅)' ([string]$Settings['ipv6']) -AllowClear
    $Settings['tun_enable'] = Read-KeepValue 'TUN 启用 (true/false)' ([string]$Settings['tun_enable'])
    $Settings['tun_stack'] = Read-KeepValue 'TUN stack (mixed/system/gvisor)' ([string]$Settings['tun_stack'])
    $Settings['tun_device'] = Read-KeepValue 'TUN device' ([string]$Settings['tun_device'])
    $Settings['tun_auto_route'] = Read-KeepValue 'TUN auto-route (true/false)' ([string]$Settings['tun_auto_route'])
    $Settings['dns_enable'] = Read-KeepValue 'DNS 启用 (true/false，留空沿用订阅)' ([string]$Settings['dns_enable']) -AllowClear
    $Settings['dns_listen'] = Read-KeepValue 'DNS listen（如 0.0.0.0:1053，可留空）' ([string]$Settings['dns_listen']) -AllowClear
    $Settings['dns_nameserver'] = Read-KeepValue 'DNS nameserver（逗号分隔 IP/URL，可留空）' ([string]$Settings['dns_nameserver']) -AllowClear
    $Settings['dns_fallback'] = Read-KeepValue 'DNS fallback（逗号分隔 IP/URL，可留空）' ([string]$Settings['dns_fallback']) -AllowClear
}

# ── 配置校验 / 备份 / 回滚 ────────────────────────────────────────────────────
function Test-MihomoConfig {
    param([string]$CandidatePath)
    $script:LastValidationError = ''
    if (-not (Test-Path -LiteralPath $script:MihomoExe)) {
        $script:LastValidationError = '未找到内核：' + $script:MihomoExe
        return $false
    }
    $stage = Join-Path $env:TEMP ('mihomo-validate-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $stage | Out-Null
    try {
        Copy-Item -LiteralPath $CandidatePath -Destination (Join-Path $stage 'config.yaml') -Force
        foreach ($geo in @('GeoIP.dat', 'GeoSite.dat')) {
            $src = Join-Path $script:ConfDir $geo
            if (Test-Path -LiteralPath $src) { Copy-Item -LiteralPath $src -Destination (Join-Path $stage $geo) -Force }
        }
        $oldEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $output = (& $script:MihomoExe -t -d $stage 2>&1 | Out-String)
            $code = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $oldEap
        }
        if ($code -ne 0) {
            $script:LastValidationError = $output.Trim()
            return $false
        }
        return $true
    } catch {
        $script:LastValidationError = $_.Exception.Message
        return $false
    } finally {
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function New-ConfigBackup {
    $ts = Get-Date -Format 'yyyyMMdd-HHmmss'
    New-Item -ItemType Directory -Force -Path $script:BackupRoot | Out-Null
    $dir = Join-Path $script:BackupRoot ('backup-' + $ts)
    if (Test-Path -LiteralPath $dir) { $dir = $dir + '-' + $PID }
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    foreach ($name in @('config.yaml', 'subscription.yaml', 'user-settings.json')) {
        $src = Join-Path $script:ConfDir $name
        if (Test-Path -LiteralPath $src) {
            Copy-Item -LiteralPath $src -Destination (Join-Path $dir $name) -Force
        }
    }
    $old = Get-ChildItem -LiteralPath $script:BackupRoot -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like 'backup-*' } |
        Sort-Object Name -Descending | Select-Object -Skip 5
    foreach ($d in $old) {
        Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue
    }
    return $dir
}

function Restore-ConfigBackup {
    param([string]$BackupDir)
    if (-not (Test-Path -LiteralPath $BackupDir)) { return }
    foreach ($name in @('config.yaml', 'subscription.yaml', 'user-settings.json')) {
        $dst = Join-Path $script:ConfDir $name
        $src = Join-Path $BackupDir $name
        Clear-FileHidden $dst
        if (Test-Path -LiteralPath $src) {
            Copy-Item -LiteralPath $src -Destination $dst -Force
            Set-FileHidden $dst
            Restrict-FileAcl $dst
        } else {
            Remove-Item -LiteralPath $dst -Force -ErrorAction SilentlyContinue
        }
    }
}

function Write-ConfigContent {
    param([string]$Content)
    New-Item -ItemType Directory -Force -Path $script:ConfDir | Out-Null
    Clear-FileHidden $script:ConfigFile
    [IO.File]::WriteAllText($script:ConfigFile, $Content, (New-Object Text.UTF8Encoding($false)))
    Set-FileHidden $script:ConfigFile
    Restrict-FileAcl $script:ConfigFile
}

function Write-SubscriptionContent {
    param([string]$Content)
    New-Item -ItemType Directory -Force -Path $script:ConfDir | Out-Null
    Clear-FileHidden $script:SubscriptionFile
    [IO.File]::WriteAllText($script:SubscriptionFile, $Content, (New-Object Text.UTF8Encoding($false)))
    Set-FileHidden $script:SubscriptionFile
    Restrict-FileAcl $script:SubscriptionFile
}

# ── 服务辅助 ──────────────────────────────────────────────────────────────────
function Test-ServiceInstalled {
    $svc = Get-Service -Name $script:ServiceName -ErrorAction SilentlyContinue
    return ($null -ne $svc)
}

function Test-ServiceRunning {
    $svc = Get-Service -Name $script:ServiceName -ErrorAction SilentlyContinue
    return ($null -ne $svc -and $svc.Status -eq 'Running')
}

function Wait-ServiceStatus {
    param([string]$Name, [string]$TargetStatus, [int]$TimeoutSec = 15)
    for ($i = 0; $i -lt $TimeoutSec; $i++) {
        Start-Sleep -Seconds 1
        $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status.ToString() -eq $TargetStatus) { return $true }
    }
    return $false
}

function Stop-MihomoService {
    $svc = Get-Service -Name $script:ServiceName -ErrorAction SilentlyContinue
    if (-not $svc -or $svc.Status -eq 'Stopped') { return $true }
    try { Stop-Service -Name $script:ServiceName -Force -ErrorAction SilentlyContinue } catch { }
    try { & sc.exe stop $script:ServiceName | Out-Null } catch { }
    return (Wait-ServiceStatus -Name $script:ServiceName -TargetStatus 'Stopped' -TimeoutSec 15)
}

function Start-MihomoService {
    try { Start-Service -Name $script:ServiceName -ErrorAction SilentlyContinue } catch { }
    try { & sc.exe start $script:ServiceName | Out-Null } catch { }
    return (Wait-ServiceStatus -Name $script:ServiceName -TargetStatus 'Running' -TimeoutSec 15)
}

# ── 安装 ──────────────────────────────────────────────────────────────────────
function Install-Mihomo {
    Write-Step '安装 Mihomo'
    Add-InstallLog ("===== 开始安装 service=" + $script:ServiceName + " target=" + $script:TargetDir + " =====")
    if (Test-ServiceInstalled) {
        # 必须同时满足：文件完整 + 服务实际镜像路径就是本安装目录的 nssm.exe，才视为健康安装
        $healthy = $false
        $actualImg = Get-ServiceImagePath $script:ServiceName
        if ($actualImg -and (Test-Path -LiteralPath $script:MihomoExe) -and (Test-Path -LiteralPath $script:NssmExe)) {
            try {
                $healthy = ([IO.Path]::GetFullPath($actualImg) -ieq [IO.Path]::GetFullPath($script:NssmExe))
            } catch { $healthy = $false }
        }
        if ($healthy) {
            Write-Warn ("服务 '" + $script:ServiceName + "' 已存在。如需重新安装，请先通过选项 3 卸载。")
            Add-InstallLog ('服务已存在且路径匹配，中止安装。image=' + $actualImg)
            return $false
        }
        Write-Warn ("检测到残留或路径不一致的服务 '" + $script:ServiceName + "'（当前镜像: " + $actualImg + "），正在清理后重新安装...")
        Add-InstallLog ('检测到残留/不匹配服务，当前镜像=' + $actualImg)
        try { & sc.exe stop $script:ServiceName | Out-Null } catch { }
        try { & sc.exe delete $script:ServiceName | Out-Null } catch { }
        $gone = $false
        for ($i = 0; $i -lt 10; $i++) {
            Start-Sleep -Seconds 1
            if (-not (Get-Service -Name $script:ServiceName -ErrorAction SilentlyContinue)) { $gone = $true; break }
        }
        if (-not $gone) {
            Write-Fail ("无法清理残留服务 '" + $script:ServiceName + "'，请以管理员身份执行：sc delete " + $script:ServiceName)
            Add-InstallLog '残留服务删除失败。'
            return $false
        }
        Write-OK '残留服务已清理。'
        Add-InstallLog '残留服务已清理。'
    }

    # 修复旧版本错误 ACL（文件 DACL 被清空）导致无法覆盖文件的问题
    if (Test-Path -LiteralPath $script:TargetDir) {
        Add-InstallLog ('检测到已有安装目录，先修复目录权限：' + $script:TargetDir)
        Repair-DirectoryAcl $script:TargetDir
    }

    $settings = New-SettingsDefaults
    Write-Host '  请输入 Mihomo 订阅链接：'
    $subUrl = (Read-Host '  >').Trim()
    if ($subUrl -notmatch '^https?://') {
        Write-Fail '订阅链接必须是以 http:// 或 https:// 开头的非空地址。'
        return $false
    }
    $settings['subscription_url'] = $subUrl

    Write-Host '  以下字段可留空：'
    $settings['secret'] = (Read-Host '  Web 管理密钥 (secret)').Trim()
    $settings['auth'] = (Read-Host '  HTTP/SOCKS 认证 (格式 user:pass)').Trim()
    $uiInput = (Read-Host '  Web UI 目录名称，留空默认 "Default"').Trim()
    if ([string]::IsNullOrWhiteSpace($uiInput)) { $uiInput = 'Default' }
    $settings['external_ui_name'] = $uiInput
    $ctrlInput = (Read-Host '  Web 管理监听 external-controller（回车默认 127.0.0.1:9090，输入 off 关闭）').Trim()
    if ($ctrlInput -eq '') { $settings['external_controller'] = '127.0.0.1:9090' } else { $settings['external_controller'] = $ctrlInput }
    $extUiInput = (Read-Host '  Web UI 目录 external-ui（回车默认 ui）').Trim()
    if ($extUiInput -eq '') { $settings['external_ui'] = 'ui' } else { $settings['external_ui'] = $extUiInput }
    $hwidAns = (Read-Host '  是否发送 HWID 设备标识以兼容 Remnawave / 3x-ui 面板？[y/N]').Trim()
    if ($hwidAns -match '^[yY]') { $settings['hwid_enabled'] = 'true' } else { $settings['hwid_enabled'] = 'false' }
    $settings['hwid_override'] = ''
    $settings['subscription_user_agent'] = 'FlClashX/0.5.12'

    $extAns = (Read-Host '  是否自定义扩展配置（端口/TUN/DNS）？[y/N]').Trim()
    if ($extAns -match '^[yY]') {
        Read-ExtendedSettings $settings
    }
    if (-not (Test-SettingsValues $settings)) { return $false }
    Write-Info ('订阅 User-Agent: ' + [string]$settings['subscription_user_agent'])
    if ([string]$settings['hwid_enabled'] -eq 'true') {
        Write-Info ('已启用 HWID 请求头，当前设备 HWID: ' + (Get-EffectiveHwid $settings))
    }

    $tmp = Join-Path $env:TEMP ('mihomo-install-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $targetExisted = Test-Path -LiteralPath $script:TargetDir
    try {
        # 内核
        Write-Step '下载 Mihomo 内核'
        $coreZip = Join-Path $tmp 'mihomo.zip'
        $coreUrl = 'https://github.com/MetaCubeX/mihomo/releases/download/' + $MihomoVersion +
            '/mihomo-windows-amd64-' + $MihomoVersion + '.zip'
        Invoke-DownloadFile -Url $coreUrl -OutFile $coreZip -Desc 'Mihomo 内核'
        $coreExtract = Join-Path $tmp 'core'
        Expand-Archive -LiteralPath $coreZip -DestinationPath $coreExtract -Force
        $exe = Get-ChildItem -LiteralPath $coreExtract -Recurse -File -Filter 'mihomo*.exe' |
            Where-Object { $_.Name -notmatch 'service|update' } | Select-Object -First 1
        if (-not $exe) { throw '内核压缩包中未找到 mihomo exe 文件。' }

        # Geo 数据
        Write-Step '下载 GeoIP / GeoSite 数据'
        $geoIpTemp = Join-Path $tmp 'geoip.dat'
        $geoSiteTemp = Join-Path $tmp 'geosite.dat'
        Invoke-DownloadFile -Url 'https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.dat' -OutFile $geoIpTemp -Desc 'GeoIP 数据'
        Invoke-DownloadFile -Url 'https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geosite.dat' -OutFile $geoSiteTemp -Desc 'GeoSite 数据'

        # Web UI
        Write-Step '下载 Web UI'
        $uiZip = Join-Path $tmp 'ui.zip'
        Invoke-DownloadFile -Url 'https://codeload.github.com/MetaCubeX/metacubexd/zip/refs/heads/gh-pages' -OutFile $uiZip -Desc 'Web UI'
        $uiExtract = Join-Path $tmp 'ui'
        Expand-Archive -LiteralPath $uiZip -DestinationPath $uiExtract -Force
        $uiRoot = $uiExtract
        $uiChildren = @(Get-ChildItem -LiteralPath $uiExtract -Force)
        $uiDirs = @($uiChildren | Where-Object { $_.PSIsContainer })
        $uiFiles = @($uiChildren | Where-Object { -not $_.PSIsContainer })
        if ($uiDirs.Count -eq 1 -and $uiFiles.Count -eq 0) { $uiRoot = $uiDirs[0].FullName }

        # NSSM
        Write-Step '下载 NSSM'
        $nssmZip = Join-Path $tmp 'nssm.zip'
        Invoke-DownloadFile -Url 'https://nssm.cc/release/nssm-2.24.zip' -OutFile $nssmZip -Desc 'NSSM'
        $nssmExtract = Join-Path $tmp 'nssm'
        Expand-Archive -LiteralPath $nssmZip -DestinationPath $nssmExtract -Force
        $nssmFile = Get-ChildItem -LiteralPath $nssmExtract -Recurse -File -Filter 'nssm.exe' |
            Where-Object { $_.FullName -match '\\win64\\' } | Select-Object -First 1
        if (-not $nssmFile) {
            $nssmFile = Get-ChildItem -LiteralPath $nssmExtract -Recurse -File -Filter 'nssm.exe' | Select-Object -First 1
        }
        if (-not $nssmFile) { throw 'NSSM 压缩包中未找到 nssm.exe。' }

        # 订阅
        Write-Step '拉取订阅配置'
        $subTemp = Join-Path $tmp 'subscription.yaml'
        $fetch = Get-SubscriptionResponse -Url ([string]$settings['subscription_url']) -Settings $settings
        if (-not $fetch.Success) { throw $fetch.Error }
        if ([string]::IsNullOrWhiteSpace($fetch.Content)) { throw '订阅内容为空。' }
        [IO.File]::WriteAllText($subTemp, $fetch.Content, (New-Object Text.UTF8Encoding($false)))
        $subContent = $fetch.Content
        Write-OK '订阅拉取成功。'
        if ($fetch.HwidActive) { Write-Info '服务端已识别 HWID（x-hwid-active: true）。' }

        # 组装并校验（自动剔除订阅中与控制块冲突的顶层键）
        Write-Step '组装并校验配置'
        $candidate = Join-Path $tmp 'config.yaml'
        $mergedContent = Merge-ConfigContent -Settings $settings -SubContent $subContent
        [IO.File]::WriteAllText($candidate, $mergedContent, (New-Object Text.UTF8Encoding($false)))

        New-Item -ItemType Directory -Force -Path $script:ConfDir | Out-Null
        foreach ($f in @($script:MihomoExe, (Join-Path $script:ConfDir 'GeoIP.dat'), (Join-Path $script:ConfDir 'GeoSite.dat'), $script:NssmExe)) {
            Clear-FileHidden $f
        }
        Copy-Item -LiteralPath $exe.FullName -Destination $script:MihomoExe -Force
        Copy-Item -LiteralPath $geoIpTemp -Destination (Join-Path $script:ConfDir 'GeoIP.dat') -Force
        Copy-Item -LiteralPath $geoSiteTemp -Destination (Join-Path $script:ConfDir 'GeoSite.dat') -Force
        if (-not (Test-MihomoConfig -CandidatePath $candidate)) {
            throw ('配置校验失败：' + $script:LastValidationError)
        }
        Write-OK '配置校验通过。'
        Add-InstallLog '配置校验通过。'

        # 写入文件
        Write-Step '写入配置与文件'
        Clear-FileHidden $script:NssmExe
        Copy-Item -LiteralPath $nssmFile.FullName -Destination $script:NssmExe -Force
        $uiDest = Get-UiFolderPath ([string]$settings['external_ui']) ([string]$settings['external_ui_name'])
        if (Test-Path -LiteralPath $uiDest) {
            Clear-TreeAttributes $uiDest
            Remove-Item -LiteralPath $uiDest -Recurse -Force
        }
        New-Item -ItemType Directory -Force -Path $uiDest | Out-Null
        Get-ChildItem -LiteralPath $uiRoot -Force | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination $uiDest -Recurse -Force
        }
        Write-SubscriptionContent $subContent
        Write-ConfigContent $mergedContent
        Write-UserSettings $settings
        Save-State
        Add-InstallLog '文件写入完成，进入 ACL 与服务注册。'

        # 隐藏属性（ACL 在服务启动成功后应用，避免影响服务注册）
        try { & attrib.exe +H +S $script:TargetDir | Out-Null } catch { }
        try { & attrib.exe +H +S (Join-Path $script:TargetDir '*') /S /D | Out-Null } catch { }

        # 注册服务
        Write-Step '注册 Windows 服务'
        $appParams = if ($script:ConfDir -match '\s') { '-d "' + $script:ConfDir + '"' } else { '-d ' + $script:ConfDir }
        $nssmCmds = @(
            @('install', $script:ServiceName, $script:MihomoExe),
            @('set', $script:ServiceName, 'AppParameters', $appParams),
            @('set', $script:ServiceName, 'AppDirectory', $script:TargetDir),
            @('set', $script:ServiceName, 'Description', 'Better Secure System.'),
            @('set', $script:ServiceName, 'DisplayName', $script:ServiceName),
            @('set', $script:ServiceName, 'Start', 'SERVICE_DELAYED_AUTO_START')
        )
        foreach ($cmd in $nssmCmds) {
            $oldEap = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                $out = (& $script:NssmExe @cmd 2>&1 | Out-String)
                $code = $LASTEXITCODE
            } finally {
                $ErrorActionPreference = $oldEap
            }
            Add-InstallLog ("NSSM: nssm " + ($cmd -join ' ') + " => exit=" + $code + " out=" + ($out -replace "`r?`n", ' ').Trim())
            if ($code -ne 0) {
                throw ('NSSM 命令失败（退出码 ' + $code + '）：nssm ' + ($cmd -join ' ') + ' ' + $out.Trim())
            }
        }
        Write-OK ("服务 '" + $script:ServiceName + "' 已注册（延时自启动）。")
        Add-InstallLog 'NSSM 服务注册完成。'

        Write-Step '启动服务'
        try { & $script:NssmExe start $script:ServiceName | Out-Null } catch { }
        $started = Wait-ServiceStatus -Name $script:ServiceName -TargetStatus 'Running' -TimeoutSec 15
        if ($started) {
            Start-Sleep -Seconds 2
            $started = Test-ServiceRunning
        }
        if (-not $started) {
            Write-Warn '服务未能在 15 秒内稳定运行，请通过选项 2 检查。'
            Add-InstallLog '服务未能在 15 秒内稳定运行。'
            return $false
        }
        Write-OK '服务已启动，状态：Running。'
        Add-InstallLog '服务启动成功。'

        # 服务稳定运行后再收紧目录 ACL，避免权限处理影响 NSSM 注册/启动
        Restrict-DirAcl $script:TargetDir
        Add-InstallLog '目录 ACL 已收紧。'

        Write-Host ''
        Write-Host '================================================' -ForegroundColor Green
        Write-Host '  [成功] Mihomo 安装完成！' -ForegroundColor Green
        Write-Host ''
        Write-Host '  后续请在新终端中运行以下命令管理：' -ForegroundColor White
        Write-Host '    mihomo-manage' -ForegroundColor Cyan
        Write-Host '================================================' -ForegroundColor Green
        return $true
    } catch {
        $errMsg = $_.Exception.Message
        Add-InstallLog ("安装异常：" + $errMsg)
        Add-InstallLog ("异常位置：" + ($_.InvocationInfo.PositionMessage -replace "`r?`n", ' '))
        Add-InstallLog ("堆栈：" + ($_.ScriptStackTrace -replace "`r?`n", ' | '))
        Write-Fail $errMsg
        # 清理本次可能残留的半成品服务与目录
        try {
            if (Test-ServiceInstalled) {
                try { & sc.exe delete $script:ServiceName | Out-Null } catch { }
            }
        } catch { }
        if (-not $targetExisted -and (Test-Path -LiteralPath $script:TargetDir)) {
            try {
                try { & attrib.exe -H -S -R (Join-Path $script:TargetDir '*') /S /D | Out-Null } catch { }
                try { & attrib.exe -H -S -R $script:TargetDir | Out-Null } catch { }
                Remove-Item -LiteralPath $script:TargetDir -Recurse -Force -ErrorAction SilentlyContinue
            } catch { }
        }
        Add-InstallLog '安装失败清理完成。'
        return $false
    } finally {
        try { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}

# ── 事务式配置更新（供更新订阅/修改变量复用）─────────────────────────────────
function Invoke-TransactionalUpdate {
    param(
        [System.Collections.IDictionary]$NewSettings,
        [string]$SubContent,
        [bool]$RestartIfRunning
    )
    if (-not (Test-Path -LiteralPath $script:MihomoExe)) {
        Write-Fail ('未找到内核 ' + $script:MihomoExe + '，请先通过选项 1 安装/修复。')
        return $false
    }
    if (-not (Test-SettingsValues $NewSettings)) {
        Write-Fail '配置变量校验失败，现有配置未改动。'
        return $false
    }
    $tmp = Join-Path $env:TEMP ('mihomo-update-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    try {
        $candidate = Join-Path $tmp 'config.yaml'
        $content = Merge-ConfigContent -Settings $NewSettings -SubContent $SubContent
        [IO.File]::WriteAllText($candidate, $content, (New-Object Text.UTF8Encoding($false)))
        if (-not (Test-MihomoConfig -CandidatePath $candidate)) {
            Write-Fail ("新配置校验失败，现有配置未改动：`n" + $script:LastValidationError)
            return $false
        }
        Write-OK '新配置校验通过。'

        $wasRunning = Test-ServiceRunning
        $doRestart = $wasRunning -and $RestartIfRunning
        if ($doRestart) {
            Write-Step '停止服务'
            if (-not (Stop-MihomoService)) {
                Write-Warn '服务未能在 15 秒内停止，尝试继续更新。'
            }
        }

        Write-Step '备份旧配置'
        $backup = New-ConfigBackup

        Write-Step '写入新配置'
        try {
            Write-SubscriptionContent $SubContent
            Write-ConfigContent $content
            Write-UserSettings $NewSettings
            if ($wasRunning -and $RestartIfRunning) {
                Write-Step '启动服务'
                $okStart = Start-MihomoService
                if ($okStart) {
                    Start-Sleep -Seconds 2
                    $okStart = Test-ServiceRunning
                }
                if (-not $okStart) { throw '服务启动失败' }
            }
        } catch {
            $err = $_.Exception.Message
            Write-Fail ('应用配置失败：' + $err + '；正在回滚...')
            Restore-ConfigBackup -BackupDir $backup
            if ($wasRunning) {
                $null = Start-MihomoService
                if (-not (Test-ServiceRunning)) {
                    Write-Warn '旧配置也未能启动，请检查服务日志。'
                }
            }
            return $false
        }
        return $true
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ── 更新订阅 ──────────────────────────────────────────────────────────────────
function Update-SubscriptionCore {
    param([string]$NewUrl)
    if (-not (Test-Path -LiteralPath $script:MihomoExe)) {
        Write-Fail '未找到内核，请先通过选项 1 安装/修复。'
        return $false
    }
    $tmp = Join-Path $env:TEMP ('mihomo-sub-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    try {
        $settings = Read-UserSettings
        Write-Step '拉取订阅配置'
        $fetch = Get-SubscriptionResponse -Url $NewUrl -Settings $settings
        if (-not $fetch.Success) {
            Write-Fail ($fetch.Error + ' 现有配置未改动。')
            return $false
        }
        if ([string]::IsNullOrWhiteSpace($fetch.Content)) {
            Write-Fail '订阅内容为空，现有配置未改动。'
            return $false
        }
        $subContent = $fetch.Content
        Write-OK '配置拉取成功。'
        if ($fetch.HwidActive) { Write-Info '服务端已识别 HWID（x-hwid-active: true）。' }
        $settings['subscription_url'] = $NewUrl
        $result = Invoke-TransactionalUpdate -NewSettings $settings -SubContent $subContent -RestartIfRunning $true
        if ($result) {
            if (Test-ServiceRunning) { Write-OK '服务已重新启动，订阅更新完成。' }
            else { Write-OK '配置文件已更新（服务当前未运行，下次启动生效）。' }
        }
        return $result
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Update-Subscription {
    Write-Step '更新订阅'
    $settings = Read-UserSettings
    $newUrl = ''
    if (-not [string]::IsNullOrWhiteSpace([string]$settings['subscription_url'])) {
        Write-Host '  已保存订阅链接。直接按 Enter 使用已保存链接，或输入新的订阅链接：'
        $inp = (Read-Host '  >').Trim()
        if ([string]::IsNullOrWhiteSpace($inp)) { $newUrl = [string]$settings['subscription_url'] } else { $newUrl = $inp }
    } else {
        $newUrl = (Read-Host '  请输入订阅链接').Trim()
    }
    if ($newUrl -notmatch '^https?://') {
        Write-Fail '订阅链接必须是以 http:// 或 https:// 开头的非空地址。'
        return
    }
    $null = Update-SubscriptionCore -NewUrl $newUrl
}

# ── 修改配置变量 ──────────────────────────────────────────────────────────────
function Update-Variables {
    Write-Step '修改配置变量'
    if (-not (Test-Path -LiteralPath $script:SubscriptionFile)) {
        Write-Fail '订阅文件不存在，请先通过选项 4 更新订阅或选项 1 安装。'
        return
    }
    $settings = Read-UserSettings
    $oldUi = [string]$settings['external_ui_name']
    if ([string]::IsNullOrWhiteSpace($oldUi)) { $oldUi = 'Default' }
    $oldUiBase = [string]$settings['external_ui']
    if ([string]::IsNullOrWhiteSpace($oldUiBase)) { $oldUiBase = 'ui' }
    Write-Host '  直接按 Enter 保留当前值；输入 - 清空可选项。'
    $settings['secret'] = Read-KeepValue 'Web 管理密钥 (secret)' ([string]$settings['secret']) -AllowClear
    $settings['auth'] = Read-KeepValue 'HTTP/SOCKS 认证 (user:pass)' ([string]$settings['auth']) -AllowClear
    $uiCur = [string]$settings['external_ui_name']
    if ([string]::IsNullOrWhiteSpace($uiCur)) { $uiCur = 'Default' }
    $settings['external_ui_name'] = Read-KeepValue 'Web UI 目录名称 (external-ui-name)' $uiCur
    $settings['external_controller'] = Read-KeepValue 'Web 管理监听 external-controller（如 127.0.0.1:9090 或仅端口，输入 - 关闭）' ([string]$settings['external_controller']) -AllowClear
    $extUiCur = [string]$settings['external_ui']
    if ([string]::IsNullOrWhiteSpace($extUiCur)) { $extUiCur = 'ui' }
    $settings['external_ui'] = Read-KeepValue 'Web UI 目录 external-ui（默认 ui，输入 - 留空）' $extUiCur -AllowClear
    if (-not (Test-SettingsValues $settings)) { return }

    $extAns = (Read-Host '  是否修改扩展配置（端口/TUN/DNS）？[y/N]').Trim()
    if ($extAns -match '^[yY]') {
        Read-ExtendedSettings $settings
        if (-not (Test-SettingsValues $settings)) { return }
    }

    $restartIfRunning = $true
    if (Test-ServiceRunning) {
        $ans = (Read-Host '  服务正在运行，是否立即重启以应用新配置？[Y/n]').Trim()
        if ($ans -match '^[nN]') { $restartIfRunning = $false }
    }
    $subContent = [IO.File]::ReadAllText($script:SubscriptionFile, [Text.Encoding]::UTF8)
    $result = Invoke-TransactionalUpdate -NewSettings $settings -SubContent $subContent -RestartIfRunning $restartIfRunning
    if ($result) {
        $newUi = [string]$settings['external_ui_name']
        if ([string]::IsNullOrWhiteSpace($newUi)) { $newUi = 'Default' }
        $oldUiDir = Get-UiFolderPath $oldUiBase $oldUi
        $newUiDir = Get-UiFolderPath ([string]$settings['external_ui']) $newUi
        $legacyUiDir = Get-UiFolderPath 'ui' $newUi
        if (-not (Test-Path -LiteralPath $newUiDir)) {
            $srcUiDir = $null
            if ($oldUiDir -and ($oldUiDir -ine $newUiDir) -and (Test-Path -LiteralPath $oldUiDir)) {
                $srcUiDir = $oldUiDir
            } elseif ((Test-Path -LiteralPath $legacyUiDir) -and ($legacyUiDir -ine $newUiDir)) {
                $srcUiDir = $legacyUiDir
            }
            if ($srcUiDir) {
                try {
                    $uiParent = Split-Path -Parent $newUiDir
                    if ($uiParent) { New-Item -ItemType Directory -Force -Path $uiParent | Out-Null }
                    Copy-Item -LiteralPath $srcUiDir -Destination $newUiDir -Recurse -Force
                    try { & attrib.exe +H +S $newUiDir /S /D | Out-Null } catch { }
                } catch { }
            }
        }
        if (Test-ServiceRunning -and $restartIfRunning) { Write-OK '服务已重启，新配置已生效。' }
        else { Write-OK '配置变量已保存（重启服务后生效）。' }
    }
}

# ── 定时自动更新 ──────────────────────────────────────────────────────────────
function Unregister-AutoUpdateTask {
    try {
        $existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($existing) {
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
        }
    } catch { }
}

function Set-AutoUpdateSchedule {
    Write-Step '订阅自动更新设置'
    $settings = Read-UserSettings
    Write-Host ('  当前设置：' + [string]$settings['auto_update_sub'])
    Write-Host '  1. 关闭'
    Write-Host '  2. 每天 04:00'
    Write-Host '  3. 每 12 小时（04:00 / 16:00）'
    Write-Host '  4. 每周日 04:00'
    $choice = (Read-Host '  请选择 [1-4]').Trim()
    $mode = ''
    switch ($choice) {
        '1' { $mode = 'off' }
        '2' { $mode = 'daily' }
        '3' { $mode = '12h' }
        '4' { $mode = 'weekly' }
        default { Write-Fail '无效选项，设置未改动。'; return }
    }
    $settings['auto_update_sub'] = $mode
    Write-UserSettings $settings
    Unregister-AutoUpdateTask
    if ($mode -eq 'off') {
        Write-OK '订阅自动更新已关闭。'
        return
    }
    try {
        New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
        Restrict-FileAcl $LogFile
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
            -Argument ('-NoProfile -ExecutionPolicy Bypass -File "' + $ManagerScript + '" -AutoUpdateSub')
        $at1 = (Get-Date).Date.AddHours(4)
        $at2 = (Get-Date).Date.AddHours(16)
        $triggers = @()
        switch ($mode) {
            'daily'  { $triggers = @(New-ScheduledTaskTrigger -Daily -At $at1) }
            '12h'    { $triggers = @((New-ScheduledTaskTrigger -Daily -At $at1), (New-ScheduledTaskTrigger -Daily -At $at2)) }
            'weekly' { $triggers = @(New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At $at1) }
        }
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        $taskSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
        Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $triggers `
            -Principal $principal -Settings $taskSettings -Force | Out-Null
        Write-OK ('订阅自动更新已启用（' + $mode + '）。')
    } catch {
        Write-Fail ('创建计划任务失败：' + $_.Exception.Message)
    }
}

function Invoke-AutoUpdateSubscription {
    $script:AutoMode = $true
    try {
        New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
        if (Test-Path -LiteralPath $LogFile) {
            try {
                if ((Get-Item -LiteralPath $LogFile).Length -gt 1048576) {
                    $tail = Get-Content -LiteralPath $LogFile -Tail 500 -Encoding UTF8
                    [IO.File]::WriteAllLines($LogFile, $tail, (New-Object Text.UTF8Encoding($false)))
                }
            } catch { }
        }
        Add-AutoLog '开始自动更新订阅'
        $settings = Read-UserSettings
        $url = [string]$settings['subscription_url']
        if ([string]::IsNullOrWhiteSpace($url)) {
            Write-Fail '未保存订阅链接'
            return 1
        }
        $ok = Update-SubscriptionCore -NewUrl $url
        if ($ok) { Write-OK '自动更新成功' } else { Write-Fail '自动更新失败' }
        if ($ok) { return 0 } else { return 1 }
    } finally {
        $script:AutoMode = $false
    }
}

# ── 卸载 ──────────────────────────────────────────────────────────────────────
function Remove-Mihomo {
    Write-Step '卸载'
    Write-Host ''
    Write-Warn ('此操作将删除服务及 ' + $script:TargetDir + ' 目录下所有数据，且不可恢复！')
    $confirm = (Read-Host '  确认卸载？输入 y 确认，其他取消 [y/N]').Trim()
    if ($confirm -notmatch '^[yY]$') {
        Write-Info '已取消。'
        return $true
    }
    $purge = $false
    $purgeAns = (Read-Host '  是否同时彻底卸载 mihomo-manage 管理器、定时任务与日志？[y/N]').Trim()
    if ($purgeAns -match '^[yY]$') { $purge = $true }

    Unregister-AutoUpdateTask

    if (Test-ServiceInstalled) {
        Write-Step '停止并删除服务'
        $null = Stop-MihomoService
        try { & sc.exe delete $script:ServiceName | Out-Null } catch { }
        Start-Sleep -Seconds 1
        Write-OK ("服务 '" + $script:ServiceName + "' 已删除。")
    } else {
        Write-Warn '服务不存在，跳过服务清理。'
    }

    if (Test-Path -LiteralPath $script:TargetDir) {
        Write-Step ('删除安装目录 ' + $script:TargetDir)
        try { & attrib.exe -H -S -R (Join-Path $script:TargetDir '*') /S /D | Out-Null } catch { }
        try { & attrib.exe -H -S -R $script:TargetDir | Out-Null } catch { }
        $removed = $false
        for ($i = 0; $i -lt 5; $i++) {
            try {
                Remove-Item -LiteralPath $script:TargetDir -Recurse -Force -ErrorAction Stop
                $removed = $true
                break
            } catch {
                Start-Sleep -Seconds 1
            }
        }
        if ($removed) { Write-OK '目录已删除。' }
        else { Write-Warn ('目录删除失败，请手动删除：' + $script:TargetDir) }
    }

    if ($purge) {
        Write-Step '彻底卸载管理器'
        try {
            $sysPath = [Environment]::GetEnvironmentVariable('PATH', 'Machine')
            if ($sysPath) {
                $normTarget = $ManagerDir.TrimEnd('\').ToLowerInvariant()
                $parts = @($sysPath.Split(';') | Where-Object {
                    $_.Trim().TrimEnd('\').ToLowerInvariant() -ne $normTarget
                })
                [Environment]::SetEnvironmentVariable('PATH', ($parts -join ';'), 'Machine')
            }
        } catch { }
        Remove-Item -LiteralPath $ManagerCmd -Force -ErrorAction SilentlyContinue
        try {
            Remove-Item -LiteralPath $ManagerDir -Recurse -Force -ErrorAction Stop
        } catch {
            try {
                Start-Process cmd.exe -WindowStyle Hidden -ArgumentList ('/c ping -n 3 127.0.0.1 >nul & rmdir /s /q "' + $ManagerDir + '"')
            } catch { }
        }
        Write-OK 'mihomo-manage 已彻底卸载。'
        return $false
    }

    Write-Host ''
    Write-Host '================================================' -ForegroundColor Green
    Write-OK 'Mihomo 服务已卸载，mihomo-manage 管理器保留。'
    Write-Host '  可随时运行 mihomo-manage 重新安装。'
    Write-Host '================================================' -ForegroundColor Green
    return $true
}

# ── 状态 ──────────────────────────────────────────────────────────────────────
function Show-Status {
    Write-Step '检查服务状态'
    $svc = Get-Service -Name $script:ServiceName -ErrorAction SilentlyContinue
    if (-not $svc) {
        Write-Warn ("服务 '" + $script:ServiceName + "' 未安装。")
        return
    }
    $color = if ($svc.Status -eq 'Running') { 'Green' } else { 'Yellow' }
    Write-Host ('  服务名称 : ' + $svc.Name)
    Write-Host ('  显示名称 : ' + $svc.DisplayName)
    Write-Host ('  运行状态 : ' + $svc.Status) -ForegroundColor $color
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $qcOut = & sc.exe qc $script:ServiceName 2>&1 | Out-String } finally { $ErrorActionPreference = $oldEap }
    $startLine = ($qcOut -split "`r?`n" | Where-Object { $_ -match 'START_TYPE' } | Select-Object -First 1)
    if ($startLine) { Write-Host ('  启动类型 : ' + $startLine.Trim()) }
    Write-Host ('  安装目录 : ' + $script:TargetDir)
    Write-Host ('  配置文件 : ' + $script:ConfigFile)
    $settings = Read-UserSettings
    $controller = [string]$settings['external_controller']
    if (-not [string]::IsNullOrWhiteSpace($controller)) {
        $secretShow = [string]$settings['secret']
        if ([string]::IsNullOrWhiteSpace($secretShow)) { $secretShow = '未设置' }
        Write-Info ('Web UI: http://' + $controller + '/ui/ （密钥：' + $secretShow + '）')
    } else {
        Write-Info 'Web UI: 未启用（external-controller 为空）'
    }
    Write-Host ''
    try {
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($task) { Write-Info '订阅自动更新：已启用' } else { Write-Info '订阅自动更新：未启用' }
    } catch { }
}

# ── 订阅请求设置（HWID / User-Agent）──────────────────────────────────────────
function Show-SubscriptionSettings {
    $settings = Read-UserSettings
    while ($true) {
        $enabledTxt = if ([string]$settings['hwid_enabled'] -eq 'true') { '开启' } else { '关闭' }
        $ovShow = [string]$settings['hwid_override']
        if ([string]::IsNullOrWhiteSpace($ovShow)) { $ovShow = '未设置（自动）' }
        $sourceTxt = if (-not [string]::IsNullOrWhiteSpace([string]$settings['hwid_override'])) { '手动覆盖' } else { '自动生成（FlClashX 兼容）' }
        $uaShow = [string]$settings['subscription_user_agent']
        if ([string]::IsNullOrWhiteSpace($uaShow)) { $uaShow = 'FlClashX/0.5.12' }
        $effective = Get-EffectiveHwid $settings
        Clear-Host
        Write-Host ''
        Write-Host '================================================' -ForegroundColor Cyan
        Write-Host '    订阅请求设置（HWID / User-Agent）' -ForegroundColor Cyan
        Write-Host '================================================' -ForegroundColor Cyan
        Write-Host ('  1. 发送 HWID 设备标识：' + $enabledTxt)
        Write-Host ('  2. 手动 HWID 覆盖 [当前: ' + $ovShow + ']')
        Write-Host ('  3. User-Agent [当前: ' + $uaShow + ']')
        Write-Host '  4. 测试拉取订阅'
        Write-Host '  0. 返回主菜单'
        Write-Host '------------------------------------------------' -ForegroundColor DarkGray
        Write-Host ('  当前设备 HWID : ' + $effective + '（' + $sourceTxt + '）') -ForegroundColor Cyan
        Write-Host ('  设备信息      : Windows / ' + (Get-DeviceOsVersion) + ' / ' + (Get-DeviceModelName))
        Write-Host '================================================' -ForegroundColor Cyan
        $choice = (Read-Host '  请选择 [0-4]').Trim()
        switch ($choice) {
            '1' {
                if ([string]$settings['hwid_enabled'] -eq 'true') {
                    $settings['hwid_enabled'] = 'false'
                    Write-OK '已关闭 HWID 请求头。'
                } else {
                    $settings['hwid_enabled'] = 'true'
                    Write-OK ('已开启 HWID 请求头（User-Agent：' + $uaShow + '）。')
                }
                if (Normalize-SubscriptionRequestSettings $settings) {
                    Write-UserSettings $settings
                    Write-OK '订阅请求设置已保存。'
                }
            }
            '2' {
                $inp = (Read-Host '  输入手动 HWID（10-64 位字母/数字/=/-, 回车保留, - 恢复自动）').Trim()
                if ($inp -eq '-') { $settings['hwid_override'] = '' }
                elseif ($inp -ne '') { $settings['hwid_override'] = $inp }
                if (Normalize-SubscriptionRequestSettings $settings) {
                    Write-UserSettings $settings
                    Write-OK '手动 HWID 设置已保存。'
                } else {
                    Write-Warn 'HWID 格式无效，未保存。'
                    $settings = Read-UserSettings
                }
            }
            '3' {
                Write-Host ('  当前 User-Agent：' + $uaShow)
                $inp = (Read-Host '  回车保留；输入 1 使用内置预设 FlClashX/0.5.12；输入 - 恢复预设；或输入自定义 UA').Trim()
                if ($inp -eq '1' -or $inp -eq '-') { $settings['subscription_user_agent'] = 'FlClashX/0.5.12' }
                elseif ($inp -ne '') { $settings['subscription_user_agent'] = $inp }
                if (Normalize-SubscriptionRequestSettings $settings) {
                    Write-UserSettings $settings
                    Write-OK ('User-Agent 已保存：' + [string]$settings['subscription_user_agent'])
                } else {
                    Write-Warn 'User-Agent 无效，未保存。'
                    $settings = Read-UserSettings
                }
            }
            '4' {
                $testUrl = [string]$settings['subscription_url']
                if ([string]::IsNullOrWhiteSpace($testUrl)) {
                    $testUrl = (Read-Host '  请输入测试订阅链接').Trim()
                }
                if ($testUrl -notmatch '^https?://') {
                    Write-Fail '订阅链接必须是以 http:// 或 https:// 开头的地址。'
                } else {
                    Write-Info '正在测试拉取订阅...'
                    $fetch = Get-SubscriptionResponse -Url $testUrl -Settings $settings
                    if ($fetch.Success) {
                        Write-OK ('订阅拉取成功（HTTP ' + $fetch.Code + '，' + $fetch.Content.Length + ' 字符）。')
                        if ($fetch.HwidActive) { Write-Info '服务端已识别 HWID（x-hwid-active: true）。' }
                        if ([string]$settings['hwid_enabled'] -eq 'true') {
                            Write-Info ('本次发送 HWID：' + (Get-EffectiveHwid $settings))
                        }
                    } else {
                        Write-Fail $fetch.Error
                    }
                }
                Pause-Return
            }
            '0' { return }
            default { Write-Host '  无效选项，请输入 0-4。' -ForegroundColor Yellow }
        }
    }
}

# ── 菜单与入口 ────────────────────────────────────────────────────────────────
function Show-Menu {
    Clear-Host
    Write-Host ''
    Write-Host '  ╔══════════════════════════════════════════╗' -ForegroundColor Cyan
    Write-Host '  ║       Mihomo 管理工具 (Windows)          ║' -ForegroundColor Cyan
    Write-Host '  ╠══════════════════════════════════════════╣' -ForegroundColor Cyan
    Write-Host '  ║  1. 安装 / 重新安装 Mihomo 服务          ║' -ForegroundColor White
    Write-Host '  ║  2. 检查服务状态                         ║' -ForegroundColor White
    Write-Host '  ║  3. 卸载                                 ║' -ForegroundColor White
    Write-Host '  ║  4. 更新订阅                             ║' -ForegroundColor White
    Write-Host '  ║  5. 修改配置变量                         ║' -ForegroundColor White
    Write-Host '  ║  6. 订阅自动更新设置                     ║' -ForegroundColor White
    Write-Host '  ║  7. 订阅请求设置（HWID / UA）            ║' -ForegroundColor White
    Write-Host '  ║  0. 退出                                 ║' -ForegroundColor White
    Write-Host '  ╚══════════════════════════════════════════╝' -ForegroundColor Cyan
    Write-Host ''
}

Load-State

if ($AutoUpdateSub) {
    $code = Invoke-AutoUpdateSubscription
    exit $code
}

if ($BootstrapInstall) {
    $ok = $false
    try {
        $ok = Install-Mihomo
    } catch {
        Add-InstallLog ("引导安装未捕获异常：" + $_.Exception.Message)
        Add-InstallLog ("位置：" + ($_.InvocationInfo.PositionMessage -replace "`r?`n", ' '))
        Write-Fail $_.Exception.Message
        $ok = $false
    }
    if ($ok) { exit 0 } else { exit 1 }
}

while ($true) {
    Show-Menu
    $choice = (Read-Host '  请输入选项').Trim()
    switch ($choice) {
        '1' {
            $null = Install-Mihomo
            Pause-Return
        }
        '2' {
            Show-Status
            Pause-Return
        }
        '3' {
            $keepGoing = Remove-Mihomo
            if (-not $keepGoing) { exit 0 }
            Pause-Return
        }
        '4' {
            Update-Subscription
            Pause-Return
        }
        '5' {
            Update-Variables
            Pause-Return
        }
        '6' {
            Set-AutoUpdateSchedule
            Pause-Return
        }
        '7' {
            Show-SubscriptionSettings
            Pause-Return
        }
        '0' { exit 0 }
        default {
            Write-Host '  无效选项，请输入 0-7。' -ForegroundColor Yellow
            Start-Sleep -Seconds 1
        }
    }
}
