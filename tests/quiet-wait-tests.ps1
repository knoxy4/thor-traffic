# quiet-wait-tests.ps1 - a wait for a quiet GPU holds nothing and keeps nothing for itself ("Standing aside" in thor.ps1), a busy
# lock never kills a waiter, the cop releases abandoned leases, and a gpu job waits for quiet only if it asks.
# Runs a copy of thor.ps1 with the GPU reading and the process list stubbed, in a throwaway state dir and on its own mutexes, so
# it needs no GPU, can't stall a live queue, and can move the card from noisy to quiet under a waiter that is already running.
# Usage: pwsh tests\quiet-wait-tests.ps1 [-Shell pwsh|powershell] [-Tool <path to thor.ps1>] [-Keep]
param([string]$Shell = 'pwsh', [string]$Tool = (Join-Path (Split-Path -Parent $PSScriptRoot) 'thor.ps1'), [switch]$Keep)
$ErrorActionPreference = 'Stop'
$env:THOR_CONFIG = 'none'   # a box's ~\.thor\config.json must not reach the tests
$env:THOR_SCRATCH = $null
$Work = Join-Path ([IO.Path]::GetTempPath()) ("thor-quiet-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
$D = Join-Path $Work 'state'
New-Item -ItemType Directory -Force $D | Out-Null
$tl = Join-Path $Work 'thor_stub.ps1'
$stub = @'
# ---- test stubs ----
function Get-Gpu([int]$Samples = 3) { $v = ([IO.File]::ReadAllText((Join-Path $Dir 'fake_gpu.txt'))).Trim() -split ','; [pscustomobject]@{ usedMB = [int]$v[0]; totalMB = 12288; util = [int]$v[1] } }
function Get-Procs { $script:ParentOf = @{}; $script:Info = @{}; $f = Join-Path $Dir 'fake_procs.json'; if (Test-Path $f) { $o = [IO.File]::ReadAllText($f) | ConvertFrom-Json; return @($o) }; return @() }
function Proc-Cpu([int]$ProcId) { $f = Join-Path $Dir 'fake_procs.json'; if (-not (Test-Path $f)) { return $null }; $p = @([IO.File]::ReadAllText($f) | ConvertFrom-Json) | Where-Object { $_.pid -eq $ProcId } | Select-Object -First 1; if ($p -and $null -ne $p.cpuSec) { return [double]$p.cpuSec }; return $null }
$cs = Join-Path $Dir 'fake_cpuseen.json'; if (Test-Path $cs) { foreach ($s in @([IO.File]::ReadAllText($cs) | ConvertFrom-Json)) { $script:CpuSeen["$($s.pid)/0"] = @{ cpu = [double]$s.cpu; at = [DateTime]::UtcNow.AddMinutes(-[double]$s.agoMin) } } }
if ($script:BoundKeys -notcontains 'SettleSec') { $SettleSec = 3 }
if ($script:BoundKeys -notcontains 'ParkWarnMin') { $ParkWarnMin = 0.1 }
if ($env:THOR_TEST_PASS) { [void](Dispatch-Pass); exit 0 }

'@
$src = [IO.File]::ReadAllText((Resolve-Path $Tool).Path)
$mark = '# ---- verbs ---'
if ($src.IndexOf($mark) -lt 0) { throw 'no verbs marker in the tool' }
# THOR_MUTEX gives the copy (and every runner it starts) its own locks, so a live cop or queue on the box can't reach the suite.
$env:THOR_MUTEX = 'T' + [Guid]::NewGuid().ToString('N').Substring(0, 8); $lockName = "Global\$($env:THOR_MUTEX)_lease"
[IO.File]::WriteAllText($tl, $src.Replace($mark, $stub + $mark), (New-Object Text.UTF8Encoding $true))
Copy-Item -LiteralPath (Join-Path (Split-Path -Parent $Tool) 'lib') -Destination $Work -Recurse -Force   # the copy dot-sources its modules from lib\ beside it

$script:pass = 0; $script:fail = 0; $script:last = ''; $script:bgs = @()
function Check($Name, $Cond) {
    if ($Cond) { $script:pass++; Write-Host "PASS $Name" -ForegroundColor Green }
    else { $script:fail++; Write-Host "FAIL $Name  :: $($script:last)" -ForegroundColor Red }
}
function TL { $o = & $Shell -NoProfile -ExecutionPolicy Bypass -File $tl @args -Dir $D 2>&1 | ForEach-Object { "$_" }; $script:last = $o -join "`n"; return $LASTEXITCODE }
function Bg {
    $al = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$tl`"") + @($args | ForEach-Object { if ("$_" -match '\s') { "`"$_`"" } else { "$_" } }) + @('-Dir', "`"$D`"")
    $p = Start-Process $Shell -ArgumentList $al -PassThru -WindowStyle Hidden; $null = $p.Handle; $script:bgs += $p; return $p
}
function Q($l) { $p = Join-Path $D "queue\$l.json"; if (-not (Test-Path $p)) { return @() }; try { $o = Get-Content $p -Raw | ConvertFrom-Json; return @($o.entries) } catch { return @() } }
function E($l, $who) { return @(Q $l | Where-Object { $_.by -eq $who }) | Select-Object -First 1 }
function L($l) { $p = Join-Path $D "leases\$l.json"; if (-not (Test-Path $p)) { return $null }; try { return (Get-Content $p -Raw | ConvertFrom-Json) } catch { return $null } }
function Noisy { [IO.File]::WriteAllText((Join-Path $D 'fake_gpu.txt'), '9000,90') }
function Calm { [IO.File]::WriteAllText((Join-Path $D 'fake_gpu.txt'), '500,5') }
function Procs($Json) { $f = Join-Path $D 'fake_procs.json'; if ($Json) { [IO.File]::WriteAllText($f, $Json) } elseif (Test-Path $f) { Remove-Item $f -Force } }
function Pass { $env:THOR_TEST_PASS = '1'; try { & $Shell -NoProfile -ExecutionPolicy Bypass -File $tl status -Dir $D *> $null } finally { $env:THOR_TEST_PASS = $null } }
function Until([scriptblock]$Cond, [int]$Sec = 25) { $t = [DateTime]::UtcNow.AddSeconds($Sec); while ([DateTime]::UtcNow -lt $t) { try { if (& $Cond) { return $true } } catch {}; Start-Sleep -Milliseconds 400 }; return $false }
function Job($id) { $p = Join-Path $D "jobs\$id.json"; try { return (Get-Content $p -Raw | ConvertFrom-Json) } catch { return $null } }
function Submit { $o = & $Shell -NoProfile -ExecutionPolicy Bypass -File $tl submit @args -Json -Dir $D 2>&1 | ForEach-Object { "$_" }; $script:last = $o -join "`n"; return ($script:last | ConvertFrom-Json) }
function LogText { $p = Join-Path $D 'lease.log'; if (Test-Path $p) { Get-Content $p -Raw } else { '' } }
function Tidy($id) { if ($id) { TL job -JobId $id -Cancel | Out-Null } }
$ok = '/c exit 0'; $exit7 = '/c exit 7'; $slow = '/c ping -n 7 127.0.0.1 >nul'; $slow15 = '/c ping -n 16 127.0.0.1 >nul'

try {
    # --- run
    Noisy
    $a = Bg run gpu -By a -Exe cmd.exe -ArgList $exit7 -EstMin 9 -TimeoutMin 2 -SettleSec 6
    Check 'run on a noisy GPU stands aside' (Until { (E gpu a).parked -eq 'quiet' })
    Check 'no lease held while it waits for quiet' (-not (L gpu))
    TL status | Out-Null
    Check 'status says it stands aside' ($last -match 'a .*stands aside')
    TL status -Json | Out-Null
    Check 'status -Json carries parked' (@(($last | ConvertFrom-Json).queues.gpu)[0].parked -eq 'quiet')
    TL watch -Once | Out-Null
    Check 'plain board shows gpu free, not kept' ($last -match 'GPU\s+free' -and $last -notmatch 'kept for a')
    Check 'a plain take walks past it' ((TL take gpu -By b) -eq 0)
    Check 'it keeps its place behind the new holder' ([bool](E gpu a))
    TL release gpu -By b | Out-Null
    Check 'a release keeps nothing for a parked waiter' ($last -notmatch 'kept for')
    Calm
    Check 'it unparks once the GPU is quiet' (Until { $e = E gpu a; $e -and -not $e.parked })
    $rc = TL take gpu -By c
    Check 'while it settles the lease is kept for it' ($rc -eq 2 -and $last -match 'kept for a')
    TL unqueue gpu -By c | Out-Null
    $a.WaitForExit(40000) | Out-Null
    Check 'run took the lease, ran, returned the exit code' ($a.HasExited -and $a.ExitCode -eq 7)
    Check 'run left no lease and no queue place' (-not (L gpu) -and -not (E gpu a))
    Check 'the take is in the log' ((LogText) -match 'take gpu a until')

    # --- a parked waiter gets its place back from a no-show behind it
    Noisy
    $a3 = Bg run gpu -By a3 -Exe cmd.exe -ArgList $ok -TimeoutMin 2 -SettleSec 3
    Check 'a3 parks' (Until { (E gpu a3).parked -eq 'quiet' })
    TL take gpu -By x1 | Out-Null
    $rc = TL take gpu -By w1
    Check 'a no-show queues behind it' ($rc -eq 2 -and [bool](E gpu w1))
    TL release gpu -By x1 | Out-Null
    Check 'the lease is kept for the no-show while a3 stands aside' ($last -match 'kept for w1')
    Calm
    $a3.WaitForExit(30000) | Out-Null
    Check 'quiet: a3 reclaims its place and runs anyway' ($a3.HasExited -and $a3.ExitCode -eq 0 -and (LogText) -match 'take gpu a3 until')
    TL unqueue gpu -By w1 | Out-Null

    # --- hold
    Noisy
    $hc = Join-Path $Work 'hold_child.ps1'
    Set-Content $hc "& '$tl' hold gpu -By h -For 'x' -EstMin 9 -TimeoutMin 2 -SettleSec 3 -Dir '$D'; `$c = `$LASTEXITCODE; Start-Sleep 6; exit `$c"
    $h = Start-Process $Shell -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$hc`"" -PassThru -WindowStyle Hidden; $null = $h.Handle; $script:bgs += $h
    Check 'hold on a noisy GPU stands aside' (Until { (E gpu h).parked -eq 'quiet' })
    Check 'no lease held by hold' (-not (L gpu))
    $quietAt = [DateTime]::UtcNow
    Calm
    Check 'hold gets the lease once settled' (Until { (L gpu).by -eq 'h' })
    $lh = L gpu
    $tk = [DateTime]::Parse([string]$lh.taken, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal)
    Check 'the lease clock starts after the wait, not before' ($tk -ge $quietAt.AddSeconds(-1))
    Check 'the lease is tied to the calling process' ([int]$lh.pid -eq $h.Id)
    $h.WaitForExit(20000) | Out-Null
    Check 'hold returned 0' ($h.ExitCode -eq 0)
    Noisy
    $rc = TL hold gpu -By g -TimeoutMin 0.1 -SettleSec 3
    Check 'never quiet: exit 3, no lease, no queue place' ($rc -eq 3 -and (L gpu).by -ne 'g' -and -not (E gpu g))
    $rc = TL hold gpu -By g2 -NoQuiet -HolderPid $PID
    Check 'hold -NoQuiet takes it at once' ($rc -eq 0 -and $last -match 'gpu held: g2')
    TL release gpu -By g2 | Out-Null

    # --- a holder that then waits for quiet keeps its lease (letting go would leave its own running work uncovered)
    Noisy
    TL take gpu -By z -EstMin 3 | Out-Null
    $z = Bg run gpu -By z -Exe cmd.exe -ArgList $ok -TimeoutMin 2 -SettleSec 3
    Check 'its own lease is kept while it waits' ((Until { (LogText) -match 'park gpu z .*you keep your gpu lease' }) -and (L gpu).by -eq 'z')
    Calm
    $z.WaitForExit(30000) | Out-Null
    Check 'and it still runs when quiet' ($z.ExitCode -eq 0 -and -not (L gpu))

    # --- jobs
    Noisy
    $j1 = Submit gpu -By j -Exe cmd.exe -ArgList $ok -For 'quiet job' -Quiet -EstMin 5
    Check 'a quiet job on a noisy GPU stands aside' (Until { (E gpu $j1.runBy).parked -eq 'quiet' })
    Check 'it holds no lease' (-not (L gpu))
    Check 'the job says what it waits on' (Until { (Job $j1.id).waiting -match 'quiet' })
    TL job -JobId $j1.id | Out-Null
    Check 'job shows [waits: ...]' ($last -match 'waits:')
    $j2 = Submit gpu -By k -Exe cmd.exe -ArgList $slow -For 'no quiet' -NoQuiet -EstMin 1
    Check 'a -NoQuiet job behind it starts at once' (Until { (Job $j2.id).state -in @('running', 'done') } 15)
    Check 'and holds the lease itself' (Until { (L gpu).by -eq $j2.runBy -or (Job $j2.id).state -eq 'done' } 5)
    Check 'the -NoQuiet job finishes' (Until { (Job $j2.id).state -eq 'done' } 30)
    $j3 = Submit gpu -By m -Exe cmd.exe -ArgList $ok -For 'second quiet job' -Quiet -EstMin 5
    Pass
    Check 'a second quiet job waits behind the first, no runner' ((Job $j3.id).state -eq 'queued' -and -not (Job $j3.id).runPid)
    Check 'a plain take walks past both' ((TL take gpu -By n) -eq 0)
    TL release gpu -By n | Out-Null
    Calm
    Check 'quiet: the first job runs and finishes' (Until { (Job $j1.id).state -eq 'done' } 40)
    Check 'it held the lease to run' ((LogText) -match "take gpu $([regex]::Escape($j1.runBy)) until")
    Check 'then the second' (Until { Pass; (Job $j3.id).state -eq 'done' } 50)

    # cancel while parked
    Noisy
    $j4 = Submit gpu -By p -Exe cmd.exe -ArgList $ok -For 'to cancel' -Quiet -EstMin 5
    Check 'job parks (cancel case)' (Until { (E gpu $j4.runBy).parked -eq 'quiet' })
    TL job -JobId $j4.id -Cancel | Out-Null
    Check 'cancelled, no queue place, no lease' ((Job $j4.id).state -eq 'cancelled' -and -not (E gpu $j4.runBy) -and -not (L gpu))
    Check 'it never took the lease' ((LogText) -notmatch "take gpu $([regex]::Escape($j4.runBy)) until")

    # runner killed while parked
    $j5 = Submit gpu -By r -Exe cmd.exe -ArgList $ok -For 'to kill' -Quiet -EstMin 5
    Check 'job parks (kill case)' (Until { (E gpu $j5.runBy).parked -eq 'quiet' })
    $rp = [int](Job $j5.id).runPid
    foreach ($c in @(Get-CimInstance Win32_Process -Filter "ParentProcessId=$rp" -ErrorAction SilentlyContinue)) { Stop-Process -Id $c.ProcessId -Force -ErrorAction SilentlyContinue }
    Stop-Process -Id $rp -Force -ErrorAction SilentlyContinue
    Start-Sleep 1
    Check 'a killed runner leaves nothing in the way' ((TL take gpu -By s) -eq 0)
    TL release gpu -By s | Out-Null
    Check 'a killed runner reads as lost' (Until { Pass; (Job $j5.id).state -eq 'lost' } 45)
    Check 'and its place is gone' (-not (E gpu $j5.runBy))

    # timed out on quiet
    $j6 = Submit gpu -By t -Exe cmd.exe -ArgList $ok -For 'times out' -Quiet -EstMin 1 -TimeoutMin 0.1
    Check 'a job that never gets quiet fails with why, no lease' (Until { (Job $j6.id).state -eq 'failed' -and (Job $j6.id).why -match 'quiet' } 30)
    Check 'no lease and no place left behind' (-not (L gpu) -and -not (E gpu $j6.runBy))

    # --- submit carries quiet's switches
    Calm
    Procs '[{"kind":"editor","cpp":false,"pid":5,"name":"UnrealEditor.exe","cmd":"x","full":"UnrealEditor.exe Other.uproject","started":"2026-01-01T00:00:00Z"}]'
    $s1 = Submit gpu -By sa -Exe cmd.exe -ArgList $ok -For 'strict' -Quiet -EstMin 1
    Check 'a plain quiet job parks on an open editor' (Until { (E gpu $s1.runBy).parked -eq 'quiet' })
    $s2 = Submit gpu -By sb -Exe cmd.exe -ArgList $ok -For 'allows the editor' -AllowEditor -EstMin 1
    Check 'submit records -AllowEditor on the job' ((Job $s2.id).allowEditor -eq $true)
    Check 'that job goes past the parked one and runs with the editor open' (Until { (Job $s2.id).state -eq 'done' } 25)
    $s3 = Submit gpu -By sc -Exe cmd.exe -ArgList $ok -For 'same as strict' -Quiet -EstMin 1
    Pass
    Check 'a job with the parked one''s switches waits unstarted' ((Job $s3.id).state -eq 'queued' -and -not (Job $s3.id).runPid)
    Tidy $s1.id; Tidy $s3.id
    Procs '[{"kind":"build","cpp":false,"pid":6,"name":"cargo.exe","cmd":"x","full":"cargo.exe build","started":"2026-01-01T00:00:00Z"}]'
    $s5 = Submit gpu -By se -Exe cmd.exe -ArgList $ok -For 'allows builds' -AllowBuild -EstMin 1
    Check '-AllowBuild runs with cargo going' (Until { (Job $s5.id).state -eq 'done' } 25)
    Procs ''
    Noisy
    $s4 = Submit gpu -By sd -Exe cmd.exe -ArgList $ok -For 'loose gates' -MaxVramGB 10 -MaxUtil 95 -SettleSec 1 -EstMin 1
    Check '-MaxVramGB and -MaxUtil let it run on this card' (Until { (Job $s4.id).state -eq 'done' } 25)
    $js4 = Job $s4.id
    Check 'the job file keeps its gates and settle' ([double]$js4.maxVramGB -eq 10 -and [int]$js4.maxUtil -eq 95 -and [int]$js4.settleSec -eq 1)

    # a job queued by an older version has no quiet fields and keeps the defaults
    $oid = 'old.j1-0101-000000'; $oby = 'old.j1'; $iso = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ'); $late = [DateTime]::UtcNow.AddMinutes(30).ToString('yyyy-MM-ddTHH:mm:ssZ')
    $oj = [ordered]@{ id = $oid; by = 'old'; runBy = $oby; lease = 'gpu'; note = 'old format'; est = 1; exe = (Get-Command cmd.exe).Source; args = $ok; cwd = $Work; noQuiet = $false; timeoutMin = 2
        state = 'queued'; why = ''; submitted = $iso; started = $null; ended = $null; exit = $null; runPid = $null; childPid = $null; log = (Join-Path $D "jobs\$oid.log"); out = (Join-Path $D "jobs\$oid.out.log"); err = (Join-Path $D "jobs\$oid.err.log") }
    $u8 = New-Object Text.UTF8Encoding $false
    [IO.File]::WriteAllText((Join-Path $D "jobs\$oid.json"), ($oj | ConvertTo-Json), $u8)
    $oq = @{ entries = @([ordered]@{ by = $oby; note = 'old format'; est = 1; joined = $iso; nextCheck = $late; until = $late; pid = $null; pidStart = $null; job = $oid }) }
    [IO.File]::WriteAllText((Join-Path $D 'queue\gpu.json'), ($oq | ConvertTo-Json -Depth 5), $u8)
    Pass
    Check 'an old-format job parks on the default gates' (Until { (E gpu $oby).parked -eq 'quiet' })
    Calm
    Check 'and runs once quiet' (Until { (Job $oid).state -eq 'done' } 30)

    # --- other leases: jobs still wait for the editor (it's what keeps a build off an open editor), not for GPU load; hold never did
    Noisy
    Procs '[{"kind":"editor","cpp":false,"pid":5,"name":"UnrealEditor.exe","cmd":"x","full":"UnrealEditor.exe Other.uproject","started":"2026-01-01T00:00:00Z"}]'
    $b2 = Submit build -By ba -Exe cmd.exe -ArgList $ok -For 'build, no switch' -EstMin 1
    Check 'a build job waits for an open editor, standing aside' (Until { (E build $b2.runBy).parked -eq 'quiet' } 15)
    Check 'holding no build lease' (-not (L build))
    Tidy $b2.id
    Procs ''
    $b1 = Submit build -By bn -Exe cmd.exe -ArgList $ok -For 'build, GPU busy only' -EstMin 1
    Check 'GPU load alone does not hold a build job' (Until { (Job $b1.id).state -eq 'done' } 20)
    $b3 = Submit build -By bb -Exe cmd.exe -ArgList $ok -For 'build, -NoQuiet' -NoQuiet -EstMin 1
    Check 'with -NoQuiet it goes at once' (Until { (Job $b3.id).state -eq 'done' } 15)
    $rc = TL hold build -By bc -HolderPid $PID
    Check 'hold on the build lease does not wait for quiet' ($rc -eq 0)
    TL release build -By bc | Out-Null

    # --- a busy lock never kills a waiter, and a job's end still lands
    Noisy; Procs ''
    $hl = Join-Path $Work 'hold_lock.ps1'
    Set-Content $hl "param([int]`$Sec); `$m = New-Object Threading.Mutex(`$false, '$lockName'); [void]`$m.WaitOne(); Start-Sleep `$Sec; `$m.ReleaseMutex()"
    function Hold-Lock([int]$Sec) { $p = Start-Process $Shell -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$hl`"", '-Sec', "$Sec" -PassThru -WindowStyle Hidden; $null = $p.Handle; $script:bgs += $p; Start-Sleep 2; return $p }
    $k1 = Submit gpu -By lk -Exe cmd.exe -ArgList $ok -For 'survives the lock' -Quiet -EstMin 1
    Check 'job parks (busy lock case)' (Until { (E gpu $k1.runBy).parked -eq 'quiet' })
    $hp = Hold-Lock 22
    $hp.WaitForExit(30000) | Out-Null
    Start-Sleep 3
    $jk = Job $k1.id
    Check 'a parked runner outlives a lock busy past 15 s' ($jk.state -eq 'starting' -and (Get-Process -Id ([int]$jk.runPid) -ErrorAction SilentlyContinue))
    Calm
    Check 'and it runs once quiet' (Until { (Job $k1.id).state -eq 'done' } 30)
    $k2 = Submit gpu -By ll -Exe cmd.exe -ArgList $slow -For 'ends under a busy lock' -NoQuiet -EstMin 1
    Check 'job runs (busy lock at its end)' (Until { (Job $k2.id).state -eq 'running' } 15)
    $hp = Hold-Lock 22
    $hp.WaitForExit(30000) | Out-Null
    Check 'a job that ends during a busy lock still records its exit' (Until { (Job $k2.id).state -eq 'done' -and (Job $k2.id).exit -eq 0 } 25)
    Check 'and frees its lease' (-not (L gpu))

    # --- abandoned leases
    Calm; Procs ''
    $scr = Join-Path $Work 'scratch'; New-Item -ItemType Directory -Force (Join-Path $scr 'ra') | Out-Null
    function Cop { TL cop -Once -ScratchDir $scr @args | Out-Null }
    function Stale([string]$Lease, [string]$Who) { TL take $Lease -By $Who -EstMin 0.01 -For 'forgot about it' | Out-Null; Start-Sleep 2 }
    function Waiter([string]$Lease, [string]$Who) { TL take $Lease -By $Who | Out-Null }
    function Clear-Up([string]$Lease, [string]$Holder, [string]$Who) { TL unqueue $Lease -By $Who | Out-Null; TL release $Lease -By $Holder | Out-Null }
    $fast = @('-ReapAfterMin', '0.01')

    Stale gpu ra; Waiter gpu rw
    Cop @fast
    TL status | Out-Null
    Check 'the lease says nothing has been running' ($last -match 'nothing running since')
    Start-Sleep 2
    Cop @fast
    Check 'an abandoned lease is released when someone waits' (-not (L gpu))
    Check 'the reap is logged' ((LogText) -match 'reap gpu ra ')
    $told = Join-Path $scr 'ra\THOR_COP.txt'
    Check 'the holder is told' ((Test-Path $told) -and (Get-Content $told -Raw) -match 'released your gpu lease')
    Check 'the waiter gets it' ((TL take gpu -By rw) -eq 0)
    TL release gpu -By rw | Out-Null

    New-Item -ItemType Directory -Force (Join-Path $scr 'rdot') | Out-Null
    Stale gpu rdot.art0.j1; Waiter gpu rwd
    Cop @fast; Start-Sleep 2; Cop @fast
    Check 'a dotted -By is told under its root' (-not (L gpu) -and (Test-Path (Join-Path $scr 'rdot\THOR_COP.txt')) -and (Get-Content (Join-Path $scr 'rdot\THOR_COP.txt') -Raw) -match 'released your gpu lease')
    TL unqueue gpu -By rwd | Out-Null

    Stale gpu rs; Waiter gpu rw0
    TL cop -Once -ReapAfterMin 0.01 | Out-Null; Start-Sleep 2; TL cop -Once -ReapAfterMin 0.01 | Out-Null
    Check 'with no -ScratchDir it still releases, cleanly' (-not (L gpu) -and $last -notmatch 'reap pass failed')
    TL unqueue gpu -By rw0 | Out-Null

    TL take gpu -By rb -EstMin 30 | Out-Null; Waiter gpu rw2; Cop @fast; Start-Sleep 2; Cop @fast
    Check 'inside its estimate: not reaped' ((L gpu).by -eq 'rb')
    Clear-Up gpu rb rw2

    Stale gpu rc; Cop @fast; Start-Sleep 2; Cop @fast
    Check 'nobody waiting: not reaped' ((L gpu).by -eq 'rc')
    Waiter gpu rw3; Cop @fast
    Check 'and it goes as soon as someone waits' (-not (L gpu))
    TL unqueue gpu -By rw3 | Out-Null

    New-Item -ItemType Directory -Force (Join-Path $scr 'ri') | Out-Null
    Stale gpu ri; Cop @fast; Start-Sleep 2; Cop @fast
    Check 'nobody waiting: the holder is warned once' ((LogText) -match 'idle-warn gpu ri ' -and (Get-Content (Join-Path $scr 'ri\THOR_COP.txt') -Raw) -match 'idle 0 min|lease has been idle')
    Cop @fast
    Check 'the warning is not repeated' (([regex]::Matches((LogText), 'idle-warn gpu ri ')).Count -eq 1)
    Check 'and the lease stays until -ReleaseIdleMin' ((L gpu).by -eq 'ri')
    Cop -ReapAfterMin 0.01 -ReleaseIdleMin 0.01
    Check 'idle past -ReleaseIdleMin with nobody waiting: released' (-not (L gpu) -and (LogText) -match 'reap gpu ri .*nobody waiting')

    Stale gpu rk; Cop -ReapAfterMin 0.01 -ReleaseIdleMin 0; Start-Sleep 2; Cop -ReapAfterMin 0.01 -ReleaseIdleMin 0
    Check '-ReleaseIdleMin 0 keeps it and does not warn' ((L gpu).by -eq 'rk' -and (LogText) -notmatch 'idle-warn gpu rk ')
    TL release gpu -By rk | Out-Null

    Procs '[{"kind":"game","cpp":false,"pid":999991,"name":"UnrealEditor.exe","cmd":"x","full":"UnrealEditor.exe Other.uproject -game","started":"2026-01-01T00:00:00Z"}]'
    Stale gpu rd; Waiter gpu rw4; Cop @fast; Start-Sleep 2; Cop @fast
    Check 'a game on the box: gpu lease not reaped' ((L gpu).by -eq 'rd')
    Clear-Up gpu rd rw4; Procs ''
    # a process of the lease's kind counts only while it burns CPU (-IdleCpuSec in the last -IdleCpuMin)
    function Seen($Json) { $f = Join-Path $D 'fake_cpuseen.json'; if ($Json) { [IO.File]::WriteAllText($f, $Json) } elseif (Test-Path $f) { Remove-Item $f -Force } }
    Procs '[{"kind":"game","cpp":false,"pid":999993,"cpuSec":100,"name":"UnrealEditor.exe","cmd":"x","full":"UnrealEditor.exe Other.uproject -game","started":"2026-01-01T00:00:00Z"}]'
    Seen '[{"pid":999993,"cpu":99.5,"agoMin":30}]'
    Stale gpu ru; Waiter gpu rw5; Cop @fast; Start-Sleep 2; Cop @fast
    Check 'a game alive but idle (no CPU for 30 min): gpu lease reaped' (-not (L gpu))
    TL unqueue gpu -By rw5 | Out-Null
    Seen '[{"pid":999993,"cpu":90,"agoMin":30}]'
    Stale gpu rv; Waiter gpu rw6; Cop @fast; Start-Sleep 2; Cop @fast
    Check 'a game burning CPU: gpu lease not reaped' ((L gpu).by -eq 'rv')
    Clear-Up gpu rv rw6
    Seen '[{"pid":999993,"cpu":100,"agoMin":2}]'
    Stale gpu rx; Waiter gpu rw7; Cop @fast; Start-Sleep 2; Cop @fast
    Check 'quiet for less than -IdleCpuMin: not reaped' ((L gpu).by -eq 'rx')
    Cop @fast -IdleCpuMin 1; Start-Sleep 2; Cop @fast -IdleCpuMin 1
    Check 'and a shorter -IdleCpuMin lets it go' (-not (L gpu))
    TL unqueue gpu -By rw7 | Out-Null; Seen ''; Procs ''

    $llm = '[{"kind":"llm","cpp":false,"idle":IDLE,"pid":999992,"name":"ollama.exe","cmd":"x","full":"ollama.exe runner","started":"2026-01-01T00:00:00Z"}]'
    Procs ($llm.Replace('IDLE', 'false'))
    Check 'a local LLM is noise for quiet' ((TL quiet) -eq 3 -and $last -match 'local LLM loaded')
    Stale gpu rp; Waiter gpu rw21; Cop @fast; Start-Sleep 2; Cop @fast
    Check 'a local LLM on the box: gpu lease not reaped' ((L gpu).by -eq 'rp')
    Clear-Up gpu rp rw21
    Procs ($llm.Replace('IDLE', 'true'))
    Check 'the same LLM probed idle is no noise' ((TL quiet) -eq 0)
    Stale gpu rq; Waiter gpu rw22; Cop @fast; Start-Sleep 2; Cop @fast
    Check 'and probed idle: gpu lease reaped' (-not (L gpu))
    TL unqueue gpu -By rw22 | Out-Null; Procs ''

    # --- strikes as data: a profile's strike kinds are logged, never stopped; a probed daemon only while nobody holds the lease
    $sp = Join-Path $PSScriptRoot 'strike-profile.json'
    function StrikeCop { TL cop -Once -ReapAfterMin 0 -ProfilePath $sp @args | Out-Null }
    function Said([string]$Rx) { return ([regex]::Matches((LogText), $Rx)).Count }
    Procs '[{"kind":"train","cpp":false,"pid":999981,"name":"python.exe","cmd":"train.py","full":"python.exe train.py -log=t.log","started":"2026-01-01T00:00:00Z"},{"kind":"compile","cpp":true,"pid":999982,"name":"cl.exe","cmd":"/c x.cpp","full":"cl.exe /c x.cpp","started":"2026-01-01T00:00:00Z"},{"kind":"llm","cpp":false,"idle":false,"pid":999983,"name":"ollama.exe","cmd":"serve","full":"ollama.exe serve","started":"2026-01-01T00:00:00Z"}]'
    StrikeCop -CopDryRun
    Check 'strike: -CopDryRun says it and logs nothing' ($last -match 'would log a strike: pid 999981' -and (Said 'strike \S+ 99998[123]') -eq 0)
    StrikeCop
    Check 'strike: an agent''s run of a strike kind is logged' ((Said 'strike gpu 999981 \? \(a train run without the gpu lease; not stopped\)') -eq 1)
    Check 'strike: a C++ kind is logged as a build' ((Said 'strike build 999982 \? \(a C\+\+ build without the build lease; not stopped\)') -eq 1)
    Check 'strike: a busy daemon with nobody on the lease is logged' ((Said 'strike gpu 999983 \? \(a busy llm daemon with nobody on the gpu lease; not stopped\)') -eq 1)
    Check 'strike: nothing is stopped' ((Said 'cop-kill \S+ 99998') -eq 0)
    TL take gpu -By sx -EstMin 5 | Out-Null
    Procs '[{"kind":"llm","cpp":false,"idle":false,"pid":999984,"name":"ollama.exe","cmd":"serve","full":"ollama.exe serve","started":"2026-01-01T00:00:00Z"}]'
    StrikeCop
    Check 'strike: a busy daemon while someone holds the lease is not' ((Said 'strike gpu 999984') -eq 0)
    TL release gpu -By sx | Out-Null
    Procs '[{"kind":"llm","cpp":false,"idle":true,"pid":999985,"name":"ollama.exe","cmd":"serve","full":"ollama.exe serve","started":"2026-01-01T00:00:00Z"}]'
    StrikeCop
    Check 'strike: an idle daemon is not' ((Said 'strike gpu 999985') -eq 0)
    Procs '[{"kind":"build","cpp":true,"pid":999986,"name":"UnrealBuildTool.exe","cmd":"x","full":"UnrealBuildTool.exe Game Win64 Development","started":"2026-01-01T00:00:00Z"},{"kind":"build","cpp":false,"pid":999987,"name":"ShaderCompileWorker.exe","cmd":"x","full":"ShaderCompileWorker.exe","started":"2026-01-01T00:00:00Z"}]'
    TL cop -Once -ReapAfterMin 0 | Out-Null
    Check 'strike: the preset still strikes a C++ build, not a shader worker' ((Said 'strike build 999986 \? \(a C\+\+ build without the build lease; not stopped\)') -eq 1 -and (Said 'strike build 999987') -eq 0)
    Procs ''

    # --- sinks: hooks from the profile and the webhook from the environment get each new lease.log line, once
    $hf = Join-Path $Work 'hook-out.txt'; $wf = Join-Path $Work 'webhook-in.txt'; $wpf = Join-Path $Work 'webhook-port.txt'; $wbf = Join-Path $Work 'webhook-body.txt'
    [IO.File]::WriteAllText($wbf, '{}')
    $wsrv = Start-Process $Shell -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$(Join-Path $PSScriptRoot 'probe-server.ps1')`"", '-PortFile', "`"$wpf`"", '-BodyFile', "`"$wbf`"", '-SaveFile', "`"$wf`"") -PassThru -WindowStyle Hidden
    $script:bgs += $wsrv
    [void](Until { Test-Path $wpf } 20)
    $hp = Join-Path $Work 'hook-profile.json'
    $hprof = [IO.File]::ReadAllText($sp) | ConvertFrom-Json
    $hprof | Add-Member -NotePropertyName hooks -NotePropertyValue @([pscustomobject]@{ on = '^(take|release)$'; exe = 'cmd.exe'; args = "/c echo %THOR_EVENT% %THOR_LEASE% %THOR_BY% [%THOR_WEBHOOK_URL%]>> `"$hf`"" })
    [IO.File]::WriteAllText($hp, ($hprof | ConvertTo-Json -Depth 6))
    $env:THOR_WEBHOOK_URL = "http://127.0.0.1:$([IO.File]::ReadAllText($wpf).Trim())/hook"; $env:THOR_WEBHOOK_ON = '^take$'
    function HC { TL cop -Once -ReapAfterMin 0 -ProfilePath $hp | Out-Null }
    try {
        TL take gpu -By hold0 -EstMin 5 | Out-Null; TL release gpu -By hold0 | Out-Null
        HC
        Check 'sinks: the first pass starts at the end of the log' (-not (Test-Path $hf) -and -not (Test-Path $wf) -and (Test-Path (Join-Path $D 'sinks.pos')))
        TL take gpu -By hk -EstMin 5 | Out-Null; TL release gpu -By hk | Out-Null
        HC
        Check 'sinks: a hook gets the event in its environment' (Until { (Test-Path $hf) -and (Get-Content $hf -Raw) -match 'take gpu hk' -and (Get-Content $hf -Raw) -match 'release gpu hk' } 15)
        Check 'sinks: the webhook gets the whole line as JSON' (Until { (Test-Path $wf) -and (Get-Content $wf -Raw) -match '"event":"take"' -and (Get-Content $wf -Raw) -match '"by":"hk"' -and (Get-Content $wf -Raw) -match '"line":"' } 15)
        HC; Start-Sleep 2
        Check 'sinks: a line goes out once' (([regex]::Matches((Get-Content $hf -Raw), 'take gpu hk')).Count -eq 1 -and ([regex]::Matches((Get-Content $wf -Raw), '"event":"take"')).Count -eq 1)
        Check 'sinks: THOR_WEBHOOK_ON filters the webhook' ((Get-Content $wf -Raw) -notmatch '"event":"release"')
        Check 'sinks: a hook never sees the webhook url' ((Get-Content $hf -Raw) -match '\[%THOR_WEBHOOK_URL%\]' -and (Get-Content $hf -Raw) -notmatch '127\.0\.0\.1')
        # A dead endpoint fails once a pass; the rest of the pass's lines are skipped and counted, not each given 3 s.
        $env:THOR_WEBHOOK_URL = 'http://127.0.0.1:1/hook'; $env:THOR_WEBHOOK_ON = $null
        $ef = Join-Path $D 'sinks.err.log'; Remove-Item $ef -Force -ErrorAction SilentlyContinue
        foreach ($k in 1..3) { TL take gpu -By dead$k -EstMin 5 | Out-Null; TL release gpu -By dead$k | Out-Null }
        $sw = [Diagnostics.Stopwatch]::StartNew(); HC; $sw.Stop()
        $el = if (Test-Path $ef) { Get-Content $ef -Raw } else { '' }
        $script:out = "$el (pass took $([int]$sw.Elapsed.TotalSeconds) s)"
        Check 'sinks: a dead webhook fails once a pass and skips the rest' (([regex]::Matches($el, 'webhook: (?!off until)')).Count -eq 1 -and $el -match 'webhook: off until \S+ after a failure; skipped \d+ events')
        $bp = Join-Path $Work 'bad-hook-profile.json'
        $hprof | Add-Member -NotePropertyName webhook -NotePropertyValue 'http://example.invalid/x'
        [IO.File]::WriteAllText($bp, ($hprof | ConvertTo-Json -Depth 6))
        Check 'sinks: a webhook url in a profile file is refused' ((TL status -ProfilePath $bp) -eq 1 -and $last -match 'THOR_WEBHOOK_URL only')
    } finally { $env:THOR_WEBHOOK_URL = $null; $env:THOR_WEBHOOK_ON = $null; try { Stop-Process -Id $wsrv.Id -Force -ErrorAction SilentlyContinue } catch {} }

    Noisy
    Stale gpu re; Waiter gpu rw5; Cop @fast; Start-Sleep 2; Cop @fast
    Check 'a busy card: gpu lease not reaped' ((L gpu).by -eq 're')
    Clear-Up gpu re rw5; Calm

    Procs '[{"kind":"editor","cpp":false,"pid":999992,"name":"UnrealEditor.exe","cmd":"x","full":"UnrealEditor.exe Other.uproject","started":"2026-01-01T00:00:00Z"}]'
    Stale editor rf; Waiter editor rw6; Cop @fast; Start-Sleep 2; Cop @fast
    Check 'an open editor: editor lease not reaped' ((L editor).by -eq 'rf')
    Clear-Up editor rf rw6; Procs ''
    Stale editor rf2; Waiter editor rw7; Cop @fast; Start-Sleep 2; Cop @fast
    Check 'no editor open: editor lease reaped' (-not (L editor))
    TL unqueue editor -By rw7 | Out-Null

    Procs '[{"kind":"build","cpp":true,"pid":999993,"name":"dotnet.exe","cmd":"x","full":"dotnet.exe UnrealBuildTool.dll OtherEditor Win64","started":"2026-01-01T00:00:00Z"}]'
    Stale build rg; Waiter build rw8; Cop @fast; Start-Sleep 2; Cop @fast
    Check 'a C++ build running: build lease not reaped' ((L build).by -eq 'rg')
    Clear-Up build rg rw8
    Procs '[{"kind":"commandlet","cpp":false,"pid":999995,"name":"UnrealEditor-Cmd.exe","cmd":"x","full":"UnrealEditor-Cmd.exe Other.uproject -run=Cook","started":"2026-01-01T00:00:00Z"}]'
    Stale build rg3; Waiter build rw15; Cop @fast; Start-Sleep 2; Cop @fast
    Check 'a cook running: build lease not reaped' ((L build).by -eq 'rg3')
    Clear-Up build rg3 rw15
    Procs '[{"kind":"build","cpp":false,"pid":999994,"name":"cargo.exe","cmd":"x","full":"cargo.exe build","started":"2026-01-01T00:00:00Z"}]'
    Stale build rg2; Waiter build rw9; Cop @fast; Start-Sleep 2; Cop @fast
    Check 'someone else''s cargo does not keep a build lease alive' (-not (L build))
    TL unqueue build -By rw9 | Out-Null; Procs ''

    $rj = Submit gpu -By rh -Exe cmd.exe -ArgList $slow15 -For 'long job' -NoQuiet -EstMin 0.01
    Check 'job runs (reap case)' (Until { (Job $rj.id).state -eq 'running' } 15)
    Waiter gpu rw10; Start-Sleep 2; Cop @fast; Start-Sleep 1; Cop @fast
    Check 'a running job is never reaped' ((Job $rj.id).state -eq 'running' -and (LogText) -notmatch 'reap gpu rh')
    Check 'and finishes' (Until { (Job $rj.id).state -eq 'done' } 25)
    TL unqueue gpu -By rw10 | Out-Null

    # A job whose command sits quiet on CPU past -IdleCpuMin (a download, a remote wait) still keeps its lease.
    $rq = Submit build -By rq -Exe cmd.exe -ArgList '/c ping -n 31 127.0.0.1 >nul' -For 'quiet job' -EstMin 0.01
    Check 'job runs (quiet job case)' (Until { $jq = Job $rq.id; $jq.state -eq 'running' -and $jq.childPid } 15)
    $qc = [int](Job $rq.id).childPid
    Procs ('[{"pid":' + $qc + ',"cpuSec":10}]'); Seen ('[{"pid":' + $qc + ',"cpu":10,"agoMin":30}]')
    Waiter build rw16; Start-Sleep 2; Cop @fast; Start-Sleep 2; Cop @fast
    Check 'a running job quiet on CPU is never reaped' ((Job $rq.id).state -eq 'running' -and (L build).by -eq $rq.runBy -and (LogText) -notmatch 'reap build rq')
    Procs ''; Seen ''
    Check 'and finishes' (Until { (Job $rq.id).state -eq 'done' } 40)
    TL unqueue build -By rw16 | Out-Null

    Stale gpu ri; Waiter gpu rw11; Cop @fast
    TL renew gpu -By ri -EstMin 5 | Out-Null
    TL status | Out-Null
    Check 'a renew clears the idle mark' ($last -notmatch 'nothing running since')
    Start-Sleep 2; Cop @fast
    Check 'a renew keeps it' ((L gpu).by -eq 'ri')
    Clear-Up gpu ri rw11

    Stale gpu rk; Waiter gpu rw12; Cop -ReapAfterMin 0; Start-Sleep 2; Cop -ReapAfterMin 0
    Check '-ReapAfterMin 0 turns it off' ((L gpu).by -eq 'rk')
    Clear-Up gpu rk rw12

    Stale gpu rm; Waiter gpu rw13; Cop -ReapAfterMin 5; Start-Sleep 2; Cop -ReapAfterMin 5
    Check 'not before -ReapAfterMin has passed' ((L gpu).by -eq 'rm')
    Clear-Up gpu rm rw13

    Stale gpu rn; Waiter gpu rw14; Cop @fast; Start-Sleep 2
    TL cop -Once -ScratchDir $scr -CopDryRun -ReapAfterMin 0.01 | Out-Null
    Check '-CopDryRun only says what it would release' ((L gpu).by -eq 'rn' -and $last -match 'would release')
    Clear-Up gpu rn rw14

    # --- a gpu job waits for quiet only if it asks
    Noisy; Procs ''
    $q1 = Submit gpu -By qa -Exe cmd.exe -ArgList $ok -For 'a still' -EstMin 1
    Check 'plain gpu submit does not wait for quiet' (Until { (Job $q1.id).state -eq 'done' } 15)
    Check 'and never parked' ((LogText) -notmatch 'park gpu qa\.')
    $rc = TL submit gpu -By qb -Exe cmd.exe -ArgList $ok -For 'reminder' -EstMin 1
    Check 'submit says timed work adds -Quiet' ($rc -eq 0 -and $last -match 'add -Quiet')
    $rc = TL submit gpu -By qc -Exe cmd.exe -ArgList $ok -For 'both' -Quiet -NoQuiet -EstMin 1
    Check '-Quiet with -NoQuiet is refused' ($rc -eq 1 -and $last -match 'Quiet')
    $q4 = Submit gpu -By qd -Exe cmd.exe -ArgList $ok -For 'old habit' -NoQuiet -EstMin 1
    Check '-NoQuiet still works' (Until { (Job $q4.id).state -eq 'done' } 15)
    $q5 = Submit gpu -By qe -Exe cmd.exe -ArgList $ok -For 'a timing run' -Quiet -EstMin 1
    Check '-Quiet waits for quiet' (Until { (E gpu $q5.runBy).parked -eq 'quiet' })
    Check 'a long park warns in the log' (Until { (LogText) -match "park-long gpu $([regex]::Escape($q5.runBy)) " } 20)
    Check 'and says how out' ((LogText) -match 'park-long .*without -Quiet')
    Tidy $q5.id
    $q6 = Submit gpu -By qf -Exe cmd.exe -ArgList $ok -For 'names a gate' -MaxVramGB 1 -EstMin 1
    Check 'naming one of quiet''s switches asks for quiet' (Until { (E gpu $q6.runBy).parked -eq 'quiet' })
    Tidy $q6.id

    # --- the project gate counts a job still waiting for quiet, and looks again once the GPU settles
    Noisy; Procs $null
    $gGame = '/c exit 0 & rem UnrealEditor.exe C:\Proj\Outpost\Outpost.uproject -game'
    $g1 = Submit gpu -By ga -Exe cmd.exe -ArgList $gGame -For 'game after quiet' -Quiet -AllowBuild -EstMin 1
    Check 'a gated -game job parks for quiet' (Until { (E gpu $g1.runBy).parked -eq 'quiet' })
    $g2 = Submit build -By gb -Exe cmd.exe -ArgList '/c exit 0 & rem Build.bat OutpostEditor Win64 -Project=C:\Proj\Outpost\Outpost.uproject' -For 'build beside it' -NoQuiet -EstMin 1
    Check 'a build of its project waits for the job still waiting for quiet' (Until { Pass; (Job $g2.id).gate -match 'OUTPOST build clashes with game' } 15)
    Tidy $g2.id
    Procs '[{"kind":"build","cpp":true,"idle":false,"pid":901,"name":"UnrealBuildTool.exe","cmd":"OutpostEditor Win64","full":"UnrealBuildTool.exe OutpostEditor Win64 Development -Project=C:/Proj/Outpost/Outpost.uproject","started":"2026-01-01T00:00:00Z"}]'
    Calm
    Check 'quiet, but a build started meanwhile: the gate holds it' (Until { (Job $g1.id).waiting -match '^gate: ' } 25)
    Check 'the log says so' ((LogText) -match "gate gpu $([regex]::Escape($g1.runBy)) job $($g1.id) waits after its quiet wait")
    Check 'it started nothing and holds no lease' ((Job $g1.id).state -eq 'starting' -and -not (Job $g1.id).childPid -and (L gpu).by -ne $g1.runBy)
    Procs $null
    Check 'the build gone, it runs' (Until { (Job $g1.id).state -eq 'done' } 30)
    Check 'and the log says the gate cleared' ((LogText) -match "gate gpu $([regex]::Escape($g1.runBy)) job $($g1.id) clear")
    Noisy   # the board check below needs the card noisy, as the sections before left it

    # --- the colour board
    $a2 = Bg run gpu -By a2 -Exe cmd.exe -ArgList $ok -TimeoutMin 1 -SettleSec 3
    [void](Until { (E gpu a2).parked -eq 'quiet' })
    $frame = (& $Shell -NoProfile -ExecutionPolicy Bypass -File $tl watch -Frame -Cols 150 -Rows 50 -Dir $D 2>&1 | ForEach-Object { "$_" }) -join "`n"
    $plain = $frame -replace "\x1b\[[0-9;?]*[A-Za-z]", ''
    $script:last = $plain
    Check 'colour board: gpu FREE, not KEPT' ($plain -match 'GPU\s+.*FREE' -and $plain -notmatch 'GPU\s+.*KEPT')
    Check 'colour board: the waiter says it stands aside' ($plain -match 'a2 .*aside')
    Stop-Process -Id $a2.Id -Force -ErrorAction SilentlyContinue
} finally {
    foreach ($b in $script:bgs) { Stop-Process -Id $b.Id -Force -ErrorAction SilentlyContinue }
    $stubName = [regex]::Escape($tl)
    foreach ($c in @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe' or Name='powershell.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match $stubName })) { Stop-Process -Id $c.ProcessId -Force -ErrorAction SilentlyContinue }
    Remove-Item Env:\THOR_MUTEX -ErrorAction SilentlyContinue
    if (-not $Keep) { Start-Sleep -Seconds 1; Remove-Item $Work -Recurse -Force -ErrorAction SilentlyContinue }
}
Write-Host ""
Write-Host "quiet wait: $($script:pass) passed, $($script:fail) failed" -ForegroundColor $(if ($script:fail) { 'Red' } else { 'Green' })
exit $(if ($script:fail) { 1 } else { 0 })
