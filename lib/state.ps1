# thor.ps1 module: state - output, time, atomic state files, the lock, and pid identity
# Dot-sourced by thor.ps1 into its own script scope, after the config and the profile are read; not runnable alone.
function Fail([string]$Msg, [int]$Code = 1) { Write-Host "thor: $Msg" -ForegroundColor Red; exit $Code }
function Say([string]$Msg, [string]$Color = '') {
    if ($Color) { Write-Host "thor: $Msg" -ForegroundColor $Color } else { Write-Host "thor: $Msg" }
}
function Need-By {
    if (-not $script:By) { Fail '-By <who> is required: a short name for you or your agent session (e.g. agent1, s042, me)' }
    $script:By = $script:By.Trim().ToLower()
    if ($script:By -notmatch '^[a-z0-9][a-z0-9_.-]{0,31}$') { Fail "-By '$($script:By)': one word of letters, digits, . _ -" }
}
function Need-Lease { if (-not $script:Lease) { Fail "name a lease: $($Names -join ', ')" } }
function Now-Iso { [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ') }
function To-Utc($v) {
    if ($v -is [DateTime]) { return $v.ToUniversalTime() }
    $st = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
    return [DateTime]::Parse([string]$v, [Globalization.CultureInfo]::InvariantCulture, $st)
}
function Local-Hm($v) { (To-Utc $v).ToLocalTime().ToString('HH:mm') }
function Iso([DateTime]$T) { $T.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
function IsoFine([DateTime]$T) { $T.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffffffZ') }
function Mins([DateTime]$T) { [int][Math]::Max(0, [Math]::Ceiling(($T - [DateTime]::UtcNow).TotalMinutes)) }
function Write-State([string]$Path, [string]$Text) {
    # A whole state file at once: written beside it and renamed over it (one atomic rename on NTFS), so a reader outside the
    # lock never sees half a file or none. Windows PowerShell 5.1 has no overwriting move: there a plain write (what it always
    # was) does it, and so it does when a reader holds the file open; the readers retry once for that. Any other failure (a full
    # disk) leaves the old file as it was and throws: a plain write would truncate it first and could leave it empty.
    if (-not $script:MoveOver) { [IO.File]::WriteAllText($Path, $Text, $Utf8); return }
    $tmp = "$Path.$PID.tmp"
    try { [IO.File]::WriteAllText($tmp, $Text, $Utf8) }
    catch { try { [IO.File]::Delete($tmp) } catch {}; throw }
    try { [IO.File]::Move($tmp, $Path, $true) }
    catch {
        try { [IO.File]::Delete($tmp) } catch {}
        $ex = if ($_.Exception.InnerException) { $_.Exception.InnerException } else { $_.Exception }
        $shared = $ex -is [UnauthorizedAccessException] -or ($ex -is [IO.IOException] -and ($ex.HResult -band 0xFFFF) -in @(32, 33))
        if (-not $shared) { throw }
        [IO.File]::WriteAllText($Path, $Text, $Utf8)
    }
}
$script:MoveOver = [bool]([IO.File].GetMethod('Move', [Type[]]@([string], [string], [bool])))
function Read-State([string]$Path) {
    # A state file as an object, or $null. One retry: a plain write (see Write-State) can be caught half done.
    for ($i = 0; $i -lt 2; $i++) {
        if (-not (Test-Path -LiteralPath $Path)) { return $null }
        try { $o = [IO.File]::ReadAllText($Path, $Utf8) | ConvertFrom-Json; if ($null -ne $o) { return $o } } catch {}
        Start-Sleep -Milliseconds 40
    }
    return $null
}
function Log-Line([string]$Line) { [IO.File]::AppendAllText($LogFile, "$(Now-Iso) $Line`r`n", $Utf8) }

$script:LockWaitSec = 45   # under a typical tool call's limit; Wait-Lease raises it, because a waiter has nowhere better to be
function With-Lock([scriptblock]$Body) {
    # Held for a read-modify-write only; waits never sit inside it, and neither do slow reads.
    $m = New-Object Threading.Mutex($false, "Global\$($script:MutexBase)_lease")
    $got = $false
    try {
        try { $got = $m.WaitOne($script:LockWaitSec * 1000) }
        catch {
            $e = $_.Exception
            while ($e) { if ($e -is [Threading.AbandonedMutexException]) { $got = $true; break }; $e = $e.InnerException }
            if (-not $got) { throw }
        }
        if (-not $got) { throw "the lease mutex stayed busy for $($script:LockWaitSec) s" }
        & $Body
    } finally {
        if ($got) { $m.ReleaseMutex() }
        $m.Dispose()
    }
}

function Read-Lease([string]$Name) {
    return Read-State (Join-Path $LeaseDir "$Name.json")
}
function Write-Lease([string]$Name, $Obj) { Write-State (Join-Path $LeaseDir "$Name.json") ($Obj | ConvertTo-Json) }
function Remove-Lease([string]$Name) { Remove-Item -LiteralPath (Join-Path $LeaseDir "$Name.json") -Force -ErrorAction SilentlyContinue }

function Pid-Stamp([int]$P) {
    $pr = Get-Process -Id $P -ErrorAction SilentlyContinue
    if (-not $pr) { return $null }
    try { return [string]$pr.StartTime.ToUniversalTime().Ticks } catch { return '' }
}
function Lease-State($L) {
    # live | expired | ended (its process is gone or the pid was reused)
    if (-not $L) { return 'none' }
    if ((To-Utc $L.until) -le [DateTime]::UtcNow) {
        # A lease tied to a process (run, hold, a job, -HolderPid) keeps going past its expiry while that process does: it ends
        # when they do, and a lapse here would hand the lease (and the GPU) to the next job mid-run. The cop's alarm, cap and
        # reaper deal with one that overstays.
        # Only with a start stamp: without one (a process whose start time can't be read) any later owner of the pid would hold it forever.
        if ($L.pid -and [string]$L.pidStart -and (Pid-Is ([int]$L.pid) ([string]$L.pidStart))) { return 'live' }
        return 'expired'
    }
    if ($L.pid) {
        $stamp = Pid-Stamp ([int]$L.pid)
        if ($null -eq $stamp) { return 'ended' }
        if ($L.pidStart -and $stamp -and $stamp -ne [string]$L.pidStart) { return 'ended' }
    }
    return 'live'
}
function Pid-Is([int]$P, [string]$Stamp, $NotBefore = $null) {
    # Is pid $P still the process we recorded? With a start stamp it must match; without one (older files), it must have
    # started no earlier than $NotBefore, when that is given: a reused pid belongs to a younger process.
    if (-not $P) { return $false }
    $pr = Get-Process -Id $P -ErrorAction SilentlyContinue
    if (-not $pr) { return $false }
    try { $st = $pr.StartTime.ToUniversalTime() } catch { return [bool](-not $Stamp) }
    if ($Stamp) { return [string]$st.Ticks -eq $Stamp }
    if ($NotBefore) { return $st -ge (To-Utc $NotBefore).AddSeconds(-60) }
    return $true
}
function Describe-Lease($L) {
    $left = [int][Math]::Ceiling(((To-Utc $L.until) - [DateTime]::UtcNow).TotalMinutes)
    $s = "$($L.by)"
    if ($L.note) { $s += " '$($L.note)'" }
    $s += if ($left -ge 0) { ", since $(Local-Hm $L.taken), until $(Local-Hm $L.until) ($left min)" } else { ", since $(Local-Hm $L.taken), past its expiry ($(-$left) min ago) and still running (tied to its process)" }
    if ($L.eta) {
        $eta = To-Utc $L.eta
        if ($eta -gt [DateTime]::UtcNow) { $s += ", expects to be done $(Local-Hm $eta)" } else { $s += ", past its estimate ($(Local-Hm $eta))" }
    }
    if ($L.pid) { $s += ", tied to pid $($L.pid)" }
    if ($L.childPid) { $s += ", running pid $($L.childPid)" }
    if ($L.idleSince) { $s += ", nothing running since $(Local-Hm $L.idleSince)" }
    return $s
}

