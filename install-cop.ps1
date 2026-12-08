# install-cop.ps1 - keep the Thor cop (and the dispatcher) running whether or not a board window is open.
# Registers a logon task "ThorTraffic cop" that runs `thor.ps1 cop -CopWait` with no window (conhost --headless), and
# re-checks every 5 minutes so a cop that died comes back. -CopWait: while a board window's cop holds the cop mutex, the
# task's cop waits and takes over when that window closes. The cop pass also runs the dispatcher, so queued jobs start
# even when nobody is watching.
# Usage: .\install-cop.ps1 [-Check] [-Uninstall] [-StartNow] [-Dir <state dir>] [-Print]
# -Print shows the command the task would run, as JSON, and registers nothing.
param([switch]$Check, [switch]$Uninstall, [switch]$StartNow, [string]$TaskName = 'ThorTraffic cop', [string]$Dir = '', [switch]$Print)
$ErrorActionPreference = 'Stop'
$tl = Join-Path $PSScriptRoot 'thor.ps1'
if (-not (Test-Path $tl)) { throw "missing $tl" }
function Cop-Procs {
    @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe' or Name='powershell.exe'" |
        Where-Object { $_.CommandLine -match 'thor\.ps1"?\s+(cop|watch)(\s|$)' })
}
function Cop-Held {
    # thor.ps1's mutex base: THOR_MUTEX, else the machine config's (header: Machine config), else the default.
    $mb = [string]$env:THOR_MUTEX
    $cfg = if ($env:THOR_CONFIG) { $env:THOR_CONFIG } else { Join-Path $env:USERPROFILE '.thor\config.json' }
    if (-not $mb -and $cfg -ne 'none' -and (Test-Path -LiteralPath $cfg)) { try { $mb = [string]([IO.File]::ReadAllText($cfg) | ConvertFrom-Json).mutex } catch {} }
    if ($mb -notmatch '^[A-Za-z0-9_.-]{1,40}$') { $mb = 'ThorTraffic' }
    $m = New-Object Threading.Mutex($false, "Global\$($mb)_cop")
    try { $free = $m.WaitOne(0) } catch { $free = $true }   # abandoned (its cop was killed) = free, and ours after the exception
    if ($free) { try { $m.ReleaseMutex() } catch {} }
    $m.Dispose(); return -not $free
}
$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue

if ($Check) {
    $on = Cop-Held
    $state = if ($task) { "installed ($($task.State))" } else { 'not installed' }
    Write-Host "thor cop task: $state; a cop is $(if ($on) { 'running' } else { 'NOT running' })" -ForegroundColor $(if ($task -and $on) { 'Green' } else { 'Yellow' })
    foreach ($p in Cop-Procs) { Write-Host "  pid $($p.ProcessId): $($p.CommandLine)" }
    if ($task -and $on) { exit 0 } else { exit 2 }
}
if ($Uninstall) {
    if ($task) { Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue; Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false }
    foreach ($p in Cop-Procs) { if ($p.CommandLine -match '\scop(\s|$)') { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue } }
    Write-Host 'thor cop task: removed' -ForegroundColor Green; exit 0
}

$pw = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
if (-not $pw) { $pw = (Get-Command powershell).Source }
$psArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$tl`" cop -CopWait"
# An absolute folder, with no trailing backslash: "C:\x\" would end the quoted argument early. The task starts in this folder,
# so a relative -Dir would mean a folder under the repo.
if ($Dir) {
    $Dir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Dir)
    if ($Dir.Length -gt 3) { $Dir = $Dir.TrimEnd('\', '/') }
    $psArgs += ' -Dir "' + ($Dir -replace '(\\+)$', '$1$1') + '"'
}
$conhost = Join-Path $env:SystemRoot 'System32\conhost.exe'
# conhost --headless gives the console app no window at all (a plain hidden start still opens one in Windows Terminal).
$taskArgs = "--headless `"$pw`" $psArgs"
if ($Print) { [ordered]@{ task = $TaskName; execute = $conhost; arguments = $taskArgs; workingDirectory = $PSScriptRoot } | ConvertTo-Json; exit 0 }
$action = New-ScheduledTaskAction -Execute $conhost -Argument $taskArgs -WorkingDirectory $PSScriptRoot
$user = "$env:USERDOMAIN\$env:USERNAME"
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
$trigger.Repetition = (New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 5)).Repetition
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
$desc = 'Thor Traffic Control: GPU cop + job dispatcher. Uninstall: install-cop.ps1 -Uninstall'
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description $desc -Force | Out-Null
Write-Host "thor cop task: installed '$TaskName' (at logon of $user, re-checked every 5 min)" -ForegroundColor Green
if ($StartNow) { Start-ScheduledTask -TaskName $TaskName; Write-Host 'thor cop task: started' -ForegroundColor Green }
exit 0
