# thor.ps1 - Thor Traffic Control: GPU / editor / build leases for a Windows box shared by AI agents and a human.
#
# Several AI coding agents (Claude Code, Cowork, Codex, Cursor, scripts...) plus you, all driving one Unreal Engine
# workstation: two -game runs at once tank every frame-time measurement, an agent closes the editor you were using, a C++
# build links while another one launches. Thor is a set of advisory leases with a fair queue, a dispatcher that starts
# queued jobs the moment their lease frees, a "cop" that enforces the GPU rule, and a live terminal board for the human.
#
# Usage:
#   thor.ps1 status  [-Json]
#   thor.ps1 take    <editor|gpu|build> -By <who> [-For 'what'] [-EstMin 20] [-Minutes 60] [-HolderPid <pid>] [-Wait] [-TimeoutMin 30] [-NoQueue]
#   thor.ps1 renew   <lease> -By <who> [-Minutes 60] [-EstMin <minutes from now>]
#   thor.ps1 release <lease> -By <who> [-Force]
#   thor.ps1 unqueue <lease> -By <who>
#   thor.ps1 submit  [gpu|editor|build] -By <who> -Exe <path> [-ArgList '<args>'] [-WorkDir <dir>] [-For 'what'] [-EstMin 20]
#                    [-Quiet] [-NoQuiet] [-TimeoutMin 240] [-NotBefore <+min | time>] [-Priority 0-9] [-Preemptible] [-Json]
#                    (+ quiet's switches)
#   thor.ps1 job    [-JobId <id>] [-By <who>] [-Json] [-Cancel]
#   thor.ps1 stats   [-Days 14] [-By <who>] [-Json]
#   thor.ps1 check   -Exe <path> [-ArgList '<args>'] [-By <who>] [-Json]
#   thor.ps1 free    -By <who> -Exe <path> [-ArgList '<args>'] [-WorkDir <dir>] [-For 'what'] [-TimeoutMin 30]
#   every verb: [-Dir <state folder>] [-ProfilePath <profile.json>]
#   thor.ps1 run     -By <who> -Exe <path> [-ArgList '<args>'] [-Lease gpu] [-For 'what'] [-NoQuiet] [-TimeoutMin 60] (+ quiet's switches)
#   & thor.ps1 hold  [gpu|editor|build] -By <who> [-For 'what'] [-HolderPid <pid>] [-NoQuiet] [-TimeoutMin 30] (+ quiet's switches)
#   thor.ps1 quiet   [-By <who>] [-Wait] [-TimeoutMin 30] [-SettleSec 20] [-MaxVramGB 3.5] [-MaxUtil 50] [-AllowEditor] [-AllowBuild]
#   thor.ps1 watch   [-Every 5] [-NoCop] [-Plain] [-Once] [-NoToast] [-Frame -Cols 150 -Rows 50] [-Fixture <demo.json>]
#   thor.ps1 cop     [-Every 5] [-Once] [-Toast] [-CopDryRun] [-CopLenient] [-CopWait] [-CopMatch <regex>] [-ReapAfterMin 10] [-ReleaseIdleMin 20] [-IdleCpuSec 2] [-IdleCpuMin 5]
#
# State lives in -Dir (default $env:THOR_DIR, else %ProgramData%\ThorTraffic): leases\<name>.json, queue\<name>.json,
# jobs\<id>.json and lease.log. Every change happens under one named mutex, so two takes can never both win. A finished job's
# files are deleted once they are $env:THOR_JOB_DAYS (30) days old; 0 keeps them all.
#
# Machine config. %USERPROFILE%\.thor\config.json ($env:THOR_CONFIG names another file; the word none skips it) holds a box's
# settings, so a caller needs no wrapper to set them: { "dir", "profile", "mutex", "gameExe", "agentMarkers", "agentHosts",
# "humanHosts", "jobDays", "scratch" }, each standing in for its THOR_* variable (THOR_DIR, THOR_PROFILE, THOR_MUTEX,
# THOR_GAME_EXE, THOR_AGENT_MARKERS, THOR_AGENT_HOSTS, THOR_HUMAN_HOSTS, THOR_JOB_DAYS, THOR_SCRATCH). A variable that is set wins over the file, a switch wins over both.
# Relative paths are read from the config's folder. Any other key, or a file that isn't JSON, stops the tool (a leftover
# "trafficScript" key from older versions is ignored).
#
# Leases. A lease is a file with an expiry (-Minutes; defaults editor 120, build 60, gpu 30; cap 720) that the holder renews
# or releases, because an agent's tool call is short-lived and can't hold a mutex. A lease tied to a process (-HolderPid,
# or run / hold / submit) also ends when that process exits, so a killed run frees it; it also outlives its expiry while that
# process runs, because nothing ends a running command by itself. A take, hold, run, renew or release from a process running
# under a live lease's own process (a build script or launcher the holder started) is nested: it is covered by that lease as it
# stands, and nothing is taken, queued or released, because waiting on your own parent never ends. Nesting is seen through the
# pid tie only: a pid-less take can't be nested under. -EstMin is how long you expect to
# hold it: everyone else's wait times are built from it. Running long: renew -EstMin <minutes still needed> moves the
# estimate (and the expiry covers it); a plain renew keeps the estimate as it stands and never shortens an expiry.
# A lease covers the work, not the session: release it the moment that step ends, before you wait on anything else, and
# take it again when the next step is ready. A launcher handed to run or submit must wait for everything it starts, because
# the lease ends when the launcher exits.
# Wall clock: anything that can wait under a real lease, a test above all, needs its own hard kill at its estimate. -TimeoutMin only limits a job's wait for the
# lease; nothing ends a command once it runs, and the overrun cap only acts when someone is waiting. A scratch -Dir has its own leases but reads the real box: quiet sees real processes.
#
# Waitlist. A take that finds the lease held joins its queue and is told its place, its expected start and when to check
# back (never more than 10 min out, so an early release is noticed). Taking again at that time keeps the place; not back
# within 5 min of it drops you. When a lease frees it is kept for the first in line until they check back. A holder past its
# estimate counts as half the time left to its overrun cap (every lease has one for this sum), at least 5 more minutes, and never past its expiry.
#
# Standing aside. Only a wait for the lease itself reserves the lease. run, hold and jobs wait for quiet from the queue and
# take the lease after -SettleSec, so its estimate starts with the work. While the GPU is noisy the waiter is parked: it
# keeps its place, but the lease isn't kept for it and whoever can use it now takes it (a plain take, a -NoQuiet job). Once
# quiet it unparks, reclaims its place and the lease is kept for it through the settle. A queued job behind one parked for
# quiet with the same quiet switches waits unstarted, because it would only wait too. A holder that calls run or hold under
# its own name keeps its lease while it waits (letting go would leave its running child uncovered), and its own tree isn't
# noise to it. A second process under a held name, not under the holder, is refused: one name is one holder. A waiter parked -ParkWarnMin (15) says so in lease.log as park-long, then hourly,
# and the board toasts it.
#
# Dispatcher. submit puts a launch command in the queue as a job (jobs\<id>.json) under its own name <who>.j<n>. It needs
# no check-back: whenever a lease is unheld and its queue's first ready entry is a job, the dispatcher starts it - from the cop,
# from a watch window, or from the submit itself when the lease is free now - as `run -JobId <id>` in a detached, windowless
# process: wait for a quiet GPU if the job waits for one (see Quiet GPU; with the job's own -AllowEditor, -AllowBuild, -MaxVramGB,
# -MaxUtil and -SettleSec), take the lease tied to that runner, start -Exe in -WorkDir with stdout and
# stderr to <id>.out.log / <id>.err.log, release, record the exit code. States: queued, starting (its runner is up, and may
# be waiting for quiet: the waiting field says why), running, done, failed, cancelled, expired (never started within
# -TimeoutMin), lost (runner killed), overrun (stopped at its cap: see the cop), preempted (stopped for a higher priority and queued again). Read a job back with job -JobId <id> -Json.
#
# Later and first. submit -NotBefore +<minutes> or a time (21:30 is the next 21:30; at most 7 days out) queues a job that nobody
# waits for until then: the lease isn't kept for it, and its -TimeoutMin counts from that time. A dispatch pass starts it after,
# so something must run one (the cop, a watch window, any submit). -Priority 0-9 (0) orders a queue: higher first, then who came
# first; plain waiters are 0. A running job submitted -Preemptible gives way when a job of higher priority is first in its lease's
# queue: the cop stops it (state preempted, job-preempt in lease.log, a note) and queues it again under the same name, first among
# its priority. A job that isn't -Preemptible is never stopped for priority.
#
# Project gate. The leases are separate locks, but on one Unreal project they share files. Every editor, commandlet and -game
# run loads the project's editor module dll, so a link can't replace it (LNK1104). A -game run holds the .uasset files it loaded
# open, so a commandlet's save fails, and a run that starts mid-import reads a half-written asset. So the dispatcher holds a
# queued job while a clash on the SAME project runs (the profile's gate; the preset's classes):
#   build  (Build.bat / UBT / UAT)             waits for any editor, commandlet or -game run of that project, or another build
#   write  (UnrealEditor*.exe -run=)           waits for a -game run or a build of it
#   game   (UnrealEditor*.exe -game/-server)   waits for a commandlet or a build of it
#   editor (UnrealEditor.exe, neither)         waits for a build of it
# The job's class and project come from its -Exe and -ArgList (an -EncodedCommand or -ArgListB64 is decoded; a .ps1, .bat, .cmd
# or .py given as -Exe or named by an absolute path in the arguments is read, its first 200 lines, when they alone don't tell),
# the project from a .uproject path or a "<Name>Editor Win64" target. Two copies of one project in different folders are two
# projects when both sides name their .uproject by its full path; a side that gives only the name counts as every copy.
# What runs comes from the box and from jobs already starting or running (a dispatched job still waiting for a quiet GPU
# included), so two jobs dispatched a second apart can't both go. A job that waited for quiet looks at the gate again before its
# take, and waits, parked on the gate, while something started meanwhile clashes. A job that shows Unreal but names no project counts as every
# project, held and holding: name its .uproject, even in a comment in its script, to narrow it. A .py that only names the editor
# is usually asking whether it is up, so it needs a build, a -game or a -run= to count. Packaged runs load neither file and never
# clash, and a job with no sign of Unreal is never held. A held job keeps its queue place but stands aside (see Standing aside),
# records why in its gate field (job shows it) and says so once per change in lease.log: gate <lease> <who> job <id> waits: ...
# submit -NoGate skips it. Plain take / run / hold are not gated. A profile without "gate" has no gate.
#
# Quiet GPU. For anything timed: no other holder's gpu lease, under -MaxVramGB of video memory in use, the GPU under
# -MaxUtil % busy (median of samples), no local LLM / image-generation python, no -game / packaged / commandlet run, no
# editor (-AllowEditor ignores it) and no UBT / UAT / shader-compile / cargo work (-AllowBuild ignores it). quiet -Wait,
# run, hold and dispatched jobs need it to hold for -SettleSec in a row. Windows doesn't report VRAM per process, so the
# card total gates. run waits for it on any lease unless -NoQuiet, and hold on gpu only. A job on the gpu lease waits only if
# it asks, with -Quiet or one of quiet's switches, because most gpu work isn't timed. A job on the editor or build lease waits
# unless -NoQuiet: with an editor open, that is what keeps a build job from failing at the link. Off the gpu lease the wait
# counts only the other leases' work (editor, commandlet, build), not the card's load, image generation or a local LLM.
# Quiet is the bar for timed work only. Untimed GPU work that only needs room on the card (image generation, a model load) should
# not gate on it: status -Json gives reasons as plain lines and as reasonItems, one object a reason with text, source (lease,
# reading, vram, util, process) and for a process kind, pid and free. Gate on the gpu lease and gpu.totalMB - gpu.usedMB /
# gpu.util, skip free items, and never match the text: it is for people and changes with the profile.
#
# The cop (inside watch unless -NoCop, or alone as `cop`; install-cop.ps1 runs it at logon; one cop at a time):
#   - stops agent -game and packaged runs that the gpu lease doesn't cover, once they are -CopGraceSec old (45 s). Never
#     the editor, never a commandlet (those write assets). -CopLenient lets the oldest uncovered run be when nobody holds
#     the gpu lease;
#   - "agent" = the command line carries an automation marker (bRemoteExecution=False, -ExecCmds=, -abslog=, -log=,
#     -ResX=, or your own via $env:THOR_AGENT_MARKERS), or a known agent host (claude.exe, codex, cursor; add yours with
#     $env:THOR_AGENT_HOSTS, a regex on an ancestor's exe name or command line) is up its parent chain. Runs under explorer,
#     Windows Terminal, Visual Studio, Rider or VS Code (add yours with $env:THOR_HUMAN_HOSTS, a regex on the exe name)
#     are yours and never stopped;
#   - covered = the gpu lease's pid, its child pid, or any descendant. A gpu lease with no pid covers the oldest uncovered
#     run started after it was taken;
#   - a stop is logged (cop-kill) and the reason + the fix are appended to the run's -abslog file and, with -ScratchDir,
#     to <ScratchDir>\<who>\THOR_COP.txt, where the agent will see it;
#   - a C++ build (UBT/UAT) without the build lease is logged as a strike, never stopped (a killed link can corrupt
#     binaries for everyone). A profile names what else is struck, per lease: an agent's run of a strike kind without the
#     lease, or a probed daemon busy while nobody holds it. Strikes are only logged; what is stopped stays the card lease's enforce list;
#   - it releases abandoned leases. A lease past its estimate with nothing of its kind running (editor: an editor or commandlet;
#     build: UBT, UAT or a commandlet; gpu: a game, packaged run, local LLM or image generation, or the card over -MaxUtil; any
#     lease: the command run started) gets idleSince on its file. Still idle after -ReapAfterMin (10) with someone in its queue,
#     it goes: reap in lease.log, a toast and, with -ScratchDir, a note in <ScratchDir>\<who>\THOR_COP.txt, <who> being its -By root. With nobody
#     waiting it is warned once at -ReapAfterMin (idle-warn in lease.log and a note) and released at -ReleaseIdleMin (20) idle. A renew clears the
#     mark; -ReapAfterMin 0 turns all of this off and -ReleaseIdleMin 0 keeps idle leases nobody is waiting for. A process counts as use only while it works: it has burned at least -IdleCpuSec (2) CPU seconds within the last -IdleCpuMin (5)
#     minutes, so a commandlet or editor that sits alive doing nothing no longer holds a lease forever (a process whose CPU can't be read counts as use).
#     Anything else of the lease's kind on the box still counts, whoever's it is, so this errs toward keeping a lease;
#   - it caps overruns, because the reaper leaves a working job alone. A gpu job's cap falls 2 x its estimate + 5 min after it took the lease. A live gpu lease held by a dispatched
#     job, past its cap, with someone in its queue (the job's own lane counts), is stopped the way job -Cancel stops one: state overrun, job-overrun in lease.log, a toast and,
#     with -ScratchDir, a note. Small overruns are left alone, and with nobody waiting nothing happens until someone does. A commandlet or an editor anywhere in the job's tree
#     writes assets and is never stopped: over-cap in lease.log once per job, and a toast. A -game or packaged run writes none and goes like anything else. A renew's estimate
#     counts from the renew, so the cap is the lease's eta + est + 5: renew -EstMin <n> puts it 2 x n + 5 from then, and a plain renew inside the estimate leaves it. A plain renew
#     past the estimate takes a fresh default estimate, and the cap follows. submit and the dispatch line give the time the cap falls; a job that waits for quiet takes the lease
#     later, and its cap moves with it. -CopDryRun says what it would do; -CopMatch limits it to jobs whose command matches;
#   - its lane breaker is off ($LaneBreakOn), so a stopped job loses only itself and its lane's queued jobs each take their turn and their own cap. With it on: when a gpu job is
#     stopped by the cap, or ends past its cap on its own, the jobs in the gpu queue with its -By root (the text before the first dot: ci.art0 and ci.art10 share ci) are cancelled, with a
#     why that names it, before the lease frees: job-cancel lines and a note. Their estimates are suspect too. Plain waiters, and that lane's jobs on other leases, stay;
#   - it raises an over-cap alarm for a holder the cap can't stop, past the same cap with someone in its queue: a plain take, run or hold on any lease, or a job on the editor or
#     build lease. Stopping a hold would kill its caller's whole script, so nothing is stopped or released: over-cap <lease> <by> [job <id>] (not stopped: ...) in lease.log, a toast, with
#     -ScratchDir a note, and overCap on the lease file, so it is said once per cap. A renew writes a new lease, which clears the mark and moves the cap. -CopDryRun says what it
#     would log; -CopMatch limits it to jobs whose command matches, and to other holders whose -By or -For does.
#
# Board (watch). A live terminal view for the human: GPU memory and load, each lease with its holder and countdown, the
# queue with expected starts, the next 90 minutes as a timeline, what is running tagged with the lease covering it, and
# lease.log. Alerts are Windows toasts for leases changing hands, holders past their estimate, late waiters, cop kills,
# strikes, released leases, long waits for quiet, dispatched/finished jobs, overruns, uncovered runs and the GPU going quiet. Keys: q
# quits, t toggles alerts.
# -Frame prints one coloured frame and exits (docs, CI). -Fixture replays fake processes and GPU readings (demo, tests).
#
# Sinks. The cop hands every new lease.log line to the profile's hooks (each { on, exe, args }: exe starts detached, with the
# event in THOR_AT, THOR_EVENT, THOR_LEASE, THOR_BY, THOR_TEXT and THOR_LINE, plus THOR_PID on cop-kill and strike), to
# $env:THOR_WEBHOOK_URL as a JSON POST (only events matching $env:THOR_WEBHOOK_ON, if set; the url is never read from a file and
# never handed to a hook), and with cop -Toast to a Windows toast. A failed POST turns the webhook off for 1, 2, 4 ... 10 minutes;
# lines in that time are skipped. <Dir>\sinks.pos keeps its place, 4 MB of new log a pass at most; failures go to <Dir>\sinks.err.log.
#
# Profiles. The leases and the process kinds are a table, and the one built in is the Unreal preset. A profile file replaces it:
# -ProfilePath <file>, else $env:THOR_PROFILE, else thor.profile.json beside this script; the word builtin as either forces the
# preset. profiles\unreal.json is the preset as a file, and the comment above $Traits says what each trait does. Everything on
# one state folder must use one profile: the dispatcher hands its own to the jobs it starts, the cop and the board need the same.
#
# Check. Before an agent launches something: check -Exe <path> -ArgList '<args>' -By <who> says what kind the profile's rules see
# it as and, per lease, what happens without it (the cop stops it, logs a strike, or counts it as the lease in use) and whether
# <who> or one of its jobs holds it. Exit 2 when a lease it would be stopped or struck without isn't theirs (take it first),
# else 0. mcp\thor-mcp.ps1 serves the verbs, check included, as MCP tools on stdio.
#
# Lease-free kinds. A kind the profile marks free (kinds.<kind>.free) needs no lease: it never queues, never holds anyone up,
# and the cop never stops or strikes it. It is for light work many agents run at once (a browser playtest of a 2D web game, say)
# and it is opt-in by an explicit marker: its rule should match a flag the launcher passes on its own command line (for example
# --thor-free=<lane> on the node or browser process), not a bare process name. Free kinds' rules are tried after every other
# rule, so a marker never takes a process out of a kind that needs a lease: a -game run carrying it is still a -game run. A
# profile may not name a free kind in any lease's busy, busyCpp, covers, strike or enforce, and must give it noise, because
# timed work still sees it: a quiet wait counts a running free process as noise, so a -Quiet job waits for those to end. The
# other way, a free run waits out timed work: while the card lease is held by a take that waited for quiet (run, hold, a -Quiet
# job: its lease file says quiet) or is free with a quiet waiter first in its queue, check says wait (exit 3) and free waits.
# free -By <who> -Exe ... is the launcher: it refuses (exit 2) a command that isn't a free kind, waits out timed work (exit 3
# after -TimeoutMin), runs the command in this process, logs free and free-done in lease.log and exits with its exit code.
#
# Layout. This file reads the parameters, the machine config and the profile, then dot-sources the modules in lib\, which
# must sit beside it: profile (the built-in preset and the profile reader), state (atomic files, the lock, pid identity),
# leases (waitlist, take, release, waits), jobs (dispatcher, project gate, stats), cop (the box, reaper, cap, preempt, alarm,
# coverage, the cop, sinks), board (watch) and verbs. They run in this script's scope, as if written here.
#
# Exit codes: 0 ok, 1 usage or error, 2 lease held by someone else (or kept for the queue's first; or free: not a free kind),
# 3 not quiet (check and free: timed work is on).
param(
    [Parameter(Position = 0, Mandatory)][ValidateSet('status', 'take', 'renew', 'release', 'quiet', 'run', 'hold', 'unqueue', 'watch', 'cop', 'submit', 'job', 'stats', 'check', 'free')][string]$Verb,
    [Parameter(Position = 1)][string]$Lease,
    [string]$By,
    [string]$For = '',
    [int]$Minutes = 0,
    [double]$EstMin = 0,
    [switch]$NoQueue,
    [int]$HolderPid = 0,
    [switch]$Wait,
    [double]$TimeoutMin = 30,
    [int]$SettleSec = 20,
    [double]$MaxVramGB = 3.5,
    [int]$MaxUtil = 50,
    [switch]$AllowEditor,
    [switch]$AllowBuild,
    [switch]$Force,
    [switch]$Json,
    [string]$Exe,
    [string]$ArgList = '',
    [switch]$NoQuiet,
    [switch]$Quiet,
    [double]$ParkWarnMin = 15,
    [double]$ReapAfterMin = 10,
    [double]$ReleaseIdleMin = 20,
    [double]$IdleCpuSec = 2,
    [double]$IdleCpuMin = 5,
    [int]$Every = 5,
    [int]$LogLines = 10,
    [double]$Days = 14,
    [switch]$Once,
    [switch]$NoCop,
    [switch]$Plain,
    [int]$CopGraceSec = 45,
    [string]$CopMatch = '',
    [switch]$CopDryRun,
    [switch]$CopLenient,
    [switch]$CopWait,
    [switch]$NoToast,
    [switch]$Toast,
    [string]$WorkDir = '',
    [string]$JobId = '',
    [switch]$Cancel,
    [string]$ScratchDir = $env:THOR_SCRATCH,
    [string]$Dir = $(if ($env:THOR_DIR) { $env:THOR_DIR } else { Join-Path $env:ProgramData 'ThorTraffic' }),
    [string]$GameExe = $(if ($env:THOR_GAME_EXE) { $env:THOR_GAME_EXE } else { '(?i)-Win64-(Shipping|Development|Test|DebugGame)\.exe$' }),
    [switch]$Frame,
    [int]$Cols = 150,
    [int]$Rows = 50,
    [string]$Fixture = '',
    [string]$ProfilePath = '',
    [string]$NotBefore = '',
    [int]$Priority = 0,
    [switch]$Preemptible,
    [switch]$NoGate
)
$ErrorActionPreference = 'Stop'
$script:BoundKeys = @($PSBoundParameters.Keys)
# Machine config (header: Machine config): fills the THOR_* variables that are unset, then the defaults that read them.
$CfgPath = if ($env:THOR_CONFIG) { [string]$env:THOR_CONFIG } elseif ($env:USERPROFILE) { Join-Path $env:USERPROFILE '.thor\config.json' } else { '' }
if ($CfgPath -and $CfgPath -ne 'none' -and (Test-Path -LiteralPath $CfgPath -PathType Leaf)) {
    $cfgMap = [ordered]@{ dir = 'THOR_DIR'; profile = 'THOR_PROFILE'; mutex = 'THOR_MUTEX'; gameExe = 'THOR_GAME_EXE'; agentMarkers = 'THOR_AGENT_MARKERS'
        agentHosts = 'THOR_AGENT_HOSTS'; humanHosts = 'THOR_HUMAN_HOSTS'; jobDays = 'THOR_JOB_DAYS'; scratch = 'THOR_SCRATCH' }
    $cfgPaths = @('dir', 'profile', 'scratch')
    try { $cfg = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $CfgPath).Path) | ConvertFrom-Json }
    catch { Write-Host "thor: config $CfgPath`: not valid JSON: $($_.Exception.Message)" -ForegroundColor Red; exit 1 }
    $cfgDir = Split-Path -Parent (Resolve-Path -LiteralPath $CfgPath).Path
    foreach ($pr in @($cfg.PSObject.Properties)) {
        if ($pr.Name -eq 'trafficScript') { continue }   # retired: the board no longer reads an outside session tracker
        if (-not $cfgMap.Contains($pr.Name)) { Write-Host "thor: config $CfgPath`: unknown key '$($pr.Name)' (known: $($cfgMap.Keys -join ', '))" -ForegroundColor Red; exit 1 }
        $ev = $cfgMap[$pr.Name]; $v = [string]$pr.Value
        if ([Environment]::GetEnvironmentVariable($ev) -or $v -eq '') { continue }
        if ($pr.Name -in $cfgPaths -and $v -ne 'builtin' -and -not [IO.Path]::IsPathRooted($v)) { $v = Join-Path $cfgDir $v }
        [Environment]::SetEnvironmentVariable($ev, $v)
    }
    if ($script:BoundKeys -notcontains 'Dir' -and $env:THOR_DIR) { $Dir = $env:THOR_DIR }
    if ($script:BoundKeys -notcontains 'GameExe' -and $env:THOR_GAME_EXE) { $GameExe = $env:THOR_GAME_EXE }
    if ($script:BoundKeys -notcontains 'ScratchDir' -and $env:THOR_SCRATCH) { $ScratchDir = $env:THOR_SCRATCH }
}
# The MCP server reads its children's output as UTF-8; a hidden console would otherwise hand it the OEM code page.
if ($env:THOR_UTF8) { try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false } catch {} }
# One absolute state folder: a relative one means another folder to a runner started in a job's -WorkDir, and to [IO.File],
# which resolves against the process directory, not the shell's. No trailing slash: "C:\x\" ends a quoted argument early.
$Dir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Dir)
if ($Dir.Length -gt 3) { $Dir = $Dir.TrimEnd('\', '/') }
# The named mutexes: Global\<base>_lease, _cop and _board. $env:THOR_MUTEX renames the base, so another tool on the same state
# folder (an older copy, say) can share the one lock. Every process on one folder must use the same base; a job carries it.
function Mutex-Base([string]$B) { if ($B -match '^[A-Za-z0-9_.-]{1,40}$') { return $B }; return 'ThorTraffic' }
$script:MutexBase = Mutex-Base ([string]$env:THOR_MUTEX)
function Quote-Arg([string]$S) { return '"' + ($S -replace '(\\+)$', '$1$1') + '"' }
# Fixed limits: the longest lease; how far back a pass looks for jobs; how much of lease.log the strike count reads.
$MaxLeaseMin = 720; $RecentJobHours = 13; $StrikeTailLines = 4000
# The rest of the tool lives in lib\ beside this file (header: Layout). Each module is dot-sourced, so it runs in this
# script's scope exactly as if it were written here. A job's runner starts this file again, by the path kept here.
$script:ThorPath = $PSCommandPath
$Lib = Join-Path $PSScriptRoot 'lib'
foreach ($mod in @('profile', 'state', 'leases', 'jobs', 'cop', 'board', 'verbs')) {
    if (-not (Test-Path -LiteralPath (Join-Path $Lib "$mod.ps1") -PathType Leaf)) { Write-Host "thor: $(Join-Path $Lib "$mod.ps1") is missing: thor.ps1 needs the lib folder that ships beside it" -ForegroundColor Red; exit 1 }
}
. (Join-Path $Lib 'profile.ps1')
$ProfileArg = if ($ProfilePath) { $ProfilePath } elseif ($env:THOR_PROFILE) { [string]$env:THOR_PROFILE } else { '' }
if (-not $ProfileArg -and $PSScriptRoot -and (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'thor.profile.json') -PathType Leaf)) { $ProfileArg = Join-Path $PSScriptRoot 'thor.profile.json' }
if ($ProfileArg -and $ProfileArg -ne 'builtin') {
    $Traits = Read-Profile $ProfileArg
    $ProfileArg = (Resolve-Path -LiteralPath $ProfileArg).Path
}
foreach ($n in @($Traits.leases.Keys)) {
    $lt = $Traits.leases[$n]
    if ($null -eq $lt.minutes) { $lt.minutes = 60 }
    foreach ($f in @('busy', 'busyCpp', 'covers', 'strike', 'enforce')) { $lt[$f] = @($lt[$f] | Where-Object { $_ } | ForEach-Object { [string]$_ }) }
}
foreach ($r in @($Traits.rules)) { if ([string]$r.name -eq '{GameExe}') { $r.name = $GameExe } }
# Free kinds' rules go last (first match wins), so a marker only names a process no other rule claims.
$FreeKinds = @($Traits.kinds.Keys | Where-Object { $Traits.kinds[$_].free } | ForEach-Object { [string]$_ })
$Traits.rules = @(@($Traits.rules | Where-Object { [string]$_.kind -notin $FreeKinds }) + @($Traits.rules | Where-Object { [string]$_.kind -in $FreeKinds }))
$Hooks = @($Traits.hooks | Where-Object { $_ })
$Names = @($Traits.leases.Keys)
if ($Lease) {
    $known = [string]($Names | Where-Object { $_ -eq $Lease } | Select-Object -First 1)
    if (-not $known) { Write-Host "thor: no lease '$Lease' in this profile ($($Traits.name)): name one of $($Names -join ', ')" -ForegroundColor Red; exit 1 }
    $Lease = $known
}
$CardLease = [string]($Names | Where-Object { $Traits.leases[$_].card } | Select-Object -First 1)
$NeverStop = @($Traits.kinds.Keys | Where-Object { $Traits.kinds[$_].neverStop })
$BuildKinds = @($Names | ForEach-Object { $Traits.leases[$_].busyCpp } | Where-Object { $_ } | Select-Object -Unique)
$script:Struck = @{}
$DefaultMin = @{}; foreach ($n in $Names) { $DefaultMin[$n] = $Traits.leases[$n].minutes }
$LeaseDir = Join-Path $Dir 'leases'
$QueueDir = Join-Path $Dir 'queue'
$JobDir = Join-Path $Dir 'jobs'; $JobWaitMin = 240
# 0 is a real value (keep them all), so test for a number, not for truth.
$JobKeepDays = 30; $jd = ([string]$env:THOR_JOB_DAYS).Trim(); if ($jd -ne '' -and $null -ne ($jd -as [double])) { $JobKeepDays = [double]$jd }
$CheckMaxMin = 10; $CheckMinMin = 1; $GraceMin = 5; $OverrunMin = 5; $CapPadMin = 5; $LaneBreakOn = $false
$LogFile = Join-Path $Dir 'lease.log'
$Utf8 = New-Object Text.UTF8Encoding $false
New-Item -ItemType Directory -Force $LeaseDir, $QueueDir | Out-Null

. (Join-Path $Lib 'state.ps1')
. (Join-Path $Lib 'leases.ps1')
. (Join-Path $Lib 'jobs.ps1')
. (Join-Path $Lib 'cop.ps1')
. (Join-Path $Lib 'board.ps1')
. (Join-Path $Lib 'verbs.ps1')

# ---- verbs --------------------------------------------------------------------------------------------------------------
. Invoke-Verb
