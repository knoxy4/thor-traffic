# thor.ps1 module: board - the board model, the plain and coloured boards, the timeline, toasts and keys
# Dot-sourced by thor.ps1 into its own script scope, after the config and the profile are read; not runnable alone.
function Board-Model {
    $m = @{ now = [DateTime]::UtcNow }
    $script:JobsMemo = @{}
    try {
        $m.gpu = Get-Gpu 2; $m.leases = Get-Leases
        # The cop's passes each stand alone: one that throws skips only itself. Without a process list the cop and the reaper
        # skip the frame (they would judge an empty box); cap, preempt, alarm, dispatch and sinks still run.
        $m.procsOk = $true
        try { $m.procs = Get-Procs } catch { if (-not $script:CopOn) { throw }; $m.procs = @(); $m.procsOk = $false; Cop-Err 'procs' $_ }
        if ($script:CopOn -and $m.procsOk) {
            try {
                $cp = Cop-Pass $m.procs $m.leases
                if ($cp.killed.Count) { $script:CopKills += $cp.killed.Count; Start-Sleep -Milliseconds 800; $m.procs = Get-Procs; $m.gpu = Get-Gpu 2 }
            } catch { Cop-Err 'cop' $_ }
        }
        if ($script:CopOn -and $m.procsOk) { try { if ((Reap-Pass $m.procs $m.leases $m.gpu).Count) { $m.leases = Get-Leases } } catch { Cop-Err 'reap' $_ } }
        if ($script:CopOn) { try { if (@(Cap-Pass $m.leases).Count) { $m.leases = Get-Leases; $m.procs = Get-Procs } } catch { Cop-Err 'cap' $_ } }
        if ($script:CopOn) { try { if (@(Preempt-Pass $m.leases).Count) { $m.leases = Get-Leases; $m.procs = Get-Procs } } catch { Cop-Err 'preempt' $_ } }
        if ($script:CopOn) { try { if (@(Alarm-Pass $m.leases).Count) { $m.leases = Get-Leases } } catch { Cop-Err 'alarm' $_ } }
        if ($script:CopOn) { try { if ((Dispatch-Pass).Count) { $m.leases = Get-Leases } } catch { Cop-Err 'dispatch' $_ } }
        if ($script:CopOn) { try { [void](Sink-Pass) } catch { Cop-Err 'sink' $_ } }
        $m.cov = Coverage $m.procs $m.leases
        $m.reasons = Quiet-Reasons $m.gpu $m.procs $m.leases
        $m.queues = @{}; foreach ($n in $Names) { $m.queues[$n] = @(Status-Queue $n $m.leases[$n]) }
        $m.log = Read-LogTail $LogLines
        $m.strikes = Strikes-Today
    } finally { $script:JobsMemo = $null }
    return $m
}
function Cop-Text {
    if ($script:CopOn) { return "on in this window ($(if ($CopLenient) { 'lenient' } else { 'strict' })): stops agent -game/packaged runs without the gpu lease after $CopGraceSec s (stopped: $($script:CopKills))" }
    if ($script:CopNote) { return $script:CopNote }
    return 'off (-NoCop)'
}
function Board-Lines($M) {
    # Plain frame (for -Once, -Plain and consoles without colour codes) as @{t=text; c=color} rows.
    $rows = New-Object Collections.Generic.List[object]
    function Row([string]$T, [string]$C = 'Gray') { $rows.Add(@{ t = $T; c = $C }) }
    $now = $M.now; $gpu = $M.gpu; $reasons = $M.reasons
    Row ("THOR TRAFFIC   {0}   refresh {1} s   Ctrl+C quits" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Every) 'White'
    if ($gpu) {
        $f = [Math]::Min([double]1, [double]$gpu.usedMB / [Math]::Max([double]1, [double]$gpu.totalMB)); $n = [int][Math]::Round($f * 20)
        Row ("GPU  {0,4:N1} / {1:N1} GB  [{2}{3}]  {4,3} % busy      Quiet GPU: {5}" -f ($gpu.usedMB / 1024), ($gpu.totalMB / 1024), ('#' * $n), ('-' * (20 - $n)), $gpu.util, $(if ($reasons.Count) { 'NO' } else { 'yes' })) $(if ($reasons.Count) { 'Yellow' } else { 'Green' })
    } else { Row 'GPU  no nvidia-smi reading' 'Yellow' }
    Row "GPU COP: $(Cop-Text)" $(if ($script:CopOn) { 'Magenta' } else { 'DarkGray' })
    if ($M.strikes.Count) { Row ("STRIKES today (runs stopped + C++ builds without the lease): " + (($M.strikes.Keys | ForEach-Object { "$_ x$($M.strikes[$_])" }) -join ', ')) 'Red' }
    Row ('-' * 100) 'DarkGray'
    foreach ($n in $Names) {
        $x = $M.leases[$n]; $L = $x.lease; $q = $M.queues[$n]
        if ($x.state -eq 'live') {
            Row ("{0,-7} {1}{2}" -f $n.ToUpper(), $L.by, $(if ($L.note) { "  '$($L.note)'" } else { '' })) 'Cyan'
            $bits = @("since $(Local-Hm $L.taken)"); $c = 'Gray'
            if ($L.eta) {
                $eta = To-Utc $L.eta
                if ($eta -gt $now) { $bits += "done ~$(Local-Hm $eta) ($(In-Min $eta))" } else { $bits += "PAST its estimate by $([int]($now - $eta).TotalMinutes)m (est $($L.est)m)"; $c = 'Red' }
            }
            $bits += if ((To-Utc $L.until) -gt [DateTime]::UtcNow) { "expires $(Local-Hm $L.until) ($(In-Min (To-Utc $L.until)))" } else { "past its expiry $(In-Min (To-Utc $L.until)), held by its running process" }
            if ($L.pid) { $bits += "tied to pid $($L.pid)" }
            Row ('        ' + ($bits -join '  |  ')) $c
        } else {
            $first = Queue-First $q
            $kept = if ($first) { "  - kept for $($first.by), first in line, until $(Local-Hm $first.until)" } else { '' }
            $tail = if ($x.state -ne 'none') { "  ($($L.by)'s lease $($x.state))" } else { '' }
            Row ("{0,-7} free{1}{2}" -f $n.ToUpper(), $kept, $tail) $(if ($first) { 'Yellow' } else { 'Green' })
        }
        $k = 0
        foreach ($w in $q) {
            $k++; $back = To-Utc $w.nextCheck; $late = $back -lt $now
            $when = if ($w.parked) { "stands aside: $(Park-Text $w)" } elseif ($late) { "LATE: checks back by $(Local-Hm $back), drops at $(Local-Hm $w.until)" } else { "checks back $(Local-Hm $back) ($(In-Min $back))" }
            Row ("    {0}. {1,-6} {2,-34} ~{3,3}m   starts ~{4} ({5})   {6}" -f $k, $w.by, $(if ($w.note) { "'$(Short $w.note 32)'" } else { '' }), [int][double]$w.est, (Local-Hm $w.start), (In-Min (To-Utc $w.start)), $when) $(if ($late) { 'Red' } else { 'Yellow' })
        }
    }
    Row ('-' * 100) 'DarkGray'
    Row 'RUNNING' 'White'
    if ($M.procs.Count -eq 0) { Row '  nothing on the watch list: no editor, game, LLM, image generation or build' 'DarkGray' }
    foreach ($p in ($M.procs | Where-Object { $_.kind -notin $BuildKinds })) {
        $tg = Run-Tag $p $M.cov
        Row ("  {0,-10} {1,6}  {2,-12} {3}" -f $p.kind, $p.pid, $(if ($tg.t) { "[$($tg.t)]" } else { '' }), $p.cmd) $(if ($tg.k -eq 'bad') { 'Red' } else { 'Gray' })
    }
    foreach ($bg in (Build-Groups $M.procs $M.cov)) {
        Row ("  {0,-10} {1,6}  {2,-12} {3}" -f $bg.label, '', "[$($bg.tag.t)]", $bg.names) $(if ($bg.tag.k -eq 'bad') { 'Red' } else { 'Gray' })
    }
    if ($reasons.Count) { Row 'NOT QUIET (what a timing run would wait on)' 'Yellow'; foreach ($r in $reasons) { Row "  - $r" 'Yellow' } }
    else { Row 'QUIET: a timing run could start now' 'Green' }
    Row ('-' * 100) 'DarkGray'
    Row "RECENT  ($LogFile)" 'White'
    if (-not $M.log.Count) { Row '  (no log yet)' 'DarkGray' }
    foreach ($e in $M.log) {
        $c = switch -Regex ($e.verb) { '^take|^renew' { 'Cyan' } '^queue' { 'Yellow' } '^dequeue|^lapse|forced|^cop|^reap|^park-long|^job-overrun|^over-cap' { 'Red' } default { 'Gray' } }
        Row ("  {0}  {1,-8} {2,-7} {3,-7} {4}" -f $e.t, $e.verb, $e.lease, $e.by, $e.rest) $c
    }
    return , $rows
}
function Show-Board($Rows) {
    $w = 120; try { $w = [Math]::Max(40, [Console]::WindowWidth - 1) } catch {}
    foreach ($r in $Rows) {
        $t = [string]$r.t; if ($t.Length -gt $w) { $t = $t.Substring(0, $w - 1) + '>' }
        Write-Host $t -ForegroundColor $r.c
    }
}
# ---- the coloured board (Windows Terminal, pwsh, any console with VT codes) ---------------------------------------------
$script:E = [char]27; $script:R0 = "$([char]27)[0m"
function Fg([int]$r, [int]$g, [int]$b) { "$($script:E)[38;2;$r;$g;$($b)m" }
function Bg([int]$r, [int]$g, [int]$b) { "$($script:E)[48;2;$r;$g;$($b)m" }
$script:K = @{
    dim = (Fg 118 126 138); txt = (Fg 214 219 226); hi = "$([char]27)[1m" + (Fg 245 247 250)
    cyan = (Fg 92 204 222); green = (Fg 102 212 138); amber = (Fg 242 188 74); red = (Fg 244 104 94)
    magenta = (Fg 204 140 236); blue = (Fg 116 172 248); orange = (Fg 246 152 76)
    ink = (Fg 18 20 24); hdr = (Bg 34 39 48); title = (Bg 58 110 178)
    bcyan = (Bg 92 204 222); bgreen = (Bg 102 212 138); bamber = (Bg 242 188 74); bred = (Bg 244 104 94)
    bblue = (Bg 116 172 248); bmag = (Bg 204 140 236); bgrey = (Bg 92 100 112); borange = (Bg 246 152 76)
}
$script:Ch = @{ h = [string][char]0x2500; full = [string][char]0x2588; light = [string][char]0x2591; dot = [string][char]0x25CF; arr = [string][char]0x25B8; mid = [string][char]0x00B7 }
# A segment is a hashtable (t = text, s = style codes): hashtables never unroll in @() or +=, so a row stays a flat list.
function Seg([string]$T, [string]$S = '') { return @{ t = $T; s = $S } }
function Pill([string]$T, [string]$BgStyle) { return @{ t = " $T "; s = ("$($script:E)[1m" + $script:K.ink + $BgStyle) } }
function Bar([double]$Frac, [int]$N, [string]$Style) {
    $f = [Math]::Max(0, [Math]::Min($N, [int][Math]::Round($Frac * $N)))
    return @((Seg ($script:Ch.full * $f) $Style), (Seg ($script:Ch.light * ($N - $f)) $script:K.dim))
}
function Level-Style([double]$Frac) { if ($Frac -ge 0.8) { $script:K.red } elseif ($Frac -ge 0.5) { $script:K.amber } else { $script:K.green } }
function Render-Row($Row, [int]$W) {
    $sb = New-Object Text.StringBuilder; $vis = 0
    foreach ($s in $Row.s) {
        $t = [string]$s.t
        if ($vis + $t.Length -gt $W) { $t = $t.Substring(0, [Math]::Max(0, $W - $vis)) }
        if ($t.Length) { [void]$sb.Append($s.s).Append($t).Append($script:R0); $vis += $t.Length }
        if ($vis -ge $W) { break }
    }
    if ($Row.fill -and $vis -lt $W) { [void]$sb.Append($Row.fill).Append(' ' * ($W - $vis)).Append($script:R0) }
    [void]$sb.Append("$($script:E)[K")
    return $sb.ToString()
}
function Short-Reason([string]$R) {
    if ($R -match '^gpu lease: (\S+)') { return "gpu lease $($Matches[1])" }
    if ($R -match '^([\d.]+ GB) video memory') { return "$($Matches[1]) VRAM" }
    if ($R -match '^GPU (\d+) % busy') { return "$($Matches[1])% busy" }
    if ($R -match '^-game run: pid (\d+)') { return "-game pid $($Matches[1])" }
    if ($R -match '^packaged game: \S+ pid (\d+)') { return "packaged pid $($Matches[1])" }
    if ($R -match '^commandlet: pid (\d+)') { return "commandlet pid $($Matches[1])" }
    if ($R -match '^editor open') { return 'editor open' }
    if ($R -match '^local LLM') { return 'LLM loaded' }
    if ($R -match '^image generation') { return 'imagegen running' }
    if ($R -match '^build work: (\S+)') { return "build: $($Matches[1] -replace '\.exe$', '')" }
    return $R
}
function Ansi-Rows($M, [int]$Width, [int]$Height) {
    # Variable names here never reuse $k/$w/$h: PowerShell names ignore case, so they would hit $K and the typed params.
    $K = $script:K; $Ch = $script:Ch; $now = $M.now
    $rows = New-Object Collections.Generic.List[object]
    function Add($Segs, [string]$Fill = '') { $rows.Add(@{ s = $Segs; fill = $Fill }) }
    function Rule([string]$Name) { Add @((Seg " $Name " $K.hi), (Seg ($Ch.h * 200) $K.dim)) }
    # header
    $cop = if ($script:CopOn) { @((Pill $(if ($CopLenient) { 'COP ON lenient' } else { 'COP ON strict' }) $K.bgreen), (Seg "  stopped $($script:CopKills)  " ($K.txt + $K.hdr))) }
           elseif ($script:CopNote -match '^on') { @((Pill 'COP ON ELSEWHERE' $K.bgrey), (Seg '  ' $K.hdr)) }
           else { @((Pill 'COP OFF' $K.bred), (Seg '  ' $K.hdr)) }
    Add (@((Pill 'THOR TRAFFIC' $K.title), (Seg "   $(Get-Date -Format 'ddd HH:mm:ss')   " ($K.txt + $K.hdr)), (Seg "refresh $Every s   " ($K.dim + $K.hdr))) + $cop + @((Alert-Pill), (Seg '  ' $K.hdr))) $K.hdr
    Add @()
    # gpu
    $gpu = $M.gpu
    if ($gpu) {
        $vf = [double]$gpu.usedMB / [Math]::Max([double]1, [double]$gpu.totalMB); $uf = [double]$gpu.util / 100
        $q = if ($M.reasons.Count) { Pill 'NOT QUIET' $K.bamber } else { Pill 'QUIET' $K.bgreen }
        Add (@((Seg '  GPU   ' $K.hi)) + (Bar $vf 28 (Level-Style $vf)) + @((Seg ('  {0,4:N1} / {1:N1} GB' -f ($gpu.usedMB / 1024), ($gpu.totalMB / 1024)) $K.txt), (Seg '     LOAD ' $K.dim)) + (Bar $uf 12 (Level-Style $uf)) + @((Seg (' {0,3}%     ' -f $gpu.util) $K.txt), $q))
    } else { Add @((Seg '  GPU   ' $K.hi), (Seg 'no nvidia-smi reading' $K.amber)) }
    if ($M.reasons.Count) {
        $segs = @((Seg '        waiting on  ' $K.dim)); $i = 0
        foreach ($gr in @($M.reasons | ForEach-Object { Short-Reason $_ } | Group-Object)) {
            if ($i) { $segs += Seg "  $($Ch.mid)  " $K.dim }
            $segs += Seg $(if ($gr.Count -gt 1) { "$($gr.Name) x$($gr.Count)" } else { $gr.Name }) $K.amber; $i++
        }
        Add $segs
    }
    if ($M.strikes.Count) {
        $segs = @((Seg '  STRIKES ' $K.hi), (Pill ("{0} today" -f (@($M.strikes.Values) | Measure-Object -Sum).Sum) $K.bred), (Seg '  ' ''))
        $i = 0
        foreach ($who in $M.strikes.Keys) { if ($i) { $segs += Seg "  $($Ch.mid)  " $K.dim }; $segs += Seg $who $K.red; $segs += Seg " x$($M.strikes[$who])" $K.txt; $i++ }
        $segs += Seg '   runs stopped by the cop + C++ builds without the build lease' $K.dim
        Add $segs
    }
    Add @()
    # leases
    Rule 'LEASES'
    foreach ($n in $Names) {
        $x = $M.leases[$n]; $L = $x.lease; $q = $M.queues[$n]
        $name = Seg ('{0,-8}' -f $n.ToUpper()) $K.hi
        if ($x.state -eq 'live') {
            $eta = if ($L.eta) { To-Utc $L.eta } else { To-Utc $L.until }
            $over = $eta -le $now
            $st = if ($over) { Pill 'OVER' $K.bred } else { Pill 'HELD' $K.bcyan }
            Add @((Seg '  ' ''), (Seg "$($Ch.dot) " $(if ($over) { $K.red } else { $K.cyan })), $name, $st, (Seg '  ' ''), (Seg $L.by ($K.hi)), (Seg "   $(Short ([string]$L.note) 70)" $K.txt))
            $t0 = To-Utc $L.taken; $span = [Math]::Max(1, ($eta - $t0).TotalSeconds); $frac = ($now - $t0).TotalSeconds / $span
            $left = [int][Math]::Round(($eta - $now).TotalMinutes)
            $doneTxt = if ($over) { Seg ("  {0}m past its estimate" -f (-$left)) $K.red } else { Seg ("  done ~{0}" -f (Local-Hm $eta)) $K.txt }
            $leftTxt = if ($over) { Seg '' '' } else { Seg ("  ({0}m left)" -f $left) $K.dim }
            Add (@((Seg '              ' '')) + (Bar $frac 24 $(if ($over) { $K.red } else { $K.cyan })) + @($doneTxt, $leftTxt, (Seg $(if ((To-Utc $L.until) -gt [DateTime]::UtcNow) { "     expires $(Local-Hm $L.until)" } else { "     past expiry, process still runs" }) $K.dim), (Seg $(if ($L.pid) { "   pid $($L.pid)" } else { '' }) $K.dim)))
        } elseif ($first = Queue-First $q) {
            Add @((Seg '  ' ''), (Seg "$($Ch.dot) " $K.amber), $name, (Pill 'KEPT' $K.bamber), (Seg '  for ' $K.dim), (Seg $first.by $K.hi), (Seg "   first in line, until $(Local-Hm $first.until)" $K.dim))
        } else {
            Add @((Seg '  ' ''), (Seg "$($Ch.dot) " $K.green), $name, (Pill 'FREE' $K.bgreen), (Seg $(if (@($q).Count) { '  waiters stand aside: anyone can take it' } else { '  nobody waiting' }) $K.dim))
        }
        $qi = 0
        foreach ($qe in $q) {
            $qi++; $back = To-Utc $qe.nextCheck; $late = $back -lt $now; $start = To-Utc $qe.start
            $backSeg = if ($qe.parked) { Seg "aside: $(Park-Text $qe)" $K.cyan } elseif ($qe.job) { Seg 'AUTO: starts itself' $K.green } elseif ($late) { Seg "LATE, drops $(Local-Hm $qe.until)" $K.red } else { Seg (Local-Hm $back) $K.txt }
            Add @((Seg ('              {0} ' -f $qi) $K.dim), (Seg "$($Ch.arr) " $K.amber), (Seg ('{0,-6}' -f $qe.by) ($K.amber)), (Seg ('  {0,-36} ' -f (Short ([string]$qe.note) 36)) $K.txt),
                (Seg ('{0,5}' -f ('~' + [int][double]$qe.est + 'm')) $K.dim), (Seg '   starts ' $K.dim), (Seg (Local-Hm $start) $K.txt), (Seg (' ({0})' -f (In-Min $start)) $K.dim), (Seg $(if ($qe.job) { '   ' } else { '   back ' }) $K.dim), $backSeg)
        }
        if ($q.Count -or $x.state -eq 'live') { Add @() }
    }
    if ($rows[$rows.Count - 1].s.Count) { Add @() }
    # next 90 minutes, per lease
    Rule 'NEXT 90 MIN'
    foreach ($tlr in (Timeline-Rows $M $Width)) { $rows.Add($tlr) }
    Add @()
    # running
    Rule 'RUNNING'
    $kc = @{ editor = $K.bblue; game = $K.bmag; packaged = $K.bmag; commandlet = $K.bamber; llm = $K.borange; imagegen = $K.borange; build = $K.bgrey }
    $any = $false
    foreach ($p in ($M.procs | Where-Object { $_.kind -notin $BuildKinds })) {
        $any = $true; $tg = Run-Tag $p $M.cov
        $tag = switch ($tg.k) { 'ok' { Pill ('{0,-11}' -f $tg.t) $K.bgreen } 'human' { Pill ('{0,-11}' -f 'YOU') $K.bblue } 'unk' { Pill ('{0,-11}' -f 'UNKNOWN') $K.bamber } 'bad' { Pill ('{0,-11}' -f 'NO LEASE') $K.bred } default { Seg (' ' * 13) '' } }
        Add @((Seg '  ' ''), (Pill ('{0,-10}' -f $p.kind) $kc[$p.kind]), (Seg (' {0,6}  ' -f $p.pid) $K.dim), $tag, (Seg "  $($p.cmd)" $K.dim))
    }
    foreach ($bg in (Build-Groups $M.procs $M.cov)) {
        $any = $true
        $tag = switch ($bg.tag.k) { 'ok' { Pill ('{0,-11}' -f $bg.tag.t) $K.bgreen } 'bad' { Pill ('{0,-11}' -f 'NO LEASE') $K.bred } 'human' { Pill ('{0,-11}' -f 'YOU') $K.bblue } default { Pill ('{0,-11}' -f 'no lease') $K.bgrey } }
        Add @((Seg '  ' ''), (Pill ('{0,-10}' -f $bg.label) $kc.build), (Seg '         ' ''), $tag, (Seg "  $($bg.names)" $K.dim))
    }
    if (-not $any) { Add @((Seg '  nothing running: no editor, -game, commandlet, LLM, imagegen or build' $K.dim)) }
    Add @()
    # recent: as many as fit
    Rule 'RECENT'
    $room = [Math]::Max(3, $Height - $rows.Count - 2)
    $log = @($M.log | Select-Object -Last $room)
    if (-not $log.Count) { Add @((Seg '  (no lease events yet)' $K.dim)) }
    foreach ($e in $log) {
        $vc = switch -Regex ($e.verb) { '^take|^renew' { $K.cyan } '^release|^unqueue' { $K.green } '^queue' { $K.amber } '^dequeue|^lapse|forced|^cop|^reap|^park-long|^job-overrun|^over-cap' { $K.red } default { $K.txt } }
        Add @((Seg "  $($e.t)  " $K.dim), (Seg ('{0,-11}' -f $e.verb) $vc), (Seg ('{0,-7}' -f $e.lease) $K.txt), (Seg ('{0,-6}' -f $e.by) $K.hi), (Seg "  $($e.rest)" $K.dim))
    }
    Add @((Seg "  q quits  $($Ch.mid)  t alerts on/off  $($Ch.mid)  $(Show-Path $Dir)  $($Ch.mid)  -Plain for plain text  $($Ch.mid)  COP: $(Cop-Text)" $K.dim))
    if ($script:CopErr -and ([DateTime]::UtcNow - $script:CopErr.at).TotalMinutes -lt 2) { Add @((Seg "  COP ERROR  $($script:CopErr.msg)" $K.red)) }
    return , $rows
}
function Show-Ansi($M) {
    $w = 120; $h = 40
    try { $w = [Math]::Max(60, [Console]::WindowWidth - 1); $h = [Math]::Max(15, [Console]::WindowHeight - 1) } catch {}
    $rows = Ansi-Rows $M $w $h
    if ($rows.Count -gt $h) { $rows = @($rows | Select-Object -First $h) }
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append("$($script:E)[?25l$($script:E)[H")
    $i = 0; foreach ($r in $rows) { if ($i) { [void]$sb.Append("`n") }; [void]$sb.Append((Render-Row $r $w)); $i++ }
    [void]$sb.Append("$($script:E)[J")
    [Console]::Write($sb.ToString())
}
# ---- board extras: timeline, toasts, keys --------------------------------------------------------- ------------------------
$script:Al = @{ on = -not $NoToast; primed = $false; prev = @{}; over = @{}; late = @{}; bad = @{}
    logAt = ''; quietRun = 0; quietSaid = $true; pending = New-Object Collections.Generic.List[string]; shown = [DateTime]::MinValue; count = 0 }
$script:ToastApp = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
function Show-Path([string]$P) { if ($env:USERPROFILE -and $P.StartsWith($env:USERPROFILE, [StringComparison]::OrdinalIgnoreCase)) { return '~' + $P.Substring($env:USERPROFILE.Length) }; return $P }
function Who-Style([string]$Who) {
    # One background colour per name, the same on every row and every redraw.
    $pal = @($script:K.bcyan, $script:K.bmag, $script:K.bblue, $script:K.borange, $script:K.bgreen, $script:K.bamber)
    $sum = 0; foreach ($c in $Who.ToCharArray()) { $sum += [int]$c }
    return $pal[$sum % $pal.Count]
}
function Timeline-Rows($M, [int]$Wid) {
    # Next 90 minutes per lease: the holder until the queue expects it done (Free-At), then
    # each waiter from its expected start for its estimate. Bold = holds it now; plain = waiting.
    $KK = $script:K; $now = $M.now; $span = 90
    $cols = [Math]::Max(30, $Wid - 12); $perCol = $span / $cols
    $out = New-Object Collections.Generic.List[object]
    $ruler = (' ' * $cols).ToCharArray()
    for ($mm = 0; $mm -lt $span; $mm += 15) {
        $c = [int][Math]::Floor($mm / $perCol)
        $lab = if ($mm -eq 0) { "$([char]0x25BC)now" } else { "$([char]0x2502)" + $now.AddMinutes($mm).ToLocalTime().ToString('HH:mm') }
        if ($c + $lab.Length -gt $cols) { $c = $cols - $lab.Length }
        for ($i = 0; $i -lt $lab.Length; $i++) { $ruler[$c + $i] = $lab[$i] }
    }
    $out.Add(@{ s = @((Seg '          ' ''), (Seg (-join $ruler) $KK.dim)); fill = '' })
    foreach ($n in $Names) {
        $x = $M.leases[$n]; $spans = @()
        if ($x.state -eq 'live') {
            $L = $x.lease
            $end = Free-At $L 'live'
            $spans += @{ who = [string]$L.by; a = $now; b = $end; held = $true }
        }
        foreach ($qe in @($M.queues[$n])) {
            if (-not $qe) { continue }
            $a = To-Utc $qe.start; if ($a -lt $now) { $a = $now }
            $spans += @{ who = [string]$qe.by; a = $a; b = $a.AddMinutes([Math]::Max(1, [double]$qe.est)); held = $false }
        }
        $cells = New-Object 'int[]' $cols; for ($i = 0; $i -lt $cols; $i++) { $cells[$i] = -1 }
        for ($si = 0; $si -lt $spans.Count; $si++) {
            $c0 = [int][Math]::Floor(($spans[$si].a - $now).TotalMinutes / $perCol)
            $c1 = [int][Math]::Ceiling(($spans[$si].b - $now).TotalMinutes / $perCol)
            for ($c = [Math]::Max(0, $c0); $c -lt [Math]::Min($cols, $c1); $c++) { if ($cells[$c] -lt 0) { $cells[$c] = $si } }
        }
        $segs = @((Seg ('  {0,-8}' -f $n.ToUpper()) $KK.hi))
        $i = 0
        while ($i -lt $cols) {
            $own = $cells[$i]; $j = $i; while ($j -lt $cols -and $cells[$j] -eq $own) { $j++ }
            $len = $j - $i
            if ($own -lt 0) {
                $free = if ($i -eq 0 -and $len -ge 6) { 'free' + ($script:Ch.mid * ($len - 4)) } else { $script:Ch.mid * $len }
                $segs += Seg $free $KK.dim
            } else {
                $sp = $spans[$own]; $lab = " $($sp.who)"
                $txt = if ($lab.Length -ge $len) { $lab.Substring(0, $len) } else { $lab + (' ' * ($len - $lab.Length)) }
                $st = $KK.ink + (Who-Style $sp.who); if ($sp.held) { $st = "$($script:E)[1m" + $st }
                $segs += @{ t = $txt; s = $st }
            }
            $i = $j
        }
        $out.Add(@{ s = $segs; fill = '' })
    }
    return , $out
}
function Alert-Pill {
    $al = $script:Al
    if (-not $al.on) { return (Pill 'ALERTS OFF' $script:K.bgrey) }
    return (Pill $(if ($al.count) { "ALERTS ON $($al.count)" } else { 'ALERTS ON' }) $script:K.bblue)
}
function Show-Toast([string]$Title, [string[]]$Lines) {
    # A Windows toast through Windows PowerShell 5.1 (pwsh 7 has no WinRT); no window, nothing waited on.
    $tx = @($Title) + @($Lines | Select-Object -First 2) | ForEach-Object { '<text>' + [Security.SecurityElement]::Escape([string]$_) + '</text>' }
    $xml = '<toast><visual><binding template="ToastGeneric">' + ($tx -join '') + '</binding></visual></toast>'
    # The XML goes in as base64, never as a string literal: PowerShell ends a '...' string at a curly quote too, so a note could run as code.
    $code = "[Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null; " +
        "[Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null; " +
        "`$x = New-Object Windows.Data.Xml.Dom.XmlDocument; `$x.LoadXml([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('" + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($xml)) + "'))); " +
        "[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('$($script:ToastApp)').Show((New-Object Windows.UI.Notifications.ToastNotification `$x))"
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
    $psi = [Diagnostics.ProcessStartInfo]::new((Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'), "-NoProfile -NonInteractive -EncodedCommand $enc")
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    try { [void][Diagnostics.Process]::Start($psi) } catch {}
}
function Watch-Alerts($M) {
    # Compares this pass with the last and toasts what changed. The first pass only primes.
    $al = $script:Al; $ev = New-Object Collections.Generic.List[string]; $now = $M.now
    $liveOver = @{}; $liveLate = @{}
    foreach ($n in $Names) {
        $x = $M.leases[$n]; $up = $n.ToUpper()
        $cur = if ($x.state -eq 'live') { [string]$x.lease.by } else { '' }
        $was = [string]$al.prev[$n]
        if ($cur -ne $was) {
            $nt = if ($cur) { "  '$(Short ([string]$x.lease.note) 60)'" } else { '' }
            if ($cur -and $was) { $ev.Add("$up lease: $was -> $cur$nt") }
            elseif ($cur) { $ev.Add("$up lease taken by $cur$nt") }
            else { $ev.Add("$up lease is free (was $was's)") }
        }
        $al.prev[$n] = $cur
        if ($cur) {
            $eta = if ($x.lease.eta) { To-Utc $x.lease.eta } else { To-Utc $x.lease.until }
            $ok = "$n|$cur|$($x.lease.taken)"; $liveOver[$ok] = 1
            if ($eta -le $now -and -not $al.over.ContainsKey($ok)) { $al.over[$ok] = 1; $ev.Add("$up lease: $cur is past its estimate") }
        }
        foreach ($qe in @($M.queues[$n])) {
            if (-not $qe -or $qe.job) { continue }
            $lk = "$n|$($qe.by)|$($qe.nextCheck)"; $liveLate[$lk] = 1
            if ((To-Utc $qe.nextCheck) -lt $now -and -not $al.late.ContainsKey($lk)) { $al.late[$lk] = 1; $ev.Add("$up queue: $($qe.by) is LATE checking back (drops at $(Local-Hm $qe.until))") }
        }
    }
    # lease.log: stops, strikes, lapses, drops
    if (Test-Path -LiteralPath $LogFile) {
        foreach ($ln in @(Get-Content -LiteralPath $LogFile -Tail 40 -ErrorAction SilentlyContinue)) {
            if ($ln -notmatch '^(\S+Z) (\S+)') { continue }
            $ts = $Matches[1]; $vb = $Matches[2]
            # Second-resolution stamps: several lines share one, so a line at the last second seen is new unless it was seen.
            $cmp = [string]::CompareOrdinal($ts, $al.logAt)
            if ($cmp -lt 0) { continue }
            if ($cmp -eq 0 -and $al.logSeen -and $al.logSeen.Contains($ln)) { continue }
            if ($cmp -gt 0) { $al.logAt = $ts; $al.logSeen = New-Object 'Collections.Generic.HashSet[string]' }
            [void]$al.logSeen.Add($ln)
            if ($vb -match '^(cop-kill|strike|lapse|dequeue|dispatch|job-|over-cap|reestimate|reap|idle-warn|park-long|gate-error)' -or $ln -match ' forced') { $ev.Add((Short ("$vb " + ($ln -replace '^\S+ \S+ ', '')) 160)) }
        }
    }
    # Keys for leases, waiters and runs that are gone go too, or a board left open for weeks grows without end.
    foreach ($k in @($al.over.Keys)) { if (-not $liveOver.ContainsKey($k)) { $al.over.Remove($k) } }
    foreach ($k in @($al.late.Keys)) { if (-not $liveLate.ContainsKey($k)) { $al.late.Remove($k) } }
    if ($M.procsOk -ne $false) {
        $liveRun = @{}; foreach ($p in @($M.procs)) { $liveRun["$($p.pid)|$($p.started)"] = 1 }
        foreach ($k in @($al.bad.Keys)) { if (-not $liveRun.ContainsKey($k)) { $al.bad.Remove($k) } }
    }
    # runs no lease covers
    foreach ($p in @($M.procs)) {
        if ((Run-Tag $p $M.cov).k -ne 'bad') { continue }
        $bk = "$($p.pid)|$($p.started)"
        if (-not $al.bad.ContainsKey($bk)) { $al.bad[$bk] = 1; $ev.Add("NO LEASE: $($p.kind) pid $($p.pid)  $(Short ([string]$p.cmd) 80)") }
    }
    # quiet GPU, two passes in a row
    if ($M.reasons.Count) { $al.quietRun = 0; $al.quietSaid = $false }
    else { $al.quietRun++; if ($al.quietRun -ge 2 -and -not $al.quietSaid) { $al.quietSaid = $true; $ev.Add('GPU is quiet: a timing run could start now') } }
    if (-not $al.primed) { $al.primed = $true; $al.quietSaid = -not $M.reasons.Count; $ev.Clear() }
    if ($ev.Count) { $al.count += $ev.Count; if ($al.on) { foreach ($e1 in $ev) { $al.pending.Add($e1) } } }
    # at most one toast per 8 s; what piles up goes out together
    if ($al.pending.Count -and ([DateTime]::UtcNow - $al.shown).TotalSeconds -ge 8) {
        $items = @($al.pending); $al.pending.Clear(); $al.shown = [DateTime]::UtcNow
        $title = if ($items.Count -gt 1) { "THOR traffic: $($items.Count) changes" } else { 'THOR traffic' }
        $more = if ($items.Count -gt 2) { @($items[1], "+$($items.Count - 2) more: " + (($items | Select-Object -Skip 2) -join ' | ')) } else { @($items | Select-Object -Skip 1) }
        Show-Toast $title (@($items[0]) + $more)
    }
}
function Wait-Keys([int]$Sec) {
    # Sleeps up to $Sec while polling the keyboard. q or Esc: $true (quit); t: alerts on/off.
    $until = [DateTime]::UtcNow.AddSeconds($Sec)
    while ([DateTime]::UtcNow -lt $until) {
        $ki = $null
        try { if ([Console]::KeyAvailable) { $ki = [Console]::ReadKey($true) } } catch {}
        if ($ki) {
            if ($ki.Key -eq [ConsoleKey]::Escape -or $ki.KeyChar -eq 'q' -or $ki.KeyChar -eq 'Q') { return $true }
            if ($ki.KeyChar -eq 't' -or $ki.KeyChar -eq 'T') { $script:Al.on = -not $script:Al.on; if (-not $script:Al.on) { $script:Al.pending.Clear() }; return $false }
        }
        Start-Sleep -Milliseconds 200
    }
    return $false
}
