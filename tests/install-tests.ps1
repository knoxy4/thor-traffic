# install-tests.ps1 - the installers and the HUD feed. install-cop.ps1's task command (-Print) and -Check; install-board.ps1's
# Terminal fragment and shortcut, written to throwaway folders; install-wallpaper.ps1's three scenes, built into a stand-in
# Wallpaper Engine folder; thor_hud.py's lease liveness against thor.ps1's own Lease-State, case by case; and the HUD's unit
# tests (tests\test_thor_hud.py). Nothing here touches the box's tasks, desktop or Wallpaper Engine, except under CI
# ($env:CI = 'true'), where install-cop.ps1 also registers and removes a real task under a throwaway name.
# Needs no GPU; the HUD checks need Python 3 (skipped, and said so, without it). Usage: pwsh tests\install-tests.ps1 [-Shell pwsh|powershell]
param([string]$Shell = 'pwsh')
$ErrorActionPreference = 'Stop'
$env:THOR_CONFIG = 'none'   # a box's ~\.thor\config.json must not reach the tests
$env:THOR_PROFILE = 'builtin'
$root = Split-Path -Parent $PSScriptRoot
$thor = Join-Path $root 'thor.ps1'
$Work = Join-Path ([IO.Path]::GetTempPath()) ("thor-inst-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $Work | Out-Null
$env:THOR_MUTEX = 'T' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
$U8 = New-Object Text.UTF8Encoding $false
$pass = 0; $fail = 0; $out = ''
function Check([string]$Name, [bool]$Cond) {
    if ($Cond) { $script:pass++; Write-Host "PASS $Name" -ForegroundColor Green }
    else { $script:fail++; Write-Host "FAIL $Name" -ForegroundColor Red; Write-Host ($script:out -split "`n" | Select-Object -First 15 | Out-String) }
}
# Windows PowerShell 5.1 turns a child's stderr line into a terminating error under Stop: native calls run under Continue.
function Native([scriptblock]$B) { $ErrorActionPreference = 'Continue'; & $B }
function Run([string]$Script) { $ErrorActionPreference = 'Continue'; $o = & $Shell -NoProfile -ExecutionPolicy Bypass -File $Script @args 2>&1 | ForEach-Object { "$_" }; $script:out = $o -join "`n"; return $LASTEXITCODE }
function Put([string]$Path, $Obj) { New-Item -ItemType Directory -Force (Split-Path -Parent $Path) | Out-Null; [IO.File]::WriteAllText($Path, ($Obj | ConvertTo-Json -Depth 5), $U8) }
$py = @('python', 'python3') | ForEach-Object { Get-Command $_ -CommandType Application -ErrorAction SilentlyContinue } | Select-Object -First 1
$keepLad = $env:LOCALAPPDATA
try {
    # --- install-cop.ps1: the task's command line, without registering anything
    $cop = Join-Path $root 'install-cop.ps1'
    $x = Run $cop -Print
    $t = if ($x -eq 0) { $script:out | ConvertFrom-Json } else { $null }
    Check 'install-cop -Print: JSON, conhost --headless, thor.ps1 cop -CopWait, from the repo folder' ($null -ne $t -and $t.execute -like '*\System32\conhost.exe' -and
        $t.arguments -like '--headless "*' -and $t.arguments.Contains("-File `"$thor`" cop -CopWait") -and $t.arguments -notmatch '-Dir' -and $t.workingDirectory -eq $root)
    $x = Run $cop -Print -Dir "$Work\st\"
    $t = if ($x -eq 0) { $script:out | ConvertFrom-Json } else { $null }
    Check 'install-cop -Print -Dir: a trailing backslash is dropped (it would end the quoted argument)' ($null -ne $t -and $t.arguments.EndsWith("-Dir `"$Work\st`""))
    Push-Location $Work
    try { $x = Run $cop -Print -Dir 'rel' } finally { Pop-Location }
    $t = if ($x -eq 0) { $script:out | ConvertFrom-Json } else { $null }
    Check 'install-cop -Print -Dir: a relative folder is made absolute from where it was given' ($null -ne $t -and $t.arguments.EndsWith("-Dir `"$Work\rel`""))
    $x = Run $cop -Print -Dir 'C:\'
    $t = if ($x -eq 0) { $script:out | ConvertFrom-Json } else { $null }
    Check 'install-cop -Print -Dir C:\: the root keeps its backslash, doubled before the quote' ($null -ne $t -and $t.arguments.EndsWith('-Dir "C:\\"'))
    $tn = 'ThorTraffic test ' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $x = Run $cop -Check -TaskName $tn
    Check 'install-cop -Check: no task and no cop is exit 2, and says both' ($x -eq 2 -and $script:out -match 'not installed' -and $script:out -match 'NOT running')
    $m = New-Object Threading.Mutex($true, "Global\$($env:THOR_MUTEX)_cop")
    try { $x = Run $cop -Check -TaskName $tn } finally { $m.ReleaseMutex(); $m.Dispose() }
    Check 'install-cop -Check: sees a cop by its mutex (exit 2 still: no task)' ($x -eq 2 -and $script:out -match 'a cop is running')
    if ($env:CI -eq 'true') {
        $x = Run $cop -TaskName $tn -Dir "$Work\st"
        $tk = Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue
        $a = if ($tk) { $tk.Actions[0] } else { $null }
        Check 'install-cop (CI): registers the task with the -Print command' ($x -eq 0 -and $a -and $a.Execute -like '*conhost.exe' -and $a.Arguments.EndsWith("-Dir `"$Work\st`"") -and
            $tk.Settings.MultipleInstances -eq 'IgnoreNew' -and @($tk.Triggers).Count -eq 1)
        $x = Run $cop -Uninstall -TaskName $tn
        Check 'install-cop -Uninstall (CI): the task is gone' ($x -eq 0 -and -not (Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue))
    }

    # --- install-board.ps1: fragment and shortcut, in throwaway folders
    $env:LOCALAPPDATA = Join-Path $Work 'lad'; $desk = Join-Path $Work 'desk'
    New-Item -ItemType Directory -Force $env:LOCALAPPDATA, $desk | Out-Null
    $board = Join-Path $root 'install-board.ps1'
    $frag = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows Terminal\Fragments\ThorTraffic\thor_traffic.json'
    $lnk = Join-Path $desk 'Thor Traffic.lnk'
    $hasPwsh = [bool](Get-Command pwsh -ErrorAction SilentlyContinue)
    $x = Run $board -ShortcutDir $desk -Cols 120 -Rows 40
    if (-not $hasPwsh) { Check 'install-board: without pwsh it says how to get it' ($x -ne 0 -and $script:out -match 'winget install Microsoft.PowerShell') }
    else {
        $f = if (Test-Path $frag) { [IO.File]::ReadAllText($frag) | ConvertFrom-Json } else { $null }
        $p0 = if ($f) { @($f.profiles)[0] } else { $null }
        Check 'install-board: a Terminal fragment that runs thor.ps1 watch from the repo' ($x -eq 0 -and $p0 -and $p0.commandline.Contains("-File `"$thor`" watch") -and
            $p0.startingDirectory -eq $root -and $p0.guid -eq '{8a4f2c1e-3b7d-4e9a-9c51-2f6d0b8e7a13}')
        $s = if (Test-Path $lnk) { (New-Object -ComObject WScript.Shell).CreateShortcut($lnk) } else { $null }
        $viaWt = $s -and $s.TargetPath -like '*wt.exe'
        Check 'install-board: a shortcut to the board, sized when it opens in Windows Terminal' ($s -and $s.Arguments.Contains("-File `"$thor`" watch") -and $s.WorkingDirectory -eq $root -and
            ((-not $viaWt -and $s.TargetPath -like '*pwsh*') -or ($viaWt -and $s.Arguments.Contains('--size 120,40'))))
        $x = Run $board -Uninstall -ShortcutDir $desk
        Check 'install-board -Uninstall: fragment and shortcut gone' ($x -eq 0 -and -not (Test-Path $frag) -and -not (Test-Path $lnk))
    }
    $env:LOCALAPPDATA = $keepLad

    # --- install-wallpaper.ps1: the scenes, built into a stand-in Wallpaper Engine folder
    $wall = Join-Path $root 'wallpaper\install-wallpaper.ps1'
    $x = Run $wall -WallpaperEngine (Join-Path $Work 'no-such-folder')
    Check 'install-wallpaper: a missing Wallpaper Engine folder is a clear error' ($x -ne 0 -and $script:out -match 'Wallpaper Engine not found')
    $we = Join-Path $Work 'we'; New-Item -ItemType Directory -Force $we | Out-Null
    $o = Native { & $Shell -NoProfile -ExecutionPolicy Bypass -Command "& '$wall' -WallpaperEngine '$we' -Port 47999 -Leases gpu,train; exit `$LASTEXITCODE" 2>&1 | ForEach-Object { "$_" } }
    $x = $LASTEXITCODE; $script:out = $o -join "`n"
    $proj = Join-Path $we 'projects\myprojects'
    $ok = $x -eq 0
    foreach ($n in 'sky', 'valley', 'tower') {
        $d = Join-Path $proj "thor_$n"
        foreach ($fl in 'index.html', 'wall.jpg', 'preview.jpg', 'cfg.js', 'project.json') { if (-not (Test-Path (Join-Path $d $fl))) { $ok = $false } }
        try { $pj = [IO.File]::ReadAllText((Join-Path $d 'project.json')) | ConvertFrom-Json; if ($pj.file -ne 'index.html' -or $pj.type -ne 'web' -or $pj.preview -ne 'preview.jpg') { $ok = $false } } catch { $ok = $false }
    }
    Check 'install-wallpaper: builds sky, valley and tower, each a web project with its page, picture and preview' $ok
    function Cfg([string]$N) { $c = [IO.File]::ReadAllText((Join-Path $proj "thor_$N\cfg.js")); return ($c -replace '^window\.CFG=', '' -replace ';$', '') | ConvertFrom-Json }
    $sky = try { Cfg 'sky' } catch { $null }
    $tok = (Get-Content (Join-Path $root 'wallpaper\hud_token.txt') -Raw).Trim()
    Check "install-wallpaper: the sky scene's HUD reads the feed's port, the lease order given and the feed's token" ($sky -and $sky.mode -eq 'sky' -and
        $sky.hud.url -eq 'http://127.0.0.1:47999' -and (@($sky.hud.leases) -join ',') -eq 'gpu,train' -and $sky.hud.key -eq $tok -and $tok -match '^[0-9a-f]{32}$')
    $val = try { Cfg 'valley' } catch { $null }
    Check 'install-wallpaper: only the sky scene carries the HUD (and its token)' ($val -and $val.mode -eq 'road' -and -not $val.hud)

    # --- thor_hud.py: the same liveness as thor.ps1's Lease-State, and its unit tests
    if (-not $py) { Write-Host 'SKIP HUD checks: no python on PATH' -ForegroundColor Yellow }
    else {
        $hd = Join-Path $root 'wallpaper'
        $me = [string](Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
        $gone = Start-Process $Shell -ArgumentList @('-NoProfile', '-Command', 'exit 0') -WindowStyle Hidden -PassThru; $gone.WaitForExit()
        $iso = { param($m) [DateTime]::UtcNow.AddMinutes($m).ToString('yyyy-MM-ddTHH:mm:ssZ') }
        $cases = @(
            @{ name = 'held, before its expiry'; L = @{ by = 'a'; until = (& $iso 20) } }
            @{ name = 'past its expiry'; L = @{ by = 'a'; until = (& $iso -2) } }
            @{ name = 'its process is gone'; L = @{ by = 'a'; until = (& $iso 20); pid = $gone.Id; pidStart = '638000000000000000' } }
            @{ name = 'its process runs on past the expiry'; L = @{ by = 'a'; until = (& $iso -2); pid = $PID; pidStart = $me } }
            @{ name = 'its pid now belongs to another process'; L = @{ by = 'a'; until = (& $iso 20); pid = $PID; pidStart = '638000000000000000' } }
            @{ name = 'its process runs, no start stamp, past expiry'; L = @{ by = 'a'; until = (& $iso -2); pid = $PID } }
        )
        $hudPy = "import json, sys; sys.path.insert(0, sys.argv[1]); import thor_hud as h; h.make_thor_stats(sys.argv[2], ['gpu'])(); print(json.dumps(h.STATE['thor']['leases']['gpu']['by']))"
        foreach ($c in $cases) {
            $D = Join-Path $Work ('hud-' + [Guid]::NewGuid().ToString('N').Substring(0, 6))
            $L = $c.L; $L.lease = 'gpu'; $L.taken = (& $iso -30)
            Put (Join-Path $D 'leases\gpu.json') $L
            $st = (Native { & $Shell -NoProfile -ExecutionPolicy Bypass -File $thor status -Json -Dir $D 2>$null | Out-String } | ConvertFrom-Json).leases.gpu.state
            $hb = Native { & $py.Source -c $hudPy $hd $D 2>&1 | Out-String }
            $script:out = "thor.ps1: $st; thor_hud.py: $hb"
            Check "HUD liveness matches Lease-State: $($c.name) ($st)" ((($st -eq 'live') -eq ($hb.Trim() -eq '"a"')) -and $st)
        }
        $o = Native { & $py.Source -m unittest discover -s $PSScriptRoot -p 'test_*.py' 2>&1 | ForEach-Object { "$_" } }
        $x = $LASTEXITCODE; $script:out = $o -join "`n"
        $ran = [regex]::Match($script:out, 'Ran (\d+) tests?')
        Check "HUD unit tests (test_thor_hud.py): $(if ($ran.Success) { $ran.Groups[1].Value } else { 0 }) ran, all passed" ($x -eq 0 -and $ran.Success -and [int]$ran.Groups[1].Value -gt 0)
    }
} finally {
    $env:LOCALAPPDATA = $keepLad
    Remove-Item $Work -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ""
Write-Host "$pass passed, $fail failed" -ForegroundColor $(if ($fail) { 'Red' } else { 'Green' })
exit $(if ($fail) { 1 } else { 0 })
