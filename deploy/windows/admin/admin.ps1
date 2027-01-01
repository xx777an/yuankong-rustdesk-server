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
        exe = $cfg.Exe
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

function Test-Args([string]$s) {
    if ([string]::IsNullOrWhiteSpace($s)) { return 'arguments cannot be empty' }
    if ($s.Length -gt 300) { return 'arguments too long (max 300 chars)' }
    if ($s -notmatch '^[A-Za-z0-9 .,:/_=@+-]+$') { return 'invalid characters; allowed: letters digits space . , : / _ = @ + -' }
    if ($s -notmatch '(^|\s)-k\s+_(\s|$)') { return 'must keep -k _ so hbbs signs peer keys and E2EE stays valid' }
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
        if (-not $ok) { return @{ ok = $false; error = ("service {0} did not reach {1} in time" -f $svcName, $action) } }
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
                $errors = @()
                $e1 = Test-Args $hbbsArgs
                if ($e1) { $errors += ("hbbs: " + $e1) }
                $e2 = Test-Args $hbbrArgs
                if ($e2) { $errors += ("hbbr: " + $e2) }
                if ($errors.Count -gt 0) {
                    Send-Json $ctx 400 @{ ok = $false; errors = $errors; error = ($errors -join '; ') }
                } else {
                    $changed = @()
                    if ((Get-AppParameters $Script:Services.hbbs.Service) -ne $hbbsArgs) { Set-AppParameters $Script:Services.hbbs.Service $hbbsArgs; $changed += 'hbbs' }
                    if ((Get-AppParameters $Script:Services.hbbr.Service) -ne $hbbrArgs) { Set-AppParameters $Script:Services.hbbr.Service $hbbrArgs; $changed += 'hbbr' }
                    $restart = $false
                    if ($body.PSObject.Properties.Name -contains 'restart') { $restart = [bool]$body.restart }
                    $actionErrors = @()
                    if ($restart) {
                        foreach ($k in @('hbbs', 'hbbr')) {
                            $res = Invoke-ServiceAction $k 'restart'
                            if (-not $res.ok) { $actionErrors += ("{0} restart: {1}" -f $k, $res.error) }
                        }
                    }
                    Send-Json $ctx 200 @{ ok = ($actionErrors.Count -eq 0); changed = $changed; restart_requested = $restart; errors = $actionErrors; error = ($actionErrors -join '; ') }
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
