# thor.ps1 module: profile - the built-in Unreal preset and the reader for a profile file
# Dot-sourced by thor.ps1 into its own script scope, after the config and the profile are read; not runnable alone.
# ---- the profile: leases and process kinds as data (this one is the Unreal preset; a file can replace it) -----------------
# The code below asks this table what a lease is and what a process is.
# Lease traits: minutes = default expiry. busy = process kinds that count as the lease in use; busyCpp = kinds that count only
#   when they are a C++ build. covers = kinds a live lease covers without a pid tie. strike = kinds the cop logs as a strike, never stops,
#   when an agent's one runs without the lease (a kind also in busyCpp: only its C++ builds); a kind with an idleProbe is a daemon
#   whose callers can't be traced, so it is struck once per busy spell while nobody holds the lease. card = the one lease the GPU reading gates: an agent's uncovered `enforce` kinds are stopped,
#   its jobs are capped, hold waits for quiet on it, a job on it asks for quiet, and it is the lease a verb takes by default.
# Kind rules, first match wins: name = regex on the process name, cmd = regex on its command line, cpp = it is a C++ build.
# Kind traits: noise = the line `quiet` gives for it ({name}, {pid}, {cmd}); allow = the switch that ignores it;
#   neverStop = it writes assets, so the overrun cap never stops a job with one in its tree.
#   free = it needs no lease (header: Lease-free kinds); its rules are tried last, no lease may name it, and it needs noise.
# hooks (a file only) = @( @{ on = regex on a lease.log event; exe; args } ): the cop starts exe for each matching line (see Sinks).
#   idleProbe = @{ url; idle; timeoutMs } for a daemon that stays up with nothing loaded: when the url answers within timeoutMs
#   (1000) and the answer matches the regex idle, a process of that kind is neither noise nor the lease in use. No answer = busy.
# gate (optional; header: Project gate) = what a queued job is, and what it must not run beside on the same project.
#   classes = @( @{ class; match; notInPy } ), first match wins on the job's command text: class is a word, match a regex,
#   notInPy = a match found only in a .py script doesn't count. project = regexes whose group 1 names the project.
#   clash = @{ <class> = @(classes it waits for) }. running = @{ <process kind> = <class> }: what runs on the box (a busyCpp kind
#   counts only as a C++ build). leaseClass = @{ <lease> = <class> } for a job that names a project but shows no class.
#   noScan = a regex on -Exe: the scripts named in its arguments are not read (Blender's .py says nothing about Unreal).
#   path = regexes whose group 1 is a project file's full path: same-named projects whose paths both show and differ don't clash.
$Traits = @{
    name = 'unreal'
    leases = [ordered]@{
        editor = @{ minutes = 120; busy = @('editor', 'commandlet'); busyCpp = @(); covers = @('editor'); strike = @() }
        gpu    = @{ minutes = 30; busy = @('game', 'packaged', 'llm', 'imagegen'); busyCpp = @(); covers = @(); strike = @(); card = $true; enforce = @('game', 'packaged') }
        build  = @{ minutes = 60; busy = @('commandlet'); busyCpp = @('build'); covers = @('build'); strike = @('build') }
    }
    rules = @(
        @{ kind = 'commandlet'; name = '(?i)^UnrealEditor-Cmd\.exe$' }
        @{ kind = 'commandlet'; name = '(?i)^UnrealEditor\.exe$'; cmd = '(?i)(^|\s)-run=' }
        @{ kind = 'game'; name = '(?i)^UnrealEditor\.exe$'; cmd = '(?i)(^|\s)-game(\s|$)' }
        @{ kind = 'editor'; name = '(?i)^UnrealEditor\.exe$' }
        @{ kind = 'packaged'; name = '{GameExe}' }
        @{ kind = 'llm'; name = '(?i)^(llama-server|ollama_llama_server)' }
        @{ kind = 'llm'; name = '(?i)^ollama\.exe$'; cmd = '(?i)\srunner(\s|$)' }
        @{ kind = 'imagegen'; name = '(?i)^pythonw?\.exe$'; cmd = '(?i)^(?!.*thor_hud\.py).*(comfy|diffusers|flux|stable.?diffusion|sd-?webui|forge|invokeai|imagegen)' }
        @{ kind = 'build'; name = '(?i)^(UnrealBuildTool|AutomationTool)\.exe$'; cpp = $true }
        @{ kind = 'build'; name = '(?i)^(ShaderCompileWorker|cargo|rustc)\.exe$' }
        @{ kind = 'build'; name = '(?i)^dotnet\.exe$'; cmd = '(?i)UnrealBuildTool|AutomationTool'; cpp = $true }
    )
    kinds = @{
        llm        = @{ noise = 'local LLM loaded: {name} pid {pid}' }
        imagegen   = @{ noise = 'image generation: {name} pid {pid}' }
        game       = @{ noise = '-game run: pid {pid} {cmd}' }
        packaged   = @{ noise = 'packaged game: {name} pid {pid}' }
        commandlet = @{ noise = 'commandlet: pid {pid} {cmd}'; neverStop = $true }
        editor     = @{ noise = 'editor open: pid {pid} {cmd} (-AllowEditor to ignore)'; allow = 'AllowEditor'; neverStop = $true }
        build      = @{ noise = 'build work: {name} pid {pid} (-AllowBuild to ignore)'; allow = 'AllowBuild' }
    }
    gate = @{
        classes = @(
            @{ class = 'build'; match = '(?i)Build\.bat|UnrealBuildTool|RunUBT\.bat|RunUAT\.bat|AutomationTool' }
            @{ class = 'write'; match = '(?i)^(?=[\s\S]*UnrealEditor)(?=[\s\S]*(^|[\s"])-run=)' }
            @{ class = 'game'; match = '(?i)^(?=[\s\S]*UnrealEditor)(?=[\s\S]*(^|[\s"])-(game|server)(?=[\s"]|$))' }
            @{ class = 'editor'; match = '(?i)UnrealEditor'; notInPy = $true }
        )
        project = @('(?i)([A-Za-z0-9_\-]+)\.uproject', '(?i)\b([A-Za-z0-9_]+)Editor\s+Win64\b')
        clash = @{ build = @('build', 'write', 'game', 'editor'); write = @('build', 'game'); game = @('build', 'write'); editor = @('build') }
        running = @{ game = 'game'; commandlet = 'write'; editor = 'editor'; build = 'build' }
        leaseClass = @{ build = 'build' }
        noScan = '(?i)blender'
        path = @('(?i)([A-Za-z]:[\\/](?:(?![A-Za-z]:[\\/])[^"*?<>|\r\n])*?\.uproject)')
    }
}
function To-Hash($o) {
    # ConvertFrom-Json's objects as ordered hashtables (Windows PowerShell 5.1 has no -AsHashtable). Arrays stay arrays, even of one.
    if ($null -eq $o -or $o -is [string] -or $o -is [ValueType]) { return $o }
    if ($o -is [Collections.IEnumerable] -and $o -isnot [Collections.IDictionary]) { return , @($o | ForEach-Object { To-Hash $_ }) }
    $h = [ordered]@{}; foreach ($pr in $o.PSObject.Properties) { $h[$pr.Name] = To-Hash $pr.Value }
    return $h
}
function Read-Profile([string]$Path) {
    # A profile file as the table, checked: a bad one stops here with what is wrong, before any lease is touched.
    $bad = { param($m) Write-Host "thor: profile $Path`: $m" -ForegroundColor Red; exit 1 }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { & $bad 'file not found' }
    try { $t = To-Hash ([IO.File]::ReadAllText((Resolve-Path -LiteralPath $Path).Path) | ConvertFrom-Json) } catch { & $bad "not valid JSON: $($_.Exception.Message)" }
    if ($t -isnot [Collections.IDictionary] -or $t.leases -isnot [Collections.IDictionary] -or -not $t.leases.Count) { & $bad 'it needs a "leases" object with at least one lease' }
    if (-not $t.name) { $t.name = [IO.Path]::GetFileNameWithoutExtension($Path) }
    foreach ($n in @($t.leases.Keys)) {
        if ($n -cnotmatch '^[a-z][a-z0-9_-]{0,15}$') { & $bad "lease '$n': a name is lower-case letters, digits, _ or -, at most 16, starting with a letter" }
        if ($t.leases[$n] -isnot [Collections.IDictionary]) { & $bad "lease '$n' must be an object" }
        $m = $t.leases[$n].minutes
        if ($null -ne $m -and ($m -isnot [ValueType] -or $m -lt 1 -or $m -gt $MaxLeaseMin)) { & $bad "lease '$n': minutes is a number from 1 to $MaxLeaseMin" }
    }
    if (@($t.leases.Keys | Where-Object { $t.leases[$_].card }).Count -ne 1) { & $bad 'exactly one lease must have "card": true (the lease the GPU reading gates)' }
    if ($null -eq $t.rules) { $t.rules = @() }
    if ($t.rules -is [Collections.IDictionary]) { & $bad '"rules" must be an array' }
    $i = 0
    foreach ($r in @($t.rules)) {
        $i++
        if ($r -isnot [Collections.IDictionary] -or [string]$r.kind -cnotmatch '^[a-z][a-z0-9_-]{0,15}$' -or -not [string]$r.name) { & $bad "rule $i needs a kind (a lower-case word) and a name (a regex on the process name)" }
        foreach ($f in @('name', 'cmd')) {
            if ($r[$f] -and [string]$r[$f] -ne '{GameExe}') { try { [void][regex]::new([string]$r[$f]) } catch { & $bad "rule $i ($($r.kind)): $f is not a regex: $($_.Exception.InnerException.Message)" } }
        }
    }
    if ($null -eq $t.kinds) { $t.kinds = [ordered]@{} }
    if ($t.kinds -isnot [Collections.IDictionary]) { & $bad '"kinds" must be an object' }
    foreach ($k in @($t.kinds.Keys)) {
        if ($t.kinds[$k] -isnot [Collections.IDictionary]) { & $bad "kind '$k' must be an object" }
        if ($t.kinds[$k].allow -and [string]$t.kinds[$k].allow -notin @('AllowEditor', 'AllowBuild')) { & $bad "kind '$k': allow is AllowEditor or AllowBuild" }
        $ip = $t.kinds[$k].idleProbe
        if ($null -ne $ip) {
            if ($ip -isnot [Collections.IDictionary] -or [string]$ip.url -notmatch '^https?://' -or -not [string]$ip.idle) { & $bad "kind '$k': idleProbe needs a url (http or https) and idle (a regex on the answer)" }
            try { [void][regex]::new([string]$ip.idle) } catch { & $bad "kind '$k': idleProbe.idle is not a regex" }
        }
        if ($t.kinds[$k].free) {
            if (-not [string]$t.kinds[$k].noise) { & $bad "kind '$k' is free, so it needs noise: timed work waits for it" }
            foreach ($w in @('allow', 'neverStop', 'idleProbe')) { if ($t.kinds[$k].Contains($w)) { & $bad "kind '$k' is free: $w means nothing for it" } }
            foreach ($n in @($t.leases.Keys)) {
                foreach ($f in @('busy', 'busyCpp', 'covers', 'strike', 'enforce')) { if (@($t.leases[$n][$f]) -contains $k) { & $bad "kind '$k' is free, so lease '$n' can't name it in $f" } }
            }
        }
    }
    $g = $t.gate
    if ($null -ne $g) {
        $rx = { param($v, $what) try { [void][regex]::new([string]$v) } catch { & $bad "gate: $what is not a regex" } }
        if ($g -isnot [Collections.IDictionary]) { & $bad '"gate" must be an object' }
        if ($null -eq $g.classes -or $g.classes -is [Collections.IDictionary] -or -not @($g.classes).Count) { & $bad 'gate needs "classes", an array of { class, match }' }
        $cls = @()
        foreach ($c in @($g.classes)) {
            if ($c -isnot [Collections.IDictionary] -or [string]$c.class -cnotmatch '^[a-z][a-z0-9_-]{0,15}$' -or -not [string]$c.match) { & $bad 'gate: each class needs class (a lower-case word) and match (a regex)' }
            & $rx $c.match "class '$($c.class)' match"; $cls += [string]$c.class
        }
        if ($null -eq $g.project -or $g.project -is [Collections.IDictionary] -or -not @($g.project).Count) { & $bad 'gate needs "project", an array of regexes whose group 1 names the project' }
        foreach ($p in @($g.project)) { & $rx $p 'a project pattern'; if (([regex]::new([string]$p)).GetGroupNumbers() -notcontains 1) { & $bad "gate: project pattern '$p' has no group 1" } }
        foreach ($f in @('clash', 'running', 'leaseClass')) {
            if ($null -eq $g[$f]) { $g[$f] = [ordered]@{} }
            if ($g[$f] -isnot [Collections.IDictionary]) { & $bad "gate: $f must be an object" }
        }
        foreach ($k in @($g.clash.Keys)) {
            if ($cls -notcontains $k) { & $bad "gate: clash names class '$k', which no class defines" }
            foreach ($v in @($g.clash[$k])) { if ($cls -notcontains [string]$v) { & $bad "gate: clash.$k names class '$v', which no class defines" } }
        }
        foreach ($f in @('running', 'leaseClass')) { foreach ($k in @($g[$f].Keys)) { if ($cls -notcontains [string]$g[$f][$k]) { & $bad "gate: $f.$k is '$($g[$f][$k])', which no class defines" } } }
        if ($g.noScan) { & $rx $g.noScan 'noScan' }
        if ($null -ne $g.path) {
            if ($g.path -is [Collections.IDictionary]) { & $bad 'gate: path must be an array of regexes whose group 1 is a project file path' }
            foreach ($p in @($g.path)) { & $rx $p 'a path pattern'; if (([regex]::new([string]$p)).GetGroupNumbers() -notcontains 1) { & $bad "gate: path pattern '$p' has no group 1" } }
        }
    }
    foreach ($w in @('webhook', 'webhookUrl', 'url')) { if ($t.Contains($w)) { & $bad "a webhook url lives in `$env:THOR_WEBHOOK_URL only, never in a file (it often carries a token)" } }
    if ($null -eq $t.hooks) { $t.hooks = @() }
    if ($t.hooks -is [Collections.IDictionary]) { & $bad '"hooks" must be an array' }
    $i = 0
    foreach ($h in @($t.hooks)) {
        $i++
        if ($h -isnot [Collections.IDictionary] -or -not [string]$h.on -or -not [string]$h.exe) { & $bad "hook $i needs on (a regex on the lease.log event) and exe (what to start)" }
        try { [void][regex]::new([string]$h.on) } catch { & $bad "hook $i`: on is not a regex" }
        foreach ($w in @($h.Keys)) { if ($w -notin @('on', 'exe', 'args')) { & $bad "hook $i`: unknown field '$w' (on, exe, args)" } }
    }
    return $t
}
# Which profile: -ProfilePath, else $env:THOR_PROFILE, else thor.profile.json beside this script. The word builtin keeps the preset above.
