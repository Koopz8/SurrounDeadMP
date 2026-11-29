# SurrounDeadMP

Co-op mod for SurrounDead (UE 5.3, Blueprint-only) as one UE4SS Lua mod:
`mods/SDMPDiag/Scripts/main.lua`. Read `docs/HANDOFF.md` before changing
behaviour; it has what works, what's open, and the gotchas that crash the game.

## Dev loop (Windows PC, run from the repo root)

    powershell -ExecutionPolicy Bypass -File tools\sdmp.ps1 test door
    powershell -ExecutionPolicy Bypass -File tools\sdmp.ps1 suite

`test` deploys main.lua to the game (md5-checked), launches host + client,
waits for both to quit, then prints every `RESULT` line as PASS/FAIL/INFO,
notes crashes (from `%LOCALAPPDATA%\SurrounDead\Saved\Crashes`), and keeps
the logs in `research\stage\runs\`. Exit code 0 pass, 1 fail, 2 no result.
`suite` runs all automated tests and writes a markdown report. `logs <pattern>`
greps the last run's two logs. `-Stay` keeps windows open for hand checks.

Don't drive the game windows with computer use unless a check really needs
real input (melee, crafting clicks, the 4 s F-hold on loot). Everything else
is scriptable through the test modes and the `sdmp_cmd.txt` file commands.

## Rules that matter

- Lua 5.4. CI (`.github/workflows/lua-check.yml`) runs `luac -p`; a syntax
  error means the whole mod silently doesn't load.
- `IsValid()` before touching any UObject; a null wrapper is not `nil` and
  crashes natively.
- No `LoopAsync` for recurring work; use `gameLoop()` / `gameDelay()`.
- Register Blueprint hooks only after the final world loads.
- Bump `SDMP_VERSION` at the top of main.lua for anything players get;
  `python tools/make_release.py` builds `dist/SurrounDeadCoop-<ver>.zip`.
- Two instances share one GPU here, so movement stutter numbers from one-PC
  runs are unreliable.
