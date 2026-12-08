# thor.ps1 module: jobs - the dispatcher, the project gate, and job stats
# Dot-sourced by thor.ps1 into its own script scope, after the config and the profile are read; not runnable alone.
# ---- the dispatcher ------------------------------------------------------------------------------------------------------
function Job-Path([string]$Id) {
    # An id is one word (runBy-MMdd-HHmmss[-n]): a path in -JobId (or the MCP's thor_job) never leaves the jobs folder.
    if ($Id -notmatch '^[A-Za-z0-9][A-Za-z0-9_.-]{0,80}$') { Fail "-JobId '$Id': not a job id (one word of letters, digits, . _ -)" }
    Join-Path $JobDir "$Id.json"
}
function Read-Job([string]$Id) {
    return Read-State (Job-Path $Id)
}
function New-JobId([string]$RunBy, [DateTime]$Now) {
    # <runBy>-MMdd-HHmmss, with a -2, -3 ... when that second already has one: an id never names two jobs. Under the lock.
    $base = "$RunBy-$($Now.ToLocalTime().ToString('MMdd-HHmmss'))"; $id = $base; $k = 2
    while (Test-Path -LiteralPath (Job-Path $id)) { $id = "$base-$k"; $k++ }
    return $id
}
function Write-Job($J) { Write-State (Job-Path $J.id) ($J | ConvertTo-Json -Depth 4); if ($null -ne $script:JobsMemo) { $script:JobsMemo.Clear() } }
function Set-Job([string]$Id, [hashtable]$Fields, [string[]]$OnlyFrom = @()) {
    # Changes fields of a job under the lease mutex; with -OnlyFrom, only while the job is in one of those states.
    With-Lock {
        $j = Read-Job $Id
        if (-not $j) { return $null }
        if ($OnlyFrom.Count -and [string]$j.state -notin $OnlyFrom) { return $null }
        foreach ($fk in $Fields.Keys) { $j | Add-Member -NotePropertyName $fk -NotePropertyValue $Fields[$fk] -Force }
        Write-Job $j; return $j
    }
}
function Drop-JobEntry([string]$Name, [string]$RunBy) {
    With-Lock { Write-Queue $Name @(Read-Queue $Name | Where-Object { $_.by -ne $RunBy }) } | Out-Null
}
function Prune-Jobs {
    # A finished job's files (json and logs) go once they are $JobKeepDays old ($env:THOR_JOB_DAYS, default 30; 0 keeps all), so the
    # folder every dispatch pass lists stays small. At most once an hour per state folder; a job still queued or running stays.
    if ($JobKeepDays -le 0 -or -not (Test-Path -LiteralPath $JobDir)) { return 0 }
    $mk = Join-Path $JobDir '.pruned'
    if ((Test-Path -LiteralPath $mk) -and (Get-Item -LiteralPath $mk).LastWriteTimeUtc -gt [DateTime]::UtcNow.AddHours(-1)) { return 0 }
    [IO.File]::WriteAllText($mk, (Now-Iso), $Utf8)
    $cut = [DateTime]::UtcNow.AddDays(-$JobKeepDays); $n = 0
    foreach ($f in @(Get-ChildItem -LiteralPath $JobDir -Filter *.json -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTimeUtc -lt $cut })) {
        try { $st = [string]([IO.File]::ReadAllText($f.FullName, $Utf8) | ConvertFrom-Json).state } catch { continue }
        if ($st -notin @('done', 'failed', 'cancelled', 'expired', 'lost', 'overrun', 'preempted')) { continue }
        foreach ($x in @('.json', '.log', '.out.log', '.err.log')) { Remove-Item -LiteralPath (Join-Path $JobDir "$($f.BaseName)$x") -Force -ErrorAction SilentlyContinue }
        $n++
    }
    if ($n) { Log-Line "prune jobs - $n finished jobs older than $JobKeepDays days" }
    return $n
}
function Roll-Log {
    # lease.log moves to lease.<yyyyMM>.log once its first line is from an earlier local month, so the file every board frame
    # tails holds one month at most. Local month: the roll lands after local midnight and today's strike count keeps its lines.
    if (-not (Test-Path -LiteralPath $LogFile)) { return $false }
    $b = New-Object byte[] 32; $fs = [IO.File]::Open($LogFile, 'Open', 'Read', 'ReadWrite'); try { $n = $fs.Read($b, 0, 32) } finally { $fs.Dispose() }
    if (($Utf8.GetString($b, 0, $n) -replace '^\uFEFF', '') -notmatch '^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ)') { return $false }
    $first = (To-Utc $Matches[1]).ToLocalTime(); $now = [DateTime]::Now
    if ($first.Year -eq $now.Year -and $first.Month -eq $now.Month) { return $false }
    return [bool](With-Lock {
        if (-not (Test-Path -LiteralPath $LogFile)) { return $false }
        $stem = "lease.$($first.ToString('yyyyMM'))"; $to = Join-Path $Dir "$stem.log"; $k = 2
        while (Test-Path -LiteralPath $to) { $to = Join-Path $Dir "$stem-$k.log"; $k++ }
        Move-Item -LiteralPath $LogFile -Destination $to -ErrorAction Stop
        # The sinks read lease.log by byte offset: the new file starts at 0.
        $pf = Join-Path $Dir 'sinks.pos'; if (Test-Path -LiteralPath $pf) { [IO.File]::WriteAllText($pf, '0') }
        Log-Line "roll log - older lines are in $(Split-Path -Leaf $to)"; return $true
    })
}
# Board-Model sets this to @{} for one pass, so the dispatcher and every gate look share one read of the jobs folder.
$script:JobsMemo = $null
function Recent-Jobs([int]$Hours = $RecentJobHours) {
    if ($null -ne $script:JobsMemo -and $script:JobsMemo.Contains($Hours)) { return $script:JobsMemo[$Hours] }
    if (-not (Test-Path -LiteralPath $JobDir)) { return @() }
    $since = (Get-Date).AddHours(-$Hours)
    $r = @(Get-ChildItem -LiteralPath $JobDir -Filter *.json -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $since } |
        Sort-Object LastWriteTime | ForEach-Object { try { [IO.File]::ReadAllText($_.FullName, $Utf8) | ConvertFrom-Json } catch {} } | Where-Object { $_ })
    if ($null -ne $script:JobsMemo) { $script:JobsMemo[$Hours] = $r }
    return $r
}
function Parse-When([string]$S) {
    # -NotBefore: +<minutes> from now, or a time (local unless it says otherwise). A bare 21:30 that has passed means tomorrow's.
    $now = [DateTime]::UtcNow
    if ($S -match '^\+(\d+(\.\d+)?)$') { $t = $now.AddMinutes([double]$Matches[1]) }
    else {
        try { $t = [DateTime]::Parse($S, [Globalization.CultureInfo]::CurrentCulture, [Globalization.DateTimeStyles]::AssumeLocal).ToUniversalTime() }
        catch { Fail "-NotBefore '$S' is not a time: give +<minutes>, or a time like 21:30 or 2026-11-19 02:00" }
        if ($S -match '^\d{1,2}:\d\d$' -and $t -le $now) { $t = $t.AddDays(1) }
    }
    if ($t -le $now) { Fail "-NotBefore $S has already passed" }
    if ($t -gt $now.AddDays(7)) { Fail '-NotBefore is at most 7 days out' }
    return $t
}
function Do-Submit {
    if ($Priority -lt 0 -or $Priority -gt 9) { Fail '-Priority is 0 to 9 (higher goes first)' }
    $nb = if ($NotBefore) { Parse-When $NotBefore } else { $null }
    $exePath = $Exe
    if (-not (Test-Path -LiteralPath $exePath -PathType Leaf)) {
        $gc = Get-Command $Exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $gc) { Fail "-Exe '$Exe' not found" }
        $exePath = $gc.Source
    } else { $exePath = (Resolve-Path -LiteralPath $exePath).Path }
    $cwd = if ($WorkDir) { if (-not (Test-Path -LiteralPath $WorkDir -PathType Container)) { Fail "-WorkDir '$WorkDir' not found" }; (Resolve-Path -LiteralPath $WorkDir).Path } else { (Get-Location).ProviderPath }
    $tmo = if ($script:BoundKeys -contains 'TimeoutMin') { [double]$TimeoutMin } else { [double]$JobWaitMin }
    $est = Est-Minutes $Lease
    New-Item -ItemType Directory -Force $JobDir | Out-Null
    # Reading a day of job files is slow, so it happens before the lock. A job submitted meanwhile is in the queue or holds a lease, and both are read under it.
    # A job preempted in the last few minutes counts too: its name comes back to it when the cop queues it again.
    $liveJobs = @(Recent-Jobs 24 | Where-Object { [string]$_.state -in @('queued', 'starting', 'running') -or ([string]$_.state -eq 'preempted' -and $_.ended -and (To-Utc $_.ended) -gt [DateTime]::UtcNow.AddMinutes(-5)) } | ForEach-Object { [string]$_.runBy })
    $res = With-Lock {
        $now = [DateTime]::UtcNow
        $cur = Read-Lease $Lease; $state = Lease-State $cur
        $holder = if ($state -eq 'live') { [string]$cur.by } else { '' }
        $q = Live-Queue $Lease $holder -Log
        # The job's own name on the lease (<by>.j<n>): unique among waiters, holders and live jobs, so one session can queue several.
        # Every lease's queue counts, not just this one's: a job queued a day ahead on another lease is in no recent job file.
        $used = @{}; if ($holder) { $used[$holder] = 1 }
        foreach ($nm in $Names) {
            $l2 = Read-Lease $nm; if ($l2) { $used[[string]$l2.by] = 1 }
            foreach ($e in @(Read-Queue $nm)) { $used[[string]$e.by] = 1 }
        }
        foreach ($rb in $liveJobs) { $used[$rb] = 1 }
        $jn = 1; while ($used.ContainsKey("$By.j$jn")) { $jn++ }
        $runBy = "$By.j$jn"
        $id = New-JobId $runBy $now
        $job = [pscustomobject][ordered]@{
            id = $id; by = $By; runBy = $runBy; lease = $Lease; note = $For; est = $est
            exe = $exePath; args = $ArgList; cwd = $cwd; noQuiet = [bool]$NoQuiet; noGate = [bool]$NoGate; timeoutMin = $tmo
            allowEditor = [bool]$AllowEditor; allowBuild = [bool]$AllowBuild; maxVramGB = $MaxVramGB; maxUtil = $MaxUtil; settleSec = $SettleSec
            prio = $Priority; preemptible = [bool]$Preemptible; notBefore = $(if ($nb) { Iso $nb } else { $null })
            # The runner starts through WMI with a fresh environment: what the submitter's session said about the box goes with the job.
            gameExe = $GameExe; scratchDir = [string]$ScratchDir; agentMarkers = [string]$env:THOR_AGENT_MARKERS; mutex = $script:MutexBase
            state = 'queued'; why = ''; submitted = Iso $now; started = $null; took = $null; ended = $null; exit = $null; runPid = $null; childPid = $null
            log = (Join-Path $JobDir "$id.log"); out = (Join-Path $JobDir "$id.out.log"); err = (Join-Path $JobDir "$id.err.log")
        }
        Write-Job $job
        # Its queue place never needs a check-back: the dispatcher starts it. It drops out only after -TimeoutMin of waiting.
        $from = if ($nb) { $nb } else { $now }
        $me = [pscustomobject][ordered]@{ by = $runBy; note = $For; est = $est; joined = IsoFine $now; nextCheck = Iso $from.AddMinutes($tmo); until = Iso $from.AddMinutes($tmo); pid = $null; pidStart = $null; job = $id; needQuiet = -not [bool]$NoQuiet; parked = ''; quietKey = (Quiet-Key); prio = $Priority; notBefore = $(if ($nb) { Iso $nb } else { $null }) }
        $list = Sort-Queue (@($q) + @($me))
        Write-Queue $Lease $list
        $plan = Plan-Queue $list (Free-At $cur $state)
        $pos = 1; for ($k = 0; $k -lt $list.Count; $k++) { if ($list[$k].by -eq $runBy) { $pos = $k + 1 } }; $start = $plan[$pos - 1].start
        Log-Line "submit $Lease $runBy #$pos est $est min, expects $(Iso $start) job $id$(if ($Priority) { " priority $Priority" })$(if ($Preemptible) { ' preemptible' })$(if ($nb) { " not before $(Iso $nb)" })$(if ($For) { " for: $For" })"
        return @{ id = $id; runBy = $runBy; pos = $pos; total = $list.Count; start = $start; holder = $holder }
    }
    [void](Dispatch-Pass)
    $j = Read-Job $res.id
    # The estimate check: jobs like this one have a history, and an estimate far under it is everyone else's wait time.
    $hint = ''
    try {
        $like = @(Job-Stats 30 | Where-Object { $_.key -eq (Job-Kind $j) }) | Select-Object -First 1
        if ($like -and $like.n -ge 3 -and $like.actual -ge 1.25 * $est -and ($like.actual - $est) -ge 2) {
            $hint = "the last $($like.n) jobs like this ran a median of $($like.actual) min and you said $est. Your estimate is everyone's wait and sets its cap: once it runs, renew $Lease -By $($res.runBy) -EstMin <true minutes> (that keeps its place; a cancel and resubmit loses it)"
        }
    } catch {}
    if ($Json) { if ($hint) { $j | Add-Member -NotePropertyName estimateHint -NotePropertyValue $hint -Force }; $j | ConvertTo-Json -Depth 4; exit 0 }
    if ($j.state -eq 'queued') {
        $ahead = if ($res.holder) { "held by $($res.holder)" } elseif ($nb) { 'free' } else { 'free, but behind the queue' }
        $held = if ($nb) { "held back until $(Local-Hm $nb), then " } else { '' }
        Say "job $($res.id) queued: $Lease #$($res.pos) of $($res.total) ($ahead); $($held)expected start about $(Local-Hm $res.start) (in $(Mins $res.start) min). It starts itself; no check-back needed." Green
        if ($nb) { Say 'a dispatch pass starts it once its time comes: keep the cop (or a watch window) running' }
    } else { Say "job $($res.id): $Lease was free; $($j.state) now" Green }
    if ($Lease -eq $CardLease) {
        $capT = $(if ($j.state -eq 'queued') { $res.start } else { [DateTime]::UtcNow }).AddMinutes((Cap-Span $est))
        Say "its cap falls about $(Local-Hm $capT), $(Cap-Span $est) min after it starts (2 x est + $CapPadMin). Past that with someone waiting, the cop stops it$(if ($LaneBreakOn) { " and cancels its lane's queued jobs" }); renew gpu -By $($res.runBy) -EstMin <n> moves it."
    }
    if ($Lease -eq $CardLease -and $script:BoundKeys -notcontains 'NoQuiet' -and $NoQuiet) { Say 'it does not wait for a quiet GPU; timed work (fps, load, frame cost) must add -Quiet' }
    if ($Preemptible) { Say "it is preemptible: a job of priority above $Priority, first in the $Lease queue, makes the cop stop it and queue it again" }
    if ($hint) { Say "estimate check: $hint." Yellow }
    Say "follow it: thor.ps1 job -JobId $($res.id)   (-Json for scripts, -Cancel to stop it; output in $($j.out))"
    exit 0
}
# ---- project gate (header: Project gate; the profile's gate says what is what) ------------------------------------------
function Gate-On { return [bool]$Traits.gate }
function Gate-Kind([string]$T, [switch]$Py) {
    foreach ($c in @($Traits.gate.classes)) {
        if ($T -match [string]$c.match) { if ($Py -and $c.notInPy) { return '' }; return [string]$c.class }
    }
    return ''
}
function Gate-Project([string]$T) {
    if (-not $T) { return '' }
    foreach ($p in @($Traits.gate.project)) { $m = [regex]::Match($T, [string]$p); if ($m.Success -and $m.Groups[1].Value) { return $m.Groups[1].Value.ToUpperInvariant() } }
    return ''
}
function Gate-Path([string]$T, [string]$Proj) {
    # The project file's full path, when the text gives one whose file is that project: two copies of one project in different
    # folders don't share a dll or assets. Lower case, one kind of slash.
    if (-not $T -or -not $Proj) { return '' }
    foreach ($p in @($Traits.gate.path)) {
        foreach ($m in [regex]::Matches($T, [string]$p)) {
            $v = ($m.Groups[1].Value.Trim().Trim('"') -replace '/', '\' -replace '\\+', '\').ToLowerInvariant()
            if ([IO.Path]::GetFileNameWithoutExtension($v).ToUpperInvariant() -eq $Proj) { return $v }
        }
    }
    return ''
}
function Same-Project($A, $B) {
    # One name is one project unless both sides name its file, and the files differ.
    if ($A.unnamed -or $B.unnamed) { return $true }
    if ($A.proj -ne $B.proj) { return $false }
    return (-not $A.path -or -not $B.path -or $A.path -eq $B.path)
}
function Gate-Class([string]$GExe, [string]$GArgs, [string]$GLease) {
    $t = "$GExe $GArgs"
    $m = [regex]::Match($GArgs, '(?i)-ArgListB64\s+"?([A-Za-z0-9+/=]+)')
    if ($m.Success) { try { $t += ' ' + [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($m.Groups[1].Value)) } catch {} }
    $m = [regex]::Match($GArgs, '(?i)-(EncodedCommand|enc|ec)\s+"?([A-Za-z0-9+/=]+)')
    if ($m.Success) { try { $t += ' ' + [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($m.Groups[2].Value)) } catch {} }
    $cls = Gate-Kind $t
    $proj = Gate-Project $t
    $path = Gate-Path $t $proj
    if (-not $cls -or -not $proj) {
        # A wrapper (-Exe x.cmd, -File x.ps1, cmd /c x.bat, python x.py) hides what it runs: read the script it is, or names.
        $wrappers = @()
        if ($GExe -match '(?i)\.(ps1|bat|cmd|py)$') { $wrappers += $GExe }
        $m = [regex]::Match($GArgs, '(?i)"?([A-Za-z]:[\\/][^"]+?\.(ps1|bat|cmd|py))"?(\s|$)')
        if ($m.Success -and -not ($Traits.gate.noScan -and $GExe -match [string]$Traits.gate.noScan)) { $wrappers += $m.Groups[1].Value }
        foreach ($wp in $wrappers) {
            if (-not (Test-Path -LiteralPath $wp -PathType Leaf)) { continue }
            try {
                $body = (Get-Content -LiteralPath $wp -TotalCount 200 -ErrorAction Stop) -join ' '
                if (-not $cls) { $cls = Gate-Kind $body -Py:($wp -match '(?i)\.py$') }
                if (-not $proj) { $proj = Gate-Project $body }
                if ($proj -and -not $path) { $path = Gate-Path $body $proj }
            } catch {}
        }
    }
    # A class but no project: it could be any of them. The lease alone isn't that sign (Blender runs on the build lease).
    $unnamed = [bool]$cls -and -not $proj
    if (-not $cls -and $Traits.gate.leaseClass -and $Traits.gate.leaseClass[$GLease]) { $cls = [string]$Traits.gate.leaseClass[$GLease] }
    return @{ cls = $cls; proj = $proj; path = $path; unnamed = $unnamed }
}
function Gate-Running([string]$Exclude = '') {
    # What runs now, by project: the box's processes of a gated kind, plus jobs already starting or running. A starting job
    # still waiting for a quiet GPU counts: it was dispatched and starts the moment the GPU settles. -Exclude leaves out one job
    # (the runner's own second look).
    $out = New-Object Collections.Generic.List[object]
    foreach ($p in $(if ($null -ne $script:GateProcs) { $script:GateProcs } else { Get-Procs })) {
        $c = [string]$Traits.gate.running[[string]$p.kind]
        if (-not $c -or ($BuildKinds -contains [string]$p.kind -and -not $p.cpp)) { continue }
        $pj = Gate-Project ([string]$p.full)
        if ($pj) { $out.Add([pscustomobject]@{ cls = $c; proj = $pj; path = (Gate-Path ([string]$p.full) $pj); unnamed = $false; what = "$($p.name) pid $($p.pid)" }) }
    }
    foreach ($oj in (Recent-Jobs $RecentJobHours)) {
        if ([string]$oj.state -notin @('starting', 'running')) { continue }
        if ($Exclude -and [string]$oj.id -eq $Exclude) { continue }
        $g = Gate-Class ([string]$oj.exe) ([string]$oj.args) ([string]$oj.lease)
        if ($g.cls -and ($g.proj -or $g.unnamed)) { $out.Add([pscustomobject]@{ cls = $g.cls; proj = $g.proj; path = $g.path; unnamed = $g.unnamed; what = "job $($oj.runBy)" }) }
    }
    return , $out
}
function Gate-Reason($J) {
    # Why a queued job must wait, or '' when it may go.
    if (-not (Gate-On) -or $J.noGate) { return '' }
    $g = Gate-Class ([string]$J.exe) ([string]$J.args) ([string]$J.lease)
    if (-not $g.cls -or -not ($g.proj -or $g.unnamed)) { return '' }
    $clash = @($Traits.gate.clash[$g.cls])
    if (-not $clash.Count) { return '' }
    if ($null -eq $script:GateRun) { $script:GateRun = Gate-Running }
    $hit = @($script:GateRun | Where-Object { (Same-Project $g $_) -and $clash -contains $_.cls })
    if (-not $hit.Count) { return '' }
    $who = @($hit | ForEach-Object { "$($_.cls) ($($_.what))" } | Select-Object -Unique) -join ', '
    $why = "$(if ($g.unnamed) { 'no project named:' } else { $g.proj }) $($g.cls) clashes with $who"
    if ($g.unnamed -or @($hit | Where-Object { $_.unnamed }).Count) { $why += '; a job that names no project counts as every project (name its .uproject in the job or its script, or submit -NoGate)' }
    return $why
}
function Gate-Look($J, [string]$Name) {
    # Gate-Reason that can't fail silently. A first error holds the job one pass and is logged; an error on a later look lets
    # it through, logged once, so a broken check costs one pass and never strands the queue. Returns @{ why; err } where err
    # is the job's new gateErr ('' clears it on a good look; 'let through' stays, so the job is not held again), for the caller to save.
    try { $w = [string](Gate-Reason $J); return @{ why = $w; err = '' } }
    catch { return (Gate-Failed $J $Name $_) }
}
function Gate-Failed($J, [string]$Name, $E) {
    # Gate-Look's answer to a check that threw (see there).
    $msg = Short ([string]$E.Exception.Message) 120
    if ([string]$J.gateErr -eq 'let through') { return @{ why = ''; err = 'let through' } }
    if ([string]$J.gateErr) {
        Log-Line "gate-error $Name $($J.runBy) job $($J.id) the gate check failed again, letting it through: $msg"
        return @{ why = ''; err = 'let through' }
    }
    Log-Line "gate-error $Name $($J.runBy) job $($J.id) the gate check failed, holding it one pass: $msg"
    return @{ why = "the gate check failed ($msg); holding one pass"; err = $msg }
}
function Gate-Recheck([string]$Id) {
    # The runner's second look, after its quiet wait and before its take: what started on the box meanwhile may clash.
    if (-not (Gate-On) -or -not $Id) { return '' }
    $j = Read-Job $Id
    if (-not $j) { return '' }
    try {
        # A process list or job file that can't be read is the gate check failing too: held one pass, then let through.
        $script:GateProcs = $null
        $r = try { $script:GateRun = Gate-Running $Id; Gate-Look $j ([string]$j.lease) } catch { Gate-Failed $j ([string]$j.lease) $_ }
        if ([string]$j.gateErr -ne $r.err) { [void](Set-Job $Id @{ gateErr = $r.err }) }
        return $r.why
    } finally { $script:GateRun = $null }
}
function Gate-Hold([string]$Name, $E) {
    # Under the lease mutex: true while a same-project clash runs. Parks or unparks the job's queue entry and says why once per change.
    $j = Read-Job ([string]$E.job)
    if (-not $j) { return $false }
    if ([string]$j.state -ne 'queued') { return $false }   # a runner parked on the gate after its quiet wait looks for itself (Gate-Recheck)
    $r = Gate-Look $j $Name; $why = $r.why
    if ([string]$j.gateErr -ne $r.err) { $j | Add-Member -NotePropertyName gateErr -NotePropertyValue $r.err -Force; Write-Job $j }
    if ([string]$j.gate -ne $why) {
        $j | Add-Member -NotePropertyName gate -NotePropertyValue $why -Force; Write-Job $j
        if ($why) { Log-Line "gate $Name $($j.runBy) job $($j.id) waits: $why" } else { Log-Line "gate $Name $($j.runBy) job $($j.id) clear" }
    }
    $mark = if ($why) { 'gate' } else { '' }
    if ([string]$E.parked -ne $mark) {
        $E | Add-Member -NotePropertyName parked -NotePropertyValue $mark -Force
        $all = @(Read-Queue $Name)
        foreach ($x in $all) { if ($x.by -eq $E.by) { $x | Add-Member -NotePropertyName parked -NotePropertyValue $mark -Force } }
        Write-Queue $Name $all
    }
    return [bool]$why
}
function Job-CapAt($J) { return (To-Utc $J.started).AddMinutes((Cap-Span ([double]$J.est))) }
function Dispatch-Pass {
    # Starts a lease's first ready waiter when it is a submitted job and nobody holds the lease (free, kept for that job). Safe to
    # call from any process: queued -> starting flips under the lease mutex, so a job starts once. Also settles jobs whose runner
    # died and queued jobs that fell out of the queue. The runner is `run -JobId` (waits for a quiet GPU, takes the lease tied to
    # itself, starts the command, releases, records the exit code).
    try { [void](Roll-Log) } catch { Cop-Err 'roll' $_ }
    if (-not (Test-Path -LiteralPath $JobDir)) { return @() }
    try { [void](Prune-Jobs) } catch { Cop-Err 'prune' $_ }
    $begun = @()
    $script:GateRun = $null; $script:GateProcs = $null
    # The gate needs the process list, which takes seconds on a busy box, so it is read before the lock (a pass's view is seconds old anyway).
    if ((Gate-On) -and @($Names | ForEach-Object { Read-Queue $_ } | Where-Object { $_.job }).Count) { try { $script:GateProcs = @(Get-Procs) } catch { $script:GateProcs = @() } }
    foreach ($nm in $Names) {
        $go = With-Lock {
            $cur = Read-Lease $nm
            if ((Lease-State $cur) -eq 'live') { return $null }
            $q = Live-Queue $nm ''
            # A job the gate held gets another look every pass; then the first ready waiter goes, unless the gate holds it too.
            if (Gate-On) { foreach ($e in @($q | Where-Object { $_.parked -eq 'gate' })) { [void](Gate-Hold $nm $e) } }
            while ($true) {
                $first = Queue-First $q
                if (-not $first -or -not $first.job) { return $null }
                $j = Read-Job ([string]$first.job)
                if (-not $j -or [string]$j.state -ne 'queued' -or [string]$j.lease -ne $nm -or [string]$j.runBy -ne [string]$first.by) { return $null }
                if (-not (Gate-On) -or -not (Gate-Hold $nm $first)) { break }
            }
            # A job file written by an older copy has none of what the submitter's session said about the box: the dispatcher's own goes with it.
            foreach ($kv in @(@('mutex', $script:MutexBase), @('gameExe', $GameExe), @('scratchDir', [string]$ScratchDir), @('agentMarkers', [string]$env:THOR_AGENT_MARKERS))) {
                if ($null -eq $j.PSObject.Properties[$kv[0]]) { $j | Add-Member -NotePropertyName $kv[0] -NotePropertyValue $kv[1] -Force }
            }
            $j.state = 'starting'; $j.started = Now-Iso; Write-Job $j
            Log-Line "dispatch $nm $($j.runBy) job $($j.id)$(if ($nm -eq $CardLease) { " cap ~$(Iso (Job-CapAt $j))" })$(if ($j.note) { " for: $($j.note)" })"
            return $j
        }
        if (-not $go) { continue }
        $host1 = (Get-Process -Id $PID).Path
        if ($host1 -notmatch '(?i)pwsh\.exe$|powershell\.exe$') { $host1 = (Get-Command pwsh -ErrorAction SilentlyContinue).Source }
        if (-not $host1) { $wp = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'; if (Test-Path -LiteralPath $wp) { $host1 = $wp } }
        # Detached through WMI under a headless console: no window, and no inherited pipes, so a `submit` that starts a job at
        # once returns at once (a plain child would hold the caller's output pipe open until the job ended).
        $pf = if ($ProfileArg) { ' -ProfilePath ' + (Quote-Arg $ProfileArg) } else { '' }
        $cl = "$(Quote-Arg (Join-Path $env:SystemRoot 'System32\conhost.exe')) --headless $(Quote-Arg $host1) -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $(Quote-Arg $script:ThorPath) run $nm -By $($go.runBy) -JobId $($go.id) -Dir $(Quote-Arg $Dir)$pf"
        $ca = @{ CommandLine = $cl }
        if ($go.cwd -and (Test-Path -LiteralPath $go.cwd)) { $ca.CurrentDirectory = [string]$go.cwd }
        try {
            if (-not $host1) { throw 'no PowerShell host to run it (pwsh is not on PATH and Windows PowerShell is missing)' }
            $cr = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments $ca -ErrorAction Stop
            if ($cr.ReturnValue -ne 0) { throw "Win32_Process.Create returned $($cr.ReturnValue)" }
            [void](Set-Job $go.id @{ runPid = [int]$cr.ProcessId; runPidStart = Pid-Stamp ([int]$cr.ProcessId) }); $begun += $go
            $script:GateRun = $null   # a starting job now: the next lease's candidate must see it
        }
        catch {
            [void](Set-Job $go.id @{ state = 'failed'; ended = Now-Iso; why = "the runner did not start: $($_.Exception.Message)" })
            Drop-JobEntry $nm $go.runBy; Log-Line "job-failed $nm $($go.runBy) job $($go.id) (the runner did not start)"
        }
    }
    foreach ($j in (Recent-Jobs $RecentJobHours)) {
        $st = [string]$j.state
        if ($st -in @('starting', 'running')) {
            $age = if ($j.started) { ([DateTime]::UtcNow - (To-Utc $j.started)).TotalSeconds } else { 999 }
            # Alive = the same process: after a restart the runner's pid can belong to anything.
            $alive = $j.runPid -and (Pid-Is ([int]$j.runPid) ([string]$j.runPidStart) $j.started)
            if (-not $alive -and $age -gt 30) {
                if (Set-Job $j.id @{ state = 'lost'; ended = Now-Iso; why = 'its runner exited without reporting (killed, or the box restarted)' } @('starting', 'running')) {
                    Drop-JobEntry $j.lease $j.runBy; Log-Line "job-lost $($j.lease) $($j.runBy) job $($j.id)"
                }
            }
        } elseif ($st -eq 'queued') {
            $inq = @(Live-Queue ([string]$j.lease) '' | Where-Object { $_.job -eq $j.id }).Count
            $age = ([DateTime]::UtcNow - (To-Utc $j.submitted)).TotalSeconds
            if (-not $inq -and $age -gt 30) {
                if (Set-Job $j.id @{ state = 'expired'; ended = Now-Iso; why = "left the queue without starting (waited past $($j.timeoutMin) min, or unqueued)" } @('queued')) {
                    Log-Line "job-expired $($j.lease) $($j.runBy) job $($j.id)"
                }
            }
        }
    }
    return , $begun
}
function Stop-Tree([int]$Root) {
    # Kills a process and every descendant, deepest first. A child whose parent was reused (younger parent) is not followed.
    $all = @(Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, CreationDate -ErrorAction SilentlyContinue)
    $kids = @{}; $born = @{}
    foreach ($p in $all) { $born[[int]$p.ProcessId] = $p.CreationDate; $k = [int]$p.ParentProcessId; if (-not $kids.ContainsKey($k)) { $kids[$k] = New-Object Collections.Generic.List[int] }; $kids[$k].Add([int]$p.ProcessId) }
    # A root that is gone has no tree of its own: whatever still names its pid as parent is some other process's orphan.
    if (-not $born[$Root]) { return }
    $order = New-Object Collections.Generic.List[int]; $stack = New-Object Collections.Generic.Stack[int]; $stack.Push($Root)
    while ($stack.Count) {
        $cur = $stack.Pop(); $order.Add($cur)
        foreach ($c in @($kids[$cur])) { if ($c -and $c -ne $cur -and (-not $born[$cur] -or $born[$c] -ge $born[$cur])) { $stack.Push($c) } }
    }
    for ($i = $order.Count - 1; $i -ge 0; $i--) { Stop-Process -Id $order[$i] -Force -ErrorAction SilentlyContinue }
}
function Stop-JobTree($Jb) {
    # Stops a running job: the command's whole tree first (a cmd /c or a launcher leaves children that keep running and hold the
    # output logs open), so the runner releases the lease itself; then the runner, if it is still there.
    # Only the job's own processes: a pid is checked against its start stamp (or, in an older file, the job's dispatch time).
    if ($Jb.childPid -and (Pid-Is ([int]$Jb.childPid) ([string]$Jb.childPidStart) $Jb.started)) { Stop-Tree ([int]$Jb.childPid) }
    # Up to 3 s for the runner to see its command gone, report and exit; done as soon as it has.
    $t0 = [DateTime]::UtcNow
    while (([DateTime]::UtcNow - $t0).TotalSeconds -lt 3 -and $Jb.runPid -and (Pid-Is ([int]$Jb.runPid) ([string]$Jb.runPidStart) $Jb.started)) { Start-Sleep -Milliseconds 250 }
    if ($Jb.runPid -and (Pid-Is ([int]$Jb.runPid) ([string]$Jb.runPidStart) $Jb.started)) {
        # runPid is the headless console; its runner is the pwsh under it.
        $rs = (Get-Process -Id ([int]$Jb.runPid) -ErrorAction SilentlyContinue).StartTime
        foreach ($rc in @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$([int]$Jb.runPid)" -ErrorAction SilentlyContinue)) {
            if ($rs -and $rc.CreationDate -and $rc.CreationDate -lt $rs) { continue }   # older than its "parent": not the runner's
            Stop-Process -Id $rc.ProcessId -Force -ErrorAction SilentlyContinue
        }
        Stop-Process -Id ([int]$Jb.runPid) -Force -ErrorAction SilentlyContinue
    }
}
function Job-Line($J) {
    $t = { param($v) if ($v) { Local-Hm $v } else { '--:--' } }
    $ex = if ($null -ne $J.exit) { " exit $($J.exit)" } else { '' }
    $wt = if ([string]$J.state -eq 'starting' -and $J.waiting) { "  [waits: $(Short ([string]$J.waiting) 70)]" } elseif ([string]$J.state -eq 'queued' -and $J.gate) { "  [gate: $(Short ([string]$J.gate) 70)]" } else { '' }
    return ('{0,-26} {1,-9} {2,-6} sub {3}  start {4}  end {5}{6}  {7}{8}' -f $J.id, $J.state, $J.lease, (& $t $J.submitted), (& $t $J.started), (& $t $J.ended), $ex, (Short ([string]$J.note) 60), $wt)
}
# ---- stats ---------------------------------------------------------------------------------------------------------------
function Job-Kind($J) {
    # What "a job like this one" means: the same lease, the same program and the same note with its numbers flattened, so run 3
    # and run 12 are one kind. With no note its arguments stand in.
    $leaf = [string]$J.exe; try { $leaf = [IO.Path]::GetFileName($leaf) } catch {}
    $what = if ([string]$J.note) { [string]$J.note } else { [string]$J.args }
    return ("$($J.lease)|$leaf|$(Short ($what -replace '\d+', '#') 80)").ToLower()
}
function Job-Ran($J) {
    # Minutes its command ran, or $null if it never ran or was cancelled. Counted from the take (took), so a wait for quiet isn't
    # billed to it; a job file from before that field has only its dispatch time.
    if (-not $J.ended -or [string]$J.state -notin @('done', 'failed', 'overrun')) { return $null }
    if ([string]$J.state -eq 'failed' -and $null -eq $J.exit) { return $null }
    $from = if ($J.took) { $J.took } else { $J.started }
    if (-not $from) { return $null }
    return [Math]::Max(0.0, ((To-Utc $J.ended) - (To-Utc $from)).TotalMinutes)
}
function Median($V) {
    $s = @($V | Sort-Object); $c = $s.Count
    if (-not $c) { return $null }
    if ($c % 2) { return [double]$s[[int](($c - 1) / 2)] }
    return ([double]$s[[int]($c / 2) - 1] + [double]$s[[int]($c / 2)]) / 2
}
function Job-Stats([double]$SinceDays, [string]$Root = '') {
    # One row per kind of job that ran in the window: what its estimates said against what it took. Worst ratio first.
    $acc = @()
    $jobs = @(Recent-Jobs ([int][Math]::Ceiling($SinceDays * 24)) | Where-Object { -not $Root -or (Lane-Root ([string]$_.by)) -eq $Root })
    foreach ($g in @($jobs | Group-Object { Job-Kind $_ })) {
        $ran = @($g.Group | ForEach-Object {
                $m = Job-Ran $_
                if ($null -ne $m) { [pscustomobject]@{ min = $m; est = [double]$_.est; state = [string]$_.state; wait = $(if ($_.took) { ((To-Utc $_.took) - (To-Utc $_.submitted)).TotalMinutes }) } }
            })
        if (-not $ran.Count) { continue }
        $k = [string]$g.Name -split '\|', 3
        $est = Median @($ran | ForEach-Object { $_.est }); $act = Median @($ran | ForEach-Object { $_.min })
        $waits = @($ran | Where-Object { $null -ne $_.wait } | ForEach-Object { $_.wait })
        $acc += [pscustomobject][ordered]@{
            key = [string]$g.Name; lease = $k[0]; what = "$($k[1]) $($k[2])".Trim(); n = $ran.Count
            est = [Math]::Round($est, 1); actual = [Math]::Round($act, 1); ratio = $(if ($est -gt 0) { [Math]::Round($act / $est, 2) } else { 0 })
            late = @($ran | Where-Object { $_.min -gt $_.est }).Count; overrun = @($ran | Where-Object { $_.state -eq 'overrun' }).Count
            wait = $(if ($waits.Count) { [Math]::Round((Median $waits), 1) })
        }
    }
    return @($acc | Sort-Object -Property @{ Expression = { [double]$_.ratio }; Descending = $true }, @{ Expression = { $_.n }; Descending = $true })
}
