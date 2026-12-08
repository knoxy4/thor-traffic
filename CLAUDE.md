# Working on thor-traffic

Notes for agents and people changing this repo. They are not about using Thor; for that, see `README.md` and
`examples/AGENT_RULES.md`.

## Layout

- `thor.ps1` is the entry point. Its header comment is the spec. When you change behavior, update the header, `README.md`
  and the tests together. It reads the parameters, the machine config and the profile, sets the shared constants, then
  dot-sources `lib\`:
  - `profile.ps1`: the built-in Unreal table (`$Traits`) and the profile reader.
  - `state.ps1`: output, time, atomic state files, `With-Lock`, pid identity.
  - `leases.ps1`: the waitlist, take, release, and waits for a lease or a quiet GPU.
  - `jobs.ps1`: the dispatcher, the project gate, job stats.
  - `cop.ps1`: the box (GPU, processes), the reaper, cap, preempt, alarm, coverage, the cop, sinks.
  - `board.ps1`: the board model and its renderings, the timeline, toasts.
  - `verbs.ps1`: `Invoke-Verb`, the verb switch. `thor.ps1` calls it as `. Invoke-Verb`, so its assignments, `exit` and
    `return` act in the script scope. A plain `Invoke-Verb` would make every verb's assignments local.
- Every module runs in `thor.ps1`'s script scope. Use `$script:ThorPath`, never `$PSCommandPath` or `$PSScriptRoot`,
  inside `lib\`: those name the module file. A module defines functions and its own `$script:` state, and does no work
  when it loads.
- `mcp/thor-mcp.ps1` is a stdio MCP wrapper. Every tool argument maps to a `thor.ps1` parameter.
- `wallpaper/thor_hud.py` is the HUD feed, stdlib Python only. It reads the state folder directly, so it keeps its own
  copy of lease liveness, which must stay in step with `Lease-State`; `tests\install-tests.ps1` compares the two case by
  case, and `tests\test_thor_hud.py` holds its unit tests.
- `profiles/unreal.json` is the built-in Unreal table as a file. `run-tests.ps1` fails if the two differ by any value.
  In JSON, a regex's backslashes are escaped twice: `[\\/]` in PowerShell is `[\\\\/]` in JSON.

## Logic that lives in one place

Keep each of these as the one copy. Don't inline a second version.

- `Match-Kind`: what kind a process is, from the profile's rules. Used by the cop (`Get-Procs`), `check` and `free`.
- `Walk-Parents`: a process's live ancestors, with a start-time check against pid reuse. Used for coverage, the cop, `check`
  and the cap. `My-Tree` has its own walk because it reads its own process table before `Get-Procs` runs.
- `With-Lock`: wraps every read-modify-write of state. Re-read the state under the lock before acting on it.
- `Pid-Is` and `Pid-Stamp`: a pid always goes with its start time.

## Tests

```powershell
pwsh .\tests\run-tests.ps1                     # the whole suite; Windows only; about 25 min
pwsh .\tests\run-tests.ps1 -Shell powershell   # the same under Windows PowerShell 5.1
pwsh .\tests\cop-tests.ps1                     # a single suite (also: quiet-wait, cap, fix, gate, free, module, install)
```

- The suite needs Windows: CIM, `cmd.exe`, `conhost`, and real processes and mutexes. It needs no GPU. On Linux it stops
  at its third check.
- CI runs the suite under both shells, publishes each log as an artifact (`test-log-<shell>`) and puts the counts and
  failures on the run's summary page.
- `pwsh .\tests\lint.ps1` runs PSScriptAnalyzer and ruff, as CI does. A rule left out of
  `PSScriptAnalyzerSettings.psd1` or `ruff.toml` says why there; fix a finding rather than adding an exclusion.
- Suites that stub functions copy `thor.ps1`, insert the stubs before the `# ---- verbs ---` marker (after the modules
  load, so a stub replaces a module's function), copy `lib\` beside the copy, and each suite takes its own `THOR_MUTEX`. A new suite should do the same, so it never touches a live queue on the machine it runs on.
- Every behavior change gets a check.

## Conventions

- Keep `thor.ps1` working under both PowerShell 7 and Windows PowerShell 5.1. For example, `ConvertFrom-Json` returns an
  array as one object in 5.1, so assign it to a variable before looping over it.
- Keep files CRLF (see `.gitattributes`).
- Keep comments to one short line of purpose where the code isn't obvious. Write commit messages for a reader who has no
  other context.
