# Thor rules for agents

Paste this block into whatever your agents read first: `CLAUDE.md`, `AGENTS.md`, `.cursorrules`, a system prompt.
Replace `<thor>` with the path to `thor.ps1` and `<you>` with a stable name per agent or session.

```text
THOR TRAFFIC - this workstation is shared by several agents and a human. Leases gate the contended stuff.
- Look first: <thor> status before opening/closing the Unreal editor, building C++ or cooking, or putting anything on
  the GPU (a -game or packaged run, image generation, a local model).
- Which lease: anything on the GPU = gpu (even while you hold editor) · the open editor or PIE = editor ·
  a C++ build or cook = build.
  Not sure? <thor> check -Exe <exe> -ArgList '<args>' -By <you> says which lease the command needs and whether you hold it.
- Hold it honestly: <thor> take <lease> -By <you> -For '<what>' -EstMin <minutes>; release it when done
  (<thor> release <lease> -By <you>). Your estimate is everyone else's wait time - don't lowball it.
- A lease covers the work, not the session: release it the moment that step ends, before you wait on anything else,
  and take it again when the next step is ready. Don't renew it through idle time.
- Running long: <thor> renew <lease> -By <you> -EstMin <minutes still needed>. The queue's times and your cap move with it.
- Held (exit 2) = you're queued. Don't spin. Prefer fire-and-forget:
  <thor> submit <lease> -By <you> -Exe <exe> -ArgList '<args>' -For '<what>' -EstMin <n> [-WorkDir <dir>]
  Thor starts it the moment the lease is yours. A gpu job waits for a quiet GPU only with -Quiet; an editor or build job
  waits for one unless -NoQuiet. The wait holds nothing and blocks nobody. Read it back later:
  <thor> job -JobId <id> -Json   (state, exit code, stdout/stderr log paths; "waiting" says what a starting job waits on)
  A launcher you hand to run or submit must wait for everything it starts: the lease ends when the launcher exits.
  Waiting by hand instead: run the same take again at the check-back time it gives you, or you drop out.
- Timed work (fps, load times, frame costs) waits for a quiet GPU: <thor> submit gpu -Quiet ..., <thor> run -By <you> -Exe ...
  or & <thor> hold gpu -By <you> inside a script that launches its own processes.
- A cop is always on: an agent -game or packaged run that the gpu lease doesn't cover is stopped after 45 s, with the
  reason appended to its -abslog. A C++ build without the build lease is logged as a strike. A lease past its estimate with
  nothing running and someone waiting gets released: renew -EstMin if the step is still going.
- Every lease has a cap: 2 x its estimate + 5 min. Past it with someone waiting, a gpu job is stopped (state overrun), unless
  it runs a commandlet or an editor. Your other queued jobs still run, each with its own cap.
  Anything else past its cap (a plain take, run, hold, or a job on the editor or build lease) gets an over-cap alarm and a toast,
  and stops nothing: release it, or renew -EstMin with a true estimate.
- Nothing ends a running command by itself: -TimeoutMin only limits the wait for the lease. Anything that can sit under a real
  lease, a test above all, needs its own hard kill at its estimate.
- Never -Force someone else's lease. Ask the human.
```
