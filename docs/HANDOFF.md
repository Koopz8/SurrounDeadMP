# SurrounDead Multiplayer — handoff

Last updated 2026-10-23.

Co-op for SurrounDead (Steam 1645820). Two players share a world, move, loot,
and have a working HUD. A one-click automated two-player test now runs end to
end. Not shippable yet — see **Open problems**.

---

## The build

| | |
|---|---|
| Engine | Unreal Engine 5.3 (`++UE5+Release-5.3-CL-29314046`) |
| Build | Monolithic Shipping, Blueprint-only, no game DLL |
| Pak | One classic `.pak`, V11, Oodle, **unencrypted index**, no IoStore |
| Steam App ID | 1645820 |
| Plugins | Jigsaw Inventory, SmartAI, EasyMultiSave, SteamCore, UltraDynamicSky, Narrative |

No IoStore and no index encryption means loose `~mods` pak overrides work with
no patching and no AES key.

## Where things live

| Path | What |
|---|---|
| `~/dev/SurrounDeadMP` | The repo (github.com/Koopz8/SurrounDeadMP) |
| `mods/SDMPDiag/Scripts/main.lua` | The UE4SS Lua mod. Copy into the game's `ue4ss/Mods/SDMPDiag/Scripts/` |
| `tools/test.bat` | **One-click automated two-player test** (see below) |
| `tools/host.bat`, `second-instance.bat` | Manual launchers (old run sheet) |
| `docs/findings.md` | Full investigation log |
| `research/` | Pak extracts (Blueprints, Config), replication scans, exe strings. Gitignored |
| `<game>/Binaries/Win64/ue4ss/UE4SS.log` | **All output goes here.** Both instances write to the same file, interleaved |
| `%LOCALAPPDATA%\SurrounDead\Saved\Crashes\` | Engine crash reports — `CrashContext.runtime-xml` has the error and the command line (tells you host vs client) |

Game folder: `C:\Program Files (x86)\Steam\steamapps\common\SurrounDead`

UE4SS settings changed for testing: `ConsoleEnabled = 0`, `GuiConsoleVisible = 0`
(the two debug windows covered the game). Log is still written.

---

## Running a test — `tools\test.bat`

Double-click. It launches a host (left) and a client (right) with
`-sdmprole=host|client -sdmpauto -sdmpquit`, and the mod's **auto mode** does
the whole run sheet with no input, then both quit. Results are in
`UE4SS.log` — grep `AUTO`, `ST`, `HT`, `MON`, `PHASE RESULT`.
`test.bat stay` keeps the windows open afterwards.

What auto mode does:

- **Host:** waits for the PlayerController → `setIpDriver` → `OpenLevel(...listen)`
  → gets past "press any key" by calling the **`MainMenu_C` level script's
  `Event_KeyDown`** → presses Continue via
  `MenuWidget_C:BndEvt__MenuWidget_ContinueGame_..._OnButtonClickedEvent` →
  `god` → writes `sdmp_ready.txt`. Then spawns joiners with
  `ServerRestartPlayer` only (after they've had 8s to load), teleports them next
  to the host, makes them undamageable for tests, and handles phase requests.
- **Client:** waits for `sdmp_ready.txt` → ipdriver → hops to `/Engine/Maps/Entry`
  → **disables nav-data auto-creation** (the join-crash fix) → `open 127.0.0.1:7777`
  → waits for its own `BP_PlayerCharacter_C` as AutonomousProxy (not the Entry
  map's DefaultPawn) → input/UI fixes → scripted walk + sprint with `snaptrace`,
  once per test phase.
- Processes hand off through files next to `main.lua`: `sdmp_ready.txt`,
  `sdmp_done.txt`, `sdmp_phase.txt` (`set:<rep>:<trust>` → `ok:...`),
  `sdmp_htrace.txt`.

**Remote control (computer use) is a poor way to drive this.** The game ignores
typed text (only individual key presses register in the console), grabs the
mouse, and Explorer double-clicks are unreliable. Have Mason double-click
`test.bat` and read the log instead.

Ctrl+R hot-reloads mods in **both** instances — avoid it; it crashed one.

---

## What was actually wrong (fixed)

| Problem | Fix |
|---|---|
| Net driver is SteamSockets — no loopback | patch `GEngine.NetDriverDefinitions` to `IpNetDriver` |
| `GameMode.DefaultPawnClass` never set | set it, then `ServerRestartPlayer` |
| Client stuck in menu input mode | `SetInputMode_GameOnly(pc, false)` |
| `IMC_General` never added on clients | `AddMappingContext` on the local player subsystem |
| Client had no UI | `Client_AddUI` on the character |
| **Client crashes on join** — `RecastNavMesh-Default was found in memory and is an export but does not have all load flags` (AsyncLoading.cpp:3258), ~2/3 of joins | The client's nav system **spawns its own** `RecastNavMesh-Default` into PersistentLevel while the map is still loading, so the loader finds a same-named object it didn't load. Found with `NotifyOnNewObject("/Script/NavigationSystem.RecastNavMesh")`. Fix: set `bAutoCreateNavigationData = false` on `Default__NavigationSystemV1` (and the live instance) **before connecting**. Clients never path-find here. **Currently only applied in auto mode — must move into the real join path.** |

Dead ends on the join crash (don't retry): Entry-map hop + GC alone, map name on
the command line (game ignores it), turning off navmesh replication (it never
replicated: `bReplicates=false`, `bNetLoadOnClient=false`), `net.AllowAsyncLoading 0`.

## SteamCore is already in the binary

`SteamCore_5.3` is linked into the shipping exe — `CreateLobby`, `JoinLobby`,
`RequestLobbyList`, `InviteUserToLobby`, `GameLobbyJoinRequested`. Reflected
UFunctions, so UE4SS Lua can call them. That's the session layer. Not yet used.

---

## Open problems

### 1. Client movement stutters - FIXED 2026-12-23

The cause was the capsule's own component replication: see "Joiner's walking
stutter" at the end of this file. What follows is the old investigation; its
guesses (two games on one GPU, a client-only hitch) were wrong.

Measured with `sdmp_snaptrace` (per frame, from `BP_PlayerCharacter_C:ReceiveTick`)
and a host-side twin (`HT:` lines) tracing the server's copy of the client.

What's now established:

- ~30-40 snaps per 2s of running at 240 fps. In a normal run: a ~10 unit
  forward shove landing on a `ClientMoveResponsePacked`, then a ~6 unit pull
  back a few frames later.
- **Not server corrections:** with `bIgnoreClientMovementErrorChecksAndCorrection`
  + `bServerAcceptClientAuthoritativePosition` on the host, snaps are unchanged
  (32 vs 31), now all pull-backs.
- **The server's copy is fine:** it advances only when a move packet lands
  (~1 frame in 4, even ~7 unit steps, never backward). Normal.
- **Both sides agree** on position (within ~20 units), speed, `MaxWalkSpeed`
  (400 walk / 750 sprint) and `MaxAcceleration` (800) — `MON` lines.
- **Replicate movement off is not a fix:** snaps go to 0, but the server stops
  simulating the client entirely (host copy frozen) and the client moves
  ~10,000 units/s at a reported 400. That's the "super speed + black flashing".
- **Not move combining:** `p.NetEnableMoveCombining 0` made it worse (81 snaps).
- At 60 fps (`t.MaxFPS 60`) the pattern becomes frames with **zero** movement
  followed by a **double** step (25 units = 2 × 12.5) — the position alternately
  stalls and catches up while rotation keeps turning smoothly.

Later runs (2026-10-05, all at a 60 fps client cap):

- Stalled frames have normal 17 ms dt; the pawn moves exactly 0/1/2/3 frames'
  worth. Mesh follows the actor, so it's on screen.
- With corrections off: 0 catch-ups but stalls remain → frames of movement are
  genuinely lost; corrections were putting them back.
- On a stalled frame velocity/accel/input are all normal (velocity even
  advances), but neither the actor nor `GetLastUpdateLocation()` moves.
- Ruled out: saved-move starvation (acking every move: 77 vs 75 stalls), move
  combining (off = worse), `bJustTeleported`, any game Blueprint function
  (hooked all 849 on character + controller: flat correlation), CMC/tick config
  (stock, everything ticks every frame), host send rate (`MaxNetTickRate 60`).
- **Host frame rate looked like the lever, then didn't reproduce**: host capped
  60 gave 1 stall once and 80 the next run.
- **Both instances at `scalability 0` + `r.ScreenPercentage 50`**: stalls dropped
  to 38–50 (from 70–80), whole game much smoother, black flashes gone.

**Current read:** a large part of what we've measured is two UE5 instances
fighting over one GPU/VRAM on Mason's PC (variance run to run, black flashes,
streaming crash while sprinting). A residual client-only hitch remains. Can't
separate the two without a second PC. Options: client-side visual smoothing of
camera + mesh, or ship the beta with stall telemetry and get numbers from real
two-PC sessions.

Diagnostics in the build: `sdmp_snaptrace` (+ `ST raw`, `ST stall`, `ST corr`),
`MON`, `HT` and `CFG` (the last three are switched off in auto mode to keep
runs light). Auto mode now starts both instances at low graphics.

Also seen: while sprinting the host sends `Client_UpdateStaminaUI` ~120/s
(every server frame). Network waste; throttle it.

### 2. Zombie attacks on clients — damage fixed, swing animation mirrored (untested)

Decompiled `BP_MasterZombie` (Rust `unreal_asset` with a patch to skip empty
unversioned property blocks; scratch tool, not in repo). The attack is all
animation and nothing is replicated:
`AttackPlayer` (BT task, ~every frame) → if `CanAttack?` and not
`Start_Attacking`: set it, `PlayAnimMontage(random AttackMontage)`, delay
`TimeBetweenAttacksMin..Max` (1.45–2.05 s), clear it. The montage's
`AnimNotify_ZombieAttack*` notifies run `LeftArmTrace`/`RightArmTrace`/`AttackTrace`
→ `Event_OnHit` → `ApplyDamage`. **No authority check anywhere.**

- **Why clients took no damage:** the host only animates zombies it can see, so
  a zombie swinging at an off-screen client plays a frozen montage and no notify
  fires. **Fix (`zombieAnimFix`, always on, host only):** zombies within 50 m of
  a remote player get `VisibilityBasedAnimTickOption = 0` and URO off; restored
  when nobody's near. Confirmed: client takes damage.
- **Why clients see no swing:** the montage only plays on the host.
  **Fix (`zombieSwingMirror`, always on, clients only):** a live zombie within
  160 units of any player and moving < 150 u/s swings locally on the same
  rhythm, plus the attack sound. Client zombie copies get `DamageToDo = 0` /
  `DamageMultiplier = 0` first so the local notifies can't hurt anyone
  (`ApplyDamage` with 0 is a no-op). Heuristic; may swing slightly out of sync.
- `zombietest.bat` runs the zombie test (`-sdmptest=zombie`): `ZT`/`ZP` lines on
  the host, `ZA` lines on the client, `ZF` when the anim fix kicks in.
- `Client_UpdateHealthUI` still needs a parameter that was never passed.

### 2b. Downed / revive — works (downedtest passed 2026-10-05: down → revived in 5 s → down → bled out → host re-possessed)

- Co-op only (host with a remote player). A hit that would kill you downs you
  instead: crouched crawl at 70, no jumping, 60 s bleed-out, zombie hits take
  2 s off. A partner crouching within 2 m for 5 s revives you at 30 HP.
- Host-authoritative. Lethal damage caught in a **pre** hook on native
  `GameplayStatics:ApplyDamage` (UE4SS: hooks on Blueprint functions only run
  *after* the function; native `/Script/` ones get pre + post and can change
  params). Slow drains are caught by a health ≤ 2 watchdog.
- State goes out through **`PlayerState.Score`** (unused by the game):
  0 = up, 100+N = down N s left, 1000+P = being revived P %. Each machine
  enforces its own pawn (crouch, speed, jump) and shows notifications through
  the game's `GameFunctionLibrary.CreateNotificationUI`.
- **Game bug found:** player death calls `GetPlayerController(self, 0).UnPossess()`
  and uses player 0's passive skills/tech tree. On the host that's the host,
  so a client dying takes the host's character away. Bleed-out re-possesses
  the host's pawn after. The same `GetPlayerController(0)` pattern is in
  damage (toughness multiplier) and Deathbringer, so clients get the host's perks.
- **Joiner death & respawn (works, downedtest 2026-10-20):** the game's own
  respawn is single-player — joiner's Respawn button → `Svr_RequestRespawn_*` →
  `SD_GameInstance.Survival_Respawn`, which spawns a body and has
  **GetPlayerController(0) (the host) possess it** and runs the host's
  `Death_PlayerStats`. So: joiners hide `RespawnScreen_C` / `ScreenPermadeath_C`
  (RS: lines) and the host respawns them itself 10 s after death
  (`UnPossess` + `GameMode:RestartPlayer`), then the join handling moves the new
  body next to the host and resends clothing; the joiner re-runs input + HUD
  when its pawn changes. Respawned 10 s after death, ~300 from host, 100 HP.
- Host passive skills: death sequence calls `GetPlayerController(0)...
  ResetPassiveSkills()`. Host snapshots its PassiveSkillsComponent numbers just
  before a joiner's death and restores them at 0.3 s and 2 s (logs only if
  something changed — not yet seen changing).
- Decompiler: `um/` patch keeps partial bytecode; UE 5.3's `EX_BitFieldConst`
  (0x11) isn't supported, so some ubergraphs decode ~88 %.
- Test: `tools\downedtest.bat` → `DT` / `DN` lines, `DT RESULT`. `sdmp_down`
  console command downs everyone (host).

### 2c. Late-join visuals

- **Client-only ghost character (fixed):** the client runs
  `SD_GameInstance:Survival_SpawnPlayer` off the same save and spawns its own
  character where the host stands (role Authority on a client, invisible to
  everyone else). Clients now destroy locally-owned `BP_PlayerCharacter_C`s.
  Better long-term: stop that call on clients at the source.
- **Host looks naked to clients (fix untested):** clothing is
  `Svr_AttachClothing` → `MC_AttachClothing(comp, mesh, Parts, IsMale, BodyPart,
  UpdateAll)`; the host dresses before anyone joins, so joiners never get it.
  Host replays every skeletal mesh component's current mesh through
  `MC_AttachClothing(..., BodyPart=None, UpdateAll=false)` 5 s and 15 s after a
  join (`CS:` log lines, `sdmp_clothes` to force). Material/colour changes
  (`SetMaterial`, skin colour) are not covered yet. **Works** once sends are
  batched (see MaxRPCPerNetUpdate gotcha) — joiner sees shirt/jeans/shoes.
- **Equipped gear (cap, mask, dry bag, bat, flare gun, flashlight)** are
  `BP_*Pickup_C` item actors attached + SetOwner'd to the character, spawned
  with **bReplicates=false**. Host now `SetReplicates(true)` on any attached
  Pickup in a player's `Children` every 2 s during co-op → joiner sees them.
  The socket replicates but the attach offset does not (even with
  SetReplicateMovement), so joiners apply it themselves from the item's
  `BP_JigPickupComponent.ItemDataAsset.EquippedTransform`, and make other
  players' gear visual-only (no physics/collision - also stops "picking up"
  someone's worn cap). Verified on screen: cap, skull mask, dry bag, flare gun,
  bat all correct. `sdmp_gear` / `GEAR` / `GEARX` lines.
- **PRESS ANY KEY leftover (fixed):** `PressAnyKeyWidget_C` removed once a
  player character exists.
- **Time of day (fixed):** Ultra Dynamic Sky has its own replication
  (`Replicated Time of Day`, period 1 s) but the joiner's sky is a local copy
  (role 3) stuck at the default 900 — the host's sky never reaches it (likely
  relevancy: actor near origin, players ~150k units out). Host now publishes
  `PlayerState.Score = 10000 + TimeOfDay` once a second while not downed;
  joiners set their sky's `Time of Day` when off by > 5. Score scheme:
  0 up, 100+N down, 1000+P being revived, 10000+T host's clock (= up).
- **Weather (works natively, verified 2026-10-20):** Ultra Dynamic Weather
  replicates on its own. Host `Change Weather(Rain_Thunderstorm)` and
  `(Sand_Dust_Storm)` showed up on the joiner within seconds. The top-level
  floats (`Rain`, `Cloud Coverage`...) are not the live state; don't sync them.
  `sdmp_storm` (host console) rolls a thunderstorm to re-check.
- **Joiner keeps the MainMenu world's sky + weather alive** (parked at
  9999,9999,9999, set to a storm). Harmless visually, but any
  `FindAllOf("Ultra_Dynamic_Sky_C"/"_Weather_C")` must skip
  `/MainMenu` full names — use `CS.inPlayWorld` / `CS.playWeather`.
- `sdmp_sky` dumps sky/weather props — reading all of them crashed a joiner
  once (null struct read); console-only now, don't run it automatically.

### 3. Real join flow (play mode) — works on one PC (playtest.bat, 2026-10-20)

Same host/client step machines as auto mode, with `A.play = true` and the test
parts skipped (no god, no auto-Continue, no quitting, no handoff files):

- **Host:** `sdmp_host` in the main menu console (or `-sdmpplay=host`) → IP
  driver, listen travel → the player presses Continue/Load themselves → joiners
  get DefaultPawnClass + ServerRestartPlayer, are teleported next to the host,
  net throttles raised, clothing resent; downed system always on.
- **Joiner:** `sdmp_join <ip[:port]>` (or `-sdmpplay=join:<ip>`) → IP driver,
  Entry hop, GC, async net loading off, nav auto-create off, `open ip:7777`
  (retries every 45 s, gives up at 2 min), then menu removed + input + UI.
  Ghost character removed, clothing watch, zombie swing mirror.
- `tools\playtest.bat` runs it on one PC (host first, key press, then joiner).
  `-sdmplowgfx` = scalability 0 + 50 % screen percentage.
- Old manual `sdmp_host` (listen travel only) is now `sdmp_host_raw`.
- Over the internet the host needs UDP 7777 forwarded; SteamCore lobbies are
  the eventual answer.

### 4. Other known gaps

- Players spawn at a PlayerStart ~2.5 km from the host. Auto mode teleports them
  to the host; the game also has `SD_GameInstance:Survival_SpawnPlayer` /
  `GameMode_SpawnPlayer`, possibly a cleaner route that also sets up UI.
- `ShowCompassWidget` and the `Client_Update*` RPCs want parameters we haven't
  worked out.
- Saves for non-host players: untouched.
- ~11 interactable classes have no authority model (`BP_POIManager_C`,
  Laboratory lights/switches, ladders, doors, `BP_WaterWell_C`).
- Visible fog/background choppiness right after the client spawns, settles once
  it moves (likely streaming after the teleport).

---

## Gotchas that cost time

- **A null UObject wrapper is not `nil` in Lua, and touching it is a native
  crash `pcall` can't catch** (EXCEPTION_ACCESS_VIOLATION reading 0x18 — the
  FName offset). Always `IsValid()` before `GetFName`/`GetClass`. `className()`
  now does this.
- **Never manual-spawn a pawn for a joiner that's still loading.** The old
  `hostSpawn2` fallback spawned a character every second for a dead connection
  (42 of them; the host died).
- **BP function hooks go stale when their class is unloaded** (e.g. after a map
  hop) and crash. Register BP hooks only after the final world is loaded; hook
  `SD_GameInstance` (survives map loads) for anything earlier.
- **Shipping builds compile logging out.** Everything comes through `UE4SS.log`.
- **UE 5.3 changed arities.** `BeginDeferredActorSpawnFromClass` takes 6 args,
  `SetInputMode_GameOnly` takes 2. `pcall` everything and log the result.
- **Enum properties come back as wrappers.** Unwrap with `get()`.
- **`LoopAsync` + `ExecuteInGameThread` can batch onto one frame.** Use a
  per-frame hook (`ReceiveTick`) for timing traces.
- **Clients have no PlayerController for other players.** Enumerate `Character`.
- **The user config `Engine.ini` does not survive.** Patch live objects instead.
- **`net.UsePackedMovementRPCs 0` doesn't take effect on the host** at runtime,
  so acks and corrections can't be told apart from the client log.
- **Never use LoopAsync for always-on work.** Its callback runs Lua on a worker
  thread in the same state the game thread uses for hooks; with several loops
  running the state corrupted ("FindAllOf cannot be called with 0 parameters")
  and the host crashed every ~7-8 min (0xffff... reads). The installed UE4SS
  (dev build, reports 3.0.1) has `LoopInGameThreadWithDelay` /
  `ExecuteInGameThreadWithDelay` — use `gameLoop()` / `gameDelay()` in main.lua.
  12-minute soak clean after the switch.
- **device_commit_files by stagedPath can deliver a stale cached file** even
  under a new name; SendUserFile → commit by fileUuid works. Always md5.
- **Unreal drops unreliable multicasts past `net.MaxRPCPerNetUpdate` (default 2) per actor per net update.** The clothing resend fired 28 MC_AttachClothing at once and only 2 arrived. Host now raises it to 16 and drains a queue 2 per pawn per 0.25 s.
- **Old movement test (`test.bat` with no args) now crashes** both instances during the scripted sprint/snaptrace (host 0xffff…, client 0x90). Old diagnostics, not beta code; retire or fix.
- **Auto-mode host runs with `god`** (bCanBeDamaged=false), so it never takes damage in tests; `downedtest.bat stay` toggles it off at the end.
- **Verify deploys by md5.** One device_commit_files pushed a stale copy of main.lua (the outputs file was overwritten right before the commit); deploy from a fresh filename and md5sum both copies on the device.
- Each instance writes `ue4ss/Mods/SDMPDiag/sdmp_host.log` / `sdmp_client.log` (the shared UE4SS.log gets wiped by the second instance).
- **Git leaves lock files** in this repo when committed from the Claude side.
  After a Claude-side commit: `rm -f .git/HEAD.lock .git/objects/maintenance.lock`
  and `find .git/objects -name 'tmp_obj_*' -delete`.

## Beta prep (2026-10-20, r35-r48)

Verified by automated runs on one PC (downedtest / doortest / persisttest / playtest):

- **Revive, both directions.** Host revives joiner and joiner revives host,
  using the real crouch RPC (`Svr_Crouch`) and also just standing still next to
  them (speed < 40). Range 260 (2D) / 200 Z, 1 s grace before progress resets,
  hits don't drain the timer while a revive is in progress. `DN:` log line every
  2 s while someone is down says why a revive is/isn't happening.
- **Friendly fire off by default** (`DN.friendlyFire`, `sdmp_friendlyfire`,
  config). Watches ApplyDamage and ApplyPointDamage; a hit counts as
  player-on-player if the instigator is a PlayerController or the causer (or its
  owner chain) is a BP_PlayerCharacter.
- **Host death.** Bug found: the host's serving step treated the dead host's own
  pawnless controller as a joiner and ServerRestartPlayer'd it behind the death
  screen, which broke the Respawn buttons. Local controllers are skipped now;
  host dies -> stays dead -> `Survival_Respawn` brings it back, joiner unaffected.
- **Joiner placement.** `A.hostSpot()` only teleports joiners next to a live host
  at a sane location (a dead host's body can be at the origin -> joiner fell forever).
- **Doors (DR module).** 92 door actors on the map. MC-based classes (Warehouse,
  BarrierGate, ContainerDoors, Hangar, Keycard(+Child), Keypad, Buildables) only
  need replicating. Local-only classes (BP_LockedDoor, Lab Sliding/Secure/Entrance)
  are hooked: joiner's `Event_Door` -> Jig `SERVER_ForwardInteract(door, tag, {})`
  (reliable, carries an actor) -> host's `OnServerExecuteInteract` post-hook ->
  host runs `Event_Door` -> replicated door components move on the joiner. 2.5 s
  later the host "nudges" the parts (+0.05 yaw and back) so a joiner whose local
  copy went the other way snaps to the host's pose. Doors within 60 m of a joiner
  get `SetReplicates(true)` + `SetIsReplicated(true)` on their components (works
  for level actors: client role becomes 1).
- **Menu keys + config.** F7 host / F8 join from the main menu, `config.txt` next to
  the mod (join_ip, friendly_fire, bleed_out_seconds, revive_seconds, debug,
  joiner_saves). Note: UE4SS keybinds fire in EVERY running instance, so on one
  PC both copies react - harmless for real players.
- **Version check.** Joiner sets its PlayerName to `SDMP-<computer>-<user>@<ver>`
  via `ServerChangeName`; host warns on mismatch. `SDMP_VERSION` at the top of main.lua.
- **Quiet logs** unless a test run or `debug=true` (QUIET patterns in `log()`).
- **HUD**: `ShowCompassWidget(true)`, `Client_Update*UI(value)` now get their params.
- **Release**: `python tools/make_release.py` -> `dist/SurrounDeadCoop-<ver>.zip`
  (UE4SS from tools/UE4SS-dev.zip minus .pdb, our settings ini, mod renamed
  SurrounDeadCoop, README from tools/release/README.txt).
- test.bat with no test name now prints usage (old movement run retired).

Still open:
- Wells (`DrinkWater` runs on the joiner only), building, other world
  interactions: host-only for now.
- Zombie swing on the joiner still looks off. Stamina RPC (~2 KB/s, unreliable) left alone.
- Steam invites: not started (IP + port forward / virtual LAN for now).


## Joiner saves - working (2026-10-21, r49/r50)

On by default (`joiner_saves=false` turns it off). The game keeps the host's
character in an in-memory Easy Multi Save object (`Save_Player_C`, found with
FindAllOf, skip the Default__), and Jig's `LoadJigComponent` reads FROM it.
- Save (host, every 30 s, joiner alive + loaded + not down): new
  `CreateSaveGameObject(Save_Player_C)`, copy the joiner comp's
  MainJigContainers / MainContainersIDs / InventoryWeight into
  MainJigContainers / MainUIDs / Weights (UE4SS TArray-to-TArray assignment
  works), `SaveGameToSlot("SDMP_<id>")`, plus stats in `sdmp_save_<id>.txt`.
- Load (new body, 8 s after it appears): back up the live save's 3 arrays into a
  temp object, copy the joiner's slot in, call `jig:SERVER_RequestDataFromSave(jig)`
  on the joiner's component (the game's own load: InitNoStartingItems,
  LoadJigComponent, OnLoadSavedDataRequested, CLIENT_ContainerDataResponse),
  copy the host's arrays straight back. Load ONCE - reloading on a shortfall
  made it worse.
- persisttest: fresh body got 28 of the host's 29 items + clothes, still 28
  12 s later (the missing one is a duplicate UID of an item the host still has).
- Death -> respawn starts fresh (st.died), the next save overwrites.
- Identity: joiner calls `ServerChangeName("SDMP-<computer>-<user>@<ver>")`.

## 2026-10-21 later (r51-r56)

- **Wells work for joiners natively** (welltest: joiner thirst 40 -> 99.9 on the
  server). The well is a proper Jig MP interactable (OnRequestServerInteract ->
  OnServerExecuteInteract with CurrentActor = the joiner).
- **Zombie swings now follow the host's real attacks.** Host hooks
  `/Script/Engine.Character:PlayAnimMontage`; for a zombie playing one of its
  AttackMontage entries it sets `AnimRootMotionTranslationScale` =
  1 + (flip*500 + index)/1e6 (replicated to simulated proxies, push-model dirty +
  ForceNetUpdate). Joiners play that montage when the value changes; the old
  "stopped + close" guess only runs until the first signal arrives. zombietest:
  15 of 17 client swings came from the host signal.
- **Host stuck on a loading screen** in tests: the host window had started
  MINIMIZED and the game's loading screen doesn't advance while minimized. Not
  a mod bug; restore the windows after launching a test. The host init step now
  also waits for the main menu (MainMenu_C level + no LoadingScreenWidget in the
  viewport) before the listen reload, and retries the reload twice if it lands
  on a bare level (< 200 actors) with no menu.
- New tests: `welltest.bat` (test.bat well).

## Loot (2026-10-21, r57-r71)

- **Joiners can search loot containers and take items (checked by hand on screen).**
  Joiner held **F** ("Search Container", 4 s hold) on a dumpster: loot window
  opened with 5 items; `E` (Loot All) moved items into its inventory, and the
  host's joiner save counted them (0 -> 2) so they're server-side.
- Loot All on the joiner moved **one item per press**. Not yet compared with
  single player; might be the client waiting on each server response. Check.
- Container plumbing: `BP_LootContainer_C` (Inventory/Containers), vars
  `IsHeld`, `DurationToHold`=4, `HoldToInteractTimer`, `ContainerLooted`,
  `CurrentActor`, `LootTable`; jig `Looted?` + `RefillContainerTimerInSeconds`
  replicate to the joiner. Joiner's search goes out through its own jig
  `SERVER_ForwardInteract(container, tag, payload)` -> host
  `OnServerExecuteInteract(Option, ByActor=joiner)`. Contents come back via
  `SERVER_RequestData` / `CLIENT_ContainerDataResponse`.
- **Scripts can't fake the search.** Calling OnExecuteInteract / OpenContainer /
  OnServerExecuteInteract by hand never generates loot, not even on the host -
  the hold timer needs a real key held. loottest therefore only checks the
  network half: `LOOT RESULT joiner search request reached the host -> PASS`.
- Ground pickups: none near the test spawn (13 pickup comps, all attached or
  ownerless), so picking up off the ground is still untested.
- Interact key is **F**, not E.
- **Remote driving got workable:** `sdmp_face` (dev console, F10 opens the
  console; type with single key presses, `shift+minus` for `_`) turns the local
  camera to the nearest loot container (host also steps next to it). Camera
  can't be turned with the mouse over remote control.
- **Test runner:** `research/stage/testrunner.bat` (gitignored) - double-click
  once, then write a test name to `research/stage/run_next.txt` (e.g. `loot`,
  `loot stay`) and it runs `tools/test.bat` with it. Avoids flaky Explorer
  double-clicks.
- Client waits 480 s (was 240) for the host to be ready.
- **Deploy gotcha again:** committing `outputs/main.lua` by stagedPath pushed an
  OCT 5 copy into BOTH the repo and the game (caught by md5, fixed). Always use
  a fresh `outputs/rNN/main.lua` path and md5 both copies after.

## Building (2026-10-22, r72-r75) - joiner building fixed

- **Bug (confirmed by buildtest before the fix):** a joiner's build never
  appeared. `BuildingComponent.Event_LaunchBuildMode(DA, Replacing?, ReplacingActor)`
  is a client RPC, so only the joiner's copy of its component gets `DARef`;
  the click sends `Svr_SpawnBuild(transform)` and the host's `SpawnBuild`
  spawns `DARef.BuildActorClass` = nothing. Same gap breaks "move a build"
  (host spawns a new one instead), and `SpawnBuild` only takes the item when
  the builder is locally controlled (joiner builds would be free; it also uses
  `GetPlayerCharacter(0)` for the item lookup).
- **Fix (BD module):** joiner post-hooks `Event_LaunchBuildMode` and sends the
  build through its jig `SERVER_ForwardInteract(controller, Option1, payload)`.
  **Payload arrays (DataName/DataValue) arrive EMPTY when filled from Lua**;
  only the Guid `UID` gets through, so the message rides in it: A = "SDMB"
  new / "SDMM" move, B = FNV-1a hash of the DA path, C/D = X/Y of the build
  being moved. A new build sends a second forward whose Guid is `BuildUID`.
  Host hooks the jig forward, finds the DA by hash among loaded
  `JigsawItem_DataAsset_C`, sets the joiner comp's `DARef` /
  `ReplacingObject?` / `ReplacingActor`, and after the joiner's
  `Svr_SpawnBuild` calls `SERVER_RequestConsumeItem(jig, uid, 1, "")` on the
  joiner's jig. Controller as the actor: the player character implements
  OnServerExecuteInteract, so don't forward with the pawn.
- buildtest: joiner launches campfire build mode + Svr_SpawnBuild in front of
  itself -> host 0 -> 1 campfire, joiner sees it too. PASS.
- Not yet checked: item really used up (test has no item, UID 0), moving a
  build as the joiner.
- `testrunner.bat` gets closed between sessions; relaunch from Explorer
  (Quick access "kenshi-autopilot" -> click "dev" breadcrumb is the fastest
  route). Grant `surroundead-win64-shipping.exe` too, or the game windows are
  hidden from screenshots.

### Building verified with a real item (2026-10-22, r76-r84)
- Joiner got the host's inventory via `persist stay` (incl. DA_Tent3), then
  built it the game's way (BuildUID + Event_LaunchBuildMode + Svr_SpawnBuild):
  tent appeared on the host, host took the item (joiner 28 -> 27, Tent3 gone).
- Joiner then moved the tent (Event_LaunchBuildMode(DA, true, tent)): still
  one tent, now 300 units over. No duplicate.
- A joiner's own jig keeps items in `LocalJSIContainers` (UObjects), not
  `MainJigContainers` (empty on the client). Item UID field in container items:
  `UniqueServerID_37_C49AE0DA449ACAE3BE4633A263303B68` (Guid).
- **File commands (dev):** write `host:<cmd>` or `client:<cmd>` to
  `ue4ss/Mods/SDMPDiag/sdmp_cmd.txt`; the matching instance runs it within 1 s.
  Commands: inv, uid, buildreal, movereal, builds, jig, give. Use these instead
  of typing into game windows - remote keyboard/mouse focus between the two
  windows is unreliable (the focused game keeps the cursor).
- Closing test windows: F10, then `quit` typed as single key presses.
- Fixed: persisttest in `stay` mode re-ran its result + slot dump every second
  forever; the host crashed on quit once (UE4SS stack). Now runs once.
- sdmp_give (spawn a campfire kit by a joiner + server-side pickup) did NOT
  put the item in the joiner's inventory; ground pickups for joiners are still
  unverified. (Superseded below - scripted spawns aren't real items.)

## Ground items, Steam join (2026-10-22, r85+)

### Dropped / ground items - fixed, `test.bat pick` PASS both screens
- **Pickups spawn with replication off** (like gear). A joiner never saw
  anything dropped. Host now `SetReplicates(true)` + `SetReplicateMovement` on
  loose pickups (unattached `BP_JigPickupComponent_C` owners, play world) within
  80 m of a joiner, every 2 s (`groundReplicate`, `GROUND:` lines). Level items
  keep their identity. Verified: joiner sees the host's drops, host sees the
  joiner's.
- **How a pickup really works:** client `OnExecuteInteract` -> its jig
  `SERVER_RequestAddActorToContainer(ActorRef, ...)` (or
  `SERVER_RequestActorAddStackItem` when it stacks) -> server adds the item,
  **removes the actor's pickup component and parks the actor at 0,0,0** (item
  actors are reused, not destroyed) -> `CLIENT_AddActorToContainerSUCCESS` /
  `CLIENT_AddStackActorResponse(Success, ...)` on the picker. The parked actor
  is out of the joiner's net range, so the joiner's copy froze on the ground.
- **Fix (in BD module, `PK:` lines):** joiner post-hooks both success callbacks,
  hides its own copy (hidden + no collision) and tells the host through the
  build channel (Guid A = "SDPK", B = FNV hash of class, C/D = X/Y). Host also
  remembers every joiner `SERVER_RequestAdd*` actor (`BD.reqs`) and hides the
  joiner's newest request of that class. Component searches can't find it - the
  component is already gone by then.
- **Guid fields come back unsigned.** A negative int sent in a Guid returned as
  a large positive one, so hash compares failed. `bdGuid` now reads every
  field as signed 32-bit (`bdS32`) - also fixes building hashes / moving a build
  at negative coordinates, which only worked by luck. buildtest re-run: PASS.
- The stack path fails when the joiner's local inventory is stale (only seen
  after a scripted `SERVER_RequestDropItem`, which skips the client half of a
  real drop). The pick test gives the joiner an item type it doesn't carry.
- Picking "loaders"/magazines: they live inside another item; dropping one
  removes it and spawns nothing. The test skips them.
- Not covered by automation: the host picking up its own drop (single-player
  path, parked actor replicates). **Injected key presses don't work:**
  `InjectInputVectorForAction` fires (19 injections / 0.3 s) but the game's
  interact never triggers; `FInputActionValue` can't be built from Lua at all.
- **Hooking `BP_PlayerCharacter_C:JigMP_OnRequestDropItem` crashed the host**
  (interface function with an out param). Don't.
- **`FindAllOf` from inside a network-RPC hook came back empty** once; defer
  work out of RPC hooks with `gameDelay`.

### Steam join - host side verified, joining needs a second account
- `test.bat steam` launches the host **through Steam** (`steam.exe -applaunch
  1645820 ...`); started from test.bat directly, Steam isn't initialised for the
  game (no persona name, SetRichPresence false, 0 friends).
- Through Steam: SetRichPresence works, 85 friends, and **with the IP patch
  skipped the host listens on `SteamSocketsNetDriver`** (Steam P2P relay, no
  port forwarding).
- **SteamCore's `FSteamID` has no reflected fields** - it comes back to Lua as
  `{}` and anything taking one gets a blank id (`BreakSteamID` -> "0", friend
  rich presence / names read back empty). So lobbies and reading friends'
  rich presence are out.
- Working design: host reads its SteamID64 from `<Steam>\config\loginusers.vdf`
  (entry whose PersonaName matches, else MostRecent), sets rich presence
  `connect = "+sdmpjoin=steam.<id>"` + `status`. Friends click **Join Game** on
  the host's profile or accept the invite (**F9** while hosting ->
  `ActivateGameOverlayInviteDialogConnectString`); Steam starts their game with
  that string, `boot()` reads `[+-]sdmpjoin=` and joins `steam.<id>:7777`
  without the IP patch (`A.useSteam`).
- `config.txt`: `connection=steam|ip` (default ip until a real two-PC Steam
  join works). `join_ip=steam.<id>` + F8 also goes through Steam.
- Known gap: if the friend's game is already running, Steam reports the join
  through `GameRichPresenceJoinRequested`, a delegate Lua can't bind - they
  need the game closed when they click Join Game.

### Loot All (one item per press) - fixed 2026-10-23, see below
- The loot window's code only loads when a window first opens (fnProbe finds no
  "lootall" function before that), and only a real 4 s F hold opens one.
- In `test.bat loot` both sides now face the container, and `A.ltAuto` scans
  every 3 s; once the code is loaded it runs `lootprobe` (also a file command):
  lists the Loot All functions and traces `LT` lines for every item move and
  reply (`SERVER_RequestMoveItemToAnotherComp`, `CLIENT_MoveToIndexFailed`,
  `MC_ItemRemoved`, ...). Run `loot stay`, hold F + press E once on each window,
  then read `LT` lines.

### Stamina RPC - can't fix from Lua
- `BP_PlayerCharacter` has `Svr_ReduceStamina`; the client most likely calls it
  every frame while sprinting and the host answers each with
  `Client_UpdateStaminaUI`. Both are Blueprint calls; UE4SS only post-hooks
  those, so they can't be skipped or batched. Would need a Blueprint patch in a
  `~mods` pak. ~2 KB/s unreliable - left alone.

### Dev bits added
- Tests: `pick` (drop / pickup both ways), `steam` (host via Steam).
- Helpers: `A.press` (input injection - doesn't trigger interact),
  `A.faceActor`, `A.fnProbe`, `A.steamProbe3`, file command `lootprobe`.
- The joiner's saved inventory carries over between test runs, so later runs
  drop different items - pick tests have to choose items defensively.

## Loot All, vehicles, skills (2026-10-23)

### Loot All - fixed (host-side retry)
- Cause: the joiner fires one `SERVER_RequestMoveItemToAnotherComp` per item in
  a burst and only the first of each burst landed on the host. **Fix (`BD.la*`):** host post-hooks that request, records container ->
  player moves, and 300 ms after a burst re-sends every item still in the
  container on the joiner's own jig (index -1 first, then 1..40). The RPC's
  `ToContainer` struct is dead after the call - copy its Guid fields
  (`BD.laCopy`). Verified by hand: `LA: done, N item(s) moved on retry`.
- `ForEachUObject` freezes the game ~2 s; a loop of them got the joiner
  dropped. Removed from lootprobe; never use it in a loop.

### Joiner inventory race (test-side fix, real-play risk)
- PJ loads a joiner's save 8 s after its body appears and REPLACES the
  inventory. Anything picked up before that is lost (a combat test emptied the
  joiner once). Tests now wait for `PJ.st[pid].ready`. Real players picking up
  in their first ~8 s can still lose it - worth a guard later.
- Dying drops the joiner's inventory (game rule), and the next save keeps it
  empty - a downed test run leaves the test joiner with 0 items.

### Vehicles for joiners - fixed, `test.bat vehicle` PASS, real keys checked
- Getting in is single-player code: `Interact_GetInVehicle` attaches
  `GetPlayerCharacter(0)` to the car and the vehicle reads that player's keys.
  On a joiner that only moved a local copy.
- **Also: every joiner spawns its own copy of each vehicle** (role Authority on
  the client) on top of the host's replicated one. Joiners now hide + uncollide
  those (`VH: hid our own copy`), so only the host's cars are interactable.
- **Relay (VH, BD channel):** joiner post-hooks `Interact_GetInVehicle` ->
  "SDVE" (class hash + X/Y); host finds the car, attaches the joiner's pawn,
  `DisableMovement` + collision off. Joiner hooks its
  `InpActEvt_IA_MoveForward/MoveBackwards/MoveLeft/MoveRight/Jump_*` events
  (they fire every frame while held) and sends "SDVI" 20x/s on change + 0.5 s
  keepalive (B = W + S*2 + Space*4, C = steer*1000); host calls
  `SetThrottleInput/SetBrakeInput/SetSteeringInput/SetHandbrakeInput` on the
  real car's movement component. `ExitVehicle` post-hook -> "SDVX"; host
  detaches, re-enables walking + collision, drops them 250 by the driver side.
- Test: car moved ~3400 on the host, joiner saw it move too, got out 250 away.
  By hand: F (hold) to get in, W/S/D drove, F to get out, walking after - OK.
- `ExitVehicle` has an out param: call it as `v:ExitVehicle({})`.

### Joiners' own skills (player-0 perk bug) - fixed, `test.bat skills` PASS
- Confirmed: 10 damage to a joiner with the host's Toughness at 0.25 took 40;
  and the HOST earned the joiner's Toughness XP when the joiner got hit.
- **Fix (PK module, `PERK:` lines):** pre-hook native
  `GameplayStatics:GetPlayerController`; when the world context is a joiner's
  character (or an actor it owns) and index is 0, set index to that joiner's
  controller (`GetPlayerController(1..)` on a listen server). Skipped while the
  character is dead, so the death code's `UnPossess` still takes the old path
  the respawn handling expects (downedtest still all PASS).
- The joiner's controller copy on the host gets the joiner's real numbers:
  joiner sends PassiveSkillsComponent fields ("SDPS", one field per message,
  value*1000) and its unlocked skill-tree skills ("SDTT", bit mask over the 11
  `BP_SkillTreeAsset_C` sorted by name).
- The host copy's tech tree is never set up by the game. `AssignTechTree` with a
  nil widget does nothing; with `StaticConstructObject(/Script/TechTree.TechTreeWidget, comp)`
  it works (`PERK: set up the joiner's skill tree on the host`).
  `IsTechnologyUnlocked` on an unset tree is safe (false); reading
  `TechnologyTree:GetFName()` on it crashed the host (null object).
- XP the host-side code gives the joiner's copy (`AddXP_*` post-hooks) goes down
  to the joiner on `Client_UpdateOxygenUI` with a value below -1e6
  (k*1e6 + xp*1000); the joiner adds it with its own `AddXP_<skill>` and
  re-sends its last real oxygen. Verified with real zombie hits.
- Hook cost: GetPlayerController is called ~1500/s on the host (HUD, weather...),
  ~120/s from characters; per-object answers are cached for 2 s.
- Not covered: level-up popups etc. created from the joiner's controller copy on
  the host just fail (no local player) - fine.

### Combat - still unverified (needs hands)
- Equip works for joiners (`SERVER_ChangeActiveSlot`, key 4 = melee, 3 =
  sidearm). Melee needs RMB held + LMB; scripted swings didn't fire.
- Firearms send `SERVER_DamageEvent`; melee damage is worked out on the host
  (`Client_HitUI` / `Client_StrengthXP` come back).
- To check: `test.bat combat stay` (arms the joiner, freezes a zombie in front
  of it), then on the joiner: 4, hold RMB, click; 3, aim, shoot. Read `CB`,
  `CBDMG`, `CB RESULT` lines.

### Crafting - plumbing looks MP-ready, needs one manual craft
- Jig does crafting as server RPCs: `SERVER_RequestCraftItem(CompRef, CraftIndex,
  ConsumeUIDs, ...)` -> host `HandleServerFuncRequestCraft` ->
  `CLIENT_ItemCraftedResponse`. The joiner has 6 `ItemsToCraft`. Always-on `CR:`
  trace lines now log each request on the host and the joiner's success flag.
- With the GetPlayerController redirect, host-side crafting code running on a
  joiner's jig now resolves to the joiner's controller too.
- Couldn't click in the joiner's inventory over remote control (tabs never got
  mouse-down events; `GetMousePositionOnViewport` reads ~2x the visual scale on
  that window). Unknown whether real joiners hit this - check by hand.

### Dev bits
- Tests: `vehicle`, `skills` (test.bat + testrunner).
- File command `lua` runs `sdmp_lua.txt` (test runs only) with A, BD, PR, PJ,
  alog, safe, dnValid, className, myPawn, gameDelay in scope. Remote quit for
  both windows: `KismetSystemLibrary:ExecuteConsoleCommand(myPawn(), "quit", nil)`
  via `client:lua` then `host:lua` (pc:ConsoleCommand isn't callable).
- Other new file commands: `equipprobe`, `equipmelee`, `aimoff`, `combattrace`.
- Computer use: the game that has focus keeps the mouse. Escape (pause) in that
  window frees it; then pick a window from the taskbar previews.

## 2026-11-19 game update: UE 5.6, UE4SS v4 (fixed 2026-12-18)

- The update moved the game to **UE 5.6** (`++UE5+Release-5.6-CL-44394996`).
  UE4SS v3.0.1 never loads mods (waits forever for `DynamicClass`). Now on
  **UE4SS v4.0.0** (`tools/UE4SS-v4.0.0.zip`, official release) with
  `MinorVersion = 6` in `tools/release/UE4SS-settings.ini`. The old v3 C++ dev
  mods (KismetDebugger, EventViewer, jsbLuaProfiler) were removed from the
  game folder: they're built for v3 and would crash v4. v3 install backed up in
  `research/ue4ss-v3-backup/`.
- Renames in the update, all fixed in main.lua:
  - inventory class `BP_JigMultiplayer_C` is now
    `/Game/JigSInventory/Jigsaw/Components/BP_JigComponent.BP_JigComponent_C`
    (the pawn property is still `BP_JigMultiplayer`). Every Jig hook had been
    failing silently (LA/PK/CR/BD forward = false).
  - pawn property `HungerThirstComponent` is now `Hunger&ThirstComponent`
    (use `pawn["Hunger&ThirstComponent"]`). Also fixes the joiner's hunger and
    thirst HUD sync.
  - the well's Drink is now `Jig.InteractOptions.Option2` (test only; real
    players pick it from the menu).
- pick test gives the joiner a campfire kit first if an earlier test (downed)
  left it with nothing to drop.
- Suite 10/10 PASS on 0.1.1-beta. Combat and crafting still need the hand
  playtest in `docs/PLAYTEST-beta.md`.

## Clothes, combat probing, hook failure log (2026-12-18, later)

- **Joiners lost clothing they put on.** The server's
  `MC_AttachClothing(slot, mesh)` reaches the joiner, then the joiner's own
  copy of the equip code runs a second `MC_AttachClothing(slot, nil)` locally
  and empties the slot. Host and others still saw it; the joiner saw itself
  undressed (also for clothes loaded from its save). Fix `CS.keepClothing`
  (client, in the MC_AttachClothing hook): when a Clothing_* slot is emptied
  while the pawn's replicated `Clothing*Equipped?` / `BodyArmorEquipped?` flag
  is still true 600 ms later, put the last mesh back. `CS: kept ...` lines.
  New test `cloth` (in the suite): joiner picks up a jacket; both sides check.
- **HOOKFAIL**: `RegisterHook` is wrapped to log each failing path once. After
  a game update, grep `HOOKFAIL` first. Door classes fail once on the first
  try (not loaded yet) and succeed on the retry - expected.
- Joiner save meta: hunger/thirst were not saved since the rename (now
  `Hunger&ThirstComponent_*` keys; old `HungerThirstComponent_*` keys still
  load). `LevellingComponent` is on the controller, not the pawn, so level/XP
  were never in that meta; left that way on purpose (the joiner's client owns
  its XP).
- Zombie `Event_XP` no longer exists (hook removed from the combat trace).
- **Combat, scripted:** Enhanced Input injection works on the joiner
  (`InjectInputVectorForAction`; IA_Jump jumps). Combat actions live in
  `/Game/Input/Combat/` (IA_Aim, IA_PrimaryAction, IA_Shove...). Injecting
  IA_Aim every frame fires Started+Completed each time, so the aim stance
  flickers; `Event_MeleeAim()` gives a steady stance (`InMeleeStance? = true`),
  but IA_PrimaryAction and `Event_Fire()` then still start no swing (no
  Svr_Montage). Melee damage is done in the weapon (`BP_MeleePickup_C`
  `Jig_OnMontageNotify -> MeleeTrace -> HitBody`), so it needs the real attack
  montage. Still a hand check. Joiner weapons: give them by spawning the pickup
  next to the joiner and having the JOINER pick it up; picking up for it on
  the host (`OnServerExecuteInteract`) doesn't add anything.
- `lua` file command env now has `gameLoop`.
- **Zombie swings on joiners broke with the 2026-11 update**: `AttackMontage`
  (array of montages) became `AttackMontages` (array of
  `Struct_AnimPossibility {Animation_4_..., Possibility_5_...}`, weighted pick in
  the new `PlayAttackMontage`), so joiners saw zombies stand next to them doing
  nothing while the host saw them attack. `zaList`/`zaMontage` read both
  layouts. Client copies also zero the new `AttackDamage`. Walking/running was
  fine on both sides (velocity + AnimBP `Speed` replicate). zombietest: 14 of 14
  host swings mirrored.

## Quests / story research (2026-12-18)

- Quests use the Narrative plugin (`/Script/Narrative`). Each
  `BP_PlayerController_C` has a `NarrativeComponent`; it is server-run and
  replicates to its owner: `joinerComp:BeginQuest(cls, None)` on the host made
  the quest show up in the joiner's own list.
- Bounties: `BP_BountyQuestManager_C` (full name says
  `BP_LaptopEventManager_C_1`) `CallRandomEvent()` begins the quest on the
  HOST's component only (`Quest_Bounty_ClassifiedContainer004_C`). So world
  quests are host-only today.
- Narrative has parties: `/Script/Narrative.NarrativePartyComponent`
  (`AddPartyMember(NarrativeComponent)`, `GetPartyMembers`, leader...). Added
  at runtime to `BP_SurroundeadGameState_C` with `AddComponentByClass` +
  `SetIsReplicated(true)`, both players added, `party:BeginQuest(...)` -> both
  players see it via `comp:GetParty():GetAllQuests()`. Not yet known: whether
  the journal/markers UI shows party quests, and how party tasks progress.
- Quest givers (`BP_QuestGiver_SettlementOfficer_C` < `BP_QuestGiver_C` <
  `BP_MasterQuestObject_C`) are Jig MP interactables with a `Dialogue` class.
  Scripted `OnExecuteInteract` from the joiner does nothing; needs a real E
  press to check.
- **Crashes, don't repeat:** `joinerComp:BeginDialogue(officer.Dialogue, None)`
  from the host (access violation); reading every property of a quest
  instance with reflection.
- The `sdmp_lua` env has no `UEHelpers`; find the GameState with
  `FindAllOf("GameStateBase")`.
- **Shared quests (QP module, host).** While co-op runs the host adds a
  `NarrativePartyComponent` to the GameState and puts every player's
  NarrativeComponent in it. `NarrativeFunctionLibrary:GetNarrativeComponent`
  is hooked: the pre hook records the caller's class, the post hook returns
  the party (UE4SS: a value returned from the post hook replaces the return
  value) for `QP.forParty` callers - names with Laptop/Bounty/Quest/Journal,
  but not Trader/Giver/Dialogue/BP_PlayerCharacter_C. So bounties and laptop
  events begin straight in the party (start events run once: no duplicate
  markers/loot spawners), the host's journal shows party quests, and the
  joiner's journal does too (client returns its replicated party when it has
  quests). Moving a quest after it began (BeginQuest on the party + ForgetQuest
  on the host) DOUBLED the markers/spawners: don't.
- Party quests are saved every 10 s to `sdmp_party_quests.txt` (quest class
  path | current state ID) and restarted from that state when the party is
  made again. One file, not per save slot. `sdmp.ps1` deletes it before test
  runs.
- Quest givers: the settlement officer's dialogue starts its bounty with the
  `Quest_Event_RandomBounty_C` event, which calls the bounty manager, so it
  lands in the party too. Checked by running that event for the joiner's
  component on the host: party 0 -> 1, joiner/host own lists unchanged.
- **Quest rewards (0.1.4).** Narrative events default to
  `PartyEventPolicy = Party` (0): on a party quest the reward ran once and the
  XP went to one player. `QP.rewardsForAll` sets `AllPartyMembers` (1) on every
  `Quest_Event_RewardPlayerXP_C` / `Quest_Event_RewardGiveItem_C` it finds
  (every 2 s on the host), so the reward runs per member. A joiner's level
  lives on the joiner's own client, so the host-side `AddXP` on their
  controller copy does nothing they see: `PK.rwHook` (post hook on the XP
  reward's `ExecuteEvent`) sends the amount down the oxygen carrier with
  k = 90 (`PK.LVK`); the joiner runs `LevellingComponent:AddXP(xp,false,{})`
  then `Event_levelBar()` (AddXP alone only fills `BufferXP`; levelBar applies
  it). The `quest` test now finishes the party quest and checks the joiner's
  XP went up. Item rewards per member are set the same way but untested.
- **Dead bodies on the joiner's screen (0.1.4).** After a death + respawn the
  old body fell through the ground forever on clients (host has it lying in
  place, `PlayerDead?` true; the client copy stays in MovementMode 3). The
  client ghost sweep (`dnGhostSweep`, every 250 ms) remembers each player
  body's last non-falling spot; a dead body falling 4 m below it is put back
  there and gets `CharacterMovement:DisableMovement()`.
- Seen once in a suite run (zombie test, 2026-12-18): the joiner crashed about
  a second after respawning and being moved next to the host (access
  violation, stack all ntdll). Three forced death/respawns with a call trace
  on did not reproduce it. Watch for it in playtests.
- Open: whether the
  journal/compass/map markers look right for party quests needs eyes; party
  task progress by the joiner (e.g. joiner loots the classified container)
  untested. New test `quest` (in the suite).
- `main.lua` is at Lua's 200 top-level locals limit: new modules go inside
  `do ... end` (export through a table such as `CS.QP`). Breaking the limit
  means "too many local variables" in UE4SS.log and no mod at all.

## Joiner quest HUD, big zombies (2026-12-18, later)

### Joiner quest HUD
The joiner never had `BP_CustomNarrativeDefaultUI_C` (the "Quest started"
popup, quest tracker and dialogue window). On the host it exists and is bound
to the host's NarrativeComponent. `QP.clientTick` makes one on the client with
`WidgetBlueprintLibrary:Create(pc, cls, pc)` and AddToViewport. Then it calls
`Bind To Component` twice: first with the joiner's own component (dialogue and
personal quests), then with the co-op party (shared quests). Last, it puts the
joiner's own component back in `ui.NarrativeComponent`, so the dialogue buttons
talk to it.

Calling it as `ui["Bind To Component"](ui, c)` does nothing. Fetch the
UFunction with StaticFindObject(".._C:Bind To Component") and call it with
`fn(ui, c)`.

GetNarrativeComponent now returns the party for these callers, on both
machines, whenever the party has quests in progress:
- `Journal_QuestsUI_C`
- `BP_PlayerCharacter_C`, except while that player is in a dialogue

Quest sources (Laptop/Bounty/Quest) still route to the party on the host only.
The quest test's client RESULT now also needs `questHUD=true`.

### Big zombies
`BP_ZombieBoss_C` (all the Boss/Types classes) derives from BP_MainEnemy_C,
not from BP_MasterZombie_C. It has `AttackMontage` (an array of montages) but
no `AttackMontages`, no `AttackSound`, no `IsDead?`, and its AttackDamage is a
struct.

Reading a property the class doesn't have returns a garbage object, not nil.
Passing that object to PlaySoundAtLocation crashed the joiner
(EXCEPTION_ACCESS_VIOLATION reading 0xffffffffffffffff) about 1 s after any
boss swing near them. That crash already happened with the old code, because
BP_ZombieBoss_Military_Small_C spawns naturally.

The zombie mirror code now checks every property per class with
`zaHas(z, name)` before reading it. `CS_allZombies()` covers both the
BP_MasterZombie_C and BP_ZombieBoss_C families.

Verified: a spawned Juggernaut next to the joiner, with 651 of 651 host swings
mirrored, no crash, and the swings visible on the joiner's screen.

How to find a crash like this: from a probe, set a `debug.sethook` call hook
that appends the caller's line number to a file before every C call, flushing
each time. The last lines in the file show the Lua line that made the fatal
native call.

Suite 2026-12-18 11:15: 11 of 12 passed. `cloth` failed once: the host didn't
see the joiner's jacket. The joiner equipped it in the same second as the
host's 15 s "player joined" clothing resend. A rerun passed. This race is
probably real (equipping exactly when the resend goes out); a fix would be to
skip the resend for a slot whose mesh changed in the last couple of seconds.

## Tutorial together, joiners follow map changes (2026-12-18)

The tutorial is its own map, TutorialWorld. The main menu's Tutorial button
opens it, and leaving through the pause menu (`PauseScreen_C:ReturnToMenu`)
or the end spot (`BP_EnterTeleporterAreaTutorial_C`) goes back to
PersistentLevel and its menu. The game opens these maps with a plain
OpenLevel, which stops the listen server and drops joiners.

The tutorial itself is level-placed `TutorialArrow_C` signs. They don't
replicate (each machine has its own copy) and are triggered by overlaps, so
they work for both players.

- **Host (`A.hostMapWatch`, play mode only).** If the world changes during
  continue, ingame or serving and the new world has no NetDriver, the host
  opens the same map again with `?listen` and runs the hosting steps again.
  `hostListen(map)` now takes a map name.
- **Joiner, in the playing step.** If `World.NetDriver.ServerConnection` is
  gone for 5 s, the joiner shows "The host changed maps - rejoining...", hops
  through Entry and connects again. On a rejoin the connect step allows 8 min,
  so the host has time to sit in the menu.

Verified with two copies:
1. Menu.
2. A plain OpenLevel of TutorialWorld (what the button does); the host
   re-listened.
3. The joiner joined the tutorial.
4. A plain OpenLevel of PersistentLevel; the joiner rejoined by itself.
5. The host pressed Continue; the joiner got its pawn next to the host in the
   valley.

New Game from the menu is still untested: if it changes maps, the same watch
covers it.

Teleporting the host straight into the tutorial's end zone with
`K2_SetActorLocation` killed it (dead pawn, black screen). Don't use that to
test the exit.

- **Dev flag.** `-sdmpdev` allows `sdmp_lua.txt` probes in a real co-op
  session (`-sdmpplay=host|join:IP`), not only in `-sdmpauto` test runs.
- **Calling a BndEvt__ button event from Lua crashes** (writing 0xffffffff).
  Use real functions such as ReturnToMenu, or OpenLevel.

## Crawlers in the ground on the joiner (2026-12-18)

Each machine rolls its own zombie archetypes at spawn (BP_MasterZombie_C
`*ArchetypeChance`, `Archetype_Crawler`). So the same zombie could crawl for
the host and walk for the joiner, or the other way round.

What makes a crawler:
- capsule half height 40 instead of 75
- AnimBP `Movement Blendspace` = `/Game/AI/Zombies/CrawlerAILocomotion`
- mesh relative Z -32 instead of -75
- slower speeds

`Crawler?` stays false on crawlers, so don't use it.

On a joiner, movement smoothing also pulls the mesh back to
`BaseTranslationOffset` (-75), so even a joiner-side crawler sat 43 units in
the ground.

The fix uses the swing signal (`AnimRootMotionTranslationScale`), whose
thousands digit now also carries the host's state:
- 1000 = walks, 3000 = crawls, 0 = not marked yet.
- The host marks every zombie once a second (`zaHostMarkCrawlers`), and its
  swing hook keeps the digit.
- Joiners read only `code % 1000` for swings.
- `zaSyncCrawl` copies the capsule, the blendspace and the base/mesh offsets;
  `zaCrawlerFeet` keeps the mesh at -(hh-8).

Live check: 44 of 44 zombies near the players matched host and joiner, by
crawl state, blendspace and feet height.

Helpers defined above `local function dnValid` (line ~2700) can't call it,
because it's a later local. Use `ZA.ok` in the ZA helpers.

## Content audit as the joiner (2026-12-18, 0.1.5)

Every interactive class on the map (host count): 19 `BP_TraderMaster_C`,
~2900 `BP_LootContainer_C`, 74 lockpick containers, 13 tool lockers, 21
`BP_LockedDoor_C`, 10 `BP_CraftingStation_C`, 1 power generator, 2 lab
generators, 4 radios, 2 sleeping bags, 1 quest giver, 6 safe-zone triggers.
Not replicated: sleeping bag, generators, tool lockers, locked doors (DR).

- **Traders / quest givers (NPC module, in BD).** A joiner's F runs the NPC's
  `OnExecuteInteract` on the joiner's copy, which starts the dialogue on the
  joiner's own NarrativeComponent; dialogues only start on the server, so
  nothing happened. Client hook on `OnExecuteInteract` (BP_TraderMaster_C,
  BP_QuestGiver_C, BP_MasterTrader_C) sends BD.DLG (class hash + location)
  through the Jig carrier; host runs `joinerComp:BeginDialogue(npc.Dialogue, {})`
  (`{}` play params; nil crashed). Choices go up by Narrative's own
  `ServerSelectDialogueOption`. "What are you selling?" makes the joiner's
  copy call the trader's `OnExecuteInteractDialogue`, which forwards to the
  host's `OnServerExecuteInteract(ByActor=joiner)`: the shop opened on BOTH
  screens. While that runs on the host, `PK.forceI` points
  GetPlayerController(0) at the joiner -> shop only on the joiner
  (`BP_Inventory_C`, trader stock and currency visible).
- A scripted F (`A.press("IA_Interact")`) reached the trader but not the
  settlement officer (aim); calling `OnExecuteInteract` directly worked.
- Officer intel costs 2500 cash (`Quest_Event_RandomBounty_C` on NPC node 1);
  untested with cash.
- `BP_ShakesConesTrader_C` (ice-cream truck) was in a different place on the
  joiner than on the host in one session.
- **Generators:** `BP_PowerGenerator_C` / `BP_LaboratoryGenerator_C` ran only
  on the presser's machine (needs a gas can, `TurnedOn?`). The joiner's F is
  now also sent with `SERVER_ForwardInteract(gen, tag, {})`; the host's
  `OnServerExecuteInteract` runs with ByActor=joiner. The generator's look on
  the joiner's copy is not synced.
- Crafting stations already reach the host. Radio and sleeping bag are local
  (music; sleep shows `SleepingUI`, `BedComponent.GoToBed/SetSpawnPoint`; time
  of day follows the host anyway).
- **Lockpick safes / tool lockers (0.1.6).** The joiner's lockpick game
  (`LockpickUI_C`) and F-hold run on its own copy and end in `OpenContainer`
  there: no loot (no authority) and the host never heard of it. Client hook
  on `OpenContainer` (BP_MASTER_PicklockContainer_C,
  BP_MASTER_ToolRequiredContainer_C) sends BD.OPEN; the host sets
  `CurrentActor` = joiner and runs `OpenContainer()` with `PK.forceI` -> the
  server fills it and the contents land in the joiner's open loot window
  (seen: 2 items + "[E] Loot All"); the host's screen stays clear. The host
  doesn't re-check the tool/lockpick: the joiner's own copy did.
- **Cloth flake fixed (0.1.6).** The "player joined" clothing resend queued a
  snapshot of each slot and drained it over the next second; a joiner who put
  on a jacket in between was sent back the old mesh. `clothingDrain` now reads
  the slot's mesh at send time. cloth 3/3 after.
- Suite on 0.1.6: 11/12 first run; `downed` failed once because a zombie
  downed the joiner again right after the revive (test timing). Two reruns
  passed.
- Probe env now also has `PK` and `DN`.

## Ice-cream truck and generators on the joiner (2026-12-18, 9900K)

- **Ice-cream truck.** `BP_ShakesConesTrader_C` (a `BP_TraderMaster_C`) is not
  level-placed: each machine spawns it at runtime in PersistentLevel at its own
  random spot (seen host -29048,-6390 vs joiner 140643,116749). The host finds
  the NPC a joiner talks to within 600 units of where the joiner saw it
  (`NPC.rx`), so talking to the truck as a joiner failed.
- **Generators.** Level-placed (`BP_LaboratoryGenerator_C_1/_2`,
  `BP_PowerGenerator_C_1`), same names on both machines, not replicated.
  `Event_TurnOn(Interactor)` works on the joiner's own copy: lab generator
  turns on its 15 light switches and 4 sliding doors and the sound. The power
  generator needs `GasAdded?` and `ItemUsed?` set first (it checks the gas and
  the police generator key on the pressing machine).
- **Fix (`WS`, above `PK = {`).** The host sends each joiner, every 10 s, on
  the oxygen carrier (k = 91..95): truck X, Y, Z, yaw*100 (offset 500000) and a
  bit mask of generators that are on (sorted by object name). The joiner moves
  its truck with `K2_SetActorLocationAndRotation` when it is more than 50 units
  off, and runs `Event_TurnOn` on any generator that's on at the host but off
  here. Turning off isn't synced (the game has no off for the power one).
- Checked live: the joiner's truck was moved back to the host's spot within
  10 s after a probe moved it away; a lab generator the host turned on came on
  for the joiner 8 s later. `skills` and `quest` (same carrier) still pass.
- Suite on this PC needs a survival save: with none, the game starts in the
  tutorial and every test times out at the menu.
- Suite here (first run on the 9900K): 10/12. `pick` failed once (the joiner's
  pickup came back `CLIENT_AddStackActorResponse(false)`; the fresh joiner has
  no backpack) then had nothing to drop. `build` passes but the joiner crashes
  in UE4SS when it quits right after the result (same address both runs).

## Sleeping together (2026-12-18, 9900K)

- A sleeping bag (`BP_SleepingBag_C`, `BedComponent_C`) runs
  `GoToBed(SleepTime=1930, WakeupTime=630)` on the presser's machine only. It
  shows `SleepingUI_C` (Sleep / Don't sleep). Sleep
  (`BndEvt__Button_60_..._OnButtonClickedEvent`, callable from Lua without a
  crash) fast-forwards that machine's sky to 6:30 in about 2 s, then `Exit`
  closes the screen. A joiner's sky follows the host's, so a joiner's sleep
  snapped straight back.
- Mason's call: time only moves when both players sleep. `SL` (above
  `PK = {`): in co-op, lying down hides the Sleep button and shows "Waiting
  for your partner to lie down too...". A joiner tells the host (`BD.SLEEP`, B
  = 1 in bed / 0 got up, on `Exit`). When the host and every joiner are in bed
  the host presses its own Sleep and, 3 s later, sends oxygen-carrier slot 5;
  joiners call `Exit` on their sleep screen. Solo hosts are untouched.
- The `GoToBed` post-hook never fired; a pre-hook plus 600 ms delay does.
- `WS` and `SL` are globals: the main chunk hit Lua's 200-local limit
  ("too many local variables").
- Checked live: host in bed alone for 8 s, time didn't move; joiner lay down,
  host slept, both skies at 6:51 3 s later and the joiner's screen closed.
  door / skills / quest still pass.

## First-time joiner had no clothes (2026-12-18, 9900K)

- A joiner with no save spawned naked: the game only dresses the host's own
  character on New Game, and `SetStartingItems` does nothing for a joiner (with
  or without `SpawnStartingItems?` / `NewGame?` set). No clothes means no
  pockets, so every pick-up was refused (`CLIENT_AddStackActorResponse(false)`).
  On the old PC the test joiner had a save, which is why nobody saw it.
- Fix (`PJ.giveKit`): 8 s after a joiner with no save (or one who died) gets a
  body, the host puts DA_OrangeShirt / DA_BlackHeavyJeans / DA_Boots1 into
  clothing slots 5 / 7 / 8 with `Generate_AddNewItemToContainer(uid, da, 1, out, out)`,
  filling only empty slots. That puts them in the inventory but not on the
  body, so it then does a `PJ.save` + `PJ.load`; the load runs the game's own
  equip and the clothes show on both screens.
- `AddNewItemSomewhere` (10 params) drops clothes into container 22, not the
  clothing slots. Reading `pawn.Clothing_Torso.SkeletalMesh` from a probe
  crashes UE4SS v4; use `:GetSkeletalMeshAsset()`.
- The pick test now counts a picked-up weapon worn on the body as picked up.
- To test as a first-time joiner, delete
  `ue4ss\Mods\SDMPDiag\sdmp_save_SDMP-<PC>-<user>.txt` first.

## Joiner crash after the build test (2026-12-18, 9900K)

- Test-only. The host wrote "done" while the joiner's 5 s delayed campfire
  check was still queued; the joiner quit with it pending and crashed in UE4SS
  (same address every time). Placing a campfire and then the host quitting,
  by hand, did not crash. The host now waits for the joiner's `build2` phase.

## Suite fixes (2026-12-18, 9900K)

- **pick after persist:** persist points the joiner's save at the host's
  inventory, so later tests had a joiner carrying copies of the host's items
  with the *same item ids*; picking up the host's dropped rags onto that
  cloned stack was refused (`CLIENT_AddStackActorResponse(false)`). Persist
  now stops saving the joiner and deletes its save when it finishes.
  Stacking a pick-up onto a stack the joiner really owns is NOT covered by any
  test yet: it is on the hand playtest list.
- **cloth (and well/skills/vehicle waits):** `A.settled(cp, pid)` replaces the
  old "loaded" check, which counted "no id from the joiner yet" as loaded, so
  the jacket went on before the save loaded and the load then wiped it.
  Real-play side effect to know about: anything a joiner picks up in roughly
  the first 10-15 s after spawning, before their save loads, is replaced by
  the save.
- **loot:** the host checked for the joiner's search request at a fixed tick,
  sometimes a second before the joiner sent it. Now waits up to 15 s.
- **vehicle:** the saved game now starts both players at a spot where the
  joiner's right side is blocked; a car parked there barely moved (3-7 units).
  It parks 400 to the left now (`A.vhSide`). All nearby trucks had fuel and
  health, so it wasn't the car.

## Early pick-ups kept across the save load (2026-12-19, 9900K)

The host notes what a joiner's fresh body holds once all 22 containers exist
(`PJ.base`, by pawn address). When the save loads, whatever the body gained
since (`PJ.extras`, by item type and count) is added back on top with
AddNewItemSomewhere 1.5 s after the load. Checked by hand: 2 rags picked up
before the load were still there after it. Stacking: the pick test already
picks rags onto the rags every fresh joiner starts with; it works, no crash.

## 0.1.7-beta released (2026-12-19)

First public build. Nexus: https://www.nexusmods.com/surroundead/mods/220
(author koopzy, tagged AI-Generated content + media, mod manager download
off since the zip extracts into Binaries\Win64). Discord: release post plus
a separate @SurrounDead ping in Koop's Mods #surroundead-releases. Not yet
played by two people on two PCs; the Discord/Nexus bug reports are the
playtest now.

## F7 reload loop under Steam (2026-12-20, 0.1.8-beta)

Mason's first real try of 0.1.7: F7 reloaded the main menu forever. Cause:
when Steam starts the game (always, for players), the game's Steam
networking is on (GameNetDriver = SteamSockets.SteamSocketsNetDriver,
fallback IpNetDriver) and neither our IpNetDriver patch nor the stock
SteamSockets driver can listen: the ?listen reload comes back with no net
driver, and hostMapWatch (0.1.2) reopened it forever. Our tests never saw it
because they start the exe directly, where Steam doesn't initialise.
Reproduce: `steam.exe -applaunch 1645820 -sdmpplay=host -sdmpdev`.
`-nosteam` in the Steam launch options fixes it (checked: hosting listens).
0.1.8: startPlay refuses with an on-screen message telling the player to add
-nosteam when A.steamUp() is true, and hostMapWatch gives up after reopening
the same map twice. Note: games this app starts directly write to the Claude
app's virtualised LocalAppData (Packages\Claude_...\LocalCache), so a
Steam-started game here shows different saves; that's not -nosteam.
Open: get IP or Steam-sockets hosting working without -nosteam.

## Co-op without -nosteam (0.1.9-beta)

Root cause, confirmed: with Steam networking on ([OnlineSubsystemSteam]
bUseSteamNetworking, default True in the game's config), SteamSockets takes
over the default socket subsystem and the IpNetDriver can't listen.
`bUseSteamNetworking=False` in the user Engine.ini
(%LOCALAPPDATA%\SurrounDead\Saved\Config\Windows\Engine.ini) fixes it; Steam,
the overlay and achievements still work. A.steamNetSetup() writes it at every
mod load. The game deletes that file during startup after the engine reads it
(seen with the real, Steam-started game), so a marker in the mod folder
(sdmp_steamnet.txt) says we've written it before; without the marker,
F7/F8 show "restart the game once". Tested: Steam-started host listens; host
and joiner both with Steam on (steam_appid.txt next to the exe, removed
afterwards) joined fine. A Steam-on host did not accept a Steam-off joiner (likely the
unique net id types differ; reverse not tested), so both players need the
same setup: players who added -nosteam for 0.1.8 should both keep it or both
remove it.
With Steam on the game uses a different save folder (Load list empty for
saves made without Steam) - the game's behaviour, not ours.

## Joiner stuck behind the main menu (0.1.10-beta)

Nexus bug on 0.1.9 (two PCs, no log): the joiner loads in, both players see
each other, but the main menu (Continue...) stays on the joiner's screen and
they can't move. Cause, reproduced on one PC: a joiner also loads the
MainMenu level script (`MainMenu_C` in /Game/Levels/MainMenu), and it stays
live all game with input enabled. Its "PRESS ANY KEY" prompt comes up while
the joiner waits for the host to hand over a body (8 s or more); a key
pressed there runs `Event_KeyDown` -> `CreateMenu`, which puts `MenuWidget_C`
up with the mouse cursor on, one more copy per press. The join step only
removed one menu (and the automated client never presses keys, so tests
never saw it). Fix: on a joiner (AutonomousProxy pawn, not host),
pressAnyKeySweep runs every 250 ms, removes every PressAnyKey prompt and
every MenuWidget_C in the viewport, and runs fixInput2 when it removed a
menu; the join step removes every copy too. Check: file command
`client:menukey` presses the key twice and logs `MENU RESULT ... PASS`.

## Joiner driving: under the car, laggy (0.1.10-beta)

Mason, playing 0.1.9: driving looks buggy, the character shows under the car
and it lags. Measured: the host attached a driving joiner with
`K2_AttachToActor(car, snap)`, so the character's middle sat exactly on the
car's origin (floor level, dz=0) on both screens, legs under the car. The game
seats a driver on the vehicle's `PlayerLocation` scene component (on
VehicleMesh, rel 30,-44,172 on the pickup). The host now attaches joiners to
that component (fallback: the old snap). A host driving is seen in its seat by
the joiner already. vehicle test has a new `VT RESULT joiner sits in the
driver seat` line (0 from the seat).
Lag: the joiner's steering goes to the host and the car comes back, so every
input costs a full round trip; nothing on one PC can show that. What we cut:
a released key used to keep counting as held for 0.15 s plus a 50 ms poll
(~0.2 s of extra throttle/steering); now 0.1 s and a 20 ms poll. The car
replicates at NetUpdateFrequency 100 with Chaos physics replication; on one
PC the joiner sees it move every frame. Still open: client-side prediction
for the joiner's car, if real two-PC play still feels late.
cloth test is state-dependent: when the test joiner's save starts out wearing
a shirt (the starting clothes), the test takes it off and the picked-up jacket
lands in the bag (slot 22) instead of the torso slot -> FAIL. From the other
state (no shirt) it passes on both 0.1.9 and 0.1.10. Test-side, not fixed.
Released 2026-12-21 on Nexus as the main-file update of 0.1.9 (0.1.9 archived,
mod version 0.1.10-beta, changelog on the Logs tab). Built from this branch
before PR 2 was merged.

## Pop-in and empty inventory for joiners (0.1.11-beta)

From a player report (version unknown): characters and clothes pop in, the
inventory starts empty.

- **Partner deleted past 150 m.** Player characters used the default network
  range. Out of range the partner's character was destroyed on the other
  screen and re-created on return with no clothes at all, because clothes only
  travel by multicast. `CS.keepRelevant` (host, every 1 s) now sets
  `bAlwaysRelevant` on player characters, their attached `*Pickup` gear and
  the car they sit in. Test: `apart` (host goes 400 m away and back; the
  joiner must keep the same character, clothes and gear). In the suite.
- **Joiner's things came ~13 s after they had a body.** The host waited 8 s
  from when the joiner's id arrived, and the joiner sent the id only every 5th
  tick. Now the id goes every tick and the 8 s count from when the host first
  saw the body (`PJ.bodyAt`): 3-5 s after the joiner has a pawn.
- `PJ.hostTick` clears `loadAt/readyAt/kitAt` on a new body. A `readyAt` left
  from the old body marked the new one ready with 1 item in it.
- Suite 2026-12-21: 12/13. `cloth` failed the known way (test took the shirt
  off first, jacket landed in slot 22). An earlier run failed `skills` with
  the joiner at ~2.6 health; it passed on 3 later runs. Damage carried over in
  the save from the test before is likely, not proven.
- **Open: a load can end one item short** ("now has 28 items (save had 29)",
  "2 (save had 3)"). In logs back to 2026-12-18, so not from this change.
  Which item goes missing is not known yet.

Released 2026-12-22 on Nexus as the main-file update of 0.1.10 (0.1.10 archived).

## Joiner's walking stutter (0.1.12-beta)

**Cause.** `BP_PlayerCharacter`'s `CapsuleComponent` has component replication
on. The capsule is the root, so its `RelativeLocation` is the character's
position, and the host was sending it as a plain property on top of the
character movement system. The movement system leaves the owning player's own
position alone; the plain property doesn't. Every update put the joiner back to
where the host last had them, with velocity untouched. That's why it never
showed up as a server correction, and why trusting the client didn't help.

**Fix.** `CS.capsuleFix` (host, every 1 s) turns `bReplicates` off on the class
default's capsule, for characters spawned later, and calls
`SetIsReplicated(false)` on capsules that already have it on. Only the host
needs it. `ReplicatedMovement` still carries positions to everyone else.

**Measured** (joiner walking in a circle, 60 fps, about 4 s of steps):

| | Steps put back | Distance covered vs speed |
|---|---|---|
| Capsule replication on, no lag | 70 | 64% |
| Off (switched live, same session) | 0 | 100% |
| On again | 66 | 65% |
| Old build, lag relay | 49 / 54 / 38 | 84 / 92 / 75% |
| Fixed build, lag relay | 20 / 2 / 1 / 0 / 0 / 0 | 88 / 98 / 99 / 100 / 100 / 100% |

The relay was 40-60 ms each way with 1% loss. The 20 was nearly all one freeze
of about 0.3 s. It didn't come back in the next five walks. Probably the
joiner bumping into a wall: those walks were in a small room, and walking into
a wall reads the same way. Three outdoor walks over the relay: 62 / 57 / 61
put back on the old build, 0 / 0 / 0 on the fixed one.
At 30 fps the old behaviour was much weaker (5 steps), which fits the old notes.

- Test: `walk`, first in the suite. The joiner walks and counts short steps at
  60 fps, then each side checks it has the other in the right spot. It fails
  with the fix off (29% of steps) and passes with it on (0%).
- `tools/lagrelay.py <listen> <target> <one-way ms> <jitter ms> <loss %>` sits
  between the two games. `lagrelay.py 7778 7777 40 20 1`, then start the joiner
  with `-sdmpplay=join:127.0.0.1:7778`.
- `Flashlight` and `SpringArmFlashlight` on the player also replicate
  themselves. Not looked into; they don't move the character.
- A host started with `-nullrhi` never gets past the main menu step, so it's no
  use for tests.
- Suite 2026-12-23: 14/14, `cloth` included.

Released 2026-12-23 on Nexus as the main-file update of 0.1.11 (0.1.11 archived,
stutter line taken out of the known issues). Built from claude/walking-stutter.

## SurrounDead 0.8.0c (build 27632406, 2026-12-23) and 0.1.13-beta

The game updated from build 26730515. 0.1.12-beta still worked on it: suite
13/14, `cloth` failing the known way. A pak index diff shows 372 changed files,
among them BP_PlayerCharacter, BP_MasterZombie, BP_ZombieBoss, MenuWidget and
BP_VehicleMaster. The old exe, pak and saves are kept in
`C:\Users\mason\dev\surroundead-builds\26730515`, with `pakdiff.py` next to it
(lists added, removed and changed files between two paks).

**Fixed**

- **Bunker doors stayed shut for the joiner.** They're opened by a
  `BP_BunkerScanner`, which reaches the host and calls `CallInteractOnObject` on
  the doors it's linked to. The doors don't replicate, so only the host saw them
  move. Seen on `BP_DoubleBunkerDoor_C` on 0.8.0c; the mod never listed those
  doors, so older versions most likely had it too. Now in `DR.classes`:
  DoubleBunkerDoor, LargeBunkerEntrance, LargeBunkerEntrance_Small (its own
  class, not a child) and the new BunkerGarageDoors.
- **Zombie sizes differed.** New in 0.8.0c: `RandomScale` gives each zombie mesh
  a random width and height, rolled separately on each machine. The host's size
  now rides in the swing signal (`AnimRootMotionTranslationScale`), next to the
  swing and the crawl flag. That float was already in use, so anything else that
  needs to go in it must go through `ZA.pack` / `ZA.unpack`.
- `Buildable_GarageDoor2_C` (the new taller garage door) added to the door list.
  Powered, it opens and closes for both when the joiner uses it, same as the
  old one. Garage doors do nothing without power.
- **`cloth` test.** Right after taking a shirt off, a picked-up jacket goes in
  the pocket (slot 22) or is refused, never on. The host's own character is
  refused the same way, so it isn't a joiner problem (not checked without the mod). A jacket goes straight on for a joiner who loaded in with
  no shirt and that pocket full, so the result depended on what the last run left
  in the save. `sdmp.ps1` now starts it from a kept joiner save in
  `research/stage/fixtures/cloth` (not in git) and puts the old save back after.
  To make that copy on another PC: with both games up, take the joiner's shirt
  and jeans off, have them pick up one jacket (it goes to slot 22), `PJ.save`
  them right then, and copy the .sav and `sdmp_save_*.txt` there. The save should
  say items=2 (boots and jacket). Copying the save a failed `cloth` run leaves
  behind did not work: it said items=4 and the test failed from it.

**Checked, fine:** the joiner can start the seasonal trader's dialogue (the
host starts it like for any BP_TraderMaster).

**Looks like the game, not us (0.8.0c):** both scanners by the new bunker
garage doors (BP_BunkerScanner_C_2 and _9) have an empty link, and using the
keycard-free one as the host opens nothing. BP_BunkerScanner_C_3 at the small
entrance opens nothing for the host either. Not checked in a game without the mod.

**Not checked:** scanners that need a keycard, used by the joiner.

- Test: `bunker`, in the suite. Four kinds of bunker door, then zombie sizes.
- Results for 0.1.13-beta on 0.8.0c: one full suite run, 13 of 15. `bunker` failed
  on its own zombie comparison (it compared neighbours) and `cloth` as above. Both
  were fixed in the tests and rerun alone: bunker PASS (4 door kinds, 21 of 21
  zombies), cloth PASS twice in a row. The full suite was not run again after that.
- UE4SS: calling `GetFName()` on an empty entry of an object array crashes the
  game, and pcall doesn't catch it. Check `IsValid()` first.
- Released 2026-12-23 on Nexus as the main-file update of 0.1.12 (0.1.12 archived,
  changelog on the Logs tab).

## F8 without an IP (0.1.14-beta)

A player's friend sat on a black screen because join_ip was still 127.0.0.1.
Mason asked for joining to be easier. Everything is in `A.LN` in main.lua.

- **`sdmp_lan.dll`** (source `native/sdmp_lan.c`, build with `native\build.bat`,
  the built file is kept in `tools/release`). UE4SS's Lua has no sockets.
  main.lua loads it with `package.loadlib`; the functions never touch the Lua
  state (UE4SS doesn't export the Lua API) and answer through `sdmp_lan_*.txt`
  files in the mod folder. A host answers searches on UDP 7779 with its version
  and `ready` or `loading`.
- **F8 order:** a host that answers, then an IP on the clipboard (only if that's
  all there is on it), then join_ip (127.0.0.1 counts as not set), then
  `sdmp_last_ip.txt`, the last typed IP that worked. None: a message.
- Different versions: says both and doesn't join. Host still loading: waits.
- No answer: the engine drops back to the menu by itself after about 20 s; we
  then say why. Nothing can be drawn on the black Entry map, so the notice about
  it comes before.
- Notifications are one line and don't wrap: keep them under about 165 characters.
- Test it with `-sdmpplay=f8` (same as pressing F8 once the menu is up).
- Tried with two games on the 9900K, where the host answers on 127.0.0.1. **Not
  checked:** two real PCs, Windows Firewall on the host, any virtual LAN.
- Full suite on 0.1.14-beta: 15 of 15, plus F8 runs: host up first, host still
  loading, no host, wrong IP, other version, dll missing, join by IP.
- Released 2026-12-24 on Nexus (main file, 0.1.13 archived) and in Discord
  #surroundead-releases.

## Joiner can't click, attack or open the map (0.1.15-beta)

First two real players (0.1.14, F8 found the host on their network). The joiner's
inventory opened but took no clicks, weapons didn't work, M did nothing. Three
separate causes, all on the joiner's side:

- **Clicks:** `buildUI` calls the game's `SetUIVisibility(true)`, which makes
  `BP_Ingame_C` Visible (0). It covers the screen, so it took every click. Now
  set to SelfHitTestInvisible (4) after it, like the host's.
- **Melee, "Item durability too low":** `GetDurability` reads
  `MainJigContainers`, which is empty on a joiner, and a joiner's melee weapon
  asks with an all-zero id. `BD.gearTick` hooks it and answers from the joiner's
  own inventory widgets (`BD.condition`: by id, or by the weapon in hand). A
  weapon that is really at 0 still doesn't work. Guns fired without this.
- **Map:** `MinimapSystemComponent.MapWidget` was nil on the joiner. `BD.gearTick`
  calls `Event_ConstructMap` once per body.
- Every test now logs `GEAR RESULT(client)` for all three, `downed` a second time
  after the respawn.
- Log lines starting with "GEAR" are hidden outside test runs; use `WPN:`.
- The `combat` test crashed the host and then the joiner when the joiner drew the
  knife. It traces every weapon function; 16 weapon swaps in a normal session
  didn't crash, so the tracing is the likely cause, not proven. Don't use that
  test until it's fixed. It isn't in the suite.
- Seen, not fixed: the health bar over a zombie stays full on the joiner's screen
  while the zombie does lose health on the host.
- Released 2026-12-24 on Nexus (main file, 0.1.14 archived) and in Discord
  #surroundead-releases with the @SurrounDead ping. Suite 15 of 15 (downed rerun
  after its new check was moved to 10 s after the respawn).

## Joiner's items lost when the host starts a New Game (0.1.16-beta)

Two real players on 0.1.15: the friend still couldn't use their inventory. The
host log had `PJ: load into ...: items 4 -> 0 right after (save says 4)`.
Reproduced on one PC, same line: host presses New, first-time joiner.

- **Cause:** Easy Multi Save keeps one `Save_Player_C` per slot it has used. After
  New Game there are two under the EMSObject, and `PJ.live()` took the first. The
  game loaded from the other, empty one, so the host's copy of the joiner had
  nothing. The joiner's screen kept showing items the host didn't have; every
  action on those fails. With Continue there is one object, so the tests never
  saw it.
- **Fix:** `PJ.lives()` returns all of them (EMSObject ones only, not our own
  temporary copies). `PJ.loadSlot` puts the joiner's save in every one, loads,
  then puts each one back. If the load still comes back empty it tries once more.
- **Leftover rags:** a new body starts with rags. The load replaced them on the
  host but the joiner still saw them, and couldn't use them. Items the save
  doesn't have are now removed with `SERVER_RequestRemoveItem` before the load,
  which also updates the joiner. (`CLIENT_ItemRemoved` from the host does nothing.)
- **Saves with 0 items** (made by this bug) count as no save, so those joiners
  get the starting clothes again.
- **Host thrown back to the main menu:** the "no main menu 40 s after the listen
  reload" retry also fired when the host had picked a save and the game was still
  loading at the 40 s mark. It now only fires if the menu never appeared.
- `GEAR RESULT(client)` in every test now also compares the items on the joiner's
  screen with the host's copy (`sdmp_joiner_items.txt`, by item id).
- An item widget with `ItemCount` 0 is one the game has removed; ignore it.
- Suite: 14 of 15, `downed` failed only on the new item check (old window, last bullet); after that fix `downed` and `persist` pass.
- First-time joiner: the rags are in the load (4 items) but gone from both sides
  within 14 s, leaving the 3 clothes. Both games agree. Cause not looked at.
- Testing New Game by hand: it blanks `CurrentSaveGameName` in
  `%LOCALAPPDATA%\SurrounDead\Saved\Config\Windows\EmsUser.ini`, which removes
  Continue and breaks every test. Set it back to `new`, and back up SaveGames and
  `sdmp_save_*.txt` first.
- After a respawn the dead body's `BP_Inventory_C` stays in memory with its item
  widgets (hidden). The current one is `BP_JigMultiplayer.InventoryWidgetRef`.
  `BD.oldSlot` skips the old ones, so a worn-out weapon from before a death
  can't be taken for the new one, and the item check doesn't trip on them.
- **Follow-up from the same players (still on 0.1.15):** hosting from a loaded
  save didn't help, because the friend's 0-item save from the first session was
  loaded again (host side 0 containers, rags on the joiner's screen, clothes
  picked up but not worn). Reproduced on 0.1.15 with a save made that way. On
  0.1.16 the same save starts over with the kit. Checked by hand as the joiner:
  search and take from a container, helmet on, read a book, pick up the host's
  dropped trousers (worn at once with bare legs), move, drop.
- **Joiner had daylight at night:** the MainMenu level stayed loaded on a joiner
  and its sky is stuck at 9:00. `pressAnyKeySweep` now unloads it, like the
  host's game does. (0.1.15 and older drew both skies.)
- **Rip Clothing:** gives the cloth with `JigTryAddItemSomewhere`, which on a
  joiner only changes their own screen. `BD.addedHere` takes it off again and
  sends `BD.ADD`; the host adds it (`BD.addRx`). Anything else that uses that
  function on a joiner goes the same way. Logged as `PJ: got ... in my own game`.
- Never call `SERVER_RequestData` from a joiner: in a test session the host's
  copy of the joiner was empty after it.
- Suite with these: 14 of 15; `persist` failed only because the item check read
  `sdmp_joiner_items.txt` while the host was writing it. The list now ends with
  `end` and the check waits for it. `persist` and `downed` pass after that.
- Released 2026-12-24 on Nexus (main file, 0.1.15 archived) and in Discord
  #surroundead-releases with the @SurrounDead ping.

## Only the joiner lags (0.1.17-beta)

Report (x1sander1x on Nexus, version unknown): the player who joins has lag, the
host doesn't. Profiled every timer and hook in the mod on both sides (a wrapper
around `gameLoop` and `RegisterHook` summing `os.clock`), 20 s outdoors:

- **Joiner: the mod took 9.5 s of 20.** 6.0 s of it was the post hook on
  `GetNarrativeComponent`. `Journal_QuestsUI_C` calls it 4 times a frame, open or
  not, and a joiner has no stored party, so `QP.pick` looked everything up each
  time (~0.9 ms). The journal's answer is now kept for 0.25 s.
- **`UEHelpers.GetPlayerController` runs FindAllOf (~0.4 ms)** and `GetWorld` goes
  through it, so `dnIsHost`/`worldSettled` were slow everywhere. It's wrapped at
  the top of main.lua and keeps its answer for 50 ms (validity checked).
- `BD.vehKeys` (every 20 ms) now checks "am I driving" before `dnIsHost`.
- **Host: one ~28 ms freeze a second.** `StaticFindObject` on a name that doesn't
  exist takes 28 ms, and `NetPushModelHelpers` was looked up in `/Script/NetCore`;
  it's in `/Script/Engine`. `MarkPropertyDirty` never ran before this. Never put
  a lookup that can miss in a repeating timer.

Same light probe before and after: joiner 93 -> 157 fps, host's slowest 1% of
frames 50 -> 22 ms. Both games on one 9900K, so other PCs will differ.
Connection ruled out here: over the relay at 80-120 ms each way with 2% loss the
joiner walks 99-101% of the expected distance, and the host sends ~13 KB/s.
- Suite 2026-12-24: 15 of 15 with these changes.
- Released 2026-12-24 on Nexus (main file, 0.1.16 archived) and in Discord
  #surroundead-releases with the @SurrounDead ping.

## 0.1.18-beta: combat for the joiner (2026-12-24, x1sander1x's report)

All found and checked with two games on the 9900K, joiner through the relay.

- **"Weapon muzzle blocked":** the joiner's own copy of the held weapon keeps
  its collision, so `WeaponWallTrace` hit the gun itself. `BD.WS.tick` turns it
  off. Melee still hits with it off.
- **1 damage:** damage is worked out on the host, where `FindStat` reads the
  inventory window of player 0. The joiner sends its weapon's stats
  (`BD.WSTAT`) and a post hook on `FindStat` answers with them. On the joiner
  `FindStat` finds a gun only after its first shot, so `BD.WS.slotStats` reads
  the equipment slot (`ItemStats`) until then.
- **Zombie health bar:** health isn't replicated. A hurt zombie's
  `AnimRootMotionTranslationScale` carries the health left (bit 7 clear, bits
  8-17) instead of its size; `ZA.hurt` sends it 60 ms after the damage.
- **Bodies disappear:** a dead zombie loses its root on the host, so its
  position reads 0,0,0 and it stops being relevant. `ZA.keepBody` sets
  `bAlwaysRelevant` for bodies within 150 m of a joiner. The joiner's copy
  stayed standing: `ZA.fall` makes it a ragdoll and sets `Dead`, which the game
  needs for looting. Loot is rolled at death; many bodies are empty.
- **Silent guns and zombies:** others only get the muzzle flash
  (`MC_WeaponEffects`); `BD.WS.shot` plays the gun's sound there. Hurt and death
  sounds play on the host only; `ZA.cry` plays them for the joiner.
- **Grenades:** throwables aren't networked at all, and a joiner's did no damage.
  `BD.TH` sends each throw on and the other games throw it again; the host's
  copy does the damage. Kills with a joiner's grenade count for the host.
  Only the frag was tested, not molotov, pipe bomb, bottle or noise maker.
- **Bandages:** the host told only the joiner's game to stop the bleeding.
  `BD.MED` clears what the item cures on the host too. Tested by setting the
  bleeding flag on the host, not with a real bite.
- Melee needs RMB held, then LMB; the machete does its real damage (35).
- Probe traps: `FName`/component getters on a dead zombie's missing root crash
  the host.
- **Suite, 2026-12-24:** the full run gave 10 of 15; walk, door, bunker, quest
  and build failed because of the tests. The joiner started armed for the first
  time, and `A.gearCheck` didn't count the magazine and round inside a gun
  (`MagContainer`, `ChamberContainer`), also on 0.1.17. The build test checked at
  a fixed second; it now waits for the joiner's save and the campfire. All five
  then passed with an armed joiner, and walk, quest and build with a normal one.
- `sdmp.ps1 suite <tests> -Save <folder>` starts every test from a kept joiner
  save (`research/stage/fixtures/armed` and `plain`, 9900K only);
  `-Lua <file>` runs another main.lua, to compare versions.
- Released 2026-12-24 on Nexus (0.1.17 archived) and in #surroundead-releases with the ping, on Mason's go.

## 0.1.19 work: level, damage and vehicles with real delay (2026-12-25 report)

Two players on 0.1.18-beta over the internet: joiner stays level 1, does no
damage, can't loot; host stuck in vehicles; zombies out of sync. The 0.1.18
combat tests had no network delay, which hid most of this. Everything here was
tested with two games and 40 ms each way + 5 ms jitter (`relay.py`).
**`sdmp.ps1` still tests without delay.**

- **Joiner's guns pointed at the ground:** the arm pose was one weapon change
  behind, so the muzzle counted as blocked. `BD.WS.pose` (joiner, every 100 ms)
  compares the anim's `BlendSpaceInt` with the weapon's hand socket and calls
  `Svr_UpdateCombatState`. Poses: rifle 1, sidearm 2, melee 3; a higher melee
  pose (two-handed) is left alone, not verified.
- **Joiner's melee went through zombies:** the host ran the swing but its own
  sweep never hit. The joiner's game now reports its hits (`BD.WS.meleeHit` ->
  `BD.MHIT` -> `BD.WS.meleeRx`), and `DN.meleeCopy` drops damage from the host's
  copy so nothing counts twice. The damage comes from `DamageCalc` (5th
  argument); `HitBody` doesn't expose its own. All melee weapons share
  `BP_MeleePickup`; only the machete was swung (34, stealth 68).
- **Kill XP** went to the host. `PK.hit`/`PK.target` make `AddXP` go to the
  joiner who killed (signal 97). Not tested for a joiner's grenade.
- **Level kept:** the joiner's level, XP and skills are saved per host in
  `sdmp_progress_<hostid>.txt` (host number in `sdmp_host_id.txt`, signal 88).
- **Vehicles:** both players sat in the driver's seat, and the handbrake stayed
  on after the joiner got out. The host now always drives when in the car, the
  joiner is a passenger (`BD.vehSeats`). A refused exit (car still rolling) no
  longer leaves the joiner stuck in the driving view.
- **Looting** worked with delay: window shows the host's items, Loot All moves
  what fits. The joiner's own copy holds different random items; only the window
  counts. **Vanishing zombies not reproduced**: both sides agreed after 4 kills
  nearby and 2 kills 200 m from the joiner. Zombies are only sent within 150 m.
- Test trap: scripts that wait a fixed second for a log line can read "nothing".
  That looked like vanished zombies once; `zcmp.ps1` now waits for the answer.
- **Suite, 2026-12-25:** 13 of 15 in the full run. The host quits on a fixed
  timer; the PC was busy (joiner loads in 30-40 s, normally 23), so it quit before the
  joiner's last check. Door failed, and loot crashed the joiner (UE4SS reading
  the container from a test timer, most likely). Door and loot now wait for the
  joiner (`sdmp_cdone.txt`); both then passed twice in a row.
- Released 2026-12-25 as 0.1.19-beta on Nexus (0.1.18 archived) and in #surroundead-releases with the ping, on Mason's go.

## 0.1.20 work: the second round of 0.1.19 reports (2026-12-25)

didianak: joiner can't damage infestations, host stuck in the 4x4, bodies
vanish. Two brothers (new save): no knife for the joiner, weather differs, host
stuck in the 4x4, host's controls glitch or invert and the screen is blocked,
joiner disappears while the host is dead. Tested with 40 ms each way + 5 ms jitter.

- **Loader facts.** A hook on a Blueprint function runs only after it; a second
  (post) callback never runs. That left `PK.forceI` on after a joiner used a
  shop (now cleared after 400 ms; shop tested, opens only for the joiner).
  **Never use `RegisterKeyBind` for a key pressed in play:** it hears the key in
  other windows too, and its callback runs Lua on a second thread. On F it
  crashed the joiner's game. Hook the game's `InpActEvt_IA_...` instead.
- **Infestations** (`BD.INF`): the joiner's hits go to the host, once each. Not
  tested: random infestations, fire, molotov.
- **Bodies:** fell through the ground on the joiner's side only.
  `ZA.fall`/`ZA.bodyWatch` put them back. A dog's body never came to rest; its
  pose and physics are frozen 3 s after death. `ZA.ownSweep` removes zombies
  and bosses only the joiner has.
- **Respawns:** the host's Suicide and "Respawn - Random" delete every player
  body. `DN.keepJoiners` notes where joiners stand and saves them; they are back
  there in ~3 s, items after ~10 s. "Respawn - Spawn Point" did nothing in the
  test. A joiner's Suicide used to respawn the host; now only the joiner.
  The joiner's level shows again on the HUD (`RS: level on the HUD again`).
- **New game:** the joiner gets the host's knife (slot 15) and rags. They appear
  beside or in front of the host (`A.putByHost`); the old fixed spot could be
  right in front of the host's camera, a likely but unproven cause of the
  "blocked screen".
- **Weather:** a joiner's sky starts before the host's weather actor arrives and
  never looks again. `CS.joinWeather` sets `Ultra Dynamic Weather` and runs
  `Start Up UDW If it Exists`. Checked with a storm and snow. The weather
  actor's own values matched all along; compare the sky's clouds and fog.
- **Host stuck in the 4x4: trigger not found.** Not reproduced with: a new save,
  host or friend first, friend in and out, friend mashing F or holding keys,
  storage, push, blocked doors, empty tank, the forceI bug left on. Calling
  `VehicleInteraction(false, car)` alone gives the exact symptoms: seated, W and
  F dead. Getting out is two calls: `car:ExitVehicle` then
  `player:VehicleInteraction(false, car)`. `BD.vehFKey`: F twice within 6 s in a
  car that stands still gets the host out, and each failed F logs
  `VH: pressed F n times and still in ...`. **Ask for that line in the next report.**
- **Joiner's view of cars** (`BD.vehTell`/`vehHear`, k = 99): each game rolled
  its own fuel, damage and paint. `BD.vehRiders` seats other players, who were
  drawn lying under the car. A third player in the car wasn't tested.
- **Not explained:** the host's inverted controls. One of the brothers also runs
  the mods Companions and SWHub; worth a try without them.
- Testing New Game: `EmsUser.ini` and the joiner's save change; copy them first.
- **Item widgets outlive the item:** a dropped item's `JSI_Slot_C` has no parent
  any more, and the dead body's HUD (`BP_Ingame_C`) keeps its hotbar.
  `BD.oldSlot` skips both; it also decides which weapon condition is used.
  A bare `SERVER_RequestDropItem` leaves a ghost in the slot and the hotbar's
  copy can't be dropped: use `ItemDropRequest_Event_0(slot, n, container)`.
- **Stacking a pick-up** onto rags the joiner has: works (real F key).
  `CLIENT_AddStackActorResponse` comes with an item that no longer exists, and
  `GetFName` on it crashed the game in the test's own logger. Check `dnValid` first.
- **Suite, 2026-12-25:** two full runs, 13 of 15 each, no crash in either. The
  failures (pick, vehicle, downed) were in the tests, except the leftovers above.
  All three pass since; no full run after the last `BD.oldSlot` change. Vehicle
  drives on open ground now, and pick hands over something that fits. Once the
  joiner didn't see a knife the host dropped right after a teleport; not seen
  again (3 more runs, and 7 of 7 with a pistol). The pick test logs what it sees.
- One command file for both games: wait 1 s between two scripted commands.
- Released 2026-12-25 as 0.1.20-beta on Nexus (0.1.19 archived) and in #surroundead-releases with the ping, on Mason's go.

## 0.1.21 work: ShariDC's report (2026-12-25)

Joiner sees no rain; using a trader takes the host's mouse look away, once
right on joining. Said to be 0.1.20, but both logs say 0.1.19-beta: **check the
"loaded" line first.**

- **Host's mouse:** the `PK.forceI` leftover fixed in 0.1.20. Set
  `PK.forceI = 1` on the host: mouse look is dead, W and the inventory work.
  It stays until the host restarts, so a rejoin locks it again. The brothers'
  host log has no trader use, so this doesn't explain theirs.
- **Rain:** the game's own random weather (`Random Weather Manager`) reaches the
  joiner on 0.1.20 too, checked by letting its timer run out with rain next.
- **New, fixed:** a shop visit ends the dialogue on the joiner's side only. The
  host's copy went on (`TryExitDialogue` returns false there), and `NPC.rx`
  ignored the joiner until they rejoined. `BeginDialogue` over the old one works.
  10 conversations with real keys at 40 ms each way, 9 of them over a leftover.
- Testing traders: aim from the camera, wait for the choices to show (greetings
  differ in length), and the shop's items need ~3 s to load.

## 0.1.21 work: all reports on 0.1.20-beta (2026-12-25)

Reports by SrKWaLLa and O-Bruto 2.0 (the brothers), ShariDC and op142. Every
one was tried on the 9900K with two games; not recreated means just that.

**Why joiners keep breaking (new rules):**
- `MainJigContainers`, `GetEquippedInfoBySlot` and `PJ.contents` are filled on the
  host only. On a joiner read the `JSI_Slot_C` widgets. Lockpick count, weapon
  condition and the joiner's own punch ("Item durability too low" with bare hands,
  because the empty id gave 0) all came from this.
- What the joiner's game decides on a key press is one round trip early: arm
  pose (`BD.WS.pose`) and the green hotbar icon (`BD.WS.green`) showed the
  previous state. Set them from `GetCurrentActiveWeapon` afterwards.
- `Client_UpdateOxygenUI(PK.OXY - (k * 1000000 + v))` carries host numbers to a
  joiner. Used k: 86 air drops, 87 camps, 88 hidden, 89 infection, 90 level,
  91-96 weather, 97 XP, 98 throwables, 99 vehicles.
- A removed actor stays `IsValid` at 0,0,0 until garbage collection: use
  `BD.here(a)` (`bActorIsBeingDestroyed`). Never iterate `FindAllOf("Actor")`.
  `pcall` doesn't catch native crashes: `dnValid` before `GetFName`.
- Blueprint hooks run after the function; only native hooks can change params.
- main.lua is at the 200-local limit. New state goes on the `BD.*` tables.

**Fixed:**
- *Camps and events* (`BD.PF`): 103 `BP_PrefabSpawner(_Dynamic)` spots roll their
  chance on each machine, so 7 of 17 sites matched. The host sends the winning
  spots; the joiner makes missing ones and removes its own. Event started
  mid-game shows on the joiner within ~5 s. The game shows event markers only to
  a player with a GPS. A quest marker sits ~27 m apart (random per machine), left.
- *Places on the map:* 190 `BP_POIManager_C` had no marker on the joiner. Marker
  widgets of the dead body are gone after a respawn: `BD.PF.markTick` adds them.
- *Air drops* (`BD.AD`): plane and crates replicate, but each machine lets the
  crate fall by itself, up to 25 m apart. The host sends where it lies. Testing:
  `SpawnAirdrop` needs `DaysSurvived` (60 is enough), the plane takes ~100 s.
- *Made items* (`BD.addedHere`): `JigTryAddItemSomewhere` on a joiner makes a new
  slot only when there is no stack yet. The old code took "a slot with enough of
  it" off the screen, so the real stack vanished while the host kept counting it.
  Now only slots made during the call go (`BD.born`). Likely behind SrKWaLLa's
  broken cloth; the flashing itself was never seen.
- *Level:* death costs one level and all XP, for the host too. The guard lets one
  level pass ("PERK: died") and puts bigger drops back.
- *Quest bandits twice* (`ZA.ownSweep`), *looping reload and seated look*
  (montage stop sent on), *stuck in the truck* (blocked doors),
  *gray screen and bleeding after revive*, *Tab menu and old HUD after a death*,
  *GPS*, *shared map markers*, *shop mouse*, *lockpicks*, *placed items*,
  *infection bar*, *shake*, *crawlers thrown out of the ground*, *missing HUD*
  (put back in ~8 s).

**Host crash at the end of a party quest (ShariDC), found after the first 0.1.21
upload:** the friend left and rejoined. `NarrativePartyComponent.PartyMembers`
keeps a player who left, and after garbage collection that is an empty pointer:
the next party quest to finish crashes the host (access violation reading 0).
`QP.prune` (every 250 ms on the host) rebuilds `PartyMembers` and
`PartyMemberStates` from members whose controller still exists. To test: friend
rejoins, `KismetSystemLibrary:CollectGarbage()`, finish a bounty. A new game
without a rejoin never showed it.
Confirmed 2026-12-26: the crash report from ShariDC's host (HoldShiftMike, crash at
2026-12-26 01:21 UTC, before 0.1.21 was out) has the same call stack as the recreated
crash, all 99 frames.

**Not recreated:** bodies vanishing (12 kills
watched, all stayed), op142's second car (8 orders; one possible cause fixed),
cleared infestations coming back.

**Testing notes:** a knife swings only while the right mouse button is held, bare
hands without it (and do no damage, for the host either). A joiner's level is
restored ~14 s after joining. `JigTryAddItemSomewhere` from Lua:
`(ctx, item, count, false, {}, {}, {})`. `sdmp_party_quests.txt` keeps quests
between runs, delete it before quest tests. K2_TeleportTo fails when something is
in the way; `K2_SetActorLocation(loc, false, {}, true)` on the host works.
Setting `BP_BountyQuestManager_C.Quests[i]` to a class that was unloaded crashes
the game (a test mistake, seen once): load it and check `dnValid` first.

**Suite on the final code (2026-12-25 evening):** 13 of 15 at first. `walk` ran
while Steam installed a game (half the frames), and in `apart` the game's main menu
never loaded on the host (17 actors, no `MenuWidget_C`, two reloads didn't help;
also seen Dec 18 and 20). Both passed when run again.
With `QP.prune` added: `quest`, `persist`, `downed` passed; the other tests last ran
before it. `walk` FAILED 4 of 4 (10-45% put back) and passed 2 of 2 without it, all
while a RoMMO test job and partly OpenBloodMoney loaded the same PC (84% CPU). In one
session with `QP.prune` switched on and off: 36 walks, setbacks in 4 of 18 on and
2 of 18 off (11 steps against 8), so no clear difference; 0.1 ms a call.
On a quiet PC the same night (load 1% before the first run, 6% after it) `walk` passed
2 of 2: 155 frames, 1% put back; 144 frames, 8% put back (the limit is 10%). The
second run was close, so don't read `walk` results from a busy PC.

- Released 2026-12-25 as 0.1.21-beta on Nexus (0.1.20 archived) and in
  #surroundead-releases with the ping, on Mason's go. The first 0.1.21 upload lacked
  `QP.prune` (md5 9d7ef666..., no downloads) and was replaced under the same version
  number (md5 588920c9...) before the Discord post.

## 0.1.22 work: the reports on 0.1.21-beta (2026-12-26)

Reporters: IRISHBASTARD (clothes), SrKWaLLa (joins O-Bruto 2.0), didianak. Everything
below was recreated with two games unless it says otherwise.

**The pattern behind most of it:** a joiner's interaction runs on the host, and the
game then uses `GetPlayerCharacter(0)`: the host's feet, screen or inventory.

- **Clothes:** skin parts under clothes are hidden again when someone changes
  (`CS.MARK`, `CS.watchLooks`, `CS.keepClothing`).
- **Driving:** first one in keeps the wheel, the other is a passenger (`BD.vehHostN`,
  `BD.vehPlace`, `BD.vehApply`, `BD.vehHostKeys`).
- **Sleeping:** host no longer sticks on the prompt, a joiner can sleep (`SL.TENT`).
- **Dropped items** (`CS.looseItems`), **moving built things** (`BD.moveTick`),
  **bottles** (`BD.addedHere`, `BD.PU.take`), **chopped wood** (`BD.HV`).
- **Workbench:** SrKWaLLa's failure was NOT recreated here (found for 0.1.25, see the end). `BD.CR.redo`: when the host
  refuses a craft it checks the materials itself, hands over the item, logs why.
- **Selling:** the joiner's game made its own trader on top of the host's.
  `BD.twinSweep` removes own copies of settlement actors ("TW: removed our own copy").
  Loot All's retry leaves shops alone (it could buy the whole stock). The locked
  storage didianak saw was never seen; the stuck sale is only its likely cause.
- **Flashlights, gun lights:** `BD.LT`. The joiner's game doesn't know the contents
  of items inside items (batteries). Brightness rides on the replicated
  `Flashlight.RelativeScale3D`. Small tactical light and laser combo not tested, nor
  an empty battery.
- **Special zombies:** every machine rolled acidic / grenadier / radiated / screamer /
  sprinter for itself. The host sends the kind in the swing signal (montage index
  16 + kind, 31 = killed by a headshot, which stops the acidic blast); joiners' own
  roll chances are 0 (`ZA.KINDS`, `ZA.dress`, `ZA.boom`). A grenadier's fuse is ~2.7 s
  in both games. `Damage_Headshot_C` is the game's headshot damage type.
- **Car stutter, three causes, none in the car code:**
  1. `BD.PF.apply` on the joiner took ~0.9 s every 30 s: `LoadAsset` does nothing,
     silently, with a bare package path, so ~12-25 camps were searched and failed
     again each time. `LoadAsset` is now wrapped to add the object name; missing camps
     are made one per 250 ms, 3 tries each. 883 ms -> 3 ms, 12 of 12 camps (was 1).
     SrKWaLLa's own log had the failure every 30 s.
  2. `drHostTick` searched 24 door classes in one frame (~0.1 s, every 2 s): three
     classes per tick now.
  3. `listControllers` searched all objects ~50 times a second: shared for 0.2 s.
  Host frame 24.9 -> 14.2 ms on average, worst 170 -> 46 ms (part of that may be a
  quieter PC). Same drive: joiner's car 12.5 m jump -> 10 cm, no frame over 90 ms in
  two minutes in either game.

**Testing notes:** one host crash (access violation at 0) while a test script listed
all effect components with `GetFullName`; 48 special zombies in 24 s afterwards ran
clean, so the script is the likely cause, not proven. Teleporting a car with a joiner
in it far away throws the joiner out on their side only (test artefact).
Per-frame measuring: hook the local character's ReceiveTick, compare each step with
speed x this or the previous frame time (the car runs one frame behind).

**Suite on the final code (2026-12-26):** 15 of 15 on the first run, code of 784d067.
Afterwards `door` failed once: the joiner opened a door 1 s before its class was hooked
(retry was every 5 s), so the host never heard of it. Hooks are now tried twice a second,
each half once (`DR.half`).

- Released 2026-12-26 as 0.1.22-beta on Nexus (md5 a9180496..., 0.1.21 archived, new page
  description) and in #surroundead-releases with the ping, on Mason's go.

## After 0.1.22: zombiegames / Mekutama's report (2026-12-26)

Same report on Nexus and Discord, seen on a version older than 0.1.22 (not said which).

- **Double scrap from wrecked cars:** recreated on 0.1.22. `BP_HarvestableObject_ScrapMetal_C`
  sets `Salvaged?` only on the machine that did it. `BD.SC`: the host marks the wreck by
  setting its Owner to the game state (the game replicates that, late joiners too), and a
  joiner reports its salvage ("SDSC", X/Y, count). If both held F at once, the second one's
  scrap is taken back. Tested: host first, friend first, host second in a forced race.
  The class refuses hooks for a moment while loading, so the hook is retried.
- **Bodies of the host's kills missing for the friend:** NOT recreated on 0.1.22: 80 kills by
  script (close, 140/200/400 m from the friend, a tight crowd) and 7 with a real baseball bat,
  every body was there for the friend, also minutes later.
- **Flashlight:** fixed in 0.1.22 (`BD.LT`).
- Suite with the wrecked car fix (2026-12-26, 1528fcd): 15 of 15 on the first run.
- Released 2026-12-26 as 0.1.23-beta on Nexus (md5 0cc085e3..., 0.1.22 archived) and in
  #surroundead-releases with the ping, on Mason's go.

## 0.1.24 work: HoldShiftMike and ShariDC's reports (2026-12-26)

- **The joiner's own copies (chests, truck):** a joiner's game loads their own save's world
  first, so when they have pressed save in co-op (which wrote the host's world over their own
  save), every built thing and car is there twice: own (Role 3) in the host's (Role 1).
  - Chests: which one F reached depended on where they stood. The own one's numbers
    only match the host's by luck, else nothing opens. `PJ.OWN` removes own built things after
    joining, keeps the joiner's own save files in memory and puts them back after a save in co-op.
  - Truck invisible until bumped: the two cars pushed each other apart in the 2-4 s before
    `BD.vehGhosts` hid ours, up to 260 m, and a parked car sends no new position.
    `BD.vehPark` puts parked cars back where the host has them and stops them (without
    stopping they fly off again).
- **Lost level and skills:** after a host crash and a rejoin without restarting the game the
  skill tree was missing. Made again with AssignTechTree (`PK.progTick`). Putting back skills
  that vanish is not tested with a real unlocked skill.
- **Items doubled or lost against the chests:** the joiner's items and the world were saved at
  different moments. `PJ.W`: each world save also keeps the joiner as they were
  (Saved\sdmp_world_<id>_<slot>), and a freshly loaded world gives them that one. Seen: saved
  with 14 items, newer save 18, came back with 14. The replaced one is kept as *_before.
- **Files that must survive an update** are in %LOCALAPPDATA%\SurrounDead\Saved (`CS.keepPath`).
- **Repair kit** (`BD.RP`), **binoculars** (`BD.BN`), **"bottle filled" note** (`BD.NT`): all
  ran only on the joiner's or only on the host's machine.
- **Jukebox and radios:** the window opened on both screens; the host's is closed with
  ToggleRadioUI(true) (`SL.radioRan`). A jukebox needs power, or F does nothing.
- **Wallet and money doubled on the joiner's screen:** NOT recreated (drags, ctrl+click, four
  ctrl+clicks in 0.2 s, fake crate). Their host log has three "LA: 1 ... refused" retries around
  15:47, maybe related. `BD.GH`: the joiner asks the host about each item (4 per 2 s, every
  60 s) and takes off what the host lacks twice in a row, about 10 s. A made-up ghost went,
  no real item did. Look for "GH:" in the next logs.
- Fridges only show food and drink: rags in a fridge are invisible for the host too.
- Test tools: sdmp.ps1 clears the test joiner's sdmp_world_* before each test.
- Suite with all of this (2026-12-26): 15 of 15 on the first run, no "GH:" removals in it.
- Released 2026-12-26 as 0.1.24-beta on Nexus (md5 4dc2d28c..., 0.1.23 archived) and in
  #surroundead-releases, on Mason's go.

## 0.1.25 work: the brothers' three reports (2026-12-26)

- **Player 2 can't craft at workbenches:** the map's own stations (`BP_CraftingStation_C`,
  `BP_CookingStation_C`) have an EMPTY recipe list on the host until the host opens that one
  station, so every craft of a joiner was refused. Benches the players build fill themselves,
  which is why it was not found before. `BD.CR.tell` / `BD.CR.rx`: the joiner says which
  table it has open and the host fills the bench from DT_CraftingTableTypes. Second bug: on the
  construction bench's MODULAR tab the host still had the STANDARD list. Tested as player 2:
  nails and rags at a map station, a wooden floor on the modular tab, lists of the rest.
- **Host can't respawn:** host down, then the joiner killed outright, host bleeds out; when
  the joiner respawns, the new body takes the mouse from the host's death screen, so Respawn
  can't be clicked. `DN.deathMouse` gives it back ("RS: the host's death screen had lost the
  mouse"). Recreated with the old code, fixed with the new, clicked Respawn for real.
- **Car stutter, both players:** the host's game moves the car, and the mod held it up ~25 ms
  four times a second (all of the 250 ms tick in one frame; every timer of the mod also
  started in the same frame). Now: that tick is five parts, one per 50 ms; timers start spread
  out; one shared 0.2 s search for players and zombies; one kind of door per 0.2 s (120 m
  instead of 60 m, all kinds in ~5 s). A short freeze on the driver's PC does NOT let go of
  the gas (tested to 250 ms). The 4-6 m camera jumps beside trees are the game's own camera arm.
  Old and new back to back, twice each, joiner driving with the host inside, frames 10+ ms
  over the median in 11 s: joiner 41 and 48 -> 13 and 15, host 39 and 46 -> 22 and 21.
- Suite on f1f5376 (2026-12-26): 15 of 15 on the first run.
- Released 2026-12-27 as 0.1.25-beta on Nexus (md5 e886caad..., 0.1.24 archived) and in
  Discord #surroundead-releases.

## 0.1.26 work: ShariDC and HoldShiftMike on 0.1.25 (2026-12-27)

- **Skill points 17 -> 0 after a reset:** the mod put the kept "0 left" back. `PK.points` /
  `PK.fixPoints` now work out what's left from what was earned minus what is unlocked; a reset
  is kept. Two games: joining with 0 left/17 earned, reset, lost skills, tree made again,
  level-up. Why the skills were gone at joining isn't proven: both players' text files were
  missing, as if the ue4ss folder was deleted while updating from 0.1.23 or older.
- **Doubled guns, "the Phantasm won't load":** quick ctrl+clicks into a crate all ask for the
  same spot, so only the first lands and `BD.laRun` moves the rest. The game doesn't tell the
  one who moved an item that it left their bag, so the joiner kept a copy. That copy can't be
  taken in hand, loaded or moved (recreated on 0.1.25). Now the host sends
  `CLIENT_ItemRemoved` after such a move. The retry also tries 8 spots per 0.1 s, up to 96.
  Checked with random moves (ctrl+click bursts, drags, reloads) and both sides compared.
- **Not recreated:** the Phantasm frozen for the *host* (in a weapon case). On the host no gun
  was ever there twice or without its compartments.
- **Seen, not fixed:** an item a joiner stores can be missing from their open crate window until
  they reopen it (a weapon case, once a gun). The host has it.
- Suite on 3f1247c and the 27 Dec game update (build 27708476): 14 of 15. `vehicle` failed once
  ("a joiner got into a vehicle I can't find": the joiner's game most likely hadn't been sent the
  host's car yet, the paint line is missing, so the script used its own hidden copy) and passed on
  a rerun.
- 0.1.26-beta released 2026-12-27 on Nexus and Discord (zip md5 bc9853102ae3086f72a2847ed383b652).

## 0.1.27 work: ShariDC and HoldShiftMike's second session, still on 0.1.25 (2026-12-27)

- **Gas can / repair kit on a car:** the joiner's own game filled its copy only. `BD.vehTopUp`: the
  host does it (half the tank / half the health) when the joiner's can or kit is used up. Two games:
  100 -> 600 of 1000 and 20 -> 70 of 100, kept on both.
- **Crates empty for the joiner:** the joiner's game spawned its own always-empty copies of 42
  containers (supply crates, hidden caches, briefcases, lab boxes) on top of the host's.
  `BD.crateSweep` removes them (only ones this machine owns, seen twice, no inventory open). All 17
  supply crates and every cache and briefcase with loot showed the host's exact count.
- **Notes about the other player (bleeding, broken leg, radiation):** each game rolls them for both
  bodies. `BD.ON` takes a note about someone else off the screen. Same test with the check off: the
  note is there.
- **Lasers at the viewer's crosshair:** the attachment traces from the local camera. `BD.LZ` ends
  another player's beam where that player aims. Seen on real guns: the host's
  combo and the joiner's small laser, each from the other screen, aiming. 6000 traces, no crash (reading `hit.HitObjectHandle` on a miss does crash
  the game: don't).
- **Lab lights:** switches, stairwell lights, circuit boxes and their doors were each game's own.
  `BD.LAB` sends the host's state (68 things, 2 bits each) and the joiner's presses. Both directions.
- **Night vision, joiner:** the battery check reads MainJigContainers, which only the host has.
  `BD.NV`: the host finds helmet -> goggles -> battery, drains it and sends the %. On, off, drain,
  empty. (Out structs of BP functions arrive as fields of the table itself: `o.A`, not `o.Value.A`.)
- **No gunpowder from 900 rounds, host:** the game's own. The 75% is rolled once per stack (stacks
  hold 1000), then one powder per round. 900 rounds at a real bench gave 900 and 900.
- **Skill points after a death:** 32 before, 32 after, level 20 -> 19 (the game's rule).
- Suite (2026-12-27 evening): 14 of 15. `well` failed because the test checked at a fixed time and
  the joiner was in 1 s too late. Joining took 20-29 s that evening, against 14-19 s in the
  afternoon; the old version was as slow in the same hour (two other test processes used ~40% of
  the CPU). The test now waits for the joiner and the well; passed twice.
- 0.1.27-beta released 2026-12-27 on Nexus and Discord (zip md5 9e62a14b6a012f8893f29935744c49e6, 0.1.26 archived).

## 0.1.28 work (2026-12-27, not released)

- **Stored item missing from the joiner's open crate:** `HandleAddNewItem` drops an item without a
  word when its spot is still taken on the joiner's screen (two answers crossing). The host has it,
  and a dead copy can stay in the joiner's bag. `BD.IW`: the joiner looks 0.5 s after an item is
  announced, asks for it, and the host sends that one item again, then what is inside it, and takes
  the dead copy off. At most 4 times per item in 30 s. Recreated by holding the spot on screen for
  1 s: missing without the fix, there with it (guns with magazines; no doubles; can be taken back).
- **Don't:** `SERVER_RequestData` on an open window (filling a window *deletes* items it can't
  place), or pass a list of structs from Lua to a game function (crashed the host).
- Suite (2026-12-27, 9:23 PM): 15 of 15.
- **Joiner kicked again and again (Alpha47400, 0.1.27, over Hamachi):** the joiner's log shows
  join, drop 11-14 s later, rejoin, over and over. The player calls `Grass()` every frame, a
  reliable server call (60-100 a second). When the host doesn't answer for a few seconds they fill
  the joiner's queue and the game closes the connection: a host frozen for 6 s was enough, though
  `ConnectionTimeout` is 60. `BD.GR` clears the net flags of `Grass` on a joiner, so it runs on
  their own PC (it only sets the grass' `PlayerLocation`) and sends nothing; a host gets the flags
  back. With it: host frozen 12 s after the join, at the moment the body appears, and after a
  rejoin: stays connected (20 and 40 s too, tested with the call made unreliable).
  Alpha47400 swapped Hamachi for Radmin VPN and it works fine now (2026-12-28), so the silence was
  most likely the Hamachi connection (not proven, no host log). The T-pose never showed up here.
- Counting server calls from a joiner only works on the host (`research/stage/tools/rpcsh.lua`).
- **Keep inventory for joiners** (Alpha47400): with `Difficulty.KeepInventory` on, no loot bag
  appears and the mod gave a respawned joiner the starting clothes. `PJ.keepFrom` saves the dead
  body's items to their slot and the new body loads them (items only). The game keeps a dead
  joiner's things on player 0's controller: `PJ.hostKeep` puts the host's own back if both are dead.
  Tested on, off, and both dead. With it off, the joiner saw the bag near the host and 2 km away.
- **Built sleeping bags and beds** (op142): like tents, Sleep ran on the host and opened the screen
  there, none for the joiner. `SL.bedHook` uses the tent code. "Set Spawn Point" moved the host's
  spawn point too: `SL.spawnRan` puts it back and keeps the joiner's for the session (`SL.spawns`,
  used on their respawn). Not saved between sessions. op142's crash on sleeping was NOT recreated.
- **Buying cars** (`BD.VB`): the vehicle trader's button checks money and spawns the car in the
  buyer's game, so a joiner always got "Not enough money". The host does the sale now.
  `CLIENT_UpdateCount(jig, uid, n, emptyGuid)` updates one stack on a joiner's screen.
- **op142's vanishing vehicles with loot: NOT recreated.** Checked: far cars land when dropped (the
  host keeps the ground loaded), joiner leaves and returns after the car moved, save and restart
  with loot. `BD.VW` (host, every 5 s) logs "VW: <car> is gone / jumped" with place, items and
  distance to the nearest player: look for it in the next log.
- Suite with all of this (2026-12-28, 11:56): 14 of 15. `loot` failed: its check ran 2 s after the search,
  the request always arrives after 3 s (same in all older runs, same false FAIL twice on 25 Dec).
  Passed 3 of 3 right after on the same code. The check should wait for the request instead.
- 0.1.28-beta released 2026-12-28 on Nexus and Discord (zip md5 c9538e27b872125e424aeb2bcb15eb6a, 0.1.27 archived).
  The Radmin VPN tip was added to the Nexus page (Playing section) at the same time.

## 0.1.29-beta (released 2027-01-01 on Nexus and Discord)

Reports on 0.1.28-beta from Alpha47400, ShariDC (joiner) and Mekutama (host).

- **The game reuses memory addresses.** Lists keyed by `GetAddress()` alone took a new object for
  one already done. Key by address .. ":" .. FName (`DR.id`). Changed: `CS.groundDone`,
  `CS.gearDone`, `GV.done`, `DR.rep`, `DN.ghosts`, `ZA.down`.
- **Joiner cut off as loading ends (in 0.1.28 too):** `BD.GR` cleared the net flags of `Grass` before
  the class's network data was set up, which shifts the call numbers. It now waits for the own pawn.
- **Far enemies:** the game sends enemies to 150 m but draws most of them to 225 m, so the host saw
  enemies the joiner didn't have. `ZA.reach` raises `NetCullDistanceSquared` to the last
  `AIOSubject` layer. 8 zombies placed at 190 m: joiner has all 8. Within 140 m both lists were the
  same at 8 places (up to 78 zombies). Whether this is what Alpha saw is not proven.
- **Bodies:** the host sends the body's real place (`ZA.sendPlace`), animals too. A body that fell
  out of the world was destroyed for both players: `ZA.hostBody` puts it back where it died (third
  time without physics). Tested by pushing bodies 25 m down. The game itself removes a body after
  20 minutes.
- **Full bags:** salvaged metal, rocks and well bottles drop at the joiner's own feet.
- **Infection:** items with "Subdue Infection" (med kits, infestation sample) work for a joiner;
  the cure hides the bar at once (`BD.MED`).
- **New game:** a joiner starts fresh; what they had is kept in `sdmp_world_<id>_old%20world.*` and
  the older world gives it back (12 of 12). Level, skills and party quests are kept per host and are
  NOT reset in a new world.
- **Bed:** the joiner's spawn point is saved per world (`sdmp_bed_*.txt`). Set, rejoined, killed 45 m
  away: came back at the bed.
- Also fixed: stuck HUD, healed on rejoin, radiation that never stopped, both dead at once, deer
  XP/looting, wood when both chop, crafted and picked-up things going to the host.
- Big inventory: 520 items in nested backpacks came back 520 of 520 and showed on screen.
- **Testing trap:** New Game blanks `CurrentSaveGameName` in `EmsUser.ini`; set it back to `new`, or
  the menu has no Continue.
- Suite (2027-01-01, 9:10 AM): 14 of 15. `persist` failed by its own doing: it killed the joiner with a
  bare hit, which also takes the host's body (`DN.bleedOut` gives it back), so the new "wait for a
  dead host" rule held the joiner for 30 s. The test uses `DN.bleedOut` now.
  Full suite on the finished version (11:40 AM): 15 of 15, no crashes.
- **The joiner crashed about 1 s after the host closed their game** (5 of 5 bunker tests on 1 January, once in the
  loot test on 25 December). While the world closes the game calls `StopRadiation`; the mod's hook waited 1 ms and
  then asked the component for its owner, and by then it was gone. Fixed with `dnValid` after the wait, and in the other
  places that wait before using something from a hook. Found by writing every Lua line number to a file from the
  moment the host was lost (`debug.sethook`).
- **Host stuck in the pause menu when the joiner dies (Mekutama):** a new player body's
  `ReceivePossessed` runs on the host and sets `GameOnly` input and no cursor for player 0. Came with
  every joiner respawn or join. `DN.menuMouse` gives mouse and keys back to the open pause menu,
  inventory, journal or sleep screen. Checked for the first two; a real Esc press closes the menu.
- **Nobody could sleep after a joiner died** (two players too): `SL.others` counted the dead body,
  which never goes to bed. Fixed, slept with a body lying there.

## Three and four players (tried 2027-01-01, not part of 0.1.29)

Three copies on the 9900K run fine (8 GB of VRAM); with four the CPU is at 99%. Another joiner on the same PC
needs its own `USERNAME` (the player id is made of PC and user name) and its own log name.
- Works with three: joining, seeing each other, own items and save, down / revived by the other
  joiner / death and respawn, bodies on all three screens, sleeping (waits for all), quest party.
- Four: all four get in with their things and the joiner I checked sees everyone. Nothing else was tried.
- To fix: a host who gets in a car last is put on passenger seat 1 (`BD.vehSeats`: `want = driver and
  1 or 0`), on top of the joiner there; on the third player's screen the host sits in the driver seat.
- Not tried: two joiners in one crate, trading, quests to the end, two joiners hitting the same tree
  or car, one leaving while others play, long sessions, real internet.

## Reported on 0.1.28 by ShariDC (joiner) and HoldShiftMike (host), 2027-01-01

Logs are in both players' reports; the joiner's clock is one hour ahead of the host's.
- Already in 0.1.29: the host hears the joiner's Geiger counter (`BD.GC`); a sleeping bag the joiner
  picks up goes to the host (`BD.PU.kids`).
- **New: bought black market crates.** Joiner opened 4. Host logged "added" for all four items and saved
  more items, but for the katana `BD.IW` asked 4 times (its limit) and it still wasn't on the joiner's
  screen. The same for a `DA_Can` at 14:14. So the item is in the bag on the host and missing on screen.
- Not in the logs, recreate: laptop gives the joiner no quest and is removed; classified crate shows a
  Horde Beacon the joiner can't take, then the host opens it and gets a gun; filter % on a worn mask
  doesn't change after a charcoal tablet; sleeping shows "survive the night" but time moves on (they
  were never both in bed for more than a second in the logs).
- Nexus page: Mason keeps the "AI Assisted" tag (2027-01-01). Don't change it.
- ShariDC's answers: the laptop was used from the joiner's own inventory (they don't know which quest it
  should have given); none of the crate loot was in the host's inventory; both slept at the same time in
  two separate sleeping bags (the logs show them in bed together for about a second at most); the host's
  radiation noise stops when the joiner is cured, and they'll report back after playing 0.1.29.
- Black market crate, 2027-01-01: the katana and keycards were still missing after a rejoin, so the host didn't
  have them either. The host's "-> added" only says that `AddNewItemSomewhere` ran without an error, not that the
  item got in (`PJ.giveBack`). Idea to test: with no room the game drops the item at the HOST's feet.
- 0.1.29 stutter (HoldShiftMike, host, 144 -> 5 fps every few seconds, also alone): `BD.PU.kids`, which
  asked every 5 s for a function most kinds of building part don't have (a miss takes ~40 ms each here).
  Measured with 14 parts, two games on the 9900K: host froze 506-591 ms every 5.5 s; fixed in 0.1.30: nothing over
  60 ms in 31 s. Now it reads the class's own function list, once per class, and only with a joiner in. To find such
  lookups: research/stage/tools/fr.lua (wraps StaticFindObject/FindAllOf, lists frames over 60 ms), base.lua places parts.
- ShariDC (joiner): the Journal info page says 1 day survived and 0 zombies killed; skill points work.

**0.1.30-beta released 2027-01-01** (Nexus + Discord, Mason's go for this version): only the 0.1.29 stutter fix.
Build, pick and door passed; the other 12 tests haven't run on it yet.

### Plan for the next game slot (after 0.1.30, notes from logs and code only)
- Full 15 tests on 0.1.30 first.
- Black market crate: joiner's item count went 128 -> 129 -> 130 over 4 crates + 1 stack of logs, which fits "crate
  gone, item added" each time, so the items did get into the host's copy. They never showed up and were gone after a
  rejoin. Check: fill the joiner's bags, open a crate, list position and size of each item in the host's
  `MainJigContainers`; two on the same spot = the window drops one (and a load "deletes every item it can't place").
- Laptop: used from the joiner's own bag. `CallRandomEvent` on `BP_LaptopEventManager` starts the quest and needs the
  host. Hook what using it runs (functions of the item / `ConsumeItem`), and have the host run it. Don't let
  the laptop be used up when no quest starts.
- Classified crate belongs to `Quest_Bounty_ClassifiedContainer001` (was restored at Container_Start in that session).
- Journal page (days, kills): find where the widget reads them; the joiner's own numbers stay at the start values.
- Joiner hitch of 60-100 ms every 9.2 s, 0.1.28 too: not StaticFindObject/FindAllOf (fr.lua). Time the mod's own
  timers, and try `collectgarbage("count")` around it.

### 2026 -> 2027-01-01 evening: causes found, fixes written, NOT TESTED yet (after 0.1.30)
How the item menu works: `JigContextMenuComp` (OpenLootBox, ScanLaptop) and `JigItemOverItemComp` (drag one item on another).
- **Laptop** (`BD.LS`): `ContextScanLaptop` fires `RandomEvent` of this machine's own `BP_BountyQuestManager_C` and uses the
  laptop up. Now the joiner tells the host, which calls `CallRandomEvent()`. Cause from the code, not recreated.
- **Filter %** (`BD.RP`): `RefillRadFilter` goes through `ServerFunc_UpdateDurabilityByUID`, which the mod only passed on
  after a repair kit lookup. Now also after `GetValid` (drag on). Cause from the code, not recreated.
- **Crates**: crates are `DA_Tier1/2/3LootBox`, they stack. 13 opened as joiner: 11 fine, 2 with no room fell on the ground near the
  joiner while the log said "added" (`PJ.gave` now says which). Shari's loss is NOT recreated. Their log: `BD.IW` asked 4 times for the
  katana, so its spot was taken on the joiner's screen; still gone after a rejoin, so probably two items on one spot on the host.
  `BD.BS` looks for that after a joiner's load and on the 3rd ask, and moves the item (or drops it at their feet).
  What puts two items on one spot is unknown: the new "BS:" log lines in a player's log should show it.
- To test: force an overlap (host: move marks away, then add), load a save with one, crate with a full bag, laptop, tablet on a worn
  filter. Test scripts: research/stage/tools cr_*.lua, occ.lua (host: spots vs items), occj.lua, give_t3.lua.
  `PJ.asset` needs the full `...DA_X.DA_X` path: the short one returns the package, and that gives a broken item.
- Journal page: the days counter is bound through the game mode (`Event_BindDaysSurvived`), which a joiner doesn't have. Read
  `JournalUI` in a running game next.

### Mike on 0.1.30: "seems like 10-12 seconds" (2027-01-01 2:50 PM Discord time), from code and logs only, NOT measured
Not clear yet whether they see a freeze. What the host does at about that pace:
- Base check (`BD.PU.kids`): still every ~5 s with a joiner in, never alone. No failed lookups any more, each kind of part once.
- `WS.hostSend` (truck spot, generators): every 10 to 12 s exactly (10 s limit on a 2 s timer). Four lookups of 0.4-3 ms, not base size.
- `QP.save` every 10 s: writes only when a quest changed.
- `PJ.save` (joiner's things): every 30 s, and from 5 s on whenever their item count changed. Writes the whole bag to disk on the game
  thread, heavier with more items (Shari ~130-196, my test joiner next to none). NOT covered by the 0.1.30 measurement. Main suspect.
- The 0.1.30 measurement: two 31 s runs on the host, worst frame 49 and 41 ms, 14 parts only.
- The 9.2 s hitch was on the joiner's game. No common cause found.
Next: time `PJ.save` with ~150 items and run fr.lua with a few hundred parts; lower its 60 ms limit to 25.
- Mike, 2:52 PM: capped at 144 fps, drops to ~20 "for the tiniest fraction of a second" = one ~50 ms frame, every 10-12 s. Checking
  whether it also happens away from the base. Measure with research/stage/tools/jobs.lua (frames over 20 ms + which mod job ran; not run yet).
- Mike, 2:57 PM: away from the base it's completely stable, joiner still in the game. So not `WS.hostSend` (same everywhere); `PJ.save` only
  if bags changed just at the base. New suspect: `BD.VW.tick` read every item of every vehicle within 150 m of a player every 5 s (full cars
  parked at the base). Now it only asks for the number (untested, effect not measured). `BD.PU.kids` walks every base part, but at any
  distance as long as the parts are loaded. Or the game itself. ShariDC (joiner): fps "all over", uncapped; may be the joiner hitch, unknown.
- Measure on the host with jobs.lua: base with a few hundred parts + 2 cars with ~100 items, near it and 300 m away, `new` and 0.1.30.
- **Mike took that back at 2:58 PM: the dip also happens away from the base.** So the base alone isn't it, and `WS.hostSend` (fits 10-12 s best),
  `PJ.save` and `BD.VW.tick` (they usually drive a loaded Humvee) are all open again. Measure all three; being near the base is not the test.
- Mike, 3:01 PM: one vehicle, near when it dips, 6 items in it. So reading items in vehicles isn't the cause (the lighter check can stay).
  Left: `WS.hostSend`, `PJ.save`, or the game itself. Open: does it dip without the joiner? ShariDC's uneven fps doesn't bother them: low priority.
- Mike confirmed (3:05 PM): no dips at all once ShariDC had left. So it's work that only runs on the host with a joiner in.

### Joiner locked up on "Quit to main menu" (ShariDC on 0.1.30, 2027-01-01) - cause found, fixed after 0.1.30
The game's `PauseScreen` quit doesn't leave the session: it destroys all actors and has the game instance load the MainMenu level into the
same world. A joiner stayed connected, `pressAnyKeySweep` took the menu for the leftover one from joining, removed it, and the HUD was made again.
Recreated with 0.1.30's code: same log lines. Fix `LN.quitHook`: hooks the "Yes" button once the pause screen has opened (its class isn't
loaded before), stops the join loop (else it joins again after 5 s) and runs `open PersistentLevel`. Tested with real Escape and mouse
clicks: main menu up after a key press, host still running. **Not tested:** F8 again after it, the joiner's things after joining again, and
what joiners see when the HOST quits to the menu (the same game code, so the host may stay listening). The host's log repeats "joiner pawnless:
ServerRestartPlayer" for a while after a joiner leaves (also in Mike's log): see if it should stop.
inp.ps1: `click` ignores its position, use `move:x,y;click`.
- **All 15 tests pass on 80194c0** (suite-20270101-145336, 2:54-3:28 PM Pacific): laptop, filter, bag spot and quit fixes included, so they
  break nothing those tests cover. The suite doesn't test those fixes themselves. Mason OK'd full suites for this and later versions.

### Evening of Jan 1 (two-game sessions, real clicks; not released)
- **Joining again after quitting** crashed the joiner: `A.home` still named the old world, so the mod travelled again 1 s after
  joining. `startPlay` now clears it (and the other leftovers). F8 after a quit: 15 of 15 items, level 14, both games.
- **Mike's dip**, likely cause: `BD.GH.rx` read every item of the joiner (~0.33 ms each) for each of up to 4 questions in one frame.
  40 ms with 30 items; Shari has 120-196. Now ids only, 12 a frame, once for all the questions. Gone from the long frames; still
  answers a made-up id. Not confirmed on Mike's PC, and no clean fps numbers (RoMMO tests were using the CPU). `PJ.save` is 6 ms.
- **Laptop, filter, bag spot**: all work. Laptop: used up, quest on both. Tablet on a filter: 30 -> 100 in both games, in the bag and
  in a worn mask (drop it on the filter's own slot; on the mask itself the game doesn't take it). Forced overlap: moved, 40 = 40 items.
- **Host quits to the main menu with a joiner in**: (1) the joiner's new body took the mouse, none of the menu's buttons worked:
  `DN.menuMouse` gives it back. (2) The joiner sat on a black screen, also after Continue. The menu is a level with its own Landscape,
  so `PJ.W.key` is nil there now (`PJ.W.menu`). The host tells joiners "menu" / "ready" (ClientMessage type SDMPWorld), and they join again
  as it leaves the menu. Staying connected while the world comes in crashed the joiner. Tested with 1 and 2 minutes in the menu.
- **Fall before the ground is there**: landing took 70 health. No damage now (90 -> 90).
- **Health after joining**: the host had 30, the joiner's screen said 100. Sent again 3, 8 and 15 s after the load; HUD shows 90 of 90.
- Not tested: host loading another save or starting New Game from that menu, three players, Steam invites with a host in the menu.

### "Weapon muzzle blocked" for the joiner, again (ShariDC, 0.1.30, 2027-01-01)

- Report: XM250, Colonel's Revenge and Survivor say "muzzle blocked" when aiming,
  with and without an ACOG; Marksman's Legacy is fine. Joiner only.
- The game's check is `WeaponWallTrace` (pawn, every 0.2 s, only while aiming): a
  line from the gun's `ShootingPoint` to `Muzzle`, types static/dynamic/vehicle,
  ignoring only the pawn itself. Anything worn that is solid can be hit.
- In the joiner's own game worn things (`BP_*Pickup_C` attached to the pawn:
  backpack, guns on the back, knife) keep collision 3. `BD.WS.tick` only switched
  off the gun in the hand. Now `BD.WS.worn` does all of them, every second.
- Recreated ONE way: gun in hand, then put on the Large Black Military Backpack
  (Shari picked that one up). The held gun then sits in its back socket
  (`SecondaryWeaponBackpack`), and the line goes through the bag. Fixed: same
  steps, no block; bag off and on again works; a real wall still blocks.
- NOT recreated: a normally drawn gun. Tried the XM250 and Colonel's Revenge bare
  and with parts, third and first person, auto scope, after a rejoin, with a
  Marksman's Legacy on the back. So Shari may have another cause.
  `BD.WS.why` logs "WPN: aiming X (socket) is blocked by Y" (15 lines at most).
- Seen, not fixed: after putting on a bag the held gun stays on the back until it
  is drawn again (not checked if single player does that too).
- The well test drank before the joiner's save was loaded, which puts the saved
  thirst back; it now waits for the load.
- Final code cfce2e0: suite 15 of 15 (2027-01-01 19:08). Frame check, joiner, over
  60 ms in 31 s without/with base: 29/21 (worst 263/244 ms), 0.1.30 30/13 (worst
  196/170 ms). Host 5/3 against 9/4. RoMMO tests were loading the CPU, so small
  differences mean nothing.

- Released 0.1.31-beta (b2b3086) on 2027-01-01 8:36 PM Pacific: Nexus main file, scan safe,
  0.1.30 archived; Discord #surroundead-releases with the @SurrounDead ping. Waiting to hear:
  Mike (fps dip), Shari (muzzle blocked; ask for UE4SS.log, look for "is blocked by").
