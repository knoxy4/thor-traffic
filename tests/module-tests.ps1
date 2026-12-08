# module-tests.ps1 - the split into lib\: thor.ps1 refuses to run without its modules, the modules share one script scope,
# and the per-pass caches (the jobs read, the strike count, the reaper's GPU reading) give the same answers as a fresh read.
# The cache checks run inside a copy of thor.ps1, with a block inserted before the verbs marker that calls the module
# functions directly and exits before any verb runs. Needs no GPU. Usage: pwsh tests\module-tests.ps1 [-Shell pwsh|powershell]
param([string]$Shell = 'pwsh')
$ErrorActionPreference = 'Stop'
$env:THOR_CONFIG = 'none'   # a box's ~\.thor\config.json must not reach the tests
$env:THOR_PROFILE = 'builtin'
$root = Split-Path -Parent $PSScriptRoot
$Work = Join-Path ([IO.Path]::GetTempPath()) ("thor-mod-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
$D = Join-Path $Work 'state'
New-Item -ItemType Directory -Force $D | Out-Null
$env:THOR_MUTEX = 'T' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
$U8 = New-Object Text.UTF8Encoding $false
$pass = 0; $fail = 0; $out = ''
function Check([string]$Name, [bool]$Cond) {
    if ($Cond) { $script:pass++; Write-Host "PASS $Name" -ForegroundColor Green }
    else { $script:fail++; Write-Host "FAIL $Name" -ForegroundColor Red; Write-Host ($script:out -split "`n" | Select-Object -First 15 | Out-String) }
}
function Run([string]$Tool) { $o = & $Shell -NoProfile -ExecutionPolicy Bypass -File $Tool status -Dir $D 2>&1 | ForEach-Object { "$_" }; $script:out = $o -join "`n"; return $LASTEXITCODE }
try {
    $src = [IO.File]::ReadAllText((Join-Path $root 'thor.ps1'))
    $mark = '# ---- verbs ---'
    if ($src.IndexOf($mark) -lt 0) { throw 'no verbs marker in the tool' }

    # --- thor.ps1 alone, without lib\ beside it: a clear refusal, not a failure halfway through
    $alone = Join-Path $Work 'alone'; New-Item -ItemType Directory -Force $alone | Out-Null
    Copy-Item -LiteralPath (Join-Path $root 'thor.ps1') -Destination $alone
    $x = Run (Join-Path $alone 'thor.ps1')
    Check 'layout: thor.ps1 without its lib folder exits 1 and names the missing module' ($x -eq 1 -and $script:out -match 'lib[\\/]profile\.ps1 is missing')

    # --- the shipped copy, with its modules, runs a verb
    $x = Run (Join-Path $root 'thor.ps1')
    Check 'layout: thor.ps1 with lib\ runs status' ($x -eq 0 -and $script:out -match 'Leases')

    # --- in-process: call the module functions in the script scope the modules share
    $probe = @'
# ---- module probe ----
$r = [ordered]@{}
$r.names = [bool](Get-Command Match-Kind -ErrorAction SilentlyContinue) -and [bool](Get-Command Walk-Parents -ErrorAction SilentlyContinue) -and
    -not (Get-Command Kind-Of -ErrorAction SilentlyContinue) -and -not (Get-Command Walk-Up -ErrorAction SilentlyContinue)
$r.runner = [string]$script:ThorPath
Log-Line 'cop-kill gpu 123 s001'
$r.s1 = [int](Strikes-Today)['s001']
$r.s1again = [int](Strikes-Today)['s001']
Log-Line 'strike build 456 s001'
$r.s2 = [int](Strikes-Today)['s001']
New-Item -ItemType Directory -Force $JobDir | Out-Null
$script:JobsMemo = @{}
$r.j0 = @(Recent-Jobs).Count
Write-Job ([pscustomobject]@{ id = 'm1.j1'; state = 'queued'; runBy = 'm1.j1' })
$r.j1 = @(Recent-Jobs).Count
[IO.File]::WriteAllText((Join-Path $JobDir 'm2.j1.json'), '{ "id": "m2.j1", "state": "queued" }')
$r.j1pass = @(Recent-Jobs).Count
$script:JobsMemo = $null
$r.j2 = @(Recent-Jobs).Count
$lp = [pscustomobject]@{ lease = 'gpu'; by = 'x'; taken = (Now-Iso) }
$r.hot = [bool](Lease-Busy 'gpu' $lp @() ([pscustomobject]@{ util = 99 }))
$r.cold = [bool](Lease-Busy 'gpu' $lp @() ([pscustomobject]@{ util = 1 }))
$r.memoAfter = $null -eq $script:JobsMemo
$null = Board-Model
$r.memoAfterBoard = $null -eq $script:JobsMemo
Write-Output ('PROBE ' + ($r | ConvertTo-Json -Compress))
exit 0

'@
    $copy = Join-Path $Work 'thor_probe.ps1'
    [IO.File]::WriteAllText($copy, $src.Replace($mark, $probe + $mark), $U8)
    Copy-Item -LiteralPath (Join-Path $root 'lib') -Destination $Work -Recurse -Force
    $x = Run $copy
    $line = @($script:out -split "`n" | Where-Object { $_ -like 'PROBE *' }) | Select-Object -Last 1
    $r = if ($line) { $line.Substring(6) | ConvertFrom-Json } else { $null }
    Check 'probe: ran inside the copy and exited 0' ($x -eq 0 -and $null -ne $r)
    if ($r) {
        Check 'names: Match-Kind and Walk-Parents, and the old names are gone' ([bool]$r.names)
        Check 'runner: a job runner starts thor.ps1 itself, not a module' ($r.runner -eq $copy)
        Check 'strikes: counted from lease.log' ($r.s1 -eq 1 -and $r.s1again -eq 1)
        Check 'strikes: a new line in lease.log is counted on the next read' ($r.s2 -eq 2)
        Check 'jobs: inside a pass, a job this process writes shows on the next read' ($r.j0 -eq 0 -and $r.j1 -eq 1)
        Check "jobs: inside a pass, the folder is read once (another process's job waits for the next pass)" ($r.j1pass -eq 1)
        Check 'jobs: outside a pass, every read is fresh' ($r.j2 -eq 2)
        Check 'reaper: Lease-Busy judges the card by the GPU reading it is handed' ($r.hot -and -not $r.cold)
        Check 'board: a frame leaves no jobs cache behind' ($r.memoAfter -and $r.memoAfterBoard)
    }
} finally {
    Remove-Item $Work -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ""
Write-Host "$pass passed, $fail failed" -ForegroundColor $(if ($fail) { 'Red' } else { 'Green' })
exit $(if ($fail) { 1 } else { 0 })
