# Yuankong Server - lightweight local admin API (HttpListener, localhost only).
# Runs behind Caddy HTTPS basic auth; manages hbbs/hbbr NSSM services.
$ErrorActionPreference = 'Stop'
$Script:Root = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$Script:ListenPrefix = 'http://127.0.0.1:8099/'
$Script:DataKeyFile = 'C:\ProgramData\YuankongServer\data\id_ed25519.pub'
$Script:Services = @{
    hbbs = @{
        Service = 'YuankongHBBS'
        Exe = 'C:\Program Files\Yuankong Server\bin\hbbs.exe'
        ProcessName = 'hbbs.exe'
        Log = 'C:\ProgramData\YuankongServer\logs\YuankongHBBS.log'
        Ports = @(21115, 21116, 21118)
    }
    hbbr = @{
        Service = 'YuankongHBBR'
        Exe = 'C:\Program Files\Yuankong Server\bin\hbbr.exe'
        ProcessName = 'hbbr.exe'
        Log = 'C:\ProgramData\YuankongServer\logs\YuankongHBBR.log'
        Ports = @(21117, 21119)
    }
}

function Get-AppParameters([string]$svcName) {
    $p = "HKLM:\SYSTEM\CurrentControlSet\Services\$svcName\Parameters"
    try {
        $v = (Get-ItemProperty -Path $p -Name AppParameters -ErrorAction Stop).AppParameters
        if ($null -eq $v) { return '' }
        return [string]$v
    } catch { return '' }
}

function Set-AppParameters([string]$svcName, [string]$value) {
    $p = "HKLM:\SYSTEM\CurrentControlSet\Services\$svcName\Parameters"
    Set-ItemProperty -Path $p -Name AppParameters -Value $value -Type String -ErrorAction Stop
}

function Get-AppApplication([string]$svcName, [string]$default) {
    $p = "HKLM:\SYSTEM\CurrentControlSet\Services\$svcName\Parameters"
    try {
        $v = (Get-ItemProperty -Path $p -Name Application -ErrorAction Stop).Application
        if ($null -eq $v -or [string]::IsNullOrWhiteSpace([string]$v)) { return $default }
        return [string]$v
    } catch { return $default }
}

function Set-AppApplication([string]$svcName, [string]$value) {
    $p = "HKLM:\SYSTEM\CurrentControlSet\Services\$svcName\Parameters"
    Set-ItemProperty -Path $p -Name Application -Value $value -Type String -ErrorAction Stop
}

function Get-AppDirectory([string]$svcName) {
    $p = "HKLM:\SYSTEM\CurrentControlSet\Services\$svcName\Parameters"
    try {
        $v = (Get-ItemProperty -Path $p -Name AppDirectory -ErrorAction Stop).AppDirectory
        if ($null -eq $v) { return '' }
        return [string]$v
    } catch { return '' }
}

function Set-AppDirectory([string]$svcName, [string]$value) {
    $p = "HKLM:\SYSTEM\CurrentControlSet\Services\$svcName\Parameters"
    Set-ItemProperty -Path $p -Name AppDirectory -Value $value -Type String -ErrorAction Stop
}

function Get-AppEnvironmentRaw([string]$svcName) {
    $p = "HKLM:\SYSTEM\CurrentControlSet\Services\$svcName\Parameters"
    $out = @()
    try {
        $v = (Get-ItemProperty -Path $p -Name AppEnvironmentExtra -ErrorAction Stop).AppEnvironmentExtra
        foreach ($line in @($v)) {
            if ($null -ne $line -and -not [string]::IsNullOrWhiteSpace([string]$line)) { $out += [string]$line }
        }
    } catch {}
    return $out
}

function Get-AppEnvironmentExtra([string]$svcName) {
    return ((Get-AppEnvironmentRaw $svcName) -join "`n")
}

function Set-AppEnvironmentExtra([string]$svcName, [string[]]$lines) {
    $p = "HKLM:\SYSTEM\CurrentControlSet\Services\$svcName\Parameters"
    $clean = @($lines | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($clean.Count -eq 0) {
        Remove-ItemProperty -Path $p -Name AppEnvironmentExtra -ErrorAction SilentlyContinue
    } else {
        Set-ItemProperty -Path $p -Name AppEnvironmentExtra -Value ([string[]]$clean) -Type MultiString -ErrorAction Stop
    }
}

function Get-Procs([string]$procName) {
    $short = $procName -replace '\.exe$', ''
    return @(Get-Process -Name $short -ErrorAction SilentlyContinue)
}

function Get-ListeningPorts {
    $tcp = @()
    $udp = @()
    try {
        $ip = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties()
        $tcp = @($ip.GetActiveTcpListeners() | ForEach-Object { [int]$_.Port } | Sort-Object -Unique)
        $udp = @($ip.GetActiveUdpListeners() | ForEach-Object { [int]$_.Port } | Sort-Object -Unique)
    } catch {}
    return @{ tcp = $tcp; udp = $udp }
}

function Get-ServiceStatus([string]$key, $listeners) {
    $cfg = $Script:Services[$key]
    $svc = Get-Service -Name $cfg.Service -ErrorAction SilentlyContinue
    $state = 'Missing'
    $startType = ''
    if ($svc) {
        $state = $svc.Status.ToString()
        $startType = $svc.StartType.ToString()
    }
    $procs = Get-Procs $cfg.ProcessName
    $pids = @()
    $startedAt = $null
    $uptime = $null
    if ($procs.Count -gt 0) {
        $first = $procs | Sort-Object StartTime | Select-Object -First 1
        try {
            $startedAt = ([datetime]$first.StartTime).ToString('o')
            $uptime = [int][Math]::Max(0, ((Get-Date) - [datetime]$first.StartTime).TotalSeconds)
        } catch {}
        foreach ($p in $procs) { $pids += [int]$p.Id }
    }
    $ports = @()
    foreach ($port in $cfg.Ports) {
        if ($listeners.tcp -contains $port) { $ports += ("{0}/tcp" -f $port) }
    }
    if ($key -eq 'hbbs') {
        if ($listeners.udp -contains 21116) { $ports += '21116/udp' }
    }
    return [ordered]@{
        service = $cfg.Service
        state = $state
        start_type = $startType
        pids = $pids
        uptime_seconds = $uptime
        started_at = $startedAt
        ports = $ports
        args = (Get-AppParameters $cfg.Service)
        exe = (Get-AppApplication $cfg.Service $cfg.Exe)
        dir = (Get-AppDirectory $cfg.Service)
        env = (Get-AppEnvironmentExtra $cfg.Service)
        log = $cfg.Log
    }
}

function Get-LogTail([string]$path) {
    try {
        if (Test-Path -LiteralPath $path) {
            $lines = @(Get-Content -LiteralPath $path -Tail 30 -Encoding UTF8 -ErrorAction Stop)
            return ($lines -join "`n")
        }
    } catch {}
    return ''
}

function New-Invite([string]$hostAddr, [string]$key) {
    $obj = [ordered]@{ host = $hostAddr; relay = $hostAddr; api = ''; key = $key }
    $json = $obj | ConvertTo-Json -Compress
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
    $b64 = $b64.Replace('+', '-').Replace('/', '_')
    $rev = -join ($b64.ToCharArray()[($b64.Length - 1)..0])
    return "config=$rev"
}

function Get-Overview {
    $listeners = Get-ListeningPorts
    $hbbs = Get-ServiceStatus 'hbbs' $listeners
    $hbbr = Get-ServiceStatus 'hbbr' $listeners
    $key = ''
    if (Test-Path -LiteralPath $Script:DataKeyFile) {
        $key = ([string](Get-Content -LiteralPath $Script:DataKeyFile -Raw -Encoding UTF8)).Trim()
    }
    $hostAddr = '47.101.5.51'
    if ($hbbs.args -match '-r\s+([^\s,]+)') { $hostAddr = $Matches[1] }
    $invite = ''
    if ($key) { $invite = New-Invite $hostAddr $key }
    return [ordered]@{
        ok = $true
        time = (Get-Date).ToString('o')
        host = $hostAddr
        key = $key
        invite = $invite
        hbbs = $hbbs
        hbbr = $hbbr
        logs = [ordered]@{
            hbbs = (Get-LogTail $Script:Services.hbbs.Log)
            hbbr = (Get-LogTail $Script:Services.hbbr.Log)
        }
    }
}

function Test-Args([string]$s, [switch]$Advanced) {
    if ([string]::IsNullOrWhiteSpace($s)) { return '不能为空' }
    if ($s.Contains([char]0) -or $s -match '[\r\n]') { return '不能包含换行或控制字符' }
    if ($Advanced) {
        if ($s.Length -gt 2000) { return '太长（最多 2000 个字符）' }
        return ''
    }
    if ($s.Length -gt 300) { return '太长（最多 300 个字符）' }
    if ($s -notmatch '^[A-Za-z0-9 .,:/_=@+-]+$') { return '含不支持的字符（只允许字母、数字、空格和 . , : / _ = @ + -）' }
    if ($s -notmatch '(^|\s)-k\s+_(\s|$)') { return '普通模式必须保留 -k _（保证 hbbs 与 hbbr 共用工作目录密钥对并开启校验）；高级模式可去掉' }
    return ''
}

function Test-EnvLines([string]$text) {
    $clean = @()
    if ($null -ne $text) {
        foreach ($raw in ($text -split "`r?`n")) {
            $line = $raw.Trim()
            if (-not $line) { continue }
            if ($line.Length -gt 1000) { return @{ ok = $false; error = '单行环境变量太长（最多 1000 个字符）' } }
            $i = $line.IndexOf('=')
            if ($i -le 0) { return @{ ok = $false; error = ('环境变量格式应为 KEY=VALUE：{0}' -f $line) } }
            $name = $line.Substring(0, $i).Trim()
            $val = $line.Substring($i + 1)
            if ($name -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { return @{ ok = $false; error = ('环境变量名不合法：{0}（只能用字母、数字、下划线，且不能以数字开头）' -f $name) } }
            if ($val.Contains([char]0) -or $val -match '[\r\n]') { return @{ ok = $false; error = ('环境变量 {0} 的值包含非法字符' -f $name) } }
            $clean += ($name + '=' + $val)
        }
    }
    if ($clean.Count -gt 50) { return @{ ok = $false; error = '环境变量太多（最多 50 条）' } }
    return @{ ok = $true; lines = $clean }
}

function Test-ServicePath([string]$value, [bool]$IsDir) {
    if ([string]::IsNullOrWhiteSpace($value)) { return '不能为空' }
    if ($value.Length -gt 260) { return '路径太长（最多 260 个字符）' }
    if ($value.Contains([char]0) -or $value -match '[\r\n"]') { return '路径不能包含换行或双引号' }
    if ($IsDir) {
        if (-not (Test-Path -LiteralPath $value -PathType Container)) { return '目录不存在' }
    } else {
        if (-not (Test-Path -LiteralPath $value -PathType Leaf)) { return '文件不存在' }
    }
    return ''
}

function Wait-ServiceReady([string]$key, [string]$wanted, [int]$timeoutSec) {
    $cfg = $Script:Services[$key]
    $deadline = (Get-Date).AddSeconds($timeoutSec)
    while ((Get-Date) -lt $deadline) {
        $svc = Get-Service -Name $cfg.Service -ErrorAction SilentlyContinue
        if ($svc) {
            $procs = Get-Procs $cfg.ProcessName
            if ($wanted -eq 'Running' -and $svc.Status.ToString() -eq 'Running') {
                if ($procs.Count -gt 0) {
                    $lp = Get-ListeningPorts
                    $port = if ($key -eq 'hbbs') { 21116 } else { 21117 }
                    if ($lp.tcp -contains $port) { return $true }
                }
            }
            if ($wanted -eq 'Stopped' -and $svc.Status.ToString() -eq 'Stopped' -and $procs.Count -eq 0) {
                return $true
            }
        }
        Start-Sleep -Milliseconds 400
    }
    return $false
}

function Invoke-ServiceAction([string]$key, [string]$action) {
    if (-not $Script:Services.ContainsKey($key)) { return @{ ok = $false; error = 'unknown service' } }
    $svcName = $Script:Services[$key].Service
    try {
        switch ($action) {
            'start' {
                Start-Service -Name $svcName -ErrorAction Stop
                $ok = Wait-ServiceReady $key 'Running' 18
            }
            'stop' {
                Stop-Service -Name $svcName -Force -ErrorAction Stop
                $ok = Wait-ServiceReady $key 'Stopped' 15
            }
            'restart' {
                Restart-Service -Name $svcName -Force -ErrorAction Stop
                $ok = Wait-ServiceReady $key 'Running' 20
            }
            default { return @{ ok = $false; error = 'unknown action' } }
        }
        $label = if ($key -eq 'hbbs') { 'ID 服务器' } else { '中继服务器' }
        if (-not $ok) { return @{ ok = $false; error = ("{0}未在限定时间内完成操作（{1}）" -f $label, $action) } }
        return @{ ok = $true }
    } catch {
        return @{ ok = $false; error = $_.Exception.Message }
    }
}

function Read-JsonBody($request) {
    $reader = New-Object IO.StreamReader($request.InputStream, [Text.Encoding]::UTF8)
    try { $raw = $reader.ReadToEnd() } finally { $reader.Close() }
    if ([string]::IsNullOrWhiteSpace($raw)) { throw 'empty request body' }
    return ($raw | ConvertFrom-Json)
}

function Send-Json($ctx, [int]$status, $obj) {
    try {
        $json = $obj | ConvertTo-Json -Depth 10 -Compress
        $bytes = [Text.Encoding]::UTF8.GetBytes($json)
        $ctx.Response.StatusCode = $status
        $ctx.Response.ContentType = 'application/json; charset=utf-8'
        $ctx.Response.Headers['Cache-Control'] = 'no-store'
        $ctx.Response.Headers['X-Content-Type-Options'] = 'nosniff'
        $ctx.Response.ContentLength64 = $bytes.Length
        $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
        $ctx.Response.Close()
    } catch {}
}

function Send-File($ctx, [string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { Send-Json $ctx 404 @{ ok = $false; error = 'not found' }; return }
    $bytes = [IO.File]::ReadAllBytes($path)
    $ctx.Response.StatusCode = 200
    $ctx.Response.ContentType = 'text/html; charset=utf-8'
    $ctx.Response.Headers['Cache-Control'] = 'no-store'
    $ctx.Response.Headers['X-Content-Type-Options'] = 'nosniff'
    $ctx.Response.ContentLength64 = $bytes.Length
    $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $ctx.Response.Close()
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($Script:ListenPrefix)
$listener.Start()
Write-Output ("[admin] listening on {0}" -f $Script:ListenPrefix)

try {
    while ($listener.IsListening) {
        $ctx = $null
        try { $ctx = $listener.GetContext() } catch { break }
        try {
            $method = $ctx.Request.HttpMethod
            $path = $ctx.Request.Url.AbsolutePath
            if ($path -eq '/' -or $path -eq '/index.html') {
                Send-File $ctx (Join-Path $Script:Root 'index.html')
            } elseif ($path -eq '/favicon.ico') {
                $ctx.Response.StatusCode = 204
                $ctx.Response.Close()
            } elseif ($path -eq '/api/ping') {
                Send-Json $ctx 200 @{ ok = $true; name = 'yuankong-admin' }
            } elseif ($path -eq '/api/status' -and $method -eq 'GET') {
                Send-Json $ctx 200 (Get-Overview)
            } elseif ($path -eq '/api/save' -and $method -eq 'POST') {
                $body = Read-JsonBody $ctx.Request
                $hbbsArgs = [string]$body.hbbs_args
                $hbbrArgs = [string]$body.hbbr_args
                $advanced = $false
                if ($body.PSObject.Properties.Name -contains 'advanced') { $advanced = [bool]$body.advanced }
                $errors = @()
                $e1 = if ($advanced) { Test-Args $hbbsArgs -Advanced } else { Test-Args $hbbsArgs }
                if ($e1) { $errors += ("ID 服务器 (hbbs)：" + $e1) }
                $e2 = if ($advanced) { Test-Args $hbbrArgs -Advanced } else { Test-Args $hbbrArgs }
                if ($e2) { $errors += ("中继服务器 (hbbr)：" + $e2) }
                $envUpdates = @{}
                $exeUpdates = @{}
                $dirUpdates = @{}
                if ($advanced) {
                    foreach ($k in @('hbbs', 'hbbr')) {
                        $label = if ($k -eq 'hbbs') { 'ID 服务器 (hbbs)' } else { '中继服务器 (hbbr)' }
                        $prop = $body.PSObject.Properties[($k + '_env')]
                        if ($prop) {
                            $er = Test-EnvLines ([string]$prop.Value)
                            if (-not $er.ok) { $errors += ("{0}环境变量：" -f $label) + $er.error } else { $envUpdates[$k] = @($er.lines) }
                        }
                        $prop = $body.PSObject.Properties[($k + '_exe')]
                        if ($prop) {
                            $path = ([string]$prop.Value).Trim()
                            $pe = Test-ServicePath $path $false
                            if ($pe) { $errors += ("{0}程序路径：" -f $label) + $pe } else { $exeUpdates[$k] = $path }
                        }
                        $prop = $body.PSObject.Properties[($k + '_dir')]
                        if ($prop) {
                            $path = ([string]$prop.Value).Trim()
                            $pe = Test-ServicePath $path $true
                            if ($pe) { $errors += ("{0}工作目录：" -f $label) + $pe } else { $dirUpdates[$k] = $path }
                        }
                    }
                }
                if ($errors.Count -gt 0) {
                    Send-Json $ctx 400 @{ ok = $false; errors = $errors; error = ($errors -join '; ') }
                } else {
                    $changed = @()
                    $warnings = @()
                    if ((Get-AppParameters $Script:Services.hbbs.Service) -ne $hbbsArgs) { Set-AppParameters $Script:Services.hbbs.Service $hbbsArgs; $changed += 'hbbs' }
                    if ((Get-AppParameters $Script:Services.hbbr.Service) -ne $hbbrArgs) { Set-AppParameters $Script:Services.hbbr.Service $hbbrArgs; $changed += 'hbbr' }
                    if ($advanced) {
                        foreach ($k in $envUpdates.Keys) {
                            $newLines = @($envUpdates[$k])
                            $curLines = @(Get-AppEnvironmentRaw $Script:Services[$k].Service)
                            if (($curLines -join "`n") -ne ($newLines -join "`n")) {
                                Set-AppEnvironmentExtra $Script:Services[$k].Service $newLines
                                $changed += ($k + '_env')
                            }
                        }
                        foreach ($k in $exeUpdates.Keys) {
                            $newExe = [string]$exeUpdates[$k]
                            $curExe = Get-AppApplication $Script:Services[$k].Service $Script:Services[$k].Exe
                            if ($curExe -ne $newExe) { Set-AppApplication $Script:Services[$k].Service $newExe; $changed += ($k + '_exe') }
                        }
                        foreach ($k in $dirUpdates.Keys) {
                            $newDir = [string]$dirUpdates[$k]
                            $curDir = Get-AppDirectory $Script:Services[$k].Service
                            if ($curDir -ne $newDir) { Set-AppDirectory $Script:Services[$k].Service $newDir; $changed += ($k + '_dir') }
                        }
                        if ($hbbsArgs -notmatch '(^|\s)-k\s+_(\s|$)') { $warnings += 'ID 服务器 (hbbs) 启动参数没有 -k _：hbbs 默认仍会按 - 加载/生成工作目录的密钥对；若改用固定密钥或工作目录缺少密钥文件，客户端会连不上。' }
                        if ($hbbrArgs -notmatch '(^|\s)-k\s+_(\s|$)') { $warnings += '中继服务器 (hbbr) 启动参数没有 -k _：hbbr 默认空密钥，会关闭中继密钥校验（任何客户端都可使用中继）；生产环境建议保留 -k _。' }
                        $curHbbsEnv = Get-AppEnvironmentExtra $Script:Services.hbbs.Service
                        if ($curHbbsEnv -notmatch '(?m)^DB_URL=') { $warnings += 'ID 服务器 (hbbs) 环境变量中没有 DB_URL：将使用工作目录下的 db_v2.sqlite3；若更换工作目录会指向不同数据库。' }
                    }
                    $restart = $false
                    if ($body.PSObject.Properties.Name -contains 'restart') { $restart = [bool]$body.restart }
                    $actionErrors = @()
                    if ($restart) {
                        foreach ($k in @('hbbs', 'hbbr')) {
                            $res = Invoke-ServiceAction $k 'restart'
                            $label = if ($k -eq 'hbbs') { 'ID 服务器 (hbbs)' } else { '中继服务器 (hbbr)' }
                            if (-not $res.ok) { $actionErrors += ("{0} 重启失败：{1}" -f $label, $res.error) }
                        }
                    }
                    Send-Json $ctx 200 @{ ok = ($actionErrors.Count -eq 0); changed = $changed; warnings = $warnings; restart_requested = $restart; errors = $actionErrors; error = ($actionErrors -join '; ') }
                }
            } elseif ($path -eq '/api/service' -and $method -eq 'POST') {
                $body = Read-JsonBody $ctx.Request
                $key = [string]$body.service
                $action = [string]$body.action
                $res = Invoke-ServiceAction $key $action
                Send-Json $ctx ($(if ($res.ok) { 200 } else { 400 })) $res
            } else {
                Send-Json $ctx 404 @{ ok = $false; error = 'not found' }
            }
        } catch {
            Send-Json $ctx 400 @{ ok = $false; error = $_.Exception.Message }
        }
    }
} finally {
    try { $listener.Stop(); $listener.Close() } catch {}
}
