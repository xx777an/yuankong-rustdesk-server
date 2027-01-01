# Yuankong Server - Windows admin CLI
# Usage: powershell -ExecutionPolicy Bypass -File yk-server.ps1 <command> [args]
# Commands: status | start | stop | restart | key | invite | logs [-Tail N] | devices |
#           backup | backups | restore -File <zip> | upgrade -BinDir <dir> | rollback |
#           firewall | uninstall [-KeepData]
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Command = "status",
    [Parameter(Position = 1)][string]$Arg1 = "",
    [string]$File = "",
    [string]$BinDir = "",
    [int]$Tail = 40,
    [switch]$KeepData
)

$ErrorActionPreference = "Stop"
$SvcHbbs = "YuankongHBBS"
$SvcHbbr = "YuankongHBBR"
$infoPath = Join-Path $env:ProgramData "YuankongServer\data\deploy-info.json"
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$nssm = Join-Path $scriptDir "nssm.exe"

function Invoke-NssmQuiet([string]$exe, [string[]]$nssmArgs) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    & $exe @nssmArgs *> $null
    $ErrorActionPreference = $old
}

function Assert-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    if (-not $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw "需要管理员权限。"
    }
}

function Load-Info {
    if (-not (Test-Path $infoPath)) { throw "未找到部署信息 $infoPath，请先运行 install.ps1。" }
    return (Get-Content $infoPath -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function New-Invite([string]$hostAddr, [string]$key) {
    $obj = [ordered]@{ host = $hostAddr; relay = $hostAddr; api = ""; key = $key }
    $json = $obj | ConvertTo-Json -Compress
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json)).Replace('+', '-').Replace('/', '_')
    return "config=" + (-join ($b64.ToCharArray()[($b64.Length - 1)..0]))
}

function Get-LogFile([string]$name) {
    $info = Load-Info
    $p = Join-Path $info.logDir "$name.log"
    if (Test-Path $p) { return $p }
    return (Join-Path $info.logDir "$name.err.log")
}

function Show-Status {
    $info = Load-Info
    Write-Host "Yuankong Server 状态"
    foreach ($s in @($SvcHbbr, $SvcHbbs)) {
        $svc = Get-Service -Name $s -ErrorAction SilentlyContinue
        if ($svc) { Write-Host ("  {0}: {1}" -f $s, $svc.Status) } else { Write-Host ("  {0}: 未安装" -f $s) }
    }
    Write-Host ("  服务器地址: {0}" -f $info.server)
    Write-Host ("  Key       : {0}" -f $info.key)
    Write-Host ("  邀请码    : {0}" -f $info.invite)
    Write-Host ("  数据目录  : {0}" -f $info.dataDir)
    Write-Host ("  日志目录  : {0}" -f $info.logDir)
    $ports = Get-NetTCPConnection -ErrorAction SilentlyContinue |
        Where-Object { $_.LocalPort -in 21115, 21116, 21117, 21118, 21119 } |
        Select-Object -ExpandProperty LocalPort -Unique | Sort-Object
    Write-Host ("  监听端口  : {0}" -f (($ports -join ", ")))
    $db = Join-Path $info.dataDir "db_v2.sqlite3"
    if (Test-Path $db) {
        $sqlite = Get-Command sqlite3.exe -ErrorAction SilentlyContinue
        if ($sqlite) {
            $cnt = (& $sqlite.Source $db "select count(*) from peer;" 2>$null)
            Write-Host ("  已注册设备: {0}" -f $cnt)
        }
    }
    $est = (Get-NetTCPConnection -ErrorAction SilentlyContinue |
        Where-Object { $_.LocalPort -in 21115, 21116, 21117, 21118, 21119 -and $_.RemoteAddress -notin @("0.0.0.0", "::") } | Measure-Object).Count
    Write-Host ("  当前活动连接(近似): {0}" -f $est)
    $fh = Get-NetFirewallRule -DisplayName "Yuankong Server (hbbs/hbbr)" -ErrorAction SilentlyContinue
    Write-Host ("  本机防火墙规则: {0}" -f ($(if ($fh) { "已配置" } else { "缺失（需放行 TCP 21115-21119 / UDP 21116）" })))
}

function Invoke-Backup([string]$tag = "manual") {
    $info = Load-Info
    $backupDir = Join-Path $info.dataDir "backups"
    New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
    $hbbsStopped = $false
    $svc = Get-Service -Name $SvcHbbs -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -eq "Running") {
        Stop-Service -Name $SvcHbbs -Force
        $hbbsStopped = $true
    }
    try {
        $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
        $zip = Join-Path $backupDir ("backup-$stamp-$tag.zip")
        $items = @("db_v2.sqlite3", "db_v2.sqlite3-wal", "db_v2.sqlite3-shm", "id_ed25519", "id_ed25519.pub", "deploy-info.json") |
            ForEach-Object { Join-Path $info.dataDir $_ } | Where-Object { Test-Path $_ }
        Compress-Archive -Path $items -DestinationPath $zip -Force
        Write-Host ("备份已生成: {0}" -f $zip)
        Get-ChildItem $backupDir -Filter "backup-*.zip" | Sort-Object LastWriteTime -Descending |
            Select-Object -Skip 7 | Remove-Item -Force
    } finally {
        if ($hbbsStopped) { Start-Service -Name $SvcHbbs }
    }
}

function Invoke-Restore([string]$zip) {
    if (-not $zip) { throw "用法: restore -File <备份zip>" }
    if (-not (Test-Path $zip)) { throw "备份不存在: $zip" }
    $info = Load-Info
    Stop-Service -Name $SvcHbbs -Force -ErrorAction SilentlyContinue
    Stop-Service -Name $SvcHbbr -Force -ErrorAction SilentlyContinue
    try {
        Get-ChildItem $info.dataDir -Filter "db_v2.sqlite3*" -ErrorAction SilentlyContinue | Remove-Item -Force
        Expand-Archive -Path $zip -DestinationPath $info.dataDir -Force
        Write-Host "已恢复数据，重新启动服务..."
    } finally {
        Start-Service -Name $SvcHbbr -ErrorAction SilentlyContinue
        Start-Service -Name $SvcHbbs -ErrorAction SilentlyContinue
    }
}

function Invoke-Upgrade([string]$dir) {
    if (-not $dir) { throw "用法: upgrade -BinDir <含新 hbbs.exe/hbbr.exe 的目录>" }
    $info = Load-Info
    $bin = Join-Path $info.installDir "bin"
    $prev = Join-Path $info.installDir "bin.prev"
    foreach ($n in @("hbbs.exe", "hbbr.exe")) {
        if (-not (Test-Path (Join-Path $dir $n))) { throw "缺少 $n" }
    }
    Stop-Service -Name $SvcHbbs -Force -ErrorAction SilentlyContinue
    Stop-Service -Name $SvcHbbr -Force -ErrorAction SilentlyContinue
    if (Test-Path $prev) { Remove-Item -Recurse -Force $prev }
    if (Test-Path $bin) { Move-Item $bin $prev }
    New-Item -ItemType Directory -Force -Path $bin | Out-Null
    Copy-Item (Join-Path $dir "hbbs.exe") (Join-Path $bin "hbbs.exe") -Force
    Copy-Item (Join-Path $dir "hbbr.exe") (Join-Path $bin "hbbr.exe") -Force
    Start-Service -Name $SvcHbbr
    Start-Service -Name $SvcHbbs
    Start-Sleep -Seconds 3
    $ok = (Get-Service $SvcHbbs).Status -eq "Running" -and (Get-Service $SvcHbbr).Status -eq "Running"
    if ($ok) { Write-Host "升级完成，服务运行中。旧版本保留在 $prev。" }
    else {
        Write-Warning "新版本启动失败，自动回滚。"
        Stop-Service -Name $SvcHbbs -Force -ErrorAction SilentlyContinue
        Stop-Service -Name $SvcHbbr -Force -ErrorAction SilentlyContinue
        Remove-Item -Recurse -Force $bin
        Move-Item $prev $bin
        Start-Service -Name $SvcHbbr; Start-Service -Name $SvcHbbs
    }
}

function Invoke-Rollback {
    $info = Load-Info
    $bin = Join-Path $info.installDir "bin"
    $prev = Join-Path $info.installDir "bin.prev"
    if (-not (Test-Path $prev)) { throw "没有可回滚的旧版本 ($prev)" }
    Stop-Service -Name $SvcHbbs -Force -ErrorAction SilentlyContinue
    Stop-Service -Name $SvcHbbr -Force -ErrorAction SilentlyContinue
    $cur = Join-Path $info.installDir "bin.bad"
    if (Test-Path $cur) { Remove-Item -Recurse -Force $cur }
    Move-Item $bin $cur
    Move-Item $prev $bin
    Start-Service -Name $SvcHbbr
    Start-Service -Name $SvcHbbs
    Write-Host "已回滚到旧版本：$bin"
}

switch ($Command.ToLower()) {
    "status"   { Show-Status }
    "start"    { Assert-Admin; Start-Service $SvcHbbr; Start-Service $SvcHbbs; Show-Status }
    "stop"     { Assert-Admin; Stop-Service $SvcHbbs -Force; Stop-Service $SvcHbbr -Force; Write-Host "服务已停止" }
    "restart"  { Assert-Admin; Restart-Service $SvcHbbs -Force; Restart-Service $SvcHbbr -Force; Start-Sleep -Seconds 2; Show-Status }
    "key"      { (Load-Info).key }
    "invite"   { (Load-Info).invite }
    "devices" {
        $info = Load-Info
        $sqlite = Get-Command sqlite3.exe -ErrorAction SilentlyContinue
        if (-not $sqlite) { throw "需要 sqlite3.exe 才能列出设备。数据库: $(Join-Path $info.dataDir 'db_v2.sqlite3')" }
        & $sqlite.Source (Join-Path $info.dataDir "db_v2.sqlite3") "select id, datetime(created_at), info from peer order by created_at desc limit 50;"
    }
    "logs" {
        $name = if ($Arg1) { $Arg1 } elseif ($File) { $File } else { "YuankongHBBS" }
        if ($name -eq "hbbs") { $name = "YuankongHBBS" }
        if ($name -eq "hbbr") { $name = "YuankongHBBR" }
        $p = Get-LogFile $name
        if (-not (Test-Path $p)) { throw "日志不存在: $p" }
        Get-Content $p -Tail $Tail
    }
    "backup"   { Assert-Admin; Invoke-Backup }
    "backups"  {
        $info = Load-Info
        Get-ChildItem (Join-Path $info.dataDir "backups") -Filter "backup-*.zip" -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object Name, Length, LastWriteTime | Format-Table -AutoSize
    }
    "restore"  { Assert-Admin; Invoke-Restore $File }
    "upgrade"  { Assert-Admin; Invoke-Upgrade $BinDir }
    "rollback" { Assert-Admin; Invoke-Rollback }
    "firewall" {
        $ruleName = "Yuankong Server (hbbs/hbbr)"
        Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue | Remove-NetFirewallRule
        Get-NetFirewallRule -DisplayName "$ruleName UDP" -ErrorAction SilentlyContinue | Remove-NetFirewallRule
        New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Action Allow -Protocol TCP -LocalPort 21115-21119 | Out-Null
        New-NetFirewallRule -DisplayName "$ruleName UDP" -Direction Inbound -Action Allow -Protocol UDP -LocalPort 21116 | Out-Null
        Write-Host "防火墙规则已重建：TCP 21115-21119, UDP 21116"
    }
    "uninstall" {
        Assert-Admin
        if (Test-Path $nssm) {
            Invoke-NssmQuiet $nssm @("stop", $SvcHbbs, "confirm")
            Invoke-NssmQuiet $nssm @("stop", $SvcHbbr, "confirm")
            Invoke-NssmQuiet $nssm @("remove", $SvcHbbs, "confirm")
            Invoke-NssmQuiet $nssm @("remove", $SvcHbbr, "confirm")
        } else {
            Stop-Service $SvcHbbs -Force -ErrorAction SilentlyContinue
            Stop-Service $SvcHbbr -Force -ErrorAction SilentlyContinue
            sc.exe delete $SvcHbbs | Out-Null
            sc.exe delete $SvcHbbr | Out-Null
        }
        Get-NetFirewallRule -DisplayName "Yuankong Server (hbbs/hbbr)*" -ErrorAction SilentlyContinue | Remove-NetFirewallRule
        $info = Load-Info
        if (-not $KeepData) {
            Remove-Item -Recurse -Force $info.dataDir -ErrorAction SilentlyContinue
            Remove-Item -Recurse -Force $info.logDir -ErrorAction SilentlyContinue
        }
        if (Test-Path $info.installDir) { Remove-Item -Recurse -Force $info.installDir -ErrorAction SilentlyContinue }
        Write-Host "已卸载（服务已移除；$(if ($KeepData) {'数据保留'} else {'数据与日志已删除'})）"
    }
    default { Write-Host "未知命令: $Command"; exit 2 }
}
