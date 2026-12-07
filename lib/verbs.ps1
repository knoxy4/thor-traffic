# thor.ps1 module: verbs - one function that runs the verb; thor.ps1 calls it with a dot, so it runs in the script scope
# Dot-sourced by thor.ps1 into its own script scope, after the config and the profile are read; not runnable alone.
# Called as ". Invoke-Verb": its assignments, exit and return act as if this switch sat in thor.ps1 itself.
function Invoke-Verb {
    switch ($Verb) {
        'status' {
            $gpu = Get-Gpu; $procs = Get-Procs; $leases = Get-Leases
            $items = Quiet-Items $gpu $procs $leases
            $reasons = @($items | ForEach-Object { $_.text })
            if ($Json) {
                $lj = [ordered]@{}; $qj = [ordered]@{}
                foreach ($n in $Names) { $lj[$n] = $leases[$n]; $qj[$n] = @(Status-Queue $n $leases[$n]) }
                [ordered]@{
                    at = Now-Iso; profile = [string]$Traits.name; gpu = $gpu
                    leases = $lj
                    queues = $qj
                    procs = [object[]]@($procs); quiet = ($reasons.Count -eq 0); reasons = [object[]]@($reasons); reasonItems = [object[]]$items.ToArray()
                } | ConvertTo-Json -Depth 5
                exit 0
            }
            $g = if ($gpu) { '{0:N1} / {1:N1} GB video memory, {2} % busy' -f ($gpu.usedMB / 1024), ($gpu.totalMB / 1024), $gpu.util } else { 'no nvidia-smi reading' }
            Write-Host "THOR $(Get-Date -Format 'yyyy-MM-dd HH:mm')  $g"
            Write-Host 'Leases'
            foreach ($n in $Names) {
                $x = $leases[$n]
                if ($x.state -eq 'live') { Write-Host ('  {0,-7} {1}' -f $n, (Describe-Lease $x.lease)) -ForegroundColor Cyan }
                elseif ($x.state -eq 'none') { Write-Host ('  {0,-7} free' -f $n) }
                else { Write-Host ('  {0,-7} free ({1}''s lease {2})' -f $n, $x.lease.by, $x.state) }
                $k = 0
                foreach ($w in (Status-Queue $n $x)) {
                    $k++
                    $lab = if ($k -eq 1) { 'queue:' } else { '' }
                    $line = '          {0,-6} {1}. {2}{3} ~{4} min, expected start {5}, checks back by {6}' -f $lab, $k, $w.by, $(if ($w.note) { " '$($w.note)'" } else { '' }), $w.est, (Local-Hm $w.start), (Local-Hm $w.nextCheck)
                    if ($w.parked) { $line += "; stands aside, $(Park-Text $w), so the lease isn't kept for it" }
                    Write-Host $line -ForegroundColor Yellow
                }
            }
            Write-Host 'Running'
            if ($procs.Count -eq 0) { Write-Host '  nothing on the watch list: no editor, game, LLM, image generation or build' }
            $leasedPids = @(); foreach ($n in $Names) { $l = $leases[$n]; if ($l.state -eq 'live') { $leasedPids += @($l.lease.pid, $l.lease.childPid) | Where-Object { $_ } } }
            $builds = @($procs | Where-Object { $_.kind -in $BuildKinds })
            foreach ($p in ($procs | Where-Object { $_.kind -notin $BuildKinds })) {
                $tag = ''
                if ($leasedPids -contains $p.pid) { $tag = '  [leased]' }
                elseif ($p.kind -in $FreeKinds) { $tag = '  [lease-free]' }
                else {
                    # The lease this kind needs, by the profile: the card lease for what the cop stops, else a lease whose strike or covers names it.
                    $want = if ($p.kind -in @($Traits.leases[$CardLease].enforce)) { $CardLease } else { [string]($Names | Where-Object { $p.kind -in @($Traits.leases[$_].strike) -or $p.kind -in @($Traits.leases[$_].covers) } | Select-Object -First 1) }
                    if ($want -and $leases[$want].state -ne 'live') { $tag = "  [no $want lease]" }
                }
                Write-Host ('  {0,-10} {1,6}  {2}{3}' -f $p.kind, $p.pid, $p.cmd, $tag)
            }
            if ($builds.Count) {
                $names = ($builds | Group-Object name | ForEach-Object { "$($_.Name) x$($_.Count)" }) -join ', '
                $bl = [string]($Names | Where-Object { @($Traits.leases[$_].busyCpp | Where-Object { $_ -in @($builds | ForEach-Object { $_.kind }) }).Count } | Select-Object -First 1)
                $tag = if ($bl -and $leases[$bl].state -ne 'live' -and @($builds | Where-Object { $_.cpp }).Count) { "  [C++ build, no $bl lease]" } else { '' }
                Write-Host ('  {0,-10} {1}{2}' -f 'build', $names, $tag)
            }
            if ($reasons.Count -eq 0) { Write-Host 'Quiet GPU: yes' -ForegroundColor Green }
            else { Write-Host "Quiet GPU: no - $($reasons -join '; ')" -ForegroundColor Yellow }
            exit 0
        }
        'take' {
            Need-By; Need-Lease
            if ($HolderPid -and -not (Get-Process -Id $HolderPid -ErrorAction SilentlyContinue)) { Fail "-HolderPid $HolderPid is not running" }
            if ($HolderPid -and -not (Pid-Stamp $HolderPid)) { Say "note: pid $HolderPid's start time can't be read, so a reused pid can't be told apart; the lease keeps its expiry" Yellow }
            $min = Lease-Minutes $Lease
            $deadline = [DateTime]::UtcNow.AddMinutes($TimeoutMin)
            $lastSaid = [DateTime]::MinValue
            while ($true) {
                try { $res = Try-Take $Lease $min $HolderPid }
                catch {
                    if (-not $Wait -or [DateTime]::UtcNow -ge $deadline) { throw }
                    Say "look failed, trying again: $($_.Exception.Message)" Yellow; Start-Sleep -Seconds 5; continue
                }
                if ($res.clash) { Fail $res.msg 2 }
                if ($res.ok -and $res.nested) { Say "$Lease is covered: you run under $($res.cur.by)'s lease (pid $($res.cur.pid)), so its work is yours too. Nothing taken; nothing to release." Green; exit 0 }
                if ($res.ok) {
                    $what = if ($res.renewed) { 'renewed' } else { 'taken' }
                    Say "$Lease $what by $(Describe-Lease $res.cur)" Green
                    if (@($Traits.leases[$Lease].busyCpp).Count -and @(Get-Procs | Where-Object { $_.kind -eq 'editor' }).Count) {
                        Say 'note: an editor is open; close it before a source rebuild (save or check dirty packages first)' Yellow
                    }
                    exit 0
                }
                if (-not $Wait) { Fail (Wait-Text $res $Lease) 2 }
                if ([DateTime]::UtcNow -ge $deadline) { [void](Do-Unqueue $Lease); Fail "gave up after $TimeoutMin min and left the queue; $(Wait-Text $res $Lease)" 2 }
                if (([DateTime]::UtcNow - $lastSaid).TotalSeconds -ge 60) { Say "waiting: $(Wait-Text $res $Lease)" Yellow; $lastSaid = [DateTime]::UtcNow }
                Start-Sleep -Seconds 5
            }
        }
        'renew' {
            Need-By; Need-Lease
            $cur = Read-Lease $Lease
            if ($cur -and $cur.by -ne $By -and (Lease-State $cur) -eq 'live' -and (Under-Lease $cur)) { Say "$Lease is $($cur.by)'s and you run under it (nested): renew it as $($cur.by)" Green; exit 0 }
            if (-not $cur -or $cur.by -ne $By) { Fail "you ($By) don't hold $Lease; take it instead" 2 }
            $res = Try-Take $Lease (Lease-Minutes $Lease) ([int]$(if ($HolderPid) { $HolderPid } elseif ($cur.pid -and (Lease-State $cur) -eq 'live') { $cur.pid } else { 0 }))
            if ($res.clash) { Fail $res.msg 2 }
            if (-not $res.ok) { Fail "$Lease lapsed and went on: $(Wait-Text $res $Lease)" 2 }
            Say "$Lease renewed: $(Describe-Lease $res.cur)" Green
            if ($res.oldEta -and [Math]::Abs(((To-Utc $res.cur.eta) - $res.oldEta).TotalMinutes) -ge 1) {
                Say "re-estimated: done ~$(Local-Hm $res.cur.eta) (was $(Local-Hm $res.oldEta)); $($res.waiting) waiting in its queue see the new time when they check back" Cyan
            }
            exit 0
        }
        'release' {
            Need-By; Need-Lease
            $res = Do-Release $Lease
            if (-not $res.ok) { Fail "$Lease is held by $(Describe-Lease $res.cur); -Force only if that holder is gone" 2 }
            Say $res.msg Green
            exit 0
        }
        'cop' {
            $script:CopMutex = New-Object Threading.Mutex($false, "Global\$($script:MutexBase)_cop")
            if (-not (Take-Mutex $script:CopMutex)) {
                if (-not $CopWait) { Fail 'another cop is already running (a watch window or a cop task)' 2 }
                # The logon task's cop: wait for a watch window's cop to close, then take over.
                Say 'another cop is on; waiting to take over when it stops' DarkGray
                while (-not (Take-Mutex $script:CopMutex)) { Start-Sleep -Seconds 5 }
            }
            Say "GPU cop on (every $Every s, grace $CopGraceSec s); Ctrl+C stops it" Magenta
            while ($true) {
                $procs = $null
                try { $procs = @(Get-Procs); $cp = Cop-Pass $procs (Get-Leases); foreach ($k in $cp.killed) { Say "stopped pid $($k.pid): $($k.cmd)" Red } } catch { Say "cop pass failed: $($_.Exception.Message)" Yellow }
                # No process list means no judging who is idle.
                if ($null -ne $procs) { try { foreach ($rp in (Reap-Pass $procs (Get-Leases) $gpu)) { Say "released $($rp.lease) from $($rp.by): $($rp.why)" Yellow } } catch { Say "reap pass failed: $($_.Exception.Message)" Yellow } }
                try { foreach ($cj in (Cap-Pass (Get-Leases))) { Say "$(if ($cj.stopped) { 'stopped' } else { 'over its cap, not stopped:' }) job $($cj.job): $($cj.why)" Red } } catch { Say "cap pass failed: $($_.Exception.Message)" Yellow }
                try { foreach ($pj in (Preempt-Pass (Get-Leases))) { Say "preempted job $($pj.job) ($($pj.why)); queued again as $($pj.again)" Yellow } } catch { Say "preempt pass failed: $($_.Exception.Message)" Yellow }
                try { foreach ($ca in (Alarm-Pass (Get-Leases))) { Say "over its cap, not stopped: $($ca.by)'s $($ca.lease) lease$(if ($ca.job) { " (job $($ca.job))" }): $($ca.why)" Red } } catch { Say "alarm pass failed: $($_.Exception.Message)" Yellow }
                try { foreach ($dj in (Dispatch-Pass)) { Say "dispatched $($dj.id): $($dj.exe) $($dj.args)$(if ($dj.lease -eq $CardLease) { " (cap ~$(Local-Hm (Job-CapAt $dj)))" })" Cyan } } catch { Say "dispatch pass failed: $($_.Exception.Message)" Yellow }
                try { [void](Sink-Pass) } catch { Say "sink pass failed: $($_.Exception.Message)" Yellow }
                if ($Once) { exit 0 }
                Start-Sleep -Seconds ([Math]::Max(2, $Every))
            }
        }
        'watch' {
            $script:CopKills = 0; $script:CopOn = $false; $script:CopNote = ''
            if ($Fixture) { $NoCop = $true; $NoToast = $true; $script:Al.on = $false }   # a replay never stops real processes
            if ($Frame) {
                # One coloured frame on stdout, then exit: for docs, screenshots and CI.
                try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
                $probe = New-Object Threading.Mutex($false, "Global\$($script:MutexBase)_cop")
                if ($Fixture) { $script:CopNote = 'on in another window or task' }
                elseif (Take-Mutex $probe) { $probe.ReleaseMutex(); $script:CopNote = 'off: no watch window or cop task is running' } else { $script:CopNote = 'on in another window or task' }
                $probe.Dispose()
                $bm = Board-Model
                if ($Plain) { $bl = Board-Lines $bm; [Console]::Out.Write(((@(foreach ($r in $bl) { [string]$r.t })) -join "`n") + "`n"); exit 0 }
                $fr = foreach ($r in (Ansi-Rows $bm $Cols $Rows)) { Render-Row $r $Cols }
                [Console]::Out.Write((($fr -join "`n") + "$($script:R0)`n")); exit 0
            }
            if (-not $NoCop -and -not $Once) {
                $script:CopMutex = New-Object Threading.Mutex($false, "Global\$($script:MutexBase)_cop")
                if (Take-Mutex $script:CopMutex) { $script:CopOn = $true } else { $script:CopNote = 'on in another window or task' }
            }
            if ($Once) {
                # Say whether a cop is running elsewhere: try its mutex, and let go at once if it was free.
                $probe = New-Object Threading.Mutex($false, "Global\$($script:MutexBase)_cop")
                if (Take-Mutex $probe) { $probe.ReleaseMutex(); $script:CopNote = 'off: no watch window or cop task is running' } else { $script:CopNote = 'on in another window or task' }
                $probe.Dispose()
                Show-Board (Board-Lines (Board-Model)); exit 0
            }
            # One board at a time: a second launch (the desktop shortcut clicked again) says so and closes.
            $script:BoardMutex = New-Object Threading.Mutex($false, "Global\$($script:MutexBase)_board")
            if (-not (Take-Mutex $script:BoardMutex)) { Write-Host 'THOR traffic is already open in another window.' -ForegroundColor Yellow; Start-Sleep -Seconds 2; exit 0 }
            try { $host.UI.RawUI.WindowTitle = 'THOR traffic' } catch {}
            $vt = $false; try { $vt = [bool]$host.UI.SupportsVirtualTerminal } catch {}
            if ($Plain -or -not $vt) {
                while ($true) {
                    try { $rows = Board-Lines (Board-Model) } catch { $rows = @(@{ t = "thor watch: $($_.Exception.Message) (retrying)"; c = 'Red' }) }
                    Clear-Host; Show-Board $rows
                    Start-Sleep -Seconds ([Math]::Max(2, $Every))
                }
            }
            try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
            Clear-Host; $lastW = -1
            try {
                while ($true) {
                    $w = 0; try { $w = [Console]::WindowWidth } catch {}
                    if ($w -ne $lastW) { [Console]::Write("$($script:E)[2J"); $lastW = $w }
                    try { $bm = Board-Model; try { Watch-Alerts $bm } catch { Cop-Err 'alerts' $_ }; Show-Ansi $bm }
                    catch { [Console]::Write("$($script:E)[H$($script:K.red)thor watch: $($_.Exception.Message) (retrying)$($script:R0)$($script:E)[K") }
                    if (Wait-Keys ([Math]::Max(2, $Every))) { break }
                }
            } finally { [Console]::Write("$($script:E)[0m$($script:E)[?25h`n") }
        }
        'unqueue' {
            Need-By; Need-Lease
            if (Do-Unqueue $Lease) { Say "$By left the $Lease queue" Green } else { Say "$By wasn't in the $Lease queue" }
            exit 0
        }
        'quiet' {
            if ($By) { Need-By }
            if ($Wait) {
                $ok = Wait-Quiet ([DateTime]::UtcNow.AddMinutes($TimeoutMin))
                if ($ok) { Say 'quiet GPU' Green; exit 0 }
                Fail "no quiet GPU within $TimeoutMin min" 3
            }
            $reasons = Quiet-Reasons (Get-Gpu) (Get-Procs) (Get-Leases)
            if ($reasons.Count -eq 0) { Say 'quiet GPU' Green; exit 0 }
            Fail "not quiet: $($reasons -join '; ')" 3
        }
        'hold' {
            Need-By
            if (-not $Lease) { $Lease = $CardLease }
            $tie = if ($HolderPid) { $HolderPid } else { $PID }
            if (-not (Get-Process -Id $tie -ErrorAction SilentlyContinue)) { Fail "-HolderPid $tie is not running" }
            if ($Minutes -le 0) { $Minutes = $MaxLeaseMin }
            $min = Lease-Minutes $Lease
            $res = Wait-Lease $Lease $min $tie ([DateTime]::UtcNow.AddMinutes($TimeoutMin)) ($Lease -eq $CardLease -and -not $NoQuiet)
            if (-not $res.ok) { Fail $res.msg $res.code }
            if ($res.nested) { Say "$Lease is covered: you run under $($res.cur.by)'s lease (pid $($res.cur.pid)); nothing taken" Green; exit 0 }
            Say "$Lease held: $(Describe-Lease $res.cur)" Green
            exit 0
        }
        'run' {
            $jb = $null
            if ($JobId) {
                # A dispatched job: everything comes from its file (the dispatcher passes only the id).
                $jb = Read-Job $JobId
                if (-not $jb) { Fail "no job $JobId in $JobDir" }
                $By = [string]$jb.runBy; $Lease = [string]$jb.lease; $Exe = [string]$jb.exe; $ArgList = [string]$jb.args; $For = [string]$jb.note
                $EstMin = [double]$jb.est; $NoQuiet = [bool]$jb.noQuiet; $TimeoutMin = [double]$jb.timeoutMin; $WorkDir = [string]$jb.cwd
                # A job file from an older version has no quiet switches and keeps the defaults.
                if ($null -ne $jb.maxVramGB) { $AllowEditor = [bool]$jb.allowEditor; $AllowBuild = [bool]$jb.allowBuild; $MaxVramGB = [double]$jb.maxVramGB; $MaxUtil = [int]$jb.maxUtil; $SettleSec = [int]$jb.settleSec }
                # What the submitter's session said about the box (a WMI-started runner has none of its environment).
                if ($jb.gameExe -and [string]$jb.gameExe -ne $GameExe) { foreach ($r in @($Traits.rules)) { if ([string]$r.name -eq $GameExe) { $r.name = [string]$jb.gameExe } }; $GameExe = [string]$jb.gameExe }
                if ($jb.scratchDir) { $ScratchDir = [string]$jb.scratchDir }
                if ($jb.agentMarkers) { $env:THOR_AGENT_MARKERS = [string]$jb.agentMarkers }
                if ($jb.mutex) { $script:MutexBase = Mutex-Base ([string]$jb.mutex) }
                try { Start-Transcript -LiteralPath ([string]$jb.log) -Append | Out-Null } catch {}
            }
            function Job-End([string]$State, $Code, [string]$Why) {
                if (-not $JobId) { return }
                $done = Set-Job $JobId @{ state = $State; exit = $Code; ended = Now-Iso; why = $Why } @('starting', 'running')
                if ($done) { Log-Line "job-$(if ($State -eq 'done') { 'done' } else { 'failed' }) $Lease $By job $JobId$(if ($null -ne $Code) { " exit $Code" })$(if ($Why) { " ($Why)" })" }
                try { Stop-Transcript | Out-Null } catch {}
            }
            Need-By
            if (-not $Exe) { Fail 'run needs -Exe <path> (and -ArgList for its arguments)' }
            if (-not $Lease) { $Lease = $CardLease }
            if ($Minutes -le 0) { $Minutes = $MaxLeaseMin }
            $min = Lease-Minutes $Lease
            $res = Wait-Lease $Lease $min $PID ([DateTime]::UtcNow.AddMinutes($TimeoutMin)) (-not $NoQuiet)
            if (-not $res.ok) { Job-End 'failed' $null $res.why; Fail $res.msg $res.code }
            $code = 1; $why = ''
            $copies = @(); $files = @()
            try {
                if ($jb) {
                    # A job's output goes to its log files. Started through .NET, not Start-Process, whose -WorkingDirectory and
                    # -RedirectStandard* read [ ] in a path as a wildcard (a folder like "Game [UE5]" could run nothing).
                    $psi = New-Object Diagnostics.ProcessStartInfo
                    $psi.FileName = $Exe; $psi.Arguments = $ArgList; $psi.UseShellExecute = $false
                    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
                    if ($WorkDir) { $psi.WorkingDirectory = $WorkDir }
                    try {
                        $files = @([IO.File]::Open([string]$jb.out, 'Create', 'Write', 'ReadWrite'), [IO.File]::Open([string]$jb.err, 'Create', 'Write', 'ReadWrite'))
                        $p = [Diagnostics.Process]::Start($psi)
                    } catch { $why = "could not start: $($_.Exception.Message)"; throw }
                    $copies = @($p.StandardOutput.BaseStream.CopyToAsync($files[0]), $p.StandardError.BaseStream.CopyToAsync($files[1]))
                } else {
                    $sp = @{ FilePath = $Exe; PassThru = $true }
                    if ($ArgList) { $sp.ArgumentList = $ArgList }
                    if ($WorkDir) { $sp.WorkingDirectory = [WildcardPattern]::Escape($WorkDir) }
                    try { $p = Start-Process @sp } catch { $why = "could not start: $($_.Exception.Message)"; throw }
                }
                $null = $p.Handle
                $cst = Pid-Stamp $p.Id
                With-Lock {
                    $cur = Read-Lease $Lease
                    if ($cur -and $cur.by -eq $By -and [int]$cur.pid -eq $PID) { $cur.childPid = $p.Id; $cur | Add-Member -NotePropertyName childPidStart -NotePropertyValue $cst -Force; Write-Lease $Lease $cur }
                } | Out-Null
                if ($JobId) { [void](Set-Job $JobId @{ state = 'running'; childPid = $p.Id; childPidStart = $cst; waiting = ''; took = Now-Iso; beat = Now-Iso } @('starting')) }
                Say "$(if ($res.nested) { "$Lease covered by $($res.cur.by)'s lease (nested)" } else { "$Lease held" }); started pid $($p.Id): $Exe $ArgList" Green
                # A heartbeat on the job file every 10 min: the lost-runner sweep reads recent files only, and a long job's must stay recent.
                while (-not $p.WaitForExit(600000)) { if ($JobId) { try { [void](Set-Job $JobId @{ beat = Now-Iso } @('running')) } catch {} } }
                $p.WaitForExit()
                foreach ($c in $copies) { try { [void]$c.Wait(10000) } catch {} }
                $code = $p.ExitCode
                Say "pid $($p.Id) exited $code"
            } finally {
                foreach ($fh in $files) { try { $fh.Dispose() } catch {} }
                # A gpu job that ended past its cap on its own: its lane's queued jobs go first, while it still holds the lease (header: the cop).
                if ($JobId -and $Lease -eq $CardLease) {
                    try {
                        $cur = Read-Lease $Lease; $cap = Cap-At $cur; $jn = Read-Job $JobId
                        if ($cap -and [DateTime]::UtcNow -gt $cap -and $cur.by -eq $By -and [string]$jn.state -eq 'running') { [void](Lane-Break $jn $Lease) }
                    } catch { Say "lane breaker failed: $($_.Exception.Message)" Yellow }
                }
                # The lease is tied to this process, so it ends with it anyway; the job's exit code has only this one chance to land.
                try {
                    With-Lock {
                        $cur = Read-Lease $Lease
                        if ($cur -and $cur.by -eq $By -and [int]$cur.pid -eq $PID) { Remove-Lease $Lease; Log-Line "release $Lease $By (run done)" }
                    } | Out-Null
                } catch { Say "release failed: $($_.Exception.Message)" Yellow }
                if ($why) { Job-End 'failed' $null $why } else { Job-End $(if ($code -eq 0) { 'done' } else { 'failed' }) $code $(if ($code -ne 0) { "exited $code" } else { '' }) }
            }
            exit $code
        }
        'submit' {
            Need-By
            if (-not $Lease) { $Lease = $CardLease }
            if (-not $Exe) { Fail 'submit needs -Exe <path> (and -ArgList for its arguments)' }
            if ($Quiet -and $NoQuiet) { Fail 'pick one: -Quiet (a timing run) or -NoQuiet' }
            # Quiet on the gpu lease is for timed work, so a gpu job asks for it: -Quiet, or one of quiet's switches. A job on another
            # lease keeps the wait: it's what keeps a build job off an open editor.
            if ($Lease -eq $CardLease -and -not @($script:BoundKeys | Where-Object { $_ -in @('Quiet', 'AllowEditor', 'AllowBuild', 'MaxVramGB', 'MaxUtil', 'SettleSec') }).Count) { $NoQuiet = $true }
            Do-Submit
        }
        'check' {
            if (-not $Exe) { Fail 'check needs -Exe <path> (and -ArgList for its arguments)' }
            $leaf = $Exe; try { $leaf = [IO.Path]::GetFileName($Exe) } catch {}
            $full = "$Exe $ArgList".Trim(); $km = Match-Kind $leaf $full; $ck = $km.kind; $ccpp = $km.cpp
            if ($By) { Need-By }
            $who = if ($By) { $By } else { '' }
            $ls = Get-Leases; $needs = @()
            # Where this check runs: a lease tied to a pid covers only that pid's tree, so it is "yours" for a stopped kind only
            # when this process is in it (check called from the launcher that holds it).
            [void](Get-Procs); $myTree = @(@($PID) + @(Walk-Parents $PID))
            foreach ($n in $Names) {
                if (-not $ck) { break }
                $lt = $Traits.leases[$n]
                $how = if ($ck -in @($lt.enforce)) { 'stopped' }
                       elseif ($ck -in @($lt.strike) -and ($ck -notin @($lt.busyCpp) -or $ccpp)) { 'struck' }
                       elseif ($ck -in @($lt.busy) -or $ck -in @($lt.covers) -or ($ccpp -and $ck -in @($lt.busyCpp))) { 'in use' } else { '' }
                if (-not $how) { continue }
                $hb = if ($ls[$n].state -eq 'live') { [string]$ls[$n].lease.by } else { '' }
                $yours = [bool]($who -and $hb -and ($hb -eq $who -or $hb.StartsWith("$who.")))
                $tied = ''
                if ($yours -and $how -eq 'stopped') {
                    # The cop covers a run by pid (the lease's pid or child, and their trees) or, for a lease with no pid, the oldest
                    # run after the take. A job's lease covers only that job; a pid-tied lease only its own tree.
                    $L0 = $ls[$n].lease
                    if ($L0.pid -and -not (@($L0.pid, $L0.childPid) | Where-Object { $_ -and [int]$_ -in $myTree })) {
                        $yours = $false
                        $tied = if ($hb -ne $who) { "held by your job $hb, which covers only that job's own run" } else { "tied to pid $($L0.pid): only a run started under that process is covered" }
                    }
                }
                $needs += [pscustomobject][ordered]@{ lease = $n; without = $how; holder = $hb; yours = $yours; note = $tied }
            }
            $missing = @($needs | Where-Object { -not $_.yours -and $_.without -in @('stopped', 'struck') })
            $verdict = if (-not $ck) { 'no kind' } elseif ($missing.Count) { 'take first' } else { 'go' }
            $rc = if ($missing.Count) { 2 } else { 0 }
            $isFree = [bool]($ck -and $ck -in $FreeKinds); $timed = ''
            if ($isFree) { $timed = Timed-Work $ls; if ($timed) { $verdict = 'wait'; $rc = 3 } else { $verdict = 'free' } }
            if ($Json) {
                [pscustomobject][ordered]@{ exe = $Exe; args = $ArgList; kind = $ck; cpp = $ccpp; free = $isFree; timed = $timed; agentMarker = (Is-AgentRun $full); profile = [string]$Traits.name; leases = @($needs); verdict = $verdict } | ConvertTo-Json -Depth 4
                exit $rc
            }
            if ($isFree) {
                Say "$leaf is a $ck to this profile ($($Traits.name)): lease-free, so no take, no queue, and the cop leaves it alone"
                if ($timed) { Say "wait: $timed. Start it after; thor.ps1 free -By <who> -Exe ... waits for you" Yellow } else { Say 'go' Green }
                exit $rc
            }
            if (-not $ck) { Say "$leaf is no kind this profile ($($Traits.name)) knows: no lease covers it and the cop ignores it" Green; exit 0 }
            Say "$leaf is a $ck$(if ($ccpp) { ' (C++ build)' }) to this profile ($($Traits.name))"
            foreach ($nd in $needs) {
                $what = switch ($nd.without) { 'stopped' { 'the cop stops it when an agent runs it' } 'struck' { 'the cop logs it as a strike' } default { 'it counts as the lease in use' } }
                $held = if ($nd.yours) { "yours ($($nd.holder))" } elseif ($nd.note) { "yours, but $($nd.note)" } elseif ($nd.holder) { "held by $($nd.holder)" } else { 'free' }
                Say "  $($nd.lease): without it $what; now $held" $(if ($nd.yours -or $nd.without -eq 'in use') { 'Gray' } else { 'Yellow' })
            }
            if ($missing.Count) { Say "take first: $(@($missing | ForEach-Object { "thor.ps1 take $($_.lease) -By $(if ($who) { $who } else { '<who>' })" }) -join '; '), or hand the command to submit" Yellow }
            else { Say 'go' Green }
            exit $rc
        }
        'free' {
            # The launcher for a lease-free kind (header: Lease-free kinds): no take and no queue, only a wait for timed work to end.
            Need-By
            if (-not $Exe) { Fail 'free needs -Exe <path> (and -ArgList for its arguments)' }
            $leaf = $Exe; try { $leaf = [IO.Path]::GetFileName($Exe) } catch {}
            $full = "$Exe $ArgList".Trim(); $fk = (Match-Kind $leaf $full).kind
            if (-not $fk -or $fk -notin $FreeKinds) {
                Fail "$leaf is $(if ($fk) { "a $fk" } else { 'no kind' }) to this profile ($($Traits.name)), not a lease-free kind: free runs only what the profile marks free (its marker on the command line). Anything else: check, take or submit." 2
            }
            $deadline = [DateTime]::UtcNow.AddMinutes($TimeoutMin); $said = [DateTime]::MinValue; $lastT = ''
            while ($true) {
                $tw = Timed-Work (Get-Leases)
                if (-not $tw) { break }
                $now = [DateTime]::UtcNow
                if ($now -ge $deadline) { Fail "timed work still on after $TimeoutMin min, nothing started: $tw" 3 }
                if ($tw -ne $lastT -or ($now - $said).TotalSeconds -ge 60) { Say "waiting for timed work to end: $tw" Yellow; $said = $now; $lastT = $tw }
                Start-Sleep -Seconds 5
            }
            $psi = New-Object Diagnostics.ProcessStartInfo
            $psi.FileName = $Exe; $psi.Arguments = $ArgList; $psi.UseShellExecute = $false
            if ($WorkDir) { $psi.WorkingDirectory = $WorkDir }
            try { $p = [Diagnostics.Process]::Start($psi) } catch { Fail "could not start: $($_.Exception.Message)" }
            $null = $p.Handle
            Log-Line "free $fk $By pid $($p.Id)$(if ($For) { " for: $For" }): $(Short-Cmd $leaf $full)"
            Say "$fk is lease-free: started pid $($p.Id): $Exe $ArgList" Green
            $p.WaitForExit()
            $code = $p.ExitCode
            Log-Line "free-done $fk $By pid $($p.Id) exit $code"
            exit $code
        }
        'stats' {
            $root = if ($By) { Lane-Root ($By.Trim().ToLower()) } else { '' }
            $all = @(Recent-Jobs ([int][Math]::Ceiling($Days * 24)) | Where-Object { -not $root -or (Lane-Root ([string]$_.by)) -eq $root })
            $kinds = @(Job-Stats $Days $root)
            $ran = 0; foreach ($r in $kinds) { $ran += [int]$r.n }
            $never = @($all | Where-Object { [string]$_.state -in @('expired', 'lost') -or ([string]$_.state -eq 'failed' -and $null -eq $_.exit) }).Count
            $canc = @($all | Where-Object { [string]$_.state -eq 'cancelled' }).Count
            $ovr = @($all | Where-Object { [string]$_.state -eq 'overrun' }).Count
            if ($Json) { [ordered]@{ days = $Days; by = $root; jobs = $all.Count; ran = $ran; neverStarted = $never; cancelled = $canc; overrun = $ovr; kinds = $kinds } | ConvertTo-Json -Depth 4; exit 0 }
            Say "jobs in the last $Days days$(if ($root) { " for $root" }): $($all.Count) submitted, $ran ran, $never never started, $canc cancelled, $ovr stopped at their cap"
            if (-not $kinds.Count) { exit 0 }
            Write-Host ('  {0,-7} {1,4} {2,7} {3,7} {4,6} {5,5} {6,7}  {7}' -f 'lease', 'ran', 'est', 'actual', 'x est', 'late', 'waited', 'what')
            foreach ($r in $kinds) {
                $col = if ($r.ratio -ge 1.5) { 'Red' } elseif ($r.ratio -gt 1) { 'Yellow' } else { 'Gray' }
                Write-Host ('  {0,-7} {1,4} {2,7} {3,7} {4,6} {5,5} {6,7}  {7}' -f $r.lease, $r.n, $r.est, $r.actual, $r.ratio, $r.late, $(if ($null -ne $r.wait) { $r.wait } else { '-' }), $r.what) -ForegroundColor $col
            }
            Say 'est and actual are medians in minutes; late = runs past their estimate; waited = median minutes from submit to the take.'
            exit 0
        }
        'job' {
            if (-not $JobId) {
                $js = @(Recent-Jobs 24 | Where-Object { -not $By -or $_.by -eq $By.Trim().ToLower() })
                if ($Json) { ConvertTo-Json -InputObject @($js) -Depth 4; exit 0 }
                if (-not $js.Count) { Say 'no jobs in the last 24 h'; exit 0 }
                foreach ($j in $js) { Write-Host (Job-Line $j) -ForegroundColor $(switch ([string]$j.state) { 'done' { 'Green' } 'running' { 'Cyan' } 'starting' { 'Cyan' } 'queued' { 'Yellow' } default { 'Red' } }) }
                exit 0
            }
            $jb = Read-Job $JobId
            if (-not $jb) { Fail "no job $JobId in $JobDir" }
            if ($Cancel) {
                # The state is read and changed in one locked step, so a job that ends meanwhile keeps its own ending, and only
                # the job as it stands then is stopped.
                $live = @('queued', 'starting', 'running')
                $did = With-Lock {
                    $j1 = Read-Job $JobId
                    if (-not $j1 -or [string]$j1.state -notin $live) { return $j1 }
                    $w1 = [string]$j1.state
                    $j1.state = 'cancelled'; $j1 | Add-Member -NotePropertyName ended -NotePropertyValue (Now-Iso) -Force
                    $j1 | Add-Member -NotePropertyName why -NotePropertyValue "cancelled$(if ($By) { " by $($By.Trim().ToLower())" })" -Force; Write-Job $j1
                    Write-Queue ([string]$j1.lease) @(Read-Queue ([string]$j1.lease) | Where-Object { -not ($_.by -eq [string]$j1.runBy -and (-not $_.job -or [string]$_.job -eq [string]$j1.id)) })
                    return @{ was = $w1; job = $j1 }
                }
                if (-not ($did -is [hashtable])) { Say "job $JobId is already $(if ($did) { $did.state } else { 'gone' })"; exit 0 }
                $was = $did.was; $jb = $did.job
                if ($was -ne 'queued') { Stop-JobTree $jb }
                Log-Line "job-cancel $($jb.lease) $($jb.runBy) job $JobId (was $was)"
                Say "job $JobId cancelled (was $was)" Green; exit 0
            }
            if ($Json) { $jb | ConvertTo-Json -Depth 4; exit 0 }
            Write-Host (Job-Line $jb)
            if ($jb.why) { Write-Host "  why: $($jb.why)" -ForegroundColor Yellow }
            Write-Host "  cmd: $($jb.exe) $($jb.args)   (in $($jb.cwd))"
            foreach ($lf in @($jb.out, $jb.err, $jb.log)) {
                if ($lf -and (Test-Path -LiteralPath $lf) -and (Get-Item -LiteralPath $lf).Length) { Write-Host "  -- $lf (last 8 lines)" -ForegroundColor DarkGray; Get-Content -LiteralPath $lf -Tail 8 | ForEach-Object { Write-Host "  $_" } }
            }
            exit 0
        }
    }
}
