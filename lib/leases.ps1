# thor.ps1 module: leases - the waitlist, take, release, and waiting for a lease or a quiet GPU
# Dot-sourced by thor.ps1 into its own script scope, after the config and the profile are read; not runnable alone.
# ---- the waitlist -------------------------------------------------------------------------------------------------------
function Est-Minutes([string]$Name) {
    if ($EstMin -gt 0) { return [double]$EstMin }
    if ($Minutes -gt 0 -and $Minutes -lt $MaxLeaseMin) { return [double]$Minutes }
    return [double]$DefaultMin[$Name]
}
function Read-Queue([string]$Name) {
    $o = Read-State (Join-Path $QueueDir "$Name.json")
    if (-not $o) { return @() }
    return @($o.entries | Where-Object { $_ })
}
function Write-Queue([string]$Name, $Entries) {
    $p = Join-Path $QueueDir "$Name.json"
    $list = @($Entries)
    if ($list.Count -eq 0) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue; return }
    Write-State $p (@{ entries = $list } | ConvertTo-Json -Depth 5)
}
function Sort-Queue($Entries) {
    # Queue order: higher -Priority first, then who joined first.
    return , @(@($Entries) | Where-Object { $_ } | Sort-Object { -[int]$_.prio }, { (To-Utc $_.joined).Ticks }, { [string]$_.by })
}
function Live-Queue([string]$Name, [string]$HolderBy, [switch]$Log) {
    # Drops no-shows (past their check-back plus grace), waiters whose process ended, waiters whose job already ended, and the holder itself.
    # With -Log (always under the lock) a drop is also written back, so the next look doesn't log the same dequeue again.
    $now = [DateTime]::UtcNow; $keep = @(); $stay = @(); $dropped = $false
    foreach ($e in (Sort-Queue (Read-Queue $Name))) {
        $why = $null
        if ((To-Utc $e.until) -le $now) { $why = 'no-show' }
        elseif ($e.pid) { $st = Pid-Stamp ([int]$e.pid); if ($null -eq $st -or ($e.pidStart -and $st -and $st -ne [string]$e.pidStart)) { $why = 'process ended' } }
        if (-not $why -and $e.job) {
            # A job's waiter outlives its job when the job ends without taking the lease (expired, cancelled, lost):
            # left in place it blocks every waiter behind it with the lease free.
            $jp = Join-Path $JobDir "$($e.job).json"
            if (Test-Path -LiteralPath $jp) {
                try { $js = [string]([IO.File]::ReadAllText($jp, $Utf8) | ConvertFrom-Json).state } catch { $js = '' }
                if ($js -in @('expired', 'cancelled', 'failed', 'lost', 'done', 'overrun', 'preempted')) { $why = "job $js" }
            }
        }
        if (-not $why -and $HolderBy -and $e.by -eq $HolderBy) { $why = 'holds it now' }
        if ($why -and $why -ne 'holds it now') { if ($Log) { Log-Line "dequeue $Name $($e.by) ($why)"; $dropped = $true }; continue }
        $stay += $e
        if ($why) { continue }
        $keep += $e
    }
    if ($dropped) { Write-Queue $Name $stay }
    return , $keep
}
function Queue-First($Q) {
    # Who a free lease is kept for: the first waiter that could use it now (header: Standing aside).
    $quietAhead = @(); $now = [DateTime]::UtcNow
    foreach ($e in @($Q)) {
        if ($e.notBefore -and (To-Utc $e.notBefore) -gt $now) { continue }
        # Held by the project gate: it stands aside, but says nothing about the GPU for those behind it.
        if ($e.parked) { if ($e.parked -eq 'quiet') { $quietAhead += [string]$e.quietKey }; continue }
        if ($e.needQuiet -and $quietAhead -contains [string]$e.quietKey) { continue }
        return $e
    }
    return $null
}
function Waiting-Count($Q) {
    # Who counts as "someone waiting" for the cop's cap, reaper and alarm: a job held back by -NotBefore holds nobody up until its time.
    $now = [DateTime]::UtcNow
    return @(@($Q) | Where-Object { $_ -and -not ($_.notBefore -and (To-Utc $_.notBefore) -gt $now) }).Count
}
function Park-Text($E) { switch ([string]$E.parked) { 'quiet' { 'waiting for a quiet GPU' } 'gate' { 'waiting on the project gate' } default { '' } } }
function Quiet-Key { return "$([bool]$AllowEditor)|$([bool]$AllowBuild)|$MaxVramGB|$MaxUtil" }
function Cap-Span([double]$Est) { return 2 * $Est + $CapPadMin }
function Cap-At($L) {
    # When a holder's overrun cap falls (header: the cop): 2 x est + pad after its take. A renew's est counts from the renew, so it is eta + est + pad, never before the eta.
    if (-not $L -or -not $L.eta) { return $null }
    return (To-Utc $L.eta).AddMinutes([double]$L.est + $CapPadMin)
}
function Free-At($L, [string]$State) {
    # When the current holder should be done: its estimate; past that, half the time left to its cap, at least OverrunMin. Never after its expiry.
    $now = [DateTime]::UtcNow
    if ($State -ne 'live') { return $now }
    $until = To-Utc $L.until
    $eta = if ($L.eta) { To-Utc $L.eta } else { $until }
    if ($eta -le $now) { $c = Cap-At $L; $eta = $now.AddMinutes([Math]::Max($OverrunMin, $(if ($c) { ($c - $now).TotalMinutes / 2 } else { 0 }))) }
    if ($until -gt $now -and $eta -gt $until) { $eta = $until }   # past its expiry, a tied lease is still live: plan on the floor, not "now"
    return $eta
}
function Plan-Queue($Entries, [DateTime]$FreeAt) {
    # Each waiter's expected start: when the holder is done plus the estimates of everyone ahead.
    # A job held back by -NotBefore starts at that time at the earliest, and the others go on in the gap.
    $t = $FreeAt; $out = @()
    foreach ($e in $Entries) {
        $nb = if ($e.notBefore) { To-Utc $e.notBefore } else { $null }
        if ($nb -and $nb -gt $t) { $out += [pscustomobject]@{ e = $e; start = $nb }; continue }
        $out += [pscustomobject]@{ e = $e; start = $t }; $t = $t.AddMinutes([double]$e.est)
    }
    return , $out
}
function Check-Back([DateTime]$Start) {
    $now = [DateTime]::UtcNow
    $m = [Math]::Min($CheckMaxMin, [Math]::Max($CheckMinMin, ($Start - $now).TotalMinutes))
    return $now.AddMinutes($m)
}
function Wait-Text($Res, [string]$Name) {
    if ($Res.reservedFor) { $s = "$Name is free but kept for $($Res.reservedFor), first in its queue, until $(Local-Hm $Res.reservedUntil)" }
    else {
        $s = "$Name is held by $(Describe-Lease $Res.cur)"
        # The deadlock to name: a step waiting on its own parent's lease. Thor sees nesting only through a pid tie.
        if (-not $Res.cur.pid -and (Lane-Root ([string]$Res.cur.by)) -eq (Lane-Root ([string]$By))) { $s += ". If this runs inside $($Res.cur.by)'s own step, that lease has no pid, so Thor can't see the nesting: take it with -HolderPid <launcher pid>, or use hold in the launcher, and nested takes are covered" }
    }
    $verb = if ($Res.queued) { "You're" } else { "You'd be" }
    $s += ". $verb #$($Res.pos) of $($Res.total) in its queue"
    if ($Res.ahead) { $s += " (behind $($Res.ahead -join ', '))" }
    $s += "; expected free for you about $(Local-Hm $Res.start) (in $(Mins $Res.start) min)."
    if ($Res.queued) { $s += " Check back at $(Local-Hm $Res.check) (in $(Mins $Res.check) min) and take it again: that keeps your place. Not back by $(Local-Hm $Res.until) and you drop out." }
    else { $s += ' Not queued (-NoQueue).' }
    return $s
}
function My-Tree {
    # This process and its live ancestors (start-time checked), read once: a take from under a holder's own tree is nested.
    if ($null -ne $script:MyTreeSet) { return $script:MyTreeSet }
    $set = New-Object 'Collections.Generic.HashSet[int]'; [void]$set.Add($PID)
    try {
        $all = @{}; foreach ($p in @(Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, CreationDate -ErrorAction Stop)) { $all[[int]$p.ProcessId] = $p }
        $cur = $PID
        for ($i = 0; $i -lt 32; $i++) {
            $me = $all[$cur]; if (-not $me) { break }
            $pp = [int]$me.ParentProcessId; $par = $all[$pp]
            if (-not $par -or $pp -eq $cur -or ($par.CreationDate -and $me.CreationDate -and $par.CreationDate -gt $me.CreationDate)) { break }
            [void]$set.Add($pp); $cur = $pp
        }
    } catch {}
    $script:MyTreeSet = $set
    return $set
}
function Under-Lease($L) {
    # True when this process runs under a live lease's own process (its pid or its child): a build or a launcher the holder
    # started, asking for the lease its parent already holds. Waiting for it would wait on its own parent forever.
    if (-not $L) { return $false }
    # The pid and child pid count only while their start stamps match: a pid reused by one of this process's ancestors after the
    # holder's child ended is not the holder's work.
    $t = My-Tree
    foreach ($pair in @(@($L.pid, $L.pidStart), @($L.childPid, $L.childPidStart))) {
        $q = $pair[0]
        if (-not $q -or [int]$q -eq 0 -or -not $t.Contains([int]$q)) { continue }
        if (Pid-Is ([int]$q) ([string]$pair[1])) { return $true }
    }
    return $false
}
function Try-Take([string]$Name, [int]$Min, [int]$TiePid, [bool]$Ready = $true, [bool]$NeedQuiet = $false, [string]$Park = '') {
    # -Ready $false does everything but the take: it keeps the caller's queue place and says if the lease is theirs to take (turn).
    [void](My-Tree)   # outside the lock: a process list is a slow read
    With-Lock {
        $cur = Read-Lease $Name
        $state = Lease-State $cur
        $holder = if ($state -eq 'live') { [string]$cur.by } else { '' }
        $q = Live-Queue $Name $holder -Log
        $now = [DateTime]::UtcNow
        $est = Est-Minutes $Name
        $first = Queue-First $q
        $mine = $holder -eq $By
        # Nested: the caller runs under the holder's process, so the work it asks for is already the holder's. It is covered
        # as it stands: nothing is written, nothing queued, and no wait for quiet (the parent's lease is the GPU being busy).
        # Under its own name too: a launcher holding gpu starts a run of its own that asks again with its own pid.
        $otherPid = $TiePid -and $cur.pid -and [int]$cur.pid -ne $TiePid
        if ($holder -and (-not $mine -or $otherPid) -and (Under-Lease $cur)) {
            Log-Line "nested $Name $By (under $holder's lease, pid $($cur.pid))"
            return @{ ok = $true; nested = $true; cur = $cur }
        }
        # One name, two processes: a second run or hold under the same -By, not under the first, would take over its pid tie
        # and both would run at once, the first one uncovered (the cop then stops it). A name is one holder.
        if ($mine -and $otherPid) {
            return @{ ok = $false; clash = $true; cur = $cur; msg = "$Name is held by $By already, tied to pid $($cur.pid), another process: give this one its own name (-By $By.2) or run it under that process" }
        }
        $oldQ = $q | Where-Object { $_.by -eq $By } | Select-Object -First 1
        if ($oldQ -and $oldQ.pid -and $TiePid -and [int]$oldQ.pid -ne $TiePid -and (Pid-Is ([int]$oldQ.pid) ([string]$oldQ.pidStart))) {
            return @{ ok = $false; clash = $true; cur = $cur; msg = "$By is already waiting for $Name from pid $($oldQ.pid), another process: give this one its own name (-By $By.2)" }
        }
        $free = -not $holder -and (-not $first -or $first.by -eq $By)
        if ($mine -and -not $Ready) { return @{ ok = $false; turn = $true; mine = $true; cur = $cur } }
        if (($mine -or $free) -and $Ready) {
            if ($cur -and $state -ne 'live') { Log-Line "lapse $Name $($cur.by) ($state)" }
            $taken = Now-Iso
            if ($mine) { $taken = Iso (To-Utc $cur.taken) }
            # Re-estimate: a holder's renew without -EstMin keeps its standing estimate; renew -EstMin <minutes from now>
            # moves it. Either way the expiry covers the estimate plus OverrunMin (cap 720), so the queue's expected starts
            # follow the new estimate.
            $etaT = $now.AddMinutes($est); $oldEta = $null
            if ($mine -and $cur.eta) {
                $oldEta = To-Utc $cur.eta
                if ($script:BoundKeys -notcontains 'EstMin' -and $oldEta -gt $now) { $etaT = $oldEta; $est = [double]$cur.est }
            }
            $untilT = $now.AddMinutes($Min)
            if ($untilT -lt $etaT.AddMinutes($OverrunMin)) { $untilT = $etaT.AddMinutes($OverrunMin) }
            if ($untilT -gt $now.AddMinutes($MaxLeaseMin)) { $untilT = $now.AddMinutes($MaxLeaseMin) }
            if ($mine) { $curU = To-Utc $cur.until; if ($curU -gt $untilT) { $untilT = $curU } }   # a renew never shortens (run leases sit at 720)
            $new = [ordered]@{
                lease = $Name; by = $By; note = $(if ($mine -and -not $For) { [string]$cur.note } else { $For }); taken = $taken
                until = Iso $untilT; est = $est; eta = Iso $etaT
                pid = $null; pidStart = $null; childPid = $null; host = $env:COMPUTERNAME
                quiet = ([bool]$NeedQuiet -or ($mine -and [bool]$cur.quiet))   # taken after a quiet wait: timed work (free runs wait it out)
            }
            if ($TiePid) { $new.pid = $TiePid; $new.pidStart = Pid-Stamp $TiePid }
            elseif ($mine -and $cur.pid) { $new.pid = $cur.pid; $new.pidStart = $cur.pidStart }   # the holder's own take again keeps its tie, like renew
            if ($mine -and $cur.childPid -and [int]$cur.pid -eq [int]$new.pid) { $new.childPid = $cur.childPid; $new.childPidStart = $cur.childPidStart }   # a renew keeps run's child
            Write-Lease $Name $new
            Write-Queue $Name @($q | Where-Object { $_.by -ne $By })
            $verb = if ($mine) { 'renew' } else { 'take' }
            Log-Line "$verb $Name $By until $($new.until) est $est min$(if ($TiePid) { " pid $TiePid" })$(if ($For) { " for: $For" })"
            if ($mine -and $oldEta -and [Math]::Abs(($etaT - $oldEta).TotalMinutes) -ge 1) { Log-Line "reestimate $Name $By done ~$($new.eta) (was $(Iso $oldEta))$(if ($q.Count) { "; $($q.Count) waiting" })" }
            return @{ ok = $true; cur = [pscustomobject]$new; renewed = $mine; oldEta = $oldEta; waiting = $q.Count }
        }
        # Held, free but kept for the queue's first, or ours but not ready for it: join (or refresh) the queue and say when to come back.
        $old = $q | Where-Object { $_.by -eq $By } | Select-Object -First 1
        $joined = if ($old) { IsoFine (To-Utc $old.joined) } else { IsoFine $now }
        $me = [ordered]@{
            by = $By; note = $(if (-not $For -and $old) { [string]$old.note } else { $For }); est = $est; joined = $joined
            nextCheck = $null; until = $null; pid = $null; pidStart = $null; needQuiet = $NeedQuiet; parked = $Park; quietKey = (Quiet-Key)
            prio = 0; notBefore = $null
        }
        if ($old) { $me.prio = [int]$old.prio; if ($old.notBefore) { $me.notBefore = $old.notBefore } }
        if ($old -and $old.job) { $me.job = [string]$old.job }
        if ($TiePid) { $me.pid = $TiePid; $me.pidStart = Pid-Stamp $TiePid }
        # The one queue order (Sort-Queue): a refresh keeps the place a job's -Priority gave it.
        $list = Sort-Queue (@($q | Where-Object { $_.by -ne $By }) + @([pscustomobject]$me))
        $plan = Plan-Queue $list (Free-At $cur $state)
        $i = 0; while ($plan[$i].e.by -ne $By) { $i++ }
        $start = $plan[$i].start
        $check = Check-Back $start
        $until = $check.AddMinutes($GraceMin)
        # A parked waiter's turn doesn't end because someone behind it is next: once the GPU is quiet it reclaims its place.
        $turn = $free
        if (-not $turn -and -not $holder -and $old) { $names = @($q | ForEach-Object { [string]$_.by }); $turn = [array]::IndexOf($names, [string]$first.by) -gt [array]::IndexOf($names, $By) }
        $res = @{ ok = $false; turn = $turn; cur = $cur; pos = $i + 1; total = $list.Count; start = $start; check = $check; until = $until
            ahead = @($list[0..([Math]::Max(0, $i - 1))] | Where-Object { $_.by -ne $By } | ForEach-Object { $_.by }); queued = -not $NoQueue }
        if ($i -eq 0) { $res.ahead = @() }
        if (-not $holder -and $first -and $first.by -ne $By) { $res.reservedFor = $first.by; $res.reservedUntil = To-Utc $first.until }
        if ($NoQueue) { return $res }
        $me.nextCheck = Iso $check; $me.until = Iso $until
        $list = @($list | ForEach-Object { if ($_.by -eq $By) { [pscustomobject]$me } else { $_ } })
        Write-Queue $Name $list
        if (-not $old) { Log-Line "queue $Name $By #$($i + 1) est $est min, expects $(Iso $start)$(if ($For) { " for: $For" })" }
        return $res
    }
}
function Do-Unqueue([string]$Name) {
    With-Lock {
        $q = @(Read-Queue $Name)
        $left = @($q | Where-Object { $_.by -ne $By })
        if ($left.Count -eq $q.Count) { return $false }
        Write-Queue $Name $left
        Log-Line "unqueue $Name $By"
        return $true
    }
}
function Do-Release([string]$Name, [switch]$Quiet) {
    [void](My-Tree)
    With-Lock {
        $cur = Read-Lease $Name
        if (-not $cur) { return @{ ok = $true; msg = "$Name was not held" } }
        $state = Lease-State $cur
        # A nested release (see Try-Take) gives back nothing: the lease is the parent's, and it ends with the parent's work.
        if ($state -eq 'live' -and $cur.by -ne $By -and -not $Force -and (Under-Lease $cur)) { return @{ ok = $true; msg = "$Name stays $($cur.by)'s: you run under its process (nested), so there was nothing of yours to release" } }
        if ($state -eq 'live' -and $cur.by -ne $By -and -not $Force) { return @{ ok = $false; cur = $cur } }
        Remove-Lease $Name
        $how = if ($cur.by -ne $By) { "release-forced (was $($cur.by), $state)" } else { 'release' }
        Log-Line "$how $Name $By"
        $q = Live-Queue $Name ''
        $msg = "$Name released (was $($cur.by))"
        $first = Queue-First $q
        if ($first) { $msg += "; kept for $($first.by), first in its queue (checks back by $(Local-Hm $first.nextCheck))" }
        return @{ ok = $true; msg = $msg }
    }
}

# ---- waiting: for a quiet GPU, for a lease ---------------------------------------------------------------------------
function Wait-Quiet([DateTime]$Deadline) {
    # True once quiet held for SettleSec in a row; False at the deadline.
    $since = $null; $lastMsg = ''; $lastAt = [DateTime]::MinValue
    while ($true) {
        $reasons = Quiet-Reasons (Get-Gpu) (Get-Procs) (Get-Leases)
        if ($reasons.Count -eq 0) {
            if (-not $since) { $since = [DateTime]::UtcNow; Say "quiet; settling $SettleSec s" }
            if (([DateTime]::UtcNow - $since).TotalSeconds -ge $SettleSec) { return $true }
        } else {
            $since = $null
            $msg = $reasons -join '; '
            if ($msg -ne $lastMsg -or ([DateTime]::UtcNow - $lastAt).TotalSeconds -ge 60) {
                Say "waiting for a quiet GPU: $msg" Yellow; $lastMsg = $msg; $lastAt = [DateTime]::UtcNow
            }
        }
        if ([DateTime]::UtcNow -ge $Deadline) { return $false }
        Start-Sleep -Seconds 2
    }
}
function Wait-Lease([string]$Name, [int]$Min, [int]$TiePid, [DateTime]$Deadline, [bool]$NeedQuiet) {
    # run's and hold's wait: in the queue until the lease is ours to take; then, if asked, until the GPU has been quiet for
    # SettleSec; only then the take (header: Standing aside). Returns the take, or @{ ok = $false; code; msg; why } at the deadline.
    $script:LockWaitSec = 300
    $ready = -not $NeedQuiet; $park = ''; $since = $null; $said = [DateTime]::MinValue; $lastMsg = ''; $logged = $false; $parkedAt = $null; $warnAt = $null; $fails = 0; $gateWhy = ''
    while ($true) {
        try {
            if ($JobId) {
                $jn = With-Lock { Read-Job $JobId }
                if ($jn -and [string]$jn.state -ne 'starting') { [void](Do-Unqueue $Name); return @{ ok = $false; code = 1; msg = "job $JobId is $($jn.state): nothing started"; why = '' } }
            }
            $res = Try-Take $Name $Min $TiePid -Ready $ready -NeedQuiet $NeedQuiet -Park $park
            $fails = 0
            if ($res.ok) { return $res }
            if ($res.clash) { return @{ ok = $false; code = 2; msg = $res.msg; why = $res.msg } }
            $now = [DateTime]::UtcNow
            if (-not $res.turn) {
                $since = $null; $ready = -not $NeedQuiet
                if ($now -ge $Deadline) { [void](Do-Unqueue $Name); return @{ ok = $false; code = 2; msg = "gave up after $TimeoutMin min and left the queue; $(Wait-Text $res $Name)"; why = "gave up waiting for $Name after $TimeoutMin min" } }
                if (($now - $said).TotalSeconds -ge 60) { Say "waiting: $(Wait-Text $res $Name)" Yellow; $said = $now }
                Start-Sleep -Seconds 5
                continue
            }
            $wp = Get-Procs
            # A holder asking again (a launcher's next step) keeps its lease while it waits: letting it go would leave its own
            # running child uncovered, and the cop stops that. Its own tree isn't noise to it either.
            $skip = @()
            if ($res.mine -and $res.cur) {
                $roots = @{}; foreach ($q0 in @($res.cur.pid, $res.cur.childPid)) { if ($q0) { $roots[[int]$q0] = 'own' } }
                $skip = @($wp | Where-Object { Lease-Of $_.pid $roots } | ForEach-Object { $_.pid })
            }
            $reasons = Quiet-Reasons (Get-Gpu) $wp (Get-Leases) $skip -Lease $Name
            if ($reasons.Count) {
                $since = $null; $ready = $false
                $msg = $reasons -join '; '
                $left = if ($res.mine) { "you keep your $Name lease" } else { "$Name left free" }
                if ($msg -ne $lastMsg -or ($now - $said).TotalSeconds -ge 60) {
                    Say "waiting for a quiet GPU, $($left): $msg" Yellow; $lastMsg = $msg; $said = $now
                    if ($JobId) { [void](Set-Job $JobId @{ waiting = "no quiet GPU: $msg" } @('starting')) }
                }
                if (-not $logged) { $logged = $true; $parkedAt = $now; $warnAt = $now.AddMinutes($ParkWarnMin); Log-Line "park $Name $By waiting for a quiet GPU, $($left): $(Short $msg 120)" }
                if ($now -ge $warnAt) {
                    # The way out differs: a gpu job waits only if asked (-Quiet), an editor or build job waits unless -NoQuiet.
                    $fix = if ($Name -eq $CardLease) { if ($JobId) { 'Cancel it and submit without -Quiet.' } else { 'Use -NoQuiet.' } }
                           else { "$(if ($JobId) { 'Cancel it and submit with' } else { 'Use' }) -AllowEditor or -AllowBuild for the work above that is fine, or -NoQuiet." }
                    Log-Line "park-long $Name $By $([int][Math]::Ceiling(($now - $parkedAt).TotalMinutes)) min waiting for a quiet GPU: $(Short $msg 100). Not a timing run? $fix"
                    $warnAt = $now.AddMinutes(60)
                }
                if ($park -ne 'quiet') { $park = 'quiet'; continue }
            } else {
                if (-not $since) {
                    $since = $now; Say "quiet; settling $SettleSec s"
                    if ($JobId) { [void](Set-Job $JobId @{ waiting = '' } @('starting')) }
                }
                if ($park -and -not $gateWhy) { $park = ''; continue }
                if (($now - $since).TotalSeconds -ge $SettleSec) {
                    # A job dispatched before a quiet wait looks at the project gate again: the dispatch's look is minutes old.
                    $gw = if ($JobId) { Gate-Recheck $JobId } else { '' }
                    if (-not $gw) {
                        if ($gateWhy) { Log-Line "gate $Name $By job $JobId clear"; [void](Set-Job $JobId @{ waiting = '' } @('starting')) }
                        $gateWhy = ''; $park = ''; $ready = $true; continue
                    }
                    if ($gw -ne $gateWhy) {
                        Say "quiet, but the project gate holds it: $gw" Yellow
                        Log-Line "gate $Name $By job $JobId waits after its quiet wait: $gw"
                        [void](Set-Job $JobId @{ waiting = "gate: $gw" } @('starting'))
                    }
                    $gateWhy = $gw; $park = 'gate'; $since = $now
                }
            }
            if ($now -ge $Deadline) { [void](Do-Unqueue $Name); return @{ ok = $false; code = 3; msg = "no quiet GPU within $TimeoutMin min; left the $Name queue, nothing started"; why = "no quiet GPU within $TimeoutMin min" } }
            Start-Sleep -Seconds 2
        } catch {
            # Everything is in files and each look starts over, so a busy lock or a failed process list costs one look, not the job.
            $fails++
            Say "look failed, trying again ($fails): $($_.Exception.Message)" Yellow
            if ($fails -ge 30 -or [DateTime]::UtcNow -ge $Deadline) { return @{ ok = $false; code = 1; msg = "gave up after $fails failed looks: $($_.Exception.Message)"; why = "gave up after $fails failed looks: $($_.Exception.Message)" } }
            Start-Sleep -Seconds 5
        }
    }
}
function Status-Queue([string]$Name, $X) {
    $holder = if ($X.state -eq 'live') { [string]$X.lease.by } else { '' }
    $q = Live-Queue $Name $holder
    $plan = Plan-Queue $q (Free-At $X.lease $X.state)
    return @($plan | ForEach-Object { [pscustomobject]@{ by = $_.e.by; note = $_.e.note; est = $_.e.est; joined = $_.e.joined; start = Iso $_.start; nextCheck = $_.e.nextCheck; until = $_.e.until; job = $_.e.job; needQuiet = $_.e.needQuiet; parked = $_.e.parked; quietKey = $_.e.quietKey; prio = [int]$_.e.prio; notBefore = $_.e.notBefore } })
}
function Lease-Minutes([string]$Name) {
    $m = if ($Minutes -gt 0) { $Minutes } else { $DefaultMin[$Name] }
    return [Math]::Min($m, $MaxLeaseMin)
}
