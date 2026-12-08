# thor.ps1 module: cop - the box (GPU and processes), the reaper, cap, preempt, alarm, coverage, the cop, and sinks
# Dot-sourced by thor.ps1 into its own script scope, after the config and the profile are read; not runnable alone.
# ---- the box ------------------------------------------------------------------------------------------------------------
function Read-Fixture {
    if (-not $script:FixtureData) { $script:FixtureData = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $Fixture).Path, $Utf8) | ConvertFrom-Json }
    return $script:FixtureData
}
function Get-GpuSample {
    if ($Fixture) { $g = (Read-Fixture).gpu; if (-not $g) { return $null }; return [pscustomobject]@{ usedMB = [int]$g.usedMB; totalMB = [int]$g.totalMB; util = [int]$g.util } }
    $smi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
    if (-not $smi) { return $null }
    $line = & $smi.Source --query-gpu=memory.used,memory.total,utilization.gpu --format=csv,noheader,nounits | Select-Object -First 1
    $f = @($line -split ',' | ForEach-Object { $_.Trim() })
    if ($f.Count -lt 3) { return $null }
    # A field the card can't report reads [N/A]: that is no reading, not a throw that takes the whole pass down.
    $used = $f[0] -as [int]; $total = $f[1] -as [int]; $util = $f[2] -as [int]
    if ($null -eq $used -or $null -eq $total -or $null -eq $util) { return $null }
    [pscustomobject]@{ usedMB = $used; totalMB = $total; util = $util }
}
function Get-Gpu([int]$Samples = 3) {
    $s = @()
    for ($i = 0; $i -lt $Samples; $i++) {
        $g = Get-GpuSample
        if (-not $g) { return $null }
        $s += $g
        if ($i -lt $Samples - 1 -and -not $Fixture) { Start-Sleep -Milliseconds 700 }
    }
    # The lower middle of the sorted samples: with two samples that is the lower one.
    $u = @($s | ForEach-Object { $_.util } | Sort-Object)
    [pscustomobject]@{
        usedMB = ($s | Measure-Object usedMB -Maximum).Maximum
        totalMB = $s[0].totalMB
        util = $u[[int][Math]::Floor(($u.Count - 1) / 2)]
    }
}
function Short-Cmd([string]$Name, [string]$Cmd) {
    $c = $Cmd -replace '^\s*("[^"]+"|\S+)\s*', ''
    $c = $c -replace '-ini:Engine:\[/Script/PythonScriptPlugin\.PythonScriptPluginSettings\]:bRemoteExecution=False', '-NoRemote'
    $c = ($c -replace '\s+', ' ').Trim()
    if ($c.Length -gt 110) { $c = $c.Substring(0, 107) + '...' }
    return $c
}
$script:ProbeSeen = @{}
function Probe-Idle([string]$Kind) {
    # For a kind with an idleProbe in the profile (a daemon that is up with nothing loaded): true only when its status url answers
    # in time and the answer matches. No answer, a slow one or an error counts as busy. One ask per kind every 2 s.
    if (-not $Kind) { return $false }
    $kt = $Traits.kinds[$Kind]; if (-not $kt -or -not $kt.idleProbe) { return $false }
    $pr = $kt.idleProbe; $c = $script:ProbeSeen[$Kind]
    if ($c -and ([DateTime]::UtcNow - $c.at).TotalSeconds -lt 2) { return $c.idle }
    $idle = $false; $ms = if ($pr.timeoutMs) { [Math]::Min(5000, [Math]::Max(100, [int]$pr.timeoutMs)) } else { 1000 }
    try {
        $rq = [Net.WebRequest]::Create([string]$pr.url); $rq.Timeout = $ms; $rq.ReadWriteTimeout = $ms; $rq.Proxy = $null
        $rs = $rq.GetResponse()
        try { $body = (New-Object IO.StreamReader($rs.GetResponseStream())).ReadToEnd() } finally { $rs.Close() }
        $idle = [bool]($body -match [string]$pr.idle)
    } catch {}
    $script:ProbeSeen[$Kind] = @{ at = [DateTime]::UtcNow; idle = $idle }
    return $idle
}
function Match-Kind([string]$Leaf, [string]$Full) {
    # The profile's first rule that fits an exe name and its whole command line: @{ kind; cpp }, kind $null when none does.
    # The one copy: the cop (Get-Procs), check and free must never disagree about what a process is.
    foreach ($r in $Traits.rules) {
        if (-not $r.name -or $Leaf -notmatch $r.name) { continue }
        if ($r.cmd -and $Full -notmatch $r.cmd) { continue }
        return @{ kind = [string]$r.kind; cpp = [bool]$r.cpp }
    }
    return @{ kind = $null; cpp = $false }
}
function Get-Procs {
    if ($Fixture) {
        # Demo/test replay: processes from the fixture, start times relative to now (agoSec).
        $fx = Read-Fixture
        $all = @($fx.procs | Where-Object { $_ } | ForEach-Object { [pscustomobject]@{ ProcessId = [int]$_.pid; ParentProcessId = [int]$_.ppid; Name = [string]$_.name
                    CommandLine = [string]$_.cmd; CreationDate = (Get-Date).AddSeconds(-[double]$_.agoSec); CpuSec = $(if ($null -ne $_.cpuSec) { [double]$_.cpuSec } else { $null }) } })
    } else { $all = Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, Name, CommandLine, CreationDate }
    $script:ParentOf = @{}; $script:Info = @{}
    foreach ($p in $all) {
        $script:ParentOf[[int]$p.ProcessId] = [int]$p.ParentProcessId
        $script:Info[[int]$p.ProcessId] = @{ name = [string]$p.Name; cmd = [string]$p.CommandLine; parent = [int]$p.ParentProcessId
            started = $(if ($p.CreationDate) { ([DateTime]$p.CreationDate).ToUniversalTime() } else { [DateTime]::MinValue })
            cpu = $(if ($Fixture -and $p.PSObject.Properties['CpuSec']) { $p.CpuSec } else { $null }) }
    }
    $out = foreach ($p in $all) {
        $n = [string]$p.Name; $c = [string]$p.CommandLine; $km = Match-Kind $n $c; $k = $km.kind; $cpp = $km.cpp
        if ($k) { [pscustomobject]@{ kind = $k; cpp = $cpp; idle = (Probe-Idle $k); pid = [int]$p.ProcessId; name = $n; cmd = (Short-Cmd $n $c); full = $c; started = $(if ($p.CreationDate) { ([DateTime]$p.CreationDate).ToUniversalTime() } else { [DateTime]::UtcNow }) } }
    }
    return @($out)
}
function Get-Leases {
    $h = [ordered]@{}
    foreach ($n in $Names) { $l = Read-Lease $n; $h[$n] = [pscustomobject]@{ lease = $l; state = (Lease-State $l) } }
    return $h
}
function Quiet-Items($Gpu, $Procs, $Leases, [int[]]$SkipPids = @(), [string]$Lease = '') {
    # What keeps the GPU from being quiet, one object a reason: text (the line quiet gives), source (lease, reading, vram, util
    # or process), and for a process its kind, pid and free (a lease-free kind: timed work waits for it, other work need not).
    # With -Lease naming a lease other than the card, only the work of the other leases counts (an open editor, a build, a
    # commandlet): a build job waits for the editor, not for image generation, a local LLM or the card's load.
    $r = New-Object Collections.Generic.List[object]
    $item = { param($Text, $Source, $Kind = $null, $ProcId = $null, $Free = $false)
        $r.Add([pscustomobject][ordered]@{ text = [string]$Text; source = $Source; kind = $Kind; pid = $ProcId; free = [bool]$Free }) }
    $off = $Lease -and $Lease -ne $CardLease
    $offKinds = @(); if ($off) { $offKinds = @($Names | Where-Object { $_ -ne $CardLease } | ForEach-Object { @($Traits.leases[$_].busy) + @($Traits.leases[$_].busyCpp) + @($Traits.leases[$_].covers) } | Where-Object { $_ } | Select-Object -Unique) }
    $g = $Leases[$CardLease]
    if (-not $off -and $g.state -eq 'live' -and $g.lease.by -ne $By) { & $item "gpu lease: $(Describe-Lease $g.lease)" 'lease' }
    if (-not $off) {
        if (-not $Gpu) { & $item 'nvidia-smi gave no reading' 'reading' }
        else {
            if ($Gpu.usedMB -gt $MaxVramGB * 1024) { & $item ('{0:N1} GB video memory in use (gate {1} GB)' -f ($Gpu.usedMB / 1024), $MaxVramGB) 'vram' }
            if ($Gpu.util -gt $MaxUtil) { & $item "GPU $($Gpu.util) % busy (gate $MaxUtil %)" 'util' }
        }
    }
    $allowed = @{ AllowEditor = [bool]$AllowEditor; AllowBuild = [bool]$AllowBuild }
    foreach ($p in $Procs) {
        if ($SkipPids -contains $p.pid -or $p.idle) { continue }
        if ($off -and [string]$p.kind -notin $offKinds) { continue }
        $kt = $Traits.kinds[[string]$p.kind]
        if (-not $kt -or -not $kt.noise) { continue }
        if ($kt.allow -and $allowed[$kt.allow]) { continue }
        & $item ($kt.noise.Replace('{name}', [string]$p.name).Replace('{pid}', [string]$p.pid).Replace('{cmd}', [string]$p.cmd)) 'process' ([string]$p.kind) ([int]$p.pid) ([string]$p.kind -in $FreeKinds)
    }
    return , $r
}
function Quiet-Reasons($Gpu, $Procs, $Leases, [int[]]$SkipPids = @(), [string]$Lease = '') {
    $r = New-Object Collections.Generic.List[string]
    foreach ($i in (Quiet-Items $Gpu $Procs $Leases $SkipPids $Lease)) { $r.Add($i.text) }
    return , $r
}
function Timed-Work($Leases) {
    # What a free run waits out (header: Lease-free kinds): the card lease taken after a quiet wait, or the card lease free with a
    # waiter for quiet first in its queue (it is settling, or takes the lease the moment it can). '' when there is none.
    $g = $Leases[$CardLease]
    if ($g.state -eq 'live') {
        if ($g.lease.quiet) { return "timed work holds the $CardLease lease: $(Describe-Lease $g.lease)" }
        return ''
    }
    $now = [DateTime]::UtcNow
    $w = @(Status-Queue $CardLease $g | Where-Object { -not $_.notBefore -or (To-Utc $_.notBefore) -le $now }) | Select-Object -First 1
    if ($w -and $w.needQuiet) { return "timed work is next for the $CardLease lease and waits for a quiet GPU: $($w.by)$(if ($w.note) { " '$($w.note)'" })" }
    return ''
}
$script:CpuSeen = @{}; $script:CpuPruned = [DateTime]::UtcNow
function Proc-Cpu([int]$ProcId) {
    # CPU seconds a process has used so far, or $null when it can't be read (gone, or no access).
    if ($Fixture) { $i = $script:Info[$ProcId]; if ($i -and $null -ne $i.cpu) { return [double]$i.cpu }; return $null }
    $gp = Get-Process -Id $ProcId -ErrorAction SilentlyContinue
    if (-not $gp) { return $null }
    try { return [double]$gp.TotalProcessorTime.TotalSeconds } catch { return $null }
}
function Proc-Working([int]$ProcId) {
    # Is this process doing work, not just alive? True when it burned -IdleCpuSec CPU seconds within the last -IdleCpuMin
    # minutes, when it is new to the cop, or when its CPU can't be read (a false yes only keeps a lease a while longer).
    # -IdleCpuMin 0 turns the test off: alive counts as working, as before.
    if ($IdleCpuMin -le 0) { return $true }
    $cpu = Proc-Cpu $ProcId
    if ($null -eq $cpu) { return $true }
    $st = if ($script:Info[$ProcId]) { ([DateTime]$script:Info[$ProcId].started).Ticks } else { 0 }
    $key = "$ProcId/$st"; $now = [DateTime]::UtcNow; $seen = $script:CpuSeen[$key]
    # A long-running cop forgets processes it has not asked about for an hour (gone, or no longer anyone's business).
    if (($now - $script:CpuPruned).TotalMinutes -ge 10) {
        $script:CpuPruned = $now
        foreach ($k in @($script:CpuSeen.Keys)) { if (($now - $script:CpuSeen[$k].q).TotalMinutes -ge 60) { $script:CpuSeen.Remove($k) } }
    }
    if (-not $seen -or $cpu - $seen.cpu -ge $IdleCpuSec -or $cpu -lt $seen.cpu) { $script:CpuSeen[$key] = @{ cpu = $cpu; at = $now; q = $now }; return $true }
    $seen.q = $now
    return ($now - $seen.at).TotalMinutes -lt $IdleCpuMin
}
function Tree-Working([int]$Root, [hashtable]$Seen = @{}) {
    # The process or anything it started (by parent pid, from the last Get-Procs) is working. $Seen stops a loop on a reused pid.
    if ($Seen[$Root]) { return $false }; $Seen[$Root] = 1
    if (Proc-Working $Root) { return $true }
    foreach ($k in @($script:ParentOf.Keys)) { if ($script:ParentOf[$k] -eq $Root -and (Tree-Working $k $Seen)) { return $true } }
    return $false
}
function Lease-Busy([string]$Name, $L, $Procs, $Gpu = $null) {
    # Is anything using this lease? A command it started, or anything of its kind on the box, whoever's it is, as long as it
    # is working (Proc-Working: CPU moved in the last -IdleCpuMin). A false yes only keeps a lease a while longer.
    # A job's command holds its lease while it lives, working or not: a running job is never released. Its cap and alarm handle a hang.
    if ($L.childPid -and [string]$L.childPidStart -and (Pid-Is ([int]$L.childPid) ([string]$L.childPidStart)) -and (Lease-Job $L @('running'))) { return $true }
    if ($L.childPid -and (Pid-Is ([int]$L.childPid) ([string]$L.childPidStart) $L.taken) -and (Tree-Working ([int]$L.childPid))) { return $true }
    $lt = $Traits.leases[$Name]
    if (-not $lt) { return $true }
    if (@($Procs | Where-Object { -not $_.idle -and ($_.kind -in $lt.busy -or ($_.kind -in $lt.busyCpp -and $_.cpp)) -and (Proc-Working $_.pid) }).Count) { return $true }
    if ($lt.card) { $card = if ($null -ne $Gpu) { $Gpu } else { Get-Gpu }; return (-not $card) -or $card.util -gt $MaxUtil }
    return $false
}
function Reap-Pass($Procs, $Leases, $Gpu = $null) {
    # Frees a lease nobody is using (header: the cop). Past its estimate and nothing running: the idle clock starts. Still idle after -ReapAfterMin with someone waiting: it goes.
    $out = @()
    if ($ReapAfterMin -le 0) { return , $out }
    foreach ($n in $Names) {
        $x = $Leases[$n]
        if ($x.state -ne 'live' -or -not $x.lease.eta) { continue }
        $L = $x.lease; $now = [DateTime]::UtcNow
        if ($CopMatch) {
            # -CopMatch limits the reaper too: a job by its command, any other holder by its -By and -For.
            $rj = Lease-Job $L @('running', 'starting')
            if ($(if ($rj) { "$($rj.exe) $($rj.args)" } else { "$($L.by) $($L.note)" }) -notmatch $CopMatch) { continue }
        }
        $idle = (To-Utc $L.eta) -lt $now -and -not (Lease-Busy $n $L $Procs $Gpu)
        if (-not $idle -and -not $L.idleSince) { continue }
        $waiting = Waiting-Count (Live-Queue $n ([string]$L.by))
        $idleMin = if ($idle -and $L.idleSince) { ($now - (To-Utc $L.idleSince)).TotalMinutes } else { 0 }
        # Release: -ReapAfterMin idle with someone waiting, or -ReleaseIdleMin idle with nobody waiting (0 keeps those).
        $byQueue = $waiting -and $idleMin -ge $ReapAfterMin
        $byIdle = -not $waiting -and $ReleaseIdleMin -gt 0 -and $idleMin -ge $ReleaseIdleMin
        if ($idle -and $L.idleSince -and ($byQueue -or $byIdle)) {
            $why = "past its estimate since $(Local-Hm $L.eta), nothing running since $(Local-Hm $L.idleSince), " + $(if ($byQueue) { "$waiting waiting" } else { "idle $([int]$idleMin) min with nobody waiting" })
            if ($CopDryRun) { Say "would release $n from $($L.by): $why" Yellow; continue }
            $gone = With-Lock {
                $cur = Read-Lease $n
                if (-not $cur -or $cur.by -ne $L.by -or [string]$cur.taken -ne [string]$L.taken -or -not $cur.idleSince) { return $false }
                # A command started since the look (the cheap half of Lease-Busy): not idle after all.
                if ([string]$cur.childPid -ne [string]$L.childPid) { return $false }
                if ($cur.childPid -and [string]$cur.childPidStart -and (Pid-Is ([int]$cur.childPid) ([string]$cur.childPidStart)) -and (Lease-Job $cur @('running'))) { return $false }
                if (-not (Waiting-Count (Live-Queue $n ([string]$L.by))) -and -not ($ReleaseIdleMin -gt 0 -and $idleMin -ge $ReleaseIdleMin)) { return $false }   # the waiter may have gone since the look
                Remove-Lease $n; Log-Line "reap $n $($L.by) ($why)"; return $true
            }
            if (-not $gone) { continue }
            $out += @{ lease = $n; by = $L.by; why = $why }
            Cop-Note ([string]$L.by) "released your $n lease: $why.`r`n[THOR COP] A lease covers the work, not the session. Take it again when the next step is ready, or renew -EstMin if the step is still going."
            continue
        }
        # Warn once at -ReapAfterMin idle when nobody waits yet: the release follows at -ReleaseIdleMin unless the holder renews or runs something.
        if (-not $CopDryRun -and $idle -and $L.idleSince -and -not $L.idleWarned -and $ReleaseIdleMin -gt 0 -and $idleMin -ge $ReapAfterMin) {
            $warned = With-Lock {
                $cur = Read-Lease $n
                if (-not $cur -or $cur.by -ne $L.by -or [string]$cur.taken -ne [string]$L.taken -or $cur.idleWarned) { return $false }
                $cur | Add-Member -NotePropertyName idleWarned -NotePropertyValue (Iso $now) -Force; Write-Lease $n $cur
                Log-Line "idle-warn $n $($L.by) (nothing running since $(Local-Hm $L.idleSince); released at $([int]$ReleaseIdleMin) min idle)"; return $true
            }
            if ($warned) { Cop-Note ([string]$L.by) "your $n lease has been idle $([int]$idleMin) min. The cop releases it at $([int]$ReleaseIdleMin) min idle: renew -EstMin <n> if the step is still going, or release it now." }
            continue
        }
        if ($CopDryRun -or $idle -eq [bool]$L.idleSince) { continue }
        # The mark goes on the lease file, so it survives a cop restart and status can show it. A renew writes a new lease, which clears it.
        With-Lock {
            $cur = Read-Lease $n
            if ($cur -and $cur.by -eq $L.by -and [string]$cur.taken -eq [string]$L.taken) {
                $cur | Add-Member -NotePropertyName idleSince -NotePropertyValue $(if ($idle) { Iso $now } else { $null }) -Force
                if (-not $idle -and $cur.PSObject.Properties['idleWarned']) { $cur.PSObject.Properties.Remove('idleWarned') }   # busy again: the next idle spell warns again
                Write-Lease $n $cur
            }
        } | Out-Null
    }
    return , $out
}
function Lane-Root([string]$Who) { return ($Who -split '\.')[0] }
function Cop-Note([string]$Who, [string]$Text) {
    # What the holder's agent reads, with -ScratchDir: <ScratchDir>\<who>\THOR_COP.txt, <who> being its -By root (ci.art0 -> ci).
    if (-not $ScratchDir) { return }
    $d = Join-Path $ScratchDir (Lane-Root $Who)
    if (Test-Path -LiteralPath $d) { try { [IO.File]::AppendAllText((Join-Path $d 'THOR_COP.txt'), "`r`n[THOR COP] $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $Text`r`n", $Utf8) } catch {} }
}
function Lane-Queued($Over, [string]$Name) {
    # The jobs of its lane still in this queue. A job parked for quiet reads as starting, but it has started nothing.
    $root = Lane-Root ([string]$Over.by); $out = @()
    foreach ($e in @(Read-Queue $Name)) {
        if (-not $e.job -or [string]$e.job -eq [string]$Over.id) { continue }
        $j = Read-Job ([string]$e.job)
        if ($j -and [string]$j.state -in @('queued', 'starting') -and (Lane-Root ([string]$j.by)) -eq $root) { $out += $j }
    }
    return $out
}
function Lane-Break($Over, [string]$Name) {
    # The lane breaker (header: the cop), off while $LaneBreakOn is. Runs before the lease frees and under the lock, so none of them can be dispatched first.
    if (-not $LaneBreakOn) { return '' }
    $why = "lane breaker: $($Over.runBy) (job $($Over.id)) went over its cap"
    $gone = With-Lock {
        $names = @()
        foreach ($j in @(Lane-Queued $Over $Name)) {
            $was = [string]$j.state
            $j.state = 'cancelled'; $j.ended = Now-Iso; $j.why = $why; Write-Job $j
            Log-Line "job-cancel $Name $($j.runBy) job $($j.id) (was $was; $why)"
            $names += [string]$j.runBy
        }
        if ($names.Count) { Write-Queue $Name @(Read-Queue $Name | Where-Object { $names -notcontains [string]$_.by }) }
        return ($names -join ', ')
    }
    if ($gone) { Cop-Note ([string]$Over.by) "cancelled your queued $Name jobs $($gone): $($Over.runBy) went over its cap, so their estimates are suspect too. Fix -EstMin and submit them again." }
    return $gone
}
function Asset-Writer([int]$Root, $Procs) {
    # A commandlet or an editor in the tree under $Root, from Get-Procs' table. A -game run isn't one: the cop already stops those, and it writes no assets.
    foreach ($p in @($Procs | Where-Object { $_.kind -in $NeverStop })) {
        if ($p.pid -eq $Root -or @(Walk-Parents $p.pid) -contains $Root) { return $p }
    }
    return $null
}
function Lease-Job($L, [string[]]$States = @('running')) {
    # The running job that holds a lease, or nothing for a plain take, run or hold. On a lease a job goes by its runBy; a name comes back only after its job ended, so the newest file wins.
    if ([string]$L.by -notmatch '\.j\d+$' -or -not (Test-Path -LiteralPath $JobDir)) { return $null }
    foreach ($f in @(Get-ChildItem -LiteralPath $JobDir -Filter "$($L.by)-*.json" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)) {
        $j = Read-Job $f.BaseName
        if ($j -and [string]$j.runBy -eq [string]$L.by -and [string]$j.state -in $States -and (-not $L.lease -or [string]$j.lease -eq [string]$L.lease)) { return $j }
    }
    return $null
}
function Cap-Pass($Leases) {
    # Stops a gpu job past its cap with someone waiting (header: the cop). With a commandlet or an editor in its tree it only says so. Plain takes and the other leases go to Alarm-Pass.
    $out = @()
    $x = $Leases[$CardLease]
    if ($x.state -ne 'live') { return $out }
    $L = $x.lease; $now = [DateTime]::UtcNow
    $cap = Cap-At $L
    if (-not $cap -or $now -lt $cap) { return $out }
    $waiting = Waiting-Count (Live-Queue $CardLease ([string]$L.by))
    if (-not $waiting) { return $out }
    $j = Lease-Job $L
    if (-not $j -or -not $j.childPid) { return $out }
    if ($CopMatch -and "$($j.exe) $($j.args)" -notmatch $CopMatch) { return $out }
    $over = "held $([int]($now - (To-Utc $L.taken)).TotalMinutes) min on an estimate of $($L.est) min, past its cap $(Local-Hm $cap), $waiting waiting"
    # A fresh list, not the pass's: a chain may have started a commandlet in the seconds since.
    $writer = Asset-Writer ([int]$j.childPid) @(Get-Procs)
    if ($writer) {
        if ($j.overCap) { return $out }
        $what = "$($writer.kind) pid $($writer.pid) in its tree, not stopped"
        if ($CopDryRun) { Say "would log over-cap for job $($j.id) ($what): $over" Yellow; return $out }
        if (Set-Job $j.id @{ overCap = Now-Iso } @('running')) { Log-Line "over-cap $CardLease $($L.by) job $($j.id) ($what`: $over)" }
        $out += @{ job = $j.id; by = $L.by; stopped = $false; why = "$what`: $over" }
        return $out
    }
    if ($CopDryRun) {
        $sibs = if ($LaneBreakOn) { @(Lane-Queued $j $CardLease | ForEach-Object { [string]$_.runBy }) -join ', ' } else { '' }
        Say "would stop job $($j.id) ($over)$(if ($sibs) { " and cancel $sibs" })" Yellow
        return $out
    }
    $marked = With-Lock {
        # It may have renewed, or ended, since the look above. Marked first, so the runner's own ending can't write over it.
        $cur = Read-Lease $CardLease; $jn = Read-Job $j.id
        if (-not $cur -or $cur.by -ne $L.by -or [string]$cur.taken -ne [string]$L.taken -or [string]$cur.eta -ne [string]$L.eta) { return $false }
        if (-not $jn -or [string]$jn.state -ne 'running' -or -not (Pid-Is ([int]$j.childPid) ([string]$j.childPidStart) $j.started)) { return $false }
        if (-not (Waiting-Count (Live-Queue $CardLease ([string]$L.by)))) { return $false }   # stopped only for someone still waiting
        $jn.state = 'overrun'; $jn.ended = Now-Iso; $jn.why = "stopped by the cop at its overrun cap: $over"; Write-Job $jn
        Log-Line "job-overrun $CardLease $($L.by) job $($j.id) ($over)"
        return $true
    }
    if (-not $marked) { return $out }
    $gone = Lane-Break $j $CardLease
    Stop-JobTree $j
    Cop-Note ([string]$j.by) "stopped your job $($j.id) at its overrun cap: $over.`r`n[THOR COP] The cap is 2 x -EstMin + $CapPadMin min. Submit it again with a true estimate; while a job runs, renew gpu -By $($L.by) -EstMin <n> moves its cap to 2 x n + $CapPadMin from then."
    $out += @{ job = $j.id; by = $L.by; stopped = $true; why = "$over$(if ($gone) { "; cancelled $gone" })" }
    return $out
}
function Requeue-Job($J) {
    # A preempted job's second go: a fresh job file with the same command and switches under the same name, first among its priority.
    return With-Lock {
        $now = [DateTime]::UtcNow; $n = [string]$J.lease
        $id = New-JobId ([string]$J.runBy) $now
        $nj = $J | ConvertTo-Json -Depth 4 | ConvertFrom-Json
        $fresh = [ordered]@{ id = $id; state = 'queued'; why = "queued again after preemption (was $($J.id))"; submitted = Iso $now; started = $null; took = $null; ended = $null
            exit = $null; runPid = $null; runPidStart = $null; childPid = $null; childPidStart = $null; waiting = ''; notBefore = $null; overCap = $null; beat = $null; preempts = [int]$J.preempts + 1
            log = (Join-Path $JobDir "$id.log"); out = (Join-Path $JobDir "$id.out.log"); err = (Join-Path $JobDir "$id.err.log") }
        foreach ($k in $fresh.Keys) { $nj | Add-Member -NotePropertyName $k -NotePropertyValue $fresh[$k] -Force }
        Write-Job $nj
        $cur = Read-Lease $n; $holder = if ((Lease-State $cur) -eq 'live') { [string]$cur.by } else { '' }
        $q = Live-Queue $n $holder
        $tmo = [double]$J.timeoutMin
        $me = [pscustomobject][ordered]@{ by = [string]$J.runBy; note = [string]$J.note; est = [double]$J.est; joined = $(if ($J.submitted) { IsoFine (To-Utc $J.submitted) } else { IsoFine $now }); nextCheck = Iso $now.AddMinutes($tmo); until = Iso $now.AddMinutes($tmo); pid = $null; pidStart = $null; job = $id; needQuiet = -not [bool]$J.noQuiet; parked = ''; quietKey = "$([bool]$J.allowEditor)|$([bool]$J.allowBuild)|$($J.maxVramGB)|$($J.maxUtil)"; prio = [int]$J.prio; notBefore = $null }
        Write-Queue $n (Sort-Queue (@($q | Where-Object { -not ($_.by -eq $J.runBy -and [string]$_.job -eq [string]$J.id) }) + @($me)))
        Log-Line "submit $n $($J.runBy) again job $id (after preemption of $($J.id))"
        return $id
    }
}
function Preempt-Pass($Leases) {
    # A running -Preemptible job gives way when a job of higher -Priority is first in its lease's queue (header: Later and first).
    $out = @()
    foreach ($n in $Names) {
        $x = $Leases[$n]
        if ($x.state -ne 'live') { continue }
        $L = $x.lease; $j = Lease-Job $L
        if (-not $j -or -not $j.preemptible -or -not $j.childPid) { continue }
        $first = Queue-First (Live-Queue $n ([string]$L.by))
        if (-not $first -or -not $first.job -or [int]$first.prio -le [int]$j.prio) { continue }
        if ($CopMatch -and "$($j.exe) $($j.args)" -notmatch $CopMatch) { continue }
        $why = "$($first.by) waits at priority $([int]$first.prio) and this preemptible job runs at $([int]$j.prio)"
        if ($CopDryRun) { Say "would preempt job $($j.id) ($why)" Yellow; continue }
        $marked = With-Lock {
            $cur = Read-Lease $n; $jn = Read-Job $j.id
            if (-not $cur -or $cur.by -ne $L.by -or [string]$cur.taken -ne [string]$L.taken) { return $false }
            if (-not $jn -or [string]$jn.state -ne 'running') { return $false }
            $jn.state = 'preempted'; $jn.ended = Now-Iso; $jn.why = "stopped by the cop: $why; queued again"; Write-Job $jn
            Log-Line "job-preempt $n $($L.by) job $($j.id) ($why)"
            return $true
        }
        if (-not $marked) { continue }
        # Stopped first, then queued again: while its runner still holds the lease, every queue write drops an entry under the
        # holder's name. The name stays reserved in between because Do-Submit counts a just-preempted job as live.
        Stop-JobTree $j
        $again = Requeue-Job $j
        Cop-Note ([string]$j.by) "preempted your job $($j.id): $why. It is queued again as $again and starts over when its turn comes."
        $out += @{ job = $j.id; again = $again; lease = $n; why = $why }
    }
    return $out
}
function Alarm-Pass($Leases) {
    # A holder past its cap that Cap-Pass can't stop, with someone waiting: says so once per cap and stops nothing (header: the cop).
    $out = @()
    foreach ($n in $Names) {
        $x = $Leases[$n]
        if ($x.state -ne 'live' -or $x.lease.overCap) { continue }
        $L = $x.lease; $now = [DateTime]::UtcNow
        $cap = Cap-At $L
        if (-not $cap -or $now -lt $cap) { continue }
        $waiting = Waiting-Count (Live-Queue $n ([string]$L.by))
        if (-not $waiting) { continue }
        # A gpu job is the cap's. A job just stopped can keep its lease for a moment, until its runner lets go.
        $j = Lease-Job $L @('running', 'overrun', 'cancelled', 'preempted')
        if ($j -and ($n -eq $CardLease -or [string]$j.state -ne 'running')) { continue }
        if ($CopMatch -and $(if ($j) { "$($j.exe) $($j.args)" } else { "$($L.by) $($L.note)" }) -notmatch $CopMatch) { continue }
        $tag = if ($j) { " job $($j.id)" } else { '' }
        $over = "held $([int]($now - (To-Utc $L.taken)).TotalMinutes) min on an estimate of $($L.est) min, past its cap $(Local-Hm $cap), $waiting waiting"
        if ($CopDryRun) { Say "would log over-cap for $($L.by)'s $n lease$tag`: $over" Yellow; continue }
        $said = With-Lock {
            # It may have renewed, or ended, since the look above.
            $cur = Read-Lease $n
            if (-not $cur -or $cur.overCap -or $cur.by -ne $L.by -or [string]$cur.taken -ne [string]$L.taken -or [string]$cur.eta -ne [string]$L.eta) { return $false }
            $cur | Add-Member -NotePropertyName overCap -NotePropertyValue (Now-Iso) -Force; Write-Lease $n $cur
            Log-Line "over-cap $n $($L.by)$tag (not stopped: $over)"
            return $true
        }
        if (-not $said) { continue }
        Cop-Note ([string]$L.by) "your $n lease is past its overrun cap: $over. Nothing was stopped.`r`n[THOR COP] Done with it? release $n -By $($L.by). Still working? renew $n -By $($L.by) -EstMin <minutes left>, so the queue's times are true."
        $out += @{ lease = $n; by = $L.by; job = $(if ($j) { $j.id }); why = $over }
    }
    return $out
}
# ---- watch: the live board ---------------------------------------------------------------------------------------------
function Lease-Of([int]$P, $LeasePids) {
    # Every lease covering a process: held by its own pid or by any live ancestor, joined with " + ". All of them, not the
    # nearest: an editor lease on the parent must not hide the gpu lease on the launcher above it. A parent younger than
    # its child is a reused pid, and the chain ends there.
    $tags = New-Object Collections.Generic.List[string]
    foreach ($cur in @(@($P) + @(Walk-Parents $P))) {
        if ($LeasePids.ContainsKey($cur)) { foreach ($t in ([string]$LeasePids[$cur] -split ' \+ ')) { if ($t -and -not $tags.Contains($t)) { $tags.Add($t) } } }
    }
    if ($tags.Count) { return ($tags -join ' + ') }
    return $null
}
function Add-Tag($Cov, [int]$P, [string]$Tag) {
    # Adds a lease to a process's coverage tag without hiding the ones already there.
    if (-not $Cov.ContainsKey($P)) { $Cov[$P] = $Tag; return }
    $name = ($Tag -split ' ')[0]
    if (-not (Has-Lease ([string]$Cov[$P]) $name)) { $Cov[$P] = "$($Cov[$P]) + $Tag" }
}
function Short([string]$S, [int]$N) {
    $S = ($S -replace '\s+', ' ').Trim()
    if ($S.Length -gt $N) { return $S.Substring(0, $N - 1) + '~' }
    return $S
}
function In-Min([DateTime]$T) {
    $m = [int][Math]::Round(($T - [DateTime]::UtcNow).TotalMinutes)
    if ($m -ge 0) { return "in ${m}m" } else { return "$(-$m)m ago" }
}
function Take-Mutex($M) {
    # Non-blocking; a mutex abandoned by a killed cop window counts as taken (it is ours after the exception).
    try { return $M.WaitOne(0) }
    catch { $e = $_.Exception; while ($e) { if ($e -is [Threading.AbandonedMutexException]) { return $true }; $e = $e.InnerException }; return $false }
}
function Is-AgentRun([string]$Cmd) {
    # Automation markers: what agent launch scripts pass and a human's double-click never does. Add yours with
    # $env:THOR_AGENT_MARKERS (a regex), e.g. '-MyAgentFlag|-CaptureScript='.
    if ($env:THOR_AGENT_MARKERS -and $Cmd -match $env:THOR_AGENT_MARKERS) { return $true }
    return $Cmd -match '(?i)bRemoteExecution=False|-ExecCmds=|-abslog=|(^|\s)-log=|-ResX='
}
function Walk-Parents([int]$P, [int]$Depth = 32) {
    # The pids of $P's live ancestors, nearest first, from Get-Procs' table. A parent must be older than its child, else the
    # pid was reused and the chain ends there. The one walk: coverage, the cop, check and the cap must agree on a chain.
    # (My-Tree walks its own process table: it runs before, and without, Get-Procs.)
    $out = New-Object Collections.Generic.List[int]; $cur = $P
    for ($i = 0; $i -lt $Depth -and $cur; $i++) {
        $me = $script:Info[$cur]; if (-not $me) { break }
        $pp = [int]$me.parent; $par = $script:Info[$pp]
        if (-not $par -or $pp -eq $cur -or $par.started -gt $me.started) { break }
        $out.Add($pp); $cur = $pp
    }
    return $out.ToArray()
}
function Ancestors([int]$P, [int]$Depth = 10) {
    # Live ancestors from Get-Procs' table, as its entries (name, cmd, parent, started), nearest first.
    return , @(foreach ($a in @(Walk-Parents $P $Depth)) { $script:Info[$a] })
}
function Origin($P) {
    # 'agent', 'human' or 'unknown'. Agent: an automation marker on the command line, or a known agent host up its parent
    # chain. Human: a shell or IDE up the chain (explorer, Windows Terminal, Visual Studio, Rider, VS Code). Unknown: the
    # chain broke first (a launcher that exited; agents' background runs).
    if (Is-AgentRun $P.full) { return 'agent' }
    foreach ($a in (Ancestors $P.pid)) {
        if ($a.name -match '(?i)^(claude|codex|cursor-agent|aider)\.exe$' -or $a.cmd -match '(?i)\\Claude Extensions\\|@anthropic-ai[\\/]claude-code|@openai[\\/]codex') { return 'agent' }
        if ($env:THOR_AGENT_HOSTS -and ($a.name -match $env:THOR_AGENT_HOSTS -or $a.cmd -match $env:THOR_AGENT_HOSTS)) { return 'agent' }
        if ($a.name -match '(?i)^(explorer|WindowsTerminal|devenv|rider64|Code|Cursor)\.exe$') { return 'human' }
        if ($env:THOR_HUMAN_HOSTS -and $a.name -match $env:THOR_HUMAN_HOSTS) { return 'human' }
    }
    return 'unknown'
}
function Is-Agent($P) { return (Origin $P) -eq 'agent' }
function Is-StrikeBuild($P) {
    # A C++ build is struck unless it is a human's or the editor's (live coding, hot reload): builds are only logged, never
    # stopped, so an unknown origin counts as an agent's.
    if ((Origin $P) -eq 'human') { return $false }
    foreach ($a in (Ancestors $P.pid)) { if ($a.name -ieq 'UnrealEditor.exe') { return $false } }
    return $true
}
function Run-Session($P) {
    # Which agent launched it: -By <who> on it or an ancestor, else a <ScratchDir>\<who> path; '?' if none.
    $cmds = @($P.full) + @((Ancestors $P.pid) | ForEach-Object { $_.cmd })
    $rxs = @('(?i)-By\s+[''"]?([a-z0-9][a-z0-9_.-]{0,31})')
    if ($ScratchDir) { $rxs += '(?i)' + [regex]::Escape($ScratchDir.TrimEnd('\')) + '[\\/]+([a-z0-9][a-z0-9_.-]{0,31})(?=[\\/])' }
    foreach ($rx in $rxs) {
        foreach ($c in $cmds) { if ($c -match $rx) { return $Matches[1].ToLower() } }
    }
    return '?'
}
function Tell-Agent($P, [string]$Sess, [string]$Why) {
    # The stopped run's agent reads its own log: the reason and the fix go at the end of its -abslog file, and into
    # <ScratchDir>\<who>\THOR_COP.txt when -ScratchDir is set and the agent is known.
    $by = if ($Sess -ne '?') { $Sess } else { '<who>' }
    $txt = "`r`n[THOR COP] $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') stopped this run (pid $($P.pid)): $Why.`r`n" +
        "[THOR COP] A -game or packaged run takes the gpu lease (the editor lease never covers one). Rerun it under the lease: " +
        "& thor.ps1 hold gpu -By $by -For '<what>' -EstMin <min> in the launcher, thor.ps1 run -By $by -Exe <exe> -ArgList '<args>', " +
        "or queue it: thor.ps1 submit gpu -By $by -Exe <exe> -ArgList '<args>' -EstMin <min>.`r`n"
    $files = @()
    if ($P.full -match '(?i)-abslog=("([^"]+)"|(\S+))') { $files += $(if ($Matches[2]) { $Matches[2] } else { $Matches[3] }) }
    if ($ScratchDir -and $Sess -ne '?') { $d = Join-Path $ScratchDir $Sess; if (Test-Path -LiteralPath $d) { $files += (Join-Path $d 'THOR_COP.txt') } }
    foreach ($f in $files) {
        try { if (-not (Test-Path -LiteralPath (Split-Path -Parent $f))) { continue } } catch { continue }
        for ($i = 0; $i -lt 8; $i++) { try { [IO.File]::AppendAllText($f, $txt, $Utf8); break } catch { Start-Sleep -Milliseconds 250 } }
    }
}
function Has-Lease([string]$Tag, [string]$Name) {
    # True when a coverage tag ("gpu agent1", or several joined: "gpu agent1 + build agent1") includes the named lease.
    return @($Tag -split ' \+ ' | Where-Object { $_ -like "$Name *" }).Count -gt 0
}
function Coverage($Procs, $Leases) {
    # pid -> 'gpu agent1' for each process a lease covers. By pid: the lease's pid or child pid, or a descendant of either.
    # A gpu lease with no pid covers the oldest -game/packaged run started after it was taken (agent runs first); the
    # editor and build leases cover the editor and build processes.
    $cov = @{}; $lp = @{}
    foreach ($n in $Names) {
        $x = $Leases[$n]; if ($x.state -ne 'live') { continue }
        # One process can hold several leases (build + gpu on one launcher): keep them all, joined with " + ", or the
        # last one written hides the others and the cop stops a covered run.
        foreach ($q in @($x.lease.pid, $x.lease.childPid)) {
            if (-not $q) { continue }
            $tag = "$n $($x.lease.by)"; $k = [int]$q
            if (-not $lp.ContainsKey($k)) { $lp[$k] = $tag } elseif (-not (Has-Lease $lp[$k] $n)) { $lp[$k] = "$($lp[$k]) + $tag" }
        }
    }
    foreach ($p in $Procs) { $o = Lease-Of $p.pid $lp; if ($o) { $cov[$p.pid] = $o } }
    $g = $Leases[$CardLease]
    if ($g.state -eq 'live' -and -not $g.lease.pid) {
        $t0 = (To-Utc $g.lease.taken).AddSeconds(-60)
        $cand = @($Procs | Where-Object { $_.kind -in $Traits.leases[$CardLease].enforce -and -not (Has-Lease ([string]$cov[$_.pid]) $CardLease) -and $_.started -ge $t0 } |
            Sort-Object { -not (Is-Agent $_) }, started)
        if ($cand.Count) { Add-Tag $cov $cand[0].pid "$CardLease $($g.lease.by)" }
    }
    foreach ($n in $Names) {
        $x = $Leases[$n]
        if ($x.state -eq 'live') { foreach ($p in $Procs) { if ($p.kind -in $Traits.leases[$n].covers) { Add-Tag $cov $p.pid "$n $($x.lease.by)" } } }
    }
    return $cov
}
function Run-Tag($P, $Cov) {
    # The board's word on a run, by the cop's rules: an enforce kind is covered only by the card lease, a strike kind only by
    # its own lease. Any other tag on them is shown, but as uncovered.
    $tag = [string]$Cov[$P.pid]
    $enf = @($Traits.leases[$CardLease].enforce)
    if ($P.kind -in $enf) {
        if (Has-Lease $tag $CardLease) { return @{ t = $tag; k = 'ok' } }
        $o = Origin $P
        if ($o -eq 'human') { return @{ t = 'YOU'; k = 'human' } }
        if ($o -eq 'unknown') { return @{ t = 'unknown'; k = 'unk' } }
        return @{ t = $(if ($tag) { "NO $($CardLease.ToUpper()) LEASE ($tag)" } else { 'NO LEASE' }); k = 'bad' }
    }
    foreach ($ln in $Names) {
        $lt = $Traits.leases[$ln]
        if ($P.kind -notin @($lt.strike) -or ($P.kind -in @($lt.busyCpp) -and -not $P.cpp) -or $Traits.kinds[[string]$P.kind].idleProbe) { continue }
        if (Has-Lease $tag $ln) { return @{ t = $tag; k = 'ok' } }
        if (Is-StrikeBuild $P) { return @{ t = $(if ($tag) { "NO $($ln.ToUpper()) LEASE ($tag)" } else { 'NO LEASE' }); k = 'bad' } }
        return @{ t = 'YOU'; k = 'human' }
    }
    if ($tag) { return @{ t = $tag; k = 'ok' } }
    if ($P.kind -in @('editor', 'commandlet')) { return @{ t = 'NO LEASE'; k = 'bad' } }
    return @{ t = ''; k = 'none' }
}
function Cop-Pass($Procs, $Leases) {
    # Stops agent -game/packaged runs the gpu lease doesn't cover and logs agent C++ builds without the build lease
    # (rules in the header). Returns @{ killed; spared; struck }.
    $now = [DateTime]::UtcNow; $out = @{ killed = @(); spared = @(); struck = @() }
    # -CopMatch narrows the whole pass (coverage too), so a test never sees, or hands a pid-less lease to, a real run.
    $mine = @($Procs | Where-Object { -not $CopMatch -or $_.full -match $CopMatch })
    $cov = Coverage $mine $Leases
    $g = $Leases[$CardLease]; $gl = if ($g.state -eq 'live') { $g.lease } else { $null }
    $runs = @($mine | Where-Object { $_.kind -in $Traits.leases[$CardLease].enforce } | Sort-Object started)
    $uncov = @($runs | Where-Object { -not (Has-Lease ([string]$cov[$_.pid]) $CardLease) })
    $allowed = $null
    if ($CopLenient -and -not $gl) { $allowed = @($uncov | Where-Object { Is-Agent $_ }) | Select-Object -First 1 }
    foreach ($p in $uncov) {
        if ($allowed -and $p.pid -eq $allowed.pid) { continue }
        if (-not (Is-Agent $p)) { $out.spared += $p; continue }
        if (($now - $p.started).TotalSeconds -lt $CopGraceSec) { continue }
        $sess = Run-Session $p
        $why = if ($gl) { "the gpu lease is $($gl.by)'s and doesn't cover it" }
               elseif ($allowed) { "no gpu lease and pid $($allowed.pid) was running first" }
               else { 'it ran without the gpu lease' }
        $el = $Leases['editor']
        if ($el.state -eq 'live' -and (Has-Lease ([string]$cov[$p.pid]) 'editor')) { $why += " (the editor lease $($el.lease.by) holds doesn't cover a -game run)" }
        if ($CopDryRun) { Say "would stop pid $($p.pid) [$sess] ($why): $($p.cmd)" Yellow; continue }
        # The pass's process list is seconds old by now: stop the pid only if it is still the run that was judged.
        $live = Get-Process -Id $p.pid -ErrorAction SilentlyContinue
        if (-not $live) { continue }
        try { if ([Math]::Abs(($live.StartTime.ToUniversalTime() - $p.started).TotalSeconds) -gt 2) { continue } } catch { continue }
        try { Stop-Process -Id $p.pid -Force -ErrorAction Stop } catch { continue }
        Log-Line "cop-kill $CardLease $($p.pid) $sess ($why): $($p.cmd)"; $out.killed += $p
        Start-Sleep -Milliseconds 300; Tell-Agent $p $sess $why
    }
    # Strikes: a lease's strike kinds running without it go in lease.log, once per process, and are never stopped (a killed link
    # can leave broken binaries for everyone). A kind in busyCpp counts only as a C++ build: cargo locks its own target dir.
    # A probed daemon works for whoever calls it over http, so it is struck while busy with nobody on the lease, again after
    # each idle spell.
    # The key carries the start time, so a later process that reuses a struck pid is judged on its own; keys of processes
    # that are gone are dropped at the end of the pass.
    $seen = @{}
    foreach ($ln in $Names) {
        $lt = $Traits.leases[$ln]; $sk = @($lt.strike)
        if (-not $sk.Count) { continue }
        foreach ($p in @($mine | Where-Object { $_.kind -in $sk -and ($_.kind -notin @($lt.busyCpp) -or $_.cpp) })) {
            $key = "$ln/$($p.pid)/$((To-Utc $p.started).Ticks)"; $seen[$key] = 1; $daemon = [bool]$Traits.kinds[[string]$p.kind].idleProbe
            if ($daemon -and $p.idle) { $script:Struck.Remove($key); continue }
            # Covered means covered by this lease: a gpu lease on its launcher doesn't make a build's missing build lease fine.
            if ((Has-Lease ([string]$cov[$p.pid]) $ln) -or $script:Struck.ContainsKey($key)) { continue }
            if ($daemon) {
                if ($Leases[$ln].state -eq 'live') { continue }
                $sess = '?'; $what = "a busy $($p.kind) daemon with nobody on the $ln lease"
            } else {
                if (-not (Is-StrikeBuild $p)) { continue }
                if (($now - (To-Utc $p.started)).TotalSeconds -lt $CopGraceSec) { continue }
                $sess = Run-Session $p
                $what = if ($p.cpp) { "a C++ build without the $ln lease" } else { "a $($p.kind) run without the $ln lease" }
            }
            if ($CopDryRun) { Say "would log a strike: pid $($p.pid) [$sess] $($what): $($p.cmd)" Yellow; continue }
            $script:Struck[$key] = 1
            Log-Line "strike $ln $($p.pid) $sess ($what; not stopped): $($p.name) $($p.cmd)"; $out.struck += $p
        }
    }
    if (-not $CopMatch) { foreach ($k in @($script:Struck.Keys)) { if (-not $seen.ContainsKey($k)) { $script:Struck.Remove($k) } } }
    return $out
}
$script:StrikeMemo = $null
function Strikes-Today {
    # session -> count of cop-kill and strike lines in lease.log since local midnight.
    $h = [ordered]@{}
    if (-not (Test-Path -LiteralPath $LogFile)) { return $h }
    $fi = Get-Item -LiteralPath $LogFile
    $key = "$([DateTime]::Today.Ticks)|$($fi.Length)|$($fi.LastWriteTimeUtc.Ticks)"
    if ($script:StrikeMemo -and $script:StrikeMemo.key -eq $key) { return $script:StrikeMemo.h }
    $mid = [DateTime]::Today.ToUniversalTime()
    foreach ($ln in @(Get-Content -LiteralPath $LogFile -Tail $StrikeTailLines -ErrorAction SilentlyContinue)) {
        if ($ln -notmatch '^(\S+) (cop-kill|strike) \S+ \d+ ?([a-z0-9][a-z0-9_.-]{0,31}|\?)?') { continue }
        $t1 = $Matches[1]; $who = if ($Matches[3]) { $Matches[3] } else { '?' }
        try { if ((To-Utc $t1) -lt $mid) { continue } } catch { continue }
        if ($h.Contains($who)) { $h[$who]++ } else { $h[$who] = 1 }
    }
    $script:StrikeMemo = @{ key = $key; h = $h }
    return $h
}
function Read-LogTail([int]$N) {
    if (-not (Test-Path -LiteralPath $LogFile)) { return @() }
    $rows = foreach ($ln in @(Get-Content -LiteralPath $LogFile -Tail $N -ErrorAction SilentlyContinue)) {
        if ($ln -match '^(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s*(.*)$') {
            $m1 = $Matches[1]; $v = $Matches[2]; $m3 = $Matches[3]; $m4 = $Matches[4]; $m5 = $Matches[5]
            $t = try { (To-Utc $m1).ToLocalTime().ToString('HH:mm:ss') } catch { $m1 }
            $rest = [regex]::Replace($m5, '\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?Z', [Text.RegularExpressions.MatchEvaluator] { param($mm) try { Local-Hm $mm.Value } catch { $mm.Value } })
            [pscustomobject]@{ t = $t; verb = $v; lease = $m3; by = $m4; rest = $rest }
        } else { [pscustomobject]@{ t = ''; verb = ''; lease = ''; by = ''; rest = $ln } }
    }
    return @($rows)
}
function Build-Groups($Procs, $Cov) {
    # Build work as board rows: C++ (UBT/UAT; takes the build lease) and compile (cargo, rustc, shader workers; no lease).
    $out = @()
    foreach ($grp in @(@{ label = 'c++ build'; cpp = $true }, @{ label = 'compile'; cpp = $false })) {
        $ps = @($Procs | Where-Object { $_.kind -in $BuildKinds -and [bool]$_.cpp -eq $grp.cpp })
        if (-not $ps.Count) { continue }
        $names = ($ps | Group-Object name | ForEach-Object { "$($_.Name -replace '\.exe$', '') x$($_.Count)" }) -join ', '
        $own = $ps | ForEach-Object { $Cov[$_.pid] } | Where-Object { $_ } | Select-Object -First 1
        if (-not $grp.cpp) { $tg = @{ t = 'no lease'; k = 'free' } }
        elseif ($own) { $tg = @{ t = $own; k = 'ok' } }
        elseif (@($ps | Where-Object { Is-StrikeBuild $_ }).Count) { $tg = @{ t = 'NO LEASE'; k = 'bad' } }
        else { $tg = @{ t = 'YOU'; k = 'human' } }
        $out += @{ label = $grp.label; names = $names; tag = $tg }
    }
    return , $out
}
function Sink-Err([string]$Msg) { try { [IO.File]::AppendAllText((Join-Path $Dir 'sinks.err.log'), "$(Now-Iso) $Msg`r`n", $Utf8) } catch {} }
function Cop-Err([string]$Pass, $E) {
    # A cop pass that throws in the board window: shown on the board, logged as cop-error once per pass per 10 minutes.
    $msg = "$Pass`: $($E.Exception.Message)"; $now = [DateTime]::UtcNow; $script:CopErr = @{ msg = $msg; at = $now }
    if (-not $script:CopErrAt) { $script:CopErrAt = @{} }
    if ($script:CopErrAt[$Pass] -and ($now - $script:CopErrAt[$Pass]).TotalMinutes -lt 10) { return }
    $script:CopErrAt[$Pass] = $now; try { Log-Line "cop-error $msg" } catch {}
}
function Run-Hook($H, $Ev) {
    # A hook starts detached and windowless, and inherits none of the cop's handles. The event reaches it only as environment
    # (THOR_AT, THOR_EVENT, THOR_LEASE, THOR_BY, THOR_TEXT, THOR_LINE, and THOR_PID on cop-kill and strike), never spliced into its
    # command line. The webhook url stays out of its environment: it is kept off disk, and a hook may log what it inherits.
    $vars = @(@($Ev.Keys | ForEach-Object { 'THOR_' + $_.ToUpper() }) + 'THOR_WEBHOOK_URL'); $was = @{}
    foreach ($nm in $vars) { $was[$nm] = [Environment]::GetEnvironmentVariable($nm) }
    foreach ($k in @($Ev.Keys)) { [Environment]::SetEnvironmentVariable('THOR_' + $k.ToUpper(), [string]$Ev[$k]) }
    [Environment]::SetEnvironmentVariable('THOR_WEBHOOK_URL', $null)
    try {
        $sp = @{ FilePath = [string]$H.exe; WindowStyle = 'Hidden' }
        if ([string]$H.args) { $sp.ArgumentList = [string]$H.args }
        Start-Process @sp
    } catch { Sink-Err "hook $($H.exe): $($_.Exception.Message)" }
    finally { foreach ($nm in $vars) { [Environment]::SetEnvironmentVariable($nm, $was[$nm]) } }
}
function Post-Hook([string]$Url, $Ev) {
    # One POST of the whole event as JSON, 3 s at most; $true when it went. The line carries command lines and local paths: that
    # is why the url lives in the environment and on no disk.
    try {
        $body = $Utf8.GetBytes(([pscustomobject]$Ev | ConvertTo-Json -Compress))
        $rq = [Net.WebRequest]::Create($Url); $rq.Method = 'POST'; $rq.ContentType = 'application/json'; $rq.Timeout = 3000; $rq.ReadWriteTimeout = 3000
        $st = $rq.GetRequestStream(); try { $st.Write($body, 0, $body.Length) } finally { $st.Close() }
        $rs = $rq.GetResponse(); $rs.Close(); return $true
    } catch { Sink-Err "webhook: $($_.Exception.Message)"; return $false }
}
# A failed POST stops the webhook for the rest of the pass and backs it off 1, 2, 4 ... 10 minutes, so a dead endpoint costs
# one 3 s timeout, not one per line. Lines that come up while it is off are skipped and counted in sinks.err.log.
$script:HookDownUntil = [DateTime]::MinValue; $script:HookBackoffMin = 0
function Sink-Pass {
    # Hands each new lease.log line to the profile's hooks, to $env:THOR_WEBHOOK_URL (filtered by $env:THOR_WEBHOOK_ON, a regex on
    # the event) and, under cop -Toast, to a toast. Only a cop runs it, one at a time. sinks.pos keeps its place across cop restarts;
    # the first pass on a state folder starts at the log's end, so nothing old floods out. Sink failures go to sinks.err.log, not
    # lease.log, which feeds the sinks.
    $wh = [string]$env:THOR_WEBHOOK_URL
    if (-not $Hooks.Count -and -not $wh -and -not $Toast) { return 0 }
    if (-not (Test-Path -LiteralPath $LogFile)) { return 0 }
    $pf = Join-Path $Dir 'sinks.pos'; $len = (Get-Item -LiteralPath $LogFile).Length
    $raw = if (Test-Path -LiteralPath $pf) { ([IO.File]::ReadAllText($pf)).Trim() } else { '' }
    $pos = if ($raw -match '^\d+$') { [long]$raw } else { -1 }
    if ($pos -lt 0 -or $pos -gt $len) { $pos = $len }
    if ($pos -eq $len) { if ($raw -ne [string]$len) { [IO.File]::WriteAllText($pf, [string]$len) }; return 0 }
    # At most 4 MB a pass: after a long outage the rest comes on the next passes, not in one huge buffer.
    $buf = New-Object byte[] ([int][Math]::Min($len - $pos, 4MB)); $got = 0
    $fs = [IO.File]::Open($LogFile, 'Open', 'Read', 'ReadWrite')
    try { [void]$fs.Seek($pos, 'Begin'); while ($got -lt $buf.Length) { $r = $fs.Read($buf, $got, $buf.Length - $got); if ($r -le 0) { break }; $got += $r } } finally { $fs.Dispose() }
    $txt = $Utf8.GetString($buf, 0, $got); $cut = $txt.LastIndexOf("`n")
    if ($cut -lt 0) { return 0 }
    $txt = $txt.Substring(0, $cut + 1)
    [IO.File]::WriteAllText($pf, [string]($pos + $Utf8.GetByteCount($txt)))
    $n = 0; $toasts = @(); $whUp = [bool]$wh -and [DateTime]::UtcNow -ge $script:HookDownUntil; $skipped = 0
    foreach ($ln in ($txt -split "`r?`n")) {
        if ($ln -notmatch '^(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s*(.*)$') { continue }
        $ev = [ordered]@{ at = $Matches[1]; event = $Matches[2]; lease = $Matches[3]; by = $Matches[4]; text = $Matches[5]; line = $ln }
        # cop-kill and strike lines carry the pid before the session: by is the session, and the pid gets its own field.
        if ($ev.event -in @('cop-kill', 'strike') -and $ev.by -match '^\d+$' -and $ev.text -match '^(\S+)\s*(.*)$') { $ev.pid = $ev.by; $ev.by = $Matches[1]; $ev.text = $Matches[2] }
        foreach ($h in $Hooks) { if ($ev.event -match [string]$h.on) { Run-Hook $h $ev; $n++ } }
        if ($wh -and (-not $env:THOR_WEBHOOK_ON -or $ev.event -match $env:THOR_WEBHOOK_ON)) {
            if (-not $whUp) { $skipped++ }
            elseif (Post-Hook $wh $ev) { $n++; $script:HookBackoffMin = 0 }
            else {
                $whUp = $false; $script:HookBackoffMin = [Math]::Min(10, [Math]::Max(1, 2 * $script:HookBackoffMin))
                $script:HookDownUntil = [DateTime]::UtcNow.AddMinutes($script:HookBackoffMin)
            }
        }
        if ($Toast -and ($ev.event -match '^(cop-kill|strike|lapse|dequeue|dispatch|job-|over-cap|reestimate|reap|idle-warn|park-long|gate-error)' -or $ln -match ' forced')) { $toasts += Short "$($ev.event) $($ev.lease) $($ev.by) $($ev.text)" 160 }
    }
    if ($skipped) { Sink-Err "webhook: off until $($script:HookDownUntil.ToString('o')) after a failure; skipped $skipped events" }
    if ($toasts.Count) {
        $title = if ($toasts.Count -gt 1) { "THOR traffic: $($toasts.Count) changes" } else { 'THOR traffic' }
        Show-Toast $title @(@($toasts[0]) + @(if ($toasts.Count -gt 1) { ($toasts | Select-Object -Skip 1) -join ' | ' }))
    }
    return $n
}
