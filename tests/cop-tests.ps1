# cop-tests.ps1 - the cop's stop path: an agent's -game run the gpu lease doesn't cover is stopped, logged and told; a
# covered run, a human's run and a run of unknown origin are spared; -CopGraceSec and -CopDryRun hold back. The runs are real
# sleeper processes that a stubbed Get-Procs in a copy of thor.ps1 presents as -game runs, so the stop, the re-check of the
# pid and Tell-Agent run for real. Needs no GPU. Usage: pwsh tests\cop-tests.ps1 [-Shell pwsh|powershell]
param([string]$Shell = 'pwsh')
$ErrorActionPreference = 'Stop'
$env:THOR_CONFIG = 'none'   # a box's ~\.thor\config.json must not reach the tests
$env:THOR_PROFILE = 'builtin'
$root = Split-Path -Parent $PSScriptRoot
$Work = Join-Path ([IO.Path]::GetTempPath()) ("thor-cop-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
$D = Join-Path $Work 'state'; $scr = Join-Path $Work 'scratch'
New-Item -ItemType Directory -Force $D, (Join-Path $scr 'ra') | Out-Null
# Its own locks: a live cop or queue on the box can't reach the suite, and the suite's cop never waits on the box's.
$env:THOR_MUTEX = 'T' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
$U8 = New-Object Text.UTF8Encoding $false
$pass = 0; $fail = 0; $out = ''
function Check([string]$Name, [bool]$Cond) {
    if ($Cond) { $script:pass++; Write-Host "PASS $Name" -ForegroundColor Green }
    else { $script:fail++; Write-Host "FAIL $Name" -ForegroundColor Red; Write-Host ($script:out -split "`n" | Select-Object -First 15 | Out-String) }
}
# Get-Procs from fake_procs.json: a real pid gets its real start time (the cop re-checks it before a stop), a made-up one is
# agoSec old. Entries with a kind are runs; the rest are only parents.
$stub = @'
# ---- test stubs ----
function Get-Procs {
    $script:ParentOf = @{}; $script:Info = @{}; $out = @()
    $all = [IO.File]::ReadAllText((Join-Path $Dir 'fake_procs.json')) | ConvertFrom-Json   # 5.1 hands an array over as one object: unroll it apart
    foreach ($p in $all) {
        $gp = Get-Process -Id ([int]$p.pid) -ErrorAction SilentlyContinue
        $st = if ($gp -and -not $p.agoSec) { $gp.StartTime.ToUniversalTime() } else { [DateTime]::UtcNow.AddSeconds(-[double]$p.agoSec) }
        $script:ParentOf[[int]$p.pid] = [int]$p.ppid
        $script:Info[[int]$p.pid] = @{ name = [string]$p.name; cmd = [string]$p.cmd; parent = [int]$p.ppid; started = $st; cpu = $null }
        if ($p.kind) { $out += [pscustomobject]@{ kind = [string]$p.kind; cpp = $false; idle = $false; pid = [int]$p.pid; name = [string]$p.name; cmd = [string]$p.cmd; full = [string]$p.cmd; started = $st } }
    }
    return $out
}

'@
$thorSrc = [IO.File]::ReadAllText((Join-Path $root 'thor.ps1'))
$mark = '# ---- verbs ---'
if ($thorSrc.IndexOf($mark) -lt 0) { throw 'no verbs marker in the tool' }
$thor = Join-Path $Work 'thor_stub.ps1'
[IO.File]::WriteAllText($thor, $thorSrc.Replace($mark, $stub + $mark), $U8)
Copy-Item -LiteralPath (Join-Path $root 'lib') -Destination $Work -Recurse -Force   # the copy dot-sources its modules from lib\ beside it
function T { $o = & $Shell -NoProfile -ExecutionPolicy Bypass -File $thor @args -Dir $D 2>&1 | ForEach-Object { "$_" }; $script:out = $o -join "`n"; return $LASTEXITCODE }
function Cop { [void](T cop -Once -ScratchDir $scr @args) }
function Sleeper { Start-Process $Shell -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Seconds 600') -WindowStyle Hidden -PassThru }
function Alive([int]$P) { [bool](Get-Process -Id $P -ErrorAction SilentlyContinue) }
function Log { $f = Join-Path $D 'lease.log'; if (Test-Path $f) { return [IO.File]::ReadAllText($f) }; return '' }
function Box($Procs) { [IO.File]::WriteAllText((Join-Path $D 'fake_procs.json'), (ConvertTo-Json -InputObject @($Procs) -Depth 4), $U8) }
$sl = @()
try {
    $agent = Sleeper; $cov = Sleeper; $human = Sleeper; $unk = Sleeper; $sl = @($agent, $cov, $human, $unk)
    Start-Sleep -Milliseconds 500
    $abslog = Join-Path $Work 'agent-run.log'; [IO.File]::WriteAllText($abslog, "run log`r`n", $U8)
    $game = 'UnrealEditor.exe C:\Proj\Outpost\Outpost.uproject -game -windowed'
    Box @(
        @{ pid = $agent.Id; ppid = 4; name = 'UnrealEditor.exe'; kind = 'game'; cmd = "$game -ExecCmds=quit -abslog=`"$abslog`" -By ra" },
        @{ pid = $cov.Id; ppid = 4; name = 'UnrealEditor.exe'; kind = 'game'; cmd = "$game -ExecCmds=quit -By rc" },
        @{ pid = 900001; ppid = 4; name = 'explorer.exe'; agoSec = 86400; cmd = 'C:\Windows\explorer.exe' },
        @{ pid = $human.Id; ppid = 900001; name = 'UnrealEditor.exe'; kind = 'game'; cmd = $game },
        @{ pid = $unk.Id; ppid = 900002; name = 'UnrealEditor.exe'; kind = 'game'; cmd = $game })
    # The covered run's agent holds the gpu lease tied to its pid.
    [void](T take gpu -By rc -For 'covered run' -EstMin 10 -HolderPid $cov.Id)
    Check 'the covered run''s lease is taken' ($LASTEXITCODE -eq 0)

    Cop -CopGraceSec 3600
    Check 'inside -CopGraceSec nothing is stopped' ((Alive $agent.Id) -and (Log) -notmatch 'cop-kill')
    Cop -CopGraceSec 0 -CopDryRun
    Check '-CopDryRun says what it would stop' ($out -match "would stop pid $($agent.Id) \[ra\] \(the gpu lease is rc's and doesn't cover it\)")
    Check '-CopDryRun stops nothing' ((Alive $agent.Id) -and (Log) -notmatch 'cop-kill')
    Check '-CopDryRun names no spared run' ($out -notmatch "would stop pid ($($cov.Id)|$($human.Id)|$($unk.Id))\b")

    Cop -CopGraceSec 0
    Start-Sleep -Milliseconds 500
    Check 'an agent''s uncovered -game run is stopped' (-not (Alive $agent.Id))
    Check 'the stop is logged as cop-kill with its agent and why' ((Log) -match "cop-kill gpu $($agent.Id) ra \(the gpu lease is rc's and doesn't cover it\)")
    Check 'the run''s -abslog gets the reason and the fix' ([IO.File]::ReadAllText($abslog) -match "\[THOR COP\] .*stopped this run \(pid $($agent.Id)\)" -and [IO.File]::ReadAllText($abslog) -match 'thor\.ps1 hold gpu -By ra')
    $note = Join-Path $scr 'ra\THOR_COP.txt'
    Check 'the agent''s scratch folder gets THOR_COP.txt' ((Test-Path $note) -and [IO.File]::ReadAllText($note) -match "stopped this run \(pid $($agent.Id)\)")
    Check 'a run its gpu lease covers is spared' (Alive $cov.Id)
    Check 'a human''s run (explorer up its chain) is spared' (Alive $human.Id)
    Check 'a run of unknown origin is spared' (Alive $unk.Id)
    Check 'only one stop is logged' (([regex]::Matches((Log), 'cop-kill')).Count -eq 1)

    # A pid-less gpu lease covers one run: the oldest started after it was taken. A second agent run is stopped.
    [void](T release gpu -By rc)
    [void](T take gpu -By rd -For 'pid-less' -EstMin 10)
    $first = Sleeper; Start-Sleep -Milliseconds 1200; $second = Sleeper; $sl += $first, $second; Start-Sleep -Milliseconds 500
    Box @(@{ pid = $first.Id; ppid = 4; name = 'UnrealEditor.exe'; kind = 'game'; cmd = "$game -ExecCmds=quit -By rd" },
        @{ pid = $second.Id; ppid = 4; name = 'UnrealEditor.exe'; kind = 'game'; cmd = "$game -ExecCmds=quit -By re" })
    Cop -CopGraceSec 0
    Start-Sleep -Milliseconds 500
    Check 'a pid-less lease covers the first run after it' (Alive $first.Id)
    Check 'a second run is stopped' (-not (Alive $second.Id))
    Check 'its reason names the lease''s holder' ((Log) -match "cop-kill gpu $($second.Id) re \(the gpu lease is rd's and doesn't cover it\)")
    # With no gpu lease at all, the reason says so.
    [void](T release gpu -By rd)
    $bare = Sleeper; $sl += $bare; Start-Sleep -Milliseconds 500
    Box @(@{ pid = $bare.Id; ppid = 4; name = 'UnrealEditor.exe'; kind = 'game'; cmd = "$game -ExecCmds=quit -By rf" })
    Cop -CopGraceSec 0
    Start-Sleep -Milliseconds 500
    Check 'with no gpu lease the run is stopped' (-not (Alive $bare.Id))
    Check 'and the reason says it ran without one' ((Log) -match "cop-kill gpu $($bare.Id) rf \(it ran without the gpu lease\)")
} finally {
    foreach ($p in $sl) { try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch {} }
    Start-Sleep -Seconds 1
    Remove-Item $Work -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item Env:\THOR_MUTEX -ErrorAction SilentlyContinue
}
Write-Host ""
Write-Host "$pass passed, $fail failed" -ForegroundColor $(if ($fail) { 'Red' } else { 'Green' })
exit $(if ($fail) { 1 } else { 0 })
