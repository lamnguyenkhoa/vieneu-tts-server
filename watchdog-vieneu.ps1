<#
.SYNOPSIS
    Keeps the VieNeu TTS server running on Windows.

.DESCRIPTION
    Starts the server hidden, then watches both the process (crash, or someone
    closing it) and GET /health (hang, or a GPU worker the server could not
    rebuild). Restarts it with increasing delays.

    State changes go to watchdog.log, the server's own output to server.log.
    Normally launched by start-watchdog-vieneu.bat and stopped by
    stop-watchdog-vieneu.bat, which runs this script with -Stop.

    Don't rename this to watchdog.ps1: atoma-nl-api's stop script kills every
    process on the machine whose command line contains that name.
#>
[CmdletBinding()]
param(
    # Stop the watchdog and server of this folder, then exit.
    [switch]$Stop,
    [int]$IntervalSeconds = 10,
    # Consecutive failed health checks (an error answer or a refused connection) before a restart.
    [int]$FailureThreshold = 3,
    [int]$HealthTimeoutSeconds = 10,
    # How long /health may give no answer at all before a restart. 0 = TTS_GPU_DRAIN_TIMEOUT + 60:
    # /health itself rebuilds a dead GPU worker, after waiting that long for running speech to finish.
    [int]$HangSeconds = 0,
    # How long a fresh start may take to become healthy. Generous, because the first
    # one downloads the models. A server that exits is noticed at once regardless.
    [int]$StartupTimeoutSeconds = 1800
)

$ErrorActionPreference = 'Stop'

$appDir = $PSScriptRoot
$logPath = Join-Path $appDir 'watchdog.log'
$serverLog = Join-Path $appDir 'server.log'
$pidPath = Join-Path $appDir 'watchdog.pid'
$maxLogBytes = 10MB
# "python -m app.main" does not say which folder it runs from, so the watchdog adds this
# argument (the server ignores it) to recognize its own servers.
$marker = '--watchdog=' + (Join-Path $appDir 'app\main.py')
Set-Location $appDir

# Offline bundle first, then the environment uv creates.
$bundled = Join-Path $appDir 'python\python.exe'
$python = @($bundled, (Join-Path $appDir '.venv\Scripts\python.exe')) |
    Where-Object { Test-Path $_ } | Select-Object -First 1

function Write-Log {
    param([string]$Level, [string]$Message)
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line
    # A log file that is briefly locked must not take the watchdog down.
    try { Add-Content -Path $logPath -Value $line -Encoding utf8 } catch {}
}

function Limit-Log {
    param([string]$Path)
    try {
        if ((Test-Path $Path) -and (Get-Item $Path).Length -gt $maxLogBytes) {
            Move-Item $Path "$Path.1" -Force
        }
    } catch { Write-Log WARN ("could not rotate {0}: {1}" -f $Path, $_.Exception.Message) }
}

function Test-Mentions {
    param($Process, [string]$Text)
    return $Process.CommandLine -and $Process.CommandLine.IndexOf($Text, [StringComparison]::OrdinalIgnoreCase) -ge 0
}

# A setting the server also uses: environment first, then .env, read by the same rules as
# _load_dotenv in app/main.py. The server loads .env itself; nothing is exported here.
function Get-Setting {
    param([string]$Name, [string]$Default)
    $value = [Environment]::GetEnvironmentVariable($Name)
    $envFile = Join-Path $appDir '.env'
    if ($null -eq $value -and (Test-Path $envFile)) {
        foreach ($line in Get-Content $envFile -Encoding utf8) {
            $key, $rest = $line.Trim() -split '=', 2
            if ($null -ne $rest -and $key.Trim() -eq $Name) {
                $value = $rest.Trim().Trim('"').Trim("'")
                break
            }
        }
    }
    if ($value) { return $value }
    return $Default
}

# The servers a watchdog started from this folder, and their LoRA training processes, which
# would otherwise outlive a killed server and keep using the GPU. Training that belongs to a
# server started by run-vieneu-tts-server.bat is left alone.
function Get-AppProcess {
    $all = @(Get-CimInstance Win32_Process -Filter "Name='python.exe' OR Name='cmd.exe'")
    $found = @($all | Where-Object { Test-Mentions $_ $marker })
    if ($python) {
        $alive = @($all | ForEach-Object { $_.ProcessId })
        $ids = @($found | ForEach-Object { $_.ProcessId })
        $training = @($all | Where-Object { (Test-Mentions $_ $python) -and (Test-Mentions $_ 'app.lora_train') })
        # Twice: .venv's python.exe is a launcher whose child does the work.
        foreach ($pass in 1, 2) {
            foreach ($t in $training) {
                if ($t.ProcessId -in $ids) { continue }
                if ($t.ParentProcessId -in $ids -or $t.ParentProcessId -notin $alive) {
                    $found += $t
                    $ids += $t.ProcessId
                }
            }
        }
    }
    return $found
}

function Stop-App {
    $found = @(Get-AppProcess)
    foreach ($p in $found) {
        Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
    }
    if ($found.Count -gt 0) { Start-Sleep -Seconds 1 }
}

function Start-App {
    Limit-Log $serverLog
    Limit-Log $logPath
    # cmd does the redirection because Start-Process can only overwrite a log.
    $command = '/d /c ""{0}" -m app.main "{1}" >> "{2}" 2>&1"' -f $python, $marker, $serverLog
    $p = Start-Process -FilePath $env:ComSpec -ArgumentList $command -WorkingDirectory $appDir -WindowStyle Hidden -PassThru
    $null = $p.Handle   # without this, ExitCode is empty later
    Write-Log INFO ("started the server (PID {0})" -f $p.Id)
    return $p
}

# Returns State = ok, failed (an error answer or no connection) or silent (no answer in time).
function Get-Health {
    try {
        $r = Invoke-WebRequest -Uri $healthUrl -TimeoutSec $HealthTimeoutSeconds -UseBasicParsing
        if ($r.StatusCode -eq 200) { return @{ State = 'ok'; Detail = '' } }
        return @{ State = 'failed'; Detail = "HTTP $($r.StatusCode)" }
    } catch {
        $e = $_.Exception
        if ($e -is [Net.WebException] -and $e.Status -eq [Net.WebExceptionStatus]::Timeout) {
            return @{ State = 'silent'; Detail = $e.Message }
        }
        $detail = $e.Message
        # The 503 body says which engine is down and why.
        try {
            $body = $_.ErrorDetails.Message
            if (-not $body) {
                $stream = $e.Response.GetResponseStream()
                if ($stream.CanSeek) { $stream.Position = 0 }
                $body = (New-Object IO.StreamReader($stream, [Text.Encoding]::UTF8)).ReadToEnd()
            }
            $errors = ($body | ConvertFrom-Json).errors
            if ($errors) { $detail += ' ' + ($errors | ConvertTo-Json -Compress) }
        } catch {}
        return @{ State = 'failed'; Detail = $detail }
    }
}

function Stop-Everything {
    $savedPid = 0
    $savedAt = [DateTime]::MinValue
    if (Test-Path $pidPath) {
        $null = [int]::TryParse("$(Get-Content $pidPath -Raw)".Trim(), [ref]$savedPid)
        $savedAt = (Get-Item $pidPath).LastWriteTime
    }
    # The watchdog goes first, otherwise it would restart the server. The start time check
    # guards against Windows having reused the PID; the path finds one whose PID file is gone.
    $byPath = '-File\s+"?' + [regex]::Escape($PSCommandPath)
    $watchdogs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object {
        $_.ProcessId -ne $PID -and (($_.ProcessId -eq $savedPid -and $_.CreationDate -le $savedAt) -or
            ($_.CommandLine -match $byPath -and $_.CommandLine -notmatch '\s-Stop\b'))
    })
    $stopped = 0
    $failed = $false
    foreach ($label in 'watchdog', 'server') {
        $targets = if ($label -eq 'watchdog') { $watchdogs } else { @(Get-AppProcess) }
        foreach ($p in $targets) {
            try {
                Stop-Process -Id $p.ProcessId -Force
                Write-Host ("Stopped {0} (PID {1})." -f $label, $p.ProcessId)
                $stopped++
            } catch {
                # Already gone is fine: the server's processes end together.
                if (Get-Process -Id $p.ProcessId -ErrorAction SilentlyContinue) {
                    Write-Host ("Could not stop {0} (PID {1}): {2}" -f $label, $p.ProcessId, $_.Exception.Message)
                    $failed = $true
                }
            }
        }
    }
    if ($failed) {
        Write-Host 'Try again from an administrator Command Prompt.'
        exit 1
    }
    if ($stopped -eq 0) {
        Write-Host 'Nothing was running from this folder (or it runs under another Windows account: try as administrator).'
    } else {
        Write-Log INFO 'stopped by stop-watchdog-vieneu.bat'
    }
    Remove-Item $pidPath -ErrorAction SilentlyContinue
    exit 0
}

if ($Stop) { Stop-Everything }

# One watchdog per folder; a second copy exits.
$mutexName = 'Global\vieneu-tts-watchdog-' + ($appDir.ToLowerInvariant() -replace '[^a-z0-9]', '_')
try {
    $mutex = New-Object System.Threading.Mutex($false, $mutexName)
    try { $acquired = $mutex.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $acquired = $true }   # previous one was killed
} catch { $acquired = $false }   # held by another Windows account
if (-not $acquired) {
    Write-Log INFO 'another watchdog is already running for this folder; exiting'
    exit 0
}

try {
    Set-Content -Path $pidPath -Value $PID -Encoding ascii

    if (-not $python) { throw 'no Python found; use start-watchdog-vieneu.bat, which installs it' }

    $env:PYTHONUNBUFFERED = '1'
    if (-not $env:PYTHONIOENCODING) { $env:PYTHONIOENCODING = 'utf-8' }
    if ($python -eq $bundled) {
        # Same as the offline run-vieneu-tts-server.bat: models come from hf-cache, never the network.
        if (-not $env:HF_HOME) { $env:HF_HOME = Join-Path $appDir 'hf-cache' }
        if (-not $env:HF_HUB_OFFLINE) { $env:HF_HUB_OFFLINE = '1' }
        if (-not $env:TRANSFORMERS_OFFLINE) { $env:TRANSFORMERS_OFFLINE = '1' }
        $env:HF_HUB_DISABLE_TELEMETRY = '1'
    }

    $port = [int](Get-Setting 'PORT' '8122')
    $hostName = Get-Setting 'HOST' '127.0.0.1'
    if ($hostName -eq '0.0.0.0') { $hostName = '127.0.0.1' }
    elseif ($hostName -eq '::') { $hostName = '::1' }
    if ($hostName.Contains(':')) { $hostName = "[$hostName]" }
    $healthUrl = 'http://{0}:{1}/health' -f $hostName, $port
    if ($HangSeconds -le 0) { $HangSeconds = 60 + [int][double]::Parse((Get-Setting 'TTS_GPU_DRAIN_TIMEOUT' '120'), [Globalization.CultureInfo]::InvariantCulture) }

    [Net.WebRequest]::DefaultWebProxy = $null

    Write-Log INFO ("watchdog starting (PID {0}); health={1}" -f $PID, $healthUrl)
    Stop-App   # left over if a previous watchdog was killed

    $proc = $null
    $backoff = 0
    $failures = 0
    $silentSince = $null
    $healthy = $false
    $portWarned = $false

    while ($true) {
        if ($null -eq $proc -or $proc.HasExited) {
            if ($null -ne $proc) {
                Write-Log ERROR ("the server exited (exit code {0}); see server.log" -f $proc.ExitCode)
                $proc = $null
                Stop-App
            }
            if ($backoff -gt 0) {
                Write-Log INFO ("restarting in {0}s" -f $backoff)
                Start-Sleep -Seconds $backoff
            }
            # Something else (such as run-vieneu-tts-server.bat) has the port: wait for it.
            if (Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue) {
                if (-not $portWarned) { Write-Log WARN ("port {0} is used by another program; waiting for it to be free" -f $port) }
                $portWarned = $true
                $backoff = 0
                Start-Sleep -Seconds $IntervalSeconds
                continue
            }
            $portWarned = $false
            $proc = Start-App
            $startedAt = Get-Date
            $failures = 0
            $silentSince = $null
            $healthy = $false
            # 5 -> 10 -> 20 -> 40 -> 60s; back to 0 once healthy.
            $backoff = if ($backoff -eq 0) { 5 } else { [Math]::Min($backoff * 2, 60) }
        }

        # Returns early if the server exits, so a crash is noticed at once.
        if ($proc.WaitForExit($IntervalSeconds * 1000)) { continue }

        $checkedAt = Get-Date
        $health = Get-Health
        if ($health.State -eq 'ok') {
            if (-not $healthy) { Write-Log INFO 'the server is healthy' }
            elseif ($failures -gt 0 -or $silentSince) { Write-Log INFO 'health recovered' }
            $healthy = $true
            $failures = 0
            $silentSince = $null
            $backoff = 0
            continue
        }

        if (-not $healthy -and ((Get-Date) - $startedAt).TotalSeconds -lt $StartupTimeoutSeconds) { continue }

        if ($health.State -eq 'silent') {
            if (-not $silentSince) {
                $silentSince = $checkedAt
                Write-Log WARN ("no answer from /health; restarting if that lasts {0}s" -f $HangSeconds)
            }
            $restart = ((Get-Date) - $silentSince).TotalSeconds -ge $HangSeconds
        } else {
            $silentSince = $null
            $failures++
            Write-Log WARN ("health check failed ({0}/{1}): {2}" -f $failures, $FailureThreshold, $health.Detail)
            $restart = $failures -ge $FailureThreshold
        }
        if ($restart) {
            Write-Log ERROR 'the server is not working; restarting it'
            Stop-App
            $proc = $null
        }
    }
} catch {
    Write-Log ERROR ("watchdog failed: {0}" -f $_.Exception.Message)
    exit 1
} finally {
    # Runs on Ctrl+C too, so the server never outlives the watchdog.
    Write-Log INFO 'watchdog shutting down'
    Stop-App
    Remove-Item $pidPath -ErrorAction SilentlyContinue
    $mutex.ReleaseMutex()
    $mutex.Dispose()
}
