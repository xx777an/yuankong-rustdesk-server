# Yuankong Server - Windows one-click installer (hbbs + hbbr as Windows services via NSSM)
# Usage:
#   .\install.ps1 -ServerAddress 1.2.3.4
#   .\install.ps1 -ServerAddress yk.example.com -SkipFirewall
# Idempotent: re-running updates binaries and re-registers services, keeps existing key/database.
[CmdletBinding()]
# Modified by Yuankong fork (2027-01-01): Yuankong Server one-click installer; source offer printed on completion.
param(
    [string]$InstallDir = "$env:ProgramFiles\Yuankong Server",
    [string]$DataDir = "$env:ProgramData\YuankongServer\data",
    [string]$LogDir = "$env:ProgramData\YuankongServer\logs",
    [string]$ServerAddress = "",
    [string]$BinSource = "",
    [switch]$SkipFirewall,
    [switch]$SkipServiceStart
)

$ErrorActionPreference = "Stop"
$SvcHbbs = "YuankongHBBS"
$SvcHbbr = "YuankongHBBR"
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

function Assert-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    if (-not $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw "请以管理员身份运行 PowerShell 后再执行本脚本。"
    }
}

function Find-Binary([string]$name) {
    $cands = @()
    if ($BinSource) { $cands += (Join-Path $BinSource $name) }
    $cands += (Join-Path $scriptDir $name)
    $cands += (Join-Path $scriptDir "..\..\target\release\$name")
    $cands += (Join-Path $scriptDir "bin\$name")
    foreach ($c in $cands) {
        if (Test-Path $c) { return (Resolve-Path $c).Path }
    }
    throw "找不到 $name，请把 hbbs.exe / hbbr.exe 放到脚本目录，或用 -BinSource 指定目录。"
}


function Download-OfficialBinaries {
    $ver = "1.1.16"
    $url = "https://github.com/rustdesk/rustdesk-server/releases/download/$ver/rustdesk-server-windows-x86_64-unsigned.zip"
    Write-Host "未找到本地二进制，下载官方 v$ver ..."
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $tmp = Join-Path $env:TEMP ("yk-server-bin-" + [Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $zip = Join-Path $tmp "server.zip"
    Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing
    Expand-Archive -Path $zip -DestinationPath $tmp -Force
    $hbbs = Get-ChildItem $tmp -Recurse -Filter "hbbs.exe" | Select-Object -First 1
    $hbbr = Get-ChildItem $tmp -Recurse -Filter "hbbr.exe" | Select-Object -First 1
    if (-not $hbbs -or -not $hbbr) { throw "下载包中缺少 hbbs.exe/hbbr.exe" }
    return @{ hbbs = $hbbs.FullName; hbbr = $hbbr.FullName; tmp = $tmp }
}

function Find-Nssm {
    $cands = @()
    if ($env:NSSM_PATH) { $cands += $env:NSSM_PATH }
    $cands += (Join-Path $scriptDir "nssm.exe")
    foreach ($c in $cands) {
        if (Test-Path $c) { return (Resolve-Path $c).Path }
    }
    $cmd = Get-Command nssm.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw "找不到 nssm.exe（应随本脚本同目录提供）。"
}

function Invoke-NssmQuiet([string]$exe, [string[]]$nssmArgs) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    & $exe @nssmArgs *> $null
    $ErrorActionPreference = $old
}

function Service-Exists([string]$name) {
    return [bool](Get-Service -Name $name -ErrorAction SilentlyContinue)
}

function Remove-Service-IfExists([string]$name, [string]$nssm) {
    if (Service-Exists $name) {
        Write-Host "移除已有服务 $name ..."
        Invoke-NssmQuiet $nssm @("stop", $name, "confirm")
        Invoke-NssmQuiet $nssm @("remove", $name, "confirm")
        Start-Sleep -Seconds 2
    }
}

function Get-Key([string]$hbbsExe, [string]$dir) {
    $pub = Join-Path $dir "id_ed25519.pub"
    if (-not (Test-Path $pub)) {
        Write-Host "首次运行 hbbs 生成密钥..."
        $p = Start-Process -FilePath $hbbsExe -WorkingDirectory $dir -PassThru -WindowStyle Hidden
        $deadline = (Get-Date).AddSeconds(15)
        while (-not (Test-Path $pub) -and (Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 300
        }
        Start-Sleep -Milliseconds 500
        if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
        Start-Sleep -Milliseconds 500
    }
    if (-not (Test-Path $pub)) { throw "hbbs 未能生成密钥文件 $pub" }
    $key = (Get-Content -Path $pub -Raw).Trim()
    if (-not $key) { throw "密钥文件为空: $pub" }
    return $key
}

function Get-PublicAddress([string]$hbbsExe, [string]$dir) {
    try {
        $ip = (Invoke-RestMethod -Uri "https://api.ipify.org" -TimeoutSec 8).ToString().Trim()
        if ($ip) { return $ip }
    } catch {}
    $ip = (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notlike "127.*" -and $_.IPAddress -notlike "169.254.*" } |
        Sort-Object InterfaceMetric | Select-Object -First 1).IPAddress
    if ($ip) { return $ip }
    throw "无法自动获取公网地址，请用 -ServerAddress 手动指定。"
}

function New-Invite([string]$hostAddr, [string]$key) {
    $obj = [ordered]@{ host = $hostAddr; relay = $hostAddr; api = ""; key = $key }
    $json = $obj | ConvertTo-Json -Compress
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
    $b64 = $b64.Replace('+', '-').Replace('/', '_')
    $rev = -join ($b64.ToCharArray()[($b64.Length - 1)..0])
    return "config=$rev"
}

Assert-Admin

$tmpBin = $null
try {
    $hbbsSrc = Find-Binary "hbbs.exe"
    $hbbrSrc = Find-Binary "hbbr.exe"
} catch {
    $dl = Download-OfficialBinaries
    $hbbsSrc = $dl.hbbs
    $hbbrSrc = $dl.hbbr
    $tmpBin = $dl.tmp
}
$nssm = Find-Nssm

New-Item -ItemType Directory -Force -Path $InstallDir, (Join-Path $InstallDir "bin"), $DataDir, $LogDir | Out-Null
$ToolsDir = Join-Path $InstallDir "tools"
New-Item -ItemType Directory -Force -Path $ToolsDir | Out-Null
$hbbsDst = Join-Path $InstallDir "bin\hbbs.exe"
$hbbrDst = Join-Path $InstallDir "bin\hbbr.exe"

# 把管理脚本和 nssm 复制到安装目录，之后不再依赖解压/下载目录
$adminScripts = @("yk-server.ps1", "gen_qr.py", "nssm.exe")
foreach ($f in $adminScripts) {
    $src = Join-Path $scriptDir $f
    if ($f -eq "nssm.exe") { $src = $nssm }
    if (Test-Path $src) { Copy-Item -Force $src (Join-Path $ToolsDir $f) }
}
if (-not (Test-Path (Join-Path $ToolsDir "yk-server.ps1"))) {
    throw "缺少 yk-server.ps1（应随 install.ps1 同目录提供）。"
}

# 停止旧服务后再替换二进制
foreach ($s in @($SvcHbbs, $SvcHbbr)) {
    if (Service-Exists $s) { Invoke-NssmQuiet $nssm @("stop", $s, "confirm") }
}
Start-Sleep -Seconds 2
Copy-Item -Force $hbbsSrc $hbbsDst
Copy-Item -Force $hbbrSrc $hbbrDst

$key = Get-Key $hbbsDst $DataDir
if (-not $ServerAddress) { $ServerAddress = Get-PublicAddress $hbbsDst $DataDir }
$invite = New-Invite $ServerAddress $key

Remove-Service-IfExists $SvcHbbs $nssm
Remove-Service-IfExists $SvcHbbr $nssm

function Install-Service([string]$name, [string]$exe, [string[]]$svcArgs, [string]$depends, [string[]]$envVars = $null) {
    & $nssm install $name $exe @svcArgs | Out-Null
    & $nssm set $name AppDirectory $DataDir | Out-Null
    & $nssm set $name AppStdout (Join-Path $LogDir "$name.log") | Out-Null
    & $nssm set $name AppStderr (Join-Path $LogDir "$name.err.log") | Out-Null
    & $nssm set $name AppRotateFiles 1 | Out-Null
    & $nssm set $name AppRotateOnline 1 | Out-Null
    & $nssm set $name AppRotateBytes 10485760 | Out-Null
    & $nssm set $name AppRestartDelay 3000 | Out-Null
    & $nssm set $name Start SERVICE_AUTO_START | Out-Null
    & $nssm set $name DisplayName "Yuankong Server - $name" | Out-Null
    if ($envVars) { & $nssm set $name AppEnvironmentExtra @envVars | Out-Null }
    if ($depends) { & $nssm set $name DependOnService $depends | Out-Null }
}

# Use -k _ (not the public key itself): "_" loads id_ed25519 from AppDirectory so hbbs/hbbr
# hold the private key and hbbs can sign peers' keys. Passing the public key leaves sk unset,
# which makes hbbs return an unsigned pk and clients show the "cannot verify E2E" warning.
Install-Service $SvcHbbr $hbbrDst @("-k", "_") $null
Install-Service $SvcHbbs $hbbsDst @("-r", $ServerAddress, "-k", "_") $SvcHbbr @("DB_URL=$(Join-Path $DataDir 'db_v2.sqlite3')")

if (-not $SkipFirewall) {
    $ruleName = "Yuankong Server (hbbs/hbbr)"
    Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule
    New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Action Allow -Protocol TCP -LocalPort 21115-21119 | Out-Null
    New-NetFirewallRule -DisplayName "$ruleName UDP" -Direction Inbound -Action Allow -Protocol UDP -LocalPort 21116 | Out-Null
    Write-Host "已添加入站防火墙规则：TCP 21115-21119, UDP 21116"
}

if (-not $SkipServiceStart) {
    Write-Host "启动服务..."
    Start-Service $SvcHbbr
    Start-Service $SvcHbbs
    Start-Sleep -Seconds 3
    foreach ($s in @($SvcHbbr, $SvcHbbs)) {
        $svc = Get-Service -Name $s
        Write-Host ("服务 {0}: {1}" -f $s, $svc.Status)
    }
    $listen = Get-NetTCPConnection -ErrorAction SilentlyContinue |
        Where-Object { $_.LocalPort -in 21115, 21116, 21117, 21118, 21119 } |
        Select-Object -ExpandProperty LocalPort -Unique
    Write-Host ("监听端口: " + (($listen | Sort-Object) -join ", "))
}

$info = [ordered]@{
    product      = "Yuankong Server"
    server       = $ServerAddress
    idPort       = 21116
    relayPort    = 21117
    wsPort       = 21118
    wsRelayPort  = 21119
    key          = $key
    invite       = $invite
    installDir   = $InstallDir
    dataDir      = $DataDir
    logDir       = $LogDir
    services     = @($SvcHbbs, $SvcHbbr)
    installedAt  = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
}
$infoPath = Join-Path $DataDir "deploy-info.json"
$info | ConvertTo-Json -Depth 4 | Set-Content -Path $infoPath -Encoding UTF8

Write-Host ""
Write-Host "================ Yuankong Server 部署完成 ================"
Write-Host ("服务器地址 : {0}" -f $ServerAddress)
Write-Host ("端口       : TCP 21115/21116/21117/21118/21119, UDP 21116")
Write-Host ("Key        : {0}" -f $key)
Write-Host ("邀请码     : {0}" -f $invite)
Write-Host ("数据目录   : {0}" -f $DataDir)
Write-Host ("日志目录   : {0}" -f $LogDir)
Write-Host ("管理命令   : powershell -File `"{0}`" status" -f (Join-Path $ToolsDir "yk-server.ps1"))
Write-Host "客户端：设置 → 服务器地址/邀请码，粘贴邀请码或扫码；或手动填服务器地址与 Key。"
Write-Host "注意：云服务器还需在安全组放行 TCP 21115-21119 和 UDP 21116。"
Write-Host "源码：客户端 https://github.com/xx777an/yuankong-rustdesk ；服务端部署脚本 https://github.com/xx777an/yuankong-rustdesk-server ；服务端上游 1.1.16 https://github.com/rustdesk/rustdesk-server/tree/1.1.16"
Write-Host "========================================================="

# 如果本机有 Python + qrcode，顺手生成二维码图片
try {
    $py = Get-Command python.exe -ErrorAction SilentlyContinue
    if ($py) {
        $qrScript = Join-Path $ToolsDir "gen_qr.py"
        if (Test-Path $qrScript) {
            $qrOut = Join-Path $DataDir "invite-qr.png"
            & $py.Source $qrScript $invite $qrOut 2>$null | Out-Null
            if (Test-Path $qrOut) { Write-Host ("二维码图片 : {0}" -f $qrOut) }
        }
    }
} catch {}
if ($tmpBin -and (Test-Path $tmpBin)) { Remove-Item -Recurse -Force $tmpBin -ErrorAction SilentlyContinue }
