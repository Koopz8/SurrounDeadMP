--[[ SurrounDead Co-op (SurrounDeadMP)
     Two-player co-op for SurrounDead over UE4SS. Main menu: F7 hosts, F8 joins
     the IP in config.txt. Test tooling lives in tools/ (test.bat, playtest.bat).
]]
local SDMP_VERSION = "0.1.31-beta"

local UEHelpers = require("UEHelpers")
-- LoadAsset wants "/Game/X/Name.Name": with only the package it does nothing and
-- says nothing. Half the calls below left the second half out.
do
    local load = LoadAsset
    if type(load) == "function" then
        LoadAsset = function(path)
            if type(path) == "string" and not path:find("%.") then path = path .. "." .. (path:match("([^/]+)$") or "") end
            return load(path)
        end
    end
end
-- GetPlayerController searches every object in the game, and GetWorld goes
-- through it. The mod asks dozens of times a second (~0.5 ms each, twice that
-- on a slow PC), so keep the answer for 0.5 s.
do
    local find, pc, at = UEHelpers.GetPlayerController, nil, -1
    UEHelpers.GetPlayerController = function()
        local now = os.clock()
        if pc and now - at < 0.5 and now >= at then
            local ok, v = pcall(function() return pc:IsValid() end)
            if ok and v then return pc end
        end
        pc, at = find(), now
        return pc
    end
end
-- The same for the lists of players and zombies, asked for up to 16 times a
-- second at 1-3 ms each: one search serves everybody for 0.2 s. Each one is looked at again
-- before it is handed out (still there, still the same kind of thing).
do
    local find, lists = FindAllOf, { BP_PlayerCharacter_C = {}, BP_MasterZombie_C = {}, BP_ZombieBoss_C = {} }
    FindAllOf = function(name, ...)
        local m = lists[name]
        if not m then return find(name, ...) end
        local now, kept = os.clock(), m.kept
        if kept and now - m.at < 0.2 and now >= m.at then
            local out = {}
            for _, e in ipairs(kept) do
                local ok, same = pcall(function() return e.p:IsValid() and e.p:GetClass():GetAddress() == e.c end)
                if ok and same then out[#out + 1] = e.p end
            end
            if #out == #kept then return out end
        end
        local l = find(name, ...)
        m.kept, m.at = nil, now
        if l and #l > 0 then
            local k = {}
            for _, p in ipairs(l) do
                local ok, c = pcall(function() return p:IsValid() and p:GetClass():GetAddress() end)
                if not (ok and c) then k = nil break end   -- one is on its way out: don't keep this list
                k[#k + 1] = { p = p, c = c }
            end
            m.kept = k
        elseif name ~= "BP_PlayerCharacter_C" then
            m.kept = {}   -- none about: that's an answer too
        end
        return l
    end
end

-- Both test instances write the same UE4SS.log, and the second one to start
-- wipes it, so each instance also keeps its own sdmp_<role>.log next to the mod
-- (opened per line so it survives a crash).
local LOGF = { path = nil, verbose = false }
-- chatty per-second diagnostics only go out in test runs or with debug=true
local QUIET = { "^SDMPDiag:", "^ZA status", "^CENSUS", "^NP%[", "^NP:", "^CS slots", "^GEAR", "^WX ", "^SKYLINK",
                "^DN: BP_PlayerCharacter_C down ", "^CS rx", "^WEATHER" }
local function log(s)
    s = tostring(s)
    if not LOGF.verbose then
        for _, q in ipairs(QUIET) do if s:find(q) then return end end
    end
    local line = "[SDMP] " .. s
    print(line .. "\n")
    if LOGF.path then
        local f = io.open(LOGF.path, "a")
        if f then f:write(os.date("%H:%M:%S "), line, "\n"); f:close() end
    end
end

-- A game update that renames a Blueprint makes RegisterHook fail, and most
-- callers pcall it, so the breakage was silent. Log each failing path once
-- ("HOOKFAIL"; some hooks retry later and succeed, so check for a later OK).
do
    local rawRegisterHook, failed = RegisterHook, {}
    RegisterHook = function(path, ...)
        local ok, a, b = pcall(rawRegisterHook, path, ...)
        if ok then return a, b end
        if not failed[path] then
            failed[path] = true
            log("HOOKFAIL " .. tostring(path))
        end
        error(a, 0)
    end
end

local ROLE = { [0]="None", [1]="SimulatedProxy", [2]="AutonomousProxy", [3]="Authority" }

local function safe(fn, fallback)
    local ok, v = pcall(fn)
    if ok and v ~= nil then return v end
    return fallback
end

-- Timers that run ON THE GAME THREAD. LoopAsync runs its callback on a worker
-- thread in the same Lua state the game thread is using for hooks; with
-- several of those loops going, the state got corrupted ("FindAllOf cannot be
-- called with 0 parameters") and the host crashed every ~8 minutes. The
-- installed UE4SS build has the delayed-action API, so use it; fall back to
-- the old way only if it's missing.
local HAS_GT_TIMERS = type(LoopInGameThreadWithDelay) == "function" and type(CancelDelayedAction) == "function"
local function gameLoop(ms, fn)   -- fn returns true to stop
    if HAS_GT_TIMERS then
        local h
        local function start()
            h = LoopInGameThreadWithDelay(ms, function()
                local ok, stop = pcall(fn)
                if not ok then print("[SDMP] loop error: " .. tostring(stop) .. "\n") end
                if ok and stop == true and h then CancelDelayedAction(h) end
            end)
        end
        -- Started together, every timer of the mod ran in the same frame, each
        -- second again: a hitch you could see from a car. Start them spread out.
        LOGF.loops = (LOGF.loops or 0) + 1
        local off = ms >= 100 and (LOGF.loops * 61) % ms or 0
        if off > 0 and type(ExecuteInGameThreadWithDelay) == "function" then
            ExecuteInGameThreadWithDelay(off, start)
        else
            start()
        end
        return
    end
    LoopAsync(ms, function()
        ExecuteInGameThread(function() pcall(fn) end)
        return false
    end)
end
print("[SDMP] timers: " .. (HAS_GT_TIMERS and "game thread (LoopInGameThreadWithDelay)" or "LoopAsync fallback") .. "\n")
local function gameDelay(ms, fn)
    if type(ExecuteInGameThreadWithDelay) == "function" then
        return ExecuteInGameThreadWithDelay(ms, function() pcall(fn) end)
    end
    ExecuteWithDelay(ms, function() ExecuteInGameThread(function() pcall(fn) end) end)
end

local function className(obj)
    -- a null UObject wrapper isn't nil in Lua, and touching it is a native
    -- crash pcall can't catch, so check IsValid before anything else
    if not obj or not safe(function() return obj:IsValid() end, false) then return "<null>" end
    return safe(function() return obj:GetClass():GetFName():ToString() end, "<?>")
end

local CDOS = {
    "/Game/Blueprints/BP_PlayerCharacter.Default__BP_PlayerCharacter_C",
    "/Game/Blueprints/BP_PlayerController.Default__BP_PlayerController_C",
    "/Game/Blueprints/BP_SurroundeadGameMode.Default__BP_SurroundeadGameMode_C",
    "/Game/Blueprints/BP_SurroundeadGameState.Default__BP_SurroundeadGameState_C",
    "/Game/Blueprints/Vehicles/BP_VehicleMaster.Default__BP_VehicleMaster_C",
    "/Game/Blueprints/BuildingSystem/Actors/Buildable_MASTER.Default__Buildable_MASTER_C",
}

-- Engine defaults, so we can tell a deliberate Blueprint override from a
-- stock value. BP_PlayerController reporting bReplicates=false only means
-- something if the engine's own PlayerController reports true.
local NATIVE_CDOS = {
    "/Script/Engine.Default__PlayerController",
    "/Script/Engine.Default__Character",
    "/Script/Engine.Default__GameStateBase",
    "/Script/Engine.Default__GameModeBase",
}

local FLAGS = {
    "bReplicates", "bReplicateMovement", "bAlwaysRelevant",
    "bNetLoadOnClient", "bOnlyRelevantToOwner", "bNetUseOwnerRelevancy",
}

local function dumpCDO(path)
    local obj = StaticFindObject(path)
    if not obj or not obj:IsValid() then
        log("  MISSING  " .. path)
        return
    end
    local parts = {}
    for _, f in ipairs(FLAGS) do
        local v = safe(function() return obj[f] end, nil)
        if v ~= nil then parts[#parts+1] = f .. "=" .. tostring(v) end
    end
    local freq = safe(function() return obj.NetUpdateFrequency end, nil)
    if freq then parts[#parts+1] = "NetUpdateFrequency=" .. tostring(freq) end
    log("  " .. path:match("([^%.]+)$") .. "  ->  " .. table.concat(parts, "  "))
end

-- Walk a Blueprint class up to its native parent.
local function dumpChain(path)
    local cls = StaticFindObject(path)
    if not cls or not cls:IsValid() then log("  MISSING class " .. path); return end
    local names, cur, guard = {}, cls, 0
    while cur and cur:IsValid() and guard < 12 do
        names[#names+1] = safe(function() return cur:GetFName():ToString() end, "?")
        cur = safe(function() return cur:GetSuperStruct() end, nil)
        guard = guard + 1
    end
    log("  " .. table.concat(names, "  <-  "))
end

local function dumpWorld()
    local world = UEHelpers.GetWorld()
    if not world or not world:IsValid() then log("no world yet"); return end
    log("World: " .. safe(function() return world:GetFullName() end, "?"))

    local nd = safe(function() return world.NetDriver end, nil)
    if nd and nd:IsValid() then
        log("NetDriver: " .. className(nd) .. "  (" ..
            safe(function() return nd:GetFName():ToString() end, "?") .. ")")
        local conns = safe(function() return nd.ClientConnections end, nil)
        if conns then log("ClientConnections: " .. tostring(#conns)) end
    else
        log("NetDriver: <none>  -- standalone, not hosting")
    end

    local gm = safe(function() return world.AuthorityGameMode end, nil)
    if gm and gm:IsValid() then log("AuthorityGameMode: " .. className(gm))
    else log("AuthorityGameMode: <none>  -- this instance is a client") end

    local gs = safe(function() return world.GameState end, nil)
    if gs and gs:IsValid() then
        log("GameState: " .. className(gs))
        local ps = safe(function() return gs.PlayerArray end, nil)
        if ps then log("PlayerArray: " .. tostring(#ps) .. " player(s)") end
    end
end

local function dumpLocalPlayer()
    local pc = UEHelpers.GetPlayerController()
    if not pc or not pc:IsValid() then log("no PlayerController"); return end
    log("PlayerController: " .. className(pc) ..
        "  Role=" .. (ROLE[safe(function() return pc.Role end, -1)] or "?") ..
        "  RemoteRole=" .. (ROLE[safe(function() return pc.RemoteRole end, -1)] or "?"))
    local pawn = safe(function() return pc.Pawn end, nil)
    if pawn and pawn:IsValid() then
        log("Pawn: " .. className(pawn) ..
            "  Role=" .. (ROLE[safe(function() return pawn.Role end, -1)] or "?") ..
            "  bReplicates=" .. tostring(safe(function() return pawn.bReplicates end, "?")))
    else
        log("Pawn: <none>  -- unpossessed. This is the classic join bug.")
    end
end

-- Both halves matter. What replicates tells us what we get for free; what
-- doesn't tells us the work list.
local function dumpActorSweep()
    local yes, no, total = {}, {}, 0
    local nRep = 0
    local ok = pcall(function()
        local actors = FindAllOf("Actor")
        if not actors then return end
        for _, a in ipairs(actors) do
            total = total + 1
            local c = className(a)
            if safe(function() return a.bReplicates end, false) == true then
                nRep = nRep + 1
                yes[c] = (yes[c] or 0) + 1
            else
                no[c] = (no[c] or 0) + 1
            end
        end
    end)
    if not ok then log("actor sweep failed"); return end

    local function top(t, n, label)
        local rows = {}
        for c, k in pairs(t) do rows[#rows+1] = { c = c, n = k } end
        table.sort(rows, function(x, y) return x.n > y.n end)
        log(label)
        for i = 1, math.min(#rows, n) do
            log(("  %5d  %s"):format(rows[i].n, rows[i].c))
        end
        if #rows > n then log("  ... and " .. (#rows - n) .. " more classes") end
    end

    log(("Actors in world: %d   replicating: %d (%.1f%%)")
        :format(total, nRep, total > 0 and (nRep / total * 100) or 0))
    top(yes, 15, "-- replicating --")
    top(no, 25, "-- NOT replicating (the work list) --")
end

local function runDiag()
    log("================ SurrounDead MP diagnostics ================")
    dumpWorld()
    log("--- local player ---")
    dumpLocalPlayer()
    log("--- game CDO replication defaults ---")
    for _, p in ipairs(CDOS) do dumpCDO(p) end
    log("--- engine defaults, for comparison ---")
    for _, p in ipairs(NATIVE_CDOS) do dumpCDO(p) end
    log("--- class chains ---")
    dumpChain("/Game/Blueprints/BP_PlayerController.BP_PlayerController_C")
    dumpChain("/Game/Blueprints/BP_SurroundeadGameMode.BP_SurroundeadGameMode_C")
    log("--- actor sweep ---")
    dumpActorSweep()
    log("===========================================================")
end

-- (F7 is the co-op "host" key now; the diag dump is sdmp_diag only)

RegisterConsoleCommandHandler("sdmp_diag", function()
    ExecuteInGameThread(runDiag)
    return true
end)

log("SurrounDead Co-op " .. SDMP_VERSION .. " loaded. Main menu: F7 = host, F8 = join.")

-- One line of net state. F8, or `sdmp_net`. For checking whether a listen
-- server actually came up, or whether a connect landed, without the full dump.
local function netStatus()
    local world = UEHelpers.GetWorld()
    if not world or not world:IsValid() then log("NET: no world"); return end

    local nd   = safe(function() return world.NetDriver end, nil)
    local gm   = safe(function() return world.AuthorityGameMode end, nil)
    local pc   = UEHelpers.GetPlayerController()
    local pawn = pc and safe(function() return pc.Pawn end, nil) or nil

    local conns = 0
    if nd and nd:IsValid() then
        conns = safe(function() return #nd.ClientConnections end, 0)
    end

    log(("NET: driver=%s  connections=%d  authority=%s  pawn=%s  role=%s"):format(
        (nd and nd:IsValid()) and className(nd) or "NONE (standalone)",
        conns,
        (gm and gm:IsValid()) and "yes" or "no (we are a client)",
        (pawn and pawn:IsValid()) and className(pawn) or "NONE",
        pawn and (ROLE[safe(function() return pawn.Role end, -1)] or "?") or "-"))

    local map = safe(function() return world:GetFName():ToString() end, "?")
    log("NET: map=" .. map .. "  actors=" .. tostring(safe(function()
        local a = FindAllOf("Actor"); return a and #a or 0 end, 0)))
end

RegisterConsoleCommandHandler("sdmp_net", function()
    ExecuteInGameThread(netStatus)
    return true
end)

log("SDMPDiag: sdmp_net for quick net status.")

-- Shipping builds compile logging out, so -log gives us nothing and a failed
-- ?listen is silent. Read the engine's own net driver table instead: if the
-- Engine.ini override didn't merge, GameNetDriver is simply undefined and
-- listen fails with no way to tell.
local function dumpNetDriverDefs()
    local engine = UEHelpers.GetEngine()
    if not engine or not engine:IsValid() then log("DRV: no engine"); return end

    local defs = safe(function() return engine.NetDriverDefinitions end, nil)
    if not defs then log("DRV: NetDriverDefinitions unreadable"); return end

    local n = safe(function() return #defs end, 0)
    log("DRV: " .. tostring(n) .. " net driver definition(s)")
    if n == 0 then
        log("DRV: EMPTY -- the ini override cleared the array and didn't refill it.")
        log("DRV: remove the SDMP LOOPBACK TEST block from Engine.ini.")
        return
    end

    for i = 1, n do
        local ok = pcall(function()
            local d = defs[i]
            local function nm(f)
                local v = d[f]
                if v == nil then return "?" end
                local s = safe(function() return v:ToString() end, nil)
                return s or tostring(v)
            end
            log(("DRV[%d]: def=%s  class=%s  fallback=%s")
                :format(i, nm("DefName"), nm("DriverClassName"), nm("DriverClassNameFallback")))
        end)
        if not ok then log("DRV[" .. i .. "]: unreadable") end
    end
end

-- Travel via GameplayStatics rather than the console. OpenLevel is a real
-- UFunction that takes an options string, so if `open ?listen` is being
-- swallowed somewhere this path sidesteps it.
local function hostListen(map)
    map = map or "PersistentLevel"
    local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    if not gs or not gs:IsValid() then log("HOST: no GameplayStatics"); return end
    local world = UEHelpers.GetWorld()
    if not world or not world:IsValid() then log("HOST: no world"); return end

    log("HOST: OpenLevel(" .. map .. ", absolute=true, options='listen')")
    local ok, err = pcall(function()
        gs:OpenLevel(world, FName(map), true, "listen")
    end)
    if not ok then log("HOST: OpenLevel failed -- " .. tostring(err)) end
end

RegisterConsoleCommandHandler("sdmp_drivers", function()
    ExecuteInGameThread(dumpNetDriverDefs)
    return true
end)
RegisterConsoleCommandHandler("sdmp_host_raw", function()   -- old manual step; sdmp_host now does the whole thing
    ExecuteInGameThread(hostListen)
    return true
end)

log("SDMPDiag: sdmp_drivers to dump net driver defs.")

-- The Engine.ini route doesn't survive: the game re-serializes user config on
-- exit and drops any section it doesn't track, so the override was gone by the
-- time we looked. Patch the live array instead. Session-only, nothing on disk,
-- nothing for the game to overwrite.
local function setIpDriver()
    local engine = UEHelpers.GetEngine()
    if not engine or not engine:IsValid() then log("DRV: no engine"); return end

    local defs = safe(function() return engine.NetDriverDefinitions end, nil)
    if not defs then log("DRV: NetDriverDefinitions unreadable"); return end

    local n = safe(function() return #defs end, 0)
    local changed = 0
    for i = 1, n do
        pcall(function()
            local d = defs[i]
            local name = safe(function() return d.DefName:ToString() end, "?")
            if name == "GameNetDriver" then
                d.DriverClassName = FName("OnlineSubsystemUtils.IpNetDriver")
                d.DriverClassNameFallback = FName("OnlineSubsystemUtils.IpNetDriver")
                changed = changed + 1
            end
        end)
    end

    if changed == 0 then
        log("DRV: no GameNetDriver entry found to patch")
    else
        log("DRV: patched " .. changed .. " entry -> IpNetDriver. Verifying:")
    end
    dumpNetDriverDefs()
end

RegisterConsoleCommandHandler("sdmp_ipdriver", function()
    ExecuteInGameThread(setIpDriver)
    return true
end)
-- No key bound: F10 is taken by the console. Type sdmp_ipdriver instead.

log("SDMPDiag: type sdmp_ipdriver in the console to force the IP net driver.")

-- The GameMode has no login hooks at all - just ReceiveBeginPlay - so it never
-- spawns anyone. BP_PlayerController does, via Svr_RequestRespawn_Random /
-- _SpawnPoint. Those are server RPCs the game already wrote for its own death
-- and respawn flow. A joining client has no pawn; ask for one.
local RESPAWN_FNS = {
    "Svr_RequestRespawn_Random",
    "Svr_RequestRespawn_SpawnPoint",
    "Survival_Respawn",
}

local function requestSpawn()
    local pc = UEHelpers.GetPlayerController()
    if not pc or not pc:IsValid() then log("SPAWN: no PlayerController"); return end

    local pawn = safe(function() return pc.Pawn end, nil)
    if pawn and pawn:IsValid() then
        log("SPAWN: already have a pawn (" .. className(pawn) .. "), nothing to do")
        return
    end

    for _, name in ipairs(RESPAWN_FNS) do
        local fn = safe(function() return pc[name] end, nil)
        if fn ~= nil then
            log("SPAWN: calling " .. name)
            local ok, err = pcall(function() pc[name](pc) end)
            if ok then
                log("SPAWN: " .. name .. " returned. Check F8 in a second.")
                return
            end
            log("SPAWN: " .. name .. " threw -- " .. tostring(err))
        else
            log("SPAWN: no such function " .. name)
        end
    end
    log("SPAWN: nothing worked. Run sdmp_funcs and send the list.")
end

-- Fallback: what can we actually call on this controller?
local function dumpFuncs()
    local pc = UEHelpers.GetPlayerController()
    if not pc or not pc:IsValid() then log("FN: no PlayerController"); return end

    local cls = safe(function() return pc:GetClass() end, nil)
    local guard = 0
    while cls and cls:IsValid() and guard < 6 do
        local cname = safe(function() return cls:GetFName():ToString() end, "?")
        log("FN: --- " .. cname .. " ---")
        pcall(function()
            cls:ForEachFunction(function(fn)
                local n = safe(function() return fn:GetFName():ToString() end, "?")
                if n:match("^Svr") or n:match("^Server") or n:match("Respawn")
                   or n:match("Spawn") or n:match("Possess") then
                    log("FN:   " .. n)
                end
            end)
        end)
        cls = safe(function() return cls:GetSuperStruct() end, nil)
        guard = guard + 1
    end
end

RegisterConsoleCommandHandler("sdmp_spawn", function()
    ExecuteInGameThread(requestSpawn)
    return true
end)
RegisterConsoleCommandHandler("sdmp_funcs", function()
    ExecuteInGameThread(dumpFuncs)
    return true
end)

log("SDMPDiag: sdmp_spawn asks the server for a pawn. sdmp_funcs lists candidates.")

-- Run on the HOST. Svr_RequestRespawn_Random from the client returned without
-- doing anything - either it needs params we didn't pass or its body early-outs
-- for a player who was never alive. So do it with authority instead: find the
-- pawnless controller (that's the joiner), spawn a character next to the host,
-- and possess it. Crude, but it's the shortest path to proving a second player
-- can exist at all.
local SPAWN_OFFSET = 250.0

local function listControllers()
    -- Asked about 50 times a second from all over the mod, at 1-2 ms a search:
    -- a tenth of the host's time. One answer serves everybody for 0.5 s.
    local out, now = {}, os.clock()
    local m = LOGF.pcs
    if m and now - m.at < 0.5 and now >= m.at then
        for _, c in ipairs(m.l) do
            if safe(function() return c:IsValid() end, false) then out[#out+1] = c end
        end
        if #out == #m.l then return out end
        out = {}
    end
    pcall(function()
        local pcs = FindAllOf("PlayerController")
        if not pcs then return end
        for _, c in ipairs(pcs) do
            -- (someone who left stays in this list for up to a minute)
            if c:IsValid() and not safe(function() return c:IsActorBeingDestroyed() end, false) then out[#out+1] = c end
        end
    end)
    LOGF.pcs = #out > 0 and { at = now, l = { table.unpack(out) } } or nil
    return out
end

local function hostSpawn()
    local world = UEHelpers.GetWorld()
    if not world or not world:IsValid() then log("HS: no world"); return end
    if not safe(function() return world.AuthorityGameMode end, nil) then
        log("HS: no AuthorityGameMode -- run this on the HOST, not the client")
        return
    end

    local pcs = listControllers()
    log("HS: " .. #pcs .. " PlayerController(s)")

    local hostPawn, targets = nil, {}
    for i, c in ipairs(pcs) do
        local p = safe(function() return c.Pawn end, nil)
        local has = p and p:IsValid()
        log(("HS[%d]: %s  pawn=%s  remoteRole=%s"):format(
            i, className(c), has and className(p) or "NONE",
            ROLE[safe(function() return c.RemoteRole end, -1)] or "?"))
        if has and not hostPawn then hostPawn = p else
            if not has then targets[#targets+1] = c end
        end
    end

    if #targets == 0 then log("HS: every controller already has a pawn"); return end
    if not hostPawn then log("HS: no existing pawn to copy a location from"); return end

    local loc = safe(function() return hostPawn:K2_GetActorLocation() end, nil)
    if not loc then log("HS: couldn't read host pawn location"); return end
    log(("HS: host at %.0f %.0f %.0f"):format(loc.X, loc.Y, loc.Z))

    local cls = StaticFindObject("/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C")
    if not cls or not cls:IsValid() then log("HS: BP_PlayerCharacter_C class not found"); return end

    local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    if not gs or not gs:IsValid() then log("HS: no GameplayStatics"); return end

    local xform = {
        Rotation    = { X = 0.0, Y = 0.0, Z = 0.0, W = 1.0 },
        Translation = { X = loc.X + SPAWN_OFFSET, Y = loc.Y + SPAWN_OFFSET, Z = loc.Z + 100.0 },
        Scale3D     = { X = 1.0, Y = 1.0, Z = 1.0 },
    }

    for _, c in ipairs(targets) do
        local ok, err = pcall(function()
            -- 2 = AdjustIfPossibleButAlwaysSpawn
            local pawn = gs:BeginDeferredActorSpawnFromClass(world, cls, xform, 2, c)
            if not pawn or not pawn:IsValid() then error("deferred spawn returned nothing") end
            gs:FinishSpawningActor(pawn, xform)
            log("HS: spawned " .. className(pawn) .. ", possessing")
            c:Possess(pawn)
        end)
        if ok then
            local p = safe(function() return c.Pawn end, nil)
            log("HS: controller pawn is now " .. ((p and p:IsValid()) and className(p) or "STILL NONE"))
        else
            log("HS: spawn/possess failed -- " .. tostring(err))
        end
    end
end

RegisterConsoleCommandHandler("sdmp_hostspawn", function()
    ExecuteInGameThread(hostSpawn)
    return true
end)

log("SDMPDiag: sdmp_hostspawn (on the host) spawns and possesses for pawnless controllers.")

-- v2. Two fixes from the last run:
--   * BeginDeferredActorSpawnFromClass wants 6 args in 5.3, not 5 - it gained
--     TransformScaleMethod. FinishSpawningActor wants 3.
--   * sdmp_funcs turned up ServerRestartPlayer on APlayerController, which is
--     the engine's own "give me a pawn" RPC. That routes through the GameMode
--     and possesses properly, so try it before hand-rolling a spawn.
-- The GameMode's DefaultPawnClass is probably unset (single player never needs
-- it), so point it at BP_PlayerCharacter first or RestartPlayer makes a
-- DefaultPawn sphere.
local PC_PATH = "/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C"

local function hostSpawn2()
    local world = UEHelpers.GetWorld()
    if not world or not world:IsValid() then log("HS2: no world"); return end

    local gm = safe(function() return world.AuthorityGameMode end, nil)
    if not gm or not gm:IsValid() then
        log("HS2: no AuthorityGameMode -- run this on the HOST")
        return
    end

    local charCls = StaticFindObject(PC_PATH)
    if not charCls or not charCls:IsValid() then log("HS2: BP_PlayerCharacter_C not found"); return end

    local dp = safe(function() return gm.DefaultPawnClass end, nil)
    log("HS2: GameMode.DefaultPawnClass = " ..
        ((dp and dp:IsValid()) and safe(function() return dp:GetFName():ToString() end, "?") or "NONE"))
    if not (dp and dp:IsValid()) or safe(function() return dp:GetFName():ToString() end, "") ~= "BP_PlayerCharacter_C" then
        local ok = pcall(function() gm.DefaultPawnClass = charCls end)
        log("HS2: set DefaultPawnClass -> BP_PlayerCharacter_C : " .. tostring(ok))
    end

    local hostPawn, targets = nil, {}
    for _, c in ipairs(listControllers()) do
        local p = safe(function() return c.Pawn end, nil)
        if p and p:IsValid() then
            if not hostPawn then hostPawn = p end
        else
            targets[#targets+1] = c
        end
    end
    if #targets == 0 then log("HS2: nobody is pawnless"); return end
    log("HS2: " .. #targets .. " pawnless controller(s)")

    for _, c in ipairs(targets) do
        -- 1. the engine's own route
        local ok, err = pcall(function() c:ServerRestartPlayer() end)
        log("HS2: ServerRestartPlayer -> " .. (ok and "called" or ("threw: " .. tostring(err))))

        local p = safe(function() return c.Pawn end, nil)
        if p and p:IsValid() then
            log("HS2: pawn is now " .. className(p) .. " -- done, engine route works")
        else
            log("HS2: still no pawn, falling back to manual spawn")
            if not hostPawn then log("HS2: no host pawn to place next to"); return end
            local loc = safe(function() return hostPawn:K2_GetActorLocation() end, nil)
            if not loc then log("HS2: no host location"); return end

            local xform = {
                Rotation    = { X = 0.0, Y = 0.0, Z = 0.0, W = 1.0 },
                Translation = { X = loc.X + 250.0, Y = loc.Y + 250.0, Z = loc.Z + 100.0 },
                Scale3D     = { X = 1.0, Y = 1.0, Z = 1.0 },
            }
            local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
            local ok2, err2 = pcall(function()
                -- 6th arg is ESpawnActorScaleMethod, new in 5.3. 0 = OverrideRootScale.
                local pawn = gs:BeginDeferredActorSpawnFromClass(world, charCls, xform, 2, c, 0)
                if not pawn or not pawn:IsValid() then error("deferred spawn returned nothing") end
                gs:FinishSpawningActor(pawn, xform, 0)
                log("HS2: spawned " .. className(pawn))
                c:Possess(pawn)
            end)
            if not ok2 then log("HS2: manual spawn failed -- " .. tostring(err2)) end
            local p2 = safe(function() return c.Pawn end, nil)
            log("HS2: final pawn = " .. ((p2 and p2:IsValid()) and className(p2) or "STILL NONE"))
        end
    end
end

RegisterConsoleCommandHandler("sdmp_hostspawn2", function()
    ExecuteInGameThread(hostSpawn2)
    return true
end)

log("SDMPDiag: sdmp_hostspawn2 - engine RestartPlayer first, manual spawn as fallback.")

-- Run on the CLIENT. The pawn exists but won't move. Three usual suspects:
-- the controller is still in UI input mode from the menu, the client-side
-- possession setup (ClientRestart, which builds the input component) never
-- ran, or the pawn came through as a SimulatedProxy the client can't drive.
-- Report all three, then try the fixes.
local function fixInput()
    local pc = UEHelpers.GetPlayerController()
    if not pc or not pc:IsValid() then log("IN: no PlayerController"); return end

    local pawn = safe(function() return pc.Pawn end, nil)
    if not (pawn and pawn:IsValid()) then log("IN: no pawn to drive"); return end

    log("IN: pawn=" .. className(pawn) ..
        "  role=" .. (ROLE[safe(function() return pawn.Role end, -1)] or "?") ..
        "  remoteRole=" .. (ROLE[safe(function() return pawn.RemoteRole end, -1)] or "?"))
    log("IN: bShowMouseCursor=" .. tostring(safe(function() return pc.bShowMouseCursor end, "?")) ..
        "  AcknowledgedPawn=" .. (function()
            local a = safe(function() return pc.AcknowledgedPawn end, nil)
            return (a and a:IsValid()) and className(a) or "NONE" end)())

    -- If the client never acknowledged the pawn, the possession handshake is
    -- incomplete and input was never wired up locally.
    local ack = safe(function() return pc.AcknowledgedPawn end, nil)
    if not (ack and ack:IsValid()) then
        log("IN: no AcknowledgedPawn -- calling ClientRestart to finish possession")
        local ok, err = pcall(function() pc:ClientRestart(pawn) end)
        log("IN: ClientRestart -> " .. (ok and "called" or ("threw: " .. tostring(err))))
    end

    -- Menu left us in UI input mode.
    local wbl = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    if wbl and wbl:IsValid() then
        local ok = pcall(function() wbl:SetInputMode_GameOnly(pc) end)
        log("IN: SetInputMode_GameOnly -> " .. tostring(ok))
    else
        log("IN: WidgetBlueprintLibrary not found")
    end
    pcall(function() pc.bShowMouseCursor = false end)
    pcall(function() pc:EnableInput(pc) end)

    log("IN: done. Try moving.")
end

RegisterConsoleCommandHandler("sdmp_input", function()
    ExecuteInGameThread(fixInput)
    return true
end)

log("SDMPDiag: sdmp_input (on the client) reports and repairs input/possession state.")

-- v2. Last run ruled out the interesting causes: role=AutonomousProxy and
-- AcknowledgedPawn set, so possession is completely correct and the client is
-- allowed to drive. What's left is input plumbing.
--   * SetInputMode_GameOnly returned false - arity again, UE5 takes
--     (Target, bFlushInput).
--   * bShowMouseCursor=true, so we're in menu input mode.
--   * The game is on Enhanced Input. IMC_General is almost certainly added in
--     BeginPlay behind an IsLocallyControlled check, and on a client the pawn's
--     BeginPlay can run before the controller is assigned - so it gets skipped
--     and there are no bindings at all.
local IMC_PATH = "/Game/Input/IMC_General.IMC_General"

local function fixInput2()
    local pc = UEHelpers.GetPlayerController()
    if not pc or not pc:IsValid() then log("IN2: no PlayerController"); return end
    local pawn = safe(function() return pc.Pawn end, nil)
    log("IN2: pawn=" .. ((pawn and pawn:IsValid()) and className(pawn) or "NONE") ..
        "  role=" .. (pawn and (ROLE[safe(function() return pawn.Role end, -1)] or "?") or "-"))

    -- 1. input mode, with the argument it actually wants
    local wbl = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    if wbl and wbl:IsValid() then
        local ok = pcall(function() wbl:SetInputMode_GameOnly(pc, false) end)
        log("IN2: SetInputMode_GameOnly(pc,false) -> " .. tostring(ok))
        if not ok then
            log("IN2: retrying with one arg -> " ..
                tostring(pcall(function() wbl:SetInputMode_GameOnly(pc) end)))
        end
    end

    local okc = pcall(function() pc.bShowMouseCursor = false end)
    log("IN2: bShowMouseCursor=false -> " .. tostring(okc) ..
        " (now " .. tostring(safe(function() return pc.bShowMouseCursor end, "?")) .. ")")

    -- 2. enhanced input bindings
    local sub = nil
    pcall(function() sub = FindFirstOf("EnhancedInputLocalPlayerSubsystem") end)
    if not (sub and sub:IsValid()) then
        log("IN2: no EnhancedInputLocalPlayerSubsystem found")
    else
        local imc = StaticFindObject(IMC_PATH)
        if not (imc and imc:IsValid()) then
            log("IN2: IMC_General not loaded -- can't add mappings")
        else
            local ok3 = pcall(function()
                sub:AddMappingContext(imc, 0, { bIgnoreAllPressedKeysUntilRelease = false })
            end)
            log("IN2: AddMappingContext(IMC_General, 0, opts) -> " .. tostring(ok3))
            if not ok3 then
                log("IN2: retrying with two args -> " ..
                    tostring(pcall(function() sub:AddMappingContext(imc, 0) end)))
            end
        end
    end

    pcall(function() pc:EnableInput(pc) end)
    log("IN2: done. Try moving.")
end

RegisterConsoleCommandHandler("sdmp_input2", function()
    ExecuteInGameThread(fixInput2)
    return true
end)

log("SDMPDiag: sdmp_input2 - input mode with correct arity, plus IMC_General.")

-- Same shape of bug as DefaultPawnClass, most likely: GameMode.HUDClass never
-- set, because single player builds its HUD through the load-save flow rather
-- than letting the engine spawn one per controller. No AHUD means none of the
-- game's UMG widgets ever get created on the client.
local HUD_PATH = "/Game/Blueprints/HUD_Game.HUD_Game_C"
local SMOOTH = { [0]="Disabled", [1]="Linear", [2]="Exponential", [3]="Replay" }

local function fixHud()
    local pc = UEHelpers.GetPlayerController()
    if not pc or not pc:IsValid() then log("HUD: no PlayerController"); return end

    local hud = safe(function() return pc.MyHUD end, nil)
    log("HUD: MyHUD = " .. ((hud and hud:IsValid()) and className(hud) or "NONE"))

    local hudCls = StaticFindObject(HUD_PATH)
    if not (hudCls and hudCls:IsValid()) then log("HUD: HUD_Game_C not found"); return end

    -- host: make sure anyone who joins later gets one
    local world = UEHelpers.GetWorld()
    local gm = world and safe(function() return world.AuthorityGameMode end, nil) or nil
    if gm and gm:IsValid() then
        local hc = safe(function() return gm.HUDClass end, nil)
        log("HUD: GameMode.HUDClass = " ..
            ((hc and hc:IsValid()) and safe(function() return hc:GetFName():ToString() end, "?") or "NONE"))
        if not (hc and hc:IsValid()) then
            log("HUD: setting GameMode.HUDClass -> " .. tostring(pcall(function() gm.HUDClass = hudCls end)))
        end
    end

    if not (hud and hud:IsValid()) then
        local ok, err = pcall(function() pc:ClientSetHUD(hudCls) end)
        log("HUD: ClientSetHUD -> " .. (ok and "called" or ("threw: " .. tostring(err))))
        local h2 = safe(function() return pc.MyHUD end, nil)
        log("HUD: MyHUD is now " .. ((h2 and h2:IsValid()) and className(h2) or "STILL NONE"))
    end
end

-- Is the stutter the network, or just two copies of a 22k-actor UE5 world
-- fighting over one GPU? Read the numbers instead of guessing.
local function moveInfo()
    local pc = UEHelpers.GetPlayerController()
    if not pc or not pc:IsValid() then log("MV: no PlayerController"); return end

    local ps = safe(function() return pc.PlayerState end, nil)
    if ps and ps:IsValid() then
        log("MV: ping=" .. tostring(safe(function() return ps.ExactPing end, "?")) ..
            "ms  compressed=" .. tostring(safe(function() return ps.Ping end, "?")))
    end

    local pawn = safe(function() return pc.Pawn end, nil)
    if not (pawn and pawn:IsValid()) then log("MV: no pawn"); return end
    local cm = safe(function() return pawn.CharacterMovement end, nil)
    if not (cm and cm:IsValid()) then log("MV: no CharacterMovement"); return end

    local sm = safe(function() return cm.NetworkSmoothingMode end, nil)
    log("MV: NetworkSmoothingMode=" .. tostring(SMOOTH[sm] or sm) ..
        "  MaxSmoothUpdateDist=" .. tostring(safe(function() return cm.NetworkMaxSmoothUpdateDistance end, "?")) ..
        "  NoSmoothUpdateDist=" .. tostring(safe(function() return cm.NetworkNoSmoothUpdateDistance end, "?")))
    log("MV: NetworkSimulatedSmoothLocationTime=" ..
        tostring(safe(function() return cm.NetworkSimulatedSmoothLocationTime end, "?")) ..
        "  ServerAcceptClientAuthoritativePosition=" ..
        tostring(safe(function() return cm.bServerAcceptClientAuthoritativePosition end, "?")))
    log("MV: NetUpdateFrequency=" .. tostring(safe(function() return pawn.NetUpdateFrequency end, "?")) ..
        "  MinNetUpdateFrequency=" .. tostring(safe(function() return pawn.MinNetUpdateFrequency end, "?")))
end

RegisterConsoleCommandHandler("sdmp_hud", function() ExecuteInGameThread(fixHud) return true end)
RegisterConsoleCommandHandler("sdmp_move", function() ExecuteInGameThread(moveInfo) return true end)

log("SDMPDiag: sdmp_hud creates the client HUD, sdmp_move reports movement/ping numbers.")

-- MyHUD exists (HUD_Game_C), so HUDClass isn't the problem. The game's UI is
-- assembled from many separate widgets - Compass, TimeUI, medical bars - built
-- during the normal start flow. A client whose character arrived via
-- ServerRestartPlayer skips all of it. Almost certainly the same
-- BeginPlay-before-controller race that ate the input context, which would
-- mean one fix covers both. Enumerating first, since that's what found
-- ServerRestartPlayer.
local function pawnFuncs()
    local pc = UEHelpers.GetPlayerController()
    local pawn = pc and safe(function() return pc.Pawn end, nil) or nil
    if not (pawn and pawn:IsValid()) then log("PF: no pawn"); return end

    local cls = safe(function() return pawn:GetClass() end, nil)
    local guard = 0
    while cls and cls:IsValid() and guard < 4 do
        log("PF: --- " .. safe(function() return cls:GetFName():ToString() end, "?") .. " ---")
        pcall(function()
            cls:ForEachFunction(function(fn)
                local n = safe(function() return fn:GetFName():ToString() end, "?")
                if n:match("UI") or n:match("Widget") or n:match("HUD")
                   or n:match("Init") or n:match("Setup") or n:match("Create")
                   or n:match("Possess") or n:match("BeginPlay") then
                    log("PF:   " .. n)
                end
            end)
        end)
        cls = safe(function() return cls:GetSuperStruct() end, nil)
        guard = guard + 1
    end

    -- components often own their own UI setup
    pcall(function()
        local comps = pawn:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.ActorComponent"))
        if comps then
            log("PF: " .. #comps .. " components")
            for i = 1, math.min(#comps, 40) do
                log("PF:   comp " .. className(comps[i]))
            end
        end
    end)
end

-- The earlier ping read returned object wrappers. UE5 has a proper accessor.
local function pingInfo()
    local pc = UEHelpers.GetPlayerController()
    local ps = pc and safe(function() return pc.PlayerState end, nil) or nil
    if not (ps and ps:IsValid()) then log("PING: no PlayerState"); return end
    local ok, v = pcall(function() return ps:GetPingInMilliseconds() end)
    log("PING: " .. (ok and (tostring(v) .. " ms") or ("GetPingInMilliseconds threw: " .. tostring(v))))
end

RegisterConsoleCommandHandler("sdmp_pawnfuncs", function() ExecuteInGameThread(pawnFuncs) return true end)
RegisterConsoleCommandHandler("sdmp_ping", function() ExecuteInGameThread(pingInfo) return true end)

log("SDMPDiag: sdmp_pawnfuncs lists pawn UI/setup functions, sdmp_ping reports real ping.")

-- stat unit says host 7.55ms and client 5.77ms - both well over 130fps. So the
-- stutter is not performance and the movement config is stock, which leaves the
-- net driver's own throttles. UE ships them tuned for 2004 broadband:
--   NetServerMaxTickRate  30   - the whole server replicates 30x/sec
--   MaxClientRate         10000 bytes/sec
--   MaxInternetClientRate 10000 bytes/sec
-- 10 KB/s across a world with thousands of relevant replicating actors means
-- updates queue and the client renders stale positions. That reads exactly like
-- tearing. Run on the HOST.
local function netPerf()
    local world = UEHelpers.GetWorld()
    if not world or not world:IsValid() then log("NP: no world"); return end
    local nd = safe(function() return world.NetDriver end, nil)
    if not (nd and nd:IsValid()) then log("NP: no NetDriver -- run on the HOST"); return end

    local function show(tag)
        log(("NP[%s]: ServerMaxTickRate=%s  MaxClientRate=%s  MaxInternetClientRate=%s  NetServerMaxTickRate=%s"):format(
            tag,
            tostring(safe(function() return nd.NetServerMaxTickRate end, "?")),
            tostring(safe(function() return nd.MaxClientRate end, "?")),
            tostring(safe(function() return nd.MaxInternetClientRate end, "?")),
            tostring(safe(function() return nd.NetServerMaxTickRate end, "?"))))
        local conns = safe(function() return nd.ClientConnections end, nil)
        if conns then
            for i = 1, safe(function() return #conns end, 0) do
                pcall(function()
                    local c = conns[i]
                    log(("NP[%s]: conn %d CurrentNetSpeed=%s"):format(
                        tag, i, tostring(safe(function() return c.CurrentNetSpeed end, "?"))))
                end)
            end
        end
    end

    show("before")

    pcall(function() nd.NetServerMaxTickRate = 60 end)
    pcall(function() nd.MaxClientRate = 200000 end)
    pcall(function() nd.MaxInternetClientRate = 200000 end)

    -- the per-connection speed is negotiated at join, so bump the live ones too
    local conns = safe(function() return nd.ClientConnections end, nil)
    if conns then
        for i = 1, safe(function() return #conns end, 0) do
            pcall(function() conns[i].CurrentNetSpeed = 200000 end)
        end
    end

    show("after")
    log("NP: done. Move the client around and see if it's smoother.")
end

RegisterConsoleCommandHandler("sdmp_netperf", function() ExecuteInGameThread(netPerf) return true end)

log("SDMPDiag: sdmp_netperf (on the host) reports and raises the net driver throttles.")

-- sdmp_pawnfuncs found it. BP_PlayerCharacter_C carries the whole client UI
-- surface as client RPCs the server is meant to fire after possession:
--   Client_AddUI            builds it
--   Client_UpdateHealthUI / Stamina / Hunger / Thirst / Oxygen / Radiation
--   ShowCompassWidget, SetUIVisibility, GetInGameUI, ClearUI
-- None of it runs for a player the server restarted by hand, which is why the
-- host's HUD is fine and the client has nothing. Run on the CLIENT.
local UI_BUILD  = { "Client_AddUI", "ShowCompassWidget" }
local UI_UPDATE = {
    "Client_UpdateHealthUI", "Client_UpdateStaminaUI", "Client_UpdateHungerUI",
    "Client_UpdateThirstUI", "Client_UpdateOxygenUI", "Client_UpdateRadiationUI",
}

local function buildUI()
    local pc = UEHelpers.GetPlayerController()
    local pawn = pc and safe(function() return pc.Pawn end, nil) or nil
    if not (pawn and pawn:IsValid()) then log("UI: no pawn"); return end

    local existing = safe(function() return pawn:GetInGameUI() end, nil)
    log("UI: GetInGameUI before = " .. tostring(existing))

    for _, name in ipairs(UI_BUILD) do
        if safe(function() return pawn[name] end, nil) ~= nil then
            -- ShowCompassWidget takes Show? (bool)
            local ok, err = pcall(function() if name == "ShowCompassWidget" then pawn[name](pawn, true) else pawn[name](pawn) end end)
            log("UI: " .. name .. " -> " .. (ok and "called" or ("threw: " .. tostring(err))))
        else
            log("UI: no such function " .. name)
        end
    end

    -- visibility is a separate flag from existence. SetUIVisibility(true) makes
    -- the HUD "Visible", and it covers the whole screen, so it took every click
    -- meant for the inventory under it (bug report on 0.1.14: joiner can't use
    -- the inventory). The host's HUD is SelfHitTestInvisible (4): shown, but
    -- clicks go through.
    pcall(function() pawn:SetUIVisibility(true) end)
    for _, w in ipairs(safe(function() return FindAllOf("BP_Ingame_C") end, nil) or {}) do
        if safe(function() return w:IsValid() and w:IsInViewport() end, false) then
            log("UI: HUD lets clicks through -> " .. tostring(pcall(function() w:SetVisibility(4) end)))
        end
    end

    -- nudge each bar so they draw with real values rather than empty; each
    -- update takes the new value
    local VAL = {
        Client_UpdateHealthUI = { "MedicalComponent", "Health" },
        Client_UpdateStaminaUI = { "StaminaComponent", "CurrentStamina" },
        Client_UpdateHungerUI = { "Hunger&ThirstComponent", "CurrentHunger" },
        Client_UpdateThirstUI = { "Hunger&ThirstComponent", "CurrentThirst" },
        Client_UpdateRadiationUI = { "RadiationComponent", "CurrentRadiation" },
    }
    for _, name in ipairs(UI_UPDATE) do
        local src = VAL[name]
        local v = src and safe(function() return pawn[src[1]][src[2]] end, nil)
        if type(v) == "number" and safe(function() return pawn[name] end, nil) ~= nil then
            local ok = pcall(function() pawn[name](pawn, v) end)
            log(("UI: %s(%.0f) -> %s"):format(name, v, tostring(ok)))
        end
    end

    log("UI: GetInGameUI after = " .. tostring(safe(function() return pawn:GetInGameUI() end, nil)))
end

RegisterConsoleCommandHandler("sdmp_ui", function() ExecuteInGameThread(buildUI) return true end)

log("SDMPDiag: sdmp_ui (on the client) calls Client_AddUI and the update RPCs.")

-- Hunch: the zombies and the choppiness are one bug. Zombies chase the client
-- but never attack, which is what you'd see if the server's copy of the client
-- pawn sits somewhere the client isn't - the AI walks to a ghost and never
-- reaches attack range. That same divergence is what choppy movement looks
-- like from the client side. Run sdmp_pos on BOTH within a second of each
-- other while the client is running, and compare.
local function posDump()
    local world = UEHelpers.GetWorld()
    local isHost = world and safe(function() return world.AuthorityGameMode end, nil) ~= nil
    log("POS: side=" .. (isHost and "HOST" or "CLIENT"))

    for i, c in ipairs(listControllers()) do
        local p = safe(function() return c.Pawn end, nil)
        if p and p:IsValid() then
            local loc = safe(function() return p:K2_GetActorLocation() end, nil)
            local vel = safe(function() return p:GetVelocity() end, nil)
            log(("POS[%d]: role=%s  loc=%s  vel=%s"):format(
                i,
                ROLE[safe(function() return p.Role end, -1)] or "?",
                loc and ("%.0f %.0f %.0f"):format(loc.X, loc.Y, loc.Z) or "?",
                vel and ("%.0f"):format(math.sqrt(vel.X*vel.X + vel.Y*vel.Y)) or "?"))
        end
    end
end

-- 30 was the default and 60 may still not be enough for a survival game where
-- you notice every hitch. Tunable so we can find the knee.
local function setTick(n)
    local world = UEHelpers.GetWorld()
    local nd = world and safe(function() return world.NetDriver end, nil) or nil
    if not (nd and nd:IsValid()) then log("TICK: no NetDriver -- run on the HOST"); return end
    pcall(function() nd.NetServerMaxTickRate = n end)
    log("TICK: NetServerMaxTickRate = " .. tostring(safe(function() return nd.NetServerMaxTickRate end, "?")))
end

RegisterConsoleCommandHandler("sdmp_pos",    function() ExecuteInGameThread(posDump) return true end)
RegisterConsoleCommandHandler("sdmp_tick60", function() ExecuteInGameThread(function() setTick(60)  end) return true end)
RegisterConsoleCommandHandler("sdmp_tick120",function() ExecuteInGameThread(function() setTick(120) end) return true end)

log("SDMPDiag: sdmp_pos on both sides to compare positions; sdmp_tick60/120 on the host.")

-- Positions matched exactly, so the ghost theory is dead and both symptoms
-- need explaining some other way. Two samples with vel=0 told us nothing about
-- what happens while actually moving, so sample it properly: 40 readings at
-- 100ms on each side, then diff the traces. A client whose own position is
-- smooth locally but arrives at the server in 30hz steps looks exactly like
-- this, and a trace shows it where two snapshots can't.
local function track(tag)
    local n = 0
    log("TRK: starting 4s trace [" .. tag .. "]")
    LoopAsync(100, function()
        n = n + 1
        ExecuteInGameThread(function()
            for i, c in ipairs(listControllers()) do
                local p = safe(function() return c.Pawn end, nil)
                if p and p:IsValid() then
                    local loc = safe(function() return p:K2_GetActorLocation() end, nil)
                    local vel = safe(function() return p:GetVelocity() end, nil)
                    if loc then
                        log(("TRK[%s] %02d pawn%d role=%s %.0f %.0f %.0f spd=%.0f"):format(
                            tag, n, i,
                            ROLE[safe(function() return p.Role end, -1)] or "?",
                            loc.X, loc.Y, loc.Z,
                            vel and math.sqrt(vel.X*vel.X + vel.Y*vel.Y) or -1))
                    end
                end
            end
        end)
        return n >= 40
    end)
end

-- "No health lost" might mean no damage, or it might mean damage landing with
-- a health bar that never updates - Client_UpdateHealthUI wanted a parameter we
-- never passed, so the bar could be lying. Read the real numbers off the server.
local function statDump()
    for i, c in ipairs(listControllers()) do
        local p = safe(function() return c.Pawn end, nil)
        if not (p and p:IsValid()) then goto continue end
        log("ST: --- pawn " .. i .. " " .. className(p) .. " ---")
        local cls = safe(function() return p:GetClass() end, nil)
        pcall(function()
            cls:ForEachProperty(function(prop)
                local pn = safe(function() return prop:GetFName():ToString() end, "")
                if pn:match("[Hh]ealth") or pn:match("[Ss]tamina") or pn:match("[Hh]unger")
                   or pn:match("[Tt]hirst") or pn:match("[Dd]amage") or pn:match("[Dd]ead")
                   or pn:match("[Aa]live") or pn:match("Invuln") or pn:match("[Gg]odMode") then
                    local v = safe(function() return p[pn] end, nil)
                    log(("ST:   %s = %s"):format(pn, tostring(v)))
                end
            end)
        end)
        ::continue::
    end
end

RegisterConsoleCommandHandler("sdmp_track_host",   function() track("HOST")   return true end)
RegisterConsoleCommandHandler("sdmp_track_client", function() track("CLIENT") return true end)
RegisterConsoleCommandHandler("sdmp_stats", function() ExecuteInGameThread(statDump) return true end)

log("SDMPDiag: sdmp_track_host / sdmp_track_client trace positions; sdmp_stats reads real health.")

-- The trace settled it. Client moves smoothly 0->400 speed over 4 seconds; the
-- server's copy of that same pawn never moves at all, spd=0 the whole time,
-- ~900 units from where the client actually is. The server is not receiving or
-- not applying ServerMove. That single fact explains all three symptoms: the
-- client predicts forward and gets yanked back (choppy), the AI walks to a
-- position the player left long ago (zombies chase, never attack), and nothing
-- ever hits you (health never drops).
-- ServerMove is an RPC, and RPCs need ownership. Check the chain.
local MOVEMODE = { [0]="None", [1]="Walking", [2]="NavWalking", [3]="Falling",
                   [4]="Swimming", [5]="Flying", [6]="Custom" }

local function ownDump()
    local world = UEHelpers.GetWorld()
    local gm = world and safe(function() return world.AuthorityGameMode end, nil) or nil
    local side = (gm and gm:IsValid()) and "HOST" or "CLIENT"
    log("OWN: side=" .. side)

    for i, c in ipairs(listControllers()) do
        local p = safe(function() return c.Pawn end, nil)
        if p and p:IsValid() then
            local owner = safe(function() return p.Owner end, nil)
            local ctrl  = safe(function() return p.Controller end, nil)
            log(("OWN[%d]: pawn=%s role=%s/%s"):format(i, className(p),
                ROLE[safe(function() return p.Role end, -1)] or "?",
                ROLE[safe(function() return p.RemoteRole end, -1)] or "?"))
            log(("OWN[%d]:   Owner=%s  Controller=%s  bReplicateMovement=%s"):format(i,
                (owner and owner:IsValid()) and className(owner) or "NONE",
                (ctrl and ctrl:IsValid()) and className(ctrl) or "NONE",
                tostring(safe(function() return p.bReplicateMovement end, "?"))))

            local cm = safe(function() return p.CharacterMovement end, nil)
            if cm and cm:IsValid() then
                log(("OWN[%d]:   MovementMode=%s  MaxWalkSpeed=%s  bIsActive=%s"):format(i,
                    tostring(MOVEMODE[safe(function() return cm.MovementMode end, -1)] or "?"),
                    tostring(safe(function() return cm.MaxWalkSpeed end, "?")),
                    tostring(safe(function() return cm.bIsActive end, "?"))))
            else
                log(("OWN[%d]:   no CharacterMovement"):format(i))
            end

            local ok, locctl = pcall(function() return p:IsLocallyControlled() end)
            log(("OWN[%d]:   IsLocallyControlled=%s"):format(i, ok and tostring(locctl) or "n/a"))
        end
    end
end

-- If Owner is wrong, ServerMove gets dropped server-side as unowned. Cheap to
-- test: re-assert it and re-possess.
local function reOwn()
    local world = UEHelpers.GetWorld()
    local gm = world and safe(function() return world.AuthorityGameMode end, nil) or nil
    if not (gm and gm:IsValid()) then log("RO: run on the HOST"); return end

    for i, c in ipairs(listControllers()) do
        local p = safe(function() return c.Pawn end, nil)
        if p and p:IsValid() then
            local owner = safe(function() return p.Owner end, nil)
            local same = (owner and owner:IsValid()) and (className(owner) == className(c))
            log(("RO[%d]: Owner=%s controller=%s"):format(i,
                (owner and owner:IsValid()) and className(owner) or "NONE", className(c)))
            if not same then
                log(("RO[%d]: re-asserting ownership"):format(i))
                pcall(function() p:SetOwner(c) end)
                pcall(function() c:UnPossess() end)
                pcall(function() c:Possess(p) end)
                log(("RO[%d]: Owner now %s"):format(i, (function()
                    local o = safe(function() return p.Owner end, nil)
                    return (o and o:IsValid()) and className(o) or "NONE" end)()))
            end
        end
    end
end

RegisterConsoleCommandHandler("sdmp_own",   function() ExecuteInGameThread(ownDump) return true end)
RegisterConsoleCommandHandler("sdmp_reown", function() ExecuteInGameThread(reOwn)   return true end)

log("SDMPDiag: sdmp_own dumps ownership/movement state; sdmp_reown (host) re-asserts it.")

-- Host trace shows the client hitting 750 speed while MaxWalkSpeed reads 400 on
-- both sides. Sprint is almost certainly a client-local MaxWalkSpeed change the
-- server never hears about, so the server simulates 400, sees 750, and corrects
-- the client backwards every tick. That is exactly "freezes mid run but keeps
-- going". Single player never notices because there's nobody to disagree with.
--
-- sdmp_speedwatch logs MaxWalkSpeed alongside speed so we can watch them
-- diverge. sdmp_speedfix raises it on the server's copy so it stops arguing -
-- a blunt test of the theory, not the real fix. The real fix is making the
-- sprint state replicate.
local function speedWatch(tag)
    local n = 0
    log("SPD: watching 4s [" .. tag .. "]")
    LoopAsync(100, function()
        n = n + 1
        ExecuteInGameThread(function()
            for i, c in ipairs(listControllers()) do
                local p = safe(function() return c.Pawn end, nil)
                local cm = p and p:IsValid() and safe(function() return p.CharacterMovement end, nil) or nil
                if cm and cm:IsValid() then
                    local vel = safe(function() return p:GetVelocity() end, nil)
                    log(("SPD[%s] %02d pawn%d spd=%.0f MaxWalk=%s mode=%s"):format(
                        tag, n, i,
                        vel and math.sqrt(vel.X*vel.X + vel.Y*vel.Y) or -1,
                        tostring(safe(function() return cm.MaxWalkSpeed end, "?")),
                        tostring(MOVEMODE[safe(function() return cm.MovementMode end, -1)] or "?")))
                end
            end
        end)
        return n >= 40
    end)
end

local function speedFix(v)
    local world = UEHelpers.GetWorld()
    local gm = world and safe(function() return world.AuthorityGameMode end, nil) or nil
    if not (gm and gm:IsValid()) then log("SF: run on the HOST"); return end
    for i, c in ipairs(listControllers()) do
        local p = safe(function() return c.Pawn end, nil)
        local cm = p and p:IsValid() and safe(function() return p.CharacterMovement end, nil) or nil
        if cm and cm:IsValid() then
            pcall(function() cm.MaxWalkSpeed = v end)
            log(("SF[%d]: MaxWalkSpeed -> %s"):format(i,
                tostring(safe(function() return cm.MaxWalkSpeed end, "?"))))
        end
    end
    log("SF: server will stop correcting up to " .. v .. ". Move the client and see.")
end

RegisterConsoleCommandHandler("sdmp_speedwatch_host",   function() speedWatch("HOST")   return true end)
RegisterConsoleCommandHandler("sdmp_speedwatch_client", function() speedWatch("CLIENT") return true end)
RegisterConsoleCommandHandler("sdmp_speedfix", function() ExecuteInGameThread(function() speedFix(900.0) end) return true end)

log("SDMPDiag: sdmp_speedwatch_host/_client logs MaxWalkSpeed vs actual; sdmp_speedfix on host.")

-- It's the client's OWN pawn stuttering. That one should be locally predicted
-- and completely immune to network rate, so either prediction isn't running on
-- it or its updates are being starved. The video's character-region cadence
-- works out around 15Hz, which is far slower than the 120Hz tick we set - that
-- gap is the thing to explain.
--
-- sdmp_fine samples every 20ms for 2s. If the position advances in even little
-- steps every sample, prediction is running and the stutter is elsewhere. If it
-- moves in ~15 chunky jumps, it's being driven by replication like a remote
-- actor and prediction is dead.
local function fineTrace()
    local n = 0
    log("FINE: 2s at 20ms")
    LoopAsync(20, function()
        n = n + 1
        ExecuteInGameThread(function()
            local pc = UEHelpers.GetPlayerController()
            local p = pc and safe(function() return pc.Pawn end, nil) or nil
            if p and p:IsValid() then
                local l = safe(function() return p:K2_GetActorLocation() end, nil)
                if l then log(("FINE %03d %.1f %.1f %.1f"):format(n, l.X, l.Y, l.Z)) end
            end
        end)
        return n >= 100
    end)
end

-- With 4200 replicating actors competing, a pawn on default priority can get
-- starved down to a few updates a second no matter what the tick rate is.
-- Players should always win that contest. Run on the HOST.
local function priorityFix()
    local world = UEHelpers.GetWorld()
    local gm = world and safe(function() return world.AuthorityGameMode end, nil) or nil
    if not (gm and gm:IsValid()) then log("PRI: run on the HOST"); return end

    for i, c in ipairs(listControllers()) do
        local p = safe(function() return c.Pawn end, nil)
        if p and p:IsValid() then
            log(("PRI[%d]: before  NetPriority=%s  bAlwaysRelevant=%s  NetUpdateFreq=%s  MinNetUpdateFreq=%s"):format(i,
                tostring(safe(function() return p.NetPriority end, "?")),
                tostring(safe(function() return p.bAlwaysRelevant end, "?")),
                tostring(safe(function() return p.NetUpdateFrequency end, "?")),
                tostring(safe(function() return p.MinNetUpdateFrequency end, "?"))))
            pcall(function() p.NetPriority = 20.0 end)
            pcall(function() p.bAlwaysRelevant = true end)
            pcall(function() p.NetUpdateFrequency = 120.0 end)
            pcall(function() p.MinNetUpdateFrequency = 60.0 end)
            pcall(function() p:ForceNetUpdate() end)
            log(("PRI[%d]: after   NetPriority=%s  bAlwaysRelevant=%s  NetUpdateFreq=%s  MinNetUpdateFreq=%s"):format(i,
                tostring(safe(function() return p.NetPriority end, "?")),
                tostring(safe(function() return p.bAlwaysRelevant end, "?")),
                tostring(safe(function() return p.NetUpdateFrequency end, "?")),
                tostring(safe(function() return p.MinNetUpdateFrequency end, "?"))))
        end
    end
end

RegisterConsoleCommandHandler("sdmp_fine",    function() fineTrace() return true end)
RegisterConsoleCommandHandler("sdmp_priority",function() ExecuteInGameThread(priorityFix) return true end)

log("SDMPDiag: sdmp_fine 20ms trace; sdmp_priority (host) stops player pawns being starved.")

-- sdmp_fine nailed the shape of it. At 750 units/sec a 20ms step should be a
-- steady 15 units. Instead: 15 3 14 17 37 18 8 15 31 15 19 15 0 19 31 5 ...
-- Stalls at 0-3, then jumps of 28-37, which is two or three steps arriving at
-- once. Position is being written in server-sized chunks rather than predicted
-- forward. Priority made no difference and it was already NetPriority 3 with
-- NetUpdateFrequency 100, so starvation is out too.
--
-- One clean bisect left. Trace every pawn, not just the local one, and have the
-- HOST run while the CLIENT records. The host's character on the client is a
-- simulated proxy:
--   host's char also stutters  -> general replication smoothing, tune
--                                 NetworkSmoothingMode, ordinary problem
--   only our own stutters      -> client prediction genuinely isn't running,
--                                 which is a real engine-level fault
local function fineAll(tag)
    local n = 0
    log("FINE2: 2s at 20ms [" .. tag .. "]")
    LoopAsync(20, function()
        n = n + 1
        ExecuteInGameThread(function()
            for i, c in ipairs(listControllers()) do
                local p = safe(function() return c.Pawn end, nil)
                if p and p:IsValid() then
                    local l = safe(function() return p:K2_GetActorLocation() end, nil)
                    if l then
                        log(("FINE2[%s] %03d p%d %s %.1f %.1f"):format(
                            tag, n, i,
                            ROLE[safe(function() return p.Role end, -1)] or "?",
                            l.X, l.Y))
                    end
                end
            end
        end)
        return n >= 100
    end)
end

RegisterConsoleCommandHandler("sdmp_fine2", function() fineAll("C") return true end)

log("SDMPDiag: sdmp_fine2 traces every pawn - run on the client while the HOST moves.")

-- Bisect result: the host's character is smooth on the client, our own is not.
-- Backwards from normal - a simulated proxy is interpolated, an autonomous one
-- is predicted and should be the smoother of the two. So prediction isn't
-- running on our pawn and it's being driven by corrections instead.
--
-- Same shape as every other bug in this game: the client-side setup ran before
-- possession completed, so it never took. reown skipped the re-possess because
-- ownership already looked right; this forces it, which makes the engine redo
-- the whole handshake - ClientRestart, input component, movement init - in the
-- correct order this time. Run on the HOST.
local function rePossess()
    local world = UEHelpers.GetWorld()
    local gm = world and safe(function() return world.AuthorityGameMode end, nil) or nil
    if not (gm and gm:IsValid()) then log("RP: run on the HOST"); return end

    for i, c in ipairs(listControllers()) do
        local p = safe(function() return c.Pawn end, nil)
        if not (p and p:IsValid()) then goto continue end
        -- leave the host's own alone, it's fine
        if safe(function() return c:IsLocalController() end, false) == true then
            log(("RP[%d]: skipping local (host) controller"):format(i))
            goto continue
        end

        log(("RP[%d]: forcing unpossess/possess on %s"):format(i, className(p)))
        pcall(function() c:UnPossess() end)
        pcall(function() c:Possess(p) end)
        local p2 = safe(function() return c.Pawn end, nil)
        log(("RP[%d]: pawn now %s"):format(i, (p2 and p2:IsValid()) and className(p2) or "NONE"))
        ::continue::
    end
    log("RP: done. On the client re-run sdmp_input2 and sdmp_ui, then move.")
end

-- Remote players have no PlayerController on a client, so controller-based
-- tracing can never see them. Enumerate characters instead.
local function fineChars()
    local n = 0
    log("FC: 2s at 20ms, all characters")
    LoopAsync(20, function()
        n = n + 1
        ExecuteInGameThread(function()
            pcall(function()
                local cs = FindAllOf("Character")
                if not cs then return end
                for i, ch in ipairs(cs) do
                    if ch:IsValid() and className(ch) == "BP_PlayerCharacter_C" then
                        local l = safe(function() return ch:K2_GetActorLocation() end, nil)
                        if l then
                            log(("FC %03d c%d %s %.1f %.1f"):format(n, i,
                                ROLE[safe(function() return ch.Role end, -1)] or "?", l.X, l.Y))
                        end
                    end
                end
            end)
        end)
        return n >= 100
    end)
end

RegisterConsoleCommandHandler("sdmp_repossess", function() ExecuteInGameThread(rePossess) return true end)
RegisterConsoleCommandHandler("sdmp_finechars", function() fineChars() return true end)

log("SDMPDiag: sdmp_repossess (host) redoes the possession handshake; sdmp_finechars traces all characters.")

-- Last runtime theory before this needs a proper pak mod.
-- Characters replicate movement THROUGH the movement component, which knows how
-- to reconcile with a predicting client. The plain ReplicatedMovement path does
-- not - it stamps the server transform straight onto the client. If both are
-- running, every update stomps whatever prediction produced, which is exactly
-- the stall-then-jump we measured.
-- Turning it off on the server for the client's pawn is diagnostic, not a fix:
-- if the stutter clears, we know what to change properly in the blueprint.
local function repMove(on)
    local world = UEHelpers.GetWorld()
    local gm = world and safe(function() return world.AuthorityGameMode end, nil) or nil
    if not (gm and gm:IsValid()) then log("RM: run on the HOST"); return end

    for i, c in ipairs(listControllers()) do
        local p = safe(function() return c.Pawn end, nil)
        if not (p and p:IsValid()) then goto continue end
        if safe(function() return c:IsLocalController() end, false) == true then
            log(("RM[%d]: leaving host's own pawn alone"):format(i))
            goto continue
        end
        log(("RM[%d]: bReplicateMovement %s -> %s"):format(i,
            tostring(safe(function() return p.bReplicateMovement end, "?")), tostring(on)))
        local ok = pcall(function() p:SetReplicateMovement(on) end)
        if not ok then pcall(function() p.bReplicateMovement = on end) end
        pcall(function() p:ForceNetUpdate() end)
        log(("RM[%d]: now %s"):format(i, tostring(safe(function() return p.bReplicateMovement end, "?"))))
        ::continue::
    end
    log("RM: move the client. If it's smooth now, generic transform replication was the culprit.")
end

RegisterConsoleCommandHandler("sdmp_repmove_off", function() ExecuteInGameThread(function() repMove(false) end) return true end)
RegisterConsoleCommandHandler("sdmp_repmove_on",  function() ExecuteInGameThread(function() repMove(true)  end) return true end)

log("SDMPDiag: sdmp_repmove_off (host) disables generic transform replication on the client's pawn.")

-- Stopped guessing and read the assets. Player_AnimBP has RootMotionBasedOnRootBone
-- and BP_PlayerCharacter has only two AddMovementInput calls - far too few for a
-- full locomotion system. So movement is coming out of the animation, not the
-- movement component.
--
-- ERootMotionMode::RootMotionFromEverything is documented as not supported in
-- networked games. The client extracts motion from its own animation, the server
-- runs its own animation state, and the two disagree every frame - which is the
-- stall-then-catch-up we measured, and why it's invisible in single player.
--   0 NoRootMotionExtraction   1 IgnoreRootMotion
--   2 RootMotionFromEverything 3 RootMotionFromMontagesOnly  <- the net-safe one
local RMM = { [0]="NoRootMotionExtraction", [1]="IgnoreRootMotion",
              [2]="RootMotionFromEverything", [3]="RootMotionFromMontagesOnly" }

local function rootMotion(setTo)
    for i, c in ipairs(listControllers()) do
        local p = safe(function() return c.Pawn end, nil)
        if not (p and p:IsValid()) then goto continue end
        local mesh = safe(function() return p.Mesh end, nil)
        if not (mesh and mesh:IsValid()) then
            log(("RMM[%d]: no Mesh"):format(i)); goto continue
        end
        local cur = safe(function() return mesh.RootMotionMode end, nil)
        log(("RMM[%d]: %s  RootMotionMode = %s (%s)"):format(i, className(p),
            tostring(cur), RMM[cur] or "?"))
        if setTo ~= nil then
            local ok = pcall(function() mesh.RootMotionMode = setTo end)
            local now = safe(function() return mesh.RootMotionMode end, nil)
            log(("RMM[%d]: set -> %s  now %s (%s)"):format(i, tostring(ok),
                tostring(now), RMM[now] or "?"))
        end
        ::continue::
    end
    if setTo ~= nil then log("RMM: move the client now.") end
end

RegisterConsoleCommandHandler("sdmp_rootmotion", function()
    ExecuteInGameThread(function() rootMotion(nil) end) return true end)
RegisterConsoleCommandHandler("sdmp_rootmotion_fix", function()
    ExecuteInGameThread(function() rootMotion(3) end) return true end)

log("SDMPDiag: sdmp_rootmotion reports RootMotionMode, sdmp_rootmotion_fix sets montages-only.")

-- RootMotionMode came back as a TrivialObject wrapper rather than a number.
-- UE4SS hands enum byte properties back that way, so unwrap it properly before
-- concluding anything.
local function enumVal(o)
    if o == nil then return nil, "nil" end
    if type(o) == "number" then return o, "number" end
    local ok, v = pcall(function() return o:get() end)
    if ok and type(v) == "number" then return v, "get()" end
    ok, v = pcall(function() return o:GetValue() end)
    if ok and type(v) == "number" then return v, "GetValue()" end
    ok, v = pcall(function() return tonumber(tostring(o)) end)
    if ok and type(v) == "number" then return v, "tostring" end
    return nil, "type=" .. type(o) .. " str=" .. tostring(o)
end

local function rootMotion2(setTo)
    for i, c in ipairs(listControllers()) do
        local p = safe(function() return c.Pawn end, nil)
        if not (p and p:IsValid()) then goto continue end
        local mesh = safe(function() return p.Mesh end, nil)
        if not (mesh and mesh:IsValid()) then
            log(("RM2[%d]: no Mesh"):format(i)); goto continue
        end

        local raw = safe(function() return mesh.RootMotionMode end, nil)
        local v, how = enumVal(raw)
        log(("RM2[%d]: %s RootMotionMode raw=%s  value=%s (%s) via %s"):format(
            i, className(p), tostring(raw), tostring(v), RMM[v] or "?", how))

        -- the anim instance carries its own root motion setting too
        local ai = safe(function() return mesh:GetAnimInstance() end, nil)
        if ai and ai:IsValid() then
            log(("RM2[%d]:   AnimInstance=%s  RootMotionMode=%s"):format(i, className(ai),
                tostring((enumVal(safe(function() return ai.RootMotionMode end, nil))))))
        end

        local cm = safe(function() return p.CharacterMovement end, nil)
        if cm and cm:IsValid() then
            log(("RM2[%d]:   HasAnimRootMotion=%s  bServerAcceptClientAuthoritativePosition=%s"):format(i,
                tostring(safe(function() return p:IsPlayingRootMotion() end, "?")),
                tostring(safe(function() return cm.bServerAcceptClientAuthoritativePosition end, "?"))))
        end

        if setTo ~= nil then
            local ok = pcall(function() mesh.RootMotionMode = setTo end)
            local nv = enumVal(safe(function() return mesh.RootMotionMode end, nil))
            log(("RM2[%d]: set %s -> ok=%s now=%s (%s)"):format(i, tostring(setTo),
                tostring(ok), tostring(nv), RMM[nv] or "?"))
        end
        ::continue::
    end
end

RegisterConsoleCommandHandler("sdmp_rootmotion2", function()
    ExecuteInGameThread(function() rootMotion2(nil) end) return true end)
RegisterConsoleCommandHandler("sdmp_rootmotion2_fix", function()
    ExecuteInGameThread(function() rootMotion2(3) end) return true end)

log("SDMPDiag: sdmp_rootmotion2 unwraps the enum properly; _fix sets montages-only.")

-- Root motion is out: AnimInstance RootMotionMode = 3, montages-only, already
-- the net-safe value, and IsPlayingRootMotion false.
--
-- More importantly the earlier 0/31 trace may have been my own instrument.
-- LoopAsync sleeps on a worker thread and queues onto the game thread; if the
-- game thread drains several queued callbacks in one frame, consecutive samples
-- read the same position and the next batch jumps. That IS the 0-then-double
-- pattern. So the thing four theories were built on might never have existed.
--
-- Sample from inside the frame instead. BlueprintUpdateAnimation is a real
-- UFunction that runs once per frame on the anim instance, so a hook there is
-- genuine per-frame data with no queueing in between.
local ftActive, ftN, ftLast, ftRows = false, 0, nil, {}

local function frameTrace()
    ftActive, ftN, ftLast, ftRows = true, 0, nil, {}
    log("FT: hooking BlueprintUpdateAnimation for 200 frames")
end

local okHook, errHook = pcall(function()
    RegisterHook("/Game/Blueprints/Player_AnimBP.Player_AnimBP_C:BlueprintUpdateAnimation",
    function(ctx)
        if not ftActive then return end
        local ok = pcall(function()
            local ai = ctx:get()
            local pawn = ai:GetOwningActor()
            if not (pawn and pawn:IsValid()) then return end
            -- only our own locally controlled character
            if safe(function() return pawn:IsLocallyControlled() end, false) ~= true then return end

            local l = pawn:K2_GetActorLocation()
            ftN = ftN + 1
            local step = 0.0
            if ftLast then
                step = math.sqrt((l.X-ftLast.x)^2 + (l.Y-ftLast.y)^2)
            end
            ftLast = { x = l.X, y = l.Y }
            ftRows[#ftRows+1] = step

            if ftN >= 200 then
                ftActive = false
                local parts = {}
                for i = 2, #ftRows do parts[#parts+1] = ("%.1f"):format(ftRows[i]) end
                log("FT: per-frame steps (units):")
                for i = 1, #parts, 40 do
                    log("FT:   " .. table.concat(parts, " ", i, math.min(i+39, #parts)))
                end
                local zero, big = 0, 0
                for i = 2, #ftRows do
                    if ftRows[i] < 0.05 then zero = zero + 1 end
                    if ftRows[i] > 20 then big = big + 1 end
                end
                log(("FT: %d frames, %d with no movement, %d jumps over 20 units"):format(
                    #ftRows, zero, big))
                log("FT: even steps = prediction is fine and the stutter is visual.")
                log("FT: zeros then jumps = the position really does stall.")
            end
        end)
        if not ok then ftActive = false; log("FT: hook body failed") end
    end)
end)
log("FT: hook registered = " .. tostring(okHook) .. (okHook and "" or (" err=" .. tostring(errHook))))

RegisterConsoleCommandHandler("sdmp_frametrace", function() frameTrace() return true end)

log("SDMPDiag: sdmp_frametrace samples inside the frame - no queueing artifact.")

-- The hook target didn't exist - BlueprintUpdateAnimation isn't implemented on
-- that anim blueprint - so nothing got sampled. But there's a simpler way to
-- settle whether the old trace was real: record world time with each sample.
--
-- If the "no movement" samples also show no time passing, they were batched
-- onto one frame and the stall was my instrument. If time advanced normally
-- while position didn't, the stall is real. Same data either way, and it
-- reports speed as step/dt so a steady 750 shows up as steady even if the
-- sampling is uneven.
local function fine3()
    local n, rows = 0, {}
    log("F3: sampling 120x with world time")
    LoopAsync(16, function()
        n = n + 1
        ExecuteInGameThread(function()
            local world = UEHelpers.GetWorld()
            local pc = UEHelpers.GetPlayerController()
            local p = pc and safe(function() return pc.Pawn end, nil) or nil
            if not (world and p and p:IsValid()) then return end
            local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
            local t = gs and safe(function() return gs:GetTimeSeconds(world) end, nil) or nil
            local l = safe(function() return p:K2_GetActorLocation() end, nil)
            if t and l then rows[#rows+1] = { t = t, x = l.X, y = l.Y } end

            if n >= 120 and #rows > 2 then
                local out = {}
                for i = 2, #rows do
                    local dt = rows[i].t - rows[i-1].t
                    local d  = math.sqrt((rows[i].x-rows[i-1].x)^2 + (rows[i].y-rows[i-1].y)^2)
                    out[#out+1] = ("dt=%.3f d=%.1f v=%.0f"):format(dt, d, dt > 0.0001 and d/dt or -1)
                end
                log("F3: dt / distance / implied speed")
                for i = 1, #out, 6 do
                    log("F3:   " .. table.concat(out, "  |  ", i, math.min(i+5, #out)))
                end
                local sameFrame = 0
                for i = 2, #rows do
                    if (rows[i].t - rows[i-1].t) < 0.0005 then sameFrame = sameFrame + 1 end
                end
                log(("F3: %d of %d samples landed on the same frame as the previous one"):format(
                    sameFrame, #rows - 1))
                log("F3: lots of those = the old 0/31 trace was my sampling, not the game.")
            end
        end)
        return n >= 120
    end)
end

-- So we can pick a real per-frame hook target next time instead of guessing.
local function animFuncs()
    local pc = UEHelpers.GetPlayerController()
    local p = pc and safe(function() return pc.Pawn end, nil) or nil
    local mesh = p and p:IsValid() and safe(function() return p.Mesh end, nil) or nil
    local ai = mesh and mesh:IsValid() and safe(function() return mesh:GetAnimInstance() end, nil) or nil
    if not (ai and ai:IsValid()) then log("AF: no anim instance"); return end
    local cls = safe(function() return ai:GetClass() end, nil)
    log("AF: " .. safe(function() return cls:GetFName():ToString() end, "?"))
    pcall(function()
        cls:ForEachFunction(function(fn)
            log("AF:   " .. safe(function() return fn:GetFName():ToString() end, "?"))
        end)
    end)
end

RegisterConsoleCommandHandler("sdmp_fine3",    function() fine3() return true end)
RegisterConsoleCommandHandler("sdmp_animfuncs",function() ExecuteInGameThread(animFuncs) return true end)

log("SDMPDiag: sdmp_fine3 samples with world time; sdmp_animfuncs lists anim functions.")

-- Nobody has checked whether the server is correcting the client. Position
-- "agreeing" doesn't rule it out - after a correction they agree by definition.
-- And a correction on your own pawn looks exactly like this: snap back, replay,
-- catch up. SetReplicateMovement(false) wouldn't touch it either, corrections
-- go through CharacterMovement's own RPCs.
--
-- There's a reason to suspect it. BP_PlayerCharacter has ReceiveTick, an
-- FInterpTo, and sets MaxWalkSpeed through Svr_UpdateSpeed -> MC_UpdateSpeed
-- (plus Svr_UpdateSprintSpeed / Svr_UpdateWalkSpeed / Svr_SetActorLocation /
-- Svr_SetActorRotation / Svr_SetMovement). If speed is pushed over RPCs while
-- the client predicts with whatever value it had, server and client simulate
-- the same move at different speeds and the server snaps us back.
--
-- sdmp_rpcwatch counts all of that per second for 15s. Run it on BOTH
-- instances and sprint on the client. It flips net.UsePackedMovementRPCs to 0
-- locally so acks (ClientAckGoodMove) and corrections (ClientAdjustPosition)
-- arrive as separate RPCs we can tell apart.
local BPC = "/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C:"
local WATCH = {
    -- client side, native
    "/Script/Engine.Character:ClientAckGoodMove",
    "/Script/Engine.Character:ClientAdjustPosition",
    "/Script/Engine.Character:ClientVeryShortAdjustPosition",
    "/Script/Engine.Character:ClientAdjustRootMotionPosition",
    "/Script/Engine.Character:ClientMoveResponsePacked",
    -- server side, native
    "/Script/Engine.Character:ServerMovePacked",
    "/Script/Engine.Character:ServerMove",
    "/Script/Engine.Character:ServerMoveNoBase",
    "/Script/Engine.Character:ServerMoveDual",
    "/Script/Engine.Character:ServerMoveDualNoBase",
    -- the game's own movement RPCs
    BPC .. "Svr_UpdateSpeed",
    BPC .. "MC_UpdateSpeed",
    BPC .. "Svr_UpdateSprintSpeed",
    BPC .. "Svr_UpdateWalkSpeed",
    BPC .. "Svr_SetActorLocation",
    BPC .. "Svr_SetActorRotation",
    BPC .. "Svr_SetMovement",
    BPC .. "Svr_SetJumpVelocity",
    BPC .. "Svr_ReduceStamina",
    BPC .. "MC_SetCapsuleSize",
}

local rw = { hooked = false, on = false, counts = {}, lastArg = {}, ok = 0, bad = {} }

local function shortName(path) return path:match(":(.+)$") or path end

local function rwHookAll()
    if rw.hooked then return end
    rw.hooked = true
    for _, path in ipairs(WATCH) do
        local name = shortName(path)
        local ok, err = pcall(function()
            RegisterHook(path, function(ctx, a1)
                if not rw.on then return end
                local who = "?"
                pcall(function()
                    local c = ctx:get()
                    who = (c:IsLocallyControlled() == true) and "own" or "other"
                end)
                local key = name .. "@" .. who
                rw.counts[key] = (rw.counts[key] or 0) + 1
                if a1 then
                    pcall(function()
                        local v = a1:get()
                        if type(v) == "number" then rw.lastArg[key] = v end
                    end)
                end
            end)
        end)
        if ok then rw.ok = rw.ok + 1 else rw.bad[#rw.bad+1] = name end
    end
    log(("RW: hooked %d/%d"):format(rw.ok, #WATCH))
    if #rw.bad > 0 then log("RW: not hookable: " .. table.concat(rw.bad, ", ")) end
end

local function rwCvar(cmd)
    local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
    local world = UEHelpers.GetWorld()
    local pc = UEHelpers.GetPlayerController()
    local ok = pcall(function() ksl:ExecuteConsoleCommand(world, cmd, pc) end)
    log("RW: " .. cmd .. " -> " .. tostring(ok))
end

local function rpcWatch()
    local side = "?"
    ExecuteInGameThread(function()
        local pc = UEHelpers.GetPlayerController()
        side = (pc and safe(function() return pc:HasAuthority() end, false)) and "HOST" or "CLIENT"
        rwCvar("net.UsePackedMovementRPCs 0")
        rwHookAll()
        rw.counts, rw.lastArg, rw.on = {}, {}, true
        log("RW[" .. side .. "]: watching 15s - sprint on the client now")
    end)
    local sec = 0
    LoopAsync(1000, function()
        sec = sec + 1
        ExecuteInGameThread(function()
            local keys = {}
            for k in pairs(rw.counts) do keys[#keys+1] = k end
            table.sort(keys)
            local parts = {}
            for _, k in ipairs(keys) do
                local s = k .. "=" .. rw.counts[k]
                if rw.lastArg[k] then s = s .. ("(%.0f)"):format(rw.lastArg[k]) end
                parts[#parts+1] = s
            end
            log(("RW[%s] t=%02d  %s"):format(side, sec,
                #parts > 0 and table.concat(parts, "  ") or "(nothing)"))
            rw.counts, rw.lastArg = {}, {}
            if sec >= 15 then
                rw.on = false
                log("RW[" .. side .. "]: done. ClientAdjustPosition@own on the CLIENT = server is correcting us.")
            end
        end)
        return sec >= 15
    end)
end

-- If rpcwatch shows corrections, this is the A/B: tell the server to trust the
-- remote client's movement. Stutter gone = corrections were it. Run on HOST.
local function trustClient(on)
    local n = 0
    local chars = FindAllOf("BP_PlayerCharacter_C") or {}
    for _, c in ipairs(chars) do
        if c:IsValid() and safe(function() return c:IsLocallyControlled() end, true) == false then
            pcall(function()
                local cmc = c.CharacterMovement
                cmc.bIgnoreClientMovementErrorChecksAndCorrection = on
                cmc.bServerAcceptClientAuthoritativePosition = on
                n = n + 1
                log(("TC: %s ignoreCorrections=%s acceptClientPos=%s"):format(
                    className(c),
                    tostring(cmc.bIgnoreClientMovementErrorChecksAndCorrection),
                    tostring(cmc.bServerAcceptClientAuthoritativePosition)))
            end)
        end
    end
    log(("TC: applied to %d remote character(s)"):format(n))
end

RegisterConsoleCommandHandler("sdmp_rpcwatch",    function() rpcWatch() return true end)
RegisterConsoleCommandHandler("sdmp_trustclient", function() ExecuteInGameThread(function() trustClient(true)  end) return true end)
RegisterConsoleCommandHandler("sdmp_trustserver", function() ExecuteInGameThread(function() trustClient(false) end) return true end)

log("SDMPDiag: sdmp_rpcwatch counts movement RPCs; sdmp_trustclient turns off server corrections.")

-- sdmp_trustclient didn't change the stutter, and the host log shows a steady
-- ~55 ServerMovePacked/s with no speed RPC spam. Corrections are out, and with
-- them the network. Whatever it is happens on the client's own frame.
--
-- So sample inside that frame. BP_PlayerCharacter implements ReceiveTick (the
-- anim BP didn't, which is why sdmp_frametrace never fired). Per frame we log
-- the actor, the mesh, the camera and the yaws, so the layer that stalls names
-- itself: actor stalls = movement, actor smooth but camera stalls = camera,
-- both smooth = it's the animation / what you're looking at.
local tk = { hooked = false, on = false, rows = {}, side = "?" }

local function v2(a, b) return math.sqrt((a.X-b.X)^2 + (a.Y-b.Y)^2) end

local function tkReport()
    local r = tk.rows
    log(("TK[%s]: %d frames. dt ms | actor d | mesh d | cam d | actor yaw | ctrl yaw | vel"):format(tk.side, #r))
    local stallA, stallM, stallC, spikeDt = 0, 0, 0, 0
    local sumDt = 0
    for i = 2, #r do
        local a, b = r[i-1], r[i]
        local dt = b.t - a.t
        local dA, dM, dC = v2(a.a, b.a), v2(a.m, b.m), v2(a.c, b.c)
        sumDt = sumDt + dt
        if b.v > 100 then
            if dA < 0.05 then stallA = stallA + 1 end
            if dM < 0.05 then stallM = stallM + 1 end
            if dC < 0.05 then stallC = stallC + 1 end
        end
        b.line = ("%5.1f %6.1f %6.1f %6.1f %7.1f %7.1f %4.0f"):format(
            dt*1000, dA, dM, dC, b.ay, b.cy, b.v)
    end
    local mean = sumDt / math.max(1, #r-1)
    for i = 2, #r do
        if (r[i].t - r[i-1].t) > mean * 2 then spikeDt = spikeDt + 1 end
    end
    for i = 2, #r do log("TK:  " .. r[i].line) end
    log(("TK[%s]: mean dt %.1f ms, %d dt spikes (>2x mean)"):format(tk.side, mean*1000, spikeDt))
    log(("TK[%s]: while moving, frames with no step - actor %d, mesh %d, camera %d"):format(
        tk.side, stallA, stallM, stallC))
end

local function tkHook()
    if tk.hooked then return true end
    local ok, err = pcall(function()
        RegisterHook("/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C:ReceiveTick",
        function(ctx)
            if not tk.on then return end
            pcall(function()
                local p = ctx:get()
                if p:IsLocallyControlled() ~= true then return end
                local world = UEHelpers.GetWorld()
                local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
                local pc = p.Controller
                local cam = pc.PlayerCameraManager
                local a = p:K2_GetActorLocation()
                local m = p.Mesh:K2_GetComponentLocation()
                local c = cam:GetCameraLocation()
                local vel = p.CharacterMovement.Velocity
                tk.rows[#tk.rows+1] = {
                    t  = gs:GetTimeSeconds(world),
                    a  = { X = a.X, Y = a.Y },
                    m  = { X = m.X, Y = m.Y },
                    c  = { X = c.X, Y = c.Y },
                    ay = p:K2_GetActorRotation().Yaw,
                    cy = pc:GetControlRotation().Yaw,
                    v  = math.sqrt(vel.X^2 + vel.Y^2),
                }
                if #tk.rows >= 240 then tk.on = false; tkReport() end
            end)
        end)
    end)
    tk.hooked = ok
    if not ok then log("TK: hook failed: " .. tostring(err)) end
    return ok
end

local function tickTrace()
    ExecuteInGameThread(function()
        local pc = UEHelpers.GetPlayerController()
        tk.side = (pc and safe(function() return pc:HasAuthority() end, false)) and "HOST" or "CLIENT"
        if not tkHook() then return end
        tk.rows, tk.on = {}, true
        log("TK[" .. tk.side .. "]: recording 240 frames from ReceiveTick - be running")
    end)
end

RegisterConsoleCommandHandler("sdmp_ticktrace", function() tickTrace() return true end)

log("SDMPDiag: sdmp_ticktrace samples actor/mesh/camera inside ReceiveTick.")

-- ticktrace result: frames are steady (4.1 ms, no hitches) and the actor moves
-- smoothly ~3 units a frame - except every so often it jumps 10-17 units in one
-- frame, and the yaw snaps back to an old value (148 -> 17.6) and re-turns.
-- Something is writing old position/rotation onto our own pawn. The frame is
-- fine; the pawn is being teleported.
--
-- sdmp_snaptrace is ticktrace plus an event log: every way the pawn can be
-- moved from outside (net RPCs, OnRep, BP SetActorLocation/Rotation, the
-- character BP's own MC_/Client_/OnRep_ functions) is hooked and stamped with
-- the frame it landed on. The report lists what fired on each snap frame.
local st = { hooked = false, on = false, rows = {}, ev = {}, pawnAddr = nil, side = "?", count = {} }

local ST_NATIVE = {
    "/Script/Engine.Actor:K2_SetActorLocation",
    "/Script/Engine.Actor:K2_SetActorRotation",
    "/Script/Engine.Actor:K2_SetActorLocationAndRotation",
    "/Script/Engine.Actor:K2_SetActorTransform",
    "/Script/Engine.Actor:K2_TeleportTo",
    "/Script/Engine.Actor:K2_AddActorWorldOffset",
    "/Script/Engine.Actor:K2_AddActorWorldRotation",
    "/Script/Engine.Actor:OnRep_ReplicatedMovement",
    "/Script/Engine.Character:OnRep_ReplicatedBasedMovement",
    "/Script/Engine.Character:ClientMoveResponsePacked",
    "/Script/Engine.Character:ClientAdjustPosition",
    "/Script/Engine.Character:ClientVeryShortAdjustPosition",
    "/Script/Engine.Character:ClientAdjustRootMotionPosition",
    "/Script/Engine.Character:ClientAckGoodMove",
    "/Script/Engine.Character:LaunchCharacter",
    "/Script/Engine.Controller:SetControlRotation",
    "/Script/Engine.Controller:ClientSetRotation",
    "/Script/Engine.Controller:ClientSetLocation",
}

local function stAddr(o) return safe(function() return o:GetAddress() end, nil) end

local function stMark(name, ctx)
    if not st.on then return end
    local mine = false
    pcall(function()
        local o = ctx:get()
        local a = o:GetAddress()
        if a == st.pawnAddr then mine = true; return end
        -- controller functions: is it our controller?
        local p = safe(function() return o.Pawn end, nil)
        if p and p:IsValid() and p:GetAddress() == st.pawnAddr then mine = true; return end
        local ow = safe(function() return o:GetOwner() end, nil)
        if ow and ow:IsValid() and ow:GetAddress() == st.pawnAddr then mine = true end
    end)
    if not mine then return end
    st.ev[#st.ev+1] = { f = #st.rows, n = name }
    st.count[name] = (st.count[name] or 0) + 1
end

local function stReport()
    local r = st.rows
    local steps = {}
    for i = 2, #r do
        steps[i] = v2(r[i-1].a, r[i].a)
    end
    local byFrame = {}
    for _, e in ipairs(st.ev) do
        byFrame[e.f] = byFrame[e.f] or {}
        table.insert(byFrame[e.f], e.n)
    end
    local snaps = 0
    log(("ST[%s]: snap frames (step > 2x neighbours, or yaw jump > 3 deg):"):format(st.side))
    for i = 3, #r - 1 do
        local nb = (steps[i-1] + steps[i+1]) / 2
        local dyaw = math.abs(((r[i].ay - r[i-1].ay + 180) % 360) - 180)
        if (steps[i] > 2 * nb and steps[i] - nb > 2) or dyaw > 3 then
            snaps = snaps + 1
            local evs = {}
            for f = i - 2, i do
                for _, n in ipairs(byFrame[f] or {}) do evs[#evs+1] = n .. "@" .. (f - i) end
            end
            -- signed: how much of this step went along the direction we were
            -- already moving. Negative = pulled back, big positive = shoved ahead.
            local px, py = r[i-1].a.X - r[i-2].a.X, r[i-1].a.Y - r[i-2].a.Y
            local pl = math.sqrt(px*px + py*py)
            local fwd = 0
            if pl > 0.001 then
                fwd = ((r[i].a.X - r[i-1].a.X) * px + (r[i].a.Y - r[i-1].a.Y) * py) / pl
            end
            log(("ST:  frame %3d  step %5.1f (nb %4.1f) fwd %6.1f  yaw %6.1f->%6.1f  events: %s"):format(
                i, steps[i], nb, fwd, r[i-1].ay, r[i].ay, #evs > 0 and table.concat(evs, ", ") or "NONE"))
        end
    end
    log(("ST[%s]: %d snaps in %d frames"):format(st.side, snaps, #r))
    -- raw series, so the shape is visible and not just the snap count:
    -- per frame "step@dt_ms" for actor, then mesh steps separately
    do
        local parts, mparts, zero, dbl = {}, {}, 0, 0
        for i = 2, #r do
            local dt = (r[i].t or 0) - (r[i-1].t or 0)
            parts[#parts+1] = ("%.1f@%.0f"):format(steps[i], dt * 1000)
            if r[i].m and r[i-1].m then mparts[#mparts+1] = ("%.1f"):format(v2(r[i-1].m, r[i].m)) end
        end
        for i = 1, math.min(#parts, 240), 40 do
            log("ST raw: " .. table.concat(parts, " ", i, math.min(i + 39, #parts, 240)))
        end
        for i = 1, math.min(#mparts, 240), 60 do
            log("ST mesh: " .. table.concat(mparts, " ", i, math.min(i + 59, #mparts, 240)))
        end
    end
    do
        -- frame-quantized view: how many frames moved ~0, and how many moved
        -- 2+ frames' worth, relative to the median step while moving
        local mv = {}
        for i = 2, #r do if steps[i] > 0.5 then mv[#mv+1] = steps[i] end end
        table.sort(mv)
        local med = mv[math.max(1, math.floor(#mv / 2))] or 0
        local stall, dbl = 0, 0
        for i = 2, #r do
            if r[i].v > 100 and med > 0 then
                if steps[i] < med * 0.25 then stall = stall + 1 end
                if steps[i] > med * 1.75 then dbl = dbl + 1 end
            end
        end
        st.lastStalls, st.lastDoubles = stall, dbl
        log(("ST[%s]: median step %.1f, %d stalled frames, %d catch-up frames"):format(st.side, med, stall, dbl))
        local tpAll, tpStall, tpNext = 0, 0, 0
        for i = 2, #r do
            if r[i].tp == true then tpAll = tpAll + 1 end
            if r[i].v > 100 and med > 0 and steps[i] < med * 0.25 then
                if r[i].tp == true then tpStall = tpStall + 1 end
                if r[i+1] and r[i+1].tp == true then tpNext = tpNext + 1 end
            end
        end
        log(("ST[%s]: bJustTeleported true on %d/%d frames; on %d of %d stalls (next frame: %d)"):format(
            st.side, tpAll, #r - 1, tpStall, stall, tpNext))
    end
    -- Which events line up with stalls: hits on stall frames (or the frame
    -- before) vs total hits.
    do
        local stallSet, nStall = {}, 0
        for i = 3, #r - 1 do
            if r[i].v > 100 and steps[i] < 0.5 then stallSet[i] = true; nStall = nStall + 1 end
        end
        local onStall, total = {}, {}
        for _, e in ipairs(st.ev) do
            total[e.n] = (total[e.n] or 0) + 1
            -- event recorded after row f was taken lands in row f+1's step
            if stallSet[e.f + 1] or stallSet[e.f] then onStall[e.n] = (onStall[e.n] or 0) + 1 end
        end
        local list = {}
        for n, c in pairs(total) do list[#list+1] = { n = n, s = onStall[n] or 0, t = c } end
        table.sort(list, function(a, b) return a.s > b.s end)
        local out = {}
        for i = 1, math.min(12, #list) do
            out[#out+1] = ("%s %d/%d"):format(list[i].n, list[i].s, list[i].t)
        end
        log(("ST corr: %d stall frames. event: hits near a stall / total hits -> %s"):format(
            nStall, #out > 0 and table.concat(out, ", ") or "no events at all"))
    end
    -- On each stalled frame (and the frames either side): did the movement
    -- component run? LastUpdateLocation moves only when PerformMovement runs.
    -- Velocity/accel/input say whether it had a reason to move.
    do
        local shown = 0
        for i = 3, #r - 1 do
            if r[i].v > 100 and steps[i] < 0.5 and shown < 12 then
                shown = shown + 1
                local function d(a, b) return (a and b) and v2(a, b) or -1 end
                local cells = {}
                for j = i - 1, i + 1 do
                    cells[#cells+1] = ("[%s step=%.1f lastUpd=%.1f vel=%.0f tp=%s nu=%s]"):format(
                        j == i and "STALL" or (j < i and "prev" or "next"),
                        steps[j] or -1, d(r[j-1] and r[j-1].lu, r[j].lu), r[j].v,
                        tostring(r[j].tp), tostring(r[j].nu))
                end
                log("ST stall f" .. i .. " " .. table.concat(cells, " "))
            end
        end
    end
    st.lastSnaps = snaps
    st.lastCounts = {}
    for k, v in pairs(st.count) do st.lastCounts[k] = v end
    local parts = {}
    for k, v in pairs(st.count) do parts[#parts+1] = k .. "=" .. v end
    table.sort(parts)
    log("ST: event totals: " .. (#parts > 0 and table.concat(parts, "  ") or "none"))
end

local function stHookAll(pawn)
    if st.hooked then return end
    st.hooked = true
    local ok, bad = 0, {}
    local function hook(path, name)
        local good = pcall(function()
            RegisterHook(path, function(ctx) stMark(name, ctx) end)
        end)
        if good then ok = ok + 1 else bad[#bad+1] = name end
    end
    for _, path in ipairs(ST_NATIVE) do hook(path, shortName(path)) end
    -- Every Blueprint function on the character and its controller, plus the
    -- native component setters. The stall-frame log showed velocity still
    -- climbing on the stalled frame while the position didn't move at all -
    -- the movement maths ran, the move didn't land. Something on those
    -- frames is setting or holding the transform; whatever fires on nearly
    -- every stall frame and rarely otherwise is it.
    local skip = { ReceiveTick = true, ExecuteUbergraph_BP_PlayerCharacter = true }
    pcall(function()
        pawn:GetClass():ForEachFunction(function(fn)
            local n = safe(function() return fn:GetFName():ToString() end, "")
            -- broad hooking came back flat (Event_AutoRun etc. hit at the base
            -- rate) and 849 hooks perturb the very thing we're timing, so back
            -- to network-driven functions only
            if n:match("^MC_") or n:match("^Client_") or n:match("^OnRep_") then hook(BPC .. n, n) end
        end)
    end)
    pcall(function()
        local pc = pawn.Controller
        local cls = pc:GetClass()
        local path = safe(function() return cls:GetFullName() end, "")
        path = path:match("^%S+%s+(.+)$") or path
        if false and path:find("^/Game/") then
            cls:ForEachFunction(function(fn)
                local n = safe(function() return fn:GetFName():ToString() end, "")
                if n ~= "" and not n:find("Ubergraph") and not n:find("DelegateSignature") and n ~= "ReceiveTick" then hook(path .. ":" .. n, "PC." .. n) end
            end)
        end
    end)
    for _, n in ipairs({ "K2_SetWorldLocation", "K2_SetWorldRotation", "K2_SetWorldTransform",
                         "K2_SetWorldLocationAndRotation", "K2_SetRelativeLocation", "K2_SetRelativeRotation",
                         "K2_SetRelativeTransform", "K2_SetRelativeLocationAndRotation",
                         "K2_AddWorldOffset", "K2_AddWorldRotation", "K2_AddRelativeLocation",
                         "K2_AddLocalOffset", "SetWorldScale3D" }) do
        hook("/Script/Engine.SceneComponent:" .. n, "SC." .. n)
    end
    for _, n in ipairs({ "StopMovementImmediately", "SetMovementMode", "AddImpulse", "AddForce",
                         "SetPlaneConstraintEnabled", "DisableMovement" }) do
        hook("/Script/Engine.CharacterMovementComponent:" .. n, "CMC." .. n)
    end
    -- the per-frame sampler
    local good = pcall(function()
        RegisterHook(BPC .. "ReceiveTick", function(ctx)
            if not st.on then return end
            pcall(function()
                local p = ctx:get()
                if p:GetAddress() ~= st.pawnAddr then return end
                local pc = p.Controller
                local a = p:K2_GetActorLocation()
                local vel = p.CharacterMovement.Velocity
                local mloc = safe(function() return p.Mesh:K2_GetComponentLocation() end, nil)
                local cmc = p.CharacterMovement
                local lu = safe(function() return cmc:GetLastUpdateLocation() end, nil)
                local acc = safe(function() return cmc:GetCurrentAcceleration() end, nil)
                local inp = safe(function() return p:GetLastMovementInputVector() end, nil)
                st.rows[#st.rows+1] = {
                    a  = { X = a.X, Y = a.Y },
                    m  = mloc and { X = mloc.X, Y = mloc.Y } or nil,
                    lu = lu and { X = lu.X, Y = lu.Y } or nil,
                    acc = acc and math.sqrt(acc.X^2 + acc.Y^2) or -1,
                    tp = safe(function() return cmc.bJustTeleported end, nil),
                    nu = safe(function() return cmc.bNetworkUpdateReceived end, nil),
                    inp = inp and math.sqrt(inp.X^2 + inp.Y^2) or -1,
                    t  = safe(function()
                        return StaticFindObject("/Script/Engine.Default__GameplayStatics"):GetTimeSeconds(UEHelpers.GetWorld())
                    end, 0),
                    ay = p:K2_GetActorRotation().Yaw,
                    cy = pc:GetControlRotation().Yaw,
                    v  = math.sqrt(vel.X^2 + vel.Y^2),
                }
                if #st.rows >= 480 then st.on = false; stReport() end
            end)
        end)
    end)
    if good then ok = ok + 1 else bad[#bad+1] = "ReceiveTick" end
    log(("ST: hooked %d functions"):format(ok))
    if #bad > 0 then log("ST: couldn't hook: " .. table.concat(bad, ", ")) end
end

local function snapTrace()
    ExecuteInGameThread(function()
        local pc = UEHelpers.GetPlayerController()
        local p = pc and safe(function() return pc.Pawn end, nil) or nil
        if not (p and p:IsValid()) then log("ST: no pawn"); return end
        st.side = safe(function() return pc:HasAuthority() end, false) and "HOST" or "CLIENT"
        st.pawnAddr = stAddr(p)
        -- unpacked movement RPCs so an ack (ClientAckGoodMove) and a correction
        -- (ClientAdjustPosition) show up as different names. Needs typing on
        -- the host too: net.UsePackedMovementRPCs 0
        rwCvar("net.UsePackedMovementRPCs 0")
        stHookAll(p)
        st.rows, st.ev, st.count, st.on = {}, {}, {}, true
        log("ST[" .. st.side .. "]: recording 480 frames - sprint and turn a bit")
    end)
end

RegisterConsoleCommandHandler("sdmp_snaptrace", function() snapTrace() return true end)

log("SDMPDiag: sdmp_snaptrace logs what moved the pawn on each snap frame.")

-- ===========================================================================
-- Zombies never hit remote players. The zombie's attack is all animation:
-- AttackPlayer plays a montage on the server, and AnimNotify_ZombieAttack*
-- inside that montage starts the Left/RightArmTrace / AttackTrace sphere traces
-- that call ApplyDamage. Nothing about it is replicated. On a listen server the
-- zombie's mesh only animates when the HOST can see it, so a zombie swinging at
-- a client somewhere off the host's screen plays a frozen montage, no notify
-- fires, and the trace never runs. Fix: on the host, any zombie within ~50 m of
-- a remote player always ticks its animation; put it back once nobody's near.
-- Per-tick gameplay code stays away from the world while it's being swapped
-- (listen travel, joining): pawns and PlayerStates are torn down mid-read and
-- even IsValid() on a freed object can read garbage and crash the game.
local WS = { addr = nil, since = 0 }
local function worldSettled()
    local w = UEHelpers.GetWorld()
    local a = (w and safe(function() return w:IsValid() end, false)) and safe(function() return w:GetAddress() end, nil) or nil
    local now = os.time()
    if a ~= WS.addr then WS.addr, WS.since = a, now end
    return a ~= nil and (now - WS.since) >= 4
end

local ZF = { touched = {}, logged = 0 }
-- regular zombies plus the big ones (BP_ZombieBoss_C is a BP_MainEnemy, not
-- a BP_MasterZombie; same AttackMontage / PlayAnimMontage attack setup)
function CS_allZombies()
    local out = safe(function() return FindAllOf("BP_MasterZombie_C") end, nil) or {}
    for _, b in ipairs(safe(function() return FindAllOf("BP_ZombieBoss_C") end, nil) or {}) do out[#out + 1] = b end
    return out
end
local function zombieAnimFix()
    if not worldSettled() then return end
    local world = UEHelpers.GetWorld()
    if not (world and safe(function() return world:IsValid() end, false)) then return end
    local gm = safe(function() return world.AuthorityGameMode end, nil)
    if not (gm and safe(function() return gm:IsValid() end, false)) then return end
    local remote = {}
    for _, c in ipairs(listControllers()) do
        if safe(function() return c:IsLocalController() end, true) == false then
            local p = safe(function() return c.Pawn end, nil)
            if p and safe(function() return p:IsValid() end, false)
               and (safe(function() return p:GetGameTimeSinceCreation() end, 0) or 0) >= 5 then
                local l = safe(function() return p:K2_GetActorLocation() end, nil)
                if l then remote[#remote + 1] = { X = l.X, Y = l.Y, Z = l.Z } end
            end
        end
    end
    if #remote == 0 and next(ZF.touched) == nil then return end
    local seen = {}
    local zs = CS_allZombies()
    for _, z in ipairs(zs) do
        if safe(function() return z:IsValid() end, false) then
            local key = safe(function() return z:GetAddress() end, nil)
            local mesh = safe(function() return z.Mesh end, nil)
            if key and mesh and safe(function() return mesh:IsValid() end, false) then
                seen[key] = true
                local zl = safe(function() return z:K2_GetActorLocation() end, nil)
                local near = false
                if zl then
                    for _, r in ipairs(remote) do
                        if (r.X - zl.X)^2 + (r.Y - zl.Y)^2 + (r.Z - zl.Z)^2 < 5000 * 5000 then near = true; break end
                    end
                end
                local t = ZF.touched[key]
                if near and not t then
                    local orig = safe(function() local v = mesh.VisibilityBasedAnimTickOption; return type(v) == "number" and v or v:get() end, nil)
                    local uro = safe(function() return mesh.bEnableUpdateRateOptimizations end, nil)
                    pcall(function() mesh.VisibilityBasedAnimTickOption = 0 end)   -- AlwaysTickPoseAndRefreshBones
                    pcall(function() mesh.bEnableUpdateRateOptimizations = false end)
                    ZF.touched[key] = { mesh = mesh, orig = orig, uro = uro }
                    if ZF.logged < 8 then
                        ZF.logged = ZF.logged + 1
                        log(("ZF: %s near a remote player - animation always ticks (was %s, uro %s)"):format(
                            className(z), tostring(orig), tostring(uro)))
                    end
                elseif t and not near then
                    if t.orig then pcall(function() mesh.VisibilityBasedAnimTickOption = t.orig end) end
                    if t.uro ~= nil then pcall(function() mesh.bEnableUpdateRateOptimizations = t.uro end) end
                    ZF.touched[key] = nil
                end
            end
        end
    end
    for k in pairs(ZF.touched) do
        if not seen[k] then ZF.touched[k] = nil end   -- dead or despawned
    end
end
gameLoop(1000, function()
    local ok, err = pcall(zombieAnimFix)
    if not ok then log("ZF error: " .. tostring(err)) end
end)

-- The attack montage only ever plays on the host (PlayAnimMontage isn't
-- replicated and the zombie has no multicast for it), so on a client zombies
-- deal damage without ever swinging. Clients play the swing themselves: a live
-- zombie within melee range of any player, not running, swings on the same
-- 1.45-2.05s rhythm the host uses. The client copy's damage is zeroed first,
-- because the montage's notifies run the hit traces and the hit code has no
-- authority check - a client swing would otherwise hurt the local copy of the
-- player (ApplyDamage with 0 does nothing; the blood puff still shows).
-- Player characters old enough to touch from per-tick code. A character a
-- moment old (a joiner being spawned and possessed) is where the host has
-- crashed inside Lua callbacks, so leave it alone for a few seconds.
local function livePlayers(minAge)
    local out = {}
    for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
        if p and safe(function() return p:IsValid() end, false)
           and (safe(function() return p:GetGameTimeSinceCreation() end, 0) or 0) >= (minAge or 5) then
            out[#out + 1] = p
        end
    end
    return out
end

local ZA = { next = {}, tick = 0, plays = 0, logged = 0, sndErr = false, last = {}, cnt = {}, events = 0 }
-- Swing signal. The host's zombie plays a real attack montage; joiners used to
-- guess when to swing (stopped + close), which looked off. Now the host tags
-- every real swing on the zombie's AnimRootMotionTranslationScale - a float
-- the engine already replicates to everyone watching that zombie - as
-- 1 + N * 2^-23 (see ZA.pack). Joiners play exactly that montage
-- when the value changes. (A 0.05 % root-motion scale change does nothing
-- visible on the host.)
-- Attack montage list: AttackMontage (array of montages) until the 2026-11
-- update, now AttackMontages (array of Struct_AnimPossibility {Animation, Possibility}).
local ZA_ANIM = "Animation_4_150B78944C0D717AB760698360B2BAE9"
-- Reading a property a class doesn't have gives a garbage object that crashes
-- natively when used (pcall can't catch it), and zombie classes differ: big
-- zombies (BP_ZombieBoss_*) have AttackMontage but no AttackMontages and no
-- AttackSound. So look properties up per class first.
ZA.props = {}
function zaHas(z, name)
    local cn = className(z)
    local t = ZA.props[cn]
    if not t then
        t = {}
        local k = safe(function() return z:GetClass() end, nil)
        while k and safe(function() return k:IsValid() end, false) do
            pcall(function() k:ForEachProperty(function(p) t[p:GetFName():ToString()] = true end) end)
            k = safe(function() return k:GetSuperStruct() end, nil)
        end
        ZA.props[cn] = t
    end
    return t[name] == true
end
local function zaList(z)
    if zaHas(z, "AttackMontages") then
        local arr = safe(function() local a = z.AttackMontages; if a and a:GetArrayNum() > 0 then return a end end, nil)
        if arr then return arr, true end
    end
    if not zaHas(z, "AttackMontage") then return nil, false end
    return safe(function() return z.AttackMontage end, nil), false
end
local function zaMontage(z, i)   -- i is 1-based
    local arr, structs = zaList(z)
    local n = arr and safe(function() return arr:GetArrayNum() end, 0) or 0
    if i < 1 or i > n then return nil, n end
    local e = safe(function() return arr[i] end, nil)
    local m = e
    if structs then
        m = safe(function() return e[ZA_ANIM] end, nil)
    elseif not (m and safe(function() return m:IsValid() end, false)) then
        m = safe(function() return e:get() end, nil)
    end
    if m and safe(function() return m:IsValid() end, false) then return m, n end
    return nil, n
end
pcall(function()
    RegisterHook("/Script/Engine.Character:PlayAnimMontage", function(ctx, montage)
        local z = safe(function() return ctx:get() end, nil)
        if not z then return end
        local cn = safe(function() return z:GetClass():GetFName():ToString() end, "")
        if not cn:find("Zombie") then return end
        local w = UEHelpers.GetWorld()
        local gm = w and safe(function() return w.AuthorityGameMode end, nil)
        if not (gm and safe(function() return gm:IsValid() end, false)) then return end   -- host only
        local m = safe(function() return montage:get() end, nil)
        if not m then return end
        local ma = m:GetAddress()
        local idx
        for i = 1, 16 do
            local cand, n = zaMontage(z, i)
            if i > n then break end
            if cand and cand:GetAddress() == ma then idx = i; break end
        end
        if not idx then return end   -- not an attack (hit reaction, death...)
        local k = z:GetAddress()
        ZA.cnt[k] = 1 - (ZA.cnt[k] or 0)
        ZA.swungAt[k] = os.clock()
        local v = ZA.pack(z, ZA.cnt[k] * 500 + idx)
        pcall(function() z.AnimRootMotionTranslationScale = v end)
        pcall(function() StaticFindObject("/Script/Engine.Default__NetPushModelHelpers"):MarkPropertyDirty(z, FName("AnimRootMotionTranslationScale")) end)
        pcall(function() z:ForceNetUpdate() end)
        ZA.events = ZA.events + 1
        if ZA.events <= 3 then log(("ZA: host swing %d tagged (montage %d)"):format(ZA.events, idx)) end
    end)
end)
-- The swing sound (big zombies have none; see zaHas).
function zaSound(z)
    if not zaHas(z, "AttackSound") then return nil end
    local snd = safe(function() return z.AttackSound end, nil)
    return (snd and safe(function() return snd:IsValid() end, false)) and snd or nil
end
-- Crawling zombies sat half in the ground on joiners' screens. The game makes
-- a crawler by shrinking its capsule (half height 75 -> 40) and raising the
-- mesh (relative Z -75 -> -32) on the server. The capsule size reaches the
-- joiner, but the mesh offset doesn't: a joiner's movement smoothing keeps
-- pulling the mesh back to BaseTranslationOffset (-75), 43 units below the
-- crawler's capsule floor. Give low-capsule zombies a matching base offset.
ZA.feet = {}
function zaCrawlerFeet(z, key)
    local hh = safe(function() return z.CapsuleComponent:GetScaledCapsuleHalfHeight() end, nil)
    if type(hh) ~= "number" or hh <= 0 then return end
    local want = ZA.feet[key]
    if hh < 60 then
        local b = safe(function() return z.BaseTranslationOffset end, nil)
        if not b then return end
        local target = -(hh - 8)
        if math.abs(b.Z - target) > 1 then
            if not want then want = { X = b.X, Y = b.Y, Z = b.Z }; ZA.feet[key] = want end
            pcall(function() z.BaseTranslationOffset = { X = b.X, Y = b.Y, Z = target } end)
            local m = z.Mesh
            local r = safe(function() return m.RelativeLocation end, nil)
            if r then pcall(function() m:K2_SetRelativeLocation({ X = r.X, Y = r.Y, Z = target }, false, {}, true) end) end
            ZA.feetN = (ZA.feetN or 0) + 1
            if ZA.feetN <= 3 then log(("ZA: crawling %s lifted out of the ground (mesh %.0f -> %.0f)"):format(className(z), b.Z, target)) end
        end
    elseif want then   -- stood back up: put the normal offset back
        pcall(function() z.BaseTranslationOffset = want end)
        ZA.feet[key] = nil
    end
end
-- Crawlers: each machine rolls its own zombie archetypes at spawn, so the
-- same zombie could crawl for the host and walk for the joiner, or the other
-- way round (and then sit half in the ground, see zaCrawlerFeet). The host
-- puts the real state in the swing signal: base 1000 = walks, 3000 = crawls
-- (0 = not marked yet). Joiners copy what makes a crawler: the capsule half
-- height, the locomotion blendspace and the mesh height.
-- Sizes work the same way: since 0.8.0c every zombie's mesh gets a random
-- width and height at spawn, and each machine rolled its own.
ZA.ok = function(o) return o ~= nil and safe(function() return o:IsValid() end, false) == true end
ZA.CRAWL_BS = "/Game/AI/Zombies/CrawlerAILocomotion.CrawlerAILocomotion"
ZA.walkBS = {}
function zaLow(z)
    local hh = safe(function() return z.CapsuleComponent:GetUnscaledCapsuleHalfHeight() end, nil)
    return type(hh) == "number" and hh > 0 and hh < 60, hh
end
function zaBase(z)
    return zaLow(z) and 3000 or 1000
end
-- Special zombies (acidic, grenadier, radiated, screamer, sprinter) are rolled
-- by each machine too. So the joiner's special ones were other zombies than the
-- host's, and when a real one blew up the joiner saw a body fall over. Montage
-- indexes above 16 don't exist: the host sends 16 + the kind there while the
-- zombie isn't swinging, joiners roll nothing and dress up the same zombie.
ZA.KINDS = { "Archetype_Acidic", "Archetype_Grenadier", "Archetype_UltraRadiated", "Archetype_Screamer", "Archetype_Sprinter" }
ZA.BOOM = { "Event_SpecialDeath", "GrenadierDeath" }   -- what the first two do when they die
-- (A headshot stops the blast: then the host sends 16 + 15 with the death.)
ZA.kind, ZA.jkind, ZA.swungAt = {}, {}, {}
ZA.CLS = "/Game/AI/Zombies/BP_MasterZombie.BP_MasterZombie_C"
ZA.nameOf = function(z) return safe(function() return z:GetFName():ToString() end, "?") end
ZA.kindHook = function()
    if ZA.kindHooked or not ZA.ok(StaticFindObject(ZA.CLS)) then return end
    ZA.kindHooked = true
    local n = 0
    for i, f in ipairs(ZA.KINDS) do
        if pcall(RegisterHook, ZA.CLS .. ":" .. f, function(ctx)
            local z = safe(function() return ctx:get() end, nil)
            if ZA.ok(z) then ZA.kind[z:GetAddress()] = { i = i, name = ZA.nameOf(z) } end
        end) then n = n + 1 end
    end
    for _, f in ipairs(ZA.BOOM) do
        pcall(RegisterHook, ZA.CLS .. ":" .. f, function(ctx, hs)
            local z = safe(function() return ctx:get() end, nil)
            if not ZA.ok(z) or safe(function() return hs:get() end, false) ~= true then return end
            local t = ZA.kind[z:GetAddress()]
            if not t or t.hs or t.name ~= ZA.nameOf(z) then return end
            local w = UEHelpers.GetWorld()
            if not ZA.ok(w) or not ZA.ok(safe(function() return w.AuthorityGameMode end, nil)) then return end   -- host only
            t.hs = true
            local want = ZA.pack(z, 31)
            pcall(function() z.AnimRootMotionTranslationScale = want end)
            pcall(function() StaticFindObject("/Script/Engine.Default__NetPushModelHelpers"):MarkPropertyDirty(z, FName("AnimRootMotionTranslationScale")) end)
            pcall(function() z:ForceNetUpdate() end)
        end)
    end
    local ok = pcall(NotifyOnNewObject, ZA.CLS, function(z)
        local w = UEHelpers.GetWorld()
        if not ZA.ok(w) or ZA.ok(safe(function() return w.AuthorityGameMode end, nil)) then return end   -- joiners only
        for _, c in ipairs({ "Crawler", "Sprinter", "UltraRadiated", "Acidic", "Grenadier", "Screamer" }) do
            pcall(function() z[c .. "ArchetypeChance"] = 0.0 end)
        end
    end)
    log(("ZA: special zombie hooks %d/%d, own rolls off as a joiner -> %s"):format(n, #ZA.KINDS, tostring(ok)))
end
-- host: the swing number to send now
ZA.idle = function(z, swing)
    local k = z:GetAddress()
    local t = ZA.kind[k]
    if t and t.hs and t.name == ZA.nameOf(z) then return 31 end
    if not t or os.clock() - (ZA.swungAt[k] or -10) < 1.5 or t.name ~= ZA.nameOf(z) then return swing end
    return (swing >= 500 and 500 or 0) + 16 + t.i
end
-- joiner: the host says what kind this one is
ZA.dress = function(z, key, i)
    local t = ZA.jkind[key]
    if not ZA.KINDS[i] or (t and t.i == i and t.name == ZA.nameOf(z)) then return end
    ZA.jkind[key] = { i = i, name = ZA.nameOf(z) }
    if not zaHas(z, "AcidicArchetypeChance") then return end
    local ok, err = pcall(function() z[ZA.KINDS[i]](z) end)
    ZA.kindN = (ZA.kindN or 0) + 1
    if ZA.kindN <= 5 or not ok then log(("ZA: %s is special like on the host: %s -> %s %s"):format(className(z), ZA.KINDS[i], tostring(ok), ok and "" or tostring(err):sub(1, 120))) end
end
ZA.boom = function(z, key, hs)
    local t = ZA.jkind[key]
    if not t or t.done or t.name ~= ZA.nameOf(z) then return end
    t.done = true
    local f = ZA.BOOM[t.i]
    if not f then return end
    local ok, err = pcall(function() z[f](z, hs) end)
    log(("ZA: %s died%s, %s here too -> %s %s"):format(className(z), hs and " by a headshot" or "", f, tostring(ok), ok and "" or tostring(err):sub(1, 120)))
end
-- The signal, N in 1 + N * 2^-23 (exact in a float, and never more than 3.2 %):
--   bits 0-4 montage index, 5 swing flip, 6 crawls, 7 marked,
--   8-12 mesh height, 13-17 mesh width (0 = unknown, 1-31 = 0.80 to 1.25)
-- A hurt zombie sends its health instead of its size (joiners have copied the
-- size by then): bit 7 clear, bits 8-17 = 1 + 1022 * health left. Nothing else
-- tells joiners, so the health bar over a zombie never went down for them.
ZA.health = function(z)   -- share left (0-1), component, full health
    local dc = zaHas(z, "DamageComponent") and safe(function() return z.DamageComponent end, nil)
    if not (dc and ZA.ok(dc)) then return nil end
    local c = safe(function() return dc.CurrentHealth end, nil)
    local m = safe(function() return dc.StandardHealthValue end, nil)
    if type(c) ~= "number" or type(m) ~= "number" or m <= 0 then return nil end
    return math.max(0, math.min(1, c / m)), dc, m
end
-- The game plays a zombie's hurt and death sounds on the host only.
ZA.cry = function(z, snd, from)
    if not ZA.ok(snd) then return end
    local l = safe(function() return z.Mesh:K2_GetComponentLocation() end, nil)
    if not l then return end
    pcall(function()
        StaticFindObject("/Script/Engine.Default__GameplayStatics"):PlaySoundAtLocation(z, snd, l, { Pitch = 0, Yaw = 0, Roll = 0 }, 1.0, 1.0, 0.0, nil, nil, nil, nil)
    end)
    ZA.cryN = (ZA.cryN or 0) + 1
    if ZA.cryN <= 3 then log("ZA: played the zombie's " .. from .. " sound") end
end
ZA.syncHealth = function(z, f)
    if not f then return end
    local have, dc, m = ZA.health(z)
    if not have or math.abs(have - f) < 0.0015 then return end
    pcall(function() dc.CurrentHealth = f * m end)
    if f < have and f > 0 then ZA.cry(z, safe(function() return dc.DamageSound end, nil), "hurt") end
    ZA.hpN = (ZA.hpN or 0) + 1
    if ZA.hpN <= 3 then log(("ZA: zombie health %.0f%% -> the host's %.0f%%"):format(have * 100, f * 100)) end
end
ZA.SZ0, ZA.SZ1 = 0.80, 1.25
ZA.meshSize = function(z)
    local sc = safe(function() return z.Mesh.RelativeScale3D end, nil)
    local w, h = safe(function() return sc.X end, nil), safe(function() return sc.Z end, nil)
    if type(w) == "number" and type(h) == "number" then return w, h end
end
ZA.pack = function(z, swing)
    local function sz(f)
        if not f or f < ZA.SZ0 or f > ZA.SZ1 then return 0 end
        return 1 + math.floor((f - ZA.SZ0) / (ZA.SZ1 - ZA.SZ0) * 30 + 0.5)
    end
    local w, h = ZA.meshSize(z)
    local hp = ZA.health(z)
    if hp and hp < 0.999 then
        local n = (swing % 500) % 32 + (swing >= 500 and 32 or 0) + (zaBase(z) == 3000 and 64 or 0)
            + (1 + math.floor(hp * 1022 + 0.5)) * 256
        return 1.0 + n / 8388608
    end
    local N = (swing % 500) % 32 + (swing >= 500 and 32 or 0) + (zaBase(z) == 3000 and 64 or 0) + 128
        + sz(h) * 256 + sz(w) * 8192
    return 1.0 + N / 8388608
end
ZA.unpack = function(v)   -- swing, base, width, height, health left
    local N = math.floor((v - 1.0) * 8388608 + 0.5)
    if N < 0 or N >= 262144 then return 0, 0 end
    if N // 128 % 2 == 0 and N >= 256 then
        return N % 32 + (N // 32 % 2) * 500, N // 64 % 2 == 1 and 3000 or 1000, nil, nil, (N // 256 - 1) / 1022
    end
    local function sz(n) return n > 0 and ZA.SZ0 + (n - 1) / 30 * (ZA.SZ1 - ZA.SZ0) or nil end
    return N % 32 + (N // 32 % 2) * 500, N // 128 % 2 == 0 and 0 or (N // 64 % 2 == 1 and 3000 or 1000),
        sz(N // 8192), sz(N // 256 % 32)
end
ZA.syncSize = function(z, w, h)
    if not (w and h) then return end
    local x, y = ZA.meshSize(z)
    if not x or (math.abs(x - w) < 0.003 and math.abs(y - h) < 0.003) then return end
    local ok = pcall(function() z.Mesh:SetRelativeScale3D({ X = w, Y = w, Z = h }) end)
    ZA.szN = (ZA.szN or 0) + 1
    if ZA.szN <= 3 then log(("ZA: zombie size %.2f x %.2f -> the host's %.2f x %.2f %s"):format(x, y, w, h, tostring(ok))) end
end
-- Bodies. A dead zombie loses its capsule on the host, so its position reads
-- 0,0,0: "far away", and joiners lost the body about 4 s after the kill, before
-- anyone could loot it. The host keeps bodies near a joiner on the network, and
-- the joiner's copy (which stayed standing) falls over by itself.
-- A body the joiner didn't have yet when it died (they came closer or joined
-- later) was made at 0,0,0 on their side and fell into nothing: the host could
-- loot it, they saw none (ShariDC). Without its capsule the host's game doesn't
-- write where it is any more, so write that here.
ZA.sendPlace = function(z, l)
    z.ReplicatedMovement.Location = { X = l.X, Y = l.Y, Z = l.Z + 90 }
    StaticFindObject("/Script/Engine.Default__NetPushModelHelpers"):MarkPropertyDirty(z, FName("ReplicatedMovement"))
end
-- host: a body that falls through the ground is removed by the game when it is
-- deep enough, for both players (Alpha47400). Put it back where it died; if it
-- keeps falling, leave it there without physics.
ZA.hostBody = function(z)
    ZA.hb = ZA.hb or {}
    local m = z.Mesh
    if not ZA.ok(m) then return end
    local k, l = z:GetAddress() .. ":" .. z:GetFName():ToString(), m:K2_GetComponentLocation()
    local b = ZA.hb[k]
    if not b then
        if l.X ~= 0 or l.Y ~= 0 then ZA.hb[k] = { X = l.X, Y = l.Y, Z = l.Z, n = 0, at = os.clock() } end
        return
    end
    if b.n >= 3 or l.Z > b.Z - 1500 then return end
    b.n = b.n + 1
    if b.n == 3 then
        m:SetAllBodiesSimulatePhysics(false)
        m:SetSimulatePhysics(false)
    end
    pcall(function() m:SetAllPhysicsLinearVelocity({ X = 0, Y = 0, Z = 0 }, false) end)
    m:K2_SetWorldLocation({ X = b.X, Y = b.Y, Z = b.Z + (b.n == 3 and 5 or 40) }, false, {}, true)
    log(("ZA: host: a %s's body fell through the ground (%.0f down), put back (try %d)"):format(className(z), b.Z - l.Z, b.n))
end
-- host: how far away an enemy is sent to joiners. The game sends them up to
-- 150 m but draws most of them up to 225 m, so the host saw (and shot at)
-- enemies that weren't there for the joiner. Send them as far as they're drawn.
ZA.reach = function()
    ZA.far = ZA.far or {}
    for _, a in ipairs(safe(function() return FindAllOf("BP_AI_C") end, nil) or {}) do
        if ZA.ok(a) and zaHas(a, "AIOSubject") then
            local c = className(a)
            if ZA.far[c] == nil then
                ZA.far[c] = safe(function() local L = a.AIOSubject.OptimizationLayers; return L[#L].LayerRadius end, nil)
                if type(ZA.far[c]) ~= "number" then ZA.far[c] = false end
            end
            local d = ZA.far[c] and math.min(ZA.far[c], 22500) ^ 2
            if d and a.NetCullDistanceSquared < d then a.NetCullDistanceSquared = d end
        end
    end
end
ZA.keepBody = function(z)
    if not (zaHas(z, "IsDead?") and safe(function() return z["IsDead?"] end, false) == true) then return end
    pcall(ZA.hostBody, z)
    if safe(function() return z.bAlwaysRelevant end, true) then return end
    local m = safe(function() return z.Mesh end, nil)
    if not ZA.ok(m) then return end
    local l = safe(function() return m:K2_GetComponentLocation() end, nil)
    if not l then return end
    for _, p in ipairs(livePlayers(5)) do
        if ZA.ok(p) and not safe(function() return p:IsLocallyControlled() end, true) then
            local q = safe(function() return p:K2_GetActorLocation() end, nil)
            if q and (q.X - l.X)^2 + (q.Y - l.Y)^2 < 15000^2 then
                pcall(function() z.bAlwaysRelevant = true end)
                pcall(ZA.sendPlace, z, l)
                pcall(function() z:ForceNetUpdate() end)
                ZA.bodyN = (ZA.bodyN or 0) + 1
                if ZA.bodyN <= 3 then log("ZA: keeping a zombie's body for the joiner") end
                return
            end
        end
    end
end
ZA.fall = function(z, key)
    ZA.down = ZA.down or {}
    local id = safe(function() return z:GetFName():ToString() end, "")   -- another zombie may have had this address before
    if ZA.down[key] == id then return end
    ZA.down[key] = id
    -- the game only lets you loot it when this is set, and doesn't send it
    if zaHas(z, "Dead") then pcall(function() z.Dead = true end) end
    if ZA.last[key] and zaHas(z, "DeathSound") then ZA.cry(z, safe(function() return z.DeathSound end, nil), "death") end
    local m = safe(function() return z.Mesh end, nil)
    if not ZA.ok(m) or safe(function() return m:IsSimulatingPhysics(FName("None")) end, true) then return end
    local cap = safe(function() return z.CapsuleComponent end, nil)
    if ZA.ok(cap) then pcall(function() cap:SetCollisionEnabled(0) end) end
    pcall(function() z.CharacterMovement:DisableMovement() end)
    -- the host's body: object type 5, blocks these channels and nothing else
    pcall(function()
        m:SetCollisionObjectType(5)
        m:SetCollisionResponseToAllChannels(0)
        for _, c in ipairs({ 0, 1, 3, 9, 10, 11, 12, 13, 19, 20, 21, 25, 26, 27, 29 }) do m:SetCollisionResponseToChannel(c, 2) end
    end)
    pcall(function() m:SetCollisionEnabled(3) end)
    -- a body that starts half in the ground drops through it (zombie dogs did,
    -- so the joiner lost bodies the host could still loot)
    local at = safe(function() return m:K2_GetComponentLocation() end, nil)
    if at then
        ZA.bodyAt = ZA.bodyAt or {}
        ZA.bodyAt[key] = { X = at.X, Y = at.Y, Z = at.Z, n = 0 }
        pcall(function() m:K2_SetWorldLocation({ X = at.X, Y = at.Y, Z = at.Z + 20 }, false, {}, true) end)
    end
    pcall(function() m:SetAllUseCCD(true) end)
    pcall(function() m:SetAllBodiesSimulatePhysics(true) end)
    pcall(function() m:SetSimulatePhysics(true) end)
    ZA.fallN = (ZA.fallN or 0) + 1
    if ZA.fallN <= 3 then log("ZA: dead zombie falls over -> " .. tostring(safe(function() return m:IsSimulatingPhysics(FName("None")) end, "?"))) end
end
-- joiner: a body that fell through the ground anyway goes back where it died
ZA.bodyWatch = function(z, key)
    local b = ZA.bodyAt and ZA.bodyAt[key]
    if not b or b.n >= 4 or b.still then return end
    local m = z.Mesh
    local l = m:K2_GetComponentLocation()
    if l.Z > b.Z - 250 then
        -- A dog's body never comes to rest here: it crept metres away from where
        -- the host has it. Once it has fallen, keep the pose and stop its physics.
        b.t = b.t or os.clock()
        if os.clock() - b.t > 3 and className(z):find("Dog") then
            b.still = true
            m.bNoSkeletonUpdate = true
            m:SetAllBodiesSimulatePhysics(false)
            m:SetSimulatePhysics(false)
        end
        return
    end
    b.n = b.n + 1
    b.t = os.clock()
    if b.n == 4 then   -- it won't stay up: lay it down without physics
        m:SetAllBodiesSimulatePhysics(false)
        m:SetSimulatePhysics(false)
    end
    m:K2_SetWorldLocation({ X = b.X, Y = b.Y, Z = b.Z + (b.n == 4 and 0 or 40 * b.n) }, false, {}, true)
    m:SetAllPhysicsLinearVelocity({ X = 0, Y = 0, Z = 0 }, false)
    ZA.upN = (ZA.upN or 0) + 1
    if ZA.upN <= 5 then log(("ZA: %s's body fell through the ground (%.0f down), put back (try %d)"):format(className(z), b.Z - l.Z, b.n)) end
end
-- Deer, bears, wolves and rabbits. When one dies the host's game removes its
-- capsule, which is the actor's position: Unreal then thinks it lies at 0,0,0,
-- too far from the joiner, and takes it away from them (Alpha47400, ShariDC). The
-- host keeps it relevant and marks it dead with the same number the zombies use;
-- the joiner's copy, which was never told it died, drops and can be looted.
ZA.GAME_DEAD = 0.5
ZA.animals = function(isHost)
    for _, a in ipairs(safe(function() return FindAllOf("BP_Animal_C") end, nil) or {}) do
        if ZA.ok(a) and zaHas(a, "IsDead?") and zaHas(a, "Health") and not safe(function() return a.bActorIsBeingDestroyed end, true) then
            local v = safe(function() return a.AnimRootMotionTranslationScale end, nil)
            local marked = type(v) == "number" and math.abs(v - ZA.GAME_DEAD) < 0.001
            if isHost then
                if safe(function() return a["IsDead?"] end, false) == true then
                    pcall(ZA.hostBody, a)
                    if not marked then ZA.animalDied(a) end
                end
            elseif marked then
                local key = a:GetAddress()
                if a["IsDead?"] ~= true then
                    a["IsDead?"] = true
                    a.Health = 0.0
                    if ZA.down then ZA.down[key] = nil end   -- another actor had this address before
                    pcall(function() a:StopAnimMontage(nil) end)
                    pcall(function() a.Mesh.bPauseAnims = true end)
                    ZA.fall(a, key)
                    ZA.gameN = (ZA.gameN or 0) + 1
                    if ZA.gameN <= 5 then log("ZA: " .. className(a) .. " died, its body stays here") end
                end
                pcall(ZA.bodyWatch, a, key)
            end
        end
    end
end
ZA.animalDied = function(a)
    local l, near = safe(function() return a.Mesh:K2_GetComponentLocation() end, nil), false
    for _, p in ipairs(l and livePlayers(5) or {}) do
        local q = ZA.ok(p) and not safe(function() return p:IsLocallyControlled() end, true) and safe(function() return p:K2_GetActorLocation() end, nil)
        if q and (q.X - l.X)^2 + (q.Y - l.Y)^2 < 15000^2 then near = true end
    end
    if not near then return end
    pcall(function() a.bAlwaysRelevant = true end)
    pcall(ZA.sendPlace, a, l)
    pcall(function() a.AnimRootMotionTranslationScale = ZA.GAME_DEAD end)
    pcall(function() StaticFindObject("/Script/Engine.Default__NetPushModelHelpers"):MarkPropertyDirty(a, FName("AnimRootMotionTranslationScale")) end)
    pcall(function() a:ForceNetUpdate() end)
    ZA.gameN = (ZA.gameN or 0) + 1
    if ZA.gameN <= 5 then log("ZA: keeping the body of a " .. className(a) .. " for the joiner") end
end
-- one zombie's signal, now
ZA.hurt = function(z)
    if not ZA.ok(z) then return end
    pcall(ZA.keepBody, z)
    local v = safe(function() return z.AnimRootMotionTranslationScale end, nil)
    if type(v) ~= "number" then return end
    local want = ZA.pack(z, (ZA.unpack(v)))
    if math.abs(want - v) <= 5e-8 then return end
    pcall(function() z.AnimRootMotionTranslationScale = want end)
    pcall(function() StaticFindObject("/Script/Engine.Default__NetPushModelHelpers"):MarkPropertyDirty(z, FName("AnimRootMotionTranslationScale")) end)
    pcall(function() z:ForceNetUpdate() end)
end
function zaHostMarkCrawlers()
    ZA.mt = (ZA.mt or 0) + 1
    if ZA.mt % 4 ~= 0 then return end   -- once a second
    if ZA.mt % 12 == 0 and next(livePlayers(5), 1) then pcall(ZA.reach) end
    local helper
    for _, z in ipairs(CS_allZombies()) do
        if ZA.ok(z) then
            pcall(ZA.keepBody, z)
            local v = safe(function() return z.AnimRootMotionTranslationScale end, nil)
            if type(v) == "number" then
                local want = ZA.pack(z, ZA.idle(z, (ZA.unpack(v))))
                if math.abs(want - v) > 5e-8 then
                    pcall(function() z.AnimRootMotionTranslationScale = want end)
                    helper = helper or StaticFindObject("/Script/Engine.Default__NetPushModelHelpers")
                    pcall(function() helper:MarkPropertyDirty(z, FName("AnimRootMotionTranslationScale")) end)
                    pcall(function() z:ForceNetUpdate() end)
                end
            end
        end
    end
end
function zaSyncCrawl(z, key, base)
    if base ~= 1000 and base ~= 3000 then return end
    local hostLow = base == 3000
    local low = zaLow(z)
    local anim = safe(function() return z.Mesh:GetAnimInstance() end, nil)
    local cn = className(z)
    if not low and ZA.ok(anim) and not ZA.walkBS[cn] then
        local bs = safe(function() return anim["Movement Blendspace"] end, nil)
        if ZA.ok(bs) and not bs:GetFName():ToString():find("Crawler") then ZA.walkBS[cn] = bs end
    end
    if low == hostLow then return end
    local cap = safe(function() return z.CapsuleComponent end, nil)
    if not ZA.ok(cap) then return end
    local bs
    if hostLow then
        bs = StaticFindObject(ZA.CRAWL_BS)
        if not ZA.ok(bs) then pcall(LoadAsset, "/Game/AI/Zombies/CrawlerAILocomotion"); bs = StaticFindObject(ZA.CRAWL_BS) end
        pcall(function() cap:SetCapsuleHalfHeight(40.0, true) end)
    else
        bs = ZA.walkBS[cn]
        if not ZA.ok(bs) then   -- no walker of this class seen yet: the stock blendspaces
            local path = cn:find("Infected") and "/Game/AI/Zombies/Infected/ZombieInfectedAILocomotion" or "/Game/AI/Zombies/Roamer/ZombieAILocomotion"
            local nm = path:match("([^/]+)$")
            bs = StaticFindObject(path .. "." .. nm)
            if not ZA.ok(bs) then pcall(LoadAsset, path); bs = StaticFindObject(path .. "." .. nm) end
        end
        local cdo = safe(function() return z:GetClass():GetCDO() end, nil)
        local hh = cdo and safe(function() return cdo.CapsuleComponent:GetUnscaledCapsuleHalfHeight() end, nil) or 75.0
        local rel = cdo and safe(function() return cdo.Mesh.RelativeLocation.Z end, nil) or -75.0
        pcall(function() cap:SetCapsuleHalfHeight(hh, true) end)
        local b = safe(function() return z.BaseTranslationOffset end, nil)
        if b then pcall(function() z.BaseTranslationOffset = { X = b.X, Y = b.Y, Z = rel } end) end
        local m = z.Mesh
        local r = safe(function() return m.RelativeLocation end, nil)
        if r then pcall(function() m:K2_SetRelativeLocation({ X = r.X, Y = r.Y, Z = rel }, false, {}, true) end) end
        ZA.feet[key] = nil
    end
    if ZA.ok(anim) and ZA.ok(bs) then pcall(function() anim["Movement Blendspace"] = bs end) end
    ZA.crawlN = (ZA.crawlN or 0) + 1
    if ZA.crawlN <= 5 then log(("ZA: %s now %s like on the host (blendspace %s)"):format(cn, hostLow and "crawls" or "walks", ZA.ok(bs) and bs:GetFName():ToString() or "unchanged")) end
end
local function zombieSwingMirror()
    if not worldSettled() then return end
    local world = UEHelpers.GetWorld()
    if not (world and safe(function() return world:IsValid() end, false)) then return end
    local gm = safe(function() return world.AuthorityGameMode end, nil)
    local isHost = gm and safe(function() return gm:IsValid() end, false)
    ZA.tick = ZA.tick + 0.25
    ZA.kindHook()
    ZA.st = ZA.st or { at = 0 }
    local st = ZA.st
    local report = ZA.tick >= st.at
    if report then st.at = ZA.tick + 4 end
    if isHost then   -- host / single player: real swings
        if report and (ZA.hostSaid or 0) < 3 then ZA.hostSaid = (ZA.hostSaid or 0) + 1; log("ZA status: has authority, not mirroring") end
        pcall(zaHostMarkCrawlers)
        if ZA.tick % 1 == 0 then pcall(ZA.animals, true) end
        return
    end
    local players = {}
    for _, pc in ipairs(livePlayers(5)) do
        if safe(function() return pc:IsValid() end, false) then
            local l = safe(function() return pc:K2_GetActorLocation() end, nil)
            if l then players[#players + 1] = { X = l.X, Y = l.Y, Z = l.Z } end
        end
    end
    if #players == 0 then
        if report then log("ZA status: client, no BP_PlayerCharacter_C found") end
        return
    end
    if ZA.tick % 0.5 == 0 then
        local good, e = pcall(ZA.animals, false)
        if not good and not ZA.gameErr then ZA.gameErr = true; log("ZA: animals: " .. tostring(e):sub(1, 200)) end
    end
    st.nz, st.best, st.bspd, st.bdz = 0, 1e9, -1, 0
    local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    local seen = {}
    for _, z in ipairs(CS_allZombies()) do
        if safe(function() return z:IsValid() end, false) then
            local key = safe(function() return z:GetAddress() end, nil)
            if key then
                seen[key] = true
                -- client copy never deals damage; the host's copy does that
                -- (AttackDamage since the 2026-11 update, DamageToDo before)
                local dmgv = zaHas(z, "AttackDamage") and safe(function() return z.AttackDamage end, nil)
                if type(dmgv) == "number" and dmgv ~= 0 then pcall(function() z.AttackDamage = 0 end) end
                if zaHas(z, "DamageToDo") and safe(function() return z.DamageToDo end, 0) ~= 0 then
                    pcall(function() z.DamageToDo = 0 end)
                    pcall(function() z.DamageMultiplier = 0 end)
                    pcall(function() z["CanCauseRadDamage?"] = false end)
                end
                local dead = zaHas(z, "IsDead?") and safe(function() return z["IsDead?"] end, false) == true
                -- (a dead crawler's capsule is full height again: "standing it up"
                -- put its body in the ground, and that shot it metres into the air)
                if not dead then pcall(zaCrawlerFeet, z, key) end
                if dead then
                    local sv = safe(function() return z.AnimRootMotionTranslationScale end, nil)
                    pcall(ZA.boom, z, key, type(sv) == "number" and ZA.unpack(sv) % 500 == 31)
                end
                if dead then pcall(ZA.fall, z, key); pcall(ZA.bodyWatch, z, key) elseif ZA.down then ZA.down[key] = nil; if ZA.bodyAt then ZA.bodyAt[key] = nil end end
                local zl = safe(function() return z:K2_GetActorLocation() end, nil)
                st.nz = st.nz + 1
                if zl then
                    for _, p in ipairs(players) do
                        local d = math.sqrt((p.X - zl.X)^2 + (p.Y - zl.Y)^2)
                        if d < st.best then
                            st.best, st.bdz, st.bdead = d, p.Z - zl.Z, dead
                            local v = safe(function() return z:GetVelocity() end, nil)
                            st.bspd = v and math.sqrt(v.X * v.X + v.Y * v.Y) or -1
                        end
                    end
                end
                -- the host's swing signal
                local sv = safe(function() return z.AnimRootMotionTranslationScale end, nil)
                if type(sv) == "number" then
                    local swing, base, zw, zh, hp = ZA.unpack(sv)
                    if not dead then pcall(zaSyncCrawl, z, key, base) end
                    pcall(ZA.syncSize, z, zw, zh)
                    if zaHas(z, "DamageComponent") then pcall(ZA.syncHealth, z, hp or (base ~= 0 and 1 or nil)) end
                    local prev = ZA.last[key]
                    if swing % 500 > 16 then
                        if not dead then ZA.dress(z, key, swing % 500 - 16) end
                        swing, prev = prev or -1, prev or -1
                    end
                    ZA.last[key] = swing
                    if prev and swing ~= prev and swing > 0 and not dead then
                        local idx = swing % 500
                        local m = zaMontage(z, idx)
                        if m then
                            local anim = safe(function() return z.Mesh:GetAnimInstance() end, nil)
                            if anim and safe(function() return anim:IsValid() end, false) then
                                if not ZA.rm then ZA.rm = {} end
                                if not ZA.rm[key] then ZA.rm[key] = true; pcall(function() anim.RootMotionMode = 1 end) end
                            end
                            pcall(function() z:PlayAnimMontage(m, 1.0, FName("None")) end)
                            local snd = zaSound(z)
                            if snd and gs and gs:IsValid() and zl then
                                pcall(function() gs:PlaySoundAtLocation(z, snd, zl, { Pitch = 0, Yaw = 0, Roll = 0 }, 1.0, 1.0, 0.0, nil, nil, nil, nil) end)
                            end
                            if not ZA.gotEvent then log("ZA: first swing signal from the host - following the host's swings from now on") end
                            ZA.gotEvent = true
                            ZA.plays = ZA.plays + 1
                            ZA.evPlays = (ZA.evPlays or 0) + 1
                            if ZA.evPlays <= 3 then log(("ZA: mirrored host swing (montage %d, %d so far)"):format(idx, ZA.evPlays)) end
                        end
                    end
                end
                if zl and not dead and not ZA.gotEvent and (ZA.next[key] or 0) <= ZA.tick then
                    local close = false
                    for _, p in ipairs(players) do
                        local d2 = (p.X - zl.X)^2 + (p.Y - zl.Y)^2
                        if d2 < 220 * 220 and math.abs(p.Z - zl.Z) < 200 then close = true; break end
                    end
                    local v = close and safe(function() return z:GetVelocity() end, nil)
                    -- only a zombie that's stopped, and isn't mid-swing already
                    local anim = close and safe(function() return z.Mesh:GetAnimInstance() end, nil)
                    if anim and not safe(function() return anim:IsValid() end, false) then anim = nil end
                    local busy = anim and safe(function() return anim:IsAnyMontagePlaying() end, false)
                    if close and v and not busy and (v.X * v.X + v.Y * v.Y) < 60 * 60 then
                        -- the client's copy is moved by replication; root motion from a
                        -- locally played montage fights it and looks jittery
                        if anim and not ZA.rm then ZA.rm = {} end
                        if anim and not ZA.rm[key] then
                            ZA.rm[key] = true
                            pcall(function() anim.RootMotionMode = 1 end)   -- IgnoreRootMotion
                        end
                        local _, n = zaMontage(z, 0)
                        if n == 0 and not ZA.nErr then ZA.nErr = true; log("ZA: zombie has no AttackMontage entries on this machine") end
                        if n > 0 then
                            local e = n
                            local m = zaMontage(z, math.random(1, n))
                            if not (m and safe(function() return m:IsValid() end, false)) and not ZA.mErr then
                                ZA.mErr = true
                                log(("ZA: couldn't read an attack montage (n=%d, elem=%s)"):format(n, type(e)))
                            end
                            if m and safe(function() return m:IsValid() end, false) then
                                local ok = pcall(function() z:PlayAnimMontage(m, 1.0, FName("None")) end)
                                local snd = zaSound(z)
                                if snd and gs and gs:IsValid() then
                                    local sok = pcall(function()
                                        gs:PlaySoundAtLocation(z, snd, zl, { Pitch = 0, Yaw = 0, Roll = 0 }, 1.0, 1.0, 0.0, nil, nil, nil, nil)
                                    end)
                                    if not sok and not ZA.sndErr then ZA.sndErr = true; log("ZA: attack sound failed") end
                                end
                                ZA.plays = ZA.plays + 1
                                if ZA.logged < 6 then
                                    ZA.logged = ZA.logged + 1
                                    log(("ZA: %s swings (montage ok=%s, %d so far)"):format(className(z), tostring(ok), ZA.plays))
                                end
                            end
                        end
                        local lo = zaHas(z, "TimeBetweenAttacksMin") and safe(function() return z.TimeBetweenAttacksMin end, 1.45) or 1.45
                        local hi = zaHas(z, "TimeBetweenAttacksMax") and safe(function() return z.TimeBetweenAttacksMax end, 2.05) or 2.05
                        if type(lo) ~= "number" then lo = 1.45 end
                        if type(hi) ~= "number" then hi = 2.05 end
                        ZA.next[key] = ZA.tick + lo + math.random() * (hi - lo)
                    end
                end
            end
        end
    end
    for k in pairs(ZA.next) do if not seen[k] then ZA.next[k] = nil end end
    for k in pairs(ZA.last) do if not seen[k] then ZA.last[k] = nil end end
    if ZA.rm then for k in pairs(ZA.rm) do if not seen[k] then ZA.rm[k] = nil end end end
    if report and st.nz > 0 then
        log(("ZA status: players=%d zombies=%d nearest=%.0f dz=%.0f speed=%.0f dead=%s swings=%d (from host signal %d)"):format(
            #players, st.nz, st.best, st.bdz, st.bspd, tostring(st.bdead), ZA.plays, ZA.evPlays or 0))
    elseif report then
        log(("ZA status: players=%d, no BP_MasterZombie_C found"):format(#players))
    end
end
gameLoop(250, function()
    local ok, err = pcall(zombieSwingMirror)
    if not ok then log("ZA error: " .. tostring(err)) end
end)

-- ===========================================================================
-- Downed / revive. In co-op, a hit that would kill you puts you down instead:
-- you crawl, can't jump, and bleed out over DN.BLEED seconds (zombie hits
-- while down take a couple of seconds off). A partner crouching next to you
-- for DN.REVIVE seconds gets you back up at DN.UP_HP health. Single player is
-- untouched (no remote players = vanilla death).
--
-- Host is authoritative. Lethal damage is caught in a PRE hook on the native
-- GameplayStatics:ApplyDamage (zombie hits, bleeding etc. all go through it;
-- Blueprint hooks only run after the function, too late). State goes to every
-- machine through PlayerState.Score, which the game doesn't use:
--   0 = fine, 100+N = down with N seconds left, 1000+P = being revived, P%.
-- Each machine then handles its own pawn (crouch, crawl speed, no jump) so
-- client prediction agrees with the host, and shows the notifications.
--
-- Bleeding out uses the game's own death, which calls
-- GetPlayerController(self, 0).UnPossess() - on the host that's the HOST's
-- controller, so a client dying used to take the host's character away. We
-- re-possess the host's pawn straight after.
-- ===========================================================================
local DN = { BLEED = 60, REVIVE = 5, DOWN_HP = 5, UP_HP = 30, RANGE = 260,
             down = {}, allowKill = {}, me = nil, lastMsg = 0, msgT = 0, nErr = false }

local function dnLocalPC()
    for _, c in ipairs(listControllers()) do
        if safe(function() return c:IsLocalController() end, false) == true then return c end
    end
    return nil
end
local function dnIsHost()
    local world = UEHelpers.GetWorld()
    if not (world and safe(function() return world:IsValid() end, false)) then return false end
    local gm = safe(function() return world.AuthorityGameMode end, nil)
    return gm ~= nil and safe(function() return gm:IsValid() end, false)
end
local function dnCoop()   -- host with at least one remote player
    for _, c in ipairs(listControllers()) do
        if safe(function() return c:IsLocalController() end, true) == false then return true end
    end
    return false
end
local function dnValid(o) return o ~= nil and safe(function() return o:IsValid() end, false) end
local function dnCMC(p)
    local c = safe(function() return p.CharacterMovement end, nil)
    if c ~= nil and safe(function() return c:IsValid() end, false) then return c end
    return nil
end
local function dnHealth(p)
    local mc = safe(function() return p.MedicalComponent end, nil)
    if not dnValid(mc) then return nil end
    return safe(function() return mc.Health end, nil)
end
local function dnSetHealth(p, h)
    local mc = safe(function() return p.MedicalComponent end, nil)
    if not dnValid(mc) then return end
    pcall(function() mc.Health = h end)
    pcall(function() p:SendHealthToClient(h) end)
end
local function dnState(p)  -- read the replicated state off any pawn
    local ps = safe(function() return p.PlayerState end, nil)
    if not dnValid(ps) then return "up", 0 end
    local sc = safe(function() return ps.Score end, 0) or 0
    if sc >= 10000 then return "up", 0 end   -- host carrying time of day (see TOD)
    if sc >= 1000 then return "reviving", sc - 1000 end
    if sc >= 100 then return "down", sc - 100 end
    return "up", 0
end
local function dnPublish(p, v)
    local ps = safe(function() return p.PlayerState end, nil)
    if not (ps and safe(function() return ps:IsValid() end, false)) then return end
    if safe(function() return ps.Score end, -1) == v then return end
    pcall(function() ps.Score = v end)
    pcall(function()
        StaticFindObject("/Script/Engine.Default__NetPushModelHelpers"):MarkPropertyDirty(ps, FName("Score"))
    end)
end
DN.isDown = function(p)
    local k = safe(function() return p:GetAddress() end, nil)
    return k ~= nil and DN.down[k] ~= nil
end

local function dnNotify(txt, pawn, secs)
    local ok = pcall(function()
        local gfl = StaticFindObject("/Game/Blueprints/GameFunctionLibrary.Default__GameFunctionLibrary_C")
        gfl:CreateNotificationUI(FText(txt), nil, { R = 1.0, G = 0.35, B = 0.3, A = 1.0 }, secs or 3.0, false, pawn)
    end)
    if not ok and not DN.nErr then DN.nErr = true; log("DN: notification failed (" .. txt .. ")") end
end

-- Crouched by any measure: the flag, the movement component's view, or a
-- crouch that's been asked for but not applied yet (server copy of a remote
-- player lags a move or two behind their input).
DN.isCrouching = function(o)
    if safe(function() return o.bIsCrouched end, false) then return true, "flag" end
    local cmc = safe(function() return o.CharacterMovement end, nil)
    if dnValid(cmc) then
        if safe(function() return cmc:IsCrouching() end, false) then return true, "cmc" end
        if safe(function() return cmc.bWantsToCrouch end, false) then return true, "wants" end
    end
    return false, "no"
end
-- is anyone other than p alive and on their feet to come and revive them?
local function dnHasReviver(p)
    local k = safe(function() return p:GetAddress() end, 0)
    for _, o in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
        if dnValid(o) and safe(function() return o:GetAddress() end, 0) ~= k
           and safe(function() return o:GetLocalRole() end, 0) ~= 0
           and not safe(function() return o["PlayerDead?"] end, false) and not DN.isDown(o)
           and safe(function() return o.Controller end, nil) ~= nil and dnValid(safe(function() return o.Controller end, nil)) then
            return true
        end
    end
    return false
end

local function dnEnter(p)
    local key = safe(function() return p:GetAddress() end, nil)
    if not key or DN.down[key] then return end
    local cmc = dnCMC(p)
    DN.down[key] = { p = p, t = DN.BLEED, rev = 0,
        walk = cmc and safe(function() return cmc.MaxWalkSpeed end, nil),
        crouch = cmc and safe(function() return cmc.MaxWalkSpeedCrouched end, nil),
        jump = cmc and safe(function() return cmc.JumpZVelocity end, nil) }
    dnSetHealth(p, DN.DOWN_HP)
    dnPublish(p, 100 + DN.BLEED)
    log(("DN: %s is DOWN (%ds to bleed out)"):format(className(p), DN.BLEED))
end

-- host: a revive stops the bleeding. It used to go on, and heavy bleeding takes
-- the 30 health a revive gives in about 9 s, so they went straight down again.
DN.patchUp = function(p)
    local m = safe(function() return p.MedicalComponent end, nil)
    if not dnValid(m) then return end
    for _, f in ipairs({ "Bleed?", "HeavyBleed?" }) do
        if safe(function() return m[f] end, false) == true then
            pcall(function() m[f] = false end)
            pcall(function() StaticFindObject("/Script/Engine.Default__NetPushModelHelpers"):MarkPropertyDirty(m, FName(f)) end)
            pcall(function() m["OnRep_" .. f](m) end)
            log("DN: the revive stopped " .. f:gsub("%?", ""))
        end
    end
end
-- The game turns the screen gray by health when you are hurt or healed. The
-- revive sets the health directly, so the gray stayed. Follow the health for a
-- while after one.
DN.ungray = function(me, left)
    gameDelay(left and 2000 or 300, function()
        if not dnValid(me) or DN.me or safe(function() return me["PlayerDead?"] end, false) == true then return end
        pcall(function() me:SetPostProcessHealth(false) end)
        left = (left or 90) - 1
        if left > 0 and (dnHealth(me) or 100) < 70 then DN.ungray(me, left) end
    end)
end

local function dnRestoreMove(p, d)
    local cmc = dnCMC(p)
    if not cmc then return end
    if d.walk then pcall(function() cmc.MaxWalkSpeed = d.walk end) end
    if d.crouch then pcall(function() cmc.MaxWalkSpeedCrouched = d.crouch end) end
    if d.jump then pcall(function() cmc.JumpZVelocity = d.jump end) end
end

-- The death sequence calls GetPlayerController(0)...ResetPassiveSkills() - on
-- the host that resets the HOST's passive skills whenever a joiner dies.
-- Snapshot them just before a joiner's death and put them back after.
local function dnHostSkills()
    local pc = dnLocalPC()
    DN.psCls = DN.psCls or StaticFindObject("/Game/Blueprints/Components/PassiveSkillsComponent.PassiveSkillsComponent_C")
    if not (dnValid(pc) and dnValid(DN.psCls)) then return nil end
    local comp = safe(function() return pc:GetComponentByClass(DN.psCls) end, nil)
    return dnValid(comp) and comp or nil
end
DN.guardHostSkills = function(why)
    local comp = dnHostSkills()
    if not comp then return end
    local vals = {}
    pcall(function()
        DN.psCls:ForEachProperty(function(prop)
            local n = safe(function() return prop:GetFName():ToString() end, nil)
            if n then
                local v = safe(function() return comp[n] end, nil)
                if type(v) == "number" or type(v) == "boolean" then vals[n] = v end
            end
        end)
    end)
    local function restore(tag)
        local c = dnHostSkills()
        if not c then return end
        local changed = 0
        for n, v in pairs(vals) do
            if safe(function() return c[n] end, v) ~= v then
                pcall(function() c[n] = v end)
                changed = changed + 1
            end
        end
        if changed > 0 then log(("DN: put back %d of the host's passive skill values (%s, %s)"):format(changed, why, tag)) end
    end
    gameDelay(300, function() restore("0.3s") end)
    gameDelay(2000, function() restore("2s") end)
end

local function dnBleedOut(key, d)
    local p = d.p
    DN.down[key] = nil
    dnPublish(p, 0)
    dnRestoreMove(p, d)
    local pc = dnLocalPC()
    local hostPawn = pc and safe(function() return pc.Pawn end, nil)
    log("DN: " .. className(p) .. " bled out")
    if safe(function() return p:IsLocallyControlled() end, true) == false then pcall(DN.guardHostSkills, "joiner bled out") end
    DN.allowKill[key] = true
    local ok, err = pcall(function()
        StaticFindObject("/Script/Engine.Default__GameplayStatics"):ApplyDamage(p, 1000.0, nil, nil, nil)
    end)
    DN.allowKill[key] = nil
    if not ok then log("DN: kill failed: " .. tostring(err)) end
    -- the game's death unpossesses GetPlayerController(0) = the host. Only put
    -- the host back when it was a JOINER who died - when the host itself bleeds
    -- out, the host losing that (dead) body is exactly right.
    local remote = safe(function() return p:IsLocallyControlled() end, true) == false
    if remote and hostPawn and safe(function() return hostPawn:GetAddress() end, 0) ~= key then
        DN.repossess = { pc = pc, pawn = hostPawn, n = 0 }
    end
end

DN.bleedOut = dnBleedOut
local function dnHostTick()
    do  -- the host's own living body, for DN.suicide
        local pc = dnLocalPC()
        local me = pc and safe(function() return pc.Pawn end, nil)
        if dnValid(me) and safe(function() return me["PlayerDead?"] end, false) ~= true then DN.hostPawn = me end
    end
    -- put the host back in its own body if a remote death took it
    local r = DN.repossess
    if r then
        r.n = r.n + 1
        if r.pc and r.pawn and safe(function() return r.pc:IsValid() and r.pawn:IsValid() end, false) then
            local cur = safe(function() return r.pc.Pawn end, nil)
            local curOk = cur and safe(function() return cur:IsValid() end, false)
            if not curOk or cur:GetAddress() ~= r.pawn:GetAddress() then
                local ok = pcall(function() r.pc:Possess(r.pawn) end)
                log("DN: host lost its pawn to the death code - re-possess " .. tostring(ok))
                DN.oneHud(r.pawn)
                DN.repossess = nil
            end
        end
        if r.n > 8 then DN.repossess = nil end
    end
    if not dnCoop() then return end
    local players = {}
    for _, pc in ipairs(livePlayers(5)) do
        if safe(function() return pc:IsValid() end, false) and not safe(function() return pc["PlayerDead?"] end, false) then
            players[#players + 1] = pc
        end
    end
    for _, p in ipairs(players) do
        -- slow drains (hunger, radiation...) that never hit ApplyDamage
        -- a freshly spawned character sits at 0 health until its save data
        -- loads, so leave anything younger than 10s alone
        local age = safe(function() return p:GetGameTimeSinceCreation() end, 0) or 0
        local h = dnHealth(p)
        local ctl = safe(function() return p.Controller end, nil)
        if age >= 10 and h and h <= 2 and dnValid(ctl) and not DN.isDown(p) and dnHasReviver(p) then dnEnter(p) end
    end
    for key, d in pairs(DN.down) do
        local p = d.p
        if not safe(function() return p:IsValid() end, false) then
            DN.down[key] = nil
        else
            if (dnHealth(p) or 0) ~= DN.DOWN_HP then dnSetHealth(p, DN.DOWN_HP) end
            local cmc = dnCMC(p)
            if cmc then
                pcall(function() cmc.MaxWalkSpeed = 70 end)
                pcall(function() cmc.MaxWalkSpeedCrouched = 70 end)
                pcall(function() cmc.JumpZVelocity = 0 end)
            end
            local pl = safe(function() return p:K2_GetActorLocation() end, nil)
            local reviver, near, nearD, nearC = nil, nil, 1e9, nil
            for _, o in ipairs(players) do
                if o:GetAddress() ~= key and not DN.isDown(o) then
                    local ol = safe(function() return o:K2_GetActorLocation() end, nil)
                    if pl and ol then
                        local d2 = math.sqrt((ol.X - pl.X)^2 + (ol.Y - pl.Y)^2)
                        local dz = math.abs(ol.Z - pl.Z)
                        local cr, why = DN.isCrouching(o)
                        if not cr then
                            local v = safe(function() return o:GetVelocity() end, nil)
                            local sp = v and math.sqrt(v.X * v.X + v.Y * v.Y) or 999
                            if sp < 40 then cr, why = true, "still" else why = ("moving %.0f"):format(sp) end
                        end
                        if d2 < nearD then near, nearD, nearC = o, d2, why end
                        if cr and d2 < DN.RANGE and dz < 200 then reviver = o; break end
                    end
                end
            end
            -- every 2s while down, say why a revive is or isn't happening
            d.diag = (d.diag or 0) + 1
            if d.diag % 8 == 1 then
                log(("DN: %s down %.0fs left, rev %d%%, nearest partner %s at %.0f (crouch: %s)"):format(
                    className(p), d.t, math.floor(d.rev * 100), near and className(near) or "none", nearD, tostring(nearC)))
            end
            if not reviver and not dnHasReviver(p) and d.t > 2 then
                d.t = 2   -- partner's dead or down too: nobody's coming
            end
            if reviver then
                d.miss = 0
                d.rev = d.rev + 0.25 / DN.REVIVE
            else
                -- a second of grace so a flicker in crouch/range doesn't wipe progress
                d.miss = (d.miss or 0) + 1
                if d.miss > 4 then d.rev = 0 end
                if d.rev == 0 then d.t = d.t - 0.25 end
            end
            if d.rev >= 1 then
                DN.down[key] = nil
                dnRestoreMove(p, d)
                DN.graceP, DN.graceT = key, os.clock() + 3   -- one zombie hit takes most of the 30 health
                dnSetHealth(p, DN.UP_HP)
                pcall(DN.patchUp, p)
                dnPublish(p, 0)
                log("DN: " .. className(p) .. " revived by " .. className(reviver))
            elseif d.t <= 0 then
                dnBleedOut(key, d)
            elseif d.rev > 0 then
                dnPublish(p, 1000 + math.floor(d.rev * 100))
            else
                dnPublish(p, 100 + math.ceil(d.t))
            end
        end
    end
end

-- List every player character this machine knows about (debugging the extra
-- character that shows up after a death).
DN.census = function(tag)
    local pcs = safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}
    log(("CENSUS %s: %d player characters"):format(tag, #pcs))
    for i, p in ipairs(pcs) do
        if dnValid(p) then
            local c = safe(function() return p.Controller end, nil)
            local cs = dnValid(c) and (className(c) .. (safe(function() return c:IsLocalController() end, false) and "(local)" or "(remote)")) or "none"
            local l = safe(function() return p:K2_GetActorLocation() end, nil)
            local role = safe(function() return p:GetLocalRole() end, "?")
            if type(role) == "userdata" then role = safe(function() return role:get() end, "?") end
            log(("CENSUS %s  #%d %s role=%s ctl=%s dead=%s hp=%s age=%.0f hidden=%s at %s"):format(tag, i,
                string.format("%X", safe(function() return p:GetAddress() end, 0)) , tostring(role), cs,
                tostring(safe(function() return p["PlayerDead?"] end, "?")), tostring(dnHealth(p)),
                safe(function() return p:GetGameTimeSinceCreation() end, -1) or -1,
                tostring(safe(function() return p.bHidden end, "?")),
                l and ("%.0f,%.0f,%.0f"):format(l.X, l.Y, l.Z) or "?"))
        end
    end
end

-- A client loads the same save as the host and runs the single-player "spawn
-- the player at the saved spot" itself, so it ends up with an extra character
-- of its own standing where the host is (role Authority on a client = made
-- locally, nobody else can see it). Remove those, and log which game function
-- made them so we can stop it at the source.
DN.ghosts = DN.ghosts or {}
local function dnGhostSweep()
    for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
        if dnValid(p) then
            local role = safe(function() return p:GetLocalRole() end, 0)
            if type(role) == "userdata" then role = safe(function() return role:get() end, 0) end
            if role == 1 or role == 2 then
                -- a dead player's body (the old one after a respawn) falls
                -- through the ground on clients: the host stops sending its
                -- movement and the copy here keeps falling. Put it back where
                -- it was last seen standing and stop it moving.
                local k = safe(function() return p:GetAddress() end, 0)
                local cm = safe(function() return p.CharacterMovement end, nil)
                local mode = dnValid(cm) and safe(function() return cm.MovementMode end, 0) or 0
                if type(mode) == "userdata" then mode = safe(function() return mode:get() end, 0) end
                local l = safe(function() return p:K2_GetActorLocation() end, nil)
                DN.okLoc = DN.okLoc or {}
                if mode ~= 3 and l then DN.okLoc[k] = { X = l.X, Y = l.Y, Z = l.Z }
                elseif mode == 3 and l and DN.okLoc[k] and l.Z < DN.okLoc[k].Z - 400
                    and safe(function() return p["PlayerDead?"] end, false) == true then
                    local o = DN.okLoc[k]
                    pcall(function() cm:DisableMovement() end)
                    pcall(function() p:K2_SetActorLocation(o, false, {}, true) end)
                    DN.okLoc[k] = nil
                    log(("DN: a dead player's body was falling through the ground - put it back at %.0f,%.0f,%.0f"):format(o.X, o.Y, o.Z))
                end
            end
            if role == 3 then
                local k = safe(function() return p:GetAddress() .. ":" .. p:GetFName():ToString() end, "")
                if not DN.ghosts[k] then
                    DN.ghosts[k] = true
                    local l = safe(function() return p:K2_GetActorLocation() end, nil)
                    local ok = pcall(function() p:K2_DestroyActor() end)
                    log(("DN: removed a client-only ghost character at %s -> %s"):format(
                        l and ("%.0f,%.0f,%.0f"):format(l.X, l.Y, l.Z) or "?", tostring(ok)))
                end
            end
        end
    end
end
local function dnHookSpawns()
    if DN.spawnHooked then return end
    local gi = StaticFindObject("/Game/Blueprints/SD_GameInstance.SD_GameInstance_C")
    if not dnValid(gi) then return end
    DN.spawnHooked = true
    local n = 0
    pcall(function()
        gi:ForEachFunction(function(fn)
            local name = safe(function() return fn:GetFName():ToString() end, "")
            if name:find("Spawn") and not name:find("Delegate") and not name:find("Ubergraph") then
                if pcall(function()
                    RegisterHook("/Game/Blueprints/SD_GameInstance.SD_GameInstance_C:" .. name, function()
                        log(("GI: %s ran (%s)"):format(name, dnIsHost() and "has authority" or "network client"))
                    end)
                end) then n = n + 1 end
            end
        end)
    end)
    log("DN: watching " .. n .. " SD_GameInstance spawn functions")
end

-- Late joiners see everyone naked. Clothing goes Svr_AttachClothing ->
-- MC_AttachClothing(component, mesh, ...), a multicast that sets the mesh on
-- every machine - but the host dresses while loading its save, before anyone
-- has joined, so nobody else ever got those calls. When a player joins, the host
-- replays the current mesh of every skeletal mesh component on every player
-- through that same multicast. Body Part = None skips the game's body-part
-- swapping and just sets the mesh.
-- (MARK: any name the game doesn't know works like None, and tells the joiner's
-- mod that this is the host's word and not the joiner's own equip code.)
local CS = { known = {}, due = {}, err = false, MARK = "SDMPHost" }
-- Files that must outlive the mod's folder: what a joiner had, their level and
-- skills, the host's number and the party's quests. They used to sit next to
-- the mod, so updating by deleting the old ue4ss folder would lose them. They're in the game's own Saved folder now; a
-- file still in the old place is copied over the first time it's asked for.
CS.kept = {}
CS.keepPath = function(name)
    if CS.kept[name] then return CS.kept[name] end
    local src = debug.getinfo(1, "S").source or ""
    local old = (src:match("^@(.*)[/\\]Scripts[/\\]main%.lua$") or "ue4ss/Mods/SDMPDiag") .. "\\" .. name
    local la = os.getenv("LOCALAPPDATA")
    if not la then return old end
    local new = la .. "\\SurrounDead\\Saved\\" .. name
    local f = io.open(new, "r")
    if f then f:close(); CS.kept[name] = new; return new end
    local o = io.open(old, "r")
    local txt = o and o:read("a")
    if o then o:close() end
    if txt then
        f = io.open(new, "w")
        if not f then return old end
        f:write(txt); f:close()
        log("KEEP: moved " .. name .. " to the game's Saved folder")
    else
        -- nothing yet: see if the folder can be written to, leave no empty file
        f = io.open(new .. ".tmp", "w")
        if not f then return old end
        f:close(); os.remove(new .. ".tmp")
    end
    CS.kept[name] = new
    return new
end
local CS_SLOTS = { "Torso", "Biceps", "LowerThighs", "Clothing_Feet", "Clothing_Legs", "Clothing_Torso", "head",
                   "Clothing_Gloves", "Arms", "Feet", "LowerLegs", "Legs", "Hands", "Clothing_Armor" }
local function clothingResend(why, only)
    local smc = StaticFindObject("/Script/Engine.SkeletalMeshComponent")
    if not dnValid(smc) then return end
    local sent, pawns = 0, 0
    for _, p in ipairs(livePlayers(3)) do
        if dnValid(p) and (not only or only[safe(function() return p:GetAddress() end, 0)])
           and not safe(function() return p["PlayerDead?"] end, false) then
            pawns = pawns + 1
            local main = safe(function() return p.Mesh:GetAddress() end, 0)
            -- the character Blueprint's own component variables (Torso, Arms,
            -- the clothing slots...) - every one holding a skeletal mesh component
            if not CS.names then
                CS.names = {}
                local cls = StaticFindObject("/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C")
                pcall(function()
                    cls:ForEachProperty(function(prop)
                        local n = safe(function() return prop:GetFName():ToString() end, nil)
                        if n then
                            local v = safe(function() return p[n] end, nil)
                            if type(v) == "userdata" and dnValid(v) and className(v):find("SkeletalMeshComponent") then
                                CS.names[#CS.names + 1] = n
                            end
                        end
                    end)
                end)
                log("CS: clothing/body slots: " .. table.concat(CS.names, ", "))
            end
            local list = {}
            for _, n in ipairs(CS.names) do
                local c = safe(function() return p[n] end, nil)
                if dnValid(c) then list[#list + 1] = { n = n, c = c } end
            end
            for _, it in ipairs(list) do
                local c = it.c
                if safe(function() return c:GetAddress() end, 0) ~= main then
                    local mesh = safe(function() return c:GetSkeletalMeshAsset() end, nil) or safe(function() return c.SkeletalMesh end, nil)
                    if mesh ~= nil and not dnValid(mesh) then mesh = nil end
                    if (CS.shown or 0) < 40 then
                        CS.shown = (CS.shown or 0) + 1
                        log(("CS:   %s.%s = %s"):format(string.format("%X", safe(function() return p:GetAddress() end, 0)),
                            it.n, mesh and safe(function() return mesh:GetFName():ToString() end, "?") or "none"))
                    end
                    -- queued, not sent: Unreal drops unreliable multicasts past
                    -- net.MaxRPCPerNetUpdate (default 2) per actor per net update
                    CS.queue = CS.queue or {}
                    CS.queue[#CS.queue + 1] = { p = p, c = c, mesh = mesh }
                    sent = sent + 1
                end
            end
        end
    end
    log(("CS: queued %d clothing/body meshes on %d players (%s)"):format(sent, pawns, why))
end
-- Unreal refuses a message bigger than 64 KB, on both ends. A joiner's whole
-- inventory is one message: with about 300 items it got too big, the joiner saw
-- empty slots and no gear, and a new game with the same host changed nothing
-- (Alpha47400, 351 items). Both machines need this before the inventory is sent.
CS.bigMsg = function()
    if CS.big then return end
    CS.big = pcall(function()
        StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"):ExecuteConsoleCommand(
            UEHelpers.GetWorld(), "net.MaxConstructedPartialBunchSizeBytes 4194304", nil)
    end)
    log("CS: room for a big inventory -> " .. tostring(CS.big))
end
local function clothingDrain()
    if not CS.queue or #CS.queue == 0 then return end
    if not CS.cvar then
        CS.cvar = true
        pcall(function()
            StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"):ExecuteConsoleCommand(
                UEHelpers.GetWorld(), "net.MaxRPCPerNetUpdate 16", nil)
        end)
        log("CS: net.MaxRPCPerNetUpdate -> 16")
    end
    local perPawn = {}
    local i = 1
    while i <= #CS.queue do
        local it = CS.queue[i]
        local k = safe(function() return it.p:GetAddress() end, 0)
        if (perPawn[k] or 0) >= 4 then
            i = i + 1
        else
            table.remove(CS.queue, i)
            if dnValid(it.p) and dnValid(it.c) then
                perPawn[k] = (perPawn[k] or 0) + 1
                -- send what the slot holds NOW: a player who changed clothes
                -- between queueing and sending (e.g. right as someone joins)
                -- would otherwise be put back in the old piece (cloth flake)
                local mesh = safe(function() return it.c:GetSkeletalMeshAsset() end, nil) or safe(function() return it.c.SkeletalMesh end, nil)
                if mesh ~= nil and not dnValid(mesh) then mesh = nil end
                local ok, err = pcall(function() it.p:MC_AttachClothing(it.c, mesh, {}, true, FName(CS.MARK), false) end)
                if not ok and not CS.err then CS.err = true; log("CS: MC_AttachClothing failed: " .. tostring(err)) end
            end
        end
    end
    if #CS.queue == 0 then log("CS: clothing resend sent") end
end
-- Equipped gear (cap, mask, backpack, weapons, flashlight) are item actors the
-- game attaches to the character, spawned with replication OFF - single-player
-- never needed them on the network, so nobody else ever sees them. While
-- co-op is running the host turns replication on for anything attached to a
-- player; Unreal then sends the actor along with its attachment.
CS.gearDone = CS.gearDone or {}
-- Players must never drop out of each other's network range (150 m by
-- default). When they did, the partner's character was deleted on the other
-- screen and made again on the way back - and since clothes only travel by
-- multicast, it came back undressed for good. Keep player characters, what
-- they wear and the car they sit in relevant at any distance.
CS.keepRelevant = function()
    local function keep(a)
        if dnValid(a) and safe(function() return a.bAlwaysRelevant end, true) == false then
            pcall(function() a.bAlwaysRelevant = true end)
            CS.kept = (CS.kept or 0) + 1
            if CS.kept <= 12 then log("NET: " .. className(a) .. " now stays visible at any distance") end
        end
    end
    for _, p in ipairs(livePlayers(10)) do
        if dnValid(p) then
            keep(p)
            local list = {}
            pcall(function() p.Children:ForEach(function(_, e) list[#list + 1] = e:get() end) end)
            for _, a in ipairs(list) do
                if dnValid(a) and className(a):find("Pickup") and dnValid(safe(function() return a:GetAttachParentActor() end, nil)) then keep(a) end
            end
            local car = safe(function() return p:GetAttachParentActor() end, nil)
            if dnValid(car) then keep(car) end
        end
    end
end
local function gearReplicate()
    local n = 0
    for _, p in ipairs(livePlayers(10)) do
        if dnValid(p) then
            local list = {}
            pcall(function() p.Children:ForEach(function(_, e) list[#list + 1] = e:get() end) end)
            for _, a in ipairs(list) do
                if dnValid(a) then
                    local k = safe(function() return a:GetAddress() .. ":" .. a:GetFName():ToString() end, "")   -- addresses are used again
                    if not CS.gearDone[k] and safe(function() return a.bReplicates end, true) == false
                       and dnValid(safe(function() return a:GetAttachParentActor() end, nil))
                       and className(a):find("Pickup") then
                        CS.gearDone[k] = true
                        local ok = pcall(function() a:SetReplicates(true) end)
                        -- attach offsets (the bat's -90 pitch) only travel reliably
                        -- with movement replication on
                        pcall(function() a:SetReplicateMovement(true) end)
                        pcall(function() a:ForceNetUpdate() end)
                        n = n + 1
                        if n <= 12 then
                            local root = safe(function() return a.RootComponent end, nil)
                            local r = dnValid(root) and (safe(function() return root:GetRelativeRotation() end, nil) or safe(function() return root.RelativeRotation end, nil))
                            log(("GEAR: replicating %s on %X -> %s (rel rot %s, physics %s)"):format(className(a), safe(function() return p:GetAddress() end, 0), tostring(ok),
                                r and ("%.0f,%.0f,%.0f"):format(r.Pitch, r.Yaw, r.Roll) or "?",
                                tostring(dnValid(root) and safe(function() return root:IsSimulatingPhysics() end, "?"))))
                        end
                    end
                end
            end
        end
    end
end
-- Items lying on the ground are pickup actors spawned with replication OFF,
-- same as gear: a joiner never saw anything the host or another player
-- dropped, and the host's copy of a level item it picked up stayed put on
-- the joiner's screen. While co-op is running the host turns replication on
-- for loose pickups within 80 m of a joiner, so they appear, fall and vanish
-- for everyone. Level-placed items keep their identity (the joiner's own copy
-- becomes the replicated one, like doors).
CS.groundDone = CS.groundDone or {}
CS.GROUND_R2 = 8000 * 8000
local function groundReplicate()
    local remote = {}
    for _, p in ipairs(livePlayers(5)) do
        if safe(function() return p:IsLocallyControlled() end, true) == false then
            local l = safe(function() return p:K2_GetActorLocation() end, nil)
            if l then remote[#remote + 1] = l end
        end
    end
    if #remote == 0 then return end
    local n, seen = 0, 0
    for _, c in ipairs(safe(function() return FindAllOf("BP_JigPickupComponent_C") end, nil) or {}) do
        local a = dnValid(c) and safe(function() return c:GetOwner() end, nil)
        if dnValid(a) then
            seen = seen + 1
            local k = safe(function() return a:GetAddress() end, 0)
            -- (the game uses an address again: remembered by that alone, a new
            -- item was taken for an old one and never showed up for the joiner)
            k = k .. ":" .. safe(function() return a:GetFName():ToString() end, "")
            if not CS.groundDone[k] and safe(function() return a.bReplicates end, true) == false
               and not dnValid(safe(function() return a:GetAttachParentActor() end, nil))
               and CS.inPlayWorld(a) then
                local l = safe(function() return a:K2_GetActorLocation() end, nil)
                local near = false
                for _, r in ipairs(remote) do
                    if l and (l.X - r.X)^2 + (l.Y - r.Y)^2 < CS.GROUND_R2 then near = true; break end
                end
                if near then
                    CS.groundDone[k] = true
                    pcall(function() a:SetReplicates(true) end)
                    pcall(function() a:SetReplicateMovement(true) end)
                    pcall(function() a:ForceNetUpdate() end)
                    n = n + 1
                    if n <= 6 then log("GROUND: replicating " .. className(a)) end
                end
            end
        end
    end
    if n > 0 then log(("GROUND: %d loose item(s) now replicate (%d pickups loaded)"):format(n, seen)) end
end
CS.groundReplicate = groundReplicate
-- Joiner: an item someone else held has its collision off here, and when they
-- drop it only the host turns that back on. It lay in view, but couldn't be
-- aimed at: no pick-up prompt (SrKWaLLa). Hidden ones are already taken.
CS.loose = {}
CS.looseItems = function()
    if dnIsHost() or not worldSettled() then return end
    for _, c in ipairs(safe(function() return FindAllOf("BP_JigPickupComponent_C") end, nil) or {}) do
        local a = dnValid(c) and safe(function() return c:GetOwner() end, nil)
        if dnValid(a) then
            local k = a:GetAddress()
            local held = dnValid(safe(function() return a:GetAttachParentActor() end, nil))
            if held and CS.loose[k] then
                CS.loose[k] = nil
                local by = safe(function() return a:GetAttachParentActor() end, nil)
                if not safe(function() return by:IsLocallyControlled() end, true) then pcall(function() a:SetActorEnableCollision(false) end) end
            elseif not held and safe(function() return a.bHidden end, true) == false
                   and safe(function() return a:GetActorEnableCollision() end, true) == false and CS.inPlayWorld(a) then
                local l = safe(function() return a:K2_GetActorLocation() end, nil)
                if l and math.abs(l.X) + math.abs(l.Y) > 10 then   -- 0,0,0: parked, not on the ground
                    CS.loose[k] = true
                    pcall(function() a:SetActorEnableCollision(true) end)
                    CS.looseN = (CS.looseN or 0) + 1
                    if CS.looseN <= 20 then log("GROUND: a dropped " .. className(a) .. " can be picked up here now") end
                end
            end
        end
    end
end
gameLoop(700, function() pcall(CS.looseItems) end)
local function clothingSync()
    clothingDrain()
    CS.gt = (CS.gt or 0) + 1
    if CS.gt % 8 == 0 and dnCoop() then pcall(gearReplicate) end   -- every 2s
    if CS.gt % 4 == 2 and dnCoop() then pcall(CS.keepRelevant) end -- every 1s
    if CS.gt % 8 == 4 and dnCoop() then pcall(groundReplicate) end -- every 2s, offset
    local now = os.time()
    for _, c in ipairs(listControllers()) do
        if safe(function() return c:IsLocalController() end, true) == false then
            local p = safe(function() return c.Pawn end, nil)
            if dnValid(p) then
                local k = safe(function() return p:GetAddress() end, nil)
                if k and not CS.known[k] then
                    CS.known[k] = true
                    CS.due[#CS.due + 1] = now + 5
                    CS.due[#CS.due + 1] = now + 15
                end
            end
        end
    end
    local run = false
    for i = #CS.due, 1, -1 do
        if now >= CS.due[i] then table.remove(CS.due, i); run = true end
    end
    if run then clothingResend("player joined") end
    if CS.gt % 2 == 0 and dnCoop() then pcall(CS.watchLooks) end
end
-- Skin through the clothes (IRISHBASTARD): when someone changes clothes the
-- game also takes away the bare body parts underneath (torso, legs, hands...).
-- On a joiner's machine its own equip code then puts them back, for every
-- player it sees, and sometimes keeps a piece that was taken off. The host has
-- it right, so after every change of a player's look the host sends all their
-- slots again: once the look has held for a moment and once more 3 s later
-- (the joiner's own code can run late, and these sends can get lost).
CS.looks = {}
CS.watchLooks = function()
    if not CS.names then return end
    local now, seen, only, any = os.clock(), {}, {}, false
    for _, p in ipairs(livePlayers(3)) do
        local k = dnValid(p) and safe(function() return p:GetAddress() end, nil)
        if k then
            seen[k] = true
            local t = {}
            for i, n in ipairs(CS.names) do
                t[i] = safe(function()
                    local m = p[n]:GetSkeletalMeshAsset()
                    return dnValid(m) and m:GetAddress() or 0
                end, 0)
            end
            local look = table.concat(t, ",")
            local e = CS.looks[k]
            if not e then
                CS.looks[k] = { look = look }
            elseif e.look ~= look then
                e.look, e.at, e.again = look, now + 0.7, now + 3.7
            elseif e.at and now >= e.at then
                e.at = nil; only[k] = true; any = true
            elseif e.again and now >= e.again then
                e.again = nil; only[k] = true; any = true
            end
        end
    end
    for k in pairs(CS.looks) do if not seen[k] then CS.looks[k] = nil end end
    if any then clothingResend("changed clothes", only) end
end
-- Joiners lost clothing they put on: the server's MC_AttachClothing(slot, mesh)
-- arrives, then the joiner's own copy of the equip code runs a second
-- MC_AttachClothing(slot, nil) locally and empties the slot (host and other
-- players still see it). When a clothing slot is emptied while the pawn's
-- replicated "...Equipped?" flag still says it's worn, put the last mesh back.
-- Checked again after 600 ms, so a real unequip (flag goes false) stays empty.
CS.FLAG = { Clothing_Torso = "ClothingTorsoEquipped?", Clothing_Legs = "ClothingLegsEquipped?",
            Clothing_Feet = "ClothingFeetEquipped?", Clothing_Gloves = "ClothingGlovesEquipped?",
            Clothing_Armor = "BodyArmorEquipped?" }
CS.last = {}
CS.keepClothing = function(ctx, comp, mesh, part)
    if dnIsHost() then return end
    local p = safe(function() return ctx:get() end, nil)
    local c = safe(function() return comp:get() end, nil)
    if not (dnValid(p) and dnValid(c)) then return end
    local slot = safe(function() return c:GetFName():ToString() end, "")
    local flag = CS.FLAG[slot]
    if not flag then return end
    local key = ("%X.%s"):format(safe(function() return p:GetAddress() end, 0), slot)
    local m = safe(function() return mesh:get() end, nil)
    if dnValid(m) then CS.last[key] = m; return end
    -- the host says this slot is empty: don't put anything back
    if safe(function() return part:get():ToString() end, "") == CS.MARK then CS.last[key] = nil; return end
    local keep = CS.last[key]
    if not dnValid(keep) then return end
    gameDelay(600, function()
        if not (dnValid(p) and dnValid(c) and dnValid(keep)) then return end
        if safe(function() return p[flag] end, false) ~= true then CS.last[key] = nil; return end
        if CS.last[key] == nil then return end   -- the host emptied it meanwhile
        local cur = safe(function() return c:GetSkeletalMeshAsset() end, nil)
        if dnValid(cur) then return end
        local ok = pcall(function() c:SetSkeletalMeshAsset(keep) end)
        if not ok then ok = pcall(function() c:SetSkeletalMesh(keep, false) end) end
        log(("CS: kept %s on %s (the joiner's own equip code had emptied it) -> %s"):format(
            safe(function() return keep:GetFName():ToString() end, "?"), slot, tostring(ok)))
    end)
end
-- Shared quests (QP). Quests are the Narrative plugin: one NarrativeComponent
-- per player controller, run on the host, synced to its owner. World quests
-- (bounties / laptop events, BP_LaptopEventManager) begin on whatever
-- NarrativeFunctionLibrary:GetNarrativeComponent returns - always the host's
-- own component - so joiners never got them. Narrative has parties built in:
-- while co-op is running the host adds a NarrativePartyComponent to the
-- GameState with every player in it, and makes GetNarrativeComponent return
-- the party for world-quest callers (bounty/laptop managers, quest areas) and
-- the quest journal. Party quests replicate to every member. Overriding the
-- lookup (instead of moving a quest afterwards) means the quest's start events
-- (markers, loot spawners, AI) run once, not twice.
-- Party quests are saved to sdmp_party_quests.txt (class + current state) and
-- restarted from that state when the party is made again.
do
local QP = { t = 0, seen = {} }
CS.QP = QP
QP.PARTY_CLS = "/Script/Narrative.NarrativePartyComponent"
QP.FILE = "sdmp_party_quests.txt"
local function qpPath() return CS.keepPath(QP.FILE) end
-- callers whose quests belong to everyone; dialogue (traders, quest givers,
-- the character's own interact) stays personal
-- quest sources: their new quests belong to everyone (host only). Dialogue
-- (traders, quest givers) stays personal.
QP.forParty = function(cn)
    if cn:find("Trader") or cn:find("Giver") or cn:find("Dialogue") or cn:find("Journal") or cn == "BP_PlayerCharacter_C" then return false end
    return cn:find("Laptop") ~= nil or cn:find("Bounty") ~= nil or cn:find("Quest") ~= nil
end
-- display: the journal and the character (HUD tracker) show the party's
-- quests while it has any - on both machines - except mid-dialogue, where the
-- character needs the player's own component
QP.isDisplay = function(cn) return cn:find("Journal") ~= nil or cn == "BP_PlayerCharacter_C" end
QP.myComp = function()
    if QP.mine and dnValid(QP.mine) then return QP.mine end
    QP.mine = nil
    for _, c in ipairs(FindAllOf("NarrativeComponent") or {}) do
        local o = dnValid(c) and safe(function() return c:GetOwner() end, nil)
        if dnValid(o) and className(o) == "BP_PlayerController_C" and safe(function() return o:IsLocalController() end, false) then QP.mine = c end
    end
    return QP.mine
end
QP.partyQuests = function(party)
    local out = {}
    local l = safe(function() return party:GetInProgressQuests() end, nil) or {}
    for i = 1, #l do
        local q = safe(function() return l[i]:get() end, nil)
        if dnValid(q) then
            local path = safe(function() return q:GetClass():GetFullName():match("^%S+%s+(.+)$") end, nil)
            local st = safe(function() return q.CurrentState.ID:ToString() end, "None")
            if path then out[#out + 1] = { path = path, st = st } end
        end
    end
    return out
end
QP.save = function()
    if not dnValid(QP.party) then return end
    local list = QP.partyQuests(QP.party)
    local s = {}
    for _, e in ipairs(list) do s[#s + 1] = e.path .. "|" .. e.st end
    local txt = table.concat(s, "\n")
    if txt == QP.lastSaved then return end
    local f = io.open(qpPath(), "w")
    if f then f:write(txt); f:close(); QP.lastSaved = txt end
end
QP.restore = function()
    local f = io.open(qpPath(), "r"); if not f then return end
    local txt = f:read("a") or ""; f:close()
    QP.lastSaved = txt
    for line in txt:gmatch("[^\r\n]+") do
        local path, st = line:match("^(.-)|(.*)$")
        if path then
            local cls = StaticFindObject(path)
            if not dnValid(cls) then
                pcall(LoadAsset, path:match("^(.-)%.[^%.]+$") or path)
                cls = StaticFindObject(path)
            end
            if dnValid(cls) and not safe(function() return QP.party:IsQuestStartedOrFinished(cls) end, false) then
                local ok, q = pcall(function() return QP.party:BeginQuest(cls, FName(st ~= "" and st or "None")) end)
                log(("QP: restored %s at %s -> %s"):format(path:match("([%w_]+)$") or path, st, tostring(ok and dnValid(q))))
            end
        end
    end
end
QP.hook = function()
    if QP.hooked then return end
    QP.hooked = true
    -- the caller is read in the pre hook; in the post hook the return value
    -- is replaced (set on the last param and returned, as UE4SS versions differ)
    local ok = pcall(RegisterHook, "/Script/Narrative.NarrativeFunctionLibrary:GetNarrativeComponent",
        function(ctx, wc) if QP.off then return end; QP.caller = safe(function() return className(wc:get()) end, "") end,
        function(ctx, wc, rv)
            if QP.off then return end
            local cn = QP.caller or ""
            QP.caller = nil
            -- the journal asks 4 times a frame, open or not, and working it out
            -- took a joiner ~1 ms each time: keep its answer for a quarter second
            local ok2, r
            if cn:find("Journal") then
                local k, now = QP.kept, os.clock()
                if k and k.cn == cn and now - k.t < 0.25 and now >= k.t and (k.r == nil or dnValid(k.r)) then
                    ok2, r = true, k.r
                else
                    ok2, r = pcall(QP.pick, cn)
                    QP.kept = { cn = cn, t = now, r = ok2 and r or nil }
                end
            else
                ok2, r = pcall(QP.pick, cn)
            end
            if ok2 and r then
                if rv then pcall(function() rv:set(r) end) end
                return r
            end
        end)
    log("QP: GetNarrativeComponent hook -> " .. tostring(ok))
end
QP.pick = function(cn)
    local party = QP.party
    local me
    if not dnValid(party) then
        if dnIsHost() then return end
        me = QP.myComp()
        party = me and safe(function() return me:GetParty() end, nil)
        if not dnValid(party) then return end
    end
    if QP.isDisplay(cn) then
        if #(safe(function() return party:GetInProgressQuests() end, nil) or {}) == 0 then return end
        me = me or QP.myComp()
        if me and safe(function() return me:IsInDialogue() end, false) then return end
    elseif not (dnIsHost() and QP.forParty(cn)) then
        return
    end
    if not QP.seen[cn] then QP.seen[cn] = true; log("QP: " .. cn .. " now uses the co-op party's quests") end
    return party
end
-- Joiners never got the quest/dialogue HUD (BP_CustomNarrativeDefaultUI: quest
-- started/updated popups, tracker, and the dialogue window). The client makes
-- it, binds it to its own component (dialogue, personal quests) and to the
-- co-op party (shared quests), leaving the own component as the one its
-- dialogue buttons talk to.
QP.UI_CLS = "/Game/Quests/UI/BP_CustomNarrativeDefaultUI.BP_CustomNarrativeDefaultUI_C"
QP.clientTick = function()
    if dnIsHost() then return end
    QP.ct = (QP.ct or 0) + 1
    if QP.ct % 8 ~= 0 then return end
    local me = QP.myComp()
    local party = me and safe(function() return me:GetParty() end, nil)
    if not dnValid(me) then return end
    local pk = dnValid(party) and party:GetAddress() or 0
    if dnValid(QP.ui) and QP.uiParty == pk then return end
    local ui = QP.ui
    if not dnValid(ui) then
        for _, w in ipairs(safe(function() return FindAllOf("BP_CustomNarrativeDefaultUI_C") end, nil) or {}) do
            if dnValid(w) and safe(function() return w:IsInViewport() end, false) then ui = w end
        end
    end
    local bind = StaticFindObject(QP.UI_CLS .. ":Bind To Component")
    if not dnValid(ui) then
        local cls = StaticFindObject(QP.UI_CLS)
        if not dnValid(cls) then pcall(LoadAsset, QP.UI_CLS:match("^(.-)%.")); cls = StaticFindObject(QP.UI_CLS) end
        local pc = safe(function() return me:GetOwner() end, nil)
        local lib = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
        if not (dnValid(cls) and dnValid(pc) and dnValid(lib)) then return end
        local ok, w = pcall(function() return lib:Create(pc, cls, pc) end)
        if not (ok and dnValid(w)) then
            if not QP.uiErr then QP.uiErr = true; log("QP: couldn't make the quest HUD: " .. tostring(w)) end
            return
        end
        pcall(function() w:AddToViewport(0) end)
        ui = w
        pcall(function() bind(ui, me) end)
        log("QP: made the joiner's quest/dialogue HUD")
    end
    if dnValid(party) then
        pcall(function() bind(ui, party) end)
        pcall(function() ui.NarrativeComponent = me end)
        log("QP: quest HUD follows the co-op party too")
    end
    QP.ui, QP.uiParty = ui, pk
end
-- A party quest's events run once for the party by default (policy Party),
-- and the XP/item reward then lands on one member. Make rewards fire for
-- every member. Covers the class templates and running quests' copies.
QP.REWARDS = { "Quest_Event_RewardPlayerXP_C", "Quest_Event_RewardGiveItem_C" }
QP.rewardsForAll = function()
    local n = 0
    for _, cn in ipairs(QP.REWARDS) do
        for _, e in ipairs(safe(function() return FindAllOf(cn) end, nil) or {}) do
            if dnValid(e) then
                local v = safe(function() local x = e.PartyEventPolicy; return type(x) == "userdata" and x:get() or x end, nil)
                if v == 0 then pcall(function() e.PartyEventPolicy = 1 end); n = n + 1 end
            end
        end
    end
    if n > 0 then QP.rwN = (QP.rwN or 0) + n; if QP.rwN <= 40 then log(("QP: %d quest reward(s) now go to every party member"):format(n)) end end
end
-- A player who left stays in the party's lists (Narrative never takes them
-- out). Once their component is cleared the list holds an empty pointer, and
-- the game crashes on it when the next party quest ends. Keep only members
-- whose player is still here.
QP.prune = function()
    if not dnValid(QP.party) then return end
    local ms, st = QP.party.PartyMembers, QP.party.PartyMemberStates
    local keep, ps, n = {}, {}, #ms
    for i = 1, n do
        local c = ms[i]
        local o = dnValid(c) and safe(function() return c:GetOwner() end, nil)
        if dnValid(o) and not safe(function() return o.bActorIsBeingDestroyed end, false) then
            keep[#keep + 1] = c
            local s = safe(function() return o.PlayerState end, nil)
            if dnValid(s) then ps[#ps + 1] = s end
        end
    end
    if #keep == n or #ps ~= #keep then return end
    ms:Empty(); st:Empty()
    for i, c in ipairs(keep) do ms[i] = c end
    for i, s in ipairs(ps) do st[i] = s end
    log(("QP: took %d player(s) who left out of the party, %d left"):format(n - #keep, #QP.party.PartyMembers))
end
QP.hostTick = function()
    pcall(QP.prune)
    QP.t = QP.t + 1
    if QP.t % 8 ~= 0 then return end   -- every 2 s
    QP.hook()
    if not dnCoop() then return end
    pcall(QP.rewardsForAll)
    if not dnValid(QP.party) then
        local gs
        for _, g in ipairs(safe(function() return FindAllOf("GameStateBase") end, nil) or {}) do if dnValid(g) then gs = g end end
        local cls = StaticFindObject(QP.PARTY_CLS)
        if not (dnValid(gs) and dnValid(cls)) then return end
        local ok, pc = pcall(function()
            return gs:AddComponentByClass(cls, false, { Translation = { X = 0, Y = 0, Z = 0 }, Rotation = { X = 0, Y = 0, Z = 0, W = 1 },
                Scale3D = { X = 1, Y = 1, Z = 1 } }, false)
        end)
        if not (ok and dnValid(pc)) then
            if not QP.err then QP.err = true; log("QP: couldn't make the party: " .. tostring(pc)) end
            return
        end
        pcall(function() pc:SetIsReplicated(true) end)
        QP.party = pc
        log("QP: co-op party made on " .. className(gs))
        QP.needRestore = true
    end
    local n = 0
    for _, c in ipairs(safe(function() return FindAllOf("NarrativeComponent") end, nil) or {}) do
        local o = dnValid(c) and safe(function() return c:GetOwner() end, nil)
        if dnValid(o) and className(o) == "BP_PlayerController_C" and c:GetAddress() ~= QP.party:GetAddress()
           and not dnValid(safe(function() return c:GetParty() end, nil)) then
            local ok, r = pcall(function() return QP.party:AddPartyMember(c) end)
            n = n + 1
            log(("QP: %s player joined the party -> %s"):format(safe(function() return o:IsLocalController() end, false) and "host" or "remote", tostring(ok and r)))
        end
    end
    if QP.needRestore and n > 0 then QP.needRestore = false; pcall(QP.restore) end
    if QP.t % 40 == 0 then pcall(QP.save) end   -- every 10 s
end
end
-- client side: what clothing calls arrive, and what each slot ends up holding
local function csClientWatch()
    if CS.hooked then return end
    local cls = StaticFindObject("/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C")
    if not dnValid(cls) then return end
    CS.hooked = true
    CS.rx = 0
    pcall(function()
        RegisterHook("/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C:MC_AttachClothing", function(ctx, comp, mesh, _, _, part)
            pcall(CS.keepClothing, ctx, comp, mesh, part)
            CS.rx = CS.rx + 1
            if CS.rx <= 60 then
                local c = safe(function() return comp:get() end, nil)
                local m = safe(function() return mesh:get() end, nil)
                local cn = dnValid(c) and safe(function() return c:GetFName():ToString() end, "?") or "nil"
                local mn = dnValid(m) and safe(function() return m:GetFName():ToString() end, "?") or "NONE"
                -- what the component holds after the call ran
                local now = dnValid(c) and safe(function() local a = c:GetSkeletalMeshAsset(); return dnValid(a) and a:GetFName():ToString() or "none" end, "?") or "?"
                log(("CS rx: %s <- %s (now %s)"):format(cn, mn, now))
            end
        end)
    end)
    log("CS: client watching MC_AttachClothing")
end
CS.dumpSlots = function(tag)
    CS.names = CS.names or CS_SLOTS
    for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
        if dnValid(p) then
            local parts = {}
            for _, n in ipairs(CS.names or {}) do
                local c = safe(function() return p[n] end, nil)
                local m = dnValid(c) and safe(function() return c:GetSkeletalMeshAsset() end, nil)
                local vis = dnValid(c) and safe(function() return c:IsVisible() end, "?")
                parts[#parts + 1] = n .. "=" .. (dnValid(m) and safe(function() return m:GetFName():ToString() end, "?") or "none") .. (vis == false and "(hidden)" or "")
            end
            log(("CS slots %s %X role=%s: %s"):format(tag, safe(function() return p:GetAddress() end, 0),
                tostring(safe(function() return p:GetLocalRole() end, "?")), table.concat(parts, " ")))
        end
    end
end

-- What's hanging off each player (equipped cap, backpack, weapons are actors
-- the game SetOwner()s to the character, so they show up in Children).
CS.gearCensus = function(tag)
    for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
        if dnValid(p) then
            local items = {}
            pcall(function()
                p.Children:ForEach(function(_, e)
                    local a = e:get()
                    if dnValid(a) then
                        local par = safe(function() return a:GetAttachParentActor() end, nil)
                        items[#items + 1] = ("%s[rep=%s hidden=%s attached=%s]"):format(className(a),
                            tostring(safe(function() return a.bReplicates end, "?")),
                            tostring(safe(function() return a.bHidden end, "?")),
                            tostring(dnValid(par)))
                    end
                end)
            end)
            -- transforms of the attached items, to compare host vs joiner
            pcall(function()
                p.Children:ForEach(function(_, e)
                    local a = e:get()
                    if dnValid(a) and className(a):find("Pickup") and dnValid(safe(function() return a:GetAttachParentActor() end, nil)) then
                        local function tr(c)
                            local l = safe(function() return c.RelativeLocation end, nil)
                            local r = safe(function() return c.RelativeRotation end, nil)
                            return ("loc(%.0f,%.0f,%.0f) rot(%.0f,%.0f,%.0f)"):format(l and l.X or 0, l and l.Y or 0, l and l.Z or 0,
                                r and r.Pitch or 0, r and r.Yaw or 0, r and r.Roll or 0)
                        end
                        local root = safe(function() return a.RootComponent end, nil)
                        local parts = { "root " .. (dnValid(root) and (safe(function() return root:GetFName():ToString() end, "?") .. " " .. tr(root) .. " socket=" .. tostring(safe(function() return root:GetAttachSocketName():ToString() end, "?"))) or "?") }
                        pcall(function()
                            root.AttachChildren:ForEach(function(_, ce)
                                local c = ce:get()
                                if dnValid(c) then parts[#parts + 1] = safe(function() return c:GetFName():ToString() end, "?") .. " " .. tr(c) end
                            end)
                        end)
                        log(("GEARX %s %s: %s"):format(tag, className(a), table.concat(parts, " | ")))
                    end
                end)
            end)
            log(("GEAR %s %X role=%s: %s"):format(tag, safe(function() return p:GetAddress() end, 0),
                tostring(safe(function() return p:GetLocalRole() end, "?")),
                #items > 0 and table.concat(items, ", ") or "nothing"))
        end
    end
end
-- widgets on screen (hunting the "PRESS ANY KEY" that never goes away)
CS.widgetCensus = function(tag)
    local names = {}
    for _, w in ipairs(safe(function() return FindAllOf("UserWidget") end, nil) or {}) do
        if dnValid(w) and safe(function() return w:IsInViewport() end, false) then
            names[#names + 1] = className(w) .. (safe(function() return w:IsVisible() end, true) and "" or "(hidden)")
        end
    end
    log(("WIDGETS %s: %s"):format(tag, #names > 0 and table.concat(names, ", ") or "none"))
end
-- The main menu's "PRESS ANY KEY" (PressAnyKeyWidget_C) stays up after a
-- joiner loads in (they never press a key on that screen) and after the
-- auto-Continue on a play-test host.
CS.clearPressAnyKey = function()
    local n = 0
    for _, w in ipairs(safe(function() return FindAllOf("PressAnyKeyWidget_C") end, nil) or {}) do
        if dnValid(w) and safe(function() return w:IsInViewport() end, false) then
            if pcall(function() w:RemoveFromParent() end) then n = n + 1 end
        end
    end
    if n > 0 then log("UI: removed " .. n .. " PRESS ANY KEY widget(s)") end
end
RegisterConsoleCommandHandler("sdmp_widgets", function()
    ExecuteInGameThread(function() pcall(CS.widgetCensus, "console") end)
    return true
end)
-- Sky / weather state (hunting time-of-day sync: host at night, joiner by day)
CS.skyCensus = function(tag)
    for _, cn in ipairs({ "Ultra_Dynamic_Sky_C", "Ultra_Dynamic_Weather_C" }) do
        for _, a in ipairs(safe(function() return FindAllOf(cn) end, nil) or {}) do
            if dnValid(a) then
                local vals = {}
                local cls = safe(function() return a:GetClass() end, nil)
                pcall(function()
                    cls:ForEachProperty(function(prop)
                        local n = safe(function() return prop:GetFName():ToString() end, "")
                        local ln = n:lower()
                        if ln:find("time") or ln:find("rep") or ln:find("network") or ln:find("multiplayer")
                           or ln:find("server") or ln:find("authority") or ln:find("day") or ln:find("simulat")
                           or ln:find("weather") or ln:find("speed") or ln:find("cycle") then
                            local v = safe(function() return a[n] end, nil)
                            if type(v) == "number" then vals[#vals + 1] = ("%s=%.3f"):format(n, v)
                            elseif type(v) == "boolean" then vals[#vals + 1] = n .. "=" .. tostring(v)
                            elseif type(v) == "userdata" and dnValid(v) then vals[#vals + 1] = n .. "=" .. className(v) end
                        end
                    end)
                end)
                table.sort(vals)
                log(("SKY %s %s rep=%s role=%s: %s"):format(tag, cn, tostring(safe(function() return a.bReplicates end, "?")),
                    tostring(safe(function() return a:GetLocalRole() end, "?")), table.concat(vals, " ")))
            end
        end
    end
end
-- Safer probe: only plain float / double / bool / int properties, checked by
-- property type BEFORE reading (reading structs blindly crashed a joiner).
CS.weatherCensus = function(tag)
    local okTypes = { FloatProperty = true, DoubleProperty = true, BoolProperty = true, IntProperty = true }
    for _, a in ipairs(safe(function() return FindAllOf("Ultra_Dynamic_Weather_C") end, nil) or {}) do
        if dnValid(a) then
            local vals = {}
            local cls = safe(function() return a:GetClass() end, nil)
            pcall(function()
                cls:ForEachProperty(function(prop)
                    local pt = safe(function() return prop:GetClass():GetFName():ToString() end, "")
                    if okTypes[pt] then
                        local n = safe(function() return prop:GetFName():ToString() end, nil)
                        if n then
                            local v = safe(function() return a[n] end, nil)
                            if type(v) == "number" then
                                if v ~= 0 then vals[#vals + 1] = ("%s=%.3f"):format(n, v) end
                            elseif type(v) == "boolean" then
                                if v then vals[#vals + 1] = n end
                            end
                        end
                    end
                end)
            end)
            table.sort(vals)
            log(("WEATHER %s role=%s: %s"):format(tag, tostring(safe(function() return a:GetLocalRole() end, "?")), table.concat(vals, " | ")))
        end
    end
end
-- The joiner keeps the main menu's sky/weather actors alive (MainMenu level,
-- parked at 9999,9999,9999 and set to a storm). Anything that looks up the sky
-- or weather has to skip those.
local function inPlayWorld(a)
    local fn = safe(function() return a:GetFullName() end, "") or ""
    return not fn:find("/MainMenu", 1, true)
end
CS.inPlayWorld = inPlayWorld
local function playWeather()
    for _, a in ipairs(safe(function() return FindAllOf("Ultra_Dynamic_Weather_C") end, nil) or {}) do
        if dnValid(a) and inPlayWorld(a) then return a end
    end
    return nil
end
CS.playWeather = playWeather
-- Probe: drive a real weather change on the host (UDW's own Change Weather
-- with a stormy preset) and see whether the joiner's sky follows.
CS.wxForce = function()
    local w = playWeather()
    if not w then log("WXT host: no weather actor"); return end
    local names = {}
    pcall(function()
        w:GetClass():ForEachFunction(function(fn)
            local n = safe(function() return fn:GetFName():ToString() end, "")
            if n:find("Change") or n:find("Set ") or n:find("Rep") then names[#names + 1] = n end
        end)
    end)
    log("WXT fns: " .. table.concat(names, ", "))
    local presets, pick = {}, nil
    for _, o in ipairs(safe(function() return FindAllOf("UDS_Weather_Settings_C") end, nil) or {}) do
        local n = safe(function() return o:GetFName():ToString() end, "?")
        presets[#presets + 1] = n
        if n == "Rain_Thunderstorm" then pick = o end
    end
    if not pick then
        for _, o in ipairs(safe(function() return FindAllOf("UDS_Weather_Settings_C") end, nil) or {}) do
            local n = safe(function() return o:GetFName():ToString() end, "?")
            if n:find("Rain") then pick = o; break end
        end
    end
    log("WXT presets: " .. table.concat(presets, ", "))
    if not pick then log("WXT host: no stormy preset loaded"); return end
    local ok, err = pcall(function() w["Change Weather"](w, pick, 4.0) end)
    log(("WXT host: Change Weather(%s) -> %s %s"):format(safe(function() return pick:GetFName():ToString() end, "?"), tostring(ok), tostring(err or "")))
end
-- Which weather actor does each sky listen to? (ObjectProperty reads only.)
CS.skyLink = function(tag)
    for _, sky in ipairs(safe(function() return FindAllOf("Ultra_Dynamic_Sky_C") end, nil) or {}) do
        if dnValid(sky) then
            local links = {}
            pcall(function()
                sky:GetClass():ForEachProperty(function(prop)
                    local pt = safe(function() return prop:GetClass():GetFName():ToString() end, "")
                    if pt == "ObjectProperty" then
                        local n = safe(function() return prop:GetFName():ToString() end, "")
                        local o = safe(function() return sky[n] end, nil)
                        if dnValid(o) and className(o):find("Weather") then
                            local fn = safe(function() return o:GetFullName() end, "?")
                            links[#links + 1] = n .. "->" .. (fn:find("/MainMenu", 1, true) and "MAINMENU" or "play") .. ":" .. className(o)
                        end
                    end
                end)
            end)
            local sfn = safe(function() return sky:GetFullName() end, "?")
            log(("SKYLINK %s sky(%s): %s"):format(tag, sfn:find("/MainMenu", 1, true) and "MAINMENU" or "play", table.concat(links, ", ")))
        end
    end
end
-- Compact: which weather actors exist, where they came from, key values only.
CS.weatherBrief = function(tag)
    local keys = { "Cloud Coverage", "Rain", "Snow", "Fog", "Dust", "Wind Intensity", "Thunder/Lightning", "Material Wetness" }
    for _, a in ipairs(safe(function() return FindAllOf("Ultra_Dynamic_Weather_C") end, nil) or {}) do
        if dnValid(a) then
            local parts = {}
            for _, k in ipairs(keys) do
                local v = safe(function() return a[k] end, nil)
                if type(v) == "number" then parts[#parts + 1] = ("%s=%.2f"):format(k, v) end
            end
            local l = safe(function() return a:K2_GetActorLocation() end, nil)
            local owner = safe(function() return a:GetOwner() end, nil)
            log(("WX %s %s cls=%s role=%s rep=%s owner=%s at %s full=%s: %s"):format(tag,
                safe(function() return a:GetFName():ToString() end, "?"), className(a),
                tostring(safe(function() return a:GetLocalRole() end, "?")), tostring(safe(function() return a.bReplicates end, "?")),
                dnValid(owner) and className(owner) or "none",
                l and ("%.0f,%.0f,%.0f"):format(l.X, l.Y, l.Z) or "?",
                safe(function() return a:GetFullName() end, "?"):sub(1, 140),
                table.concat(parts, " ")))
        end
    end
end
-- host console: roll a thunderstorm to check the joiner follows
RegisterConsoleCommandHandler("sdmp_storm", function()
    ExecuteInGameThread(function() pcall(CS.wxForce) end)
    return true
end)
RegisterConsoleCommandHandler("sdmp_weather", function()
    ExecuteInGameThread(function() pcall(CS.weatherCensus, "console") end)
    return true
end)
RegisterConsoleCommandHandler("sdmp_sky", function()
    ExecuteInGameThread(function() pcall(CS.skyCensus, "console") end)
    return true
end)
RegisterConsoleCommandHandler("sdmp_gear", function()
    ExecuteInGameThread(function() pcall(CS.gearCensus, "console") end)
    return true
end)

RegisterConsoleCommandHandler("sdmp_clothes", function()
    ExecuteInGameThread(function() pcall(clothingResend, "console") end)
    return true
end)

-- The main menu's "PRESS ANY KEY" prompt survives into the game after a
-- listen travel / join. Once we have a player character, take it down.
-- Joiners also load the MainMenu level script (MainMenu_C), and it stays live
-- all game: a key pressed on its prompt (while the joiner waits for the host
-- to hand over a body, 8 s or more) runs its CreateMenu, which puts the main
-- menu (Continue, Load...) back up with the mouse cursor on. Every press adds
-- another copy. Nexus bug on 0.1.9: joiner stuck behind that menu, can't
-- move. On a joiner, take every copy down and give input back to the game.
-- Joiner: the sky looks for its weather actor once, when it starts. A joiner's
-- sky starts before the host's weather has arrived, finds none, and stays clear
-- in every storm. Connect the two and run the sky's own weather startup.
CS.joinWeather = function()
    local w = playWeather()
    if not w then return end
    for _, sky in ipairs(safe(function() return FindAllOf("Ultra_Dynamic_Sky_C") end, nil) or {}) do
        if dnValid(sky) and inPlayWorld(sky) and not dnValid(safe(function() return sky["Ultra Dynamic Weather"] end, nil)) then
            local ok, e = pcall(function()
                sky["Ultra Dynamic Weather"] = w
                sky["Start Up UDW If it Exists"](sky)
            end)
            log("SKY: connected the joiner's sky to the host's weather -> " .. tostring(ok) .. (ok and "" or " " .. tostring(e)))
        end
    end
end
local PAK = { t = 0, n = 0, m = 0 }
local function pressAnyKeySweep()
    PAK.t = PAK.t + 1
    if CS.leaving then return end   -- this menu is meant to be there
    local pc = dnLocalPC()
    local me = pc and safe(function() return pc.Pawn end, nil)
    if not (dnValid(me) and className(me) == "BP_PlayerCharacter_C") then return end
    local joiner = not dnIsHost() and (ROLE[safe(function() return me.Role end, -1)] or "") == "AutonomousProxy"
    if not joiner and PAK.t % 8 ~= 0 then return end   -- host: every 2s; joiner: every tick
    -- (one search each time: this one and the main menu's further down take turns)
    for _, w in ipairs(PAK.t % 2 == 0 and safe(function() return FindAllOf("PressAnyKeyWidget_C") end, nil) or {}) do
        if dnValid(w) and safe(function() return w:IsInViewport() end, false) then
            local ok = pcall(function() w:RemoveFromParent() end)
            PAK.n = PAK.n + 1
            if PAK.n <= 3 then log("UI: removed leftover PRESS ANY KEY prompt -> " .. tostring(ok)) end
        end
    end
    if not joiner then return end
    -- The host's game unloads the MainMenu level when it starts playing; a
    -- joiner's never did. Its sky (stuck at 9:00) kept lighting the world, so
    -- the joiner had daylight at night, and drew two skies. Unload it too.
    if PAK.t % 8 == 0 then
        pcall(CS.joinWeather)
        for _, lv in ipairs(safe(function() return FindAllOf("LevelStreamingDynamic") end, nil) or {}) do
            if dnValid(lv) and safe(function() return lv.bShouldBeLoaded end, false)
               and safe(function() return lv:GetWorldAssetPackageFName():ToString() end, ""):find("/Levels/MainMenu$") then
                local ok = pcall(function() lv:SetShouldBeVisible(false); lv:SetShouldBeLoaded(false) end)
                log("UI: unloaded the main menu's level (its daylight stayed on) -> " .. tostring(ok))
            end
        end
    end
    local gone = 0
    for _, w in ipairs(PAK.t % 2 == 1 and safe(function() return FindAllOf("MenuWidget_C") end, nil) or {}) do
        if dnValid(w) and safe(function() return w:IsInViewport() end, false) then
            if pcall(function() w:RemoveFromParent() end) then gone = gone + 1 end
        end
    end
    if gone > 0 then
        PAK.m = PAK.m + gone
        if PAK.m <= 10 then log("UI: joiner had the main menu up again (" .. gone .. ") - removed it, input back to the game") end
        pcall(fixInput2)
    end
end
CS.PAK = PAK

-- Joiner side: gear worn by OTHER players arrives as fresh copies of pickup
-- actors, which start out like a dropped item (physics/collision on). That
-- twists them off their attach point (the bat sticking out sideways) and
-- would let you "pick up" someone's equipped cap. Make them pure visuals.
local GV = { done = {}, t = 0, n = 0 }
local function gearVisualsSweep()
    GV.t = GV.t + 1
    if GV.t % 8 ~= 0 then return end
    for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
        if dnValid(p) and safe(function() return p:IsLocallyControlled() end, true) == false then
            local list = {}
            pcall(function() p.Children:ForEach(function(_, e) list[#list + 1] = e:get() end) end)
            for _, a in ipairs(list) do
                if dnValid(a) and className(a):find("Pickup") then
                    local k = safe(function() return a:GetAddress() .. ":" .. a:GetFName():ToString() end, "")
                    if not GV.done[k] then
                        GV.done[k] = true
                        local root = safe(function() return a.RootComponent end, nil)
                        if dnValid(root) then pcall(function() root:SetSimulatePhysics(false) end) end
                        pcall(function() a:SetActorEnableCollision(false) end)
                        -- the attach offset never replicates (socket does, offset
                        -- doesn't), so apply it ourselves the way the game does on
                        -- equip: the item's data asset holds EquippedTransform
                        local how = "no data"
                        pcall(function()
                            GV.pcCls = GV.pcCls or StaticFindObject("/Game/JigSInventory/Jigsaw/Pickup/BP_JigPickupComponent.BP_JigPickupComponent_C")
                            local comp = dnValid(GV.pcCls) and a:GetComponentByClass(GV.pcCls) or nil
                            local da = dnValid(comp) and safe(function() return comp.ItemDataAsset end, nil) or nil
                            if not dnValid(da) and dnValid(comp) then da = safe(function() return comp.CurrentInfo.ItemInfo end, nil) end
                            if dnValid(da) then
                                local xf = da.EquippedTransform
                                local ok = pcall(function() a:K2_SetActorRelativeTransform(xf, false, {}, false) end)
                                how = safe(function() return da:GetFName():ToString() end, "?") .. " -> " .. tostring(ok)
                            elseif dnValid(comp) then
                                how = "component but no data asset"
                            else
                                how = "no pickup component"
                            end
                        end)
                        GV.n = GV.n + 1
                        if GV.n <= 10 then
                            local r = safe(function() return root:GetRelativeRotation() end, nil) or safe(function() return root.RelativeRotation end, nil)
                            local r2 = safe(function() return root.RelativeRotation end, nil)
                            log(("GEAR: %s on another player made visual-only, offset from %s (rel rot now %s)"):format(className(a), how,
                                r2 and ("%.0f,%.0f,%.0f"):format(r2.Pitch, r2.Yaw, r2.Roll) or "?"))
                        end
                    end
                end
            end
        end
    end
end

-- Joiner side of dying. The game shows a Respawn screen whose buttons run the
-- single-player respawn on the host (takes the host's body, wipes its stats),
-- so joiners never get to click it: take it down, say what's happening, and
-- when the host hands us a fresh body, set input and HUD up again.
local RS = { pawn = nil, msgAt = -99, t = 0 }
-- The old body's HUD and inventory stay on screen. An inventory that was open
-- could never be closed again: Tab only reaches the new body's.
RS.oldUI = function(me)
    if not dnValid(me) then return end
    local jig = safe(function() return me.BP_JigMultiplayer end, nil)
    local keep = { BP_Ingame_C = safe(function() return me.InGameUI end, nil), BP_Inventory_C = dnValid(jig) and safe(function() return jig.InventoryWidgetRef end, nil) or nil }
    local n = 0
    for _, cls in ipairs({ "BP_Ingame_C", "BP_Inventory_C" }) do
        local k = dnValid(keep[cls]) and keep[cls]:GetAddress()
        for _, w in ipairs((k or cls == "BP_Inventory_C") and safe(function() return FindAllOf(cls) end, nil) or {}) do
            if dnValid(w) and w:GetAddress() ~= k and safe(function() return w:IsInViewport() end, false) and pcall(function() w:RemoveFromParent() end) then n = n + 1 end
        end
    end
    local sc = zaHas(me, "ScopesUI") and safe(function() return me.ScopesUI end, nil)
    for _, w in ipairs(dnValid(sc) and safe(function() return FindAllOf("ScopesUI_C") end, nil) or {}) do
        if dnValid(w) and w:GetAddress() ~= sc:GetAddress() and safe(function() return w:IsInViewport() end, false) then pcall(function() w:RemoveFromParent() end) end
    end
    if n > 0 then log("RS: took the old body's HUD off the screen (" .. n .. ")") end
end
-- Taking a body back makes a second HUD, and the first one stays on top of it
-- with the old numbers: the host seemed to take no damage and never got hungry,
-- and the hotbar was a blur of two (Mekutama, after a joiner's Suicide).
DN.oneHud = function(me)
    for _, t in ipairs({ 300, 2000, 6000 }) do gameDelay(t, function() if dnValid(me) then pcall(RS.oldUI, me) end end) end
end
local function joinerRespawnSweep()
    RS.t = RS.t + 0.25
    for _, cls in ipairs({ RS.t % 0.5 == 0 and "RespawnScreen_C" or "ScreenPermadeath_C" }) do   -- in turns
        for _, w in ipairs(safe(function() return FindAllOf(cls) end, nil) or {}) do
            if dnValid(w) and safe(function() return w:IsInViewport() end, false) then
                pcall(function() w:RemoveFromParent() end)
                log("RS: hid the " .. cls .. " (the host respawns joiners)")
            end
        end
    end
    local pc = dnLocalPC()
    local me = pc and safe(function() return pc.Pawn end, nil)
    if not dnValid(me) or className(me) ~= "BP_PlayerCharacter_C" then return end
    local addr = safe(function() return me:GetAddress() end, nil)
    local dead = safe(function() return me["PlayerDead?"] end, false) == true
    if dead and RS.t - RS.msgAt >= 5 then
        RS.msgAt = RS.t
        dnNotify("You died - respawning next to your partner shortly", me)
    end
    if RS.pawn and addr and addr ~= RS.pawn and not dead then
        log("RS: respawned into a new body - fixing input and HUD")
        RS.n = (RS.n or 0) + 1
        pcall(function() pc.bShowMouseCursor = false end)
        pcall(fixInput2)
        pcall(buildUI)
        for _, t in ipairs({ 200, 1500, 5000 }) do gameDelay(t, function() if dnValid(me) then pcall(RS.oldUI, me) end end) end
        gameDelay(1500, function() pcall(dnNotify, "You're back - next to your partner", me) end)
        -- the new HUD says level 1 until the next level-up: show the real one
        gameDelay(3000, function()
            local lc = dnValid(pc) and safe(function() return pc.LevellingComponent end, nil)
            if not dnValid(lc) then return end
            pcall(function() lc.BufferXP = lc.CurrentXP; lc:LoadComponent() end)
            log(("RS: level on the HUD again: %s, %s XP"):format(tostring(lc.CurrentLevel), tostring(lc.CurrentXP)))
        end)
    end
    if addr then RS.pawn = addr end
    -- a joiner without any HUD at all (reported once, cause unknown): make one
    if RS.t % 1 == 0 and not dead then
        local up = false
        for _, w in ipairs(safe(function() return FindAllOf("BP_Ingame_C") end, nil) or {}) do
            if dnValid(w) and safe(function() return w:IsInViewport() end, false) then up = true; break end
        end
        RS.noHud = up and 0 or (RS.noHud or 0) + 1
        if RS.noHud >= 8 and (RS.hudMade or 0) < 5 then
            RS.noHud, RS.hudMade = 0, (RS.hudMade or 0) + 1
            log("RS: no HUD on the screen for 8 s - making it again")
            local w = safe(function() return me.InGameUI end, nil)
            if dnValid(w) then pcall(function() w:AddToViewport(0); w:SetVisibility(4) end) end   -- made, but not on the screen
            pcall(buildUI)
        end
    end
end

-- Time of day. Each machine runs its own Ultra Dynamic Sky; the plugin's own
-- replication never reaches joiners (the joiner's sky is a local copy, its
-- "Replicated Time of Day" sits at the default 900), so the host was at night
-- while the joiner had daylight. The host publishes its clock through its
-- PlayerState.Score (always relevant, already our downed channel): 10000 +
-- time of day (0-2400) while it isn't down. Joiners set their sky to it.
local TOD = { t = 0, last = nil, logged = 0 }
local function todSky()
    for _, a in ipairs(safe(function() return FindAllOf("Ultra_Dynamic_Sky_C") end, nil) or {}) do
        if dnValid(a) and CS.inPlayWorld(a) then return a end
    end
    return nil
end
local function todHostTick()
    TOD.t = TOD.t + 1
    if TOD.t % 4 ~= 0 then return end   -- once a second
    if not dnCoop() then return end
    local pc = dnLocalPC()
    local me = pc and safe(function() return pc.Pawn end, nil)
    if not dnValid(me) or DN.isDown(me) then return end
    local sky = todSky()
    local tod = sky and safe(function() return sky["Time of Day"] end, nil)
    if type(tod) == "number" then dnPublish(me, 10000 + math.floor(tod * 10 + 0.5) / 10) end
end
local function todClientTick()
    TOD.t = TOD.t + 1
    if TOD.t % 4 ~= 0 then return end
    local tod
    for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
        local ps = dnValid(p) and safe(function() return p.PlayerState end, nil)
        local sc = dnValid(ps) and safe(function() return ps.Score end, 0) or 0
        if sc >= 10000 then tod = sc - 10000; break end
    end
    if not tod then return end
    local sky = todSky()
    if not sky then return end
    local mine = safe(function() return sky["Time of Day"] end, nil)
    if type(mine) ~= "number" then return end
    local diff = math.abs(mine - tod)
    if diff > 2400 - diff then diff = 2400 - diff end   -- wrap at midnight
    if diff > 5 then
        pcall(function() sky["Time of Day"] = tod end)
        TOD.logged = TOD.logged + 1
        if TOD.logged <= 3 or diff > 100 then
            log(("TOD: sky %.0f -> host's %.0f"):format(mine, tod))
        end
    end
end

-- every machine: look after its own pawn, tell the player what's going on
local function dnLocalTick()
    local pc = dnLocalPC()
    local me = pc and safe(function() return pc.Pawn end, nil)
    if not (me and safe(function() return me:IsValid() end, false)) then return end
    if className(me) ~= "BP_PlayerCharacter_C" then return end
    DN.msgT = DN.msgT + 0.25
    local st, n = dnState(me)
    local cmc = dnCMC(me)
    if st ~= "up" then
        if not DN.me then
            DN.me = { walk = cmc and safe(function() return cmc.MaxWalkSpeed end, nil),
                      crouch = cmc and safe(function() return cmc.MaxWalkSpeedCrouched end, nil),
                      jump = cmc and safe(function() return cmc.JumpZVelocity end, nil) }
            log("DN: local player is down")
            DN.lastMsg = -99
        end
        if cmc then
            pcall(function() cmc.MaxWalkSpeed = 70 end)
            pcall(function() cmc.MaxWalkSpeedCrouched = 70 end)
            pcall(function() cmc.JumpZVelocity = 0 end)
        end
        if not safe(function() return me.bIsCrouched end, false) then pcall(function() me:Crouch(false) end) end
        if DN.msgT - DN.lastMsg >= 4 then
            DN.lastMsg = DN.msgT
            if st == "reviving" then
                dnNotify(("Being revived... %d%%"):format(n), me)
            else
                dnNotify(("You're down! Bleeding out in %ds - your partner can stand or crouch next to you to revive"):format(n), me)
            end
        end
        return
    end
    if DN.me then
        dnRestoreMove(me, DN.me)
        pcall(function() me:UnCrouch(false) end)
        DN.me = nil
        log("DN: local player is back up")
        DN.ungray(me)
        dnNotify("You're back on your feet", me)
    end
    -- partner down?
    if DN.msgT - DN.lastMsg >= 4 then
        for _, o in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
            if safe(function() return o:IsValid() end, false) and o:GetAddress() ~= me:GetAddress() then
                local ost, on = dnState(o)
                if ost == "down" then
                    DN.lastMsg = DN.msgT
                    dnNotify(("Your partner is down! Stay right next to them to revive (%ds)"):format(on), me)
                    break
                elseif ost == "reviving" then
                    DN.lastMsg = DN.msgT
                    dnNotify(("Reviving partner... %d%%"):format(on), me)
                    break
                end
            end
        end
    end
end

-- Lethal hits become downed (host only, co-op only), and players can't hurt
-- each other unless friendly fire is switched on (sdmp_friendlyfire).
-- Weapons go through ApplyPointDamage / ApplyRadialDamage as well as plain
-- ApplyDamage, so all three are watched.
DN.friendlyFire = false
local PK   -- joiners' own skills, further down
local function dnFromPlayer(victim, inst, causer)
    local vk = safe(function() return victim:GetAddress() end, 0)
    local c = inst and safe(function() return inst:get() end, nil)
    if dnValid(c) and className(c):find("PlayerController") then
        local cp = safe(function() return c.Pawn end, nil)
        if dnValid(cp) and cp:GetAddress() ~= vk then return true end
    end
    local a = causer and safe(function() return causer:get() end, nil)
    for _ = 1, 3 do   -- the causer, its owner, its owner's owner (gun -> player)
        if not dnValid(a) then break end
        if className(a) == "BP_PlayerCharacter_C" then return a:GetAddress() ~= vk end
        a = safe(function() return a:GetOwner() end, nil)
    end
    return false
end
local function dnOnDamage(damaged, dmg, inst, causer)
    if not worldSettled() or not dnIsHost() then return end
    local a = safe(function() return damaged:get() end, nil)
    if not (a and safe(function() return a:IsValid() end, false)) then return end
    if className(a) ~= "BP_PlayerCharacter_C" then
        if DN.meleeCopy and select(2, pcall(DN.meleeCopy, causer)) == true then
            pcall(function() dmg:set(0.0) end)   -- the joiner's own game reports its melee hits
            return
        end
        if className(a):find("^BP_Animal") then   -- a deer's XP as well
            pcall(PK.hit, a, inst, causer)
            gameDelay(60, function() if ZA.ok(a) and dnCoop() and zaHas(a, "IsDead?") and a["IsDead?"] == true then pcall(ZA.animalDied, a) end end)
        end
        if className(a):find("Zombie") then
            pcall(PK.hit, a, inst, causer)
            gameDelay(60, function() pcall(ZA.hurt, a) end)
        end
        return
    end
    if safe(function() return a.bCanBeDamaged end, true) == false then return end   -- god mode
    if safe(function() return a["PlayerDead?"] end, false) == true then return end
    local key = safe(function() return a:GetAddress() end, nil)
    if not key or DN.allowKill[key] then return end
    if not dnCoop() then return end
    local d = safe(function() return dmg:get() end, 0) or 0
    if d <= 0 then return end
    if not DN.friendlyFire and dnFromPlayer(a, inst, causer) then
        pcall(function() dmg:set(0.0) end)
        if not DN.ffSaid then DN.ffSaid = true; log("DN: blocked a player-on-player hit (friendly fire is off)") end
        return
    end
    local dd = DN.down[key]
    if dd then
        pcall(function() dmg:set(0.0) end)
        if (dd.rev or 0) == 0 then dd.t = dd.t - 2 end   -- hits don't count while being revived
        return
    end
    if DN.graceP == key and os.clock() < DN.graceT then pcall(function() dmg:set(0.0) end); return end
    local h = dnHealth(a)
    if h and h - d <= 0 then
        if not dnHasReviver(a) then   -- nobody left to revive you: normal death
            if safe(function() return a:IsLocallyControlled() end, true) == false then pcall(DN.guardHostSkills, "joiner killed") end
            return
        end
        pcall(function() dmg:set(0.0) end)
        dnEnter(a)
    end
end
pcall(function()
    RegisterHook("/Script/Engine.GameplayStatics:ApplyDamage", function(ctx, damaged, dmg, inst, causer)
        dnOnDamage(damaged, dmg, inst, causer)
    end)
end)
pcall(function()
    RegisterHook("/Script/Engine.GameplayStatics:ApplyPointDamage", function(ctx, damaged, dmg, dir, hit, inst, causer)
        dnOnDamage(damaged, dmg, inst, causer)
    end)
end)
for _, f in ipairs({ "ApplyRadialDamage", "ApplyRadialDamageWithFalloff" }) do
    pcall(RegisterHook, "/Script/Engine.GameplayStatics:" .. f, function(ctx, ...)
        if not worldSettled() or not dnIsHost() then return end
        local a = { ... }
        local at = f == "ApplyRadialDamage" and 6 or 9   -- where the causer and the shooter are
        pcall(PK.hit, nil, a[at + 1], a[at])
    end)
end
RegisterConsoleCommandHandler("sdmp_friendlyfire", function()
    DN.friendlyFire = not DN.friendlyFire
    log("friendly fire is now " .. (DN.friendlyFire and "ON" or "OFF"))
    ExecuteInGameThread(function()
        local pc = dnLocalPC()
        pcall(dnNotify, "Friendly fire " .. (DN.friendlyFire and "ON" or "OFF"), pc and safe(function() return pc.Pawn end, nil))
    end)
    return true
end)

-- The joiner's walking stutter. BP_PlayerCharacter's capsule (its root, so the
-- character's actual position) has component replication on, so the host sends
-- its RelativeLocation as a plain property as well as through the character
-- movement system. The movement system knows to leave the owning player's own
-- position alone; the plain property doesn't, so every update put the joiner
-- back to where the host last had them (about a third of all steps lost at
-- 60 fps). ReplicatedMovement still carries everyone else's position.
-- The class default covers characters spawned from now on; the sweep covers
-- ones that already exist.
CS.capsuleFix = function()
    if not dnIsHost() then return end
    local cdo = safe(function() return StaticFindObject("/Game/Blueprints/BP_PlayerCharacter.Default__BP_PlayerCharacter_C") end, nil)
    local dc = dnValid(cdo) and safe(function() return cdo.CapsuleComponent end, nil)
    if dnValid(dc) and safe(function() return dc.bReplicates end, false) == true then
        pcall(function() dc.bReplicates = false end)
        log("MOVE: player capsule default replicates -> " .. tostring(safe(function() return dc.bReplicates end, "?")))
    end
    for _, p in ipairs(livePlayers(5)) do
        local c = safe(function() return p.CapsuleComponent end, nil)
        if dnValid(c) and safe(function() return c.bReplicates end, false) == true then
            pcall(function() c:SetIsReplicated(false) end)
            log("MOVE: stopped a player's capsule replicating on its own -> " .. tostring(safe(function() return c.bReplicates end, "?")))
        end
    end
end
gameLoop(1000, function()
    local ok, err = pcall(CS.capsuleFix)
    if not ok then log("MOVE error: " .. tostring(err)) end
end)

-- Everything here runs four times a second, a fifth of it every 50 ms: all in
-- one go it held the host's game up for ~25 ms each time (more on a slow PC), and
-- a car, which moves on the host, stuttered with it for both players.
-- (spawn-function hooks retired: they found Survival_SpawnPlayer, and running
-- code from GI hooks during the Entry hop is a crash risk)
gameLoop(50, function()
    CS.slot = (CS.slot or 0) % 5 + 1
    if not worldSettled() then return end
    local slot, host = CS.slot, dnIsHost()
    local DRm = CS.DR
    if DRm and host then pcall(DRm.hostTick) end   -- one kind of door each time
    if slot == 1 then
        if host then pcall(clothingSync) else pcall(dnGhostSweep); pcall(csClientWatch) end
    elseif slot == 2 then
        if host then
            pcall(CS.QP.hostTick)
            pcall(todHostTick)
            pcall(DN.keepTick)
        else
            pcall(gearVisualsSweep); pcall(joinerRespawnSweep)
        end
    elseif slot == 3 then
        if host then
            local ok, err = pcall(dnHostTick)
            if not ok then log("DN host error: " .. tostring(err)) end
        else
            pcall(todClientTick); pcall(CS.QP.hook); pcall(CS.QP.clientTick)
        end
        pcall(pressAnyKeySweep)
    elseif slot == 4 then
        local PJm = CS.PJ
        if PJm then
            PJm.tk = (PJm.tk or 0) + 1
            if PJm.tk % 4 == 0 then
                if host then pcall(PJm.hostTick) else pcall(PJm.clientTick) end
            end
        end
        if DRm then
            DRm.ht = (DRm.ht or 0) + 1
            -- twice a second: a door opened before its kind was hooked never reached
            -- the host, and that used to take up to 5 s
            if DRm.ht % 2 == 1 then pcall(DRm.hook) end
        end
        local BDm = CS.BD
        if BDm and not BDm.hooked then
            BDm.ht = (BDm.ht or 0) + 1
            if BDm.ht % 20 == 1 then pcall(BDm.hook) end
        end
    else
        local ok, err = pcall(dnLocalTick)
        if not ok and not DN.lErr then DN.lErr = true; log("DN local error: " .. tostring(err)) end
    end
end)
RegisterConsoleCommandHandler("sdmp_down", function()   -- debug: down yourself / everyone on host
    ExecuteInGameThread(function()
        for _, p in ipairs(FindAllOf("BP_PlayerCharacter_C") or {}) do if p:IsValid() then dnEnter(p) end end
    end)
    return true
end)

-- Doors. A lot of the game's doors only run on the machine that pressed E
-- (BP_LockedDoor and friends: a local timeline, nothing sent anywhere), so a
-- door the joiner opens stays shut on the host - and the host's collision
-- keeps rubber-banding the joiner back - and the host's doors never move for
-- the joiner. Two halves:
--   host -> joiner: the host makes doors near a joiner replicate, actor and
--     components, so the door leaf's transform follows the host's.
--   joiner -> host: when a door toggles on the joiner, it's forwarded through
--     the game's own reliable SERVER_ForwardInteract (Jig) and the host runs
--     the same toggle on its copy.
local DR = {
    classes = { "BP_LockedDoor_C", "BP_KeycardDoor_C", "BP_KeycardDoor_Child_C", "BP_KeypadDoor_C",
                "BP_HangarDoor_C", "BP_BarrierGate_C", "BP_ContainerDoors_C", "BP_WarehouseDoors_C",
                "BP_LaboratorySlidingDoor_C", "BP_LaboratorySecureDoors_C", "BP_LaboratoryEntranceDoors_C",
                "Buildable_WoodenDoor_C", "Buildable_WoodenDoor2_C", "Buildable_BarricadedMetalDoor_C",
                "Buildable_BunkerDoor_C", "Buildable_GarageDoor_C", "Buildable_WoodenGate_C",
                "Buildable_WoodenWallDoor_C", "Buildable_WoodenWallDoor2_C",
                "Buildable_GarageDoor2_C", "BP_DoubleBunkerDoor_C", "BP_BunkerGarageDoors_C", "BP_LargeBunkerEntrance_C",
                "BP_LargeBunkerEntrance_Small_C" },
    path = {
        BP_LockedDoor_C = "/Game/Blueprints/Other/Doors/BP_LockedDoor",
        BP_KeycardDoor_C = "/Game/Blueprints/Other/Doors/BP_KeycardDoor",
        BP_KeycardDoor_Child_C = "/Game/Blueprints/Other/Doors/BP_KeycardDoor_Child",
        BP_KeypadDoor_C = "/Game/Blueprints/Other/Doors/Keypad/BP_KeypadDoor",
        BP_HangarDoor_C = "/Game/Blueprints/Other/Doors/BP_HangarDoor",
        BP_BarrierGate_C = "/Game/Blueprints/Other/Doors/BP_BarrierGate",
        BP_ContainerDoors_C = "/Game/Blueprints/Other/Doors/BP_ContainerDoors",
        BP_WarehouseDoors_C = "/Game/Blueprints/Other/Doors/BP_WarehouseDoors",
        BP_LaboratorySlidingDoor_C = "/Game/Blueprints/Laboratory/Blueprints/Doors/BP_LaboratorySlidingDoor",
        BP_LaboratorySecureDoors_C = "/Game/Blueprints/Laboratory/Blueprints/Doors/BP_LaboratorySecureDoors",
        BP_LaboratoryEntranceDoors_C = "/Game/Blueprints/Laboratory/Blueprints/Doors/BP_LaboratoryEntranceDoors",
        Buildable_WoodenDoor_C = "/Game/Blueprints/BuildingSystem/Actors/Doors/Buildable_WoodenDoor",
        Buildable_WoodenDoor2_C = "/Game/Blueprints/BuildingSystem/Actors/Doors/Buildable_WoodenDoor2",
        Buildable_BarricadedMetalDoor_C = "/Game/Blueprints/BuildingSystem/Actors/Doors/Buildable_BarricadedMetalDoor",
        Buildable_BunkerDoor_C = "/Game/Blueprints/BuildingSystem/Actors/Doors/Buildable_BunkerDoor",
        Buildable_GarageDoor_C = "/Game/Blueprints/BuildingSystem/Actors/Doors/Buildable_GarageDoor",
        Buildable_WoodenGate_C = "/Game/Blueprints/BuildingSystem/Actors/Doors/Buildable_WoodenGate",
        Buildable_WoodenWallDoor_C = "/Game/Blueprints/BuildingSystem/Actors/Modular/Wood/Wall/Buildable_WoodenWallDoor",
        Buildable_WoodenWallDoor2_C = "/Game/Blueprints/BuildingSystem/Actors/Modular/Wood/Wall/Buildable_WoodenWallDoor2",
    },
    hookedCls = {},
    -- these already go through the server and multicast (MC_OpenDoor /
    -- MC_OnInteractBuildable); they only need to replicate
    native = { BP_WarehouseDoors_C = true, BP_BarrierGate_C = true, BP_ContainerDoors_C = true,
               BP_HangarDoor_C = true, BP_KeycardDoor_C = true, BP_KeycardDoor_Child_C = true,
               BP_KeypadDoor_C = true,
               Buildable_WoodenDoor_C = true, Buildable_WoodenDoor2_C = true, Buildable_BarricadedMetalDoor_C = true,
               Buildable_BunkerDoor_C = true, Buildable_GarageDoor_C = true, Buildable_WoodenGate_C = true,
               Buildable_WoodenWallDoor_C = true, Buildable_WoodenWallDoor2_C = true,
               Buildable_GarageDoor2_C = true,
               -- opened by a BP_BunkerScanner: the scanner reaches the host, but the
               -- doors themselves never sent anything back to the joiner
               BP_DoubleBunkerDoor_C = true, BP_BunkerGarageDoors_C = true, BP_LargeBunkerEntrance_C = true,
               BP_LargeBunkerEntrance_Small_C = true },
    rep = {}, t = 0, hooked = false, fwd = 0, rx = 0,
    stateFlags = { "Closed?", "IsClosed", "Closed", "IsOpen?", "Open?", "IsOpen", "DoorOpen?" },
}
CS.DR = DR
local function drAll(only)
    local out = {}
    for _, cn in ipairs(only or DR.classes) do
        for _, a in ipairs(safe(function() return FindAllOf(cn) end, nil) or {}) do
            if dnValid(a) and CS.inPlayWorld(a) then out[#out + 1] = a end
        end
    end
    return out
end
DR.all = drAll
-- open/closed as the door itself sees it (nil if we can't tell)
local function drIsOpen(a)
    for _, f in ipairs(DR.stateFlags) do
        local v = safe(function() return a[f] end, nil)
        if type(v) == "boolean" then
            if f:find("Close") then return not v else return v end
        end
    end
    return nil
end
DR.isOpen = drIsOpen
-- not by address alone: the game uses those again for the next door it loads
DR.id = function(a) return a:GetAddress() .. ":" .. a:GetFName():ToString() end
local function drMakeReplicated(a)
    local k = DR.id(a)
    if DR.rep[k] then return end
    pcall(function() a:SetReplicates(true) end)
    pcall(function() a.NetUpdateFrequency = 10.0 end)
    local comps = safe(function() return a:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.SceneComponent")) end, nil) or {}
    local n = 0
    for i = 1, #comps do
        local c = safe(function() return comps[i]:get() end, nil) or comps[i]
        if dnValid(c) then pcall(function() c:SetIsReplicated(true) end); n = n + 1 end
    end
    pcall(function() a:ForceNetUpdate() end)
    DR.rep[k] = true
    DR.nrep = (DR.nrep or 0) + 1
    if DR.nrep <= 5 then log(("DR: %s now replicates (%d components)"):format(className(a), n)) end
end
DR.makeRep = drMakeReplicated
-- host: doors within 120 m of any joiner replicate
local function drHostTick()
    DR.n = (DR.n or 0) + 1
    if DR.n % 4 ~= 0 or not dnCoop() then return end
    DR.t = DR.t + 1
    -- one kind of door every 0.2 s, all of them in ~5 s: all at once was a 0.1 s
    -- hitch, which made a car stutter for both players
    local part = { DR.classes[DR.t % #DR.classes + 1] }
    local remotes = {}
    for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
        if dnValid(p) and not safe(function() return p:IsLocallyControlled() end, true) then
            local l = safe(function() return p:K2_GetActorLocation() end, nil)
            if l then remotes[#remotes + 1] = l end
        end
    end
    if #remotes == 0 then return end
    for _, a in ipairs(drAll(part)) do
        if not DR.rep[DR.id(a)] then
            local l = safe(function() return a:K2_GetActorLocation() end, nil)
            if l then
                for _, r in ipairs(remotes) do
                    if (l.X - r.X)^2 + (l.Y - r.Y)^2 < 12000 * 12000 then drMakeReplicated(a); break end
                end
            end
        end
    end
end
DR.hostTick = drHostTick
local function drTag(open)
    return { TagName = FName(open and "Jig.InteractOptions.Option1" or "Jig.InteractOptions.Option2") }
end
-- joiner: forward a local toggle to the host
local function drForward(a)
    local pc = dnLocalPC()
    local me = pc and safe(function() return pc.Pawn end, nil)
    local jig = dnValid(me) and safe(function() return me.BP_JigMultiplayer end, nil)
    if not dnValid(jig) then log("DR: can't forward, no Jig component"); return false end
    local ok, err = pcall(function() jig:SERVER_ForwardInteract(a, drTag(true), {}) end)
    DR.fwd = DR.fwd + 1
    if DR.fwd <= 10 then log(("DR: asked the host to toggle %s -> %s %s"):format(className(a), tostring(ok), tostring(err or ""))) end
    return ok
end
DR.forward = drForward
local function drHook()
    for _, cn in ipairs(DR.classes) do
        if not DR.native[cn] and not DR.hookedCls[cn] then
            local base = DR.path[cn] .. "." .. cn
            -- only once the class is actually loaded
            local cls = safe(function() return StaticFindObject(base) end, nil)
            if cls and safe(function() return cls:IsValid() end, false) then
                DR.tries = DR.tries or {}
                DR.tries[cn] = (DR.tries[cn] or 0) + 1
                local got, errs = {}, {}
                -- joiner side: a door toggled here -> ask the host to toggle its copy
                -- (each half once: a refused half is tried again, the other isn't doubled)
                DR.half = DR.half or {}
                local ok1, e1 = DR.half[cn .. 1] or pcall(function()
                    RegisterHook(base .. ":Event_Door", function(ctx)
                        if dnIsHost() or DR.applying then return end
                        local a = safe(function() return ctx:get() end, nil)
                        if dnValid(a) then pcall(drForward, a) end
                    end)
                end)
                DR.half[cn .. 1] = ok1
                if ok1 then got[#got + 1] = "Event_Door" else errs[#errs + 1] = tostring(e1) end
                -- host side: a forwarded toggle arrives
                local ok2, e2 = DR.half[cn .. 2] or pcall(function()
                    RegisterHook(base .. ":OnServerExecuteInteract", function(ctx, option, by, payload)
                        if not dnIsHost() then return end
                        local a = safe(function() return ctx:get() end, nil)
                        local who = safe(function() return by:get() end, nil)
                        if not (dnValid(a) and dnValid(who)) then return end
                        if safe(function() return who:IsLocallyControlled() end, true) then return end
                        DR.rx = DR.rx + 1
                        if DR.rx <= 10 then log(("DR: host got a toggle for %s from a joiner (host had open=%s)"):format(className(a), tostring(drIsOpen(a)))) end
                        drMakeReplicated(a)
                        DR.toggle(a, who)
                        -- once both animations are done, push the host's pose again so a
                        -- joiner whose copy went the other way snaps to the truth
                        gameDelay(2500, function() pcall(DR.nudge, a) end)
                    end)
                end)
                DR.half[cn .. 2] = ok2
                if ok2 then got[#got + 1] = "OnServerExecuteInteract" else errs[#errs + 1] = tostring(e2) end
                if #got == 2 or DR.tries[cn] >= 60 then DR.hookedCls[cn] = true end
                if #got == 2 or DR.tries[cn] == 1 or DR.tries[cn] >= 60 then
                    log(("DR: hooked %s: %s%s"):format(cn, #got > 0 and table.concat(got, ", ") or "nothing",
                        #errs > 0 and (" (err: " .. errs[1]:sub(1, 120) .. ")") or ""))
                end
            end
        end
    end
end
DR.hook = drHook
-- run a door's own open/close (some take the interacting pawn, some nothing)
-- wiggle every replicated part by a hair and back, so the host's current
-- pose is sent again even though it hasn't really changed
DR.nudge = function(a)
    if not dnValid(a) then return end   -- called 2.5 s later: the world can be gone
    local comps = safe(function() return a:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.SceneComponent")) end, nil) or {}
    local saved = {}
    for i = 1, #comps do
        local c = safe(function() return comps[i]:get() end, nil) or comps[i]
        local r = dnValid(c) and safe(function() return c.RelativeRotation end, nil)
        if r then
            saved[#saved + 1] = { c = c, r = { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll } }
            pcall(function() c:K2_SetRelativeRotation({ Pitch = r.Pitch, Yaw = r.Yaw + 0.05, Roll = r.Roll }, false, {}, false) end)
        end
    end
    pcall(function() a:ForceNetUpdate() end)
    gameDelay(400, function()
        for _, s2 in ipairs(saved) do
            if dnValid(s2.c) then pcall(function() s2.c:K2_SetRelativeRotation(s2.r, false, {}, false) end) end
        end
        if dnValid(a) then pcall(function() a:ForceNetUpdate() end) end
    end)
end
DR.toggle = function(a, who)
    DR.applying = true
    local ok = pcall(function() a:Event_Door(who) end)
    if not ok then ok = pcall(function() a:Event_Door() end) end
    DR.applying = false
    return ok
end
-- a short fingerprint of where a door's parts are (to see it move)
DR.pose = function(a)
    local comps = safe(function() return a:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.StaticMeshComponent")) end, nil) or {}
    local parts = {}
    for i = 1, math.min(#comps, 3) do
        local c = safe(function() return comps[i]:get() end, nil) or comps[i]
        if dnValid(c) then
            local r = safe(function() return c.RelativeRotation end, nil)
            local l = safe(function() return c.RelativeLocation end, nil)
            parts[#parts + 1] = ("%s yaw=%.0f x=%.0f y=%.0f z=%.0f"):format(safe(function() return c:GetFName():ToString() end, "?"),
                r and r.Yaw or 0, l and l.X or 0, l and l.Y or 0, l and l.Z or 0)
        end
    end
    return table.concat(parts, " | ")
end
DR.nearest = function(loc, wantEvent, only)
    local best, bd = nil, 1e18
    for _, a in ipairs(drAll()) do
        local cn = className(a)
        if (not wantEvent or not DR.native[cn]) and (not only or cn == only) then
            local l = safe(function() return a:K2_GetActorLocation() end, nil)
            if l and loc then
                local d = (l.X - loc.X)^2 + (l.Y - loc.Y)^2 + (l.Z - loc.Z)^2
                if d < bd then best, bd = a, d end
            end
        end
    end
    return best, best and math.sqrt(bd) or -1
end

-- Probe helpers for the joiner-save work: function signatures and struct
-- layouts, read from the reflection data at runtime.
-- Building. The game's building only works for whoever has authority:
--   joiner picks a build -> BuildingComponent.Event_LaunchBuildMode(DA, Replacing?, ReplacingActor)
--   runs on the joiner only (it's a client RPC), so the host's copy of the
--   joiner's component never learns WHAT is being built.
--   joiner clicks -> Svr_SpawnBuild(transform) -> host's SpawnBuild spawns
--   DARef.BuildActorClass = nothing, and the "move a build" path spawns a new
--   one instead of moving the old one.
--   SpawnBuild also only takes the item from the builder when the builder is
--   locally controlled, so a joiner build would be free.
-- Fix: the joiner tells the host what it's building through its Jig
-- SERVER_ForwardInteract (reliable, has a string payload), the host fills in
-- the joiner's component, and after a joiner's build the host takes the item.
local BD = { tag = "SDMP_BUILD", hooked = false, tries = 0, sent = 0, rx = 0, built = 0, pending = {} }
CS.BD = BD
local BD_COMP = "/Game/Blueprints/Components/BuildingComponent.BuildingComponent_C:"
local BD_JIG = "/Game/JigSInventory/Jigsaw/Components/BP_JigComponent.BP_JigComponent_C:"
local function bdPath(o)
    local fn = safe(function() return o:GetFullName() end, "") or ""
    return fn:match("^%S+%s+(.+)$") or fn
end
-- Guid fields are unsigned on the engine side: a negative value we sent can
-- come back as a large positive one, so read every field as signed 32-bit
-- (hashes and negative map coordinates both depend on it)
local function bdS32(v)
    v = math.tointeger(tonumber(v) or 0) or math.floor(tonumber(v) or 0)
    v = v & 0xFFFFFFFF
    if v >= 0x80000000 then v = v - 0x100000000 end
    return v
end
local function bdGuid(g)
    return { A = bdS32(safe(function() return g.A end, 0)), B = bdS32(safe(function() return g.B end, 0)),
             C = bdS32(safe(function() return g.C end, 0)), D = bdS32(safe(function() return g.D end, 0)) }
end
local function bdArr(arr)
    local out = {}
    pcall(function() arr:ForEach(function(_, e)
        local v = e:get()
        if type(v) ~= "string" and type(v) ~= "number" then v = safe(function() return v:ToString() end, v) end
        out[#out + 1] = v
    end) end)
    return out
end
-- The payload's string/number arrays arrive EMPTY when filled from Lua (UE4SS
-- doesn't fill TArrays inside a struct param), but its UID (a Guid, 4 ints)
-- gets through. So the message rides in the Guid:
--   A = "SDMB" (new build) / "SDMM" (moving a build), B = hash of the data
--   asset's path, C/D = X/Y of the build being moved.
-- A new build then sends a second forward whose Guid is the item's BuildUID.
-- Reliable RPCs arrive in order, so the host pairs them up.
BD.NEW, BD.MOVE = 0x53444D42, 0x53444D4D
local function bdHash(str)
    local h = 2166136261
    for i = 1, #str do
        h = h ~ str:byte(i)
        h = (h * 16777619) & 0xFFFFFFFF
    end
    if h >= 0x80000000 then h = h - 0x100000000 end
    return h
end
local function bdI32(n)
    n = math.floor(n + 0.5)
    if n > 2147483647 then n = 2147483647 elseif n < -2147483648 then n = -2147483648 end
    return n
end
local function bdForward(me, jig, guid)
    local pc = safe(function() return me.Controller end, nil)
    if not dnValid(pc) then pc = dnLocalPC() end
    -- the actor slot gets our controller: not an interactable, so the forward
    -- does nothing on the host except reach our hook
    return pcall(function()
        jig:SERVER_ForwardInteract(pc, { TagName = FName("Jig.InteractOptions.Option1") }, { UID_2_F97C1DB340A240E45E87AFB50172E1CA = guid })
    end)
end
-- joiner: build mode started -> tell the host
BD.send = function(comp)
    local da = safe(function() return comp.DARef end, nil)
    if not dnValid(da) then return end
    local me = safe(function() return comp:GetOwner() end, nil)
    local jig = dnValid(me) and safe(function() return me.BP_JigMultiplayer end, nil)
    if not dnValid(jig) then return end
    local rep = safe(function() return comp["ReplacingObject?"] end, false) == true
    local ra = rep and safe(function() return comp.ReplacingActor end, nil) or nil
    local rl = dnValid(ra) and safe(function() return ra:K2_GetActorLocation() end, nil) or { X = 0, Y = 0 }
    local ok, err = bdForward(me, jig, { A = rep and BD.MOVE or BD.NEW, B = bdHash(bdPath(da)), C = bdI32(rl.X), D = bdI32(rl.Y) })
    if not rep then
        -- Place in the inventory's right-click menu leaves BuildUID empty, so the
        -- host had no item to take and the joiner kept it. Look the item up here.
        local id = bdGuid(safe(function() return comp.BuildUID end, nil) or {})
        if id.A == 0 and id.B == 0 and id.C == 0 and id.D == 0 then
            local _, list = BD.OWN.find(da:GetAddress())
            if list[1] then id = list[1].id else log("BD: no item found in my inventory for this build") end
        end
        bdForward(me, jig, id)
    end
    BD.sent = BD.sent + 1
    log(("BD: told the host I'm building %s (move=%s) -> %s %s"):format(bdPath(da), tostring(rep), tostring(ok), tostring(err or ""):sub(1, 120)))
end
BD.daByHash = function(h)
    BD.daCache = BD.daCache or {}
    local c = BD.daCache[h]
    if dnValid(c) then return c end
    for _, cn in ipairs({ "JigsawItem_DataAsset_C", "PrimaryDataAsset" }) do
        for _, o in ipairs(safe(function() return FindAllOf(cn) end, nil) or {}) do
            if dnValid(o) then
                local hh = bdHash(bdPath(o))
                BD.daCache[hh] = o
                if hh == h then return o end
            end
        end
    end
    return nil
end
-- host: a joiner's build info arrives
BD.receive = function(jig, payload)
    local p = safe(function() return payload:get() end, nil) or payload
    local u = bdGuid(safe(function() return p.UID_2_F97C1DB340A240E45E87AFB50172E1CA end, nil) or {})
    local who = safe(function() return jig:GetOwner() end, nil)
    if not dnValid(who) or safe(function() return who:IsLocallyControlled() end, true) then return end
    local key = who:GetAddress()
    -- second half of a new build: the item's id
    if BD.wantUID and BD.wantUID[key] then
        BD.wantUID[key] = nil
        local pend = BD.pending[key]
        if pend then pend.uid = u end
        return
    end
    -- handled a moment later, outside the network call (object searches made
    -- from inside it came back empty)
    if u.A == BD.PICK then gameDelay(50, function() pcall(BD.pickedUp, who, u) end); return end
    if u.A == BD.DLG then gameDelay(50, function() pcall(BD.NPC.rx, who, u) end); return end
    if u.A == BD.OPEN then gameDelay(50, function() pcall(BD.NPC.openRx, who, u) end); return end
    if u.A == BD.WSTAT then pcall(BD.wstatRx, who, u); return end
    if u.A == BD.MHIT then gameDelay(1, function() local ok, e = pcall(BD.WS.meleeRx, who, u); if not ok then log("WPN: " .. tostring(e):sub(1, 150)) end end); return end
    if u.A == BD.INF.TAG then gameDelay(1, function() local ok, e = pcall(BD.INF.rx, who, u); if not ok then log("INF: " .. tostring(e):sub(1, 150)) end end); return end
    if u.A == BD.THROW then gameDelay(1, function() pcall(BD.TH.fromJoiner, who, u) end); return end
    if u.A == BD.GH.TAG then gameDelay(1, function() local ok, e = pcall(BD.GH.rx, who, u); if not ok then log("GH: " .. tostring(e):sub(1, 150)) end end); return end
    if u.A == BD.GC.TAG then gameDelay(1, function() local ok = pcall(function() who.RadiationComponent:StopRadiation() end); log("GC: a joiner left the radiation, stopped here too -> " .. tostring(ok)) end); return end
    if u.A == BD.RP.TAG then gameDelay(1, function() local ok, e = pcall(BD.RP.rx, who, u); if not ok then log("RP: " .. tostring(e):sub(1, 200)) end end); return end
    if u.A == BD.SC.TAG then gameDelay(1, function() local ok, e = pcall(BD.SC.rx, who, u); if not ok then log("SC: " .. tostring(e):sub(1, 200)) end end); return end
    if u.A == BD.LT.TAG then pcall(BD.LT.told, who, u); return end
    if u.A == BD.LS.TAG then gameDelay(50, function() pcall(BD.LS.rx) end); return end
    if u.A == BD.IW.TAG then gameDelay(1, function() local ok, e = pcall(BD.IW.rx, who, u); if not ok then log("IW: " .. tostring(e):sub(1, 200)) end end); return end
    if u.A == BD.CR.TAG then gameDelay(50, function() local ok, e = pcall(BD.CR.redo, who); if not ok then log("CR: " .. tostring(e):sub(1, 200)) end end); return end
    if u.A == BD.CR.TAB then gameDelay(1, function() local ok, e = pcall(BD.CR.rx, who, u); if not ok then log("CR: " .. tostring(e):sub(1, 200)) end end); return end
    if u.A == BD.SLEEP then gameDelay(50, function() pcall(BD.sleepRx, who, u) end); return end
    if u.A == BD.ADD then gameDelay(50, function() local ok, e = pcall(BD.addRx, who, u); if not ok then log("PJ: " .. tostring(e):sub(1, 200)) end end); return end
    if u.A == BD.MK.TAG then gameDelay(50, function() pcall(BD.MK.rx, u) end); return end
    if u.A == BD.PK_SKILL or u.A == BD.PK_TREE then
        local ok, err = pcall(PK.rx, who, u)
        if not ok then log("PK: " .. tostring(err):sub(1, 150)) end
        return
    end
    if u.A == BD.VB.TAG then gameDelay(1, function() local ok, e = pcall(BD.VB.rx, who, u); if not ok then log("VB: " .. tostring(e):sub(1, 200)) end end); return end
    if u.A == BD.VEH_GAS or u.A == BD.VEH_FIX then gameDelay(1, function() local ok, e = pcall(BD.vehTopUp, u); if not ok then log("VH: " .. tostring(e):sub(1, 150)) end end); return end
    if u.A == BD.NV.TAG then gameDelay(1, function() local ok, e = pcall(BD.NV.rx, who, u); if not ok then log("NV: " .. tostring(e):sub(1, 150)) end end); return end
    if u.A == BD.LAB.TAG then gameDelay(1, function() local ok, e = pcall(BD.LAB.fromJoiner, u); if not ok then log("LAB: " .. tostring(e):sub(1, 150)) end end); return end
    if u.A == BD.VEH_IN or u.A == BD.VEH_OUT or u.A == BD.VEH_INPUT then
        local function go()
            local ok, err = pcall(BD.vehRx, who, u)
            if not ok then log("VH: " .. tostring(err):sub(1, 150)) end
        end
        if u.A == BD.VEH_IN then gameDelay(50, go) else go() end
        return
    end
    if u.A ~= BD.NEW and u.A ~= BD.MOVE then return end
    local comp = safe(function() return who.BuildingComponent end, nil)
    if not dnValid(comp) then log("BD: joiner has no BuildingComponent"); return end
    local da = BD.daByHash(u.B)
    if not dnValid(da) then log(("BD: can't find the joiner's build data (hash %d)"):format(u.B)); return end
    local rep = u.A == BD.MOVE
    local ra = nil
    if rep then
        local best, bd = nil, 80 * 80
        for _, a in ipairs(safe(function() return FindAllOf("Buildable_MASTER_C") end, nil) or {}) do
            local l = dnValid(a) and safe(function() return a:K2_GetActorLocation() end, nil)
            if l then
                local d = (l.X - u.C)^2 + (l.Y - u.D)^2
                if d < bd then best, bd = a, d end
            end
        end
        ra = best
        if not ra then log("BD: joiner is moving a build I can't find - ignoring"); return end
    else
        BD.wantUID = BD.wantUID or {}
        BD.wantUID[key] = true
    end
    pcall(function() comp.DARef = da end)
    pcall(function() comp["ReplacingObject?"] = rep end)
    pcall(function() comp.ReplacingActor = ra end)
    if rep then pcall(BD.moveShare, comp) end
    BD.pending[key] = { rep = rep }
    BD.rx = BD.rx + 1
    log(("BD: joiner is building %s%s"):format(bdPath(da), rep and (" (moving " .. className(ra) .. ")") or ""))
end
-- host: something built is about to be moved. The game moves the actor itself but
-- doesn't send its new place, so it stayed put on the other players' screens.
BD.moveShare = function(comp)
    local c = safe(function() return comp:get() end, nil) or comp
    if not dnValid(c) or c["ReplacingObject?"] ~= true then return end
    local a = c.ReplacingActor
    if dnValid(a) and safe(function() return a.bReplicates end, false) then pcall(function() a:SetReplicateMovement(true) end) end
end
-- joiner: the thing I'm moving has arrived at its new place -> leave moving mode
BD.moveTick = function()
    local comp = safe(function() return dnLocalPC().Pawn.BuildingComponent end, nil)
    local a = dnValid(comp) and comp["BuildModeOn?"] == true and comp["ReplacingObject?"] == true and comp.ReplacingActor or nil
    if dnIsHost() or not dnValid(a) then BD.moving = nil; return end
    local l, r = a:K2_GetActorLocation(), a:K2_GetActorRotation()
    local m = BD.moving
    if not m or m.a ~= a:GetAddress() then BD.moving = { a = a:GetAddress(), x = l.X, y = l.Y, z = l.Z, w = r.Yaw }; return end
    if math.abs(l.X - m.x) + math.abs(l.Y - m.y) + math.abs(l.Z - m.z) < 1 and math.abs(r.Yaw - m.w) < 0.5 then return end
    BD.moving = nil
    log("BD: it's in its new place, leaving moving mode -> " .. tostring(pcall(function() comp:Event_StopBuildMode() end)))
end
-- host: a joiner picked Move on something built. The game runs that here and
-- always puts the host's own player into moving mode; the joiner's never started
-- (SrKWaLLa). Stop the host's, start it on the joiner's PC (Event_LaunchBuildMode
-- is a client RPC); from there it's a joiner's build like any other.
BD.moveFor = function(jig, actor)
    local who = safe(function() return jig:GetOwner() end, nil)
    if not dnValid(who) or safe(function() return who:IsLocallyControlled() end, true) then return end
    local a = safe(function() return actor:get() end, nil) or actor
    if not dnValid(a) or not className(a):find("^Buildable") then return end
    local function look()
        if not (dnValid(a) and dnValid(who)) then return true end
        if os.clock() - (BD.launchAt or -10) > 1 then return false end   -- the host's own, from before
        local mine = safe(function() return dnLocalPC().Pawn.BuildingComponent end, nil)
        if not dnValid(mine) or mine["ReplacingObject?"] ~= true or mine["BuildModeOn?"] ~= true then return false end
        local ra, da = mine.ReplacingActor, mine.DARef
        if not (dnValid(ra) and dnValid(da)) or ra:GetAddress() ~= a:GetAddress() then return false end
        local o1 = pcall(function() mine:Event_StopBuildMode() end)
        local o2, e = pcall(function() who.BuildingComponent:Event_LaunchBuildMode(da, true, a) end)
        log(("BD: a joiner moves %s: stopped it on my side %s, started theirs %s %s"):format(className(a), tostring(o1), tostring(o2), o2 and "" or tostring(e):sub(1, 120)))
        return true
    end
    local done = false
    for _, ms in ipairs({ 1, 60, 200, 500 }) do
        gameDelay(ms, function() if not done then done = safe(look, false) end end)
    end
end
-- host: after a joiner's Svr_SpawnBuild ran
BD.afterSpawn = function(comp)
    local who = safe(function() return comp:GetOwner() end, nil)
    if not dnValid(who) or safe(function() return who:IsLocallyControlled() end, true) then return end
    local pend = BD.pending[who:GetAddress()]
    BD.built = BD.built + 1
    if not pend then log("BD: joiner built without telling me what - nothing spawned"); return end
    BD.pending[who:GetAddress()] = nil
    if pend.rep then
        local a = comp.ReplacingActor
        if dnValid(a) then pcall(function() a:ForceNetUpdate() end) end
        pcall(function() comp.DARef = nil end)
        log("BD: joiner moved a build")
        return
    end
    local u = pend.uid
    local jig = safe(function() return who.BP_JigMultiplayer end, nil)
    local da = safe(function() return comp.DARef end, nil)
    if u and (u.A ~= 0 or u.B ~= 0 or u.C ~= 0 or u.D ~= 0) and dnValid(jig) then
        local ok, err = pcall(function() jig:SERVER_RequestConsumeItem(jig, u, 1, "") end)
        -- The joiner stays in placing mode, and every click after the first used
        -- to be free. Line up the next item of the kind, or stop with none left.
        local nxt
        for _, it in ipairs(dnValid(da) and BD.PJ.contents(who) or {}) do
            if it.da:GetAddress() == da:GetAddress() then nxt = it.g; break end
        end
        if nxt then BD.pending[who:GetAddress()] = { rep = false, uid = nxt } else pcall(function() comp.DARef = nil end) end
        log(("BD: joiner built; took the item -> %s %s(%s)"):format(tostring(ok), tostring(err or ""):sub(1, 100), nxt and "more left" or "that was the last"))
    else
        log("BD: joiner built (no item id to take)")
    end
end
-- joiner: used up the last one -> leave placing mode, like the game does
BD.placeTick = function()
    local comp = safe(function() return dnLocalPC().Pawn.BuildingComponent end, nil)
    if not dnValid(comp) or not comp["BuildModeOn?"] or comp["ReplacingObject?"] then BD.placing = nil; return end
    local da = safe(function() return comp.DARef end, nil)
    if not dnValid(da) then return end
    if BD.OWN.find(da:GetAddress()) > 0 then BD.placing = da:GetAddress(); return end
    if BD.placing ~= da:GetAddress() then return end
    BD.placing = nil
    log("BD: placed my last one, leaving placing mode -> " .. tostring(pcall(function() comp:Event_StopBuildMode() end)))
end
-- Picking up something that was placed: the host's game does it, and always puts
-- the item in the host's own inventory. When a joiner pressed F, hand it over.
BD.PU = {}
-- joiner: the host removes the thing they picked up, and the "[F] Table" prompt
-- stayed on the screen. Once a second: clear it when it has had nothing to point
-- at for two looks in a row.
BD.PU.prompt = function(me)
    local h, w = BD.PU.helper, BD.PU.widget
    if not dnValid(h) or safe(function() return h:GetOwner():GetAddress() end, 0) ~= me:GetAddress() then
        h = nil
        for _, x in ipairs(safe(function() return FindAllOf("BP_JigHelperComp_C") end, nil) or {}) do
            if dnValid(x) and safe(function() return x:GetOwner():GetAddress() end, 0) == me:GetAddress() then h = x end
        end
        BD.PU.helper = h
        if not h then return end
    end
    local a = h.CurrentTracActor   -- a removed actor stays in memory for a while
    if dnValid(a) and not safe(function() return a.bActorIsBeingDestroyed end, false) then BD.PU.empty = 0; return end
    if not (dnValid(w) and w:IsInViewport()) then
        w = nil
        for _, x in ipairs(safe(function() return FindAllOf("BP_InteractWidget_C") end, nil) or {}) do
            if dnValid(x) and x:IsInViewport() then w = x end
        end
        BD.PU.widget = w
    end
    BD.PU.empty = w and (BD.PU.empty or 0) + 1 or 0
    if BD.PU.empty < 2 then return end
    BD.PU.empty = 0
    w:RemoveFromParent()
    BD.PU.cleared = (BD.PU.cleared or 0) + 1
    if BD.PU.cleared <= 5 then log("BD: cleared the leftover prompt") end
end
-- Chopping. A joiner's axe swing runs on both PCs, and each one gives the wood
-- (rock, scrap) to its own player: the joiner's copy reaches the host through
-- BD.addedHere, and the host got a share it never worked for. So when the host is
-- given material in the moment a joiner's tool hit something, take it back.
BD.HV = { mine = 0, theirs = 0, gives = { DA_WoodenLog = true, DA_Rock = true, DA_ScrapMetal = true, DA_HighQualityMetal = true } }
BD.HV.hook = function()
    local cls = "/Game/Inventory/Items/Pickups/Weapons/Melee/BP_MeleePickup.BP_MeleePickup_C:"
    local fn = StaticFindObject(cls .. "HitFoliageTree")
    if not dnIsHost() or not dnValid(fn) or BD.HV.ok == fn:GetAddress() then return end
    BD.HV.ok = fn:GetAddress()
    local t = {}
    for _, n in ipairs({ "HitFoliageTree", "HitFoliageRock", "HitObjectWorld" }) do
        t[#t + 1] = tostring((pcall(RegisterHook, cls .. n, function(ctx)
            local o = safe(function() return ctx:get():GetOwner() end, nil)
            if not dnValid(o) or className(o) ~= "BP_PlayerCharacter_C" then return end
            if o:IsLocallyControlled() then BD.HV.mine = os.clock() else BD.HV.theirs = os.clock() end
        end)))
    end
    log("PJ: chopping hooks -> " .. table.concat(t, " "))
end
BD.HV.check = function(l)
    -- the wood comes 0.2 s after the last hit
    if math.abs(l.t - BD.HV.theirs) > 0.5 or not (dnValid(l.p) and dnValid(l.da)) then return end
    if math.abs(l.t - BD.HV.mine) < 0.5 and not l.both then
        -- Both chopping at once. Whose was it? The joiner's game asks for its wood
        -- when the tree was theirs, so wait a moment for that.
        l.both = true
        gameDelay(900, function()
            local k = bdPath(l.da)
            local a = BD.HV.asked and BD.HV.asked[k]
            if not a or math.abs(a - l.t) > 1.2 then return end
            BD.HV.asked[k] = nil
            BD.HV.theirs, BD.HV.mine = l.t, 0
            local good, e = pcall(BD.HV.check, l)
            if not good then log("PJ: " .. tostring(e):sub(1, 200)) end
        end)
        return
    end
    log(("PJ: a joiner chopped %s x%d and I got some too, taken back from my %s"):format(
        bdPath(l.da):match("([%w_]+)$") or "?", l.n, tostring(BD.PU.take(l))))
end
-- Wrecked cars. "Salvaged?" is set only on the machine of whoever took the
-- scrap, so the other player could take it again. The host keeps score: the
-- first one marks the wreck for everyone, a second one gives the scrap back.
-- The mark is the wreck's Owner (the game state), which the game sends to
-- joiners by itself, also to one who arrives later.
BD.SC = { TAG = 0x53445343, list = {}, n = 0, CLS = "/Game/Blueprints/Other/HarvestableObjects/BP_HarvestableObject_ScrapMetal.BP_HarvestableObject_ScrapMetal_C" }
BD.SC.marked = function(w) return dnValid(safe(function() return w:GetOwner() end, nil)) end
BD.SC.hook = function()
    local fn = StaticFindObject(BD.SC.CLS .. ":OnExecuteInteract")
    if not dnValid(fn) or BD.SC.ok == fn:GetAddress() then return end
    -- refused while the class is just loading: the next tick tries again
    if BD.SC.try == fn:GetAddress() then BD.SC.tries = BD.SC.tries + 1 else BD.SC.try, BD.SC.tries = fn:GetAddress(), 1 end
    if BD.SC.tries > 60 then return end
    local ok = pcall(RegisterHook, BD.SC.CLS .. ":OnExecuteInteract", function(ctx, by)
        local p = safe(function() return by:get() end, nil)
        if dnValid(p) and safe(function() return p:IsLocallyControlled() end, false) then BD.SC.last, BD.SC.at = ctx:get(), os.clock() end
    end)
    if ok then BD.SC.ok = fn:GetAddress() end
    if ok or BD.SC.tries == 60 then log(("SC: wrecked car hook -> %s (try %d)"):format(tostring(ok), BD.SC.tries)) end
end
-- this machine's player was just given scrap: was it from a wreck?
BD.SC.check = function(l)
    local w = BD.SC.last
    if not w or os.clock() - BD.SC.at > 12 or not dnValid(w) or safe(function() return w["Salvaged?"] end, false) ~= true then return end
    BD.SC.last = nil
    if dnIsHost() then BD.SC.claim(w, l); return end
    local q = w:K2_GetActorLocation()
    bdForward(l.p, l.p.BP_JigMultiplayer, { A = BD.SC.TAG, B = math.floor(q.X + 0.5), C = math.floor(q.Y + 0.5), D = l.n })
end
-- host: l = { p = who, da = scrap, n = how much }
BD.SC.claim = function(w, l)
    local who = l.p:IsLocallyControlled() and "I" or "a joiner"
    if not BD.SC.marked(w) then
        w["Salvaged?"] = true
        local gs = UEHelpers.GetWorld().GameState
        w:SetOwner(gs)
        pcall(function() w:FlushNetDormancy() end)
        pcall(function() w:ForceNetUpdate() end)
        log(("SC: %s salvaged a wrecked car (scrap x%d), it is empty for everyone now"):format(who, l.n))
        return
    end
    -- both held the key at the same time. A joiner's scrap takes a moment to get here
    local function try(k)
        if not (dnValid(l.p) and dnValid(l.da)) then return end
        local from = BD.PU.take(l)
        if not from and k < 5 then gameDelay(700, function() pcall(try, k + 1) end); return end
        log(("SC: %s salvaged a car that was already empty, scrap x%d taken back from %s"):format(who, l.n, tostring(from)))
    end
    try(1)
end
BD.SC.rx = function(who, u)
    for _, w in ipairs(safe(function() return FindAllOf("BP_HarvestableObject_ScrapMetal_C") end, nil) or {}) do
        if BD.here(w) then
            local q = w:K2_GetActorLocation()
            if math.abs(q.X - u.B) < 30 and math.abs(q.Y - u.C) < 30 then
                local p = "/Game/Inventory/Items/DataAssets/CraftingMaterials/Resources/DA_ScrapMetal.DA_ScrapMetal"
                BD.SC.claim(w, { p = who, da = StaticFindObject(p), n = u.D, added = true })
                return
            end
        end
    end
    log("SC: a joiner salvaged a car I can't find")
end
-- joiner: wrecks the host has marked are empty here too
BD.SC.tick = function()
    BD.SC.n = BD.SC.n + 1
    if BD.SC.n % 8 == 1 then BD.SC.hook() end
    if dnIsHost() then return end
    if BD.SC.n % 40 == 1 then BD.SC.list = safe(function() return FindAllOf("BP_HarvestableObject_ScrapMetal_C") end, nil) or {} end
    -- a few at a time
    for i = BD.SC.n % 8 + 1, #BD.SC.list, 8 do
        local w = BD.SC.list[i]
        if dnValid(w) and BD.SC.marked(w) and w["Salvaged?"] ~= true then
            w["Salvaged?"] = true
            BD.SC.got = (BD.SC.got or 0) + 1
            if BD.SC.got <= 5 then log("SC: a wrecked car was already salvaged, empty here too") end
        end
    end
end
BD.PU.hook = function()
    local cls = "/Game/Blueprints/BuildingSystem/Actors/Buildable_MASTER.Buildable_MASTER_C:"
    local fn = StaticFindObject(cls .. "OnServerExecuteInteract")
    if not dnValid(fn) or not dnValid(StaticFindObject(BD_JIG .. "JigTryAddItemSomewhere")) then return end
    -- the game can unload this class between worlds, and the hooks go with it
    if BD.PU.ok == fn:GetAddress() then return end
    BD.PU.ok = fn:GetAddress()
    local ok1 = pcall(RegisterHook, BD_JIG .. "JigTryAddItemSomewhere", function(_, comp, item, count, _, added)
        local j = safe(function() return comp:get() end, nil)
        local o = dnValid(j) and safe(function() return j:GetOwner() end, nil)
        if not dnValid(o) then return end
        if not safe(function() return o:IsLocallyControlled() end, false) then
            if not dnIsHost() then return end
            local d, n = safe(function() return item:get() end, nil), math.max(1, tonumber(safe(function() return count:get() end, 1)) or 1)
            gameDelay(100, function()
                if not (dnValid(j) and dnValid(d)) then return end
                local good, e = pcall(BD.addedFor, j, d, n)
                if not good then log("PJ: " .. tostring(e):sub(1, 200)) end
            end)
            return
        end
        local l = { da = item:get(), n = math.max(1, tonumber(count:get()) or 1), t = os.clock(), p = o,
            added = safe(function() return added:get() end, true) ~= false }
        BD.PU.last = l
        local box = BD.PU.box
        if box and dnIsHost() and dnValid(l.da) and bdPath(l.da):find("/Buildable/", 1, true) then
            BD.PU.box = nil
            if l.t - box.t < 0.8 then
                gameDelay(80, function()
                    if not (dnValid(box.who) and dnValid(l.da) and dnValid(l.p)) then return end
                    local good, e = pcall(BD.PU.give, box.who, l)
                    if not good then log("BD: pickup " .. tostring(e):sub(1, 200)) end
                end)
            end
        end
        if BD.SC.last then gameDelay(100, function() if not dnValid(l.p) then return end local good, e = pcall(BD.SC.check, l); if not good then log("SC: " .. tostring(e):sub(1, 200)) end end) end
        if dnIsHost() and dnValid(l.da) and BD.HV.gives[bdPath(l.da):match("([%w_]+)$") or ""] then
            gameDelay(100, function()
                if not (dnValid(l.da) and dnValid(l.p)) then return end
                local good, e = pcall(BD.HV.check, l)
                if not good then log("PJ: " .. tostring(e):sub(1, 200)) end
            end)
        end
    end)
    local ok2 = pcall(RegisterHook, cls .. "Pickup", function() BD.PU.picked = os.clock() end)
    -- hooks run when a function ends, so by now both of the above are done
    BD.PU.done = function(ctx, _, by)
        local l, t = BD.PU.last, BD.PU.picked
        BD.PU.last, BD.PU.picked = nil, nil
        local who = safe(function() return by:get() end, nil)
        -- a chest gives its item 0.2 s later: see JigTryAddItemSomewhere above
        local box = StaticFindObject("/Game/Blueprints/BuildingSystem/Actors/Containers/BuildableMaster_Container.BuildableMaster_Container_C")
        if dnValid(who) and dnValid(box) and safe(function() return ctx:get():IsA(box) end, false) then
            BD.PU.box = not who:IsLocallyControlled() and { who = who, t = os.clock() } or nil
            return
        end
        if not l or not t or os.clock() - l.t > 0.2 or os.clock() - t > 0.2 then return end
        if not dnValid(who) or className(who) ~= "BP_PlayerCharacter_C" or who:IsLocallyControlled() or not dnValid(l.da) then return end
        gameDelay(50, function()
            if not (dnValid(who) and dnValid(l.da) and dnValid(l.p)) then return end
            local good, e = pcall(BD.PU.give, who, l)
            if not good then log("BD: pickup " .. tostring(e):sub(1, 200)) end
        end)
    end
    local ok3 = pcall(RegisterHook, cls .. "OnServerExecuteInteract", BD.PU.done)
    log(("BD: placed-item pickup hooks -> %s %s %s"):format(tostring(ok1), tostring(ok2), tostring(ok3)))
end
-- Doors, campfires, benches, chests and sleeping bags have their own version of
-- that function, and the hook above doesn't see it: theirs went to the host
-- (Alpha47400). Each one is hooked once the game has loaded it.
BD.PU.kids = function()
    if not BD.PU.done or not dnIsHost() or not dnCoop() then return end   -- alone there's nobody to mix up
    BD.PU.kid = BD.PU.kid or {}
    local seen = {}
    for _, a in ipairs(safe(function() return FindAllOf("Buildable_MASTER_C") end, nil) or {}) do
        local c = dnValid(a) and safe(function() return a:GetClass() end, nil)
        for _ = 1, 4 do   -- a chest's function belongs to the container class above it
            if not dnValid(c) or seen[c:GetAddress()] then break end
            seen[c:GetAddress()] = true
            local path = bdPath(c)
            if path:find("Buildable_MASTER", 1, true) then break end
            -- Each kind of part once, and never by asking for the function by name:
            -- most parts don't have their own, and looking for something that isn't
            -- there takes the game ~28 ms each. A big base froze every 5 s (HoldShiftMike).
            if BD.PU.kid[path] ~= c:GetAddress() then
                local own = false
                c:ForEachFunction(function(fn)
                    if fn:GetFName():ToString() == "OnServerExecuteInteract" and bdPath(fn) == path .. ":OnServerExecuteInteract" then own = true; return true end
                end)
                local ok = not own or pcall(RegisterHook, path .. ":OnServerExecuteInteract", BD.PU.done)
                if ok then BD.PU.kid[path] = c:GetAddress() end
                if ok and own then log("BD: pickup hook for " .. (path:match("([%w_]+)$") or path)) end
            end
            c = safe(function() return c:GetSuperStruct() end, nil)
        end
    end
end
BD.PU.take = function(l)
    local want, jig = l.da:GetAddress(), l.p.BP_JigMultiplayer
    -- take it from the host first: out of the inventory, or with full pockets
    -- off the ground at the host's feet, where the game drops it
    local from
    for _, it in ipairs(l.added and BD.PJ.contents(l.p) or {}) do
        if it.da:GetAddress() == want and it.n >= l.n then
            if pcall(function() jig:SERVER_RequestConsumeItem(jig, it.g, l.n, "") end) then from = "inventory" end
            break
        end
    end
    if not from then
        local me, best, bd = l.p:K2_GetActorLocation(), nil, 400 * 400
        for _, c in ipairs(safe(function() return FindAllOf("BP_JigPickupComponent_C") end, nil) or {}) do
            local o = dnValid(c) and safe(function() return c.ItemDataAsset:GetAddress() end, 0) == want and safe(function() return c:GetOwner() end, nil)
            if dnValid(o) and not safe(function() return o.bActorIsBeingDestroyed end, false) then
                local q = o:K2_GetActorLocation()
                local d = (q.X - me.X)^2 + (q.Y - me.Y)^2
                if d < bd then best, bd = o, d end
            end
        end
        if best and pcall(function() best:K2_DestroyActor() end) then from = "feet" end
    end
    return from
end
BD.PU.give = function(who, l)
    if not (dnValid(who) and dnValid(l.p) and dnValid(l.da)) then return end
    local name, from = bdPath(l.da):match("([%w_]+)$") or "?", BD.PU.take(l)
    if not from then log("BD: a joiner picked up a placed " .. name .. ", but I can't find it on the host"); return end
    BD.PJ.giveBack(who, { { da = l.da, n = l.n } })   -- lands at their feet if they have no room
    log(("BD: a joiner picked up a placed %s, moved it from the host's %s to them"):format(name, from))
end
-- Ground pickups. A joiner's F press on an item reaches the host and the item
-- goes into its inventory, but the item stayed on the ground for everyone:
-- the game removes it in the success callback on the picking player's own
-- machine, and a joiner isn't allowed to remove a networked actor. So when
-- that callback fires on a joiner it tells the host which item it took
-- ("SDPK", hash of the item's class, X/Y) and the host hides it and turns its
-- collision off - which reaches every player. Hidden rather than destroyed:
-- some item actors are reused as the equipped item later.
BD.PICK = 0x5344504B
BD.picks = 0
-- Joiner: weapons and the map (bug report on 0.1.14).
-- * Before every swing or shot the game asks the inventory for the weapon's
--   condition (GetDurability). That reads MainJigContainers, which only the host
--   has, so a joiner always got 0 and "Item durability too low". The joiner's own
--   inventory screen has the real number: answer with that. The host still works
--   out damage and wear from its own copy.
-- * The map window is made by the character when it starts, before a joiner owns
--   it, so theirs was never made and M did nothing.
-- After a respawn the dead body's inventory window is still in memory, with its
-- items. True for an item widget in one of those, not in the current window.
-- A dropped item's widget stays in memory too, taken out of the window.
BD.oldSlot = function(me, w)
    if not dnValid(safe(function() return w:GetParent() end, nil)) then return true end
    local inv = safe(function() return me.BP_JigMultiplayer.InventoryWidgetRef end, nil)
    local cur = dnValid(inv) and safe(function() return inv:GetFullName() end, ""):match("BP_Inventory_C_%d+")
    local full = safe(function() return w.ContainerMother:GetFullName() end, "")
    local its = full:match("BP_Inventory_C_%d+")
    if cur and its then return cur ~= its end
    -- the hotbar is on the HUD, and the last body's HUD stays in memory as well
    local hud = safe(function() return me.InGameUI end, nil)
    hud = dnValid(hud) and safe(function() return hud:GetFName():ToString() end, nil)
    its = full:match("BP_Ingame_C_%d+")
    return hud and its and hud ~= its or false
end
BD.slotDur = function(w)
    local d, m = {}, {}
    if not pcall(function() w:GetDurability(d, m) end) then return nil end
    return tonumber(d.Durability), tonumber(m.MaxDurability or d.MaxDurability)
end
-- The condition of the item with this id, or with an empty id (what a joiner's
-- melee weapon asks with) of the weapon in hand. The hotbar has its own copy of
-- an item that isn't kept up to date, so the lowest number is the real one.
BD.condition = function(me, g)
    local da
    if g.A == 0 and g.B == 0 and g.C == 0 and g.D == 0 then
        local o = {}
        pcall(function() me:GetCurrentActiveWeapon(o) end)
        local w = o.EquippedWeapon
        -- bare fists: nothing that wears out, but 0 stopped a joiner's punch
        if not dnValid(w) then return 100.0 end
        da = safe(function() return w.BP_JigPickupComponent.ItemDataAsset:GetAddress() end, nil)
        if not da then return nil end
    end
    local worn, any
    for _, w in ipairs(safe(function() return FindAllOf("JSI_Slot_C") end, nil) or {}) do
        if dnValid(w) then
            local hit = false
            if da then
                hit = safe(function() return w.JigDataAsset:GetAddress() end, 0) == da
            else
                local o = {}
                if pcall(function() w:GetUniqueID(o) end) then
                    local k = bdGuid(o)
                    hit = k.A == g.A and k.B == g.B and k.C == g.C and k.D == g.D
                end
            end
            local d = hit and not BD.oldSlot(me, w) and BD.slotDur(w)
            if d then
                any = math.min(any or d, d)
                -- CMelee, CPistol...: the equipment slots, not a spare in a pocket
                local c = safe(function() return w.ContainerMother:GetFName():ToString() end, "")
                if c:find("^C%u") then worn = math.min(worn or d, d) end
            end
        end
    end
    return worn or any
end
-- Some things put an item straight into the player's own inventory with
-- JigTryAddItemSomewhere (Rip Clothing: the cloth). On a joiner that only
-- happens on their screen: the host never hears of the item, so it can't be
-- moved, used or saved. Take it off the joiner's screen again and have the
-- host add it, which then shows up on both sides. If the joiner already had a
-- stack of it, nothing new appears here: only the slots made during the call
-- (BD.born, by when they were made) go. Taking off "a slot with enough of it"
-- took the joiner's real stack, which the host still had.
BD.ADD = 0x53444144
BD.born = {}
BD.addedHere = function(jig, da, n, t)
    local me = safe(function() return dnLocalPC().Pawn end, nil)
    if dnIsHost() or not (dnValid(me) and dnValid(jig) and dnValid(da)) then return end
    if safe(function() return me.BP_JigMultiplayer:GetAddress() end, 0) ~= jig:GetAddress() then return end
    local want, off, err = da:GetAddress(), 0, ""
    for _, w in ipairs(safe(function() return FindAllOf("JSI_Slot_C") end, nil) or {}) do
        local b = dnValid(w) and BD.born[w:GetAddress()]
        if b and b <= t and t - b < 0.15 and safe(function() return w.JigDataAsset:GetAddress() end, 0) == want
           and dnValid(safe(function() return w.ContainerMother end, nil)) and not BD.oldSlot(me, w)
           and safe(function() return w.ContainerMother:GetFName():ToString() end, "") ~= "MainContainer" then
            local ok, e = pcall(function()
                w:RemoveCount(math.max(1, tonumber(w.ItemCount) or 1), true, true, {}, {})
                w:RemoveFromJSIParent({})
            end)
            if ok then off = off + 1 else err = tostring(e) end
        end
    end
    -- no room: this game dropped it, but only this game knows about that one
    if off == 0 then
        local m = me:K2_GetActorLocation()
        for _, c in ipairs(safe(function() return FindAllOf("BP_JigPickupComponent_C") end, nil) or {}) do
            local o = dnValid(c) and safe(function() return c.ItemDataAsset:GetAddress() end, 0) == want and safe(function() return c:GetOwner() end, nil)
            if dnValid(o) and safe(function() return o:HasAuthority() end, false) and safe(function() return o:GetGameTimeSinceCreation() end, 99) < 1 then
                local q = o:K2_GetActorLocation()
                if (q.X - m.X)^2 + (q.Y - m.Y)^2 < 400 * 400 and pcall(function() o:K2_DestroyActor() end) then err = "and one off the ground " end
            end
        end
    end
    local sent = bdForward(me, me.BP_JigMultiplayer, { A = BD.ADD, B = bdHash(bdPath(da)), C = n, D = 0 })
    log(("PJ: got %s x%d in my own game only - asked the host for it -> %s (%d slot(s) off my screen %s)"):format(
        bdPath(da):match("([%w_]+)$") or "?", n, tostring(sent), off, err:sub(1, 100)))
end
-- The same function running on the host for a joiner (filling a bottle at a
-- well) says "added", but the item lands on the ground at the HOST's feet.
-- So look for that fresh drop and give it to the joiner instead.
BD.addedFor = function(jig, da, n)
    if not dnIsHost() or not (dnValid(jig) and dnValid(da)) then return end
    local who = safe(function() return jig:GetOwner() end, nil)
    if not dnValid(who) or className(who) ~= "BP_PlayerCharacter_C" or safe(function() return who:IsLocallyControlled() end, true) then return end
    gameDelay(60, function() local ok, e = pcall(BD.NT.pass, who); if not ok then log("NT: " .. tostring(e):sub(1, 200)) end end)
    local me = safe(function() return dnLocalPC().Pawn:K2_GetActorLocation() end, nil)
    if not me then return end
    local want, best, bd = da:GetAddress(), nil, 400 * 400
    for _, c in ipairs(safe(function() return FindAllOf("BP_JigPickupComponent_C") end, nil) or {}) do
        local o = dnValid(c) and safe(function() return c.ItemDataAsset:GetAddress() end, 0) == want and safe(function() return c:GetOwner() end, nil)
        if dnValid(o) and not BD.addTook[o:GetAddress()] and not safe(function() return o.bActorIsBeingDestroyed end, true)
           and safe(function() return o:GetGameTimeSinceCreation() end, 99) < 1 then
            local q = o:K2_GetActorLocation()
            local r = (q.X - me.X)^2 + (q.Y - me.Y)^2
            if r < bd then best, bd = o, r end
        end
    end
    if not best then return end   -- it really did go to them
    local name, a = bdPath(da):match("([%w_]+)$") or "?", best:GetAddress()
    BD.addTook[a] = true
    gameDelay(3000, function() BD.addTook[a] = nil end)
    local got = BD.PJ.giveBack(who, { { da = da, n = n } }) > 0
    if got then pcall(function() best:K2_DestroyActor() end) end
    log(("PJ: a joiner's %s x%d landed at the host's feet, moved it to them -> %s"):format(name, n, tostring(got)))
end
BD.addTook = {}
-- "'Water Bottle' filled" for a joiner's bottle came up on the host's screen:
-- the well shows it to player 0. Take it off there and send its words along.
BD.NT = { TYPE = "SDMPNote", WORLD = "SDMPWorld", ICON = "T_WaterJug_256x256", MSG = "Message_6_EED8ECA340EFC5752E4CA6B7B32FABBE", PIC = "Icon_10_3D6D915A4220ED87F516EA92332632BD" }
BD.NT.pass = function(who)
    local pc = dnValid(who) and safe(function() return who.Controller end, nil)
    if not dnValid(pc) then return end
    local best, bn, txt, pic
    for _, w in ipairs(safe(function() return FindAllOf("NotficationUI_C") end, nil) or {}) do
        if dnValid(w) and dnValid(safe(function() return w:GetParent() end, nil)) then
            local d = w.NotificationDetailsStruct
            local i = safe(function() return d[BD.NT.PIC] end, nil)
            if dnValid(i) and i:GetFName():ToString() == BD.NT.ICON then
                local n = tonumber(w:GetFName():ToString():match("_(%d+)$")) or 0
                -- names count down: the lowest is the newest
                if not bn or n < bn then best, bn, txt, pic = w, n, d[BD.NT.MSG]:ToString(), bdPath(i) end
            end
        end
    end
    if not best then return end
    pcall(function() best:RemoveFromParent() end)
    local ok, e = pcall(function() pc:ClientMessage(pic .. "|" .. txt, FName(BD.NT.TYPE), 0.0) end)
    log(("NT: '%s' was the joiner's, passed it on -> %s %s"):format(txt, tostring(ok), ok and "" or tostring(e):sub(1, 120)))
end
BD.NT.hook = function()
    if BD.NT.on then return end
    BD.NT.on = true
    local ok, err = pcall(RegisterHook, "/Script/Engine.PlayerController:ClientMessage", function(ctx, str, typ)
        pcall(function()
            if dnIsHost() then return end
            local ty = typ:get():ToString()
            if ty == BD.GH.TYPE then
                local key = str:get():ToString()
                gameDelay(1, function() local ok, e = pcall(BD.GH.gone, key); if not ok then log("GH: " .. tostring(e):sub(1, 150)) end end)
                return
            end
            if ty == BD.NT.WORLD then   -- the host: in the main menu / a world is ready
                if str:get():ToString() == "menu" then CS.menuAt, CS.worldAt = os.clock(), nil else CS.worldAt, CS.menuAt = os.clock(), nil end
                return
            end
            if ty ~= BD.NT.TYPE then return end
            local pic, txt = str:get():ToString():match("^([^|]*)|(.+)$")
            if not txt then return end
            gameDelay(1, function()
                local ok2 = pcall(function()
                    StaticFindObject("/Game/Blueprints/GameFunctionLibrary.Default__GameFunctionLibrary_C"):CreateNotificationUI(FText(txt), BD.PJ.asset(pic), { R = 1.0, G = 1.0, B = 1.0, A = 1.0 }, 2.0, false, dnLocalPC().Pawn)
                end)
                log(("NT: the host passed on '%s' -> %s"):format(txt, tostring(ok2)))
            end)
        end)
    end)
    log("NT: message hook -> " .. tostring(ok) .. (ok and "" or " " .. tostring(err):sub(1, 120)))
end
-- Items only on a joiner's screen. ShariDC took a wallet and money out of a crate
-- and had them twice; the extra ones couldn't be moved or used. Not recreated, so
-- this looks at the result: a joiner's inventory window is all their game has,
-- the host has the items. Ask the host about a few of them at a time (new ones
-- first), and take off what the host says it doesn't have, twice in a row.
BD.GH = { TAG = 0x53444748, TYPE = "SDMPGone", seen = {}, at = 0 }
BD.GH.slots = function()
    local out, me = {}, safe(function() return dnLocalPC().Pawn end, nil)
    local jig = dnValid(me) and safe(function() return me.BP_JigMultiplayer end, nil)
    if not dnValid(jig) then return out end
    local mine = jig:GetAddress()
    for _, w in ipairs(safe(function() return FindAllOf("JSI_Slot_C") end, nil) or {}) do
        if dnValid(w) and dnValid(safe(function() return w.JigDataAsset end, nil)) and dnValid(safe(function() return w.ContainerMother end, nil))
           and safe(function() return w.ContainerMother.JigMultiplayerComp:GetAddress() end, 0) == mine and not BD.oldSlot(me, w) then
            local o = {}
            if pcall(function() w:GetUniqueID(o) end) then
                local g = bdGuid(o)
                if g.A ~= 0 or g.B ~= 0 then out[#out + 1] = { w = w, g = g, k = g.A .. "," .. g.B } end
            end
        end
    end
    return out, me, jig
end
BD.GH.name = function(w)
    return ("%s x%s in %s"):format(safe(function() return bdPath(w.JigDataAsset):match("([%w_]+)$") end, "?"),
        tostring(safe(function() return w.ItemCount end, "?")), safe(function() return w.ContainerMother:GetFName():ToString() end, "?"))
end
BD.GH.tick = function()
    if dnIsHost() or not BD.PJ.OWN.joined() then BD.GH.seen = {}; return end
    local list, me, jig = BD.GH.slots()
    local now, seen = os.clock(), {}
    for _, s in ipairs(list) do
        local r = BD.GH.seen[s.k] or { at = now, asked = 0, no = 0 }
        r.g = s.g
        seen[s.k] = r
    end
    BD.GH.seen = seen
    -- never while an item is on its way: give a new one 4 s
    local q = {}
    for _, r in pairs(seen) do
        if now - r.at > 4 and now - r.asked > (r.asked == 0 and 0 or r.no > 0 and 4 or 60) then q[#q + 1] = r end
    end
    table.sort(q, function(a, b) if a.no ~= b.no then return a.no > b.no end return a.asked < b.asked end)
    for i = 1, math.min(4, #q) do
        q[i].asked = now
        bdForward(me, jig, { A = BD.GH.TAG, B = q[i].g.A, C = q[i].g.B, D = 0 })
    end
end
-- joiner: is the host in the main menu? Says so on the screen now and then
CS.menuWait = function()
    local now = os.clock()
    if not CS.menuAt or now - CS.menuAt > 25 then return false end
    if now - (CS.menuSaid or -99) > 12 then
        if not CS.menuSaid then log("LN: the host is in the main menu - waiting for their world") end
        CS.menuSaid = now
        local pc = dnLocalPC()
        pcall(dnNotify, "The host is in the main menu - waiting", safe(function() return pc.Pawn end, nil) or pc, 8.0)
    end
    return true
end
-- host: does this joiner have the item? Reading every item takes the host about
-- 0.3 ms each, and it was done again for each of the 4 questions: with a full bag
-- the host's game stood still for a moment, over and over while the joiner was in
-- (HoldShiftMike). Read only the ids, a few per frame, once for all the questions.
BD.GH.rx = function(who, u)
    local q = BD.GH.q or {}; BD.GH.q = q
    q[#q + 1] = { who = who, at = who:GetAddress(), A = u.B, B = u.C, t = os.clock() }
    if BD.GH.busy and os.clock() - BD.GH.busy < 5 then return end
    BD.GH.busy = os.clock()
    gameLoop(1, function()
        local ok, done = pcall(BD.GH.step)
        if not ok then BD.GH.scan = nil; table.remove(BD.GH.q, 1); log("GH: " .. tostring(done):sub(1, 150)) end
        if (ok and done) or #BD.GH.q == 0 then BD.GH.busy, BD.GH.scan = nil, nil; return true end
        BD.GH.busy = os.clock()
    end)
end
BD.GH.step = function()
    local sc, q = BD.GH.scan, BD.GH.q
    if not sc then
        if #q == 0 then return true end
        sc = { who = q[1].who, at = q[1].at, t = os.clock(), c = 1, k = 1, ids = {}, n = 0 }; BD.GH.scan = sc
    end
    local jig = dnValid(sc.who) and safe(function() return sc.who.BP_JigMultiplayer end, nil)
    local mc = dnValid(jig) and safe(function() return jig.MainJigContainers end, nil)
    local left = 12
    while mc and left > 0 and sc.c <= #mc do
        local items = safe(function() return mc[sc.c]["ContainerItems_16_16E3D87B4C0AC5D6C9C861B96B5ABA8B"] end, nil)
        if items and sc.k <= #items then
            local it = safe(function() return items[sc.k]:get() end, nil) or items[sc.k]
            local g = bdGuid(safe(function() return it["UniqueServerID_37_C49AE0DA449ACAE3BE4633A263303B68"] end, nil) or {})
            sc.ids[g.A .. "," .. g.B] = true
            sc.n, sc.k, left = sc.n + 1, sc.k + 1, left - 1
        else
            sc.c, sc.k = sc.c + 1, 1
        end
    end
    if mc and sc.c <= #mc then return false end
    -- all read: answer what was asked about this joiner before we started
    local rest, full = {}, nil
    for _, e in ipairs(q) do
        if e.at ~= sc.at or e.t > sc.t then rest[#rest + 1] = e
        elseif mc and sc.n > 0 and not sc.ids[e.A .. "," .. e.B] then
            -- it may have been moved while we read: look at all of it at once
            full = full or BD.PJ.itemsOf(jig)
            local has = #full == 0
            for _, it in ipairs(full) do if it.g.A == e.A and it.g.B == e.B then has = true; break end end
            local pc = safe(function() return sc.who.Controller end, nil)
            if not has and dnValid(pc) then pc:ClientMessage(e.A .. "," .. e.B, FName(BD.GH.TYPE), 0.0) end
        end
    end
    BD.GH.q, BD.GH.scan = rest, nil
    return #rest == 0
end
BD.GH.gone = function(key)
    local r = BD.GH.seen[key]
    if not r then return end
    r.no = r.no + 1
    if r.no < 2 then return end
    for _, s in ipairs((BD.GH.slots())) do
        if s.k == key then
            local nm, ok = BD.GH.name(s.w), nil
            if not BD.GH.dry then
                ok = pcall(function()
                    s.w:RemoveCount(math.max(1, tonumber(s.w.ItemCount) or 1), true, true, {}, {})
                    s.w:RemoveFromJSIParent({})
                end)
            end
            log(("GH: %s was only on my screen, the host doesn't have it - took it off -> %s"):format(nm, tostring(ok)))
        end
    end
    BD.GH.seen[key] = nil
end
-- Repair kits. Repairing sets the new condition of the item and of the kit in
-- MainJigContainers, which only the host has: for a joiner nothing happened.
-- Send both numbers to the host. Only right after a kit was looked up: weapon
-- wear goes through the same function, and the host works that out itself.
BD.RP = { TAG = 0x53445250, at = -9 }
BD.RP.hook = function()
    if BD.RP.on or not dnValid(StaticFindObject(BD_JIG .. "ServerFunc_UpdateDurabilityByUID")) then return end
    BD.RP.on = true
    local function mine(ctx)
        local j = safe(function() return dnLocalPC().Pawn.BP_JigMultiplayer end, nil)
        return dnValid(j) and ctx:get():GetAddress() == j:GetAddress() and j or nil
    end
    local a, e1 = pcall(RegisterHook, BD_JIG .. "FindJigItemByDA", function(ctx, da)
        if dnIsHost() then return end
        pcall(function()
            local n = da:get():GetFName():ToString()
            if (n:find("Repair") or n:find("Cleaning")) and mine(ctx) then BD.RP.at = os.clock() end
        end)
    end)
    -- dropping one item on another (charcoal tablet on a filter, a kit on a gun)
    -- asks GetValid first, then sets the condition the same way
    local c = pcall(RegisterHook, "/Game/JigSInventory/Jigsaw/Widgets/ItemOverItem/JigItemOverItemComp.JigItemOverItemComp_C:GetValid", function()
        if not dnIsHost() then BD.RP.at = os.clock() end
    end)
    local b, e2 = pcall(RegisterHook, BD_JIG .. "ServerFunc_UpdateDurabilityByUID", function(ctx, uid, dur, done)
        if dnIsHost() or os.clock() - BD.RP.at > 0.25 then return end
        local ok, e = pcall(function()
            local j = mine(ctx)
            if not j or done:get() == true then return end
            local g, x, y = bdGuid(uid:get()), dur:get().X, dur:get().Y
            -- condition and its most, both x10, in one number
            local sent = bdForward(dnLocalPC().Pawn, j, { A = BD.RP.TAG, B = g.A, C = g.B,
                D = math.floor(math.max(0, x) * 10 + 0.5) * 10000 + math.min(9999, math.floor(y * 10 + 0.5)) })
            log(("RP: asked the host for condition %.0f on %08X -> %s"):format(x, g.A & 0xffffffff, tostring(sent)))
        end)
        if not ok then log("RP: " .. tostring(e):sub(1, 200)) end
    end)
    log("RP: repair hooks -> " .. tostring(a) .. "/" .. tostring(b) .. "/" .. tostring(c) .. " " .. tostring(e1 or ""):sub(1, 80) .. tostring(e2 or ""):sub(1, 80))
end
BD.RP.rx = function(who, u)
    local jig = who.BP_JigMultiplayer
    for _, it in ipairs(BD.PJ.contents(who)) do
        if it.g.A == u.B and it.g.B == u.C then
            local o = {}
            jig:GetDurability(it.g, o)
            local was, max = tonumber(o.NewDur) or -1, (u.D % 10000) / 10
            local x = math.max(0, math.min(max, (u.D // 10000) / 10))
            local r = {}
            jig:ServerFunc_UpdateDurabilityByUID(it.g, { X = x, Y = max }, r)
            log(("RP: joiner's %s condition %.0f -> %.0f of %.0f: %s"):format(it.path:match("([%w_]+)$") or "?", was, x, max, tostring(r.Updated)))
            return
        end
    end
    log("RP: the joiner's item isn't in their inventory here")
end
-- Scanning a laptop. It tells this machine's own bounty manager to start a quest,
-- and quests only start on the host: a joiner's laptop was used up for nothing.
BD.LS = { TAG = 0x53444C53, tries = 0 }
BD.LS.hook = function()
    if BD.LS.on or BD.LS.tries >= 5 then return end
    BD.LS.tries = BD.LS.tries + 1
    BD.LS.on = pcall(RegisterHook, "/Game/JigSInventory/Jigsaw/Widgets/JContextMenu/JigContextMenuComp.JigContextMenuComp_C:ContextScanLaptop", function()
        if dnIsHost() then return end
        -- without a manager here the game keeps the laptop
        local me = safe(function() return dnLocalPC().Pawn end, nil)
        if not dnValid(me) or not dnValid(safe(function() return FindFirstOf("BP_BountyQuestManager_C") end, nil)) then return end
        log("LS: scanned a laptop, asked the host to start its quest -> " .. tostring(bdForward(me, me.BP_JigMultiplayer, { A = BD.LS.TAG, B = 0, C = 0, D = 0 })))
    end)
    if BD.LS.on or BD.LS.tries == 5 then log("LS: laptop hook -> " .. tostring(BD.LS.on)) end
end
BD.LS.rx = function()
    local m = safe(function() return FindFirstOf("BP_BountyQuestManager_C") end, nil)
    log("LS: a joiner scanned a laptop, started a quest -> " .. tostring(dnValid(m) and pcall(function() m:CallRandomEvent() end)))
end
-- Binoculars. The key asks what's in the binocular slot, from a list only the
-- host has. Answer for a joiner from their own inventory screen.
BD.BN = { SLOT = "Jig.PlayerSlot.Binoculars", ID = "ItemID_28_01CA27D84AF7D1014D9E2E83894C1848" }
BD.BN.hook = function()
    local fn = "/Game/JigSInventory/Jigsaw/Components/BP_JigHelperComp.BP_JigHelperComp_C:GetEquippedInfoBySlot"
    if BD.BN.on or not dnValid(StaticFindObject(fn)) then return end
    BD.BN.on = true
    local ok, err = pcall(RegisterHook, fn, function(ctx, slot, info, eq)
        if dnIsHost() then return end
        local good, e = pcall(function()
            if eq:get() == true or slot:get().TagName:ToString() ~= BD.BN.SLOT then return end
            local me = dnLocalPC().Pawn
            for _, w in ipairs(FindAllOf("JSI_Slot_C") or {}) do
                if dnValid(w) and safe(function() return w.ContainerMother:GetFName():ToString() end, "") == "CBinoculars"
                   and dnValid(safe(function() return w.JigDataAsset end, nil)) and not BD.oldSlot(me, w) then
                    info:get()[BD.BN.ID] = w.JigDataAsset
                    eq:set(true)
                    if not BD.BN.said then BD.BN.said = true; log("BN: told the game my binoculars are equipped") end
                    return
                end
            end
        end)
        if not good and not BD.BN.err then BD.BN.err = true; log("BN: " .. tostring(e):sub(1, 200)) end
    end)
    log("BN: binocular hook -> " .. tostring(ok) .. (ok and "" or " " .. tostring(err):sub(1, 120)))
end
BD.addRx = function(who, u)
    local da, n = BD.daByHash(u.B), math.max(1, math.min(100, u.C))
    if not dnValid(da) then log(("PJ: can't find the item a joiner made (hash %d)"):format(u.B)); return end
    BD.HV.asked = BD.HV.asked or {}
    BD.HV.asked[bdPath(da)] = os.clock()
    local got = BD.PJ.giveBack(who, { { da = da, n = n } })
    log(("PJ: joiner made %s x%d -> %s"):format(bdPath(da):match("([%w_]+)$") or "?", n, got > 0 and BD.PJ.gave or "FAILED"))
end
-- Lockpicks, and other items the game counts or uses up by kind. It looks in
-- MainJigContainers, which only the host has: a joiner's lockpick screen said 0
-- and the pick wouldn't move, and an item used up this way never left them.
-- Answer from the joiner's own inventory, and have the host take the item.
BD.OWN = { ui = "/Game/UI/Lockpick/LockpickUI.LockpickUI_C:",
           pick = "/Game/Inventory/Items/DataAssets/Other/DA_Lockpick.DA_Lockpick" }
BD.OWN.find = function(want)
    local me = safe(function() return dnLocalPC().Pawn end, nil)
    local n, seen, list = 0, {}, {}
    if not dnValid(me) then return 0, list end
    for _, w in ipairs(safe(function() return FindAllOf("JSI_Slot_C") end, nil) or {}) do
        if dnValid(w) and safe(function() return w.JigDataAsset:GetAddress() end, 0) == want
           and dnValid(safe(function() return w.ContainerMother end, nil)) and not BD.oldSlot(me, w)
           -- MainContainer: a crate or shop that's open, not the player
           and safe(function() return w.ContainerMother:GetFName():ToString() end, "") ~= "MainContainer" then
            local o = {}
            if pcall(function() w:GetUniqueID(o) end) then
                local g = bdGuid(o)
                local k = g.A .. "," .. g.B .. "," .. g.C .. "," .. g.D
                if not seen[k] then
                    seen[k] = true
                    local c = math.max(1, tonumber(w.ItemCount) or 1)
                    n = n + c
                    list[#list + 1] = { id = g, n = c }
                end
            end
        end
    end
    return n, list
end
BD.OWN.picks = function()
    local t = os.clock()
    if not BD.OWN.at or t - BD.OWN.at > 0.4 then
        BD.OWN.at = t
        BD.OWN.n = BD.OWN.find(safe(function() return StaticFindObject(BD.OWN.pick):GetAddress() end, 0))
    end
    return BD.OWN.n or 0
end
-- The map asks "is a GPS equipped" the same way, so a joiner's map never
-- showed where they are and they couldn't put markers on it.
BD.OWN.gps = function()
    local t = os.clock()
    if BD.OWN.gpsAt and t - BD.OWN.gpsAt < 0.5 then return BD.OWN.gpsOn end
    BD.OWN.gpsAt, BD.OWN.gpsOn = t, false
    local me = safe(function() return dnLocalPC().Pawn end, nil)
    for _, w in ipairs(dnValid(me) and safe(function() return FindAllOf("JSI_Slot_C") end, nil) or {}) do
        if dnValid(w) and safe(function() return w.ContainerMother:GetFName():ToString() end, "") == "CGPS"
           and dnValid(safe(function() return w.JigDataAsset end, nil)) and not BD.oldSlot(me, w) then BD.OWN.gpsOn = true; break end
    end
    return BD.OWN.gpsOn
end
-- Map markers. A joiner's double-click makes one on the host, but only the
-- host's map got it, and the joiner only hears of actors close to them. So
-- both players see each other's markers, and either can remove one.
BD.MK = { TAG = 0x53444D4B, done = {}, W = "/Game/Blueprints/MinimapSystem/Blueprints/Widget/Markers/W_PlayerMarker.W_PlayerMarker_C:OnMouseButtonDoubleClick" }
BD.MK.tick = function(me)
    local host = dnIsHost()
    local mm = safe(function() return me.MinimapSystemComponent end, nil)
    local mw = dnValid(mm) and safe(function() return mm.MapWidget end, nil)
    for _, a in ipairs(safe(function() return FindAllOf("BP_PlayerMarker_C") end, nil) or {}) do
        if BD.here(a) then
            if host then
                if safe(function() return a.bAlwaysRelevant end, true) == false then
                    pcall(function() a.bAlwaysRelevant = true; a:ForceNetUpdate() end)
                end
            elseif dnValid(mw) and BD.MK.done[a:GetAddress()] ~= mw:GetAddress() then
                BD.MK.done[a:GetAddress()] = mw:GetAddress()
                -- its own looks don't travel: use the ones picked on this map
                local ok = pcall(function() mm["Add Player Marker"](mm, mm.DefaultPlayerMarkerData, a, {}) end)
                log("MAP: put a marker on my map -> " .. tostring(ok))
            end
        end
    end
    if host then return end
    for _, w in ipairs(safe(function() return FindAllOf("W_PlayerMarker_C") end, nil) or {}) do   -- the host removed it
        if dnValid(w) and not BD.here(safe(function() return w["Target Actor"] end, nil)) then pcall(function() w:RemoveFromParent() end) end
    end
    if BD.MK.hooked or not dnValid(StaticFindObject(BD.MK.W)) then return end
    BD.MK.hooked = true
    local ok = pcall(RegisterHook, BD.MK.W, function(ctx)
        pcall(function()
            local w = ctx:get()
            local a = w["Target Actor"]
            if not dnValid(a) then return end
            local l = a:K2_GetActorLocation()
            local my = dnLocalPC().Pawn
            pcall(function() my.MinimapSystemComponent["Remove Player Marker"](my.MinimapSystemComponent, a) end)
            pcall(function() w:RemoveFromParent() end)
            log("MAP: removed a marker, told the host -> " .. tostring(bdForward(my, my.BP_JigMultiplayer, { A = BD.MK.TAG, B = 0, C = bdI32(l.X), D = bdI32(l.Y) })))
        end)
    end)
    log("MAP: marker hook -> " .. tostring(ok))
end
BD.MK.rx = function(u)
    local mm = safe(function() return dnLocalPC().Pawn.MinimapSystemComponent end, nil)
    for _, a in ipairs(safe(function() return FindAllOf("BP_PlayerMarker_C") end, nil) or {}) do
        local l = BD.here(a) and safe(function() return a:K2_GetActorLocation() end, nil)
        if l and math.abs(l.X - u.C) < 50 and math.abs(l.Y - u.D) < 50 then
            if dnValid(mm) then pcall(function() mm["Remove Player Marker"](mm, a) end) end
            if BD.here(a) then pcall(function() a:K2_DestroyActor() end) end
            log("MAP: a joiner removed a marker")
            return
        end
    end
end
BD.OWN.hook = function()
    if not BD.OWN.gpsOk and dnValid(StaticFindObject("/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C:IsGPSEquipped?")) then
        BD.OWN.gpsOk = true
        local ok, err = pcall(RegisterHook, "/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C:IsGPSEquipped?", function(ctx, on)
            if dnIsHost() then return end
            pcall(function()
                if on:get() == true or not BD.OWN.gps() then return end
                on:set(true)
                if not BD.OWN.gpsLog then BD.OWN.gpsLog = true; log("OWN: told the map that a GPS is equipped") end
            end)
        end)
        log("OWN: GPS hook -> " .. tostring(ok) .. " " .. tostring(err or ""):sub(1, 100))
    end
    if not BD.OWN.uiOk and dnValid(StaticFindObject(BD.OWN.ui .. "GetLockpickAmount")) then
        BD.OWN.uiOk = true
        local ok, err = pcall(RegisterHook, BD.OWN.ui .. "GetLockpickAmount", function(ctx, num)
            if dnIsHost() then return end
            local good, e = pcall(function()
                local w, n = ctx:get(), BD.OWN.picks()
                if type(num:get()) == "number" then num:set(n) end
                local key = w:GetAddress() .. ":" .. n
                if BD.OWN.shown == key then return end
                BD.OWN.shown = key
                -- keep the game's own words (its language), change the number
                local was = w.LockpickTxt:GetText():ToString()
                w.LockpickTxt:SetText(FText((was:gsub("%d+", tostring(n), 1))))
                log("OWN: lockpick screen: " .. n .. " lockpicks")
            end)
            if not good and not BD.OWN.err then BD.OWN.err = true; log("OWN: lockpicks " .. tostring(e):sub(1, 200)) end
        end)
        log("OWN: lockpick hook -> " .. tostring(ok) .. (ok and "" or " " .. tostring(err):sub(1, 120)))
    end
    if BD.OWN.useOk or not dnValid(StaticFindObject(BD_JIG .. "ServerFindThenConsumeByItemID")) then return end
    BD.OWN.useOk = true
    local ok, err = pcall(RegisterHook, BD_JIG .. "ServerFindThenConsumeByItemID", function(ctx, item, count, res)
        if dnIsHost() then return end
        local good, e = pcall(function()
            local jig, da, left = ctx:get(), item:get(), math.max(1, tonumber(count:get()) or 1)
            local mine = safe(function() return dnLocalPC().Pawn.BP_JigMultiplayer end, nil)
            if res:get() or not (dnValid(mine) and dnValid(da)) or mine:GetAddress() ~= jig:GetAddress() then return end
            local n, list = BD.OWN.find(da:GetAddress())
            local want = left
            if n < want then return end
            for _, it in ipairs(list) do
                if left <= 0 then break end
                local c = math.min(left, it.n)
                mine:SERVER_RequestConsumeItem(mine, it.id, c, "")
                left = left - c
            end
            res:set(true)
            BD.OWN.at = nil
            BD.OWN.used, BD.OWN.usedAt = bdPath(da):match("([%w_]+)$"), os.clock()
            log(("OWN: used %s x%d, asked the host to take it"):format(bdPath(da):match("([%w_]+)$") or "?", want))
        end)
        if not good then log("OWN: use " .. tostring(e):sub(1, 200)) end
    end)
    log("OWN: item use hook -> " .. tostring(ok) .. (ok and "" or " " .. tostring(err):sub(1, 120)))
end
-- A trader's shop opens when the talk ends. On a joiner the host's "talk over"
-- arrives after that and puts the mouse back in the game: the shop was open, but
-- there was no pointer and the mouse turned the camera.
BD.shopMouse = function()
    local pc = dnLocalPC()
    local inv = safe(function() return pc.Pawn.BP_JigMultiplayer.InventoryWidgetRef end, nil)
    if dnIsHost() or not dnValid(inv) or not inv:IsInViewport() or pc.bShowMouseCursor then return end
    local lib = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    local ok, e = pcall(function() lib:SetInputMode_GameAndUIEx(pc, inv, 0, false, false) end)
    pc.bShowMouseCursor = true
    log("NPC: the shop had no mouse pointer, put it back -> " .. tostring(ok) .. " " .. tostring(e or ""):sub(1, 120))
end
-- Looping montages: guns that load round by round (shotgun, bolt action, revolver,
-- grenade launcher), sitting in a car, sitting on the floor. The game shows them
-- to the other player with Svr_Montage, but ends them with StopAnimMontage, which
-- only runs on the player's own PC, so the other screen loops them until the
-- weapon is changed. When mine is over, send Svr_Montage without a montage and
-- with a marker speed; the other PC stops the loop it is still showing.
BD.RL = { MARK = 0.0123, n = 0 }
BD.RL.name = function(m) return dnValid(m) and safe(function() return m:GetFName():ToString() end, "") or "" end
BD.RL.playing = function(p) return safe(function() return p.Mesh:GetAnimInstance():GetCurrentActiveMontage() end, nil) end
BD.RL.loops = function(n) return n:find("eload") or n:find("^Chr_Sit") end
BD.RL.watch = function(p, id)
    gameDelay(150, function()
        if BD.RL.id ~= id or not dnValid(p) then return end
        if BD.RL.loops(BD.RL.name(BD.RL.playing(p))) then return BD.RL.watch(p, id) end
        -- the call can get lost, so say it three times
        for _, t in ipairs({ 1, 300, 1000 }) do
            gameDelay(t, function()
                if BD.RL.id ~= id or not dnValid(p) then return end
                local ok, e = pcall(function() p:Svr_Montage(nil, BD.RL.MARK, false) end)
                if not ok and not BD.RL.err then BD.RL.err = true; log("RL: " .. tostring(e):sub(1, 160)) end
            end)
        end
    end)
end
BD.RL.hook = function()
    local path = "/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C:MC_Montage"
    if BD.RL.ok or not dnValid(StaticFindObject(path)) then return end
    BD.RL.ok = true
    local ok, e = pcall(RegisterHook, path, function(ctx, montage, rate)
        local p = safe(function() return ctx:get() end, nil)
        if not dnValid(p) then return end
        local mark = math.abs((tonumber(safe(function() return rate:get() end, 1)) or 1) - BD.RL.MARK) < 0.0001
        if p:IsLocallyControlled() then
            if mark then return end
            BD.RL.id = (BD.RL.id or 0) + 1   -- anything newer makes the old stop pointless
            if BD.RL.loops(BD.RL.name(safe(function() return montage:get() end, nil))) then BD.RL.watch(p, BD.RL.id) end
        elseif mark then
            local m = BD.RL.playing(p)
            local n = BD.RL.name(m)
            if not BD.RL.loops(n) then return end
            p:StopAnimMontage(m)
            BD.RL.n = BD.RL.n + 1
            if BD.RL.n <= 3 then log("RL: stopped the other player's leftover " .. n) end
        end
    end)
    log("RL: loop hook -> " .. tostring(ok) .. (ok and "" or " " .. tostring(e):sub(1, 120)))
end
-- The Geiger counter. The host's game starts one for a joiner's body as well and
-- plays it to the host; the call that stops it goes to the joiner, who has none.
-- So the host heard it for good once a joiner had been in radiation (Mekutama),
-- and the joiner never did. Silence it here (stopped, it would start again with
-- the next dose) and start the joiner's own there.
-- Walking out of a radiation zone stops it on the joiner's own game only (walking
-- in is sent to the host, walking out isn't). The host went on irradiating them
-- down to 0 and then hurt them, until they logged in again. So tell the host.
BD.GC = { TAG = 0x53445244, RC = "/Game/Blueprints/Components/RadiationComponent.RadiationComponent_C", CUE = "/Game/Audio/Geiger_Counter_Sound_Cue.Geiger_Counter_Sound_Cue" }
BD.GC.tick = function()
    if not dnIsHost() then
        if not BD.GC.on and dnValid(StaticFindObject(BD.GC.RC .. ":UpdateGeiger")) then
            BD.GC.on = pcall(RegisterHook, BD.GC.RC .. ":UpdateGeiger", function(ctx)
                local c = ctx:get()
                gameDelay(1, function() local ok, e = pcall(BD.GC.mine, c); if not ok and not BD.GC.err then BD.GC.err = true; log("GC: " .. tostring(e):sub(1, 200)) end end)
            end)
            local a = pcall(RegisterHook, BD.GC.RC .. ":StopRadiation", function(ctx)
                if dnIsHost() then return end
                local c = ctx:get()
                gameDelay(1, function() pcall(function()
                    -- the game also calls this while it closes the world (the host left):
                    -- by now the component is gone, and asking it crashed the joiner
                    local me = dnLocalPC().Pawn
                    if not (dnValid(c) and dnValid(me)) then return end
                    local o = c:GetOwner()
                    if not dnValid(o) or o:GetAddress() ~= me:GetAddress() then return end
                    local sent = bdForward(me, me.BP_JigMultiplayer, { A = BD.GC.TAG, B = 1, C = 0, D = 0 })
                    log("GC: I left the radiation, told the host -> " .. tostring(sent))
                end) end)
            end)
            -- what the host says it is: the component's own number comes late here
            local b = pcall(RegisterHook, "/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C:Client_UpdateRadiationUI", function(_, v)
                pcall(function() BD.GC.rad = tonumber(v:get()) or BD.GC.rad end)
            end)
            log(("GC: geiger hook -> %s/%s/%s"):format(tostring(BD.GC.on), tostring(a), tostring(b)))
        end
        return
    end
    for _, p in ipairs(livePlayers(3)) do
        if dnValid(p) and not safe(function() return p:IsLocallyControlled() end, true) then
            local g = safe(function() return p.RadiationComponent.Geiger end, nil)
            if dnValid(g) and BD.GC.quiet ~= g:GetAddress() then
                BD.GC.quiet = g:GetAddress()
                local ok = pcall(function() g:SetPaused(true) end)
                BD.GC.n = (BD.GC.n or 0) + 1
                if BD.GC.n <= 3 then log("GC: a joiner's geiger counter was playing here, silenced -> " .. tostring(ok)) end
            end
        end
    end
end
BD.GC.mine = function(c)
    if not dnValid(c) then return end
    local v = math.max(0.05, math.min(1, (100 - (BD.GC.rad or tonumber(c.CurrentRadiation) or 0)) / 100))
    if dnValid(c.Geiger) then c.Geiger:SetVolumeMultiplier(v); return end
    local me = safe(function() return dnLocalPC().Pawn end, nil)
    if not dnValid(me) or c:GetOwner():GetAddress() ~= me:GetAddress() then return end
    local cue = BD.PJ.asset(BD.GC.CUE)
    if not cue or StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"):GetConsoleVariableBoolValue("Character.GeigerSound") == false then return end
    c.Geiger = StaticFindObject("/Script/Engine.Default__GameplayStatics"):SpawnSound2D(me, cue, v, 1.0, 0.0, nil, false, true)
    BD.GC.n = (BD.GC.n or 0) + 1
    if BD.GC.n <= 3 then log("GC: my geiger counter started -> " .. tostring(dnValid(c.Geiger))) end
end
BD.gearTick = function()
    pcall(CS.bigMsg)
    pcall(BD.GC.tick)
    pcall(BD.PU.hook)
    BD.PU.tk = (BD.PU.tk or 0) + 1
    if BD.PU.tk % 5 == 1 then pcall(BD.PU.kids) end
    pcall(BD.HV.hook)
    pcall(BD.vehTopHook); pcall(BD.NV.hook); pcall(BD.ON.hook); pcall(BD.LZ.hook); pcall(BD.LAB.hook); pcall(BD.IW.hook); pcall(BD.GR.tick)
    pcall(BD.RL.hook)
    if dnIsHost() then pcall(BD.MK.tick); return end
    if not BD.talkOver then
        BD.talkOver = true
        local ok = pcall(RegisterHook, "/Script/Narrative.NarrativeComponent:ClientExitDialogue", function()
            for _, t in ipairs({ 30, 200, 600 }) do gameDelay(t, function() pcall(BD.shopMouse) end) end
        end)
        log("NPC: talk-over hook -> " .. tostring(ok))
    end
    BD.OWN.hook()
    pcall(BD.NT.hook); pcall(BD.LS.hook); pcall(BD.RP.hook); pcall(BD.BN.hook)
    pcall(BD.placeTick)
    pcall(BD.moveTick)
    BD.twinN = (BD.twinN or 0) + 1
    if BD.twinN % 3 == 0 then pcall(BD.twinSweep) end
    if not BD.addHooked and dnValid(StaticFindObject(BD_JIG .. "JigTryAddItemSomewhere")) then
        BD.addHooked = true
        local ok, err = pcall(RegisterHook, BD_JIG .. "JigTryAddItemSomewhere", function(_, comp, item, count)
            local j, d = safe(function() return comp:get() end, nil), safe(function() return item:get() end, nil)
            local n, t = tonumber(safe(function() return count:get() end, 1)) or 1, os.clock()
            gameDelay(100, function()
                local good, e = pcall(BD.addedHere, j, d, math.max(1, n), t)
                if not good then log("PJ: " .. tostring(e):sub(1, 200)) end
            end)
        end)
        local okn = pcall(NotifyOnNewObject, "/Game/JigSInventory/Jigsaw/Widgets/JSI_Slot.JSI_Slot_C", function(o)
            local now = os.clock()
            BD.bornN = (BD.bornN or 0) + 1
            if BD.bornN % 500 == 0 then for a, b in pairs(BD.born) do if now - b > 5 then BD.born[a] = nil end end end
            BD.born[o:GetAddress()] = now
        end)
        ok = ok and okn
        log("PJ: own-inventory hook -> " .. tostring(ok) .. " " .. tostring(err or ""):sub(1, 100))
    end
    local pc = dnLocalPC()
    local me = pc and safe(function() return pc.Pawn end, nil)
    if not (dnValid(me) and className(me) == "BP_PlayerCharacter_C") then return end
    pcall(BD.PU.prompt, me)
    pcall(BD.MK.tick, me)
    if not BD.durHooked and dnValid(StaticFindObject(BD_JIG .. "GetDurability")) then
        BD.durHooked = true
        local ok, err = pcall(RegisterHook, BD_JIG .. "GetDurability", function(ctx, uid, dur)
            if dnIsHost() then return end
            local okH, errH = pcall(function()
                if (tonumber(dur:get()) or 0) > 0 then return end
                local jig = ctx:get()
                local o = jig:GetOwner()
                if not dnValid(o) or className(o) ~= "BP_PlayerCharacter_C" then return end
                local d = BD.condition(o, bdGuid(uid:get()))
                BD.durLast = d
                BD.durN = (BD.durN or 0) + 1
                if BD.durN <= 3 then log("WPN: weapon condition from the joiner's inventory: " .. tostring(d)) end
                if d then dur:set(d) end
            end)
            if not okH and not BD.durErr then BD.durErr = true; log("WPN: condition error " .. tostring(errH):sub(1, 160)) end
        end)
        log("WPN: weapon condition hook -> " .. tostring(ok) .. (ok and "" or " " .. tostring(err):sub(1, 120)))
    end
    local mm = safe(function() return me.MinimapSystemComponent end, nil)
    local key = dnValid(mm) and mm:GetAddress()
    if key and BD.mapFor ~= key and not dnValid(safe(function() return mm.MapWidget end, nil)) then
        BD.mapFor = key
        local ok = pcall(function() mm:Event_ConstructMap() end)
        log("WPN: made the joiner's map -> " .. tostring(ok and dnValid(safe(function() return mm.MapWidget end, nil))))
    end
end
gameLoop(1000, function() pcall(BD.gearTick) end)
gameLoop(150, function()
    pcall(BD.SC.tick)
    local ok, err = pcall(BD.LT.tick)
    if not ok and not BD.LT.err then BD.LT.err = true; log("LT: " .. tostring(err):sub(1, 200)) end
end)
-- A joiner's weapons. Two things are wrong with them:
-- * The joiner's own copy of the weapon in their hand keeps its collision (the
--   host's copies have it off), so the game's wall check finds the gun itself
--   in front of the muzzle: "weapon muzzle blocked", and it won't fire.
-- * Damage is worked out on the host, and FindStat (guns and melee) looks the
--   weapon up in the inventory window of player 0 - the host. A joiner's
--   weapon isn't in it, so every stat was "not found" and each hit did 1
--   damage. The joiner knows the numbers (they're rolled per item), so it
--   sends them, and the host answers FindStat with them.
BD.WSTAT = 0x53445753
BD.WS = { tags = { "FirearmDamage", "MeleeDamage", "DamageFallOff", "CriticalHitChance", "CriticalHitMultiplier", "StaminaDrain" },
          got = {}, sent = {}, off = {}, hooked = {} }
BD.WS.cls = {
    "/Game/Inventory/Items/Pickups/Weapons/Firearms/BP_FirearmPickup.BP_FirearmPickup_C",
    "/Game/Inventory/Items/Pickups/Weapons/Melee/BP_MeleePickup.BP_MeleePickup_C",
}
BD.wstatRx = function(who, u)
    local tag = BD.WS.tags[u.B]
    if not tag then return end
    local k = who:GetAddress()
    local t = BD.WS.got[k] or {}
    BD.WS.got[k] = t
    t[u.D] = t[u.D] or {}
    if t[u.D][tag] == nil then log(("WPN: joiner's weapon %s = %.1f"):format(tag, u.C / 1000)) end
    t[u.D][tag] = u.C / 1000
end
-- joiner: the numbers on the item in the equipment window. FindStat finds a
-- gun only once it has been fired, so the first shot would still do 1 damage.
BD.WS.slotStats = function(me, w)
    local da = safe(function() return w.BP_JigPickupComponent.ItemDataAsset:GetAddress() end, nil)
    if not da then return {} end
    local out = {}
    for _, q in ipairs(safe(function() return FindAllOf("JSI_Slot_C") end, nil) or {}) do
        if dnValid(q) and safe(function() return q.JigDataAsset:GetAddress() end, 0) == da and not BD.oldSlot(me, q) then
            local worn = (safe(function() return q.ContainerMother:GetFName():ToString() end, "") or ""):find("^C%u") ~= nil
            local got = {}
            pcall(function()
                local st = q.ItemStats
                for i = 1, #st do
                    local n = st[i]["STAT_NAME_13_8D9D8D5D48A145FB1BAD6E98C69D0A10"].TagName:ToString():gsub("^Jig%.Stat%.", "")
                    got[n] = tonumber(st[i]["MaxValue_8_04A5809A498E900862BCCA9A6E412BD7"])
                end
            end)
            if next(got) and (worn or not next(out)) then out = got end
            if worn and next(got) then break end
        end
    end
    return out
end
-- host: runs after FindStat; the parameters are the tag, found, min, max
BD.WS.answer = function(ctx, tag, found, lo, hi)
    if not dnIsHost() then return end
    BD.WS.copyAt = nil
    local w = ctx:get()
    local o = safe(function() return w:GetOwner() end, nil)
    if not dnValid(o) or className(o) ~= "BP_PlayerCharacter_C" or safe(function() return o:IsLocallyControlled() end, true) then return end
    BD.WS.copyAt = os.clock()   -- maybe the host's copy of a joiner's swing (see BD.INF.hook)
    local t = BD.WS.got[o:GetAddress()]
    t = t and t[bdHash(className(w))]
    local v = t and t[(tag:get().TagName:ToString():gsub("^Jig%.Stat%.", ""))]
    if v then found:set(true); lo:set(v); hi:set(v) end
end
-- joiner: what they wear (backpack, guns on the back, knife) is solid too in
-- their own game, and the wall check finds it: with a big backpack just put on
-- and a gun in hand, aiming said "weapon muzzle blocked" in the open.
BD.WS.worn = function(me)
    local at = {}
    me:GetAttachedActors(at, true, false)
    for _, v in pairs(at) do
        local o = safe(function() return v:get() end, v)
        local root = dnValid(o) and className(o):find("Pickup_C$") and safe(function() return o:K2_GetRootComponent() end, nil)
        if root and dnValid(root) and (safe(function() return root:GetCollisionEnabled() end, 0) or 0) ~= 0 then
            local ok = pcall(function() root:SetCollisionEnabled(0) end)
            BD.WS.wornN = (BD.WS.wornN or 0) + 1
            if BD.WS.wornN <= 12 then log(("WPN: %s on my body can't block my gun now -> %s"):format(className(o), tostring(ok))) end
        end
    end
end
-- joiner: still blocked while aiming? Write down by what (the game's own line,
-- from the gun's ShootingPoint to its Muzzle), so a player's log has the answer
BD.WS.why = function(me, w)
    if (BD.WS.whyN or 0) >= 15 or not (me["IsADS?"] and me["PlayerNearWall?"]) then return end
    local r = w:K2_GetRootComponent()
    local a, b, hit = r:GetSocketLocation(FName("ShootingPoint")), r:GetSocketLocation(FName("Muzzle")), {}
    local f = me:GetControlRotation()
    local y, q = math.rad(f.Yaw), math.rad(f.Pitch)
    local res = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"):LineTraceSingleForObjects(me, { X = a.X, Y = a.Y, Z = a.Z },
        { X = b.X + math.cos(y) * math.cos(q), Y = b.Y + math.sin(y) * math.cos(q), Z = b.Z + math.sin(q) }, { 0, 1, 4 }, false, {}, 0, hit, true,
        { R = 1.0, G = 0.0, B = 0.0, A = 1.0 }, { R = 0.0, G = 1.0, B = 0.0, A = 1.0 }, 0.0)
    local c = res and safe(function() return hit.Component:Get() end, nil)
    local o = c and dnValid(c) and safe(function() return c:GetOwner() end, nil)
    local what = not res and "nothing" or ((o and dnValid(o) and className(o) or "?") .. "." .. (c and dnValid(c) and c:GetFName():ToString() or "?"))
    local sig = className(w) .. what
    if sig == BD.WS.whySig then return end
    BD.WS.whySig, BD.WS.whyN = sig, (BD.WS.whyN or 0) + 1
    log(("WPN: aiming %s (%s) is blocked by %s"):format(className(w), safe(function() return w:GetAttachParentSocketName():ToString() end, "?"), what))
end
BD.WS.tick = function()
    for _, p in ipairs(BD.WS.cls) do
        if not BD.WS.hooked[p] and dnValid(StaticFindObject(p)) then
            BD.WS.hooked[p] = true
            local ok, err = pcall(RegisterHook, p .. ":FindStat", function(ctx, tag, found, lo, hi)
                local good, e = pcall(BD.WS.answer, ctx, tag, found, lo, hi)
                if not good and not BD.WS.err then BD.WS.err = true; log("WPN: stat error " .. tostring(e):sub(1, 160)) end
            end)
            if p:find("Melee") then
                for _, f in ipairs({ "HitBody", "HitHead" }) do
                    pcall(RegisterHook, p .. ":" .. f, function(ctx, victim)
                        local good, e = pcall(BD.WS.meleeHit, ctx, victim)
                        if not good and not BD.WS.merr then BD.WS.merr = true; log("WPN: melee error " .. tostring(e):sub(1, 160)) end
                    end)
                end
                -- the final damage (crit, stealth, wear counted in), worked out just before the hit
                pcall(RegisterHook, p .. ":DamageCalc", function(ctx, dmg, power, head, target, final)
                    if not dnIsHost() then BD.WS.mdmg = tonumber(safe(function() return final:get() end, nil)) end
                end)
            end
            if p:find("Firearm") then
                pcall(RegisterHook, p .. ":MC_WeaponEffects", function(ctx)
                    local good, e = pcall(BD.WS.shot, ctx)
                    if not good and not BD.WS.serr then BD.WS.serr = true; log("WPN: shot sound error " .. tostring(e):sub(1, 160)) end
                end)
            end
            log(("WPN: stats hook %s -> %s %s"):format(p:match("([%w_]+)$"), tostring(ok), ok and "" or tostring(err):sub(1, 120)))
        end
    end
    if dnIsHost() then return end
    local pc = dnLocalPC()
    local me = pc and safe(function() return pc.Pawn end, nil)
    if not (dnValid(me) and className(me) == "BP_PlayerCharacter_C") then return end
    local good, e = pcall(BD.WS.worn, me)
    if not good and not BD.WS.wornErr then BD.WS.wornErr = true; log("WPN: worn error " .. tostring(e):sub(1, 160)) end
    local a = {}
    if not pcall(function() me:GetCurrentActiveWeapon(a) end) then return end
    local w = a.EquippedWeapon
    if not dnValid(w) then return end
    good, e = pcall(BD.WS.why, me, w)
    if not good and not BD.WS.whyErr then BD.WS.whyErr = true; log("WPN: blocked-by error " .. tostring(e):sub(1, 160)) end
    local root = safe(function() return w:K2_GetRootComponent() end, nil)
    if dnValid(root) and (safe(function() return root:GetCollisionEnabled() end, 0) or 0) ~= 0 then
        local ok = pcall(function() root:SetCollisionEnabled(0) end)
        BD.WS.offN = (BD.WS.offN or 0) + 1
        if BD.WS.offN <= 3 then log(("WPN: %s was in the way of its own muzzle, collision off -> %s"):format(className(w), tostring(ok))) end
    end
    local gun = false
    for _, p in ipairs(BD.WS.cls) do
        local c = StaticFindObject(p)
        if dnValid(c) and safe(function() return w:IsA(c) end, false) then gun = true end
    end
    if not gun then return end
    -- send new numbers at once, and all of them again every 10 s (the host
    -- forgets them when the joiner gets a new body)
    local now, h = os.time(), bdHash(className(w))
    local again = BD.WS.for_ ~= w:GetAddress() or BD.WS.body ~= me:GetAddress() or now - (BD.WS.at or 0) >= 10
    if again then BD.WS.sent = {}; BD.WS.for_, BD.WS.body, BD.WS.at = w:GetAddress(), me:GetAddress(), now end
    local nf, slot = 0, nil
    for i, tag in ipairs(BD.WS.tags) do
        local r1, r2, r3 = {}, {}, {}
        if pcall(function() w:FindStat({ TagName = FName("Jig.Stat." .. tag) }, r1, r2, r3) end) then
            local v = r1.Found == true and tonumber(r3.MaxValue or r3.MaxStat)
            if not v and BD.WS.sent[i] == nil then   -- looked up once per weapon, then every 10 s
                if not slot then slot = again and BD.WS.slotStats(me, w) or {} end
                v = slot[tag]
            end
            if v and BD.WS.sent[i] ~= v then
                if bdForward(me, me.BP_JigMultiplayer, { A = BD.WSTAT, B = i, C = math.floor(v * 1000 + 0.5), D = h }) then BD.WS.sent[i] = v; nf = nf + 1 end
            end
        end
    end
    if not next(BD.WS.sent) then BD.WS.at = now - 8 end   -- nothing yet: try again in 2 s
    if BD.WS.said ~= w:GetAddress() .. (next(BD.WS.sent) and "y" or "n") then
        BD.WS.said = w:GetAddress() .. (next(BD.WS.sent) and "y" or "n")
        BD.WS.saidN = (BD.WS.saidN or 0) + 1
        if BD.WS.saidN <= 12 then log(("WPN: stats of %s -> %d sent"):format(className(w), nf)) end
    end
end
-- Melee is swept on both machines, but only the host's sweep does damage, and
-- over a real connection the host's copy of the swing often doesn't sweep at
-- all: the joiner's blade went through zombies. The joiner's own game knows
-- what it hit and for how much, so it tells the host.
--   B = damage * 10 * 1000 + class hash % 1000, C/D = where the victim stands
BD.MHIT = 0x53444D48
BD.WS.meleeHit = function(ctx, victim)
    if dnIsHost() then return end
    local w = ctx:get()
    local me = safe(function() return w:GetOwner() end, nil)
    if not dnValid(me) or className(me) ~= "BP_PlayerCharacter_C" or not safe(function() return me:IsLocallyControlled() end, false) then return end
    local v = safe(function() return victim:get() end, nil)
    local d = BD.WS.mdmg or 0
    BD.WS.mdmg = nil
    if not dnValid(v) or d <= 0 then return end
    local l = v:K2_GetActorLocation()
    local ok = bdForward(me, me.BP_JigMultiplayer, { A = BD.MHIT, B = math.floor(math.min(d, 9999) * 10 + 0.5) * 1000 + bdHash(className(v)) % 1000, C = bdI32(l.X), D = bdI32(l.Y) })
    BD.WS.mhN = (BD.WS.mhN or 0) + 1
    if BD.WS.mhN <= 3 then log(("WPN: my melee hit on %s for %.0f -> host %s"):format(className(v), d, tostring(ok))) end
end
BD.WS.meleeRx = function(who, u)
    local d, h = (u.B // 1000) / 10, u.B % 1000
    local wl = who:K2_GetActorLocation()
    local best, bd = nil, 400 * 400
    for _, c in ipairs(safe(function() return FindAllOf("Character") end, nil) or {}) do
        if dnValid(c) and bdHash(className(c)) % 1000 == h and c:GetAddress() ~= who:GetAddress() then
            local l = c:K2_GetActorLocation()
            local r = (l.X - u.C)^2 + (l.Y - u.D)^2
            if r < bd and (l.X - wl.X)^2 + (l.Y - wl.Y)^2 < 800 * 800 then best, bd = c, r end
        end
    end
    if best then
        BD.WS.mhNow = true
        pcall(function() StaticFindObject("/Script/Engine.Default__GameplayStatics"):ApplyDamage(best, d, nil, who, StaticFindObject("/Script/Engine.DamageType")) end)
        BD.WS.mhNow = false
    end
    BD.WS.mrN = (BD.WS.mrN or 0) + 1
    if BD.WS.mrN <= 3 then log(("WPN: joiner's melee hit for %.0f -> %s"):format(d, best and className(best) or "nobody there")) end
end
-- host: is this damage from the host's own copy of a joiner's melee swing?
DN.meleeCopy = function(causer)
    if BD.WS.mhNow then return false end
    local a = causer and safe(function() return causer:get() end, nil)
    local cls = StaticFindObject(BD.WS.cls[2])
    if not dnValid(cls) then return false end
    for _ = 1, 3 do
        if not dnValid(a) then return false end
        if className(a) == "BP_PlayerCharacter_C" then
            if a:IsLocallyControlled() then return false end
            local t = {}
            a:GetCurrentActiveWeapon(t)
            local w = t.EquippedWeapon
            return dnValid(w) and w:IsA(cls)
        end
        if not a:IsA(cls) then return false end   -- a grenade or a car, not the blade
        a = safe(function() return a:GetOwner() end, nil)
    end
    return false
end
-- Infestations (the growths you destroy). Nothing about them is replicated:
-- each machine has its own copy with its own health. A joiner's hits only
-- counted on the joiner's copy, and hitting it made that copy send out waves of
-- zombies that existed for the joiner alone. The host's copies are the real
-- ones now: the joiner's hits go to the host, health and "destroyed" come back.
--   to the host: A = "SDIF", B = key, C = damage * 10
--   to the joiner: oxygen carrier k = K, value = key * 100 + health (0 =
--   destroyed, 1..98 = share of full, 99 = untouched)
BD.INF = { TAG = 0x53444946, K = 89, sent = {}, want = {}, hooked = false, n = 0 }
BD.INF.key = function(a)
    local l = a:K2_GetActorLocation()
    return bdHash(("%d,%d,%d"):format(math.floor(l.X / 10 + 0.5), math.floor(l.Y / 10 + 0.5), math.floor(l.Z / 10 + 0.5))) % 9973
end
BD.INF.all = function()
    local out = {}
    for _, a in ipairs(safe(function() return FindAllOf("BP_Infestation_C") end, nil) or {}) do
        if dnValid(a) and CS.inPlayWorld(a) then out[#out + 1] = a end
    end
    return out
end
BD.INF.find = function(key)
    for _, a in ipairs(BD.INF.all()) do if BD.INF.key(a) == key then return a end end
end
BD.INF.hook = function()
    local base = "/Game/Infestation/BP_Infestation.BP_Infestation_C"
    if BD.INF.hooked or not dnValid(StaticFindObject(base)) then return end
    local ok, e = pcall(RegisterHook, base .. ":Damage_Object", function(ctx, dmg, causer)
        local a = ctx:get()
        local d = tonumber(safe(function() return dmg:get() end, 0)) or 0
        if dnIsHost() then
            -- the host replays a joiner's melee swing and books the hit as the
            -- host player's own; the joiner reports the real one, so undo it
            local at = BD.WS.copyAt
            BD.WS.copyAt = nil
            local c = safe(function() return causer:get() end, nil)
            if at and os.clock() - at < 0.05 and d > 0 and not a["IsDestroyed?"] and c and dnValid(c)
               and className(c) == "BP_PlayerCharacter_C" and c:IsLocallyControlled() then
                local dc = a.DamageComponent
                dc.CurrentHealth = math.min(dc.CurrentHealth + d, dc.StandardHealthValue)
            end
            return
        end
        local pc = dnLocalPC()
        local me = pc and safe(function() return pc.Pawn end, nil)
        if d <= 0 or not dnValid(me) then return end
        -- only what this player did: the causer is the player or something they own
        local c, mine = safe(function() return causer:get() end, nil), false
        for _ = 1, 3 do
            if not (c and dnValid(c)) then break end
            if c:GetAddress() == me:GetAddress() then mine = true; break end
            c = safe(function() return c:GetOwner() end, nil)
        end
        if not mine then return end
        local sent = bdForward(me, me.BP_JigMultiplayer, { A = BD.INF.TAG, B = BD.INF.key(a), C = math.floor(math.min(d, 99999) * 10 + 0.5), D = 0 })
        BD.INF.n = BD.INF.n + 1
        if BD.INF.n <= 3 then log(("INF: my hit on %s for %.0f -> host %s"):format(className(a), d, tostring(sent))) end
    end)
    BD.INF.hooked = ok   -- the class can still be loading: tried again next second
    BD.INF.hN = (BD.INF.hN or 0) + 1
    if ok or BD.INF.hN == 1 then log("INF: damage hook -> " .. tostring(ok) .. (ok and "" or " " .. tostring(e):sub(1, 120))) end
end
-- host: a joiner hit one
BD.INF.rx = function(who, u)
    local a, d = BD.INF.find(u.B), u.C / 10
    if a and not a["IsDestroyed?"] then
        local l, w = a:K2_GetActorLocation(), who:K2_GetActorLocation()
        if (l.X - w.X)^2 + (l.Y - w.Y)^2 > 40000^2 then a = nil end
    end
    BD.INF.n = BD.INF.n + 1
    if a and not a["IsDestroyed?"] then
        local e = PK.idx and PK.idx[who:GetAddress()]
        if e then PK.kill = { z = a:GetAddress(), e = e, t = os.clock() } end   -- its XP is the joiner's
        a:Damage_Object(d, who, who.Controller)
    end
    if BD.INF.n <= 5 then log(("INF: joiner's hit for %.0f -> %s, health now %s"):format(d, a and className(a) or "nothing there", a and tostring(safe(function() return a.DamageComponent.CurrentHealth end, "?")) or "-")) end
    BD.INF.hostTick()
end
BD.INF.share = function(a)
    if a["IsDestroyed?"] then return 0 end
    local dc = a.DamageComponent
    local h, m = dc.CurrentHealth, dc.StandardHealthValue   -- not numbers while the world is loading
    if type(h) ~= "number" or type(m) ~= "number" or m <= 0 then return 99 end
    local r = h / m
    if r >= 1 then return 99 end
    return math.max(1, math.min(98, math.floor(r * 98 + 0.5)))
end
BD.INF.hostTick = function()
    if not (PK.on and next(PK.idx or {})) then return end
    BD.INF.t = (BD.INF.t or 0) + 1
    if BD.INF.t % 30 == 0 then BD.INF.sent = {} end   -- all of it again now and then
    local list = BD.INF.all()
    for _, a in ipairs(list) do
        -- a random one stands only on the host, so the joiner gets it from the
        -- network; the others so that their loot can be opened
        if not DR.rep[DR.id(a)] and (a["RandomInfestation?"] or a["IsDestroyed?"]) then
            pcall(function() a:SetReplicates(true) end)
            pcall(function() a:ForceNetUpdate() end)
            DR.rep[DR.id(a)] = true
        end
    end
    for body, e in pairs(PK.idx) do
        if dnValid(e.p) then
            local s = BD.INF.sent[body] or {}
            BD.INF.sent[body] = s
            for _, a in ipairs(list) do
                local k, v = BD.INF.key(a), BD.INF.share(a)
                if s[k] ~= v and (v ~= 99 or s[k]) then
                    if pcall(function() e.p:Client_UpdateOxygenUI(PK.OXY - (BD.INF.K * 1000000 + k * 100 + v)) end) then s[k] = v end
                end
            end
        end
    end
end
-- joiner: the host's state of one
BD.INF.told = function(v)
    BD.INF.want[v // 100] = v % 100
    gameDelay(20, function() pcall(BD.INF.apply) end)
end
BD.INF.apply = function()
    if not next(BD.INF.want) then return end
    for _, a in ipairs(BD.INF.all()) do
        local v = BD.INF.want[BD.INF.key(a)]
        if v == 0 and not a["IsDestroyed?"] then
            -- the way a loaded save does it: no waves, no reward, just gone
            local ok = pcall(function() a:Event_OnDestroyed(nil, true) end)
            pcall(function() a.DamageComponent.CurrentHealth = 0.0 end)
            BD.INF.dN = (BD.INF.dN or 0) + 1
            if BD.INF.dN <= 5 then log(("INF: %s is destroyed on the host -> here too %s"):format(className(a), tostring(ok))) end
        elseif v and v > 0 and not a["IsDestroyed?"] then
            local dc = a.DamageComponent
            local h = v == 99 and dc.StandardHealthValue or dc.StandardHealthValue * v / 98
            if math.abs(dc.CurrentHealth - h) > 0.5 then dc.CurrentHealth = h end
        end
    end
end
BD.INF.joinTick = function()
    for _, a in ipairs(BD.INF.all()) do
        -- no damage of its own here (it still notices hits, see the hook)
        local dc = a.DamageComponent
        if dnValid(dc) and dc["CanDamage?"] then
            dc["CanDamage?"] = false
            pcall(function() a.WavesOfEnemies.WaveInfo_10_E79D63BF4C6478DEF9003E9774D98EE9:Empty() end)   -- no waves of its own
        end
        -- a random one this machine rolled for itself isn't on the host
        if a["RandomInfestation?"] and a:GetLocalRole() == 3 then
            log("INF: removed a random infestation only this machine had")
            a:K2_DestroyActor()
        end
    end
    BD.INF.apply()
end
-- joiner: zombies its own game made up. Only the host's zombies are real, and
-- one of these can't be seen, shot or looted by anyone else.
ZA.ownSweep = function()
    for _, z in ipairs(CS_allZombies()) do
        if ZA.ok(z) and safe(function() return z:GetLocalRole() end, 0) == 3 then
            ZA.ownN = (ZA.ownN or 0) + 1
            local cn = className(z)
            local ok = pcall(function() z:K2_DestroyActor() end)
            if ZA.ownN <= 10 then log(("ZA: removed a %s only this machine had -> %s"):format(cn, tostring(ok))) end
        end
    end
    -- the people a shared quest puts in a camp: the quest runs on both machines
    -- and each one makes its own. (Ones that stand in the level and aren't sent
    -- over the network belong here: bReplicates is false on those.)
    ZA.ownT = (ZA.ownT or 0) + 1
    if ZA.ownT % 4 ~= 0 then return end
    for _, b in ipairs(safe(function() return FindAllOf("BP_MasterAICharacter_C") end, nil) or {}) do
        if BD.here(b) and not className(b):find("Trader") and safe(function() return b:GetLocalRole() == 3 and b.bReplicates == true end, false) then
            ZA.ownB = (ZA.ownB or 0) + 1
            local cn = className(b)
            local ok = pcall(function() b:K2_DestroyActor() end)
            if ZA.ownB <= 20 then log(("ZA: removed a %s only this machine had -> %s"):format(cn, tostring(ok))) end
        end
    end
end
gameLoop(1000, function()
    if not worldSettled() then return end
    BD.INF.hook()
    local ok, e = pcall(dnIsHost() and BD.INF.hostTick or BD.INF.joinTick)
    if not ok and not BD.INF.err then BD.INF.err = true; log("INF: " .. tostring(e):sub(1, 200)) end
end)
gameLoop(250, function() if worldSettled() and not dnIsHost() then pcall(ZA.ownSweep) end end)
-- Camps and event sites. About 75 spots in the level (BP_PrefabSpawner_C_<n>,
-- BP_PrefabSpawner_Dynamic_C_<n>) each roll a die 3 s after the map starts:
-- a camp is put there or the spot removes itself. Every machine rolled its own,
-- so half the joiner's camps weren't there for the host and the other way round,
-- with their map markers. The host sends which spots have something (the numbers
-- in the names are the same everywhere) and the joiner makes the same ones.
BD.PF = { K = 87, id = {}, sent = {}, rx = {}, rxN = 0, have = {} }
BD.PF.key = function(a)
    local dyn, i = a:GetFName():ToString():match("^BP_PrefabSpawner(_?%a*)_C_(%d+)$")
    i = tonumber(i)
    if not i or i >= 400 or (dyn ~= "" and dyn ~= "_Dynamic") then return nil end   -- made at run time
    return (dyn == "" and 0 or 500) + i
end
BD.PF.path = function(o) return dnValid(o) and safe(function() return o:GetFullName():match("^%S+%s+(.+)$") end, nil) or nil end
-- joiner, while the map starts: remember what each spot would make (most are
-- gone after their roll), and let the roll fail
BD.PF.grab = function()
    if dnIsHost() then return end
    local w = UEHelpers.GetWorld()
    w = dnValid(w) and w:GetAddress() or nil
    if w ~= BD.PF.world then BD.PF.world, BD.PF.t0, BD.PF.have, BD.PF.rx, BD.PF.rxN, BD.PF.bad = w, nil, {}, {}, 0, {} end
    if BD.PF.t0 and os.clock() - BD.PF.t0 > 20 then return end
    local n, late = 0, 0
    for _, a in ipairs(safe(function() return FindAllOf("BP_PrefabSpawner_C") end, nil) or {}) do
        local k = BD.here(a) and BD.PF.key(a)
        if k then
            BD.PF.t0 = BD.PF.t0 or os.clock()
            if not BD.PF.id[k] then
                local l, rot = a:K2_GetActorLocation(), a:K2_GetActorRotation()
                BD.PF.id[k] = { cls = BD.PF.path(a.Prefab), x = l.X, y = l.Y, z = l.Z, yaw = rot.Yaw, mk = a["Marker?"] == true, tex = BD.PF.path(a["Marker Texture"]),
                    title = safe(function() return a["Marker Title"]:ToString() end, ""), desc = safe(function() return a["Marker Description"]:ToString() end, "") }
                n = n + 1
            end
            if k < 500 and a.Chance ~= 0 then a.Chance = 0.0; a["RandomPossibilityToSpawn?"] = true end
        end
    end
    if n > 0 then log(("PF: %d camp spots noted"):format(n)) end
end
gameLoop(200, function() pcall(BD.PF.grab) end)
BD.PF.find = function(k)   -- the camp standing on spot k here
    local d = BD.PF.id[k]
    if dnValid(BD.PF.have[k]) and BD.here(BD.PF.have[k]) then return BD.PF.have[k] end
    -- a class that isn't loaded has no camps, and searching for one takes ~70 ms
    if not (d and d.cls and dnValid(StaticFindObject(d.cls))) then return end
    for _, p in ipairs(safe(function() return FindAllOf(d.cls:match("([%w_]+)$")) end, nil) or {}) do
        if BD.here(p) then
            local l = p:K2_GetActorLocation()
            if (l.X - d.x)^2 + (l.Y - d.y)^2 < 1000^2 then BD.PF.have[k] = p; return p end
        end
    end
end
-- The camp's crates, traders, turrets and spawners are networked: the host's
-- come by themselves, so the joiner's own copies in the same spot go.
BD.PF.clean = function(p)
    if not BD.here(p) then return 0 end
    local ch, n = {}, 0
    pcall(function() p:GetAllChildActors(ch, true) end)
    for _, c in pairs(ch) do
        local o = c
        if type(c) == "userdata" and not pcall(function() return c:GetFName() end) then o = safe(function() return c:get() end, nil) end
        if BD.here(o) and safe(function() return o:GetLocalRole() end, 0) == 3 and (o.bReplicates or className(o):find("AISpawn")) then
            if pcall(function() o:K2_DestroyActor() end) then n = n + 1 end
        end
    end
    return n
end
BD.PF.unmark = function(a)
    local m = safe(function() return a.Marker end, nil)
    if not dnValid(m) then return end
    for _, w in ipairs(safe(function() return FindAllOf("W_WorldMarker_C") end, nil) or {}) do
        if dnValid(w) and safe(function() return w["Target Actor"]:GetAddress() end, 0) == m:GetAddress() then pcall(function() w:RemoveFromParent() end) end
    end
    pcall(function() m:K2_DestroyActor() end)
end
BD.PF.make = function(k)
    local d = BD.PF.id[k]
    if not (d and d.cls) then return "unknown spot" end
    local cls = StaticFindObject(d.cls)
    if not dnValid(cls) then pcall(LoadAsset, d.cls:match("^(.-)%.")); cls = StaticFindObject(d.cls) end
    local sc = BD.PF.spCls
    if not (dnValid(cls) and dnValid(sc)) then return "class not loaded" end
    local pc, gs, h = dnLocalPC(), StaticFindObject("/Script/Engine.Default__GameplayStatics"), math.rad(d.yaw) / 2
    local tr = { Rotation = { X = 0, Y = 0, Z = math.sin(h), W = math.cos(h) }, Translation = { X = d.x, Y = d.y, Z = d.z }, Scale3D = { X = 1, Y = 1, Z = 1 } }
    local a = gs:BeginDeferredActorSpawnFromClass(pc, sc, tr, 1, nil, 0)
    if not dnValid(a) then return "no spawner" end
    a.Prefab = cls
    a["DynamicEvent?"], a["RandomPossibilityToSpawn?"], a["BypassSpawnChecks?"], a["Marker?"] = true, false, true, d.mk
    local tx = d.tex and StaticFindObject(d.tex)
    if d.tex and not dnValid(tx) then pcall(LoadAsset, d.tex:match("^(.-)%.")); tx = StaticFindObject(d.tex) end
    if dnValid(tx) then a["Marker Texture"] = tx end
    pcall(function() a["Marker Title"] = FText(d.title); a["Marker Description"] = FText(d.desc) end)
    gs:FinishSpawningActor(a, tr, 0)
    a:SpawnRandomEvent()
    return "made"
end
BD.PF.apply = function()
    local want = BD.PF.want
    if not want or dnIsHost() then return end
    local here, gone, made, kept, fail = {}, 0, 0, 0, {}
    for _, a in ipairs(safe(function() return FindAllOf("BP_PrefabSpawner_C") end, nil) or {}) do
        local k = BD.here(a) and BD.PF.key(a)
        if k then
            here[k] = a
            if k >= 500 and not BD.PF.spCls then BD.PF.spCls = a:GetClass() end
        end
    end
    for k, a in pairs(here) do
        if not want[k] and (k < 500 or a["Spawned?"]) then
            local p = BD.PF.find(k)
            if p then BD.PF.clean(p); pcall(function() p:K2_DestroyActor() end); gone = gone + 1 end
            BD.PF.unmark(a)
            BD.PF.have[k] = nil
            if k < 500 then pcall(function() a:K2_DestroyActor() end) else a["Spawned?"] = false end
        end
    end
    -- the missing ones one after the other: all at once froze the game for a second
    local todo = {}
    for k in pairs(want) do
        if k >= 1000 then   -- an explored place, for placeTick
        elseif BD.PF.find(k) then kept = kept + 1
        else todo[#todo + 1] = k end
    end
    BD.PF.run = (BD.PF.run or 0) + 1
    local run, tidy = BD.PF.run, nil
    local function finish()
        gameDelay(2500, function() if BD.PF.run ~= run then return end local n = tidy(); if n > 0 then log(("PF: %d of my own copies of the host's camp things removed"):format(n)) end end)
        if gone + made + #fail > 0 then log(("PF: camps like the host's: %d made, %d removed, %d were right%s"):format(made, gone, kept, #fail > 0 and ", failed: " .. table.concat(fail, "; ") or "")) end
    end
    local function step(i)
        if BD.PF.run ~= run or not worldSettled() then return end
        local k = todo[i]
        if not k then return finish() end
        BD.PF.bad = BD.PF.bad or {}
        if (BD.PF.bad[k] or 0) < 3 then
            local ok, e
            if BD.here(here[k]) and k >= 500 then ok, e = pcall(function() here[k]:SpawnRandomEvent(); return "made" end)
            else ok, e = pcall(BD.PF.make, k) end
            if ok and e == "made" then made = made + 1 else BD.PF.bad[k] = (BD.PF.bad[k] or 0) + 1; fail[#fail + 1] = k .. " " .. tostring(e):sub(1, 60) end
        end
        gameDelay(250, function() step(i + 1) end)
    end
    tidy = function() local n = 0; for k in pairs(want) do local p = k < 1000 and BD.PF.find(k); if p then n = n + BD.PF.clean(p) end end; return n end
    step(1)
end
-- Joiner: the map's towns, farms and so on. Only the host's game puts them on
-- the map (190 there, none here); the places themselves can do it here too, a
-- few seconds after they are asked. A new body has a new, empty map. The game
-- only shows explored ones: those the host explored (sent with the camps, 1000 +
-- number) are shown here too, and this player can still discover them.
BD.PF.placeTick = function()
    if dnIsHost() then return end
    local pc = dnLocalPC()
    local me = dnValid(pc) and safe(function() return pc.Pawn end, nil)
    local mm = dnValid(me) and safe(function() return me.MinimapSystemComponent end, nil)
    local mw = dnValid(mm) and safe(function() return mm.MapWidget end, nil)
    if not dnValid(mw) then return end
    if BD.PF.mapA ~= mw:GetAddress() then BD.PF.mapA, BD.PF.drawn, BD.PF.shown = mw:GetAddress(), {}, {} end
    local want, n, total, shown, left = BD.PF.want or {}, 0, 0, 0, false
    for _, a in ipairs(safe(function() return FindAllOf("BP_POIManager_C") end, nil) or {}) do
        local i = BD.here(a) and tonumber(a:GetFName():ToString():match("_C_(%d+)$") or "")
        if i then
            total = total + 1
            local w = a.Marker
            if not BD.PF.drawn[i] then
                if n >= 12 then left = true; break end
                n = n + 1
                if dnValid(w) then pcall(function() w:RemoveFromParent() end) end
                BD.PF.drawn[i] = dnValid(w) and w:GetAddress() or 1
                pcall(function() a:RespawnMarker() end)
            elseif want[1000 + i] and not BD.PF.shown[i] and dnValid(w) and w:GetAddress() ~= BD.PF.drawn[i] then
                BD.PF.shown[i] = true
                shown = shown + 1
                pcall(function() w["Explored?"] = true; w:SetVisibility(4) end)
            end
        end
    end
    if n > 0 and not left then log(("PF: %d places put on my map"):format(total)) end
    if shown > 0 then log(("PF: %d places the host explored shown on my map"):format(shown)) end
end
gameLoop(500, function() if worldSettled() then pcall(BD.PF.placeTick) end end)
-- Joiner: event, infestation, air drop and quest markers put themselves on the
-- map once, when they are made. After a respawn the new body's map lacks them.
BD.PF.markTick = function()
    local pc = not dnIsHost() and dnLocalPC()
    local me = dnValid(pc) and safe(function() return pc.Pawn end, nil)
    local mm = dnValid(me) and safe(function() return me.MinimapSystemComponent end, nil)
    local mw = dnValid(mm) and safe(function() return mm.MapWidget end, nil)
    if not dnValid(mw) then return end
    local A = mw:GetAddress()
    if BD.PF.markA ~= A then BD.PF.markA, BD.PF.markT = A, os.clock(); return end
    if os.clock() - BD.PF.markT < 5 then return end   -- the game may still be filling it
    local n = 0
    for mc, wc in pairs({ BP_Marker_C = "W_WorldMarker_C", BP_QuestMarker_C = "W_QuestMarker_C" }) do
        local on = {}
        for _, w in ipairs(safe(function() return FindAllOf(wc) end, nil) or {}) do
            local t = dnValid(w) and safe(function() return w["Target Actor"] end, nil)
            local par = dnValid(w) and safe(function() return w:GetParent() end, nil)
            if dnValid(par) and safe(function() return par:GetOuter():GetOuter():GetAddress() end, 0) == A then
                if BD.here(t) then on[t:GetAddress()] = true
                else pcall(function() w:RemoveFromParent() end) end   -- what it marked is gone
            end
        end
        for _, a in ipairs(safe(function() return FindAllOf(mc) end, nil) or {}) do
            if BD.here(a) and not on[a:GetAddress()] and pcall(function() a:AddMarker() end) then n = n + 1 end
        end
    end
    if n > 0 and (BD.PF.markN or 0) < 40 then BD.PF.markN = (BD.PF.markN or 0) + 1; log(("PF: %d marker(s) put back on my map"):format(n)) end
end
gameLoop(3000, function() if worldSettled() then pcall(BD.PF.markTick) end end)
-- Air drops. The plane and the crates come from the host, but each game lets its
-- own copy of a crate fall and roll, so they end up metres apart. The host tells
-- where a crate lies once it's still. One message per number: the crate (from
-- where it was dropped, the same on both) and which number, the value itself in
-- the fraction. The joiner's own event timers would send planes and start
-- events only the joiner has, so those are stopped.
BD.AD = { K = 86, last = {}, rx = {}, n = 0 }
BD.AD.id = function(a) local l = a:K2_GetActorLocation(); return math.floor(math.abs(l.X) / 10 + 0.5) % 300 * 100 + math.floor(math.abs(l.Y) / 10 + 0.5) % 100 end
BD.AD.tick = function()
    local host = dnIsHost()
    BD.AD.n = BD.AD.n + 1
    if not host and BD.AD.n % 5 == 1 then
        local em = (safe(function() return FindAllOf("BP_EventManager_C") end, nil) or {})[1]
        if dnValid(em) and em:GetAddress() ~= BD.AD.em then
            BD.AD.em = em:GetAddress()
            local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
            local n = 0
            for _, f in ipairs({ "SpawnAirdrop", "AirdropSpawn", "SpawnRandomEvent", "DynamicRandomEventSpawn" }) do if pcall(function() ksl:K2_ClearTimer(em, f) end) then n = n + 1 end end
            log(("AD: my own air drops and events stopped (%d of 4)"):format(n))
        end
        for _, cn in ipairs({ "AirdropAircraft_C", "Master_AirdropContainer_C" }) do
            for _, a in ipairs(safe(function() return FindAllOf(cn) end, nil) or {}) do
                if BD.here(a) and a:GetLocalRole() == 3 then BD.PF.unmark(a); pcall(function() a:K2_DestroyActor() end); log("AD: removed an air drop only this machine had") end
            end
        end
    end
    if not host or not (PK.on and next(PK.idx or {})) then return end
    for _, a in ipairs(safe(function() return FindAllOf("Master_AirdropContainer_C") end, nil) or {}) do
        local m = BD.here(a) and a.StaticMesh
        if dnValid(m) then
            local l, rot, id = m:K2_GetComponentLocation(), m:K2_GetComponentRotation(), BD.AD.id(a)
            local s = BD.AD.last[id]
            local still = s and math.abs(l.X - s.x) + math.abs(l.Y - s.y) + math.abs(l.Z - s.z) < 5
            if not still then BD.AD.last[id] = { x = l.X, y = l.Y, z = l.Z, n = 0 }
            else
                if s.n % 10 == 0 then
                    if s.n == 0 then log(("AD: a crate lies at %.0f,%.0f,%.0f - telling the joiners"):format(l.X, l.Y, l.Z)) end
                    local o = a:K2_GetActorLocation()
                    local v = { l.X - o.X, l.Y - o.Y, l.Z - o.Z, rot.Pitch, rot.Yaw, rot.Roll }
                    for _, e in pairs(PK.idx) do
                        if dnValid(e.p) then
                            for i, x in ipairs(v) do pcall(function() e.p:Client_UpdateOxygenUI(PK.OXY - (BD.AD.K * 1000000 + id * 10 + i + (x + 100000) / 200000)) end) end
                        end
                    end
                end
                s.n = s.n + 1
            end
        end
    end
end
BD.AD.told = function(v)
    local n = math.floor(v)
    local id, i = math.floor(n / 10), n % 10
    local t = BD.AD.rx[id] or {}
    BD.AD.rx[id] = t
    t[i] = (v - n) * 200000 - 100000
    if i ~= 6 or not (t[1] and t[2] and t[3] and t[4] and t[5]) then return end
    BD.AD.rx[id] = nil
    for _, a in ipairs(safe(function() return FindAllOf("Master_AirdropContainer_C") end, nil) or {}) do
        local m = BD.here(a) and BD.AD.id(a) == id and a.StaticMesh
        if dnValid(m) then
            local o, l = a:K2_GetActorLocation(), m:K2_GetComponentLocation()
            local w = { X = o.X + t[1], Y = o.Y + t[2], Z = o.Z + t[3] }
            local d = math.sqrt((w.X - l.X)^2 + (w.Y - l.Y)^2 + (w.Z - l.Z)^2)
            if d > 30 then
                local ok = pcall(function() m:K2_SetWorldLocationAndRotation(w, { Pitch = t[4], Yaw = t[5], Roll = t[6] }, false, {}, true) end)
                pcall(function() m:SetPhysicsLinearVelocity({ X = 0, Y = 0, Z = 0 }, false, FName("None")) end)
                log(("AD: moved a crate %.1f m to where the host's lies -> %s"):format(d / 100, tostring(ok)))
            end
        end
    end
end
gameLoop(1000, function() if worldSettled() then pcall(BD.AD.tick) end end)
BD.PF.told = function(v)
    if v < 900000 then
        if not BD.PF.rx[v] then BD.PF.rx[v] = true; BD.PF.rxN = BD.PF.rxN + 1 end
        return
    end
    local l, n = BD.PF.rx, BD.PF.rxN
    BD.PF.rx, BD.PF.rxN = {}, 0
    if n ~= v - 900000 then return end   -- not complete, the next one will be
    BD.PF.want = l
    -- not before this machine's own spots have rolled
    gameDelay(BD.PF.t0 and math.max(20, math.floor((8 - (os.clock() - BD.PF.t0)) * 1000)) or 8000, function() local ok, e = pcall(BD.PF.apply); if not ok then log("PF: " .. tostring(e):sub(1, 200)) end end)
end
BD.PF.hostTick = function()
    if not (dnIsHost() and PK.on and next(PK.idx or {})) then return end
    local l = {}
    for _, a in ipairs(safe(function() return FindAllOf("BP_PrefabSpawner_C") end, nil) or {}) do
        local k = BD.here(a) and BD.PF.key(a)
        if k and (k < 500 or a["Spawned?"]) then l[#l + 1] = k end
    end
    local nc = #l
    for _, a in ipairs(safe(function() return FindAllOf("BP_POIManager_C") end, nil) or {}) do
        local i = BD.here(a) and a["Explored?"] and tonumber(a:GetFName():ToString():match("_C_(%d+)$") or "")
        if i and i < 2000 then l[#l + 1] = 1000 + i end
    end
    table.sort(l)
    local sig = table.concat(l, " ")
    for body, e in pairs(PK.idx) do
        local s = BD.PF.sent[body] or { n = 0 }
        BD.PF.sent[body] = s
        s.n = s.n + 1
        if dnValid(e.p) and (s.sig ~= sig or s.n % 6 == 0) then
            if s.sig ~= sig then log(("PF: %d camps and events, %d explored places sent to a joiner"):format(nc, #l - nc)) end
            for _, k in ipairs(l) do pcall(function() e.p:Client_UpdateOxygenUI(PK.OXY - (BD.PF.K * 1000000 + k)) end) end
            pcall(function() e.p:Client_UpdateOxygenUI(PK.OXY - (BD.PF.K * 1000000 + 900000 + #l)) end)
            s.sig = sig
        end
    end
end
gameLoop(5000, function() if worldSettled() then pcall(BD.PF.hostTick) end end)
-- A joiner's game picks the arm pose for a weapon the moment the key is
-- pressed, but the host's answer that the weapon is in the hand comes a round
-- trip later. So over a real connection the pose was always one step behind:
-- drawing a gun gave the empty-handed pose, putting it away the gun pose. Aimed
-- like that a long gun points into the ground, and the game says "weapon muzzle
-- blocked". Set the right pose once the weapon is really there.
BD.WS.POSE = { Rifle_Hand = 1, Sidearm_Hand = 2, Melee_Hand = 3 }
BD.WS.pose = function()
    if dnIsHost() then return end
    local pc = dnLocalPC()
    local me = pc and safe(function() return pc.Pawn end, nil)
    if not (dnValid(me) and className(me) == "BP_PlayerCharacter_C") then return end
    local ai = safe(function() return me.Mesh:GetAnimInstance() end, nil)
    local cur = dnValid(ai) and safe(function() return ai.BlendSpaceInt end, nil)
    local a = {}
    if type(cur) ~= "number" or not pcall(function() me:GetCurrentActiveWeapon(a) end) then return end
    local w, want = a.EquippedWeapon, nil
    if dnValid(w) then
        want = BD.WS.POSE[safe(function() return w:GetAttachParentSocketName():ToString() end, "") or ""]
        if want then BD.WS.lastPose = want end
        if want == 3 and cur > 3 then want = nil end   -- another melee pose: the game's own
    elseif cur ~= 0 and cur == BD.WS.lastPose then
        want = 0   -- the pose of the weapon that was just put away
    end
    if not want or want == cur then BD.WS.poseN = 0; return end
    BD.WS.poseN = (BD.WS.poseN or 0) + 1
    if BD.WS.poseN < 3 or os.clock() - (BD.WS.poseT or 0) < 0.8 then return end
    BD.WS.poseT, BD.WS.poseN = os.clock(), 0
    local ok = pcall(function() me:Svr_UpdateCombatState(want) end)
    BD.WS.poseC = (BD.WS.poseC or 0) + 1
    if BD.WS.poseC <= 5 then log(("WPN: arm pose was %d with %s, set %d -> %s"):format(cur, dnValid(w) and className(w) or "empty hands", want, tostring(ok))) end
end
gameLoop(100, function() pcall(BD.WS.pose) end)
-- The green icon in the hotbar was one step behind for the same reason: green
-- for the weapon that was just put away, white for the one in the hand.
BD.WS.HB = { "Primary", "Secondary", "Sidearm", "Melee" }
BD.WS.holds = function(box, da)
    local l = safe(function() return box.ArrayOfItems end, nil)
    for i = 1, l and safe(function() return #l end, 0) or 0 do
        local w = safe(function() return l[i] end, nil)
        if dnValid(w) and safe(function() return w.JigDataAsset:GetAddress() end, 0) == da then return true end
    end
    return false
end
BD.WS.green = function()
    if dnIsHost() then return end
    local pc = dnLocalPC()
    local me = pc and safe(function() return pc.Pawn end, nil)
    if not (dnValid(me) and className(me) == "BP_PlayerCharacter_C") then return end
    local hud = safe(function() return me.InGameUI end, nil)
    local a = {}
    if not dnValid(hud) or not pcall(function() me:GetCurrentActiveWeapon(a) end) then return end
    local w = a.EquippedWeapon
    local da = dnValid(w) and safe(function() return w.BP_JigPickupComponent.ItemDataAsset:GetAddress() end, nil)
    if dnValid(w) and not da then return end
    local hits, sig = {}, tostring(da)
    for _, n in ipairs(BD.WS.HB) do
        local b = hud["JSIContainer_" .. n]
        local c = dnValid(b) and safe(function() return b.ColorAndOpacity end, nil)
        if c and c.R + c.B < 1.9 and c.G > 0.9 then sig = sig .. n end
        if c and da and BD.WS.holds(b, da) then hits[#hits + 1] = n end
    end
    local want = hits[1]
    if #hits > 1 then
        -- two of the same: the one that is still on the back isn't it
        local at = {}
        pcall(function() me:GetAttachedActors(at, true, false) end)
        for _, v in pairs(at) do
            local o = safe(function() return v:get() end, v)
            local k = dnValid(o) and safe(function() return o:GetAttachParentSocketName():ToString() end, "") or ""
            if k:find("^" .. want) then want = hits[2]; break end
        end
    end
    if sig == tostring(da) .. (want or "") then BD.WS.greenN = 0; return end
    BD.WS.greenN = (BD.WS.greenN or 0) + 1
    if BD.WS.greenN < 3 then return end
    BD.WS.greenN = 0
    local ok, err = true, nil
    for _, n in ipairs(BD.WS.HB) do
        local on = n == want
        local good, e = pcall(function() hud["JSIContainer_" .. n]:SetColorAndOpacity({ R = on and 0.0 or 1.0, G = 1.0, B = on and 0.0 or 1.0, A = 1.0 }) end)
        if not good then ok, err = false, e end
    end
    BD.WS.greenC = (BD.WS.greenC or 0) + 1
    if BD.WS.greenC <= 5 then log(("WPN: hotbar marks %s -> %s %s"):format(want or "nothing", tostring(ok), tostring(err or ""):sub(1, 100))) end
end
gameLoop(100, function() pcall(BD.WS.green) end)
-- Only the shooter's own game plays the shot. Everyone else gets the muzzle
-- flash (MC_WeaponEffects) without a sound, so play the gun's own shot there.
BD.WS.shot = function(ctx)
    local w = ctx:get()
    local o = safe(function() return w:GetOwner() end, nil)
    if not dnValid(o) or className(o) ~= "BP_PlayerCharacter_C" or safe(function() return o:IsLocallyControlled() end, true) then return end
    local c = safe(function() return w.BP_WeaponsPickupComponent end, nil)
    if not dnValid(c) then return end
    local sup, a = false, {}
    pcall(function() c:GetSuppressor(a) end)
    for _, v in pairs(a) do if v == true then sup = true end end
    local snd = safe(function() return sup and c.FirearmSuppressedSound or c.FirearmSound end, nil)
    if not dnValid(snd) then snd = safe(function() return c.FirearmSound end, nil) end
    local l = safe(function() return w:K2_GetActorLocation() end, nil)
    if not (dnValid(snd) and l) then return end
    StaticFindObject("/Script/Engine.Default__GameplayStatics"):PlaySoundAtLocation(w, snd, l, { Pitch = 0, Yaw = 0, Roll = 0 }, 1.0, 1.0, 0.0, nil, nil, nil, nil)
    BD.WS.shotN = (BD.WS.shotN or 0) + 1
    if BD.WS.shotN <= 3 then log(("WPN: played another player's shot (%s%s)"):format(className(w), sup and ", suppressed" or "")) end
end
-- Grenades. A thrown grenade (bottle, molotov, ...) isn't networked: it only
-- exists in the thrower's game. Others saw and heard nothing, and a joiner's
-- grenade hurt nothing, because damage only counts on the host. So every throw
-- is sent on (kind, place, speed) and thrown again in the other games. The
-- joiners' copies are for show; the host's does the damage.
--   joiner -> host: BD.THROW with B = kind, C = speed x | y, D = speed z |
--     offset from the player (3 x 5 bits, 10 cm steps)
--   host -> joiners: the oxygen carrier, k = BD.TH.K, 7 values in a row
BD.THROW = 0x53445448
BD.TH = { K = 98, kinds = { "Frag", "Molotov", "PipeBomb", "GlassBottle", "NoiseMaker" }, n = 0, rx = {} }
BD.TH.path = function(i) local n = "BP_Throwable_" .. BD.TH.kinds[i]; return "/Game/Blueprints/Throwables/" .. n .. "." .. n .. "_C" end
BD.TH.spawn = function(kind, l, v)
    local pc = dnLocalPC()
    local cls = BD.TH.kinds[kind] and StaticFindObject(BD.TH.path(kind))
    if not dnValid(cls) then
        pcall(LoadAsset, (BD.TH.path(kind):gsub("_C$", "")))
        cls = StaticFindObject(BD.TH.path(kind))
    end
    if not (dnValid(cls) and dnValid(pc)) then log("TH: no class for kind " .. tostring(kind)); return end
    local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    local tr = { Rotation = { X = 0.0, Y = 0.0, Z = 0.0, W = 1.0 }, Translation = l, Scale3D = { X = 1.0, Y = 1.0, Z = 1.0 } }
    BD.TH.echo = true
    local a = safe(function() return gs:BeginDeferredActorSpawnFromClass(pc, cls, tr, 1, nil, 0) end, nil)
    if dnValid(a) then pcall(function() gs:FinishSpawningActor(a, tr, 0) end) end
    BD.TH.echo = false
    if not dnValid(a) then log("TH: couldn't make the grenade"); return end
    local root = safe(function() return a:K2_GetRootComponent() end, nil)
    local ok = dnValid(root) and pcall(function() root:SetPhysicsLinearVelocity(v, false, FName("None")) end)
    -- the thrower's game lights the fuse with a call of its own (bottles just
    -- break when they hit something)
    local fuse = BD.TH.kinds[kind]
    if fuse == "Frag" or fuse == "PipeBomb" or fuse == "NoiseMaker" then pcall(function() a[fuse](a) end) end
    BD.TH.n = BD.TH.n + 1
    if BD.TH.n <= 5 then log(("TH: another player threw a %s, speed %.0f -> %s"):format(BD.TH.kinds[kind], math.sqrt(v.X^2 + v.Y^2 + v.Z^2), tostring(ok))) end
end
-- host: tell the joiners (not the one who threw it)
BD.TH.tell = function(kind, l, v, but)
    local vals = { 900000 + kind }
    for _, x in ipairs({ l.X / 2, l.Y / 2, l.Z / 2, v.X, v.Y, v.Z }) do
        vals[#vals + 1] = math.max(0, math.min(899999, math.floor(x + 450000.5)))
    end
    for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
        if dnValid(p) and p:GetAddress() ~= but and safe(function() return p:IsLocallyControlled() end, true) == false
           and dnValid(safe(function() return p.Controller end, nil)) then
            for _, x in ipairs(vals) do pcall(function() p:Client_UpdateOxygenUI(PK.OXY - (BD.TH.K * 1000000 + x)) end) end
        end
    end
end
-- joiner: one value from the host
BD.TH.gotValue = function(x)
    x = math.floor(x + 0.5)
    if x >= 900000 then BD.TH.rx = { x - 900000 }; return end
    local q = BD.TH.rx
    if #q == 0 then return end
    q[#q + 1] = x - 450000
    if #q < 7 then return end
    BD.TH.rx = {}
    gameDelay(20, function() pcall(BD.TH.spawn, q[1], { X = q[2] * 2.0, Y = q[3] * 2.0, Z = q[4] * 2.0 }, { X = q[5] + 0.0, Y = q[6] + 0.0, Z = q[7] + 0.0 }) end)
end
-- host: a joiner threw something
BD.TH.fromJoiner = function(who, u)
    local function s16(n) n = n & 0xFFFF; return n >= 0x8000 and n - 0x10000 or n end
    local p = safe(function() return who:K2_GetActorLocation() end, nil)
    if not p or not BD.TH.kinds[u.B] then return end
    local v = { X = s16(u.C >> 16) + 0.0, Y = s16(u.C) + 0.0, Z = s16(u.D >> 16) + 0.0 }
    local o = u.D & 0x7FFF
    local l = { X = p.X + ((o >> 10) - 16) * 10, Y = p.Y + ((o >> 5 & 31) - 16) * 10, Z = p.Z + ((o & 31) - 16) * 10 }
    BD.TH.spawn(u.B, l, v)
    BD.TH.tell(u.B, l, v, who:GetAddress())
end
-- something was thrown in this game
BD.TH.thrown = function(a)
    local kind
    local cn = className(a)
    for i, k in ipairs(BD.TH.kinds) do if cn == "BP_Throwable_" .. k .. "_C" then kind = i end end
    if not kind then return end
    -- the game gives it its speed right after making it
    gameDelay(40, function()
        if not dnValid(a) then return end
        local l, v = safe(function() return a:K2_GetActorLocation() end, nil), safe(function() return a:GetVelocity() end, nil)
        if not (l and v) then return end
        if dnIsHost() then BD.TH.tell(kind, l, v); return end
        local pc = dnLocalPC()
        local me = pc and safe(function() return pc.Pawn end, nil)
        local p = dnValid(me) and safe(function() return me:K2_GetActorLocation() end, nil)
        if not p then return end
        local function s16(n) return math.max(-32767, math.min(32767, math.floor(n + 0.5))) & 0xFFFF end
        local function off(n) return math.max(0, math.min(31, math.floor(n / 10 + 16.5))) end
        local function i32(n) return n >= 0x80000000 and n - 0x100000000 or n end
        bdForward(me, me.BP_JigMultiplayer, { A = BD.THROW, B = kind, C = i32(s16(v.X) << 16 | s16(v.Y)),
            D = i32(s16(v.Z) << 16 | off(l.X - p.X) << 10 | off(l.Y - p.Y) << 5 | off(l.Z - p.Z)) })
    end)
end
BD.TH.hook = function()
    local P = "/Game/Blueprints/Throwables/BP_MasterThrowable.BP_MasterThrowable_C"
    if not dnValid(StaticFindObject(P)) then pcall(LoadAsset, (P:gsub("_C$", ""))) end
    if not dnValid(StaticFindObject(P)) then return false end
    local ok = pcall(RegisterHook, P .. ":ReceiveBeginPlay", function(ctx)
        if BD.TH.echo then return end
        local a = ctx:get()
        pcall(BD.TH.thrown, a)
    end)
    log("TH: grenade hook -> " .. tostring(ok))
    return true
end
-- Bandages. When a joiner uses one, the host heals them but tells only the
-- joiner's own game to stop the bleeding (CLIENT_RemoveMedicalEffect). The
-- host kept its own flag, and that's the one that takes the health, so the
-- joiner bled on. Clear what the item cures on the host too. (The same goes for
-- broken bones and the rest: the item names them, "Heavy Bleed" = HeavyBleed?.)
BD.MED = { cures = { "Bleed?", "HeavyBleed?", "BrokenBone?", "Infection?", "RadiationSickness?" } }
BD.MED.used = function(p, info)
    if not dnIsHost() or not dnValid(p) or safe(function() return p:IsLocallyControlled() end, true) then return end
    local da = safe(function() return info["ItemID_28_01CA27D84AF7D1014D9E2E83894C1848"] end, nil)
    local list = dnValid(da) and safe(function() return da.RemoveMedicalEffects end, nil)
    if not list then return end
    local names = {}
    for i = 1, #list do names[(list[i]:ToString():lower():gsub("[^%a]", ""))] = true end
    if not next(names) then return end
    gameDelay(50, function()
        local m = dnValid(p) and safe(function() return p.MedicalComponent end, nil)
        if not dnValid(m) then return end
        if names.subdueinfection and safe(function() return m["Infection?"] end, false) == true then
            local lib = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
            local full = (tonumber(safe(function() return lib:GetConsoleVariableFloatValue("Difficulty.InfectionTimer") end, 0)) or 0) * 3600
            local left = tonumber(safe(function() return m.InfectionTimeLeft end, 0)) or 0
            if left > 0 and full > 0 then
                m.InfectionTimeLeft = math.min(full, left + math.random(750, 1000))
                pcall(function() p.Controller:ClientMessage("|Infection subdued for now...", FName(BD.NT.TYPE), 0.0) end)
            end
            log(("MED: joiner's item slowed the infection on the host: %.0f -> %.0f s left of %.0f"):format(left, tonumber(m.InfectionTimeLeft) or 0, full))
        end
        for _, f in ipairs(BD.MED.cures) do
            if names[(f:lower():gsub("[^%a]", ""))] and safe(function() return m[f] end, false) == true then
                pcall(function() m[f] = false end)
                pcall(function() StaticFindObject("/Script/Engine.Default__NetPushModelHelpers"):MarkPropertyDirty(m, FName(f)) end)
                pcall(function() m["OnRep_" .. f](m) end)
                -- 0 = cured, so the joiner's bar goes now and not when the amounts have stopped for a while
                if f == "Infection?" then pcall(function() p:Client_UpdateInfectionUI(0.0) end) end
                log(("MED: joiner's item stopped %s on the host"):format((f:gsub("%?", ""))))
            end
        end
    end)
end
-- The infection bar slides in when Infection? changes, and a joiner's own game
-- never hears of that: they got the symbol and the amount (once a second) but no
-- bar. Slide it in with the first amount, and out when the amounts stop (cured).
BD.MED.bar = function()
    if not BD.MED.infAt or dnIsHost() then return end
    local ui = safe(function() return dnLocalPC().Pawn.InGameUI end, nil)
    if not dnValid(ui) then return end
    local on, a = os.clock() - BD.MED.infAt < 5, ui:GetAddress()
    if on == (BD.MED.barOn == a) then return end
    local ok, e = pcall(function()
        if on then ui:PlayAnimationForward(ui.InfectionAnim, 1.0, false) else ui:PlayAnimationReverse(ui.InfectionAnim, 1.0, false) end
    end)
    BD.MED.barOn = on and a or nil
    if not on then BD.MED.infAt = nil end
    log(("MED: infection bar %s -> %s %s"):format(on and "shown" or "hidden", tostring(ok), tostring(e or ""):sub(1, 100)))
end
BD.MED.hook = function()
    if not dnValid(StaticFindObject("/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C")) then return false end
    local ok = pcall(RegisterHook, "/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C:ConsumeItem", function(ctx, info)
        pcall(function() BD.MED.used(ctx:get(), info:get()) end)
    end)
    pcall(RegisterHook, "/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C:Client_UpdateInfectionUI", function(ctx, v)
        if dnIsHost() then return end
        local n = tonumber(safe(function() return v:get() end, 0)) or 0
        if n > 0 then BD.MED.infAt = os.clock() elseif BD.MED.infAt then BD.MED.infAt = -100 end
    end)
    log("MED: item hook -> " .. tostring(ok))
    return true
end
gameLoop(400, function()
    if (BD.MED.tries or 0) < 5 and not BD.MED.on and worldSettled() then
        BD.MED.tries = (BD.MED.tries or 0) + 1
        BD.MED.on = safe(BD.MED.hook, false)
    end
    if (BD.TH.tries or 0) < 5 and not BD.TH.on and worldSettled() then
        BD.TH.tries = (BD.TH.tries or 0) + 1
        BD.TH.on = safe(BD.TH.hook, false)
    end
    pcall(BD.MED.bar)
    local ok, e = pcall(BD.WS.tick)
    if not ok and not BD.WS.terr then BD.WS.terr = true; log("WPN: " .. tostring(e):sub(1, 200)) end
end)
-- A melee hit shakes the camera of "player 0". Every machine also runs the hit on
-- its copy of the other players' weapons, and there player 0 is you: each hit of
-- the host's shook the joiner's screen. Yours only while you swing yourself.
BD.SHAKE = { n = 0 }
BD.SHAKE.hook = function()
    return pcall(RegisterHook, "/Script/Engine.PlayerController:ClientStartCameraShake", function(ctx, cls, scale)
        local c = safe(function() return cls:get():GetFName():ToString() end, "")
        if not c:find("Melee") then return end
        local me = safe(function() return ctx:get().Pawn end, nil)
        local anim = dnValid(me) and safe(function() return me.Mesh:GetAnimInstance() end, nil)
        if not dnValid(anim) or safe(function() return anim:IsAnyMontagePlaying() end, true) then return end
        local ok = pcall(function() scale:set(0.0) end)
        BD.SHAKE.n = BD.SHAKE.n + 1
        if BD.SHAKE.n <= 3 then log(("ZA: another player's hit (%s) would have shaken my screen, stopped -> %s"):format(c, tostring(ok))) end
    end)
end
log("ZA: camera shake hook -> " .. tostring((BD.SHAKE.hook())))
BD.sendPicked = function(jig, actor)
    if dnIsHost() or not dnValid(actor) then return end
    local me = safe(function() return jig:GetOwner() end, nil)
    if not dnValid(me) or not safe(function() return me:IsLocallyControlled() end, false) then return end
    local l = safe(function() return actor:K2_GetActorLocation() end, nil)
    if not l then return end
    local ok = bdForward(me, jig, { A = BD.PICK, B = bdHash(className(actor)), C = bdI32(l.X), D = bdI32(l.Y) })
    -- the server parks a taken item at the map origin, out of our network
    -- range, so our copy would sit on the ground forever: hide it ourselves
    pcall(function() actor:SetActorHiddenInGame(true) end)
    pcall(function() actor:SetActorEnableCollision(false) end)
    log(("PK: told the host I picked up %s at %.0f,%.0f (hash %d) -> %s"):format(className(actor), l.X, l.Y, bdHash(className(actor)), tostring(ok)))
end
-- host: actors joiners asked to pick up, newest last. By the time the joiner
-- confirms, the server has already removed the item's pickup component, so
-- the leftover actor can't be found by searching components any more.
BD.reqs = {}
BD.noteReq = function(jig, actorParam)
    local who = safe(function() return jig:GetOwner() end, nil)
    if not dnValid(who) or safe(function() return who:IsLocallyControlled() end, true) then return end
    local a = safe(function() return actorParam:get() end, nil)
    if not dnValid(a) then return end
    local now = os.time()
    local keep = {}
    for _, r in ipairs(BD.reqs) do
        if now - r.t < 30 and dnValid(r.a) then keep[#keep + 1] = r end
    end
    keep[#keep + 1] = { a = a, t = now, h = bdHash(className(a)), who = who:GetAddress() }
    while #keep > 16 do table.remove(keep, 1) end
    BD.reqs = keep
end
BD.hide = function(a)
    pcall(function() a:SetReplicates(true) end)
    pcall(function() a:SetActorHiddenInGame(true) end)
    pcall(function() a:SetActorEnableCollision(false) end)
    pcall(function() a:ForceNetUpdate() end)
    BD.picks = BD.picks + 1
end
BD.pickedUp = function(who, u)
    -- the joiner's newest request for this kind of item (the server may already
    -- have moved the leftover actor, so position is only logged)
    local best, bi
    for i, r in ipairs(BD.reqs) do
        if dnValid(r.a) and r.h == u.B and r.who == who:GetAddress() then best, bi = r.a, i end
    end
    if not best then
        local have = {}
        for _, r in ipairs(BD.reqs) do have[#have + 1] = ("%s/%d"):format(dnValid(r.a) and className(r.a) or "gone", r.h) end
        log(("PK: a joiner picked up hash %d at %d,%d but I have no matching request (%s)"):format(u.B, u.C, u.D, table.concat(have, ", ")))
        return
    end
    table.remove(BD.reqs, bi)
    local l = safe(function() return best:K2_GetActorLocation() end, nil)
    BD.hide(best)
    log(("PK: %s picked up by a joiner - removed from the ground (now at %s, joiner saw it %.0f away)"):format(className(best),
        l and ("%.0f,%.0f,%.0f"):format(l.X, l.Y, l.Z) or "?", l and math.sqrt((l.X - u.C)^2 + (l.Y - u.D)^2) or -1))
end
-- Loot All for joiners. The loot window sends one move per item in the same
-- frame, and picks each item's target slot from the joiner's own copy of
-- their inventory - which doesn't change until the host answers. So every
-- item asks for the same free slot, the host takes the first and refuses
-- the rest: one item per press. Fix on the host: collect a joiner's moves,
-- and once the burst is done move the refused items again ourselves, trying
-- "any slot" (-1) first and then the slots after the one they asked for.
BD.la = { q = {}, busy = false, fixed = 0 }
BD.laHas = function(jig, uid)
    local mc = safe(function() return jig.MainJigContainers end, nil)
    for i = 1, (mc and #mc or 0) do
        local items = safe(function() return mc[i]["ContainerItems_16_16E3D87B4C0AC5D6C9C861B96B5ABA8B"] end, nil)
        for j = 1, (items and #items or 0) do
            local it = safe(function() return items[j]:get() end, nil) or items[j]
            local g = bdGuid(safe(function() return it["UniqueServerID_37_C49AE0DA449ACAE3BE4633A263303B68"] end, nil) or {})
            if g.A == uid.A and g.B == uid.B and g.C == uid.C and g.D == uid.D then return true end
        end
    end
    return false
end
-- the ToContainer struct only lives as long as the RPC call, so copy it into
-- a plain table (field names read off the function once)
BD.laFields = function()
    if BD.laF then return BD.laF end
    local out = {}
    pcall(function()
        StaticFindObject(BD_JIG .. "SERVER_RequestMoveItemToAnotherComp"):ForEachProperty(function(p)
            if p:GetFName():ToString() == "ToContainer" then
                p:GetStruct():ForEachProperty(function(f)
                    out[#out + 1] = { name = f:GetFName():ToString(), kind = f:GetClass():GetFName():ToString() }
                end)
            end
        end)
    end)
    local d = {}
    for _, f in ipairs(out) do d[#d + 1] = f.name .. ":" .. f.kind end
    log("LA: ToContainer fields " .. table.concat(d, ", "))
    BD.laF = out
    return out
end
BD.laCopy = function(c)
    if c == nil then return nil end
    local t = {}
    for _, f in ipairs(BD.laFields()) do
        local v = safe(function() return c[f.name] end, nil)
        if f.kind == "StructProperty" then
            -- Guids (the container's id) are the only structs in it
            t[f.name] = bdGuid(v or {})
        elseif f.kind == "NameProperty" then
            t[f.name] = FName(safe(function() return v:ToString() end, "None"))
        elseif f.kind == "StrProperty" then
            t[f.name] = safe(function() return v:ToString() end, "")
        elseif type(v) == "userdata" then
            t[f.name] = safe(function() return v:get() end, nil)
        else
            t[f.name] = v
        end
    end
    return t
end
BD.laNote = function(ctx, from, to, uid, rot, idx, cont)
    if BD.la.retrying then return end
    local caller = safe(function() return ctx:get() end, nil)
    local who = dnValid(caller) and safe(function() return caller:GetOwner() end, nil)
    if not dnValid(who) or safe(function() return who:IsLocallyControlled() end, true) then return end
    local r = {
        caller = caller,
        from = safe(function() return from:get() end, nil), to = safe(function() return to:get() end, nil),
        uid = bdGuid(safe(function() return uid:get() end, nil) or {}),
        rot = safe(function() return rot:get() end, false), idx = tonumber(safe(function() return idx:get() end, 0)) or 0,
        cont = BD.laCopy(safe(function() return cont:get() end, nil)),
    }
    -- only container -> player moves (Loot All); a player rearranging their own bag is left alone
    if not (dnValid(r.from) and dnValid(r.to)) or r.from:GetAddress() == r.to:GetAddress() then return end
    -- a trader keeps the rest of the stack after a sale, which looks like a
    -- refused move: trying again bought the same thing over and over
    if BD.isShop(r.from) or BD.isShop(r.to) then return end
    BD.la.q[#BD.la.q + 1] = r
    BD.la.stamp = (BD.la.stamp or 0) + 1
    local mine = BD.la.stamp
    gameDelay(300, function() if BD.la.stamp == mine then pcall(BD.laRun) end end)
end
BD.isShop = function(jig)
    local o = safe(function() return jig:GetOwner() end, nil)
    return dnValid(o) and className(o):find("Trader") ~= nil
end
-- joiner: settlements are put together at runtime, by every machine for itself,
-- and the host's version arrives on top. So a joiner had two traders, crafting
-- stations and quest givers in one spot, and half the time used their own: a
-- shop the host knows nothing about, where the stock is empty and a sale never
-- finishes. Ours goes when the host's stands in the same place.
BD.TWINS = { "BP_TraderMaster_C", "BP_CraftingStation_C", "BP_CookingStation_C",
             "BP_QuestGiver_SettlementOfficer_C", "BP_AISpawner_SettlementSurvivors_C" }
BD.twinSweep = function()
    for _, cn in ipairs(BD.TWINS) do
        local mine, real = {}, {}
        for _, a in ipairs(safe(function() return FindAllOf(cn) end, nil) or {}) do
            if BD.here(a) and safe(function() return a.bReplicates end, false) then
                local role = safe(function() return a:GetLocalRole() end, 0)
                if type(role) == "userdata" then role = safe(function() return role:get() end, 0) end
                local l = safe(function() return a:K2_GetActorLocation() end, nil)
                if l and role ~= 0 then
                    local t = role == 3 and mine or real
                    t[#t + 1] = { a = a, c = className(a), l = l }
                end
            end
        end
        for _, m in ipairs(mine) do
            -- not from under an open window
            if safe(function() return m.a["CurrentlyInteracting?"] end, false) ~= true then
                for _, r in ipairs(real) do
                    if r.c == m.c and (r.l.X - m.l.X)^2 + (r.l.Y - m.l.Y)^2 + (r.l.Z - m.l.Z)^2 < 25 * 25 then
                        local ok = pcall(function() m.a:K2_DestroyActor() end)
                        log(("TW: removed our own copy of %s at %.0f,%.0f, the host's is there -> %s"):format(m.c, m.l.X, m.l.Y, tostring(ok)))
                        break
                    end
                end
            end
        end
    end
    BD.crateSweep()
end
-- The same goes for crates. Supply crates, hidden caches, briefcases and the
-- boxes in some buildings are put down by each game for itself: a joiner had
-- their own copy inside the host's, and it was always empty (ShariDC). Which of
-- the two F picked was luck. The host fills crates, so only the host's are real.
BD.crateSweep = function()
    BD.crateN = (BD.crateN or 0) + 1
    if BD.crateN % 3 ~= 1 or not worldSettled() then return end
    local n, was, now = 0, BD.crateOwn or {}, {}
    local me = safe(function() return dnLocalPC().Pawn end, nil)
    local open = dnValid(me) and safe(function() return me.BP_JigMultiplayer.InventoryWidgetRef:IsInViewport() end, false)
    for _, a in ipairs(safe(function() return FindAllOf("BP_LootContainer_C") end, nil) or {}) do
        if BD.here(a) and safe(function() return a:GetLocalRole() end, 0) == 3 and safe(function() return a.bReplicates end, false) then
            local k = a:GetAddress()
            now[k] = true
            -- seen twice, and not while an inventory is open
            if was[k] and not open then
                BD.PF.unmark(a)
                if pcall(function() a:K2_DestroyActor() end) then n = n + 1; now[k] = nil end
            end
        end
    end
    BD.crateOwn = now
    if n > 0 then log(("TW: removed %d empty crate(s) only this machine had"):format(n)) end
end
-- Flashlights and gun lights. Before a light comes on the game looks for a
-- charged battery in it, and only the host knows what is inside items: on a
-- joiner's machine every light, their own and everyone else's, was switched on
-- but stayed dark. And the host looks for a joiner's gun light battery in the
-- host's own pockets, so that one was dark for the host as well.
-- The host works out how bright each player's lights really are and puts that in
-- the scale of the player's flashlight part: the game sends it to everyone and
-- a light's scale does nothing to the light itself. (X = flashlight brightness,
-- Y = its reach, Z = gun light brightness, each / 1000, plus 1.)
BD.LT = { TAG = 0x53444C54, want = {}, atts = {}, pawns = {}, onTag = {}, hooked = {}, n = 0, DRAIN = 0.125,
    CLS = { "BP_TacticalLightLocalAttachment", "BP_SmallTacticalLightLocalAttachment", "BP_TacticalLaserLightComboLocalAttachment" },
    ON = 150000 }
BD.LT.gunOwner = function(att)
    local gun = safe(function() return att:GetAttachParentActor() end, nil)
    if not dnValid(gun) then return nil end
    local o = safe(function() return gun:GetOwner() end, nil)
    if not dnValid(o) or className(o) ~= "BP_PlayerCharacter_C" then o = safe(function() return gun:GetAttachParentActor() end, nil) end
    if dnValid(o) and className(o) == "BP_PlayerCharacter_C" then return o, gun end
    return nil
end
BD.LT.tagOf = function(att) return safe(function() return att.ActivateState.TagName:ToString() end, "None") end
-- which of an attachment's states have the light on: seen when the game switches it
BD.LT.hook = function()
    for _, cn in ipairs(BD.LT.CLS) do
        local base = "/Game/Inventory/Items/LocalAttachments/Tactical/" .. cn .. "." .. cn .. "_C:"
        if not BD.LT.hooked[cn] and dnValid(StaticFindObject(base .. "Event_Battery")) then
            BD.LT.hooked[cn] = true
            local ok, err = pcall(function()
                RegisterHook(base .. "Event_Battery", function(ctx, on)
                    if safe(function() return on:get() end, false) == true then BD.LT.lit = safe(function() return ctx:get():GetAddress() end, 0) end
                end)
                RegisterHook(base .. "Jig_SetAttachmentActiveState", function(ctx, tag)
                    local a = safe(function() return ctx:get():GetAddress() end, 1)
                    local t = safe(function() return tag:get().TagName:ToString() end, nil)
                    if t then BD.LT.onTag[cn .. t] = (BD.LT.lit == a) end
                    BD.LT.lit = nil
                end)
            end)
            log(("LT: gun light hooks on %s -> %s %s"):format(cn, tostring(ok), ok and "" or tostring(err):sub(1, 120)))
        end
    end
end
BD.LT.isOn = function(l) return BD.LT.onTag[l.cn .. BD.LT.tagOf(l.a)] == true end
BD.LT.find = function()
    local atts, pawns = {}, {}
    for _, cn in ipairs(BD.LT.CLS) do
        for _, a in ipairs(safe(function() return FindAllOf(cn .. "_C") end, nil) or {}) do
            if BD.here(a) and dnValid(safe(function() return a.SpotLight end, nil)) then
                local o = BD.LT.gunOwner(a)
                if o then atts[#atts + 1] = { a = a, cn = cn, o = o, oa = o:GetAddress(), id = bdGuid(safe(function() return a.AttachmentUID end, nil) or {}).A } end
            end
        end
    end
    for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
        if BD.here(p) and dnValid(safe(function() return p.Flashlight end, nil)) then pawns[#pawns + 1] = p end
    end
    BD.LT.atts, BD.LT.pawns = atts, pawns
end
-- host: a joiner switched a gun light
BD.LT.told = function(who, u)
    local k = who:GetAddress()
    BD.LT.want[k] = BD.LT.want[k] or {}
    BD.LT.want[k][u.C] = u.B == 1 or nil
    log(("LT: a joiner's gun light is %s"):format(u.B == 1 and "on" or "off"))
end
BD.LT.set = function(light, i, r)
    if math.abs((tonumber(safe(function() return light.Intensity end, 0)) or 0) - i) > 1 then pcall(function() light:SetIntensity(i) end) end
    if r and r > 0 and math.abs((tonumber(safe(function() return light.AttenuationRadius end, 0)) or 0) - r) > 1 then pcall(function() light:SetAttenuationRadius(r) end) end
end
BD.LT.host = function(slow)
    local gun = {}
    for _, l in ipairs(BD.LT.atts) do
        if dnValid(l.a) and dnValid(l.o) then
            local i = 0
            if safe(function() return l.o:IsLocallyControlled() end, true) then
                i = tonumber(safe(function() return l.a.SpotLight.Intensity end, 0)) or 0
            elseif BD.LT.want[l.oa] and BD.LT.want[l.oa][l.id] then
                if slow or l.charged == nil then
                    local good, val, ok2, left = {}, {}, {}, {}
                    local jig, uid = l.o.BP_JigMultiplayer, l.a.AttachmentUID
                    pcall(function() l.a.BatteryComponent:CheckBatteryLevel(jig, uid, good, val) end)
                    l.charged = good["Battery?"] == true and (tonumber(val.Value) or 0) > 0
                    if l.charged and slow then pcall(function() l.a.BatteryComponent:UseBattery(jig, uid, BD.LT.DRAIN, left, ok2) end) end
                end
                i = l.charged and BD.LT.ON or 0
                BD.LT.set(l.a.SpotLight, i)
            else
                BD.LT.set(l.a.SpotLight, 0)
            end
            gun[l.oa] = math.max(gun[l.oa] or 0, i)
        end
    end
    for _, p in ipairs(BD.LT.pawns) do
        if dnValid(p) and dnValid(p.Flashlight) then
            local f = p.Flashlight
            local on = safe(function() return p["FlashlightOn?"] end, false) == true
            local x = 1 + (on and (tonumber(f.Intensity) or 0) or 0) / 1000
            local y = 1 + (on and (tonumber(f.AttenuationRadius) or 0) or 0) / 1000
            local z = 1 + (gun[p:GetAddress()] or 0) / 1000
            local c = f.RelativeScale3D
            if math.abs(c.X - x) + math.abs(c.Y - y) + math.abs(c.Z - z) > 0.01 then
                f:SetRelativeScale3D({ X = x, Y = y, Z = z })
            end
        end
    end
end
BD.LT.joiner = function(slow)
    local pc = dnLocalPC()
    local me = pc and safe(function() return pc.Pawn end, nil)
    if not (dnValid(me) and className(me) == "BP_PlayerCharacter_C") then return end
    local mine, gun = me:GetAddress(), {}
    for _, p in ipairs(BD.LT.pawns) do
        if dnValid(p) and dnValid(p.Flashlight) then
            local f = p.Flashlight
            local c = f.RelativeScale3D
            local i = math.max(0, (c.X - 1) * 1000)
            -- off is instant, the host's word can be a moment old
            if safe(function() return p["FlashlightOn?"] end, false) ~= true then i = 0 end
            BD.LT.set(f, i, (c.Y - 1) * 1000)
            gun[p:GetAddress()] = math.max(0, (c.Z - 1) * 1000)
        end
    end
    BD.LT.said = BD.LT.said or {}
    for _, l in ipairs(BD.LT.atts) do
        if dnValid(l.a) and dnValid(l.o) then
            local on = BD.LT.isOn(l)
            if l.oa == mine and (BD.LT.said[l.id] or false) ~= on then
                BD.LT.said[l.id] = on
                bdForward(me, me.BP_JigMultiplayer, { A = BD.LT.TAG, B = on and 1 or 0, C = l.id, D = 0 })
            end
            BD.LT.set(l.a.SpotLight, on and gun[l.oa] or 0)
        end
    end
end
BD.LT.tick = function()
    local host = dnIsHost()
    if host and not dnCoop() then return end
    BD.LT.n = BD.LT.n + 1
    local slow = BD.LT.n % 7 == 0
    if slow or BD.LT.n == 1 then
        -- attachments keep what we know about them between looks
        local old = {}
        for _, l in ipairs(BD.LT.atts) do old[l.oa .. "/" .. l.id] = l.charged end
        BD.LT.hook()
        BD.LT.find()
        for _, l in ipairs(BD.LT.atts) do l.charged = old[l.oa .. "/" .. l.id] end
    end
    if host then BD.LT.host(slow) else BD.LT.joiner(slow) end
end
BD.laRun = function()
    local q = BD.la.q
    BD.la.q = {}
    local left, seen = {}, {}
    for _, r in ipairs(q) do
        local k = ("%d.%d.%d.%d"):format(r.uid.A, r.uid.B, r.uid.C, r.uid.D)
        if not seen[k] and dnValid(r.from) and BD.laHas(r.from, r.uid) then left[#left + 1] = r end
        seen[k] = true
    end
    if #left == 0 then return end
    BD.la.fixed = 0
    log(("LA: %d Loot All item(s) were refused - moving them again"):format(#left))
    do
        local c, d = left[1].cont or {}, {}
        for k, v in pairs(c) do d[#d + 1] = k:match("^([%a]+)") .. "=" .. (type(v) == "table" and ("%d/%d"):format(v.A or 0, v.B or 0) or tostring(v)) end
        log("LA: container " .. table.concat(d, " "))
    end
    local step = 0
    local function tryOne(r, tries)
        if not (dnValid(r.from) and BD.laHas(r.from, r.uid)) then
            BD.la.fixed = BD.la.fixed + 1
            -- Out of the joiner's own bag: the game tells everyone but them, they
            -- are meant to have moved it on their screen already. That move was
            -- refused, so without this they kept a copy (ShariDC's Phantasm).
            if dnValid(r.caller) and dnValid(r.from) and r.from:GetAddress() == r.caller:GetAddress() then
                local ok2, e2 = pcall(function() r.caller:CLIENT_ItemRemoved(r.uid, r.from, true) end)
                if not ok2 then log("LA: couldn't take the copy off their screen: " .. tostring(e2):sub(1, 120)) end
            end
            return true
        end
        local idx = (tries == 0) and -1 or (r.idx + tries)
        BD.la.retrying = true
        local ok, err = pcall(function()
            r.caller:SERVER_RequestMoveItemToAnotherComp(r.from, r.to, r.uid, r.rot, idx, r.cont, 0, { A = 0, B = 0, C = 0, D = 0 }, 0)
        end)
        BD.la.retrying = false
        if not ok and tries == 0 then log("LA: re-move failed: " .. tostring(err):sub(1, 150)) end
        return false
    end
    -- up to 8 slots per item per 0.1 s, in order. The answer is there at once; one
    -- try per 0.15 s took 4 s for the third gun into a crate.
    local i, tries = 1, 0
    gameLoop(100, function()
        local r = left[i]
        if not r then
            log(("LA: done, %d item(s) moved on retry"):format(BD.la.fixed))
            return true
        end
        for _ = 1, 8 do
            if tryOne(r, tries) then i, tries = i + 1, 0; return end
            if tries >= 96 then
                log("LA: no room for an item after 96 tries")
                i, tries = i + 1, 0
                return
            end
            tries = tries + 1
        end
    end)
end
-- The grass that bends around your feet: every frame the player calls Grass(), a
-- reliable server call (100 a second at 100 fps). When the host doesn't answer for
-- a few seconds (its game hangs, the connection hiccups) those fill the joiner's
-- queue and the game closes the connection, long before its own 60 s limit. All
-- the call does is tell the grass where the player stands, and on the host that
-- even moved the host's own spot. So on a joiner it is a plain local call: nothing
-- sent, and their own grass bends. A host gets the game's flags back.
BD.GR = { NET = 0x40 | 0x80 | 0x200000 }   -- Net, NetReliable, NetServer
BD.GR.tick = function()
    local f = StaticFindObject("/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C:Grass")
    if not dnValid(f) then return end
    local now = f:GetFunctionFlags()
    -- Not before our own body is here: the game numbers a class's network calls the
    -- first time that class comes in, and leaves out one without these flags. Every
    -- number after it is then off by one, and the join is cut off as loading ends.
    local off = false
    if not dnIsHost() then
        local p = safe(function() return dnLocalPC().Pawn end, nil)
        off = dnValid(p) and safe(function() return p.Role end, 0) == 2 and className(p) == "BP_PlayerCharacter_C"
    end
    local want = off and (now & ~BD.GR.NET) or (now | BD.GR.NET)
    if now == want then return end
    f:SetFunctionFlags(want)
    log(("GR: grass call %X -> %X"):format(now, f:GetFunctionFlags()))
end
-- An item that lands in the open window. When its spot is still taken on the
-- joiner's screen (two answers crossing on the way) the game drops it without a
-- word: the host has it, the window doesn't show it until it is opened again.
-- So look a moment later, and have the host send that one item once more.
-- (Never ask for the whole crate again with SERVER_RequestData: filling a window
-- deletes every item it can't place. And no lists of structs from Lua, that
-- crashes the game: what is inside the item goes one by one.)
BD.IW = { TAG = 0x53444957, n = 0, tx = 0, asked = {},
    IT = "ContainerItems_16_16E3D87B4C0AC5D6C9C861B96B5ABA8B", ID = "UniqueServerID_37_C49AE0DA449ACAE3BE4633A263303B68",
    MO = "ContainerMotherID_38_33D59C5047C31FF0367835AAF5ABE05D" }
BD.IW.has = function(jig, fn, g)
    local o = {}
    pcall(function() jig[fn](jig, g, o) end)
    for _, v in pairs(o) do if dnValid(v) then return true end end
    return false
end
BD.IW.check = function(jig, id, box)
    local me = safe(function() return dnLocalPC().Pawn end, nil)
    local mine = dnValid(me) and safe(function() return me.BP_JigMultiplayer end, nil)
    if not dnValid(mine) or not dnValid(jig) then return end
    -- window closed, or the item is in it. A copy still in the bag doesn't count:
    -- that one is dead, the item itself is in the crate
    if not BD.IW.has(jig, "MainDeepSearchContainer", box) or BD.IW.has(jig, "DeepSearchForItem", id) then return end
    -- the answer comes through the hook below as well: at most 4 times per item in 30 s
    local k, now = id.A .. "," .. id.B .. "," .. id.C, os.clock()
    local a = BD.IW.asked[k]
    if not a or now - a.t > 30 then
        for q, v in pairs(BD.IW.asked) do if now - v.t > 30 then BD.IW.asked[q] = nil end end
        a = { t = now, n = 0 }
        BD.IW.asked[k] = a
    end
    if a.n >= 4 or now - (a.last or -9) < 0.4 then return end
    a.n, a.last = a.n + 1, now
    local ok = bdForward(me, mine, { A = BD.IW.TAG, B = id.A, C = id.B, D = id.C })
    BD.IW.n = BD.IW.n + 1
    if BD.IW.n <= 20 then log(("IW: an item didn't show up in the open window, asked for it again (%d) -> %s"):format(a.n, tostring(ok))) end
    gameDelay(1200, function() pcall(BD.IW.check, jig, id, box) end)
end
BD.IW.hook = function()
    if BD.IW.hk or dnIsHost() or not dnValid(StaticFindObject(BD_JIG .. "MC_AddNewItem")) then return end
    BD.IW.hk = true
    local function look(jig, info)
        if dnIsHost() or not dnValid(jig) or safe(function() return #jig.LocalJSIContainers end, 0) == 0 or BD.isShop(jig) then return end
        local it = info:get()
        local id, box = bdGuid(it[BD.IW.ID]), bdGuid(it[BD.IW.MO])
        gameDelay(500, function() pcall(BD.IW.check, jig, id, box) end)
    end
    local a = pcall(RegisterHook, BD_JIG .. "MC_AddNewItem", function(ctx, info) pcall(function() look(ctx:get(), info) end) end)
    local b = pcall(RegisterHook, BD_JIG .. "CLIENT_AddNewItem", function(_, info, _, comp) pcall(function() look(comp:get(), info) end) end)
    log(("IW: window hooks %s/%s"):format(tostring(a), tostring(b)))
end
-- host: Two items on one spot of a joiner's bag, or one on a spot their screen
-- has something else on. The screen can only show one of them, and after they
-- come back the other one is still missing. Move it to a free spot; without one,
-- put it on the ground at their feet.
BD.BS = { COL = "Columns_4_1D84448048078D988999ABA138CE1809", ROW = "Rows_6_78B4BC5B449017D63758E79844375AE9",
    CID = "ReplicationUID_23_EB27D09649B6E02591DCA98708B06332", AT = "SlotIndex_6_8ED1F34A4AF1D565616883B80192E3DD",
    ROT = "Rotated_9_3CFE5D9342A81FB1FF17DEB7B491CE56", INF = "ItemInfo_25_937A083B4BD3D9B590E0A69C76A4F6F7",
    VEC = "ItemVec_13_4DB12E4E4F80730BD25ACFA6FA51AD0A", DA = "ItemID_28_01CA27D84AF7D1014D9E2E83894C1848",
    N = "Count_8_DD79AF2A46126A338C8DCCB4616D91CD" }
-- the bags with a grid (slots for one item have -1 columns)
BD.BS.read = function(jig)
    local S, out = BD.BS, {}
    local mc = jig.MainJigContainers
    for i = 1, #mc do
        local w, h = mc[i][S.COL], mc[i][S.ROW]
        if w > 0 and h > 0 then
            local c = { id = bdGuid(mc[i][S.CID]), w = w, h = h, items = {} }
            local its = mc[i][BD.IW.IT]
            for k = 1, #its do
                local it = its[k]
                local inf = it[S.INF]
                local da, v = inf[S.DA], inf[S.VEC]
                c.items[k] = { g = bdGuid(it[BD.IW.ID]), at = it[S.AT], rot = it[S.ROT] == true, x = math.floor(v.X), y = math.floor(v.Y),
                    n = math.max(1, inf[S.N]), name = dnValid(da) and bdPath(da):match("([%w_]+)$") or "?" }
            end
            out[#out + 1] = c
        end
    end
    return out
end
-- the squares an item covers, nil when it sticks out
BD.BS.cells = function(c, at, x, y, rot)
    if rot then x, y = y, x end
    local cx, cy = at % c.w, at // c.w
    if at < 0 or x < 1 or y < 1 or cx + x > c.w or cy + y > c.h then return nil end
    local t = {}
    for b = 0, y - 1 do for a = 0, x - 1 do t[#t + 1] = at + a + b * c.w end end
    return t
end
BD.BS.same = function(a, b) return a and b and a.A == b.A and a.B == b.B and a.C == b.C end
BD.BS.where = function(jig, g)
    for _, c in ipairs(BD.BS.read(jig)) do
        for _, it in ipairs(c.items) do if BD.BS.same(it.g, g) then return it, c end end
    end
end
-- bad: an item their screen refused. Returns the items to send again.
BD.BS.fix = function(who, bad)
    local S, jig, again = BD.BS, who.BP_JigMultiplayer, {}
    local function move(c, it, at, rot) return pcall(function() jig:SERVER_SameContainer_MoveToIndex(jig, it.g, c.id, at, rot, 0) end) end
    for _, c in ipairs(S.read(jig)) do
        local used, todo = {}, {}
        for _, it in ipairs(c.items) do
            local cells, hit = S.cells(c, it.at, it.x, it.y, it.rot), nil
            for _, q in ipairs(cells or {}) do hit = hit or used[q] end
            if hit or S.same(it.g, bad) then
                todo[#todo + 1] = { it = it, on = hit }
                -- their screen has something there that we don't know of
                if not hit then for _, q in ipairs(cells or {}) do used[q] = { ghost = true } end end
            else
                for _, q in ipairs(cells or {}) do used[q] = it end
            end
        end
        for _, m in ipairs(todo) do
            local it, done, tried = m.it, nil, 0
            for _, rot in ipairs(it.x == it.y and { it.rot } or { it.rot, not it.rot }) do
                for at = 0, c.w * c.h - 1 do
                    local cells = not done and tried < 6 and S.cells(c, at, it.x, it.y, rot)
                    for _, q in ipairs(cells or {}) do if used[q] then cells = nil; break end end
                    if cells then
                        tried = tried + 1
                        move(c, it, at, rot)
                        local now, nc = S.where(jig, it.g)
                        if now and now.at == at and now.rot == rot and S.same(nc.id, c.id) then
                            done = at
                            for _, q in ipairs(cells) do used[q] = it end
                        end
                    end
                end
            end
            local what = m.on and ("was on the same spot as " .. tostring(m.on.name)) or "was on a spot their screen has taken"
            if done then
                again[#again + 1] = it.g
                log(("BS: a joiner's %s x%d %s (%d), moved it to %d"):format(it.name, it.n, what, it.at, done))
            else
                local ok = pcall(function() jig:SERVER_RequestDropItem(it.g, it.n, jig) end)
                log(("BS: a joiner's %s x%d %s (%d) and there's no room, put it at their feet -> %s"):format(it.name, it.n, what, it.at, tostring(ok)))
            end
            -- moving it off freed the squares of the one that stays: take them again
            if m.on and not m.on.ghost then
                move(c, m.on, m.on.at, m.on.rot)
                again[#again + 1] = m.on.g
            end
        end
    end
    return again
end
-- host, once their things are loaded: also brings back what older versions lost sight of
BD.BS.check = function(who)
    for _, g in ipairs(BD.BS.fix(who)) do BD.IW.rx(who, { B = g.A, C = g.B, D = g.C, moved = true }) end
end
-- host: send it again, then what is inside it
BD.IW.rx = function(who, u)
    if not u.moved then
        -- sending it again didn't help the first time: look at the spot itself
        local k, now = u.B .. "," .. u.C .. "," .. u.D, os.clock()
        local a = BD.IW.askedBy and BD.IW.askedBy[k]
        if not a or now - a.t > 30 then
            BD.IW.askedBy = BD.IW.askedBy or {}
            for q, v in pairs(BD.IW.askedBy) do if now - v.t > 30 then BD.IW.askedBy[q] = nil end end
            a = { t = now, n = 0 }
            BD.IW.askedBy[k] = a
        end
        a.n = a.n + 1
        if a.n >= 3 then
            local good, e = pcall(BD.BS.fix, who, { A = u.B, B = u.C, C = u.D })
            if not good then log("BS: " .. tostring(e):sub(1, 200)) end
            for _, g in ipairs(good and e or {}) do
                if g.A ~= u.B or g.B ~= u.C then BD.IW.rx(who, { B = g.A, C = g.B, D = g.C, moved = true }) end
            end
        end
    end
    local pj, l = who.BP_JigMultiplayer, who:K2_GetActorLocation()
    if not BD.IW.IN then
        pj:GetClass():ForEachProperty(function(q)
            if q:GetFName():ToString() == "MainJigContainers" then
                q:GetInner():GetStruct():ForEachProperty(function(f)
                    local k = f:GetFName():ToString()
                    if k:find("^InContainerUID") then BD.IW.IN = k end
                end)
            end
        end)
    end
    local jigs = { pj }
    for _, cn in ipairs({ "BP_JigMultiplayer_C", "BP_JigComponent_C" }) do
        for _, j in ipairs(safe(function() return FindAllOf(cn) end, nil) or {}) do
            local o = dnValid(j) and safe(function() return j:GetOwner() end, nil)
            local q = dnValid(o) and className(o) ~= "BP_PlayerCharacter_C" and safe(function() return o:K2_GetActorLocation() end, nil)
            if q and (q.X - l.X)^2 + (q.Y - l.Y)^2 + (q.Z - l.Z)^2 < 800 * 800 and not BD.isShop(j) then jigs[#jigs + 1] = j end
        end
    end
    local function same(a, b) return a.A == b.A and a.B == b.B and a.C == b.C end
    local sent = 0
    local function send(j, it, depth)
        local id = bdGuid(it[BD.IW.ID])
        pj:CLIENT_AddNewItem(it, {}, j, id)
        sent = sent + 1
        local mc = j.MainJigContainers
        for i = 1, (depth < 5 and BD.IW.IN) and #mc or 0 do
            if same(bdGuid(mc[i][BD.IW.IN]), id) then
                local its = mc[i][BD.IW.IT]
                for k = 1, #its do send(j, its[k], depth + 1) end
            end
        end
    end
    local want = { A = u.B, B = u.C, C = u.D }
    for _, j in ipairs(jigs) do
        local mc = j.MainJigContainers
        for i = 1, #mc do
            local its = mc[i][BD.IW.IT]
            for k = 1, #its do
                if same(bdGuid(its[k][BD.IW.ID]), want) then
                    if u.moved or j:GetAddress() ~= pj:GetAddress() then pj:CLIENT_ItemRemoved(bdGuid(its[k][BD.IW.ID]), pj, true) end
                    send(j, its[k], 0)
                    BD.IW.tx = BD.IW.tx + 1
                    if BD.IW.tx <= 20 then log(("IW: sent a joiner an item their window missed (%d with what's inside)"):format(sent)) end
                    return
                end
            end
        end
    end
end
-- Vehicles for joiners. Getting in is all single-player code: the vehicle
-- attaches GetPlayerCharacter(0) to itself and the driving component feeds
-- that player's keys into the vehicle's movement - on a joiner's machine
-- that only moves their own copy, which the host overwrites. So:
--   joiner gets in  -> tells the host ("SDVE" + class hash + X/Y); the host
--                      seats the joiner's character in that vehicle
--   joiner drives   -> their movement keys go to the host 20x a second
--                      ("SDVI"); the host sets throttle / brake / steering
--                      on the real vehicle, whose movement replicates back
--   joiner gets out -> "SDVX"; the host unseats them by the driver door
BD.VEH_IN, BD.VEH_OUT, BD.VEH_INPUT = 0x53445645, 0x53445658, 0x53445649
BD.VEH_GAS, BD.VEH_FIX = 0x53445647, 0x53445646
BD.vh = { seat = {}, keys = {} }
BD.vehMove = function(v)
    return safe(function() return v.VehicleMovementComponent end, nil) or safe(function() return v:GetVehicleMovementComponent() end, nil)
end
BD.vehFind = function(u)
    local best, bd = nil, 600 * 600
    for _, v in ipairs(safe(function() return FindAllOf("BP_VehicleMaster_C") end, nil) or {}) do
        local l = dnValid(v) and safe(function() return v:K2_GetActorLocation() end, nil)
        if l and bdHash(className(v)) == u.B then
            local d = (l.X - u.C)^2 + (l.Y - u.D)^2
            if d < bd then best, bd = v, d end
        end
    end
    return best
end
-- Who sits where: whoever got in first drives, host or joiner (SrKWaLLa: the
-- host took the wheel from a friend who was driving). 0 = driver, 1 = front
-- right, 2 = behind the driver, 3 = back right. The host's own game always
-- treats the host as the driver, so while a joiner drives with the host in the
-- car, the joiner's inputs are put back over the host's keys (BD.vehHostKeys).
BD.vehHostIn = function(v)
    local pc = dnLocalPC()
    local me = pc and safe(function() return pc.Pawn end, nil)
    local a = dnValid(me) and safe(function() return me:GetAttachParentActor() end, nil)
    return a and dnValid(a) and a:GetAddress() == v:GetAddress() or false
end
-- the host's turn in the order of getting in, for the car they're in now
BD.vehHostN = function(v)
    if not BD.vehHostIn(v) then return nil end
    local h = BD.vh.host
    if not h or h.v ~= v:GetAddress() then
        BD.vh.n = (BD.vh.n or 0) + 1
        h = { v = v:GetAddress(), n = BD.vh.n }
        BD.vh.host = h
    end
    return h.n
end
BD.vehPlace = function(seat)
    local hn = BD.vehHostN(seat.v)
    local n = (hn and hn < seat.n) and 1 or 0
    for _, s in pairs(BD.vh.seat) do
        if s ~= seat and s.n < seat.n and dnValid(s.v) and dnValid(s.who) and s.v:GetAddress() == seat.v:GetAddress() then n = n + 1 end
    end
    return math.min(n, 3)
end
BD.vehSit = function(seat)
    local v, who, place = seat.v, seat.who, BD.vehPlace(seat)
    if seat.place == place then return end
    seat.place = place
    local seatComp = safe(function() return v.PlayerLocation end, nil)
    local how = "seat"
    if not (dnValid(seatComp) and pcall(function() who:K2_AttachToComponent(seatComp, FName("None"), 2, 2, 1, false) end)) then
        how = "car origin (no seat found)"
        pcall(function() who:K2_AttachToActor(v, FName("None"), 2, 2, 1, false) end)
    elseif place > 0 then
        local y = safe(function() return seatComp.RelativeLocation.Y end, -44) or -44
        pcall(function() who:K2_SetActorRelativeLocation({ X = place >= 2 and -90 or 0, Y = place % 2 == 1 and -2 * y or 0, Z = 0 }, false, {}, true) end)
    end
    log(("VH: joiner is %s %s, attached at the %s"):format(place == 0 and "driving" or "a passenger in", className(v), how))
end
-- host: put a driving joiner's last inputs on the car
BD.vehApply = function(seat)
    local mc, i = BD.vehMove(seat.v), seat.inp
    if not i or not dnValid(mc) then return end
    pcall(function() mc:SetThrottleInput(i.t) end)
    pcall(function() mc:SetBrakeInput(i.b) end)
    pcall(function() mc:SetSteeringInput(i.s) end)
    pcall(function() mc:SetHandbrakeInput(i.h) end)
end
-- host: my keys just ran; if a friend is driving this car, theirs count
BD.vehHostKeys = function()
    local s = BD.vh.driver
    if s and dnValid(s.v) and dnValid(s.who) then BD.vehApply(s) end
end
-- host: swap seats when the host gets in or out, and forget joiners who left
BD.vehSeats = function()
    local driver
    for _, s in pairs(BD.vh.seat) do
        if dnValid(s.v) and dnValid(s.who) and BD.vehHostIn(s.v) then
            if BD.vehPlace(s) == 0 then driver = s end
            BD.vh.hostCar = s.v
        end
    end
    if BD.vh.driver ~= driver then
        BD.vh.driver = driver
        log("VH: " .. (driver and "a friend is driving, I'm a passenger" or "no friend is driving me now"))
    end
    -- the host's own body: beside a driving friend, else back behind the wheel
    local car = BD.vh.hostCar
    if car and dnValid(car) and BD.vehHostIn(car) then
        local want = driver and 1 or 0
        if BD.vh.hostPlace ~= want then
            BD.vh.hostPlace = want
            local pc = dnLocalPC()
            -- the host hangs on the car itself, not on the seat: measured from the
            -- car's middle. (0,0,0) is under the floor, where their body tips the car.
            pcall(function()
                local l = car.PlayerLocation.RelativeLocation
                pc.Pawn:K2_SetActorRelativeLocation({ X = l.X, Y = want == 1 and -l.Y or l.Y, Z = l.Z }, false, {}, true)
            end)
        end
    else
        BD.vh.hostCar, BD.vh.hostPlace = nil, nil
    end
    for k, s in pairs(BD.vh.seat) do
        if not (dnValid(s.v) and dnValid(s.who)) then
            BD.vh.seat[k] = nil
        else
            BD.vehSit(s)
        end
    end
end
BD.vehRx = function(who, u)
    local key = who:GetAddress()
    local seat = BD.vh.seat[key]
    if u.A == BD.VEH_IN then
        local v = BD.vehFind(u)
        if not v then log(("VH: a joiner got into a vehicle I can't find (at %.0f,%.0f, type %d)"):format(u.C, u.D, u.B)); return end
        BD.vh.n = (BD.vh.n or 0) + 1
        BD.vh.seat[key] = { v = v, who = who, n = BD.vh.n }
        pcall(function() who.CharacterMovement:DisableMovement() end)
        pcall(function() who:SetActorEnableCollision(false) end)
        -- Seat them where the game seats a driver: its PlayerLocation scene
        -- component on the vehicle mesh (~170 up on a pickup). Snapping to the
        -- actor itself put the character's middle at the car's floor-level
        -- origin, legs under the car, and that attachment replicates to
        -- everyone, the joiner included.
        BD.vehSit(BD.vh.seat[key])
    elseif u.A == BD.VEH_INPUT and seat and dnValid(seat.v) then
        if BD.vehPlace(seat) ~= 0 then return end   -- a passenger's keys do nothing
        local mc = BD.vehMove(seat.v)
        if not dnValid(mc) then return end
        local b = u.B
        local throttle = (b & 1 ~= 0) and 1.0 or 0.0
        local brake = (b & 2 ~= 0) and 1.0 or 0.0
        local hand = (b & 4 ~= 0)
        local steer = math.max(-1.0, math.min(1.0, u.C / 1000.0))
        seat.inp = { t = throttle, b = brake, s = steer, h = hand }
        BD.vehApply(seat)
        BD.vh.inputs = (BD.vh.inputs or 0) + 1
    elseif u.A == BD.VEH_OUT and seat then
        local place = BD.vehPlace(seat)
        BD.vh.seat[key] = nil
        if BD.vh.driver == seat then BD.vh.driver = nil end
        local v = seat.v
        local mc = dnValid(v) and BD.vehMove(v)
        -- only park the car when its driver leaves: the handbrake used to go on
        -- under a host who was still sitting in it, and nothing let it off
        if place == 0 and dnValid(mc) and not BD.vehHostIn(v) then
            pcall(function() mc:SetThrottleInput(0.0) end); pcall(function() mc:SetSteeringInput(0.0) end)
            pcall(function() mc:SetHandbrakeInput(true) end)
        elseif place == 0 and dnValid(mc) then   -- the host takes over: let go of what the friend held
            seat.inp = { t = 0.0, b = 0.0, s = 0.0, h = false }
            BD.vehApply(seat)
        end
        pcall(function() who:K2_DetachFromActor(1, 1, 1) end)
        local l = dnValid(v) and safe(function() return v:K2_GetActorLocation() end, nil)
        local r = dnValid(v) and safe(function() return v:GetActorRightVector() end, nil)
        if l and r then
            local side = (place % 2 == 1) and -250 or 250   -- passengers on the right get out on the right
            pcall(function() who:SetActorEnableCollision(true) end)   -- or the teleport finds every spot free
            for _, t in ipairs({ { side, 120 }, { -side, 120 }, { side, 300 }, { 0, 350 } }) do
                local ok, did = pcall(function() return who:K2_TeleportTo({ X = l.X - r.X * t[1], Y = l.Y - r.Y * t[1], Z = l.Z + t[2] }, who:K2_GetActorRotation()) end)
                if ok and did == true then break end
            end
        end
        pcall(function() who:SetActorEnableCollision(true) end)
        pcall(function() who.CharacterMovement:SetMovementMode(1, 0) end)
        log(("VH: joiner got out (%d inputs relayed)"):format(BD.vh.inputs or 0))
    end
end
-- joiner side
BD.vehSend = function(code, v, b, c)
    local me = (function()
        local pc = dnLocalPC()
        return pc and safe(function() return pc.Pawn end, nil)
    end)()
    local jig = dnValid(me) and safe(function() return me.BP_JigMultiplayer end, nil)
    if not dnValid(jig) then return false end
    if code == BD.VEH_INPUT then return bdForward(me, jig, { A = code, B = b, C = c, D = 0 }) end
    local l = safe(function() return v:K2_GetActorLocation() end, nil) or { X = 0, Y = 0 }
    return bdForward(me, jig, { A = code, B = bdHash(className(v)), C = bdI32(l.X), D = bdI32(l.Y) })
end
-- Fuel, damage and paint are rolled by each game on its own, so a joiner saw
-- another colour, 0% fuel and a smoking wreck. Four times a second the host
-- tells each joiner about the vehicle nearest to them (k = 99): fuel % x
-- health % x colour x a check digit of the class.
BD.VK = 99
-- A removed actor stays "valid" at 0,0,0 for up to a minute. A dead body and a
-- car that went out of range met there, and the body was put in the car.
BD.here = function(a) return dnValid(a) and not safe(function() return a.bActorIsBeingDestroyed end, false) end
BD.vehCars = function()
    local now = os.clock()
    if now - (BD.vh.carsAt or -10) > 2 then
        BD.vh.carsAt, BD.vh.cars = now, {}
        local host = dnIsHost()
        for _, v in ipairs(safe(function() return FindAllOf("BP_VehicleMaster_C") end, nil) or {}) do
            if BD.here(v) and (host or safe(function() return v:GetLocalRole() end, 0) ~= 3) then BD.vh.cars[#BD.vh.cars + 1] = { v = v, h = bdHash(className(v)) % 9 } end
        end
    end
    return BD.vh.cars
end
BD.vehNear = function(p, h, max)
    local l = safe(function() return p:K2_GetActorLocation() end, nil)
    local best, bd = nil, (max or 3000) ^ 2
    for _, c in ipairs(l and BD.vehCars() or {}) do
        if BD.here(c.v) and (not h or c.h == h) then
            local k = safe(function() return c.v:K2_GetActorLocation() end, nil)
            local d = k and ((k.X - l.X) ^ 2 + (k.Y - l.Y) ^ 2) or 1e18
            if d < bd then best, bd = c, d end
        end
    end
    return best
end
BD.vehTell = function()
    if not PK.on then return end
    BD.vh.told = BD.vh.told or {}
    local now = os.clock()
    for a, e in pairs(PK.idx or {}) do
        local c = dnValid(e.p) and BD.vehNear(e.p, nil, 3000)
        if c then
            local f, h = safe(function() return c.v.FuelComponent end, nil), safe(function() return c.v.VehicleHealthComponent end, nil)
            local function pct(o, cur, max)
                local x = safe(function() return o[cur] / o[max] end, 1) or 1
                return x <= 0 and 0 or math.max(1, math.min(100, math.floor(x * 100 + 0.5)))
            end
            local col = math.max(0, math.min(9, math.floor(safe(function() return c.v.VehicleColor end, 0) or 0)))
            local val = ((pct(f, "CurrentFuel", "MaxFuel") * 101 + pct(h, "CurrentHealth", "MaxHealth")) * 10 + col) * 9 + c.h
            local t = BD.vh.told[a]
            if not t or t.v ~= val or now - t.at > 3 then
                BD.vh.told[a] = { v = val, at = now }
                pcall(function() e.p:Client_UpdateOxygenUI(PK.OXY - (BD.VK * 1000000 + val)) end)
            end
        end
    end
end
-- joiner: the numbers for the vehicle nearest to us
BD.vehHear = function(me, val)
    local c = BD.vehNear(me, val % 9, 3500)
    if not c then return end
    val = val // 9
    local col = val % 10; val = val // 10
    local h, f = val % 101, val // 101
    local fc, hc = safe(function() return c.v.FuelComponent end, nil), safe(function() return c.v.VehicleHealthComponent end, nil)
    if dnValid(fc) then pcall(function() fc.CurrentFuel = fc.MaxFuel * f / 100.0; fc.Empty = f == 0 end) end
    if dnValid(hc) then pcall(function() hc.CurrentHealth = hc.MaxHealth * h / 100.0 end) end
    if c.hp ~= h then
        c.hp = h
        pcall(function() c.v:VehicleEngineFX(true) end)   -- smoke and fire go by the health
    end
    if BD.vh.mine and dnValid(BD.vh.mine) and BD.vh.mine:GetAddress() == c.v:GetAddress() then
        pcall(function() fc:UpdateUIFuel() end); pcall(function() hc:UpdateUIHealth() end)
    end
    local old = safe(function() return c.v.VehicleColor end, nil)
    if old and old ~= col then
        local ok = pcall(function()
            local cs = c.v.Colors
            local function mat(i) local m = cs[i + 1]; return safe(function() return m:get() end, nil) or m end
            local from, to = mat(old), mat(col)
            if not dnValid(to) then return end
            for i = 0, c.v.Mesh:GetNumMaterials() - 1 do
                local m = c.v.Mesh:GetMaterial(i)
                if dnValid(m) and dnValid(from) and m:GetAddress() == from:GetAddress() then c.v.Mesh:SetMaterial(i, to) end
            end
            c.v.VehicleColor = col
        end)
        log(("VH: painted %s like the host's (%d -> %d) -> %s"):format(className(c.v), old, col, tostring(ok)))
    end
end
-- Joiner: another player in a vehicle isn't attached here, so they were drawn
-- at the vehicle's origin, lying under it. Their replicated spot is exactly
-- that origin, somewhere nobody can stand; seat them until it moves away.
BD.vehRiders = function()
    local now = os.clock()
    if now - (BD.vh.plAt or -10) > 2 then BD.vh.plAt, BD.vh.pl = now, safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {} end
    BD.vh.ride = BD.vh.ride or {}
    for _, p in ipairs(BD.vh.pl) do
        if BD.here(p) and not safe(function() return p:IsLocallyControlled() end, true) then
            local a = p:GetAddress()
            local r = BD.vh.ride[a]
            local m = safe(function() return p.ReplicatedMovement.Location end, nil)
            local function off(v)
                local k = m and safe(function() return v:K2_GetActorLocation() end, nil)
                if not k then return 1e9, 1e9 end
                return math.sqrt((k.X - m.X) ^ 2 + (k.Y - m.Y) ^ 2), m.Z - k.Z
            end
            if r then
                local flat, spd = 1e9, 0
                if dnValid(r.v) then
                    flat = off(r.v)
                    local k = safe(function() return r.v:K2_GetActorLocation() end, nil)
                    if k and r.at then spd = math.sqrt((k.X - r.x) ^ 2 + (k.Y - r.y) ^ 2) / math.max(0.05, now - r.at) end
                    if k then r.x, r.y, r.at = k.X, k.Y, now end
                end
                -- a moving car runs ahead of the last update; the doors are ~150 away
                r.out = flat > 90 + spd * 0.4 and r.out + 1 or 0
                if BD.vh.rideFirst[a] and dnValid(r.v) then
                    -- one other person in my car: they sit where I don't
                    local seat = r.v.PlayerLocation
                    local me = dnLocalPC().Pawn
                    local mine = BD.vh.mine and dnValid(BD.vh.mine) and BD.vh.mine:GetAddress() == r.v:GetAddress()
                    local drive = mine and math.abs(me.RootComponent.RelativeLocation.Y) < 10
                    if r.beside ~= drive then
                        r.beside = drive
                        pcall(function() p:K2_SetActorRelativeLocation({ X = 0, Y = drive and -2 * seat.RelativeLocation.Y or 0, Z = 0 }, false, {}, true) end)
                    end
                end
                if r.out >= 2 then
                    BD.vh.ride[a] = nil
                    pcall(function() p:K2_DetachFromActor(1, 1, 1) end)
                    pcall(function() p:SetActorEnableCollision(true) end)
                    if m then pcall(function() p:K2_SetActorLocation({ X = m.X, Y = m.Y, Z = m.Z }, false, {}, true) end) end
                end
            else
                local c = m and not dnValid(safe(function() return p:GetAttachParentActor() end, nil)) and BD.vehNear(p, nil, 400)
                local flat, dz = 1e9, 0
                if c then flat, dz = off(c.v) end
                -- standing is 80 above the origin; our car can ride up on the body under it
                -- in the wheel seat myself: the other one sits beside me
                if flat < 60 and dz < 40 and dz > -120 then
                    local seat = safe(function() return c.v.PlayerLocation end, nil)
                    local taken = false
                    local mine = BD.vh.mine and dnValid(BD.vh.mine) and BD.vh.mine:GetAddress() == c.v:GetAddress()
                    for _, o in pairs(BD.vh.ride) do if dnValid(o.v) and o.v:GetAddress() == c.v:GetAddress() then taken = true end end
                    if dnValid(seat) and pcall(function() p:K2_AttachToComponent(seat, FName("None"), 2, 2, 1, false) end) then
                        if taken then pcall(function() p:K2_SetActorRelativeLocation({ X = mine and -90 or 0, Y = -2 * seat.RelativeLocation.Y, Z = 0 }, false, {}, true) end) end
                        BD.vh.rideFirst = BD.vh.rideFirst or {}; BD.vh.rideFirst[a] = not taken
                        pcall(function() p:SetActorEnableCollision(false) end)   -- their body pushed our car around
                        BD.vh.ride[a] = { v = c.v, out = 0 }
                        BD.vh.rideN = (BD.vh.rideN or 0) + 1
                        if BD.vh.rideN <= 5 then log("VH: put another player in their seat in " .. className(c.v)) end
                    end
                end
            end
        end
    end
end
-- Joiner: the same way out. One press is enough: still sitting there a second
-- after asking to get out of a car that stands still means the game refused.
-- Their game checks the driver's door even while the host drives, so a rock or
-- the other player at that door kept them in for good.
BD.vehJKey = function()
    local v = BD.vh.mine
    local pc = dnLocalPC()
    local me = pc and safe(function() return pc.Pawn end, nil)
    if not v or not dnValid(v) or not dnValid(me) or os.clock() - (BD.vh.inAt or 0) < 2 then return end
    local n = (BD.vh.jN or 0) + 1
    BD.vh.jN = n
    gameDelay(1000, function()
        if BD.vh.jN ~= n or BD.vh.mine ~= v or not dnValid(v) or not dnValid(me) then return end
        local q = safe(function() return v:GetVelocity() end, nil) or { X = 0, Y = 0, Z = 0 }
        local spd = math.sqrt(q.X ^ 2 + q.Y ^ 2 + q.Z ^ 2)
        local function door(fn) local t = {}; pcall(function() v[fn](v, t) end); return tostring(t["Can Exiting Car?"]) end
        log(("VH: asked to get out and still in %s: speed %.0f, driver's door free %s, other door free %s"):format(className(v), spd, door("CheckCanExitCarDriverSide"), door("CheckCanExitCarPassengerSide")))
        if spd > 150 then return end
        local l, rot = v:K2_GetActorLocation(), v:K2_GetActorRotation()
        for _, up in ipairs({ 150, 300 }) do
            pcall(function() v:K2_SetActorLocationAndRotation({ X = l.X, Y = l.Y, Z = l.Z + up }, rot, false, {}, true) end)
            pcall(function() v:ExitVehicle({}) end)   -- the hook on it tells the host
            if BD.vh.mine ~= v then break end
        end
        pcall(function() v:K2_SetActorLocationAndRotation({ X = l.X, Y = l.Y, Z = l.Z }, rot, false, {}, true) end)
        if BD.vh.mine == v then
            BD.vh.mine = nil
            BD.vehSend(BD.VEH_OUT, v)
        end
        if safe(function() return me["InVehicle?"] end, false) == true then pcall(function() me:VehicleInteraction(false, v) end) end
        pcall(function() pc:ResetIgnoreInputFlags() end)
        pcall(fixInput2); pcall(function() me:ResetVehicleCameraArmLength() end)
        log("VH: got out of a car that wouldn't let me out -> " .. tostring(safe(function() return me["InVehicle?"] end, false) ~= true))
    end)
end
-- Host: a way out of a vehicle that won't let go. The game refuses to let you
-- out while both doors are blocked, and says nothing useful. Pressing F twice
-- within 6 s in a car that stands still, and still sitting there a second later,
-- lifts the car for a moment so its own way out finds room, and gives the keys back.
BD.vehFKey = function()
    if not dnIsHost() then BD.vehJKey(); return end
    local pc = dnLocalPC()
    local me = pc and safe(function() return pc.Pawn end, nil)
    if not dnValid(me) then return end
    local function isIn() return safe(function() return me["InVehicle?"] end, false) == true end
    local v = safe(function() return me:GetAttachParentActor() end, nil)
    -- half out (off the seat, but the game still counts them as in it): the car they drive
    if not (v and dnValid(v)) and isIn() then v = safe(function() return me.VehicleDrivingComponent.Vehicle end, nil) end
    if not (v and dnValid(v) and className(v):find("^Vehicle_")) then BD.vh.fN = 0; return end
    local now = os.clock()
    BD.vh.fN = now - (BD.vh.fAt or -10) < 6 and (BD.vh.fN or 0) + 1 or 1
    BD.vh.fAt = now
    local n = BD.vh.fN
    gameDelay(1000, function()
        if BD.vh.fN ~= n or not dnValid(me) or not dnValid(v) or not (BD.vehHostIn(v) or isIn()) then return end
        local mc = BD.vehMove(v)
        local spd = math.abs(safe(function() return mc:GetForwardSpeed() end, 0) or 0)
        local friends = 0
        for _, s in pairs(BD.vh.seat) do if dnValid(s.v) and s.v:GetAddress() == v:GetAddress() then friends = friends + 1 end end
        log(("VH: pressed F %d times and still in %s: speed %.0f fuel %s health %s throttle %s brake %s handbrake %s cursor %s keys ignored %s forced %s, friends inside %d"):format(n, className(v), spd,
            tostring(safe(function() return v.FuelComponent.CurrentFuel end, "?")), tostring(safe(function() return v.VehicleHealthComponent.CurrentHealth end, "?")),
            tostring(safe(function() return mc:GetThrottleInput() end, "?")), tostring(safe(function() return mc:GetBrakeInput() end, "?")), tostring(safe(function() return mc:GetHandbrakeInput() end, "?")),
            tostring(safe(function() return pc.bShowMouseCursor end, "?")), tostring(safe(function() return pc:IsMoveInputIgnored() end, "?")), tostring(PK.forceI), friends))
        if n < 2 or spd > 150 then return end
        PK.forceI = nil
        local l, r = v:K2_GetActorLocation(), v:K2_GetActorRotation()
        for _, up in ipairs({ 0, 150, 300 }) do
            if up > 0 then pcall(function() v:K2_SetActorLocationAndRotation({ X = l.X, Y = l.Y, Z = l.Z + up }, r, false, {}, true) end) end
            -- Two halves, as F does it: the car lets go of the player, then the
            -- player lets go of the car. Only one of them leaves the host sitting
            -- there with dead keys, or standing outside with the keys on the car.
            local ok, err = pcall(function()
                if BD.vehHostIn(v) then me["InVehicle?"] = true; v:ExitVehicle({}) end
                if not BD.vehHostIn(v) then me:VehicleInteraction(false, v) end
            end)
            if not ok then log("VH: the way out -> " .. tostring(err):sub(1, 150)) end
            if not BD.vehHostIn(v) and not isIn() then break end
        end
        local out = not BD.vehHostIn(v) and not isIn()
        pcall(function() v:K2_SetActorLocationAndRotation({ X = l.X, Y = l.Y, Z = l.Z + 5 }, r, false, {}, true) end)
        pcall(function() pc:ResetIgnoreInputFlags() end)
        if out then pcall(fixInput2); pcall(function() me:ResetVehicleCameraArmLength() end) end
        BD.vh.fN = 0
        log("VH: got the host out of a stuck vehicle -> " .. tostring(out))
    end)
end
-- Talking to traders and quest givers as a joiner. Pressing F runs the NPC's
-- OnExecuteInteract on the joiner's own copy, which starts the dialogue on
-- the joiner's NarrativeComponent - but dialogues only start on the server,
-- so nothing happened. The joiner now tells the host (DLG carrier: class hash
-- + where the NPC stands) and the host starts it with
-- joinerComp:BeginDialogue(npc.Dialogue, {}) (the {} matters: nil play
-- params crashed). Choices already go up by Narrative's own
-- ServerSelectDialogueOption, and a trader's "what are you selling" then
-- opens the shop through the trader's OnServerExecuteInteract(ByActor=joiner).
-- That host-side call also opened the shop on the HOST's screen: while it
-- runs, GetPlayerController(0) is pointed at the joiner (PK.forceI).
do
    local NPC = { hooked = {}, last = 0, sent = 0, got = 0,
        CLS = { "/Game/Inventory/Traders/BP_TraderMaster.BP_TraderMaster_C",
                "/Game/Quests/Blueprints/NPCs/BP_QuestGiver.BP_QuestGiver_C",
                "/Game/AI/Humans/Trader/BP_MasterTrader.BP_MasterTrader_C" } }
    BD.NPC = NPC
    BD.DLG = 0x53444D44
    NPC.names = function()
        local t = {}
        for _, c in ipairs(NPC.CLS) do t[#t + 1] = c:match("%.([%w_]+)$") end
        return t
    end
    NPC.hook = function()
        if not worldSettled() then return end
        NPC.tries, NPC.hA, NPC.hB = NPC.tries or {}, NPC.hA or {}, NPC.hB or {}
        for _, c in ipairs(NPC.CLS) do
            if not (NPC.hA[c] and NPC.hB[c]) and (NPC.tries[c] or 0) < 30 and dnValid(StaticFindObject(c)) then
                NPC.tries[c] = (NPC.tries[c] or 0) + 1
                if not NPC.hA[c] then
                    NPC.hA[c] = pcall(RegisterHook, c .. ":OnExecuteInteract", function(ctx, who)
                        if dnIsHost() then return end
                        local ok, err = pcall(NPC.onInteract, ctx:get(), safe(function() return who:get() end, nil))
                        if not ok then log("NPC: " .. tostring(err):sub(1, 150)) end
                    end)
                end
                if not NPC.hB[c] then
                    NPC.hB[c] = pcall(RegisterHook, c .. ":OnServerExecuteInteract",
                        function(ctx, opt, by)
                            if not dnIsHost() then return end
                            local p = safe(function() return by:get() end, nil)
                            local e = dnValid(p) and PK.idx and PK.idx[p:GetAddress()]
                            PK.forceI = (not NPC.noForce) and e and e.i or nil
                            -- the second callback never runs for a Blueprint function: left
                            -- on, every "player 0" on the host meant the joiner from here on
                            NPC.forceN = (NPC.forceN or 0) + 1
                            local n = NPC.forceN
                            if PK.forceI then gameDelay(400, function() if NPC.forceN == n then PK.forceI = nil end end) end
                            if e and NPC.trace then log("NPC: OnServerExecuteInteract by a joiner on " .. className(ctx:get())) end
                        end,
                        function() PK.forceI = nil end)
                end
                if (NPC.hA[c] and NPC.hB[c]) or NPC.tries[c] == 1 or NPC.tries[c] == 30 then
                    log(("NPC: dialogue hooks on %s -> %s/%s"):format(c:match("%.([%w_]+)$"), tostring(NPC.hA[c]), tostring(NPC.hB[c])))
                end
            end
        end
    end
    -- World objects that only run on the presser's machine (not replicated):
    -- the power and laboratory generators. A joiner's F also goes to the host
    -- through Jig's SERVER_ForwardInteract, like doors, so the host's world
    -- (what the generator powers) changes too; the host checks/uses the
    -- joiner's gas can on its side.
    NPC.FWD = { "/Game/Blueprints/Other/Power/BP_PowerGenerator.BP_PowerGenerator_C",
                "/Game/Blueprints/Laboratory/Blueprints/BP_LaboratoryGenerator.BP_LaboratoryGenerator_C" }
    NPC.fwdHook = function()
        if dnIsHost() or not worldSettled() then return end
        NPC.hF, NPC.tF = NPC.hF or {}, NPC.tF or {}
        for _, c in ipairs(NPC.FWD) do
            if not NPC.hF[c] and (NPC.tF[c] or 0) < 30 and dnValid(StaticFindObject(c)) then
                NPC.tF[c] = (NPC.tF[c] or 0) + 1
                NPC.hF[c] = pcall(RegisterHook, c .. ":OnExecuteInteract", function(ctx, who, opt)
                    local ok, err = pcall(function()
                        local a = ctx:get()
                        local pc = dnLocalPC()
                        local me = pc and pc.Pawn
                        local w = who:get()
                        if not (dnValid(a) and dnValid(me) and dnValid(w)) or me:GetAddress() ~= w:GetAddress() then return end
                        local tag = { TagName = FName(safe(function() return opt:get().TagName:ToString() end, nil) or "Jig.InteractOptions.Option1") }
                        me.BP_JigMultiplayer:SERVER_ForwardInteract(a, tag, {})
                        log("NPC: sent my " .. className(a) .. " use to the host")
                    end)
                    if not ok then log("NPC: forward " .. tostring(err):sub(1, 120)) end
                end)
                if NPC.hF[c] or NPC.tF[c] == 1 then log(("NPC: forward hook on %s -> %s"):format(c:match("%.([%w_]+)$"), tostring(NPC.hF[c]))) end
            end
        end
    end
    -- Lockpick safes and tool lockers. The joiner's lockpick game / F-hold
    -- runs on its own copy and ends in OpenContainer there, which can't make
    -- loot (no authority) and never tells the host: the safe stayed full and
    -- locked on the host, empty on the joiner. The joiner now sends BD.OPEN
    -- (class hash + spot); the host runs the container's OpenContainer with
    -- GetPlayerController(0) pointed at the joiner, which fills it on the
    -- server and sends the contents to the joiner's open loot window.
    BD.OPEN = 0x53444F50
    NPC.OPEN = { "/Game/Inventory/Containers/PicklockContainer/BP_MASTER_PicklockContainer.BP_MASTER_PicklockContainer_C",
                 "/Game/Inventory/Containers/ToolRequiredContainer/BP_MASTER_ToolRequiredContainer.BP_MASTER_ToolRequiredContainer_C" }
    NPC.openHook = function()
        if dnIsHost() or not worldSettled() then return end
        NPC.hO, NPC.tO = NPC.hO or {}, NPC.tO or {}
        for _, c in ipairs(NPC.OPEN) do
            if not NPC.hO[c] and (NPC.tO[c] or 0) < 30 and dnValid(StaticFindObject(c)) then
                NPC.tO[c] = (NPC.tO[c] or 0) + 1
                NPC.hO[c] = pcall(RegisterHook, c .. ":OpenContainer", function(ctx)
                    local ok, err = pcall(function()
                        local a = ctx:get()
                        if not dnValid(a) then return end
                        local now = os.clock()
                        NPC.openT = NPC.openT or {}
                        local k = a:GetAddress()
                        if now - (NPC.openT[k] or -10) < 2 then return end
                        NPC.openT[k] = now
                        local ok2 = BD.vehSend(BD.OPEN, a)
                        log(("NPC: opened %s - asked the host to fill it -> %s"):format(className(a), tostring(ok2)))
                    end)
                    if not ok then log("NPC: open " .. tostring(err):sub(1, 120)) end
                end)
                if NPC.hO[c] or NPC.tO[c] == 1 then log(("NPC: open hook on %s -> %s"):format(c:match("%.([%w_]+)$"), tostring(NPC.hO[c]))) end
            end
        end
    end
    NPC.openRx = function(who, u)
        local best, bd = nil, 400 * 400
        for _, cn in ipairs({ "BP_MASTER_PicklockContainer_C", "BP_MASTER_ToolRequiredContainer_C" }) do
            for _, a in ipairs(safe(function() return FindAllOf(cn) end, nil) or {}) do
                if dnValid(a) and bdHash(className(a)) == u.B then
                    local l = safe(function() return a:K2_GetActorLocation() end, nil)
                    local d = l and ((l.X - u.C)^2 + (l.Y - u.D)^2) or 1e18
                    if d < bd then best, bd = a, d end
                end
            end
        end
        if not best then log("NPC: a joiner opened a container I can't find"); return end
        local e = PK.idx and PK.idx[who:GetAddress()]
        if zaHas(best, "CurrentActor") then pcall(function() best.CurrentActor = who end) end
        PK.forceI = e and e.i or nil
        local ok, err = pcall(function() best:OpenContainer() end)
        PK.forceI = nil
        log(("NPC: opened %s for a joiner -> %s %s (looted=%s)"):format(className(best), tostring(ok), tostring(err or ""),
            tostring(safe(function() return best.ContainerLooted end, "?"))))
    end
    -- joiner: F on an NPC with a dialogue
    NPC.onInteract = function(npc, who)
        if not (dnValid(npc) and dnValid(who)) then return end
        local pc0 = dnLocalPC()
        local me = pc0 and safe(function() return pc0.Pawn end, nil)
        if not dnValid(me) or me:GetAddress() ~= who:GetAddress() then return end
        if not zaHas(npc, "Dialogue") then return end
        local d = safe(function() return npc.Dialogue end, nil)
        if not dnValid(d) then return end
        local now = os.clock()
        if now - NPC.last < 1.0 then return end
        NPC.last = now
        local pc = dnLocalPC()
        if safe(function() return pc.NarrativeComponent:IsInDialogue() end, false) then return end
        local ok = BD.vehSend(BD.DLG, npc)
        NPC.sent = NPC.sent + 1
        log(("NPC: asked the host to start my dialogue with %s -> %s"):format(className(npc), tostring(ok)))
    end
    -- host: start it for the joiner
    NPC.rx = function(who, u)
        local best, bd = nil, 600 * 600
        for _, cn in ipairs(NPC.names()) do
            for _, a in ipairs(safe(function() return FindAllOf(cn) end, nil) or {}) do
                if dnValid(a) and bdHash(className(a)) == u.B then
                    local l = safe(function() return a:K2_GetActorLocation() end, nil)
                    local d = l and ((l.X - u.C)^2 + (l.Y - u.D)^2) or 1e18
                    if d < bd then best, bd = a, d end
                end
            end
        end
        if not best then log("NPC: a joiner talked to an NPC I can't find"); return end
        local pc = safe(function() return who.Controller end, nil)
        local comp = dnValid(pc) and safe(function() return pc.NarrativeComponent end, nil)
        local d = zaHas(best, "Dialogue") and safe(function() return best.Dialogue end, nil)
        if not (dnValid(comp) and dnValid(d)) then log("NPC: no dialogue or no NarrativeComponent for the joiner"); return end
        -- A shop visit ends the dialogue on the joiner's side only; here it went on
        -- for good, and no trader answered that joiner until they rejoined. A joiner
        -- only asks when they're in none, so an old one here is a leftover: a new
        -- one takes its place (TryExitDialogue refuses). Just started = asked twice.
        local old = safe(function() return comp:IsInDialogue() end, false)
        NPC.began = NPC.began or {}
        local k, now = comp:GetAddress(), os.clock()
        if old and now - (NPC.began[k] or -10) < 2 then return end
        NPC.began[k] = now
        local ok, r = pcall(function() return comp:BeginDialogue(d, {}) end)
        NPC.got = NPC.got + 1
        log(("NPC: started a joiner's dialogue with %s -> %s %s%s"):format(className(best), tostring(ok), tostring(r), old and " (over a leftover one)" or ""))
    end
end
BD.vehKeys = function()
    if BD.vh.driver then BD.vehHostKeys(); return end
    if not BD.vh.mine or dnIsHost() then return end   -- in this order: dnIsHost is slow and this runs 50x a second
    local now = os.clock()
    -- the key events fire every frame while held; 0.1 s covers 10+ fps and
    -- lets go of the throttle or steering ~0.1 s sooner than the old 0.15 + 50 ms poll
    local function held(n) return (now - (BD.vh.keys[n] or -10)) < 0.1 end
    local b = (held("MoveForward") and 1 or 0) + (held("MoveBackwards") and 2 or 0) + (held("Jump") and 4 or 0)
    local steer = (held("MoveRight") and 1000 or 0) - (held("MoveLeft") and 1000 or 0)
    local sig = b * 10000 + steer
    if sig ~= BD.vh.lastSig or now - (BD.vh.lastSend or 0) > 0.5 then
        BD.vh.lastSig, BD.vh.lastSend = sig, now
        BD.vehSend(BD.VEH_INPUT, nil, b, steer)
    end
end
-- Joiners' own skills. The character's Blueprints look perks up through
-- GetPlayerController(self, 0) - on the host that's always the HOST, so a
-- joiner took damage through the host's Toughness, earned the host Toughness
-- XP when hit, and used the host's skill tree (Deathbringer etc). So on the
-- host:
--   * GetPlayerController(<a joiner's character or something it owns>, 0)
--     is turned into that joiner's controller (index 1, 2 ... on a listen
--     server). Not while the character is dead - the death code's
--     UnPossess() keeps going through the old path the respawn handling
--     already knows about.
--   * the joiner's controller copy on the host gets the joiner's real
--     numbers: the joiner sends its passive skills ("SDPS", one field per
--     message) and unlocked skill-tree skills ("SDTT", a bit mask).
--   * XP the host-side code gives that copy (Toughness when hit, ...) is
--     passed down to the joiner, riding on Client_UpdateOxygenUI with a
--     value no real oxygen level can have; the joiner adds it to its own
--     skills and puts its oxygen bar back.
-- World objects that aren't replicated, shown the host's way on joiners.
-- Rides the same oxygen carrier as the XP below (k = WS.K0 + slot, value
-- 0..999999; unreliable, so the host resends every 10 s).
--  * The ice-cream truck (BP_ShakesConesTrader_C) is spawned at runtime by
--    each machine on its own, at a random spot: it stood somewhere else on the
--    joiner, and since the host finds the NPC a joiner talks to by where the
--    joiner saw it, talking to it failed. Slots 0..3 = X, Y, Z, yaw; the
--    joiner moves its truck to the host's spot.
--  * Generators run Event_TurnOn only on the machine that pressed F, so the
--    lights/doors/sound stayed off on the joiner when the host (or the host
--    for a joiner) turned one on. Slot 4 = a bit per generator that's on; the
--    joiner runs its own copy's Event_TurnOn.
-- (WS and SL are globals: the main chunk is at Lua's 200-local limit)
WS = { K0 = 91, OFF = 500000, got = {}, moved = 0, gensOn = 0, sent = 0, lastSend = -100 }
WS.TRUCK = "BP_ShakesConesTrader_C"
WS.GENS = { "BP_PowerGenerator_C", "BP_LaboratoryGenerator_C" }
-- generators in a fixed order both machines agree on (level-placed: same names)
WS.genList = function()
    local list = {}
    for _, cn in ipairs(WS.GENS) do
        for _, g in ipairs(safe(function() return FindAllOf(cn) end, nil) or {}) do
            if dnValid(g) then list[#list + 1] = { g = g, n = safe(function() return g:GetFName():ToString() end, "") or "" } end
        end
    end
    table.sort(list, function(a, b) return a.n < b.n end)
    return list
end
WS.enc = function(v) return math.max(0, math.min(999999, math.floor(v + 0.5) + WS.OFF)) end
-- host: every 10 s, tell each joiner where the truck is and which generators are on
WS.hostSend = function()
    if not dnIsHost() then return end
    local now = os.clock()
    if now - WS.lastSend < 10 then return end
    WS.lastSend = now
    local vals = {}
    local t = (safe(function() return FindAllOf(WS.TRUCK) end, nil) or {})[1]
    if dnValid(t) then
        local l = safe(function() return t:K2_GetActorLocation() end, nil)
        local r = safe(function() return t:K2_GetActorRotation() end, nil)
        if l and r then vals = { WS.enc(l.X), WS.enc(l.Y), WS.enc(l.Z), WS.enc(r.Yaw * 100) } end
    end
    local mask = 0
    for i, e in ipairs(WS.genList()) do
        if i <= 19 and safe(function() return e.g["TurnedOn?"] end, false) == true then mask = mask | (1 << (i - 1)) end
    end
    for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
        if dnValid(p) and safe(function() return p:IsLocallyControlled() end, true) == false then
            for s, v in ipairs(vals) do
                pcall(function() p:Client_UpdateOxygenUI(PK.OXY - ((WS.K0 + s - 1) * 1000000 + v)) end)
            end
            if mask ~= 0 then pcall(function() p:Client_UpdateOxygenUI(PK.OXY - ((WS.K0 + 4) * 1000000 + mask)) end) end
            WS.sent = WS.sent + 1
        end
    end
    if WS.sent == 1 then log(("WS: sent joiners the truck spot (%s) and generator mask %d"):format(#vals > 0 and "yes" or "no truck", mask)) end
end
-- joiner: one slot arrived
WS.rx = function(slot, v)
    if slot <= 3 then
        WS.got[slot] = v - WS.OFF
        if slot == 3 and WS.got[0] and WS.got[1] and WS.got[2] then
            local t = (safe(function() return FindAllOf(WS.TRUCK) end, nil) or {})[1]
            if not dnValid(t) then return end
            local l = safe(function() return t:K2_GetActorLocation() end, nil)
            local x, y, z = WS.got[0], WS.got[1], WS.got[2]
            if l and (l.X - x) ^ 2 + (l.Y - y) ^ 2 + (l.Z - z) ^ 2 < 50 * 50 then return end
            local ok = pcall(function()
                t:K2_SetActorLocationAndRotation({ X = x, Y = y, Z = z }, { Pitch = 0, Yaw = WS.got[3] / 100.0, Roll = 0 }, false, {}, true)
            end)
            WS.moved = WS.moved + 1
            log(("WS: moved my ice-cream truck to the host's spot %d,%d,%d (was %s) -> %s"):format(x, y, z,
                l and ("%.0f,%.0f"):format(l.X, l.Y) or "?", tostring(ok)))
        end
    elseif slot == 5 then
        pcall(v == 2 and SL.open or SL.wake)
    elseif slot == 4 then
        local pc = dnLocalPC()
        local me = pc and safe(function() return pc.Pawn end, nil)
        for i, e in ipairs(WS.genList()) do
            if (v >> (i - 1)) & 1 == 1 and safe(function() return e.g["TurnedOn?"] end, true) == false then
                -- the power generator checks its key/gas on the pressing machine;
                -- the host already did that
                pcall(function() if zaHas(e.g, "GasAdded?") then e.g["GasAdded?"] = true; e.g["ItemUsed?"] = true end end)
                local ok = pcall(function() e.g:Event_TurnOn(me) end)
                WS.gensOn = WS.gensOn + 1
                log(("WS: host's %s is on, turned mine on -> %s (now %s)"):format(className(e.g), tostring(ok),
                    tostring(safe(function() return e.g["TurnedOn?"] end, "?"))))
            end
        end
    end
end
-- Filling up or repairing a vehicle. The game works it out on the machine of
-- whoever does it and tells the server through the vehicle, which a joiner
-- doesn't own: the gas can was gone, the fuel jumped up, and the host's old
-- number came back a moment later. Tell the host which vehicle it was.
BD.vehTopHook = function()
    if BD.vh.topOk or dnIsHost() or not dnValid(BD.vehCls("UseGasCan")) then return end
    BD.vh.topOk = true
    local function used(what) return BD.OWN.usedAt and os.clock() - BD.OWN.usedAt < 0.2 and BD.OWN.used == what end
    local ok, e = pcall(function()
        RegisterHook(BD.vehCls("UseGasCan", true), function(ctx)
            if dnIsHost() or not used("DA_GasCan") then return end
            BD.OWN.usedAt = nil
            log("VH: filled up, told the host -> " .. tostring(BD.vehSend(BD.VEH_GAS, ctx:get())))
        end)
        RegisterHook(BD.vehCls("VehicleEngineFX", true), function(ctx)
            if dnIsHost() or not used("DA_VehicleRepairKit") then return end
            BD.OWN.usedAt = nil
            log("VH: repaired a vehicle, told the host -> " .. tostring(BD.vehSend(BD.VEH_FIX, ctx:get())))
        end)
    end)
    log("VH: fuel and repair hooks -> " .. tostring(ok) .. (ok and "" or " " .. tostring(e):sub(1, 120)))
end
-- the vehicle class's own path to a function, from any vehicle around
BD.vehCls = function(fn, name)
    local c = (BD.vehCars()[1] or {}).v
    c = dnValid(c) and c:GetClass()
    for _ = 1, 6 do
        if not dnValid(c) then return nil end
        if c:GetFName():ToString() == "BP_VehicleMaster_C" then
            local p = (c:GetFullName():match(" (.+)$") or "") .. ":" .. fn
            return name and p or StaticFindObject(p)
        end
        c = c:GetSuperStruct()
    end
end
-- host: the same sum the game does
BD.vehTopUp = function(u)
    local v = BD.vehFind(u)
    if not v then log("VH: a joiner filled up or repaired a vehicle I can't find"); return end
    local gas = u.A == BD.VEH_GAS
    local c = gas and v.FuelComponent or v.VehicleHealthComponent
    local cur, max = gas and "CurrentFuel" or "CurrentHealth", gas and "MaxFuel" or "MaxHealth"
    local was = c[cur]
    c[cur] = math.max(0, math.min(c[max], was + c[max] / 2))
    if gas then
        c.Empty = false
        pcall(function() v:Svr_UpdateFuel(c[cur]) end)
        pcall(function() c:UpdateUIFuel(c.CurrentFuel, c.MaxFuel) end)
    else
        v["EngineOn?"] = true
        pcall(function() v:VehicleEngineFX(false) end)
        pcall(function() v:Svr_UpdateEngine(c[cur]) end)
    end
    log(("VH: a joiner %s %s: %.0f -> %.0f of %.0f"):format(gas and "filled up" or "repaired", className(v), was, c[cur], c[max]))
end
-- Notes about somebody else. "Suffering from 'Bleeding'" and the like go up on
-- every machine that hears of it, whoever it is about.
BD.ON = { N = 0, at = {} }
BD.ON.whose = function(o)
    for _ = 1, 5 do
        if not dnValid(o) then return nil end
        if className(o) == "BP_PlayerCharacter_C" then return o end
        local up = safe(function() return o:GetAttachParentActor() end, nil)
        if not (up and dnValid(up)) then up = safe(function() return o:GetOwner() end, nil) end
        o = up
    end
end
BD.ON.hook = function()
    local fn = "/Game/Blueprints/GameFunctionLibrary.GameFunctionLibrary_C:CreateNotificationUI"
    if BD.ON.on or not dnValid(StaticFindObject(fn)) then return end
    BD.ON.on = true
    local ok, err = pcall(RegisterHook, fn, function(_, msg, icon, _, _, _, world)
        local good, e = pcall(function()
            local src = world:get()
            local p = BD.ON.whose(src)
            if not p or p:IsLocallyControlled() then return end
            local txt, best, bn = msg:get():ToString(), nil, nil
            for _, w in ipairs(FindAllOf("NotficationUI_C") or {}) do
                if dnValid(w) and dnValid(safe(function() return w:GetParent() end, nil)) and w.NotificationDetailsStruct[BD.NT.MSG]:ToString() == txt then
                    -- names count down: the lowest is the newest
                    local n = tonumber(w:GetFName():ToString():match("_(%d+)$")) or 0
                    if not bn or n < bn then best, bn = w, n end
                end
            end
            if best then best:RemoveFromParent() end
            BD.ON.N = BD.ON.N + 1
            if BD.ON.N <= 10 then log(("NT: '%s' was about the other player, took it off my screen -> %s"):format(txt, tostring(best ~= nil))) end
            -- their batteries are only looked at here, so they'd never know
            if dnIsHost() and className(src) == "BatteryComponent_C" and os.clock() - (BD.ON.at[txt] or -99) > 10 then
                BD.ON.at[txt] = os.clock()
                local i = icon:get()
                p.Controller:ClientMessage((dnValid(i) and bdPath(i) or "") .. "|" .. txt, FName(BD.NT.TYPE), 0.0)
            end
        end)
        if not good and not BD.ON.err then BD.ON.err = true; log("NT: " .. tostring(e):sub(1, 200)) end
    end)
    log("NT: hook on notes about others -> " .. tostring(ok) .. (ok and "" or " " .. tostring(err):sub(1, 120)))
end
-- Laser sights. Every machine draws every laser to the middle of its own
-- screen, so the other player's laser pointed where you looked. For theirs,
-- work out where they aim, the way the game does it for your own.
BD.LZ = { CLS = { "BP_SmallTacticalLaserSightLocalAttachment", "BP_TacticalLaserLightComboLocalAttachment" }, on = {}, at = {} }
BD.LZ.trace = function(att, a, b, skip)
    local hit = {}
    local col = { R = 0.0, G = 0.0, B = 0.0, A = 0.0 }
    local ok = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"):LineTraceSingle(att, a, b, BD.LZ.chan or 6, false, skip, 0, hit, true, col, col, 0.0)
    if ok ~= true then return nil end
    local l = hit.Location or (hit.OutHit and hit.OutHit.Location)
    return l and { X = l.X, Y = l.Y, Z = l.Z } or nil
end
BD.LZ.fix = function(att)
    local k, now = att:GetAddress(), os.clock()
    local c = BD.LZ.at[k]
    if not c or now - c.who > 1 or now < c.who then
        local o, gun = BD.LT.gunOwner(att)
        c = { who = now, o = o, gun = gun, t = -1, mine = not o or o:IsLocallyControlled() }
        BD.LZ.at[k] = c
    end
    if c.mine or not dnValid(c.o) then return end
    if now - c.t > 0.03 then
        c.t = now
        local r = c.o:GetBaseAimRotation()
        local e = c.o:K2_GetActorLocation()
        local h = tonumber(safe(function() return c.o.BaseEyeHeight end, 64)) or 64
        local p, y = math.rad(r.Pitch), math.rad(r.Yaw)
        local d = { X = math.cos(p) * math.cos(y), Y = math.cos(p) * math.sin(y), Z = math.sin(p) }
        local from = { X = e.X, Y = e.Y, Z = e.Z + h }
        local to = { X = from.X + d.X * 5000, Y = from.Y + d.Y * 5000, Z = from.Z + d.Z * 5000 }
        local skip = { c.o, c.gun }
        to = BD.LZ.trace(att, from, to, skip) or to
        c.to = BD.LZ.trace(att, att.NS_LaserSight:K2_GetComponentLocation(), to, skip) or to
        if not BD.LZ.said then BD.LZ.said = true; log("LZ: drawing the other player's laser where they aim") end
    end
    if c.to then att.NS_LaserSight:SetVectorParameter(FName("User.Beam End"), c.to) end
end
BD.LZ.hook = function()
    for _, cn in ipairs(BD.LZ.CLS) do
        local fn = "/Game/Inventory/Items/LocalAttachments/Tactical/" .. cn .. "." .. cn .. "_C:Event_Laser"
        if not BD.LZ.on[cn] and dnValid(StaticFindObject(fn)) then
            BD.LZ.on[cn] = true
            local ok, e = pcall(RegisterHook, fn, function(ctx)
                local good, err = pcall(function() BD.LZ.fix(ctx:get()) end)
                if not good and not BD.LZ.err then BD.LZ.err = true; log("LZ: " .. tostring(err):sub(1, 200)) end
            end)
            log(("LZ: laser hook on %s -> %s %s"):format(cn, tostring(ok), ok and "" or tostring(e):sub(1, 120)))
        end
    end
end
-- Night vision. N looks for the goggles' battery in a list only the host has,
-- so for a joiner nothing happened at all. The joiner turns it on, the host
-- checks the battery, runs it down and says how much is left.
BD.NV = { TAG = 0x53444E56, K = 84, NONE = 500000, users = {}, on = false, at = 0 }
BD.NV.hook = function()
    local fn = "/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C:NightVisionBatteryCheck"
    if BD.NV.hk or dnIsHost() or not dnValid(StaticFindObject(fn)) then return end
    BD.NV.hk = true
    local ok, e = pcall(RegisterHook, fn, function(ctx, good)
        if dnIsHost() then return end
        pcall(function()
            if good:get() ~= true and ctx:get():IsLocallyControlled() then good:set(true) end
        end)
    end)
    log("NV: night vision hook -> " .. tostring(ok) .. (ok and "" or " " .. tostring(e):sub(1, 120)))
end
-- joiner: say when it goes on or off, and again every 3 s while on
BD.NV.tick = function()
    local now = os.clock()
    if not dnIsHost() then
        local me = safe(function() return dnLocalPC().Pawn end, nil)
        if not (dnValid(me) and className(me) == "BP_PlayerCharacter_C") then return end
        local on = safe(function() return me["PlayerUsingNightVision?"] end, false) == true
        if on ~= BD.NV.on or (on and now - BD.NV.at > 3) then
            if on ~= BD.NV.on then log("NV: my night vision is " .. (on and "on" or "off")) end
            BD.NV.on, BD.NV.at = on, now
            bdForward(me, me.BP_JigMultiplayer, { A = BD.NV.TAG, B = on and 1 or 0, C = 0, D = 0 })
        end
        return
    end
    for k, r in pairs(BD.NV.users) do
        if not dnValid(r.p) or now - r.heard > 8 then BD.NV.users[k] = nil
        elseif now - r.at >= 1 then
            local dt = math.min(3, now - r.at)
            r.at = now
            BD.NV.drain(r.p, dt)
        end
    end
end
-- host: the battery inside a joiner's goggles, or nil
BD.NV.battery = function(who)
    local jig, o = who.BP_JigMultiplayer, {}
    who.BP_JigHelperComp:GetEquipmentUID({ TagName = FName("Jig.PlayerSlot.Headwear") }, o)
    local helm = bdGuid(o.A and o or o.Value or {})
    if helm.A == 0 and helm.B == 0 then return nil end
    local by, inside = {}, {}
    local function key(g) return g.A .. "," .. g.B .. "," .. g.C .. "," .. g.D end
    local mc = jig.MainJigContainers
    for i = 1, #mc do
        local items = mc[i]["ContainerItems_16_16E3D87B4C0AC5D6C9C861B96B5ABA8B"]
        for j = 1, #items do
            local it = safe(function() return items[j]:get() end, nil) or items[j]
            local g = bdGuid(it["UniqueServerID_37_C49AE0DA449ACAE3BE4633A263303B68"])
            local info = it["ItemInfo_25_937A083B4BD3D9B590E0A69C76A4F6F7"]
            local e = { g = g, da = info["ItemID_28_01CA27D84AF7D1014D9E2E83894C1848"], sub = {},
                        dur = safe(function() return info["Durability_22_A3557C454274D193D47AB9B71FB0C0CA"].X end, 0) }
            local sc = it["SubContainers_35_9B8F8C174A191BE2B5DAE19C1EB3FAAE"]
            for n = 1, #sc do
                local s = safe(function() return sc[n]:get() end, nil) or sc[n]
                e.sub[n] = key(bdGuid(s["UniqueID_9_C5CA265F40546A19DEB2539CEC625BC7"]))
            end
            by[key(g)] = e
            local m = key(bdGuid(it["ContainerMotherID_38_33D59C5047C31FF0367835AAF5ABE05D"]))
            inside[m] = inside[m] or {}
            table.insert(inside[m], e)
        end
    end
    local h = by[key(helm)]
    for _, s in ipairs(h and h.sub or {}) do
        for _, nv in ipairs(inside[s] or {}) do
            if dnValid(nv.da) and nv.da:GetFName():ToString():find("NVG") then
                for _, b in ipairs(nv.sub) do if inside[b] then return inside[b][1] end end
            end
        end
    end
end
BD.NV.drain = function(who, dt)
    local b, val = BD.NV.battery(who), BD.NV.NONE
    if b then
        local left = tonumber(b.dur) or 0
        if dt > 0 and left > 0 then
            local mult = safe(function() return StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"):GetConsoleVariableFloatValue("Difficulty.BatteryDepletionMultiplier") end, 1)
            local r = {}
            who.BP_JigMultiplayer:ServerFuncUpdateDurabilityByUID(b.g, 0.15 * dt * mult, false, r)
            left = tonumber(r.NewDur) or left
        end
        val = math.floor(math.max(0, math.min(400, left)) * 1000)
    end
    who:Client_UpdateOxygenUI(PK.OXY - (BD.NV.K * 1000000 + val))
    return val
end
BD.NV.rx = function(who, u)
    local k = who:GetAddress()
    local r = BD.NV.users[k]
    if u.B ~= 1 then BD.NV.users[k] = nil; if r then log("NV: a joiner's night vision is off") end return end
    if r then r.heard = os.clock(); return end
    BD.NV.users[k] = { p = who, heard = os.clock(), at = os.clock() }
    log("NV: a joiner's night vision is on, battery " .. tostring(BD.NV.drain(who, 0) / 1000))
end
-- joiner: what the host says is left
BD.NV.told = function(me, val)
    if safe(function() return me["PlayerUsingNightVision?"] end, false) ~= true then return end
    if val > 0 and val ~= BD.NV.NONE then pcall(function() me.InGameUI:GetNightVisionDurability(val / 1000) end); return end
    gameDelay(1, function()
        pcall(function() me:NightVisionOn(false) end)
        if val == BD.NV.NONE then
            pcall(function() StaticFindObject("/Game/Blueprints/GameFunctionLibrary.Default__GameFunctionLibrary_C"):CreateNotificationUI(FText("No Battery"), nil, { R = 1.0, G = 1.0, B = 1.0, A = 1.0 }, 2.0, false, me) end)
        end
        log("NV: " .. (val == 0 and "the battery is empty" or "no battery in it") .. ", night vision off")
    end)
end
gameLoop(250, function() if worldSettled() then pcall(BD.NV.tick) end end)
-- The laboratories' lights. Switches, stairwell lights, circuit boxes and the
-- doors they unlock belong to each game on its own: both players had to switch
-- the lights on for themselves. The host sends how all of them stand, seven to
-- a number, when one changes and every 10 s; what a joiner switches is sent to
-- the host as "this one now stands like that", so nothing flips twice.
BD.LAB = { TAG = 0x53444C42, K = 85, list = {}, last = {}, at = -99, sentAt = -99, n = 0,
    CLS = { "BP_LaboratoryLightSwitch_C", "BP_LaboratoryStairwellLight_C", "BP_LaboratoryCircuitBox_C", "BP_LaboratorySecureDoors_C" },
    PRESS = { { "Lights/BP_LaboratoryLightSwitch", "OnExecuteInteract", 1 }, { "Lights/Stairwell/BP_LaboratoryStairwellLightSwitch", "OnExecuteInteract", 14 },
              { "BP_LaboratoryCircuitBox", "OnExecuteInteract", 5 }, { "BP_LaboratoryCircuitBox", "Damage_Object", 5 } }, hk = {} }
BD.LAB.find = function()
    if os.clock() - BD.LAB.at < 15 then return end
    BD.LAB.at = os.clock()
    local l = {}
    for ci, cn in ipairs(BD.LAB.CLS) do
        for _, a in ipairs(safe(function() return FindAllOf(cn) end, nil) or {}) do
            local p = BD.here(a) and safe(function() return a:K2_GetActorLocation() end, nil)
            if p then l[#l + 1] = { a = a, c = ci, s = ("%d %08.0f %08.0f %08.0f"):format(ci, p.X + 5e6, p.Y + 5e6, p.Z + 5e6) } end
        end
    end
    table.sort(l, function(a, b) return a.s < b.s end)
    BD.LAB.list = l
end
-- 0 = as it was made, 1..3
BD.LAB.get = function(e)
    local a = e.a
    if not dnValid(a) then return 0 end
    return safe(function()
        if e.c == 1 then return a["On?"] and 1 or a["Off?"] and 2 or a["Warning?"] and 3 or 0 end
        if e.c == 2 then return a.PointLight.Intensity > 0 and 1 or 2 end
        if e.c == 3 then return (not a["CanInteract?"] and not a["DoorClosed?"]) and 2 or not a["DoorClosed?"] and 1 or 0 end
        return a.Unlocked and 1 or 0
    end, 0)
end
BD.LAB.set = function(e, st)
    local a = e.a
    if st == 0 or not dnValid(a) or BD.LAB.get(e) == st then return false end
    return pcall(function()
        if e.c == 1 then
            local n = ({ "On?", "Off?", "Warning?" })[st]
            a[n] = true
            a["OnRep_" .. n](a)
        elseif e.c == 2 then
            a.PointLight:SetIntensity(st == 1 and 1.5 or 0.0)
            if st == 1 then a.Audio:Activate(true) else a.Audio:Deactivate() end
        elseif e.c == 3 then
            if a["DoorClosed?"] then a:Event_Door() end
            if st == 2 then gameDelay(1500, function() if dnValid(a) then a["CanInteract?"] = false; pcall(function() a.ParticleSystem:Deactivate() end) end end) end
        else
            a.Unlocked = true
            a:OnRep_Unlocked()
        end
    end)
end
BD.LAB.hook = function()
    if dnIsHost() then return end
    for i, d in ipairs(BD.LAB.PRESS) do
        local fn = ("/Game/Blueprints/Laboratory/Blueprints/%s.%s_C:%s"):format(d[1], d[1]:match("([%w_]+)$"), d[2])
        if not BD.LAB.hk[i] and dnValid(StaticFindObject(fn)) then
            BD.LAB.hk[i] = true
            local ok = pcall(RegisterHook, fn, function() if not dnIsHost() then BD.LAB.mine = math.max(BD.LAB.mine or 0, os.clock() + d[3]) end end)
            log(("LAB: hook on %s %s -> %s"):format(d[1]:match("([%w_]+)$"), d[2], tostring(ok)))
        end
    end
end
BD.LAB.tick = function()
    local host, now = dnIsHost(), os.clock()
    if host and not (PK.on and next(PK.idx or {})) then return end
    BD.LAB.n = BD.LAB.n + 1
    local press = not host and BD.LAB.mine and now < BD.LAB.mine + 0.5
    if BD.LAB.n % 4 ~= 0 and not press then return end
    BD.LAB.find()
    local l, last = BD.LAB.list, BD.LAB.last
    if #l == 0 then return end
    if not host then
        -- only what changes shortly after this player touched something
        local me = press and safe(function() return dnLocalPC().Pawn end, nil)
        for i, e in ipairs(l) do
            local st = BD.LAB.get(e)
            if dnValid(me) and last[i] and st ~= last[i] and st ~= 0 then
                bdForward(me, me.BP_JigMultiplayer, { A = BD.LAB.TAG, B = i, C = st, D = #l })
                BD.LAB.fw = (BD.LAB.fw or 0) + 1
                if BD.LAB.fw <= 20 then log(("LAB: told the host %s %d is now %d"):format(className(e.a), i, st)) end
            end
            last[i] = st
        end
        return
    end
    local all = now - BD.LAB.sentAt > 10
    if all then BD.LAB.sentAt = now end
    for c = 0, (#l - 1) // 7 do
        local v = 0
        for j = 1, 7 do local e = l[c * 7 + j]; if e then v = v | (BD.LAB.get(e) << (2 * (j - 1))) end end
        if all or last[c] ~= v then
            last[c] = v
            for _, e in pairs(PK.idx) do
                if dnValid(e.p) then pcall(function() e.p:Client_UpdateOxygenUI(PK.OXY - (BD.LAB.K * 1000000 + c * 16384 + v)) end) end
            end
        end
    end
end
-- joiner
BD.LAB.told = function(v)
    if BD.LAB.mine and os.clock() < BD.LAB.mine + 1 then return end   -- mine are on their way to the host
    BD.LAB.find()
    local c, n = v // 16384, 0
    for j = 1, 7 do
        local e = BD.LAB.list[c * 7 + j]
        if e and BD.LAB.set(e, (v >> (2 * (j - 1))) & 3) then n = n + 1; BD.LAB.last[c * 7 + j] = BD.LAB.get(e) end
    end
    if n > 0 and (BD.LAB.rxN or 0) < 20 then BD.LAB.rxN = (BD.LAB.rxN or 0) + 1; log(("LAB: %d light(s) or box(es) set like the host's"):format(n)) end
end
BD.LAB.fromJoiner = function(u)
    BD.LAB.find()
    if u.D ~= #BD.LAB.list then log(("LAB: a joiner's laboratory list has %d, mine %d"):format(u.D, #BD.LAB.list)); return end
    local e = BD.LAB.list[u.B]
    local ok = e and BD.LAB.set(e, u.C & 3)
    log(("LAB: a joiner switched %s %d to %d -> %s"):format(e and className(e.a) or "?", u.B, u.C, tostring(ok)))
end
gameLoop(250, function()
    if not worldSettled() then return end
    local ok, e = pcall(BD.LAB.tick)
    if not ok and not BD.LAB.err then BD.LAB.err = true; log("LAB: " .. tostring(e):sub(1, 200)) end
end)
-- Sleeping together. A sleeping bag's F runs BedComponent.GoToBed on the
-- presser's machine only, which shows SleepingUI (Sleep / Don't sleep); Sleep
-- fast-forwards that machine's sky to the wake time (6:30) in ~2 s, then the
-- UI's Exit runs. A joiner's sky follows the host's time, so a joiner's sleep
-- snapped straight back. Now, in co-op, time only moves once everyone is in
-- bed: lying down hides the Sleep button ("waiting for your partner");
-- a joiner tells the host (BD.SLEEP, B = 1 in bed / 0 got up). When the host
-- and every joiner are in bed, the host presses its own Sleep (the handler
-- can be called from Lua, unlike most BndEvt events) and tells the joiners
-- (oxygen carrier slot 5) to close their sleep screens once the sky reaches
-- the morning. Don't sleep (Exit) gets that player up again.
BD.SLEEP = 0x53445350
SL = { UI = "/Game/UI/Widgets/Buildable/SleepingUI.SleepingUI_C", inBed = false, joiners = {}, going = false,
    PRESS = "BndEvt__Button_60_K2Node_ComponentBoundEvent_0_OnButtonClickedEvent__DelegateSignature" }
SL.ui = function()
    for _, w in ipairs(safe(function() return FindAllOf("SleepingUI_C") end, nil) or {}) do
        if dnValid(w) and safe(function() return w:IsInViewport() end, false) then return w end
    end
    return nil
end
-- other players in this session (host side)
SL.others = function()
    local t = {}
    for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
        -- a joiner's dead body lies around for a while: it never goes to bed, so
        -- nobody could sleep until it was gone
        if dnValid(p) and safe(function() return p:IsLocallyControlled() end, true) == false
           and safe(function() return p["PlayerDead?"] end, false) ~= true then t[#t + 1] = p end
    end
    return t
end
SL.coop = function() return (not dnIsHost()) or #SL.others() > 0 end
SL.waitText = function(w)
    pcall(function() w.SleepButton:SetVisibility(1) end)   -- Collapsed
    pcall(function() w.SleepingText:SetText(FText("Waiting for your partner to lie down too...")) end)
end
-- someone in this machine lay down (the sleep screen is up)
SL.lay = function()
    local w = SL.ui()
    if not w or not SL.coop() or SL.going then return end
    if SL.inBed and SL.mine == w:GetAddress() then return end
    SL.inBed = true
    SL.mine = w:GetAddress()
    SL.waitText(w)
    log("SL: I'm in bed, waiting for everyone")
    if dnIsHost() then
        SL.check()
    else
        local pc = dnLocalPC()
        local me = pc and safe(function() return pc.Pawn end, nil)
        local jig = dnValid(me) and safe(function() return me.BP_JigMultiplayer end, nil)
        if dnValid(jig) then bdForward(me, jig, { A = BD.SLEEP, B = 1, C = 0, D = 0 }) end
    end
end
-- this machine's sleep screen closed (Don't sleep, or the end of a real sleep)
SL.up = function()
    if not SL.inBed then return end
    SL.inBed = false
    if SL.going then return end
    log("SL: I got up")
    if not dnIsHost() then
        local pc = dnLocalPC()
        local me = pc and safe(function() return pc.Pawn end, nil)
        local jig = dnValid(me) and safe(function() return me.BP_JigMultiplayer end, nil)
        if dnValid(jig) then bdForward(me, jig, { A = BD.SLEEP, B = 0, C = 0, D = 0 }) end
    end
end
-- host: a joiner lay down or got up
BD.sleepRx = function(who, u)
    SL.joiners[who:GetAddress()] = (u.B == 1) or nil
    log(("SL: a joiner %s"):format(u.B == 1 and "is in bed" or "got up"))
    SL.check()
end
-- host: everyone in bed? then sleep for real
SL.check = function()
    if not dnIsHost() or SL.going or not SL.inBed then return end
    local others = SL.others()
    if #others == 0 then return end
    for _, p in ipairs(others) do
        if not SL.joiners[p:GetAddress()] then return end
    end
    local w = SL.ui()
    if not w then SL.inBed = false; return end
    SL.going = true
    local ok = pcall(function() w[SL.PRESS](w) end)
    log("SL: everyone is in bed - sleeping -> " .. tostring(ok))
    -- the sky reaches the morning in ~2 s; then wake the joiners
    gameDelay(3000, function()
        for _, p in ipairs(SL.others()) do
            pcall(function() p:Client_UpdateOxygenUI(PK.OXY - ((WS.K0 + 5) * 1000000 + 1)) end)
        end
        SL.joiners = {}
        -- never leave the host behind a sleep screen
        local left = SL.ui()
        if left then pcall(function() left:Exit() end); log("SL: closed a sleep screen that stayed open") end
        SL.going = false
        SL.inBed = false
    end)
end
-- joiner: the host slept; close my sleep screen (the sky follows the host)
SL.wake = function()
    local w = SL.ui()
    SL.going = true
    if w then pcall(function() w:Exit() end) end
    SL.going = false
    SL.inBed = false
    log("SL: the host woke us up -> " .. tostring(w ~= nil))
end
-- Tents don't use BedComponent: their Sleep option runs on the host for whoever
-- picked it, and opens the sleep screen on the host's PC. A joiner got nothing,
-- and the host got a second screen over their own and was stuck in it
-- (SrKWaLLa + O-Bruto). Host: close the one a joiner asked for, and have the
-- joiner's own game open it (oxygen carrier slot 5, value 2).
SL.TENT = "/Game/Blueprints/BuildingSystem/Actors/Tents/BuildableMaster_Tent.BuildableMaster_Tent_C:OnServerExecuteInteract"
SL.tentFor = function(who)
    if not dnValid(who) then return end
    local own, extra = nil, {}
    for _, w in ipairs(safe(function() return FindAllOf("SleepingUI_C") end, nil) or {}) do
        if dnValid(w) and safe(function() return w:IsInViewport() end, false) then
            if SL.inBed and w:GetAddress() == SL.mine then own = w else extra[#extra + 1] = w end
        end
    end
    if #extra == 0 then return end
    local pc = dnLocalPC()
    local inv = safe(function() return pc.Pawn.BP_JigMultiplayer.InventoryWidgetRef end, nil)
    if not (dnValid(inv) and safe(function() return inv:IsInViewport() end, false)) then inv = nil end
    for _, w in ipairs(extra) do
        -- Exit also gives the host their mouse and keys back
        if own or inv then pcall(function() w:RemoveFromParent() end) else pcall(function() w:Exit() end) end
    end
    local lib = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    if (own or inv) and dnValid(lib) then
        pcall(function() lib:SetInputMode_GameAndUIEx(pc, own or inv, 0, false, false) end)
        pc.bShowMouseCursor = true
    end
    local ok = pcall(function() who:Client_UpdateOxygenUI(PK.OXY - ((WS.K0 + 5) * 1000000 + 2)) end)
    log(("SL: a joiner wants to sleep, closed %d sleep screen(s) here and opened theirs -> %s"):format(#extra, tostring(ok)))
end
-- "Set Spawn Point" runs on the host too, and always for the host's controller:
-- a joiner picking it moved the host's spawn point. Keep the host's, give it
-- back, and remember the joiner's own for this session (used when they respawn).
SL.spawns = {}
SL.readSpawn = function()
    local pc = dnLocalPC()
    if not dnValid(pc) then return nil end
    return safe(function()
        local t = pc.RespawnLoc
        local l, r = t.Translation, t.Rotation
        return { on = pc.RespawnPointEnabled, X = l.X, Y = l.Y, Z = l.Z, rx = r.X, ry = r.Y, rz = r.Z, rw = r.W }
    end, nil)
end
-- kept per joiner and world, so it's still there after they rejoin or the host
-- loads a save
SL.spawnPath = function(c)
    local id = safe(function() return BD.PJ.idOf(c.Pawn) end, nil) or SL.ids[c:GetAddress()]
    local slot = id and BD.PJ.W.slot()
    return slot and CS.keepPath("sdmp_bed_" .. (id .. "_" .. slot):gsub("[^%w_-]", function(x) return ("%%%02X"):format(x:byte()) end) .. ".txt")
end
SL.ids = {}   -- controller -> player id, for when their body is gone
SL.spawnOf = function(c)
    local sp = SL.spawns[c:GetAddress()]
    if sp then return sp end
    local path = safe(function() return SL.spawnPath(c) end, nil)
    local x, y, z = ((path and BD.PJ.W.read(path)) or ""):match("^(%-?[%d%.]+),(%-?[%d%.]+),(%-?[%d%.]+)")
    if not x then return nil end
    sp = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }
    -- an older save or a new game may not have that bed
    for _, cn in ipairs({ "Buildable_Bed_C", "Buildable_SleepingBag_C" }) do
        for _, a in ipairs(safe(function() return FindAllOf(cn) end, nil) or {}) do
            local l = dnValid(a) and safe(function() return a:K2_GetActorLocation() end, nil)
            if l and (l.X - sp.X)^2 + (l.Y - sp.Y)^2 + (l.Z - sp.Z)^2 < 600^2 then return sp end
        end
    end
    log("SL: a joiner's saved spawn point has no bed there now")
end
SL.spawnRan = function(who, set)
    local new, old = SL.readSpawn(), SL.hostSpawn
    if not new or not old then return end
    -- "set": they picked it. At the bed the host uses too, nothing changes here,
    -- and the joiner's choice was ignored (Alpha47400)
    if not set and new.on == old.on and new.X == old.X and new.Y == old.Y and new.Z == old.Z then return end
    local pc = dnLocalPC()
    local ok, e = pcall(function()
        local t = pc.RespawnLoc
        local l, r = t.Translation, t.Rotation
        l.X, l.Y, l.Z = old.X, old.Y, old.Z
        r.X, r.Y, r.Z, r.W = old.rx, old.ry, old.rz, old.rw
        pc.RespawnPointEnabled = old.on
    end)
    local c = safe(function() return who.Controller end, nil)
    if dnValid(c) then
        SL.spawns[c:GetAddress()] = { X = new.X, Y = new.Y, Z = new.Z }
        local path = safe(function() return SL.spawnPath(c) end, nil)
        if path then pcall(BD.PJ.W.write, path, ("%.1f,%.1f,%.1f\n"):format(new.X, new.Y, new.Z)) end
    end
    log(("SL: a joiner set their spawn point at %.0f,%.0f,%.0f, the host's is put back -> %s"):format(new.X, new.Y, new.Z, tostring(ok) .. (ok and "" or " " .. tostring(e):sub(1, 120))))
    if dnValid(c) then pcall(function() c:ClientMessage("|Your spawn point is set", FName(BD.NT.TYPE), 0.0) end) end
end
SL.tentRan = function(by, opt)
    if not dnIsHost() then return end
    local who = safe(function() return by:get() end, nil)
    if not dnValid(who) then return end
    local mine = safe(function() return who:IsLocallyControlled() end, true)
    if mine then SL.hostSpawn = SL.readSpawn()
    else SL.spawnRan(who, opt and safe(function() return opt:get().TagName:ToString() end, "") == "Jig.InteractOptions.Option2") end
    for _, ms in ipairs({ 60, 300, 800 }) do
        gameDelay(ms, function() if mine then pcall(SL.lay) else pcall(SL.tentFor, who) end end)
    end
end
-- joiner: the host says I picked Sleep in a tent
SL.open = function()
    if SL.ui() then pcall(SL.lay); return end
    local cls, pc = StaticFindObject(SL.UI), dnLocalPC()
    if not dnValid(cls) then pcall(LoadAsset, SL.UI:match("^(.-)%.")); cls = StaticFindObject(SL.UI) end
    local lib = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    if not (dnValid(cls) and dnValid(pc) and dnValid(lib)) then return end
    local ok, w = pcall(function() return lib:Create(pc, cls, pc) end)
    if not (ok and dnValid(w)) then log("SL: couldn't open my sleep screen: " .. tostring(w):sub(1, 120)); return end
    pcall(function() w:AddToViewport(0) end)
    pcall(function() lib:SetInputMode_GameAndUIEx(pc, w, 0, false, false) end)
    pc.bShowMouseCursor = true
    log("SL: opened my own sleep screen")
    SL.lay()
end
-- the tent class only loads with the first tent, and again after the main menu
SL.tentHook = function()
    local f = StaticFindObject(SL.TENT)
    if not dnValid(f) or SL.tentFn == f:GetAddress() then return end
    -- can be refused while the first tent is still loading: try again next time
    local ok, e = pcall(RegisterHook, SL.TENT, function(_, _, by) pcall(SL.tentRan, by) end)
    if ok then SL.tentFn = f:GetAddress() end
    if ok or not SL.tentErr then log("SL: tent hook -> " .. tostring(ok) .. (ok and "" or " " .. tostring(e):sub(1, 160))) end
    SL.tentErr = not ok
end
-- Built sleeping bags and beds: the same as tents (op142). The host got every
-- sleep screen a joiner opened, the joiner none.
SL.BEDS = { "/Game/Blueprints/BuildingSystem/Actors/Furniture/Buildable_SleepingBag.Buildable_SleepingBag_C:OnServerExecuteInteract",
            "/Game/Blueprints/BuildingSystem/Actors/Furniture/Buildable_Bed.Buildable_Bed_C:OnServerExecuteInteract" }
SL.bedFn = {}
SL.bedHook = function()
    if dnIsHost() then SL.hostSpawn = SL.readSpawn() end
    for _, c in ipairs(SL.BEDS) do
        local f = StaticFindObject(c)
        if dnValid(f) and SL.bedFn[c] ~= f:GetAddress() then
            local ok = pcall(RegisterHook, c, function(_, opt, by) pcall(SL.tentRan, by, opt) end)
            if ok then SL.bedFn[c] = f:GetAddress(); log("SL: hooked " .. c:match("([%w_]+):")) end
        end
    end
end
-- Jukebox and radios: the same, but the joiner's own window opens too. The host
-- got one as well and couldn't move until they closed it (HoldShiftMike). One
-- function opens and closes it (true = close), so run that on the host.
SL.RADIOS = { "/Game/Blueprints/BuildingSystem/Actors/Furniture/Buildable_Jukebox.Buildable_Jukebox_C",
    "/Game/Blueprints/BuildingSystem/Actors/Furniture/Buildable_Radio.Buildable_Radio_C", "/Game/Blueprints/Other/Radio/BP_Radio.BP_Radio_C" }
SL.radioUIs = function()
    local n = 0
    for _, w in ipairs(safe(function() return FindAllOf("RadioUI_C") end, nil) or {}) do
        if dnValid(w) and safe(function() return w:IsInViewport() end, false) then n = n + 1 end
    end
    return n
end
SL.radioRan = function(ctx, by)
    if not dnIsHost() then return end
    local who, box = safe(function() return by:get() end, nil), safe(function() return ctx:get() end, nil)
    if not dnValid(who) or not dnValid(box) or safe(function() return who:IsLocallyControlled() end, true) then return end
    local rc = safe(function() return box.RadioComponent end, nil)
    local before = SL.radioUIs()
    if not rc or not dnValid(rc) or before == 0 then return end   -- no power: nothing opened
    local ok = pcall(function() rc:ToggleRadioUI(true) end)   -- ForceRemove?
    log(("SL: a joiner uses %s, closed its window here -> %s (%d -> %d open)"):format(className(box), tostring(ok), before, SL.radioUIs()))
    local pc = dnLocalPC()
    local inv = safe(function() return pc.Pawn.BP_JigMultiplayer.InventoryWidgetRef end, nil)
    local lib = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    if dnValid(inv) and dnValid(lib) and safe(function() return inv:IsInViewport() end, false) then   -- the host was in their inventory
        pcall(function() lib:SetInputMode_GameAndUIEx(pc, inv, 0, false, false) end)
        pc.bShowMouseCursor = true
    end
end
SL.radioFn = {}
SL.radioHook = function()
    for _, c in ipairs(SL.RADIOS) do
        local f = StaticFindObject(c .. ":OnServerExecuteInteract")
        if dnValid(f) and SL.radioFn[c] ~= f:GetAddress() then
            local ok = pcall(RegisterHook, c .. ":OnServerExecuteInteract", function(ctx, _, by)
                local good, e = pcall(SL.radioRan, ctx, by)
                if not good then log("SL: radio " .. tostring(e):sub(1, 160)) end
            end)
            if ok then SL.radioFn[c] = f:GetAddress(); log("SL: hooked " .. c:match("[^.]+$")) end
        end
    end
end
SL.hook = function()
    if worldSettled() then pcall(SL.tentHook); pcall(SL.bedHook); pcall(SL.radioHook) end
    if SL.hooked or not worldSettled() then return end
    if not dnValid(StaticFindObject(SL.UI)) then pcall(LoadAsset, SL.UI:match("^(.-)%.")) end
    if not dnValid(StaticFindObject(SL.UI)) then return end
    local a = pcall(RegisterHook, "/Game/Blueprints/Components/BedComponent.BedComponent_C:GoToBed",
        function() gameDelay(600, function() pcall(SL.lay) end) end)   -- the screen is up by then (post-hooks didn't fire here)
    local b = pcall(RegisterHook, SL.UI .. ":Exit", function() pcall(SL.up) end)
    SL.hooked = a and b
    log(("SL: sleep hooks -> %s/%s"):format(tostring(a), tostring(b)))
end
PK = { on = false, idx = {}, ctx = {}, sent = {}, maskSent = nil, pend = {}, applied = 0, redir = 0, xpSent = 0, xpGot = 0 }
BD.PK_SKILL, BD.PK_TREE = 0x53445053, 0x53445454
PK.XP = { "Fitness", "Strength", "Toughness", "Sneaking", "FirstAid", "Marksmanship", "Reloading", "Thief", "Fishing", "Scavenging" }
PK.OXY = -1000000   -- carrier values are below this
PK.PS = "/Game/Blueprints/Components/PassiveSkillsComponent.PassiveSkillsComponent_C"
PK.fieldList = function()
    if PK.fields then return PK.fields end
    local cls = StaticFindObject(PK.PS)
    if not dnValid(cls) then return nil end
    local list = {}
    pcall(function() cls:ForEachProperty(function(pr)
        local n = pr:GetFName():ToString()
        local t = pr:GetClass():GetFName():ToString()
        if (t == "DoubleProperty" or t == "FloatProperty" or t == "IntProperty" or t == "BoolProperty")
           and not n:find("^CallFunc") and not n:find("^Temp_") and not n:find("^K2Node") then
            list[#list + 1] = { n = n, b = t == "BoolProperty" }
        end
    end) end)
    if #list > 0 then PK.fields = list end
    return PK.fields
end
PK.skills = function()
    local l = {}
    for _, a in ipairs(safe(function() return FindAllOf("BP_SkillTreeAsset_C") end, nil) or {}) do
        if dnValid(a) then l[#l + 1] = { a = a, n = a:GetFName():ToString() } end
    end
    table.sort(l, function(x, y) return x.n < y.n end)
    return l
end
PK.compOf = function(pc, cls)
    for _, c in ipairs(safe(function() return FindAllOf(cls) end, nil) or {}) do
        local o = dnValid(c) and safe(function() return c:GetOwner() end, nil)
        if o and dnValid(o) and o:GetAddress() == pc:GetAddress() then return c end
    end
end
-- the tree object can be missing on a controller copy; never touch it then
-- (a method call on a null object takes the game down, pcall can't catch it)
PK.treeOk = function(t)
    local tree = safe(function() return t.TechnologyTree end, nil)
    return dnValid(t) and tree ~= nil and dnValid(tree)
end
-- host: a joiner's controller copy never gets its tree set up (the game does
-- that with the skill-tree screen, on the joiner's machine), so give it one:
-- the same template, and a bare tree widget object the plugin wants with it
PK.giveTree = function(tt)
    local tpl = StaticFindObject("/Game/Blueprints/SkillTree/SkillTree.SkillTree")
    local wcls = StaticFindObject("/Script/TechTree.TechTreeWidget")
    if not (dnValid(tpl) and dnValid(wcls)) then return end
    local w = StaticConstructObject(wcls, tt)
    if not dnValid(w) then return end
    tt:AssignTechTree(tpl, w)
    local at = safe(function() return tt:GetAssignedTechTree() end, nil)
    if at and dnValid(at) then
        tt.TechnologyTree = at
        tt.TechTreeWidget = w
        log("PERK: set up the joiner's skill tree on the host")
    end
end
-- Pause menu > Suicide > "Respawn somewhere else?" as a joiner. The game asks
-- the host (Svr_RequestRespawnSuicide), which makes a new body and gives it to
-- player 0: the host lost their own character and gear to an empty body far
-- away, and the joiner stayed dead. Hooks on Blueprint functions only run after
-- the function (a second callback never runs), so put it right afterwards: the
-- host gets their body back, the spare one goes, and the joiner dies the way
-- they do in play, so the normal joiner respawn takes over.
DN.suicide = function(c)
    local pc = dnLocalPC()
    local new = pc and safe(function() return pc.Pawn end, nil)
    local old = DN.hostPawn
    if dnValid(old) and pc and (not dnValid(new) or new:GetAddress() ~= old:GetAddress()) then
        local ok = pcall(function() pc:Possess(old) end)
        if ok and dnValid(new) and (safe(function() return new:GetGameTimeSinceCreation() end, 99) or 99) < 2 then
            pcall(function() new:K2_DestroyActor() end)
        end
        log("DN: a joiner's suicide moved the host to a new body - put back " .. tostring(ok))
        DN.oneHud(old)
    end
    local p = safe(function() return c.Pawn end, nil)
    if not dnValid(p) then return end
    log("DN: a joiner used Suicide - they die and respawn by the host")
    local key = p:GetAddress()
    gameDelay(50, function()
        if not dnValid(p) then return end
        pcall(function() p.bCanBeDamaged = true end)
        DN.bleedOut(key, DN.down[key] or { p = p })
    end)
    -- the host's respawn step looks for this
    gameDelay(1500, function()
        if dnValid(p) and p["PlayerDead?"] ~= true then p["PlayerDead?"] = true; log("DN: the kill didn't take, marked them dead") end
    end)
end
DN.suicideHook = function()
    if DN.suHooked then return true end
    if not worldSettled() then return end
    DN.suTries = (DN.suTries or 0) + 1
    if DN.suTries > 60 then return true end
    local C = "/Game/Blueprints/BP_PlayerController.BP_PlayerController_C"
    if not dnValid(StaticFindObject(C)) then return end
    DN.suHooked = pcall(RegisterHook, C .. ":Svr_RequestRespawnSuicide", function(ctx)
        local c = safe(function() return ctx:get() end, nil)
        if not dnIsHost() or not dnValid(c) or safe(function() return c:IsLocalController() end, true) then return end
        local ok, err = pcall(DN.suicide, c)
        if not ok then log("DN: suicide: " .. tostring(err):sub(1, 150)) end
    end)
    -- the host's own Suicide: this runs before the game makes the new body
    pcall(RegisterHook, C .. ":Client_SUICIDE", function(ctx)
        if not dnIsHost() or not dnCoop() then return end
        if safe(function() return ctx:get():IsLocalController() end, false) then pcall(DN.keepJoiners, true) end
    end)
    if DN.suHooked then log("DN: suicide hook -> true") end
    return DN.suHooked
end
gameLoop(1000, function() local ok, r = pcall(DN.suicideHook); return ok and r == true end)
-- host: which GetPlayerController index each joiner's character answers to
PK.refresh = function()
    PK.on = false
    if not dnIsHost() then return end
    local world = UEHelpers.GetWorld()
    local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    local idx = {}
    for i = 1, 7 do
        local pc = safe(function() return gs:GetPlayerController(world, i) end, nil)
        if not dnValid(pc) then break end
        local p = safe(function() return pc.Pawn end, nil)
        if dnValid(p) and safe(function() return pc:IsLocalController() end, true) == false then
            idx[p:GetAddress()] = { i = i, p = p }
            PK.on = true
        end
    end
    PK.idx, PK.ctx = idx, {}
end
-- A dying zombie gives its XP to GetPlayerController(0): always the host. The
-- damage call names the shooter and the zombie asks inside that same call, so
-- remember a joiner's hit just long enough to answer with the joiner instead.
PK.hit = function(z, inst, causer)   -- z = nil: an explosion, any zombie
    PK.kill = nil
    if not PK.on then return end
    local e
    local a = causer and safe(function() return causer:get() end, nil)
    for _ = 1, 3 do
        if not dnValid(a) then break end
        if className(a) == "BP_PlayerCharacter_C" then e = PK.idx[a:GetAddress()]; if not e then return end; break end
        a = safe(function() return a:GetOwner() end, nil)
    end
    if not e then
        local c = inst and safe(function() return inst:get() end, nil)
        local p = dnValid(c) and safe(function() return c.Pawn end, nil)
        e = dnValid(p) and PK.idx[p:GetAddress()] or nil
    end
    if e then PK.kill = { z = z and z:GetAddress(), e = e, t = os.clock() } end
end
PK.target = function(w)
    local a = w:GetAddress()
    if PK.kill then
        if os.clock() - PK.kill.t > 0.1 then PK.kill = nil
        elseif PK.kill.z == a or (not PK.kill.z and className(w):find("Zombie")) then return PK.kill.e.i end
    end
    local c = PK.ctx[a]
    if c == nil then
        c = false
        local e = PK.idx[a]
        if not e then
            local o = safe(function() return w:GetOwner() end, nil)
            if o and dnValid(o) then e = PK.idx[o:GetAddress()] end
        end
        if e then c = e end
        PK.ctx[a] = c
    end
    if not c then return nil end
    -- leave the death sequence alone (see above)
    if safe(function() return c.p["PlayerDead?"] end, false) == true then return nil end
    if (safe(function() return c.p.MedicalComponent.Health end, 1) or 1) <= 0 then return nil end
    return c.i
end
PK.hook = function()
    if PK.hooked then return end
    PK.hooked = true
    local ok1 = pcall(RegisterHook, "/Script/Engine.GameplayStatics:GetPlayerController", function(ctx, wc, index)
        if not PK.on then return end
        if index:get() ~= 0 then return end
        if PK.forceI then index:set(PK.forceI); PK.redir = PK.redir + 1; return end
        local w = wc:get()
        if not w or not w:IsValid() then return end
        local i = PK.target(w)
        if i then index:set(i); PK.redir = PK.redir + 1 end
    end)
    -- host: XP the game hands a joiner's copy goes down to the joiner
    local okx = 0
    for k, sk in ipairs(PK.XP) do
        if pcall(RegisterHook, PK.PS .. ":AddXP_" .. sk, function(ctx, amt)
            if not PK.on then return end
            local c = ctx:get()
            local o = safe(function() return c:GetOwner() end, nil)
            if not dnValid(o) or safe(function() return o:IsLocalController() end, true) then return end
            local v = safe(function() return amt:get() end, 0) or 0
            if v <= 0 then return end
            local key = o:GetAddress()
            PK.pend[key] = PK.pend[key] or { pc = o, xp = {} }
            PK.pend[key].xp[k] = (PK.pend[key].xp[k] or 0) + v
        end) then okx = okx + 1 end
    end
    -- host: level XP for a joiner's kill. Quest XP comes through here as well
    -- but has its own message (PK.rwHook), so only while a kill is going on.
    local okl = pcall(RegisterHook, "/Game/Blueprints/Components/LevellingComponent.LevellingComponent_C:AddXP", function(ctx, amt)
        local k = PK.kill
        if not k or os.clock() - k.t > 0.1 then return end
        local o = safe(function() return ctx:get():GetOwner() end, nil)
        local p = dnValid(o) and safe(function() return o.Pawn end, nil)
        if not dnValid(p) or p:GetAddress() ~= k.e.p:GetAddress() then return end
        local v = math.min(math.floor((safe(function() return amt:get() end, 0) or 0) * 100 + 0.5), 999999)
        if v <= 0 then return end
        local ok2 = pcall(function() p:Client_UpdateOxygenUI(PK.OXY - (PK.KXK * 1000000 + v)) end)
        PK.killN = (PK.killN or 0) + 1
        if PK.killN <= 3 then log(("PERK: %.1f XP for a joiner's kill sent to them -> %s"):format(v / 100, tostring(ok2))) end
    end)
    if not okl then log("PERK: no kill XP hook") end
    -- joiner: pick the XP up again
    local oko = pcall(RegisterHook, "/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C:Client_UpdateOxygenUI", function(ctx, oxy)
        if dnIsHost() then return end
        local v = safe(function() return oxy:get() end, 0) or 0
        if v > PK.OXY then PK.lastOxy = v; return end
        local me = ctx:get()
        local n = -v + PK.OXY          -- = k * 1e6 + xp * 1000
        local k = math.floor(n / 1000000)
        local xp = (n - k * 1000000) / 1000
        if k == BD.TH.K then pcall(BD.TH.gotValue, n - k * 1000000) end
        if k == PK.LVK then pcall(PK.gotLevelXP, me, n - k * 1000000) end
        if k == PK.KXK then pcall(PK.gotLevelXP, me, (n - k * 1000000) / 100, "a kill") end
        if k == BD.AD.K then pcall(BD.AD.told, n - k * 1000000) end
        if k == BD.PF.K then pcall(BD.PF.told, math.floor(n - k * 1000000 + 0.5)) end
        if k == BD.INF.K then pcall(BD.INF.told, math.floor(n - k * 1000000 + 0.5)) end
        if k == PK.HIDK then PK.hostId, PK.hostIdAt = math.floor(n - k * 1000000 + 0.5), os.clock() end
        if k == BD.NV.K then pcall(BD.NV.told, me, math.floor(n - k * 1000000 + 0.5)) end
        if k == BD.LAB.K then pcall(BD.LAB.told, math.floor(n - k * 1000000 + 0.5)) end
        if k == BD.VK then
            local ok, err = pcall(BD.vehHear, me, math.floor(n - k * 1000000 + 0.5))
            if not ok and not BD.vh.hearErr then BD.vh.hearErr = true; log("VH: " .. tostring(err):sub(1, 150)) end
        end
        if k >= WS.K0 and k <= WS.K0 + 5 then pcall(WS.rx, k - WS.K0, n - k * 1000000) end
        local sk = PK.XP[k]
        local comp = sk and PK.compOf(safe(function() return me.Controller end, nil) or dnLocalPC(), "PassiveSkillsComponent_C")
        if comp then
            local ok = pcall(function() comp["AddXP_" .. sk](comp, xp) end)
            PK.xpGot = PK.xpGot + 1
            if PK.xpGot <= 3 then log(("PERK: host sent %.2f %s XP -> %s"):format(xp, sk, tostring(ok))) end
        end
        local real = PK.lastOxy or 100.0
        gameDelay(10, function() pcall(function() me:Client_UpdateOxygenUI(real) end) end)
    end)
    log(("PERK: perk hooks controller=%s xp=%d oxygen=%s"):format(tostring(ok1), okx, tostring(oko)))
end
-- host: flush XP owed to joiners (one carrier call per skill)
-- Quest XP rewards. A co-op party quest's reward event runs once per party
-- member (QP sets PartyEventPolicy = AllPartyMembers), but a joiner's level
-- lives on the joiner's own client (its LevellingComponent there), so the
-- host's AddXP on the joiner's controller copy never reaches them. Send the
-- amount down the oxygen carrier as k = PK.LVK; the joiner adds it with its
-- own AddXP + Event_levelBar (which applies the pending XP to the bar).
PK.LVK, PK.KXK, PK.HIDK = 90, 97, 88
PK.RW_CLS = "/Game/Quests/Events/Reward/Quest_Event_RewardPlayerXP.Quest_Event_RewardPlayerXP_C"
PK.rwHook = function()
    if PK.rwHooked then return end
    PK.rwTry = (PK.rwTry or 0) + 1
    if PK.rwTry % 20 ~= 1 then return end
    if not dnValid(StaticFindObject(PK.RW_CLS)) then pcall(LoadAsset, PK.RW_CLS:match("^(.-)%.")) end
    if not dnValid(StaticFindObject(PK.RW_CLS)) then return end
    local ok = pcall(RegisterHook, PK.RW_CLS .. ":ExecuteEvent", function(ctx, tgt, ctl)
        if not dnIsHost() then return end
        local c = safe(function() return ctl:get() end, nil)
        if not dnValid(c) or safe(function() return c:IsLocalController() end, true) then return end
        local amt = safe(function() return ctx:get().Amount end, 0) or 0
        local p = safe(function() return c.Pawn end, nil)
        if amt <= 0 or not dnValid(p) then return end
        local v = math.min(math.floor(amt + 0.5), 999999)
        local ok2 = pcall(function() p:Client_UpdateOxygenUI(PK.OXY - (PK.LVK * 1000000 + v)) end)
        log(("PERK: quest reward %d XP sent to a joiner -> %s"):format(v, tostring(ok2)))
    end)
    PK.rwHooked = ok
    log("PERK: quest XP reward hook -> " .. tostring(ok))
end
PK.gotLevelXP = function(me, amt, what)
    local pc = safe(function() return me.Controller end, nil)
    if not dnValid(pc) then pc = dnLocalPC() end
    local lc = dnValid(pc) and safe(function() return pc.LevellingComponent end, nil)
    if not dnValid(lc) then return end
    local before = safe(function() return lc.CurrentXP end, 0)
    local ok = pcall(function() lc:AddXP(amt + 0.0, false, {}) end)
    pcall(function() lc:Event_levelBar() end)
    PK.lvGot = (PK.lvGot or 0) + 1
    if PK.lvGot <= 12 then log(("PERK: host sent %s of %.1f XP -> %s (xp %.0f before)"):format(what and what .. "'s reward" or "a quest reward", amt, tostring(ok), before or 0)) end
end
PK.flush = function()
    pcall(PK.rwHook)
    for key, e in pairs(PK.pend) do
        PK.pend[key] = nil
        local p = dnValid(e.pc) and safe(function() return e.pc.Pawn end, nil)
        if dnValid(p) then
            for k, v in pairs(e.xp) do
                local x = math.min(v, 999.0)
                pcall(function() p:Client_UpdateOxygenUI(PK.OXY - (k * 1000000 + math.floor(x * 1000 + 0.5))) end)
                PK.xpSent = PK.xpSent + 1
            end
        end
    end
end
-- joiner: send our skills to the host when they change
PK.send = function()
    if dnIsHost() then return end
    local pc = dnLocalPC()
    local me = pc and safe(function() return pc.Pawn end, nil)
    local jig = dnValid(me) and safe(function() return me.BP_JigMultiplayer end, nil)
    if not dnValid(jig) then return end
    local comp = PK.compOf(pc, "PassiveSkillsComponent_C")
    local fields = PK.fieldList()
    if comp and fields then
        local n = 0
        for i, fd in ipairs(fields) do
            local v = safe(function() return comp[fd.n] end, nil)
            local enc
            if fd.b then enc = v and 1 or 0
            elseif type(v) == "number" then enc = bdI32(v * 1000) end
            if enc and PK.sent[i] ~= enc and n < 25 then
                if bdForward(me, jig, { A = BD.PK_SKILL, B = i, C = enc, D = 0 }) then PK.sent[i] = enc; n = n + 1 end
            end
        end
        if n > 0 and not PK.saidSkills then PK.saidSkills = true; log(("PERK: sent the host my passive skills (%d fields)"):format(n)) end
    end
    local tt = PK.compOf(pc, "TechTreeComponent_C")
    if PK.treeOk(tt) then
        local mask, list = 0, PK.skills()
        for i, sk in ipairs(list) do
            if safe(function() return tt:IsTechnologyUnlocked(sk.a) end, false) == true then mask = mask | (1 << (i - 1)) end
        end
        local now = os.clock()
        if mask ~= PK.maskSent or now - (PK.maskT or 0) > 30 then
            if bdForward(me, jig, { A = BD.PK_TREE, B = mask, C = #list, D = 0 }) then
                if mask ~= PK.maskSent then log(("PERK: my skill tree -> host (mask %d of %d)"):format(mask, #list)) end
                PK.maskSent, PK.maskT = mask, now
            end
        end
    end
end
-- host: apply what a joiner sent to its controller copy
PK.rx = function(who, u)
    local pc = safe(function() return who.Controller end, nil)
    if not dnValid(pc) then return end
    if u.A == BD.PK_SKILL then
        local fd = (PK.fieldList() or {})[u.B]
        local comp = fd and PK.compOf(pc, "PassiveSkillsComponent_C")
        if not comp then return end
        pcall(function() comp[fd.n] = fd.b and (u.C ~= 0) or (u.C / 1000.0) end)
        PK.applied = PK.applied + 1
        if PK.applied == 1 then log("PERK: got a joiner's passive skills") end
    elseif u.A == BD.PK_TREE then
        local tt = PK.compOf(pc, "TechTreeComponent_C")
        if dnValid(tt) and not PK.treeOk(tt) then pcall(PK.giveTree, tt) end
        if not PK.treeOk(tt) then
            if not PK.saidNoTree then PK.saidNoTree = true; log("PERK: couldn't set up the joiner's skill tree on the host - skipped") end
            return
        end
        local list = PK.skills()
        if #list ~= u.C then log(("PERK: skill count differs (joiner %d, host %d) - skipped"):format(u.C, #list)); return end
        local ch = {}
        for i, sk in ipairs(list) do
            local want = (u.B >> (i - 1)) & 1 == 1
            local have = safe(function() return tt:IsTechnologyUnlocked(sk.a) end, false) == true
            if want ~= have then
                pcall(function() if want then tt:UnlockTechnology(sk.a) else tt:LockTechnology(sk.a) end end)
                ch[#ch + 1] = (want and "+" or "-") .. sk.n:gsub("^Skill_", "")
            end
        end
        if #ch > 0 then log("PERK: joiner's skill tree on the host: " .. table.concat(ch, " ")) end
    end
end
gameLoop(2000, function() pcall(PK.refresh); pcall(PK.flush); pcall(BD.NPC.hook); pcall(BD.NPC.fwdHook); pcall(BD.NPC.openHook); pcall(WS.hostSend); pcall(SL.hook) end)
gameLoop(3000, function() pcall(PK.send) end)
gameLoop(2000, function()
    local ok, e = pcall(BD.GH.tick)
    if not ok and not BD.GH.err then BD.GH.err = true; log("GH: " .. tostring(e):sub(1, 150)) end
end)
-- A joiner's level, XP and skills live on the joiner's own machine and nothing
-- kept them: every new session started over at whatever their own save had.
-- The joiner keeps them in a small file per host (the host sends a number that
-- stays the same for its game) and puts them back after joining.
PK.myHostId = function()
    if PK.hidMine then return PK.hidMine end
    local path = CS.keepPath("sdmp_host_id.txt")
    local f = io.open(path, "r")
    local n = f and tonumber(f:read("*l") or "")
    if f then f:close() end
    if not n then
        math.randomseed(os.time())
        n = math.random(100000, 999999)
        f = io.open(path, "w")
        if f then f:write(tostring(n)); f:close() end
    end
    PK.hidMine = math.floor(n)
    return PK.hidMine
end
PK.sendHostId = function()
    if not (PK.on and dnIsHost()) then return end
    PK.hidN = PK.hidN or {}
    for a, e in pairs(PK.idx) do
        local n = (PK.hidN[a] or 0) + 1
        PK.hidN[a] = n
        if (n <= 5 or n % 5 == 0) and dnValid(e.p) then
            pcall(function() e.p:Client_UpdateOxygenUI(PK.OXY - (PK.HIDK * 1000000 + PK.myHostId())) end)
        end
    end
end
PK.LVF = { "CurrentLevel", "CurrentMaxXP", "CurrentXP" }
PK.progPath = function() return CS.keepPath("sdmp_progress_" .. tostring(PK.hostId) .. ".txt") end
PK.progRead = function()
    local f = io.open(PK.progPath(), "r") or io.open(PK.progPath() .. ".tmp", "r")
    if not f then return nil end
    local m, n = {}, 0
    for line in f:lines() do
        local k, v = line:match("^([^=]+)=(.*)$")
        if k then m[k] = v; n = n + 1 end
    end
    f:close()
    return n > 0 and m or nil
end
-- The game counts CurrentPoints (all ever earned) and SkillPoints (left to
-- spend), so left = earned - what the unlocked skills cost. "Reset Points"
-- makes a new tree and sets left = earned.
PK.points = function(tt, list)
    local spent, have = 0, 0
    for _, sk in ipairs(list) do
        if safe(function() return tt:IsTechnologyUnlocked(sk.a) end, false) == true then
            have = have + 1
            spent = spent + (tonumber(safe(function() return sk.a.Cost end, 0)) or 0)
        end
    end
    local left, all = tonumber(tt.SkillPoints) or 0, tonumber(tt.CurrentPoints) or 0
    return left, all - spent, have
end
-- Points that are neither left nor spent are lost ones: give them back. (A
-- player joined with their own save's points already spent and none of the
-- skills: 0 points and nothing trained.)
PK.fixPoints = function(tt, list)
    local left, should = PK.points(tt, list)
    if left >= should then
        -- skills that turn up after we gave their points back
        if not (PK.gave and left > should and should >= 0) then return end
    end
    tt.SkillPoints = math.floor(should)
    PK.gave = true
    for _, h in ipairs(safe(function() return FindAllOf("BP_Ingame_C") end, nil) or {}) do
        if dnValid(h) and safe(function() return h:IsInViewport() end, false) then
            local ui = safe(function() return h.JournalUI.Journal_SkillsUI end, nil)
            if ui and dnValid(ui) then pcall(function() ui:Update_SkillPoints(math.floor(should)) end) end
        end
    end
    log(("PERK: skill points left were %d, should be %d - put right"):format(left, should))
end
PK.progTick = function()
    if dnIsHost() then return end
    local pc = dnLocalPC()
    local me = pc and safe(function() return pc.Pawn end, nil)
    local lc = dnValid(me) and className(me) == "BP_PlayerCharacter_C" and safe(function() return pc.LevellingComponent end, nil)
    if not (lc and dnValid(lc)) then return end
    if PK.progFor ~= lc:GetAddress() then   -- a new connection: wait for this host's number
        PK.progFor, PK.progOn, PK.progTop, PK.gave = lc:GetAddress(), false, nil, nil
        -- (it may have come just before this look: the next one is 20 s away)
        if not (PK.hostIdAt and os.clock() - PK.hostIdAt < 6) then PK.hostId = nil end
        return
    end
    local ps, tt = PK.compOf(pc, "PassiveSkillsComponent_C"), PK.compOf(pc, "TechTreeComponent_C")
    local fields = PK.fieldList()
    -- After the host's game went away and we joined again without restarting
    -- ours, the game doesn't set the skill tree up a second time: no skills, and
    -- the level was never put back (it stayed at our own game's). Do what the
    -- game does, with the tree on the journal's skills page.
    if PK.hostId and dnValid(tt) and not PK.treeOk(tt) then
        PK.noTree = (PK.noTree or 0) + 1
        if PK.noTree >= 3 then
            local tpl, w = StaticFindObject("/Game/Blueprints/SkillTree/SkillTree.SkillTree"), nil
            for _, h in ipairs(safe(function() return FindAllOf("BP_Ingame_C") end, nil) or {}) do
                if dnValid(h) and safe(function() return h:IsInViewport() end, false) then w = safe(function() return h.JournalUI.Journal_SkillsUI.SkillTreeUI end, nil) end
            end
            if dnValid(tpl) and w and dnValid(w) then
                tt:AssignTechTree(tpl, w)
                log("PERK: the game had set up no skill tree after joining again, made it -> " .. tostring(PK.treeOk(tt)))
                PK.noTree = 0
            end
        end
    end
    if not (PK.hostId and ps and fields and PK.treeOk(tt)) then return end
    -- a new tree starts with everything locked: put ours back instead of
    -- keeping that
    local ta, list = tt.TechnologyTree:GetAddress(), PK.skills()
    if PK.progOn and PK.treeWas ~= ta then
        -- "Reset Points" makes a new tree too, and gives every point back.
        -- Putting the old skills and points over that ate the points.
        local left, should = PK.points(tt, list)
        if left >= should then
            log(("PERK: skill points were reset: %d to spend"):format(left))
            if PK.progTop then PK.progTop.have = nil end
        else
            PK.progOn = false
            log("PERK: the skill tree was made again, putting my skills back")
        end
    end
    PK.treeWas = ta
    if not PK.progOn then
        PK.progOn = true
        local m = PK.progRead()
        if not m or not tonumber(m.CurrentLevel) then log("PERK: no co-op level kept for this host yet"); PK.fixPoints(tt, list); return end
        for _, k in ipairs(PK.LVF) do pcall(function() lc[k] = tonumber(m[k]) end) end
        pcall(function() lc.BufferXP = tonumber(m.CurrentXP) end)
        for _, fd in ipairs(fields) do
            local v = m["p." .. fd.n]
            if v then pcall(function() if fd.b then ps[fd.n] = v == "true" else ps[fd.n] = tonumber(v) end end) end
        end
        local un = 0
        for _, sk in ipairs(list) do
            if m["s." .. sk.n] and safe(function() return tt:IsTechnologyUnlocked(sk.a) end, true) ~= true then
                pcall(function() tt:UnlockTechnology(sk.a) end); un = un + 1
            end
        end
        for _, k in ipairs({ "SkillPoints", "CurrentPoints" }) do
            if tonumber(m[k]) then pcall(function() tt[k] = math.floor(tonumber(m[k])) end) end
        end
        PK.fixPoints(tt, list)
        PK.progTop = { lv = tonumber(m.CurrentLevel), xp = tonumber(m.CurrentXP) or 0 }
        pcall(function() lc:LoadComponent() end)   -- shows them on the HUD
        PK.progLast = nil
        log(("PERK: got my co-op level back: level %s, %.0f XP, %d skill(s) unlocked again"):format(tostring(lc.CurrentLevel), lc.CurrentXP, un))
        return
    end
    -- Dying costs a level: the game takes one off and sets the XP to 0, for the
    -- host too. Any other drop is the game putting its own save's level over the
    -- co-op one: put the kept one back instead of saving the low one.
    local lv, xp, top = tonumber(lc.CurrentLevel) or 0, tonumber(lc.CurrentXP) or 0, PK.progTop
    if top and xp < 1 and top.lv - lv <= 1 and (lv < top.lv or top.xp >= 1) then
        log(("PERK: died: level %d -> %d, as in the game"):format(top.lv, lv))
    elseif top and (lv < top.lv or (lv == top.lv and xp < top.xp - 0.5)) then
        PK.progBack = (PK.progBack or 0) + 1
        if PK.progBack <= 10 then log(("PERK: my level dropped from %d (%.0f XP) to %d (%.0f XP) - putting it back"):format(top.lv, top.xp, lv, xp)) end
        PK.progOn = false
        return
    end
    -- Skills only go away with "Reset Points", which gives the points back.
    -- Gone without that: the game put its own save's tree over ours (a player
    -- lost 16 points' worth: no skills and 0 points left, until they reset).
    local pts, should, have = PK.points(tt, list)
    if top and top.have and have < top.have and pts < should then
        PK.skBack = (PK.skBack or 0) + 1
        if PK.skBack <= 5 then
            log(("PERK: %d of my skills went away without a reset - putting them back"):format(top.have - have))
            PK.progOn = false
            return
        end
    end
    PK.fixPoints(tt, list)
    PK.progTop = { lv = lv, xp = xp, have = have }
    local out = {}
    for _, k in ipairs(PK.LVF) do out[#out + 1] = k .. "=" .. tostring(lc[k]) end
    for _, fd in ipairs(fields) do out[#out + 1] = "p." .. fd.n .. "=" .. tostring(ps[fd.n]) end
    for _, sk in ipairs(list) do
        if safe(function() return tt:IsTechnologyUnlocked(sk.a) end, false) == true then out[#out + 1] = "s." .. sk.n .. "=1" end
    end
    for _, k in ipairs({ "SkillPoints", "CurrentPoints" }) do out[#out + 1] = k .. "=" .. tostring(tt[k]) end
    local txt = table.concat(out, "\n") .. "\n"
    if txt == PK.progLast then return end
    -- a game that dies while writing must not leave an empty file behind
    local path = PK.progPath()
    local f = io.open(path .. ".tmp", "w")
    if f then f:write(txt); f:close(); os.remove(path); os.rename(path .. ".tmp", path); PK.progLast = txt end
end
gameLoop(4000, function() pcall(PK.sendHostId); local ok, e = pcall(PK.progTick); if not ok and not PK.progErr then PK.progErr = true; log("PERK: " .. tostring(e):sub(1, 200)) end end)

-- Crafting trace (cheap, crafting is rare): the Jig inventory already does
-- crafting as server requests (SERVER_RequestCraftItem -> host crafts ->
-- CLIENT_ItemCraftedResponse), so this only logs it. "CR:" lines.
-- A joiner's craft at a workbench was sometimes refused by the host although the
-- materials were there (SrKWaLLa: nails; the item shows up and is gone again).
-- When the joiner is told no, the host looks for itself: count the materials,
-- take them, hand over the item. Also says why if it can't.
-- Why it was refused: a bench's recipe list is empty until someone opens it, and
-- only on the machine that opened it. Unless the host had used that very bench,
-- the host had no recipes there. So the joiner says which bench they have open
-- and which table of recipes it shows, and the host fills in its own.
BD.CR = { TAG = 0x53444352, TAB = 0x53444354, last = {}, tab = {}, L = "ItemsToCraft_4_BD8109364B29C67733A91FB124A74183",
    CLS = { "BP_CraftingStation_C", "BP_CookingStation_C", "Buildable_CraftingWorkbench_C",
        "Buildable_WeaponsEquipmentWorkbench_C", "Buildable_ConstructionBench_C", "Buildable_Campfire_C" } }
-- the game's own recipe tables, in the same order on every machine
BD.CR.tables = function()
    local dt = StaticFindObject("/Game/Inventory/Crafting/DT_CraftingTableTypes.DT_CraftingTableTypes")
    if not dnValid(dt) then return {} end
    local out = {}
    for _, n in pairs(dt:GetRowNames()) do
        n = type(n) == "string" and n or n:ToString()
        out[#out + 1] = { name = n, list = safe(function() return dt:FindRow(n)[BD.CR.L] end, nil) }
    end
    return out
end
BD.CR.item = function(list, i)
    local da = safe(function() return BD.CR.id(list[i]["ItemToCraft_4_D2CE3CA74FD5DD913A8E86BB23414908"]) end, nil)
    return dnValid(da) and da:GetAddress() or 0
end
-- joiner: this bench is open here, tell the host what it shows
BD.CR.tell = function(comp)
    if dnIsHost() or not dnValid(comp) then return end
    local list = safe(function() return comp.ItemsToCraft end, nil)
    local n = safe(function() return #list end, 0)
    local own = safe(function() return comp:GetOwner() end, nil)
    if n == 0 or not dnValid(own) or className(own) == "BP_PlayerCharacter_C" then return end
    local row
    for i, t in ipairs(BD.CR.tables()) do
        if safe(function() return #t.list end, 0) == n and BD.CR.item(t.list, 1) == BD.CR.item(list, 1) and BD.CR.item(t.list, n) == BD.CR.item(list, n) then row = i end
    end
    if not row then log("CR: " .. className(own) .. " shows recipes I don't know (" .. n .. ")"); return end
    local s = comp:GetAddress() .. ":" .. row
    if BD.CR.told == s and os.clock() - BD.CR.toldAt < 5 then return end
    BD.CR.told, BD.CR.toldAt = s, os.clock()
    local me, l = safe(function() return dnLocalPC().Pawn end, nil), own:K2_GetActorLocation()
    if not dnValid(me) then return end
    bdForward(me, me.BP_JigMultiplayer, { A = BD.CR.TAB, B = math.floor(l.X + 0.5), C = math.floor(l.Y + 0.5), D = row })
end
-- a click in a bench's window. A construction bench has two tables of recipes and
-- shows one at a time, on each machine for itself: the host made a joiner's modular
-- pieces from the standard table. The joiner says which one; the host puts its own
-- back when it clicks (CurrentCraftingTable counts the tables from 0).
BD.CR.click = function(ui)
    if not dnValid(ui) then return end
    local c = safe(function() return ui.MPComponent end, nil)
    if not dnValid(c) then return end
    if not dnIsHost() then BD.CR.tell(c); return end
    local cur = safe(function() return c:GetOwner().CurrentCraftingTable end, nil)
    if type(cur) ~= "number" or not dnCoop() then return end
    local t = BD.CR.tables()[cur + 1]
    if t and t.list and #t.list > 0 and #t.list ~= #c.ItemsToCraft then c.ItemsToCraft = t.list; log("CR: put my own " .. t.name .. " recipes back") end
end
-- host: fill in the bench the joiner has open
BD.CR.rx = function(who, u)
    local t = BD.CR.tables()[u.D]
    if not t or not t.list then return end
    local best, bd = nil, 100 * 100
    for _, cn in ipairs(BD.CR.CLS) do
        for _, a in ipairs(safe(function() return FindAllOf(cn) end, nil) or {}) do
            local l = dnValid(a) and safe(function() return a:K2_GetActorLocation() end, nil)
            local d = l and (l.X - u.B)^2 + (l.Y - u.C)^2
            if d and d < bd and dnValid(safe(function() return a.BP_JigMultiplayer end, nil)) then best, bd = a, d end
        end
    end
    if not best then log(("CR: a joiner opened a bench at %d,%d that I can't find"):format(u.B, u.C)); return end
    local comp = best.BP_JigMultiplayer
    BD.CR.tab[who:GetAddress()] = { comp = comp:GetAddress(), list = t.list }
    local n = #comp.ItemsToCraft
    if n == #t.list and BD.CR.item(comp.ItemsToCraft, 1) == BD.CR.item(t.list, 1) then return end
    local ok, e = pcall(function() comp.ItemsToCraft = t.list end)
    log(("CR: a joiner opened %s, gave it the %s recipes (%d -> %d) -> %s %s"):format(className(best), t.name, n, #comp.ItemsToCraft, tostring(ok), ok and "" or tostring(e):sub(1, 120)))
end
BD.CR.id = function(e) return safe(function() return e["ItemID_28_01CA27D84AF7D1014D9E2E83894C1848"] end, nil) end
BD.CR.n = function(e) return math.max(1, tonumber(safe(function() return e["Count_8_DD79AF2A46126A338C8DCCB4616D91CD"] end, 1)) or 1) end
BD.CR.redo = function(who)
    local r = BD.CR.last[who:GetAddress()]
    if not r or not r.idx or os.clock() - r.at > 10 or not dnValid(r.comp) then log("CR: a joiner's craft was refused, and I don't know which"); return end
    local tab = BD.CR.tab[who:GetAddress()]
    local rec = (tab and tab.comp == r.comp:GetAddress() and tab.list or r.comp.ItemsToCraft)[r.idx + 1]
    local out = rec["ItemToCraft_4_D2CE3CA74FD5DD913A8E86BB23414908"]
    local need = rec["ItemsNeeded_8_03B3B6B348EE04631090FFB588341C30"]
    local da = BD.CR.id(out)
    if not dnValid(da) then log("CR: a joiner's craft was refused, no item in recipe " .. r.idx); return end
    local name, have, take, jig = bdPath(da):match("([%w_]+)$") or "?", BD.PJ.contents(who), {}, who.BP_JigMultiplayer
    for i = 1, #need do
        local want, n = BD.CR.id(need[i]), BD.CR.n(need[i])
        if not dnValid(want) then log("CR: can't read what " .. name .. " needs"); return end
        local left, total = n, 0
        for _, it in ipairs(have) do
            if it.da:GetAddress() == want:GetAddress() then
                total = total + it.n
                local k = math.min(left, it.n)
                if k > 0 then take[#take + 1] = { g = it.g, n = k }; left = left - k end
            end
        end
        if left > 0 then log(("CR: a joiner's %s was refused: they have %d of %d %s"):format(name, total, n, bdPath(want):match("([%w_]+)$") or "?")); return end
    end
    if BD.PJ.giveBack(who, { { da = da, n = BD.CR.n(out) } }) < 1 then log("CR: a joiner's " .. name .. " was refused, and I couldn't add it either"); return end
    local ok = true
    for _, t in ipairs(take) do ok = pcall(function() jig:SERVER_RequestConsumeItem(jig, t.g, t.n, "") end) and ok end
    log(("CR: a joiner's %s was refused, made it for them; materials taken -> %s"):format(name, tostring(ok)))
end
BD.crHook = function()
    if BD.crHooked then return end
    BD.crHooked = true
    local J = "/Game/JigSInventory/Jigsaw/Components/BP_JigComponent.BP_JigComponent_C:"
    local ok1 = pcall(RegisterHook, J .. "HandleServerFuncRequestCraft", function(ctx, comp, idx)
        local jig = ctx:get()
        local o = safe(function() return jig:GetOwner() end, nil)
        log(("CR: craft request on the host from %s, recipe %s via %s"):format(
            (dnValid(o) and safe(function() return o:IsLocallyControlled() end, true) == false) and "a joiner" or "the host",
            tostring(safe(function() return idx:get() end, "?")), tostring(safe(function() return className(comp:get():GetOwner()) end, "?"))))
        if dnValid(o) and safe(function() return o:IsLocallyControlled() end, true) == false then
            BD.CR.last[o:GetAddress()] = { comp = safe(function() return comp:get() end, nil), idx = tonumber(safe(function() return idx:get() end, nil)), at = os.clock() }
        end
    end)
    -- no room for the result: the game drops it, at the host's feet
    local okd = pcall(RegisterHook, J .. "HandleServerFuncRequestCraftDrop", function(ctx, comp, idx)
        local jig, c = ctx:get(), safe(function() return comp:get() end, nil)
        local o = safe(function() return jig:GetOwner() end, nil)
        local i = tonumber(safe(function() return idx:get() end, nil))
        if not i or not dnValid(c) or not dnValid(o) or safe(function() return o:IsLocallyControlled() end, true) ~= false then return end
        local tab = BD.CR.tab[o:GetAddress()]
        local out = safe(function() return (tab and tab.comp == c:GetAddress() and tab.list or c.ItemsToCraft)[i + 1]["ItemToCraft_4_D2CE3CA74FD5DD913A8E86BB23414908"] end, nil)
        local da, n = out and BD.CR.id(out), out and BD.CR.n(out) or 1
        if not dnValid(da) then log("CR: a joiner crafted with full bags, can't tell what (recipe " .. i .. ")"); return end
        local need, used = safe(function() return (tab and tab.comp == c:GetAddress() and tab.list or c.ItemsToCraft)[i + 1]["ItemsNeeded_8_03B3B6B348EE04631090FFB588341C30"] end, nil), {}
        for k = 1, need and #need or 0 do
            local w = BD.CR.id(need[k])
            if dnValid(w) then used[w:GetAddress()] = true end
        end
        gameDelay(100, function()
            if not (dnValid(jig) and dnValid(da) and dnValid(o)) then return end
            local good, e = pcall(BD.addedFor, jig, da, n)
            if not good then log("CR: " .. tostring(e):sub(1, 200)) end
            -- this way of crafting doesn't tell the joiner what it used up
            good, e = pcall(function()
                for _, it in ipairs(BD.PJ.contents(o)) do
                    if used[it.da:GetAddress()] then jig:CLIENT_UpdateCount(jig, it.g, it.n, { A = 0, B = 0, C = 0, D = 0 }) end
                end
            end)
            if not good then log("CR: counts: " .. tostring(e):sub(1, 200)) end
        end)
    end)
    if not okd then log("CR: no hook for crafting with full bags") end
    local ok2 = pcall(RegisterHook, J .. "ClientFuncItemCrafted", function(ctx, tmp, added, success)
        if dnIsHost() then return end
        local good = safe(function() return success:get() end, nil)
        log("CR: host answered my craft: success=" .. tostring(good))
        if good == false then
            local me = safe(function() return dnLocalPC().Pawn end, nil)
            if dnValid(me) then bdForward(me, me.BP_JigMultiplayer, { A = BD.CR.TAG, B = 0, C = 0, D = 0 }) end
        end
    end)
    -- on opening a bench
    local ok3 = pcall(RegisterHook, J .. "SetupInventoryWidget", function(ctx)
        local c = ctx:get()
        if safe(function() return c:IsCraftingStation() end, false) ~= true then return end
        if not BD.CR.uiHook then
            local U = "/Game/Inventory/Widgets/Crafting/W_ConstructionWorkbenchUI.W_ConstructionWorkbenchUI_C"
            if dnValid(StaticFindObject(U)) then
                BD.CR.uiHook = true
                for _, f in ipairs({ "EventOnMouseButtonDown", "OnStandardMouseButtonDown", "OnModularMouseButtonDown" }) do
                    local ok = pcall(RegisterHook, U .. ":" .. f, function(w)
                        local ui = w:get()
                        gameDelay(1, function() local ok2, e = pcall(BD.CR.click, ui); if not ok2 then log("CR: " .. tostring(e):sub(1, 200)) end end)
                    end)
                    if not ok then log("CR: no hook on " .. f) end
                end
            end
        end
        if dnIsHost() then return end
        gameDelay(150, function() local ok, e = pcall(BD.CR.tell, c); if not ok then log("CR: " .. tostring(e):sub(1, 200)) end end)
    end)
    log(("CR: crafting trace hooks %s/%s/%s"):format(tostring(ok1), tostring(ok2), tostring(ok3)))
end

-- A joiner's game spawns its own vehicles too (they come up as ours - local
-- authority - not the host's). Those never sync with anything: getting into
-- one drives a car only we can see, and the host's real car sits in the same
-- spot. Hide them and switch their collision off so only the host's show.
-- The vehicle trader's buttons check the money and spawn the car in the buyer's own
-- game. A joiner's own game doesn't know what they carry, so it always said "Not
-- enough money" (and a car made there would be theirs alone). The host does the sale.
BD.VB = { TAG = 0x53445642, FN = "/Game/UI/Widgets/Other/VehicleVendorButton.VehicleVendorButton_C:BndEvt__VehicleVendorButton_Button_K2Node_ComponentBoundEvent_1_OnButtonClickedEvent__DelegateSignature" }
BD.VB.hook = function()
    local f = StaticFindObject(BD.VB.FN)
    if not dnValid(f) or BD.VB.fn == f:GetAddress() then return end
    local ok = pcall(RegisterHook, BD.VB.FN, function(ctx)
        if dnIsHost() then return end
        local good, e = pcall(function()
            local b = ctx:get()
            local name = b.Vehicle:GetFName():ToString()
            local price = tonumber((b.Price:ToString():gsub("[^%d]", "")))
            if not price then log("VB: no price on " .. name); return end
            if os.clock() - (BD.VB.at or -9) < 1 then return end   -- a double click buys one
            BD.VB.at = os.clock()
            local me = dnLocalPC().Pawn
            bdForward(me, me.BP_JigMultiplayer, { A = BD.VB.TAG, B = bdHash(name), C = price, D = 0 })
            log(("VB: asked the host for %s at %d"):format(name, price))
            -- my own game's answer doesn't count, the host sends the real one
            gameDelay(1, function()
                for _, w in ipairs(FindAllOf("NotficationUI_C") or {}) do
                    if dnValid(w) and dnValid(safe(function() return w:GetParent() end, nil)) and w.NotificationDetailsStruct[BD.NT.MSG]:ToString() == "Not enough money" then w:RemoveFromParent() end
                end
                pcall(BD.vehGhosts)
            end)
        end)
        if not good then log("VB: " .. tostring(e):sub(1, 160)) end
    end)
    if ok then BD.VB.fn = f:GetAddress(); log("VB: hooked the vehicle trader's buttons") end
end
BD.VB.say = function(who, txt)
    pcall(function() who.Controller:ClientMessage("|" .. txt, FName(BD.NT.TYPE), 0.0) end)
end
BD.VB.rx = function(who, u)
    -- the car and its price from the host's own list
    local cls, price
    local row = StaticFindObject("/Game/Blueprints/Vehicles/Spawner/DT_VehicleInfo.DT_VehicleInfo"):FindRow("Trader")
    local list = row.Vehicles_14_6F62AF3348A4068731BE22ACF609D1D5
    for i = 1, #list do
        local c = list[i].Vehicles_11_54A68FE74C492D4E1322A1A28870318A
        if dnValid(c) and bdHash(c:GetFName():ToString()) == u.B then
            cls, price = c, math.floor(list[i].Price_10_6F62AF3348A4068731BE22ACF609D1D5 + 0.5)
        end
    end
    local sp, cash = FindFirstOf("BP_VehicleTraderSpawner_C"), StaticFindObject("/Game/Inventory/Items/DataAssets/Currency/DA_Money.DA_Money")
    if not (cls and dnValid(sp) and dnValid(cash)) then log("VB: a joiner wants a car I can't make"); return end
    local jig = who.BP_JigMultiplayer
    local function money()
        local n, t = 0, {}
        for _, it in ipairs(BD.PJ.itemsOf(jig)) do
            if it.path:find("DA_Money", 1, true) then n = n + it.n; t[it.g.A .. "," .. it.g.B] = it end
        end
        return n, t
    end
    local name, have, was = cls:GetFName():ToString(), money()
    if have < price then
        log(("VB: a joiner has %d, %s costs %d"):format(have, name, price))
        BD.VB.say(who, "Not enough money")
        return
    end
    jig:TakeMoney(price, cash, {})
    sp:SpawnVehicle(cls)
    -- their screen: each stack that got smaller, 0 takes it away
    local left, now = money()
    for k, it in pairs(was) do
        local n = now[k] and now[k].n or 0
        if n ~= it.n then jig:CLIENT_UpdateCount(jig, it.g, n, { A = 0, B = 0, C = 0, D = 0 }) end
    end
    log(("VB: a joiner bought %s for %d (money %d -> %d)"):format(name, price, have, left))
    BD.VB.say(who, "Vehicle bought")
end
-- op142: "vehicles despawning with all loot in their storage". Not recreated.
-- Host: write down when a car goes missing or is suddenly somewhere else.
BD.VW = { cars = {}, n = 0 }
BD.VW.tick = function()
    if not dnIsHost() then return end
    local men, now = {}, {}
    for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
        if dnValid(p) and dnValid(safe(function() return p.Controller end, nil)) then men[#men + 1] = p:K2_GetActorLocation() end
    end
    if #men == 0 then BD.VW.cars = {}; return end   -- main menu, loading
    local function near(l)
        local d = 1e9
        for _, m in ipairs(men) do d = math.min(d, math.sqrt((m.X - l.X) ^ 2 + (m.Y - l.Y) ^ 2) / 100) end
        return d
    end
    local function note(txt) BD.VW.n = BD.VW.n + 1; if BD.VW.n <= 40 then log("VW: " .. txt) end end
    for _, v in ipairs(safe(function() return FindAllOf("BP_VehicleMaster_C") end, nil) or {}) do
        if BD.here(v) then
            local k = v:GetFName():ToString() .. v:GetAddress()
            local l, was = v:K2_GetActorLocation(), BD.VW.cars[k]
            local c = { cls = className(v), X = l.X, Y = l.Y, Z = l.Z, items = was and was.items or 0 }
            if near(l) < 150 or not was then
                -- only the number: reading every item of full cars at a base, every 5 s, is slow
                c.items = math.max(0, (BD.PJ.itemCount(v)))
            end
            now[k] = c
            if was then
                local d = math.sqrt((l.X - was.X) ^ 2 + (l.Y - was.Y) ^ 2 + (l.Z - was.Z) ^ 2) / 100
                if d > 300 or was.Z - l.Z > 10000 then
                    note(("%s jumped %.0f m, %.0f,%.0f,%.0f -> %.0f,%.0f,%.0f, %d items in it"):format(c.cls, d, was.X, was.Y, was.Z, l.X, l.Y, l.Z, c.items))
                end
            end
        end
    end
    for k, c in pairs(BD.VW.cars) do
        if not now[k] then note(("%s is gone, last at %.0f,%.0f,%.0f with %d items in it, %.0f m from the nearest player"):format(c.cls, c.X, c.Y, c.Z, c.items, near(c))) end
    end
    BD.VW.cars = now
end
gameLoop(5000, function()
    local ok, e = pcall(BD.VW.tick)
    if not ok and not BD.VW.err then BD.VW.err = true; log("VW: " .. tostring(e):sub(1, 200)) end
end)
BD.vehGhosts = function()
    if dnIsHost() then return end
    BD.VB.hook()
    for _, v in ipairs(safe(function() return FindAllOf("BP_VehicleMaster_C") end, nil) or {}) do
        -- by what it is, not by a list of addresses: a car that spawns later can get
        -- the address of a hidden one that's gone, and was left standing there
        if BD.here(v) and safe(function() return v:GetLocalRole() end, 0) == 3 and safe(function() return v.bHidden end, false) ~= true then
            if BD.vh.mine == v then BD.vh.mine = nil end
            pcall(function() v:SetActorHiddenInGame(true) end)
            pcall(function() v:SetActorEnableCollision(false) end)
            pcall(function() v:SetActorTickEnabled(false) end)
            local l = safe(function() return v:K2_GetActorLocation() end, { X = 0, Y = 0 })
            log(("VH: hid our own copy of %s at %.0f,%.0f (only the host's vehicles are real)"):format(className(v), l.X, l.Y))
        end
    end
    local ok, e = pcall(BD.vehPark)
    if not ok and not BD.vh.parkErr then BD.vh.parkErr = true; log("VH: parked cars: " .. tostring(e):sub(1, 150)) end
end
-- Until it was hidden, our own copy of a parked car stood in the host's one and
-- the two pushed each other apart, up to 160 m. A parked car sends no new position,
-- so it stayed where it was thrown while the host's blocked the way unseen, until
-- someone bumped it (ShariDC's truck). Put a parked car back where the host
-- has it, once it has been off by the same spot for two looks.
BD.vh.off = {}
BD.vehPark = function()
    local was = BD.vh.off
    BD.vh.off = {}
    for _, v in ipairs(safe(function() return FindAllOf("BP_VehicleMaster_C") end, nil) or {}) do
        if BD.here(v) and safe(function() return v:GetLocalRole() end, 0) == 1 then
            local rm = v.ReplicatedMovement
            local to, vel, l = rm.Location, rm.LinearVelocity, v:K2_GetActorLocation()
            local d = math.sqrt((to.X - l.X) ^ 2 + (to.Y - l.Y) ^ 2 + (to.Z - l.Z) ^ 2)
            local still = math.abs(vel.X) + math.abs(vel.Y) + math.abs(vel.Z) < 5
            if still and d > 40 and (to.X ~= 0 or to.Y ~= 0) then
                local key = v:GetAddress()
                local o = was[key] or { n = 0, tries = 0 }
                if o.x == to.X and o.y == to.Y then o.n = o.n + 1 else o.n, o.tries = 1, 0 end
                o.x, o.y = to.X, to.Y
                BD.vh.off[key] = o
                if o.n >= 2 and o.tries < 5 then
                    o.tries = o.tries + 1
                    local rot = rm.Rotation
                    local ok = pcall(function()
                        v:K2_SetActorLocationAndRotation({ X = to.X, Y = to.Y, Z = to.Z + 5 }, { Pitch = rot.Pitch, Yaw = rot.Yaw, Roll = rot.Roll }, false, {}, true)
                    end)
                    -- it can still be flying: stop it, or it's off again
                    local zero = { X = 0, Y = 0, Z = 0 }
                    local s1 = pcall(function() v.Mesh:SetAllPhysicsLinearVelocity(zero, false) end)
                    local s2 = pcall(function() v.Mesh:SetAllPhysicsAngularVelocityInDegrees(zero, false) end)
                    ok = ok and s1 and s2
                    log(("VH: %s was %.0f cm from where the host has it, put it back -> %s"):format(className(v), d, tostring(ok)))
                end
            end
        end
    end
end
BD.vehHook = function()
    if BD.vh.hooked then return end
    local V = "/Game/Blueprints/Vehicles/BP_VehicleMaster.BP_VehicleMaster_C:"
    local P = "/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C"
    local okIn = pcall(RegisterHook, V .. "Interact_GetInVehicle", function(ctx)
        local v = safe(function() return ctx:get() end, nil)
        if not dnValid(v) then return end
        if dnIsHost() then log("VH: get-in ran on the host for " .. className(v)); BD.vh.host = nil; pcall(BD.vehHostN, v); gameDelay(50, function() pcall(BD.vehSeats) end); return end
        BD.vh.mine, BD.vh.inAt = v, os.clock()
        log("VH: I got into " .. className(v) .. " -> " .. tostring(BD.vehSend(BD.VEH_IN, v)))
    end)
    local okOut = pcall(RegisterHook, V .. "ExitVehicle", function(ctx, can)
        if dnIsHost() or not BD.vh.mine then return end
        -- "Cannot exit vehicle" (still rolling, or no room): we're still in it.
        -- Telling the host we got out left us stuck in the driving view.
        if safe(function() return can:get() end, true) == false then return end
        local v = BD.vh.mine
        BD.vh.mine = nil
        log("VH: I got out -> " .. tostring(BD.vehSend(BD.VEH_OUT, v)))
    end)
    -- movement keys, as the game's own bindings see them (they fire every frame while held)
    local nk = 0
    pcall(function() StaticFindObject(P):ForEachFunction(function(fn)
        local nm = fn:GetFName():ToString()
        -- the host's F, for BD.vehFKey. Not RegisterKeyBind: that hears F typed in
        -- other windows too, and its callback runs on a second thread in this Lua
        -- state - pressed as often as F is, it crashed the game.
        if nm:find("^InpActEvt_IA_Interact_") then
            pcall(RegisterHook, P .. ":" .. nm, function()
                local now = os.clock()
                if now - (BD.vh.fEv or -10) < 0.9 then return end   -- press and release both come here
                BD.vh.fEv = now
                pcall(BD.vehFKey)
            end)
        end
        for _, k in ipairs({ "MoveForward", "MoveBackwards", "MoveLeft", "MoveRight", "Jump" }) do
            if nm:find("^InpActEvt_IA_" .. k .. "_") then
                if pcall(RegisterHook, P .. ":" .. nm, function() BD.vh.keys[k] = os.clock() end) then nk = nk + 1 end
            end
        end
    end) end)
    -- the car's own keys: hooks run after them, so while a friend drives, theirs
    -- are back on before the car moves
    local D, nd = "/Game/Blueprints/Components/VehicleDrivingComponent.VehicleDrivingComponent_C", 0
    pcall(function() StaticFindObject(D):ForEachFunction(function(fn)
        local nm = fn:GetFName():ToString()
        for _, k in ipairs({ "Forward", "Backwards", "Left", "Right", "Handbrake" }) do
            if nm:find("^InpActEvt_IA_Vehicle" .. k .. "_") and pcall(RegisterHook, D .. ":" .. nm, function()
                if BD.vh.driver then pcall(BD.vehHostKeys) end
            end) then nd = nd + 1 end
        end
    end) end)
    log("VH: car key hooks " .. nd)
    BD.vh.hooked = okIn and okOut
    log(("VH: vehicle hooks in=%s out=%s keys=%d"):format(tostring(okIn), tostring(okOut), nk))
end
BD.hook = function()
    if BD.hooked or BD.tries >= 30 then return end
    local cls = safe(function() return StaticFindObject("/Game/Blueprints/Components/BuildingComponent.BuildingComponent_C") end, nil)
    if not dnValid(cls) then return end
    BD.tries = BD.tries + 1
    local ok1 = pcall(RegisterHook, BD_COMP .. "Event_LaunchBuildMode", function(ctx)
        if dnIsHost() then BD.launchAt = os.clock(); pcall(BD.moveShare, ctx); return end
        local comp = safe(function() return ctx:get() end, nil)
        if dnValid(comp) then pcall(BD.send, comp) end
    end)
    local ok2 = pcall(RegisterHook, BD_COMP .. "Svr_SpawnBuild", function(ctx)
        if not dnIsHost() then return end
        local comp = safe(function() return ctx:get() end, nil)
        if dnValid(comp) then pcall(BD.afterSpawn, comp) end
    end)
    local ok3 = pcall(RegisterHook, BD_JIG .. "SERVER_ForwardInteract", function(ctx, actor, option, payload)
        if not dnIsHost() then return end
        local jig = safe(function() return ctx:get() end, nil)
        if dnValid(jig) then
            pcall(BD.moveFor, jig, actor)
            local ok, err = pcall(BD.receive, jig, payload)
            if not ok then log("BD: receive error " .. tostring(err):sub(1, 150)) end
        end
    end)
    if not BD.vh.hooked then pcall(BD.vehHook) end
    if not PK.hooked then pcall(PK.hook) end
    if not BD.crHooked then pcall(BD.crHook) end
    if not BD.vh.loop then
        BD.vh.loop = true
        gameLoop(20, function() pcall(BD.vehKeys) end)   -- 20 ms: a released key reaches the host sooner
        gameLoop(2000, function() pcall(BD.vehGhosts) end)
        gameLoop(300, function() if next(BD.vh.seat) or BD.vh.driver or BD.vh.hostCar then pcall(BD.vehSeats) end end)
        gameLoop(1000, function() if BD.vh.host and dnIsHost() and not safe(function() return dnLocalPC().Pawn:GetAttachParentActor():IsValid() end, false) then BD.vh.host = nil end end)
        gameLoop(250, function()
            local ok, err = pcall(dnIsHost() and BD.vehTell or BD.vehRiders)
            if not ok and not BD.vh.viewErr then BD.vh.viewErr = true; log("VH: " .. tostring(err):sub(1, 150)) end
        end)
    end
    if not BD.pkHooked then
        BD.pkHooked = pcall(RegisterHook, BD_JIG .. "CLIENT_AddActorToContainerSUCCESS", function(ctx, actor)
            if dnIsHost() then return end
            local jig = safe(function() return ctx:get() end, nil)
            local a = safe(function() return actor:get() end, nil)
            if dnValid(jig) and dnValid(a) then pcall(BD.sendPicked, jig, a) end
        end)
        -- picking up something you already carry (ammo) stacks instead
        local okS = pcall(RegisterHook, BD_JIG .. "CLIENT_AddStackActorResponse", function(ctx, success, uid, count, actor)
            if dnIsHost() then return end
            if safe(function() return success:get() end, false) ~= true then return end
            local jig = safe(function() return ctx:get() end, nil)
            local a = safe(function() return actor:get() end, nil)
            if dnValid(jig) and dnValid(a) then pcall(BD.sendPicked, jig, a) end
        end)
        local okLA = pcall(RegisterHook, BD_JIG .. "SERVER_RequestMoveItemToAnotherComp", function(ctx, from, to, uid, rot, idx, cont)
            if not dnIsHost() then return end
            local ok, err = pcall(BD.laNote, ctx, from, to, uid, rot, idx, cont)
            if not ok then log("LA: note error " .. tostring(err):sub(1, 120)) end
        end)
        log("LA: loot all hook -> " .. tostring(okLA))
        local okR1 = pcall(RegisterHook, BD_JIG .. "SERVER_RequestAddActorToContainer", function(ctx, actor)
            if not dnIsHost() then return end
            local jig = safe(function() return ctx:get() end, nil)
            if dnValid(jig) then pcall(BD.noteReq, jig, actor) end
        end)
        local okR2 = pcall(RegisterHook, BD_JIG .. "SERVER_RequestActorAddStackItem", function(ctx, actor)
            if not dnIsHost() then return end
            local jig = safe(function() return ctx:get() end, nil)
            if dnValid(jig) then pcall(BD.noteReq, jig, actor) end
        end)
        log(("PK: pickup hooks -> %s, stack %s, requests %s/%s"):format(tostring(BD.pkHooked), tostring(okS), tostring(okR1), tostring(okR2)))
    end
    BD.hooked = ok1 and ok2 and ok3
    if BD.hooked or BD.tries == 1 or BD.tries >= 30 then
        log(("BD: hooks launch=%s spawn=%s forward=%s"):format(tostring(ok1), tostring(ok2), tostring(ok3)))
    end
end

local PR = {}
CS.PR = PR
PR.sig = function(path)
    local fn = safe(function() return StaticFindObject(path) end, nil)
    if not (fn and safe(function() return fn:IsValid() end, false)) then return "missing" end
    local parts = {}
    pcall(function()
        fn:ForEachProperty(function(p)
            if #parts < 14 then
                parts[#parts + 1] = safe(function() return p:GetFName():ToString() end, "?") .. ":" ..
                    safe(function() return p:GetClass():GetFName():ToString() end, "?")
            end
        end)
    end)
    return table.concat(parts, ", ")
end
PR.structOf = function(obj, propName)
    local out = {}
    pcall(function()
        obj:GetClass():ForEachProperty(function(p)
            if safe(function() return p:GetFName():ToString() end, "") == propName then
                local inner = safe(function() return p:GetInner() end, nil)
                local sp = inner or p
                local st = safe(function() return sp:GetStruct() end, nil)
                if st then
                    st:ForEachProperty(function(f)
                        out[#out + 1] = safe(function() return f:GetFName():ToString() end, "?") .. ":" ..
                            safe(function() return f:GetClass():GetFName():ToString() end, "?")
                    end)
                end
            end
        end)
    end)
    return table.concat(out, ", ")
end

-- Joiner saves. A joiner used to start naked every session. The host now
-- keeps each joiner's inventory with the game's own Jig save functions (one
-- save slot per container, "SDMP_<id>_<n>") plus a small text file of their
-- stats, and puts it back when they join again. A joiner is recognised by a
-- name it sets itself on connect ("SDMP-<computer>-<user>") since the plain
-- IP connection gives every session a random name.
--   * saved every 30s while they're alive and loaded
--   * a joiner who died starts fresh (their next save overwrites the old one),
--     or keeps their things when the host plays with "keep inventory" (PJ.keeps)
-- On by default (joiner_saves=false in config.txt turns it off). Verified with
-- persisttest: a fresh body got 28 of 29 items and its clothes back and kept
-- them (the odd one out was a duplicate of an item the host still had).
local PJ = { st = {}, t = 0, said = {}, enabled = true }
BD.PJ = PJ   -- for BD.addRx, which is above this line
CS.PJ = PJ
local function pjDir()
    local src = debug.getinfo(1, "S").source or ""
    return src:match("^@(.*)[/\\]Scripts[/\\]main%.lua$") or "ue4ss/Mods/SDMPDiag"
end
local function pjSlug(id) return (id:gsub("[^%w%-_]", "_")) end
PJ.myId = function()
    local c = os.getenv("COMPUTERNAME") or "pc"
    local u = os.getenv("USERNAME") or "user"
    return "SDMP-" .. pjSlug(c .. "-" .. u):sub(1, 40) .. "@" .. SDMP_VERSION
end
-- "SDMP-<machine>-<user>@<version>" -> id, version
PJ.idOf = function(p)
    local ps = safe(function() return p.PlayerState end, nil)
    local n = dnValid(ps) and safe(function() return ps:GetPlayerName():ToString() end, nil) or nil
    if n and n:sub(1, 5) == "SDMP-" then
        local id, ver = n:match("^(.-)@(.+)$")
        return pjSlug(id or n), ver
    end
    return nil
end
local function pjMetaPath(id) return CS.keepPath("sdmp_save_" .. id .. ".txt") end
PJ.readMeta = function(id)
    local f = io.open(pjMetaPath(id), "r") or io.open(pjMetaPath(id) .. ".tmp", "r"); if not f then return nil end
    local m = {}
    for line in f:lines() do
        -- with the & of Hunger&ThirstComponent: without it a joiner came back with
        -- hunger and thirst full every time (Mekutama)
        local k, v = line:match("^([%w_&]+)=(.*)$")
        if k then m[k] = tonumber(v) or v end
    end
    f:close()
    return m
end
local function pjWriteMeta(id, m)
    -- a game that dies while writing must not leave half a file behind
    local path = pjMetaPath(id)
    local f = io.open(path .. ".tmp", "w"); if not f then return false end
    for k, v in pairs(m) do f:write(k .. "=" .. tostring(v) .. "\n") end
    f:close()
    os.remove(path)
    return os.rename(path .. ".tmp", path) == true
end
local PJ_STATS = {
    { "MedicalComponent", "Health" }, { "Hunger&ThirstComponent", "CurrentHunger" },
    { "Hunger&ThirstComponent", "CurrentThirst" }, { "StaminaComponent", "CurrentStamina" },
    { "LevellingComponent", "CurrentLevel" }, { "LevellingComponent", "CurrentXP" },   -- not on the character: skipped
    { "RadiationComponent", "CurrentRadiation" },
}
-- stat components on the character. LevellingComponent is on the controller
-- and so isn't found here: the joiner's own client keeps its level/XP, and
-- writing a saved level into the host's copy of its controller isn't safe.
PJ.statOwner = function(p, comp)
    return safe(function() return p[comp] end, nil)
end
PJ.itemCount = function(p)
    local jig = safe(function() return p.BP_JigMultiplayer end, nil)
    if not dnValid(jig) then return -1, 0 end
    return PJ.saveCount(jig)
end
-- items in the MainJigContainers of a jig component or a save object
PJ.saveCount = function(o)
    local mc = safe(function() return o.MainJigContainers end, nil)
    if not mc then return -1, 0 end
    local n = 0
    for i = 1, #mc do
        local items = safe(function() return mc[i]["ContainerItems_16_16E3D87B4C0AC5D6C9C861B96B5ABA8B"] end, nil)
        n = n + (items and #items or 0)
    end
    return n, #mc
end
-- The game keeps the host's character in one in-memory save object (Easy
-- Multi Save "Save_Player"), and the Jig inventory loads FROM that object
-- (LoadJigComponent). So a joiner is saved by copying their inventory arrays
-- into a fresh Save_Player object and writing it to its own slot, and loaded
-- by briefly swapping their arrays into the live save object, running the
-- game's own load (SERVER_RequestDataFromSave on their component), and
-- swapping the host's arrays straight back.
local PJ_FIELDS = { { "MainJigContainers", "MainJigContainers" }, { "MainContainersIDs", "MainUIDs" }, { "InventoryWeight", "Weights" } }
PJ.saveCls = function()
    return safe(function() return StaticFindObject("/Game/Blueprints/Saves/Save_Player.Save_Player_C") end, nil)
end
-- The save system (EMSObject) keeps one Save_Player per slot it has used, and
-- after New Game there are two: the old slot's and the new game's. The game
-- loads from the current one, which can't be told apart from here. Loading
-- through the wrong one emptied the joiner's inventory (bug report on 0.1.15:
-- "items 4 -> 0"). So use all of them. Our own temporary copies are the same
-- class but live outside the EMSObject.
PJ.lives = function()
    local out = {}
    for _, o in ipairs(safe(function() return FindAllOf("Save_Player_C") end, nil) or {}) do
        if dnValid(o) and safe(function() return o:GetFullName() end, ""):find("EMSObject", 1, true) then out[#out + 1] = o end
    end
    return out
end
PJ.live = function() return PJ.lives()[1] end
local function pjLen(v) return v and safe(function() return #v end, -1) or -1 end
local function pjNew()
    local GS = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    return safe(function() return GS:CreateSaveGameObject(PJ.saveCls()) end, nil)
end
-- copy the three save fields between two save objects
local function pjCopySave(dst, src)
    local ok = true
    for _, f in ipairs(PJ_FIELDS) do
        local good = pcall(function() dst[f[2]] = src[f[2]] end)
        if not good or pjLen(safe(function() return dst[f[2]] end, nil)) ~= pjLen(safe(function() return src[f[2]] end, nil)) then ok = false end
    end
    return ok
end
PJ.copySave = pjCopySave
PJ.writeMeta = function(id, m) return pjWriteMeta(id, m) end
PJ.saveSlot = function(p, slot)
    local jig = safe(function() return p.BP_JigMultiplayer end, nil)
    local obj = pjNew()
    if not (dnValid(jig) and obj) then return false, "no jig/save object" end
    local ok = true
    for _, f in ipairs(PJ_FIELDS) do
        local good = pcall(function() obj[f[2]] = jig[f[1]] end)
        if not good or pjLen(safe(function() return obj[f[2]] end, nil)) ~= pjLen(safe(function() return jig[f[1]] end, nil)) then ok = false end
    end
    if not ok then return false, "array copy failed" end
    local GS = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    local wrote = safe(function() return GS:SaveGameToSlot(obj, slot, 0) end, false)
    return wrote, wrote and "" or "SaveGameToSlot failed"
end
PJ.loadSlot = function(p, slot)
    local jig = safe(function() return p.BP_JigMultiplayer end, nil)
    local GS = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    -- LoadGameFromSlot on a slot that isn't there hands back a null object
    -- that Lua still sees as a value; reading it crashed the host
    if not safe(function() return GS:DoesSaveGameExist(slot, 0) end, false) then return false, "no save file " .. slot end
    local L = safe(function() return GS:LoadGameFromSlot(slot, 0) end, nil)
    if not dnValid(L) then L = nil end
    if not (dnValid(jig) and L) then
        return false, ("missing: jig=%s slot=%s"):format(tostring(dnValid(jig)), tostring(L ~= nil))
    end
    local want = PJ.saveCount(L)
    -- The load replaces the inventory on the host, but the joiner's screen keeps
    -- showing what was there before (the rags a new body starts with), and
    -- nothing can be done with those. So take what the save doesn't have off the
    -- body first, the game's own way: that also takes it off the joiner's screen.
    -- (CLIENT_ItemRemoved after the load does nothing.) hostTick has already
    -- noted anything they picked up, and gives it back after the load.
    if want > 0 then
        local keep, gone = {}, 0
        for _, it in ipairs(PJ.itemsOf(L)) do keep[PJ.gkey(it.g)] = true end
        for _, it in ipairs(PJ.contents(p)) do
            if not keep[PJ.gkey(it.g)] and pcall(function() jig:SERVER_RequestRemoveItem(jig, it.g, it.n, true) end) then gone = gone + 1 end
        end
        if gone > 0 then log(("PJ: took %d item(s) off before the load replaces them"):format(gone)) end
    end
    local ok, err, n = false, nil, 0
    -- twice at most: on a new game the save object the game loads from may only
    -- come into being during the first (then empty) load
    for try = 1, 2 do
        local lives, backups = PJ.lives(), {}
        n = #lives
        for k, live in ipairs(lives) do
            local b = pjNew()
            if not (b and pjCopySave(b, live)) then return false, "couldn't back up the host's save" end
            backups[k] = b
        end
        local swapped = true
        for _, live in ipairs(lives) do swapped = pjCopySave(live, L) and swapped end
        if swapped then ok, err = pcall(function() jig:SERVER_RequestDataFromSave(jig) end) end
        for k, live in ipairs(lives) do
            if not pjCopySave(live, backups[k]) then log("PJ: WARNING couldn't put the host's save back") end
        end
        if not swapped then return false, "couldn't swap in the joiner's save" end
        if want == 0 or (PJ.itemCount(p)) > 0 then break end
        log(("PJ: the load came back empty (%d save object(s), try %d)"):format(n, try))
    end
    return ok, tostring(err or "")
end
-- a second copy of a joiner's save, "SDMP_<id>_bak": renamed to the normal name
-- it brings back what they had when they last joined
PJ.backup = function(id, why)
    local GS = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    local slot = "SDMP_" .. id
    if not safe(function() return GS:DoesSaveGameExist(slot, 0) end, false) then return end
    local L = safe(function() return GS:LoadGameFromSlot(slot, 0) end, nil)
    if not dnValid(L) or PJ.saveCount(L) < 1 then return end
    log(("PJ: kept a second copy of %s's save (%d items, %s) -> %s"):format(id, PJ.saveCount(L), why, tostring(safe(function() return GS:SaveGameToSlot(L, slot .. "_bak", 0) end, false))))
end
PJ.save = function(p, id)
    local ok, why = PJ.saveSlot(p, "SDMP_" .. id)
    local m = { items = (PJ.itemCount(p)), saved = os.time(), slot = "SDMP_" .. id }
    for _, sdef in ipairs(PJ_STATS) do
        local v = safe(function() return PJ.statOwner(p, sdef[1])[sdef[2]] end, nil)
        if type(v) == "number" then m[sdef[1] .. "_" .. sdef[2]] = v end
    end
    if ok then pjWriteMeta(id, m) end
    return ok, why, m.items
end
-- The host's world is only kept when the game saves (F5, autosave, the menu),
-- the joiner every 30 s. When the host's game crashed, or was closed without
-- saving, the world went back to its last save and the joiner didn't: what they
-- had just put in a chest was gone from both, or was in both. And a joiner who
-- emptied their pockets, had the host save and left within 30 s kept it all.
-- So each world save also keeps the joiners as they are at that moment, and a
-- joiner coming into a freshly loaded world gets the one that belongs to it.
PJ.W = { live = {}, FRESH = "fresh=1\n" }   -- live: already played in this world, their own save is the newest
PJ.W.slot = function()
    local L, out = StaticFindObject("/Script/EasyMultiSave.Default__EMSFunctionLibrary"), {}
    local pc = dnLocalPC()
    if not (dnValid(L) and pc) then return nil end
    pcall(function() L:GetSlotInfoSaveGame(pc, out) end)
    local n = out.SaveGameName and safe(function() return out.SaveGameName:ToString() end, nil)
    return type(n) == "string" and n ~= "" and n or nil
end
PJ.W.base = function(id, slot)
    return CS.keepPath("sdmp_world_" .. (id .. "_" .. slot):gsub("[^%w_-]", function(c) return ("%%%02X"):format(c:byte()) end))
end
PJ.W.sav = function(id)
    local la = os.getenv("LOCALAPPDATA")
    return la and (la .. "\\SurrounDead\\Saved\\SaveGames\\SDMP_" .. id .. ".sav")
end
PJ.W.read = function(path)
    local f = path and io.open(path, "rb"); if not f then return nil end
    local t = f:read("a"); f:close()
    return t and #t > 0 and t or nil
end
PJ.W.write = function(path, t)
    local f = io.open(path .. ".tmp", "wb"); if not f then return false end
    f:write(t); f:close(); os.remove(path)
    return os.rename(path .. ".tmp", path) == true
end
PJ.W.ids = function(add)
    local path, l = CS.keepPath("sdmp_world_ids.txt"), {}
    for id in (PJ.W.read(path) or ""):gmatch("[^\r\n]+") do l[id] = true end
    if add and not l[add] then
        l[add] = true
        local o = {}; for id in pairs(l) do o[#o + 1] = id end
        PJ.W.write(path, table.concat(o, "\n") .. "\n")
    end
    return l
end
-- host: a new world since the last look? Then nobody has played in it yet
-- Loading a save keeps the world and its game mode, and only takes the map out
-- and puts it back. So "which world is this" is: which copy of the map. nil while
-- there is none.
PJ.W.key = function()
    local now = os.clock()
    if PJ.W.keyAt and now >= PJ.W.keyAt and now - PJ.W.keyAt < 1 then return PJ.W.keyIs end
    local k = ""
    for _, cn in ipairs({ "Landscape", "InstancedFoliageActor", "BP_SurroundeadGameState_C" }) do
        local o = safe(function() return FindFirstOf(cn) end, nil)
        -- the main menu is a level with a landscape of its own: no world to play in
        if cn == "Landscape" then PJ.W.menu = dnValid(o) and safe(function() return o:GetFullName() end, ""):find("/MainMenu", 1, true) ~= nil end
        if not dnValid(o) or PJ.W.menu then k = nil; break end
        k = k .. o:GetAddress() .. ":"
    end
    PJ.W.keyAt, PJ.W.keyIs = now, k
    return k
end
PJ.W.check = function()
    local a = PJ.W.key()
    if (a or "out") == PJ.W.world or not (a or PJ.W.world) then return end
    if PJ.W.world ~= "out" then
        PJ.W.live, PJ.W.from = {}, nil
        -- a joiner who was dead when the host loaded a save isn't any more: give
        -- them their things as in that save, not a fresh start
        for _, st in pairs(PJ.st) do st.died, st.kept, st.pawn, st.ready = false, nil, nil, false end
    end
    PJ.W.world, PJ.W.outAt = a or "out", os.clock()
    if a then
        PJ.W.from = PJ.W.slot()
        -- New on the menu blanks the save's name, and it stays blank until the world is loaded from a save
        local n = safe(function() return FindFirstOf("EMSObject").CurrentSaveGameName:ToString() end, nil)
        PJ.W.new = n == ""
        log(("PJ: this world is %s (save \"%s\")"):format(PJ.W.new and "brand new" or "from a save", tostring(PJ.W.from)))
    end
end
-- the map is out (a save is loading): nobody's things can be read or given now
PJ.W.out = function() return PJ.W.world == "out" and (PJ.W.menu or os.clock() - PJ.W.outAt < 40) end
-- host: this joiner is about to get their things
PJ.W.pick = function(id)
    if PJ.W.live[id] then return end
    PJ.W.live[id] = true
    local slot = PJ.W.slot()
    if not slot then return end
    local b = PJ.W.base(id, slot)
    PJ.W.ids(id)
    local sav, txt = PJ.W.read(b .. ".sav"), PJ.W.read(b .. ".txt")
    local cur, curT = PJ.W.read(PJ.W.sav(id)), PJ.W.read(pjMetaPath(id))
    -- Their first time in a new game: start fresh, like the host. They came in
    -- with everything from the host's last world (ShariDC). What they had is kept:
    -- each save since 0.1.24 has its own copy, and worlds older than that get ".old".
    local old = PJ.W.base(id, "old world")
    if PJ.W.new or txt == PJ.W.FRESH then
        if cur and curT and not PJ.W.read(old .. ".txt") then PJ.W.write(old .. ".sav", cur); PJ.W.write(old .. ".txt", curT) end
        for _, f in ipairs({ PJ.W.sav(id) or "", pjMetaPath(id), pjMetaPath(id) .. ".tmp" }) do os.remove(f) end
        log(("PJ: a new game - %s starts fresh (had %s items in another world)"):format(id, (curT or ""):match("items=(%d+)") or "no"))
        return
    end
    if not (sav and txt) then
        sav, txt = PJ.W.read(old .. ".sav"), PJ.W.read(old .. ".txt")
    end
    if not (sav and txt) or txt == curT then return end
    -- keep what they had, in case anyone wants it back
    if cur then PJ.W.write(b .. "_before.sav", cur) end
    if curT then PJ.W.write(b .. "_before.txt", curT) end
    local ok = PJ.W.write(PJ.W.sav(id), sav) and PJ.W.write(pjMetaPath(id), txt)
    log(("PJ: this world was last saved with %s having %s items (their newest save: %s) - using that one -> %s"):format(id,
        txt:match("items=(%d+)") or "?", (curT or ""):match("items=(%d+)") or "none", tostring(ok)))
end
-- host: the game saved the world to this slot
PJ.W.saved = function(slot)
    if not dnIsHost() or not slot then return end
    PJ.W.check()
    local said = {}
    for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
        for id, st in pairs(PJ.st) do
            if dnValid(p) and st.pawn == p:GetAddress() and st.ready and not st.kitAt and dnValid(safe(function() return p.Controller end, nil))
               and not safe(function() return p["PlayerDead?"] end, true) and not DN.isDown(p) then
                st.lastSave = os.clock()
                local ok, _, n = PJ.save(p, id)
                said[#said + 1] = ("%s now (%s items, %s)"):format(id, tostring(n), tostring(ok))
            end
        end
    end
    for id in pairs(PJ.W.live) do PJ.W.ids(id) end
    for id in pairs(PJ.W.ids()) do
        local to, sav, txt = PJ.W.base(id, slot)
        if not PJ.W.live[id] and (PJ.W.new or (PJ.W.from and PJ.W.read(PJ.W.base(id, PJ.W.from) .. ".txt") == PJ.W.FRESH)) then
            os.remove(to .. ".sav")   -- hasn't been in this world yet: nothing from an older one with this name
            PJ.W.write(to .. ".txt", PJ.W.FRESH)
        end
        if PJ.W.live[id] then
            sav, txt = PJ.W.read(PJ.W.sav(id)), PJ.W.read(pjMetaPath(id))
        elseif PJ.W.from and PJ.W.from ~= slot then   -- not here today: same as in the save this world came from
            local b = PJ.W.base(id, PJ.W.from)
            sav, txt = PJ.W.read(b .. ".sav"), PJ.W.read(b .. ".txt")
        end
        if sav and txt then
            local ok = PJ.W.write(to .. ".sav", sav) and PJ.W.write(to .. ".txt", txt)
            if #said > 0 or not ok then log(("PJ: world saved (%s), kept %s with it: %s"):format(slot, table.concat(said, ", "), tostring(ok))) end
        end
    end
end
-- Joiner: "Save" (F5, the pause menu) writes the world around them, the
-- host's, over their own single player save. Their own game was gone, and the
-- next time they joined, their game loaded the host's base out of that save
-- first: a second copy of every chest, wall and door on top of the real ones,
-- and a chest whose copy they looked at couldn't be opened until the host moved
-- the real one. So in co-op their own save files are put back after each save,
-- and copies that came out of an older one are taken away.
PJ.OWN = { files = { "/Level.sav", "/Player.sav", "/PlayerInfo.sav", "/General.sav", "/Difficulties.sav", "/Slot.sav", "/Thumb.sav", "_SDQuests.sav", "_SkillTree.sav" } }
PJ.OWN.joined = function()
    local pc = dnLocalPC()
    local w = pc and safe(function() return pc:GetWorld() end, nil)
    local nd = dnValid(w) and safe(function() return w.NetDriver end, nil)
    local sc = nd and dnValid(nd) and safe(function() return nd.ServerConnection end, nil)
    return sc ~= nil and sc ~= false and dnValid(sc)
end
PJ.OWN.dir = function(slot)
    local la = os.getenv("LOCALAPPDATA")
    return la and (la .. "\\SurrounDead\\Saved\\SaveGames\\" .. slot)
end
PJ.OWN.putBack = function(slot)
    local K = PJ.OWN.kept
    if not K or K.slot ~= slot then return end
    local n = 0
    for f, t in pairs(K.data) do
        if PJ.W.read(K.dir .. f) ~= t and PJ.W.write(K.dir .. f, t) then n = n + 1 end
    end
    if n > 0 then log(("OWN: my own save \"%s\" is as it was before co-op again (%d files)"):format(slot, n)) end
    return n
end
PJ.OWN.saved = function(slot)
    if dnIsHost() or not slot or not PJ.OWN.joined() then return end
    -- the world part is written in the background: look more than once
    for _, ms in ipairs({ 2000, 5000, 12000 }) do gameDelay(ms, function() pcall(PJ.OWN.putBack, slot) end) end
    if not PJ.OWN.said then
        PJ.OWN.said = true
        pcall(dnNotify, "Only the host saves in co-op. Your own save is unchanged", dnLocalPC().Pawn, 6.0)
    end
end
PJ.OWN.tick = function()
    if dnIsHost() or not PJ.OWN.joined() then PJ.OWN.kept = nil; return end
    if not PJ.OWN.kept then
        local slot = PJ.W.slot()
        if slot then
            local K, n = { slot = slot, dir = PJ.OWN.dir(slot), data = {} }, 0
            for _, f in ipairs(PJ.OWN.files) do
                local t = K.dir and PJ.W.read(K.dir .. f)
                if t then K.data[f] = t; n = n + 1 end
            end
            PJ.OWN.kept = K
            log(("OWN: keeping my own save \"%s\" safe while in co-op (%d files)"):format(slot, n))
        end
    end
    -- Mine (not the host's, role 3) and made while running (level-placed
    -- things have no 2147... number). What I build is the host's too, and the
    -- see-through preview isn't one of these.
    -- A destroyed one stays in the list until the game cleans up: once is enough.
    local n, was = 0, PJ.OWN.gone or {}
    PJ.OWN.gone = {}
    for _, a in ipairs(safe(function() return FindAllOf("Buildable_MASTER_C") end, nil) or {}) do
        if dnValid(a) and safe(function() return a.Role end, 0) == 3 then
            local nm = a:GetFName():ToString()
            local key = nm .. a:GetAddress()
            if was[key] then PJ.OWN.gone[key] = true
            elseif nm:find("_2147%d%d%d%d%d%d$") and pcall(function() a:K2_DestroyActor() end) then
                n = n + 1
                PJ.OWN.gone[key] = true
            end
        end
    end
    if n > 0 then log(("OWN: took away %d built thing(s) that came out of my own save"):format(n)) end
end
gameLoop(2000, function()
    local ok, e = pcall(PJ.OWN.tick)
    if not ok and not PJ.OWN.err then PJ.OWN.err = true; log("OWN: " .. tostring(e):sub(1, 200)) end
end)
PJ.W.hook = function()
    if PJ.W.hooked or not PJ.enabled then return end
    local f = "/Game/Blueprints/SD_GameInstance.SD_GameInstance_C:AddSaveSlot"
    if not dnValid(StaticFindObject(f)) then return end
    PJ.W.hooked = true
    local ok = pcall(RegisterHook, f, function(_, slot)
        local n = safe(function() return slot:get():ToString() end, nil)
        gameDelay(1, function()
            local good, e = pcall(PJ.W.saved, n)
            pcall(PJ.OWN.saved, n)
            if not good then log("PJ: world save: " .. tostring(e):sub(1, 200)) end
        end)
    end)
    log("PJ: world save hook -> " .. tostring(ok))
end
-- the meta file (CS.keepPath) and the save itself (in the game's save
-- folder, which is a different one with and without Steam) can disagree
PJ.hasSave = function(id)
    local m = PJ.readMeta(id)
    local GS = StaticFindObject("/Script/Engine.Default__GameplayStatics")
    local slot = m and m.slot or ("SDMP_" .. id)
    if not safe(function() return GS:DoesSaveGameExist(slot, 0) end, false) then return nil end
    if not m then
        -- The save is there but the text file is gone (the mod's folder was
        -- deleted for an update). This used to count as "no save": the joiner
        -- got the starting clothes and that was saved over all they had.
        local L = safe(function() return GS:LoadGameFromSlot(slot, 0) end, nil)
        local n = dnValid(L) and PJ.saveCount(L) or 0
        log(("PJ: %s has a save with %d items but no text file for it"):format(id, n))
        if n < 1 then return nil end
        m = { items = n, slot = slot }
    end
    -- 0.1.15 and older could save a joiner with nothing at all: no clothes, so
    -- no pockets either. Start them over with the starting clothes.
    if tonumber(m.items) == 0 then return nil end
    return m
end
-- The game's "keep inventory" setting: a dead player drops no loot bag, their
-- things wait on the controller, and the game's own respawn puts them on the new
-- body. Joiners don't go through that respawn (it is made for player 0), so they
-- got the starting clothes and what they had was gone. Now the dead body's things
-- are saved and loaded into the new one. (LoseAllItemsOnDeath comes first in the game.)
PJ.cvar = function(name)
    return safe(function() return StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"):GetConsoleVariableBoolValue(name) end, false) == true
end
PJ.keeps = function() return PJ.cvar("Difficulty.KeepInventory") and not PJ.cvar("Difficulty.LoseAllItemsOnDeath") end
-- The game keeps a dead joiner's things on player 0's controller. When the host is
-- dead too and hasn't respawned yet, that replaced the host's own: put them back.
PJ.hostKeep = function()
    local b, pc = DN.hostPawn, dnLocalPC()
    if not (dnValid(b) and dnValid(pc) and safe(function() return b["PlayerDead?"] end, false) == true) then return end
    local ok, e = pcall(function()
        local k, jig = pc.KeepInventory, b.BP_JigMultiplayer
        k.MainJigContainers_15_DA110C204443D2AB30E541A1550FC694 = jig.MainJigContainers
        k.MainUIDs_16_CFDC4BBB4BB8861F7FAD1A9EED2D8711 = jig.MainContainersIDs
        k.Weights_10_948F84EE41B20820DD51D98A692CD033 = jig.InventoryWeight
    end)
    log("PJ: both of us are dead, the host's kept things put back -> " .. tostring(ok) .. (ok and "" or " " .. tostring(e):sub(1, 160)))
end
PJ.keepFrom = function(p, id)
    PJ.hostKeep()
    local n = PJ.itemCount(p)
    if n < 1 then log("PJ: keep inventory is on, but " .. id .. "'s body has nothing on it"); return false end
    local ok, why = PJ.saveSlot(p, "SDMP_" .. id)
    if ok then
        -- only the things: a dead body's health is no good to anyone
        local m = PJ.readMeta(id) or {}
        m.items, m.saved, m.slot = n, os.time(), "SDMP_" .. id
        pjWriteMeta(id, m)
    end
    log(("PJ: keep inventory is on, %s died with %d items, kept -> %s %s"):format(id, n, tostring(ok), why or ""))
    return ok
end
PJ.load = function(p, id, itemsOnly)
    local m = PJ.hasSave(id)
    if not m then return false, "no save" end
    local before = PJ.itemCount(p)
    local ok, why = PJ.loadSlot(p, m.slot or ("SDMP_" .. id))
    if not ok and tostring(why):find("slot=false", 1, true) then   -- the file is there but can't be read
        ok, why = PJ.loadSlot(p, "SDMP_" .. id .. "_bak")
        log(("PJ: %s's save can't be read, used the second copy -> %s"):format(id, tostring(ok)))
    end
    for _, sdef in ipairs(itemsOnly and {} or PJ_STATS) do
        local v = tonumber(m[sdef[1] .. "_" .. sdef[2]])
        -- saves from before the 2026-11 update used the old component name
        if not v and sdef[1] == "Hunger&ThirstComponent" then v = tonumber(m["HungerThirstComponent_" .. sdef[2]]) end
        if v then pcall(function() PJ.statOwner(p, sdef[1])[sdef[2]] = v end) end
    end
    local h = tonumber(m.MedicalComponent_Health)
    if h and h > 0 and not itemsOnly then
        pcall(function() p:SendHealthToClient(h) end)
        -- their game may still be putting up its HUD, which starts at 100: they saw
        -- full health with 30 left
        for _, t in ipairs({ 3000, 8000, 15000 }) do
            gameDelay(t, function()
                local now = dnValid(p) and dnHealth(p)
                if now and now > 0 and dnState(p) == "up" then pcall(function() p:SendHealthToClient(now) end) end
            end)
        end
    end
    log(("PJ: load into %s: items %d -> %d right after (save says %s) %s"):format(id, before, (PJ.itemCount(p)), tostring(m.items), why or ""))
    return ok, why
end
-- A first-time joiner's body comes with nothing on: the game only dresses
-- the host's own character on New Game (SetStartingItems does nothing for a
-- joiner). With no clothes they have no pockets, so every pick-up is refused.
-- Put the host's starting clothes straight into their clothing slots.
PJ.KIT = { { 5, "Torso/DA_OrangeShirt.DA_OrangeShirt" }, { 7, "Legs/DA_BlackHeavyJeans.DA_BlackHeavyJeans" }, { 8, "Feet/DA_Boots1.DA_Boots1" },
    { 15, "/Game/Inventory/Items/DataAssets/Weapons/Melee/1Handed/DA_Knife.DA_Knife" } }   -- the host starts with a knife too
PJ.asset = function(path)
    local o = safe(function() return StaticFindObject(path) end, nil)
    if not dnValid(o) then pcall(function() LoadAsset(path) end); o = safe(function() return StaticFindObject(path) end, nil) end
    return dnValid(o) and o or nil
end
PJ.giveKit = function(p)
    local jig = safe(function() return p.BP_JigMultiplayer end, nil)
    local _, nc = PJ.itemCount(p)
    if not dnValid(jig) or nc < 8 then return 0 end
    local got = 0
    for _, k in ipairs(PJ.KIT) do
        local items = safe(function() return jig.MainJigContainers[k[1]]["ContainerItems_16_16E3D87B4C0AC5D6C9C861B96B5ABA8B"] end, nil)
        local free = items and safe(function() return #items end, 1) == 0
        local da = free and PJ.asset(k[2]:sub(1, 1) == "/" and k[2] or "/Game/Inventory/Items/DataAssets/Equipment/Clothing/" .. k[2])
        if dnValid(da) and pcall(function() jig:Generate_AddNewItemToContainer(jig.MainContainersIDs[k[1]], da, 1, {}, {}) end) then got = got + 1 end
    end
    return got
end
-- A returning joiner's save loads a few seconds after their new body's
-- inventory exists, and the load replaces that inventory. Anything they picked
-- up in between was lost. So note what the body holds the moment its
-- inventory first exists (the game's own default items, before any pick-up),
-- and after the load add back whatever they gained since.
PJ.base = {}
PJ.gkey = function(g) return ("%d,%d,%d,%d"):format(g.A, g.B, g.C, g.D) end
PJ.contents = function(p) return PJ.itemsOf(safe(function() return p.BP_JigMultiplayer end, nil)) end
-- the same for a jig component or a save object
PJ.itemsOf = function(o)
    local out = {}
    local mc = safe(function() return o.MainJigContainers end, nil)
    for i = 1, (mc and #mc or 0) do
        local items = safe(function() return mc[i]["ContainerItems_16_16E3D87B4C0AC5D6C9C861B96B5ABA8B"] end, nil)
        for k = 1, (items and #items or 0) do
            local it = safe(function() return items[k]:get() end, nil) or items[k]
            local info = safe(function() return it["ItemInfo_25_937A083B4BD3D9B590E0A69C76A4F6F7"] end, nil)
            local d = info and safe(function() return info["ItemID_28_01CA27D84AF7D1014D9E2E83894C1848"] end, nil)
            local c = info and safe(function() return info["Count_8_DD79AF2A46126A338C8DCCB4616D91CD"] end, 1) or 1
            if dnValid(d) then
                out[#out + 1] = { path = bdPath(d), da = d, n = math.max(1, tonumber(c) or 1),
                    g = bdGuid(safe(function() return it["UniqueServerID_37_C49AE0DA449ACAE3BE4633A263303B68"] end, nil) or {}) }
            end
        end
    end
    return out
end
-- items in now that weren't in base (by item type and count)
PJ.extras = function(now, base)
    local left = {}
    for _, b in ipairs(base) do left[b.path] = (left[b.path] or 0) + b.n end
    local out = {}
    for _, it in ipairs(now) do
        local have = left[it.path] or 0
        local take = math.min(have, it.n)
        left[it.path] = have - take
        if it.n > take then out[#out + 1] = { path = it.path, da = it.da, n = it.n - take } end
    end
    return out
end
PJ.giveBack = function(p, list)
    local jig = safe(function() return p.BP_JigMultiplayer end, nil)
    local got = 0
    for _, it in ipairs(list) do
        local o = { {}, {}, {}, {} }
        PJ.gave = "not added"
        if dnValid(jig) and dnValid(it.da) and pcall(function() jig:AddNewItemSomewhere(it.da, it.n, nil, 0, true, FName("None"), o[1], o[2], o[3], o[4]) end) then
            got = got + 1
            -- what the game says it did: no room puts it on the ground at their feet
            for _, t in ipairs(o) do
                if t["Added"] == true then PJ.gave = "added" elseif t["Dropped?"] == true then PJ.gave = "no room, on the ground" end
            end
        end
    end
    return got
end
-- host, once a second
PJ.bodyAt = {}   -- when the host first saw each joiner body
PJ.hostTick = function()
    PJ.W.hook()
    if not dnCoop() then return end
    PJ.W.check()
    if PJ.W.out() then return end
    local now = os.clock()
    local bodies = {}
    for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
        if dnValid(p) and not safe(function() return p:IsLocallyControlled() end, true)
           and dnValid(safe(function() return p.Controller end, nil)) then
            local a0 = p:GetAddress()
            bodies[a0] = PJ.bodyAt[a0] or now
            if not PJ.base[a0] and select(2, PJ.itemCount(p)) >= 8 then PJ.base[a0] = PJ.contents(p) end
            local id, ver = PJ.idOf(p)
            if id then
                local st = PJ.st[id] or {}
                PJ.st[id] = st
                if ver ~= SDMP_VERSION and not st.verWarned then
                    st.verWarned = true
                    log(("PJ: %s is on mod version %s, host has %s"):format(id, tostring(ver), SDMP_VERSION))
                    pcall(dnNotify, ("A player joined with co-op mod %s - you have %s. Both of you need the same version."):format(tostring(ver), SDMP_VERSION), dnLocalPC() and dnLocalPC().Pawn)
                end
                if not PJ.enabled then goto continue end
                local addr = p:GetAddress()
                local dead = safe(function() return p["PlayerDead?"] end, false)
                if dead then
                    if not st.died then
                        st.died = true
                        -- not ready: they died before their things were on this body
                        st.kept = nil
                        if st.ready and st.pawn == addr and PJ.keeps() then
                            local good, e = pcall(PJ.keepFrom, p, id)
                            st.kept = good and e or nil
                            if not good then log("PJ: keep inventory: " .. tostring(e):sub(1, 200)) end
                        elseif not st.ready and PJ.keeps() then
                            st.kept = true   -- the save still has them
                        end
                    end
                elseif st.pawn ~= addr then
                    -- a new body for this joiner: a reconnect gets its things back,
                    -- a respawn after death starts over
                    st.pawn, st.ready, st.lastSave = addr, false, now
                    -- timers left from the old body would mark this one ready
                    -- before its things are in
                    st.loadAt, st.readyAt, st.kitAt = nil, nil, nil
                    -- The game needs ~8 s to set a new body's inventory up. Count
                    -- them from when the body appeared, not from when the joiner
                    -- finished loading and told us its id: that left joiners
                    -- standing there with nothing for 8 s longer than needed.
                    local setUp = math.max(now + 1, bodies[a0] + 8)
                    -- the id also means they can see the world now: dress everyone
                    CS.due[#CS.due + 1] = os.time() + 1
                    if not PJ.testReconnect then
                        local good, e = pcall(PJ.W.pick, id)
                        if not good then log("PJ: world copy: " .. tostring(e):sub(1, 200)) end
                    end
                    if st.died and st.kept and not PJ.testReconnect and PJ.hasSave(id) then
                        st.died, st.itemsOnly = false, true
                        st.loadAt, st.tries = setUp, 0
                        log("PJ: " .. id .. " respawned after dying - keep inventory is on, they get their things back")
                    elseif st.died and not PJ.testReconnect then
                        st.died = false; st.ready = true; st.kitAt = setUp; PJ.anyReady = true
                        log("PJ: " .. id .. " respawned after dying - starting fresh")
                    elseif PJ.hasSave(id) then
                        st.died = false
                        st.loadAt = setUp   -- let the game set the new body's inventory up first
                        st.tries = 0
                    else
                        st.ready = true; st.kitAt = setUp; PJ.anyReady = true
                        log("PJ: " .. id .. " has no save yet")
                    end
                elseif st.loadAt and now >= st.loadAt then
                    local m = PJ.hasSave(id) or {}
                    local _, nc = PJ.itemCount(p)
                    if nc < 1 and now < st.loadAt + 20 then goto continue end   -- inventory not built yet
                    st.loadAt = nil
                    local extra = PJ.extras(PJ.contents(p), PJ.base[addr] or {})
                    local ok, why = PJ.load(p, id, st.itemsOnly)
                    PJ.loaded = PJ.loaded or {}
                    PJ.loaded[p:GetAddress()] = { t = os.clock(), hp = dnHealth(p) }
                    if #extra > 0 then
                        -- picked up before the save loaded: add it back on top
                        gameDelay(1500, function()
                            local names = {}
                            for _, it in ipairs(extra) do names[#names + 1] = (it.path:match("([%w_]+)$") or "?") .. "x" .. it.n end
                            log(("PJ: gave %s back %d thing(s) picked up before the load: %s"):format(id, PJ.giveBack(p, extra), table.concat(names, ", ")))
                        end)
                    end
                    log(("PJ: loaded %s's save -> %s %s (body %.0fs old, saved health %s, health now %s)"):format(id, tostring(ok), tostring(why or ""),
                        now - bodies[a0], tostring(m.MedicalComponent_Health), tostring(dnHealth(p))))
                    st.readyAt = now + 4
                    st.want = tonumber(m.items)
                elseif st.readyAt and now >= st.readyAt then
                    -- (loading again on a shortfall made it worse: one load, then accept)
                    local have = PJ.itemCount(p)
                    -- Most of it missing: the load didn't work. The next save
                    -- would put that over the good one, so try again first, and
                    -- keep a copy whatever happens.
                    if (st.want or 0) >= 3 and have < st.want / 2 and (st.tries or 0) < 3 then
                        st.tries = (st.tries or 0) + 1
                        st.readyAt, st.loadAt = nil, now + 3
                        log(("PJ: %s has %d items but the save had %d - loading again (%d)"):format(id, have, st.want, st.tries))
                        goto continue
                    end
                    PJ.backup(id, have >= (st.want or 0) / 2 and "as they joined" or "the load came up short")
                    st.readyAt, st.ready = nil, true
                    PJ.anyReady = true
                    gameDelay(3000, function()
                        if not dnValid(p) then return end
                        local good, e = pcall(BD.BS.check, p)
                        if not good then log("BS: " .. tostring(e):sub(1, 200)) end
                    end)
                    local kept = st.itemsOnly; st.itemsOnly = nil
                    log(("PJ: %s now has %d items (save had %s), health %s"):format(id, have, tostring(st.want), tostring(dnHealth(p))))
                    if have > 1 then pcall(dnNotify, kept and "You kept your things" or "Welcome back - your things were restored", p) end
                elseif st.kitAt and now >= st.kitAt then
                    local _, nc = PJ.itemCount(p)
                    if nc < 8 and now < st.kitAt + 20 then goto continue end   -- inventory not built yet
                    st.kitAt = nil
                    local got = PJ.giveKit(p)
                    log(("PJ: gave %s the starting clothes and knife: %d of %d (body %.0fs old, health %s)"):format(id, got, #PJ.KIT, now - bodies[a0], tostring(dnHealth(p))))
                    -- the clothes are in their slots now but not on the body: a save
                    -- and load runs the game's own equip, which puts them on
                    if got > 0 then
                        local ok = PJ.save(p, id)
                        if ok then pcall(PJ.load, p, id) end
                        st.lastSave = now
                        -- the host starts with rags; the joiner's own vanish in that load
                        gameDelay(15000, function()
                            if not dnValid(p) or safe(function() return p["PlayerDead?"] end, true) then return end
                            for _, it in ipairs(PJ.contents(p)) do if it.path:find("DA_Rags") then return end end
                            local da = PJ.asset("/Game/Inventory/Items/DataAssets/Consumables/Medical/DA_Rags.DA_Rags")
                            log(("PJ: gave %s the starting rags: %d"):format(id, da and PJ.giveBack(p, { { da = da, n = 2 } }) or 0))
                        end)
                    end
                elseif st.ready and not DN.isDown(p) and (now - (st.lastSave or 0) >= 30
                       or (now - (st.lastSave or 0) >= 5 and (st.cnt ~= PJ.itemCount(p)   -- something came or went: they may leave any moment
                           or (dnHealth(p) or 100) < (st.hp or 0) - 10))) then   -- hurt: leaving doesn't heal
                    st.lastSave, st.cnt, st.hp = now, PJ.itemCount(p), dnHealth(p)
                    local ok, why, items = PJ.save(p, id)
                    if not PJ.said[id] or PJ.said[id] ~= items or not ok then
                        PJ.said[id] = items
                        log(("PJ: saved %s (%s items) -> %s %s"):format(id, tostring(items), tostring(ok), tostring(why or "")))
                    end
                end
            end
        end
        ::continue::
    end
    PJ.bodyAt = bodies
end
-- The host respawning (after dying, or pause menu > Suicide) deletes every
-- player's body, joiners' too: they vanished, came back 8 s later kilometres
-- away, and lost what they'd picked up since the last save. Can't be stopped,
-- so note where each joiner stands and save them just before it, and the
-- serving step puts them straight back (DN.back).
DN.back = {}
DN.placed = {}   -- joiner's controller -> the body that was put in its place
DN.keepJoiners = function(save)
    local now = os.clock()
    for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
        local c = dnValid(p) and safe(function() return p.Controller end, nil)
        if dnValid(c) and not safe(function() return c:IsLocalController() end, true) and not safe(function() return p["PlayerDead?"] end, true) then
            local l = safe(function() return p:K2_GetActorLocation() end, nil)
            -- not a body that only just appeared: it stands at a random start point
            -- until it's put by the host, and noting that spot put them back there
            -- (Alpha47400: both died, the joiner came back somewhere random)
            if l and math.abs(l.X) + math.abs(l.Y) > 1000 and DN.placed[c:GetAddress()] == p:GetAddress() then
                DN.back[c:GetAddress()] = { X = l.X, Y = l.Y, Z = l.Z, t = now, rot = safe(function() return p:K2_GetActorRotation() end, nil) }
            end
            if save and PJ.enabled and not DN.isDown(p) then
                for id, st in pairs(PJ.st) do
                    if st.pawn == p:GetAddress() and st.ready and not st.kitAt then
                        st.lastSave = now
                        log(("DN: saved %s before the host's respawn -> %s"):format(id, tostring((PJ.save(p, id)))))
                    end
                end
            end
        end
    end
end
-- A new player body takes the mouse for the game, on the host's machine too
-- (player 0). A joiner who came back while the host was on the death screen left
-- the host without a mouse there: no Respawn button could be clicked. Give it back.
DN.deathMouse = function(pc)
    if safe(function() return pc.bShowMouseCursor end, true) ~= false then return end
    for _, cn in ipairs({ "RespawnScreen_C", "ScreenPermadeath_C" }) do
        for _, w in ipairs(safe(function() return FindAllOf(cn) end, nil) or {}) do
            if dnValid(w) and safe(function() return w:IsInViewport() and w:IsVisible() end, false) then
                local ok = pcall(function() StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary"):SetInputMode_GameAndUIEx(pc, w, 0, false, false) end)
                pc.bShowMouseCursor = true
                log("RS: the host's death screen had lost the mouse, gave it back -> " .. tostring(ok))
                return
            end
        end
    end
end
-- The same with a menu open: a joiner who came in or came back to life left the
-- host stuck in the pause menu, nothing could be clicked and Esc did nothing
-- (Mekutama). Same for the inventory, journal and sleep screen.
DN.menuMouse = function(pc)
    if not dnValid(pc) or safe(function() return pc.bShowMouseCursor end, true) ~= false then return end
    local fresh = false
    for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
        if dnValid(p) and not safe(function() return p:IsLocallyControlled() end, true)
           and (safe(function() return p:GetGameTimeSinceCreation() end, 99) or 99) < 10 then fresh = true end
    end
    local me = safe(function() return pc.Pawn end, nil)
    local hud = safe(function() return pc:GetHUD() end, nil)
    local function up(w) return dnValid(w) and safe(function() return w:IsInViewport() and w:IsVisible() end, false) end
    -- in the main menu: none of its buttons worked any more
    if PJ.W.menu then
        for _, x in ipairs(safe(function() return FindAllOf("MenuWidget_C") end, nil) or {}) do
            if up(x) then
                local ok = pcall(function() StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary"):SetInputMode_UIOnlyEx(pc, x, 0, false) end)
                pc.bShowMouseCursor = true
                log("RS: a joiner's new body took the mouse from the host's main menu, gave it back -> " .. tostring(ok))
                return
            end
        end
    end
    local w, name = dnValid(hud) and zaHas(hud, "PauseMenu") and safe(function() return hud.PauseMenu end, nil) or nil, "pause menu"
    if not up(w) then
        w = nil
        if fresh and dnValid(me) then
            local inv = safe(function() return me.BP_JigMultiplayer.InventoryWidgetRef end, nil)
            local jou = safe(function() return me["JournalOpen?"] end, false) == true and safe(function() return me.InGameUI.JournalUI end, nil) or nil
            if up(inv) then w, name = inv, "inventory"
            elseif dnValid(jou) then w, name = jou, "journal"
            else
                for _, x in ipairs(safe(function() return FindAllOf("SleepingUI_C") end, nil) or {}) do if up(x) then w, name = x, "sleep screen" end end
            end
        end
    end
    if not w then return end
    local lib = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    local ok, e = pcall(function()
        if name == "pause menu" then lib:SetInputMode_UIOnlyEx(pc, w, 0, false) else lib:SetInputMode_GameAndUIEx(pc, w, 0, false, false) end
    end)
    pc.bShowMouseCursor = true
    log(("RS: a joiner's new body took the mouse from the host's %s, gave it back -> %s"):format(name, tostring(ok) .. (ok and "" or " " .. tostring(e):sub(1, 120))))
end
DN.keepTick = function()
    if not dnIsHost() then return end
    pcall(DN.menuMouse, dnLocalPC())
    local pc = dnLocalPC()
    local me = pc and safe(function() return pc.Pawn end, nil)
    if pc and (not dnValid(me) or safe(function() return me["PlayerDead?"] end, false) == true) then pcall(DN.deathMouse, pc) end
    if not dnCoop() or PJ.W.menu then return end
    if pc and (not dnValid(me) or safe(function() return me["PlayerDead?"] end, false) == true) then
        DN.keepN = (DN.keepN or 0) + 1
        DN.keepJoiners(DN.keepN % 60 == 1)   -- places 4 times a second, saves every 15 s
    else
        DN.keepN = nil
        for k, b in pairs(DN.back) do if os.clock() - b.t > 6 then DN.back[k] = nil end end
    end
end
-- joiner: tell the host who we are (repeat until the name sticks)
PJ.clientTick = function()
    PJ.t = PJ.t + 1
    PJ.W.hook()
    -- every second until the name sticks: the host can't load our things before it
    local pc = dnLocalPC()
    local me = pc and safe(function() return pc.Pawn end, nil)
    if not dnValid(me) then return end
    local want = PJ.myId()
    local ps = safe(function() return pc.PlayerState end, nil)
    local cur = dnValid(ps) and safe(function() return ps:GetPlayerName():ToString() end, "") or ""
    if cur ~= want then
        local ok = pcall(function() pc:ServerChangeName(want) end)
        if not PJ.named then PJ.named = true; log("PJ: told the host my id " .. want .. " -> " .. tostring(ok)) end
    end
end

-- Auto mode. Driving two game windows by hand (or by remote control) is slow
-- and flaky: the console ignores pasted text, the game grabs the mouse, and
-- every run is a dozen typed commands. So the bats pass a role on the command
-- line and the mod does the whole run sheet itself:
--
--   -sdmprole=host    ipdriver -> listen -> Continue -> wait for joiners ->
--                     spawn them -> netperf
--   -sdmprole=client  wait for host ready -> ipdriver -> connect -> input/UI ->
--                     drop the main menu -> scripted walk/sprint/turn with
--                     snaptrace running -> summary
--   -sdmpauto         actually do it (role alone just tags the log)
--   -sdmpquit         both quit when the client finishes, for back-to-back runs
--
-- The two processes hand off through files next to this script, since they
-- share the Mods folder. Everything is logged with an AUTO prefix.
-- ===========================================================================
do
    local A = { role = nil, auto = false, quit = false, step = "init", t = 0,
                worldAddr = nil, tries = 0, run = nil }

    local function alog(s) log("AUTO[" .. (A.role or "?") .. "] " .. s) end

    local function modDir()
        local src = debug.getinfo(1, "S").source or ""
        local dir = src:match("^@(.*)[/\\]Scripts[/\\]main%.lua$")
        return dir or "ue4ss/Mods/SDMPDiag"
    end
    local function fpath(n) return modDir() .. "/" .. n end
    local function fwrite(n, s)
        local f = io.open(fpath(n), "w"); if f then f:write(s); f:close(); return true end
        return false
    end
    local function fread(n)
        local f = io.open(fpath(n), "r"); if not f then return nil end
        local s = f:read("*a"); f:close(); return s
    end

    local function cmdline()
        local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
        local s = safe(function() return ksl:GetCommandLine():ToString() end, nil)
        if not s then s = safe(function() return tostring(ksl:GetCommandLine()) end, "") end
        return s or ""
    end

    local function console(cmd)
        local ksl = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
        local ok = pcall(function()
            ksl:ExecuteConsoleCommand(UEHelpers.GetWorld(), cmd, UEHelpers.GetPlayerController())
        end)
        alog("console '" .. cmd .. "' -> " .. tostring(ok))
    end

    local function myPawn()
        local pc = UEHelpers.GetPlayerController()
        local p = pc and safe(function() return pc.Pawn end, nil) or nil
        if p and p:IsValid() then return p, pc end
        return nil, pc
    end

    local function worldAddr()
        local w = UEHelpers.GetWorld()
        return w and safe(function() return w:GetAddress() end, nil) or nil
    end

    local function menu()
        local m = nil
        pcall(function()
            local all = FindAllOf("MenuWidget_C")
            if all then for _, w in ipairs(all) do if w:IsValid() then m = w end end end
        end)
        return m
    end

    -- If the menu class guess is wrong, say what widgets do exist so the next
    -- run can use the right name, and carry on after a timeout.
    -- First launch shows "PRESS ANY KEY" and the menu doesn't exist until a
    -- key goes in. Its OnKeyDown override just broadcasts EventKeyDown, so call
    -- it with empty geometry/key-event structs - the key itself is ignored.
    local function pressAnyKey()
        local w = nil
        pcall(function()
            for _, x in ipairs(FindAllOf("PressAnyKeyWidget_C") or {}) do
                if x:IsValid() and safe(function() return x:IsInViewport() end, true) then w = x end
            end
        end)
        if not w then return end
        -- The widget's own OnKeyDown needs a real FKey, which Lua can't build.
        -- What it feeds is the MainMenu level script's Event_KeyDown, which
        -- takes down the prompt and calls CreateMenu - call that directly.
        local lvl = nil
        pcall(function()
            for _, l in ipairs(FindAllOf("MainMenu_C") or {}) do if l:IsValid() then lvl = l end end
        end)
        if not lvl then alog("PressAnyKey: no MainMenu_C level script"); return end
        for _, fn in ipairs({ "Event_KeyDown", "CreateMenu" }) do
            local ok, err = pcall(function() lvl[fn](lvl) end)
            alog("PressAnyKey: MainMenu_C:" .. fn .. " -> " .. (ok and "called" or ("threw: " .. tostring(err))))
            if ok then return end
        end
    end

    local function menuOrTimeout()
        if menu() then return true end
        if (A.waitMenu or 0) % 3 == 1 then pressAnyKey() end
        A.waitMenu = (A.waitMenu or 0) + 1
        if A.waitMenu == 15 then
            local seen = {}
            pcall(function()
                for _, w in ipairs(FindAllOf("UserWidget") or {}) do
                    if w:IsValid() then seen[className(w)] = true end
                end
            end)
            local list = {}
            for k in pairs(seen) do list[#list+1] = k end
            table.sort(list)
            alog("no MenuWidget_C after 15s. live widgets: " .. table.concat(list, ", "))
            A.dumpUI()
        end
        return A.waitMenu >= 20
    end

    -- Discovery: where the menu buttons live and what they can be told to do.
    A.dumpUI = function()
        local function fnames(obj)
            local out = {}
            pcall(function()
                obj:GetClass():ForEachFunction(function(fn)
                    out[#out+1] = safe(function() return fn:GetFName():ToString() end, "?")
                end)
            end)
            return table.concat(out, ", ")
        end
        pcall(function()
            for _, l in ipairs(FindAllOf("LevelScriptActor") or {}) do
                if l:IsValid() then alog("UI LevelScript " .. className(l) .. " functions: " .. fnames(l)) end
            end
        end)
        pcall(function()
            for _, x in ipairs(FindAllOf("PressAnyKeyWidget_C") or {}) do
                local props = {}
                x:GetClass():ForEachProperty(function(pr)
                    props[#props+1] = safe(function() return pr:GetFName():ToString() end, "?")
                end)
                alog("UI PressAnyKeyWidget props: " .. table.concat(props, ", "))
                break
            end
        end)
        pcall(function()
            local gi = UEHelpers.GetGameInstance()
            alog("UI GameInstance " .. className(gi) .. " functions: " .. fnames(gi))
        end)
        local shown = {}
        for _, cls in ipairs({ "ButtonWidget_C", "PressAnyKeyWidget_C", "CommandButton_C", "SaveMenu_C" }) do
            pcall(function()
                for _, w in ipairs(FindAllOf(cls) or {}) do
                    if w:IsValid() then
                        alog("UI " .. safe(function() return w:GetFullName() end, "?"))
                        if not shown[cls] then shown[cls] = true; alog("UI " .. cls .. " functions: " .. fnames(w)) end
                    end
                end
            end)
        end
    end

    -- Find the Continue button's handler on the menu and call it - the same
    -- thing a click does. Names aren't known yet, so log everything the first
    -- time and try anything with "continue" in it.
    local function pressContinue()
        local m = menu()
        if not m then alog("no MenuWidget_C to press Continue on"); return false end
        local names, cands = {}, {}
        pcall(function()
            m:GetClass():ForEachFunction(function(fn)
                local n = safe(function() return fn:GetFName():ToString() end, "")
                names[#names+1] = n
                -- click handlers only; hovering Continue does nothing useful
                if n:lower():find("continue") and not n:find("Hover") then cands[#cands+1] = n end
            end)
        end)
        if A.tries == 0 then alog("MenuWidget functions: " .. table.concat(names, ", ")) end
        A.tries = A.tries + 1
        -- MenuWidget has two: the Continue button and a ContinueGame button
        -- (probably on a confirm/save panel). Alternate between them across
        -- retries so whichever one actually loads gets its turn.
        table.sort(cands)
        if #cands == 0 then alog("no Continue click handler on the menu"); return false end
        local pick = cands[((A.tries - 1) % #cands) + 1]
        for _, n in ipairs({ pick }) do
            local ok, err = pcall(function() m[n](m) end)
            alog("Continue via " .. n .. " -> " .. (ok and "called" or ("threw: " .. tostring(err))))
            if ok then return true end
        end
        alog("no callable Continue handler found")
        return false
    end

    -- One line per pawn: where it is and what its movement component thinks
    -- the speed limits are. Run on both sides during a phase, the host's copy
    -- and the client's own pawn can be compared second by second.
    A.mon = function(tag, p)
        if true then return end -- off: keep test runs light
        pcall(function()
            local cmc = p.CharacterMovement
            local l = p:K2_GetActorLocation()
            local v = cmc.Velocity
            alog(("MON %s pos=%.0f,%.0f vel=%.0f maxWalk=%.0f maxAccel=%.0f mode=%s"):format(
                tag, l.X, l.Y, math.sqrt(v.X*v.X + v.Y*v.Y),
                safe(function() return cmc.MaxWalkSpeed end, -1),
                safe(function() return cmc.MaxAcceleration end, -1),
                tostring(safe(function() return cmc.MovementMode end, "?"))))
        end)
    end

    -- Host-side twin of snaptrace: per frame, where is the SERVER's copy of
    -- the client? If the server copy is smooth while the client snaps, the
    -- client is mis-replaying its own moves. If the server copy itself
    -- jumps, the server is applying the client's moves unevenly.
    A.ht = { on = false, rows = {}, hooked = false }
    A.hostTrace = function()
        if not A.ht.hooked then
            A.ht.hooked = true
            pcall(function()
                RegisterHook(BPC .. "ReceiveTick", function(ctx)
                    if not A.ht.on then return end
                    pcall(function()
                        local p = ctx:get()
                        if p:IsLocallyControlled() ~= false then return end
                        local l = p:K2_GetActorLocation()
                        local rows = A.ht.rows
                        rows[#rows+1] = { X = l.X, Y = l.Y }
                        if #rows >= 720 then
                            A.ht.on = false
                            local steps, snaps, back, zero = {}, 0, 0, 0
                            for i = 2, #rows do
                                steps[i] = math.sqrt((rows[i].X-rows[i-1].X)^2 + (rows[i].Y-rows[i-1].Y)^2)
                                if steps[i] < 0.01 then zero = zero + 1 end
                            end
                            local lines = {}
                            for i = 3, #rows - 1 do
                                local nb = (steps[i-1] + steps[i+1]) / 2
                                if steps[i] > 2 * nb and steps[i] - nb > 2 then
                                    snaps = snaps + 1
                                    local px, py = rows[i-1].X - rows[i-2].X, rows[i-1].Y - rows[i-2].Y
                                    local pl = math.sqrt(px*px + py*py)
                                    local fwd = pl > 0.001 and ((rows[i].X-rows[i-1].X)*px + (rows[i].Y-rows[i-1].Y)*py) / pl or 0
                                    if fwd < 0 then back = back + 1 end
                                    if #lines < 25 then lines[#lines+1] = ("f%d %.1f(%+.1f)"):format(i, steps[i], fwd) end
                                end
                            end
                            alog(("HT: server copy over %d frames: %d snaps (%d backward), %d frames with no movement"):format(
                                #rows, snaps, back, zero))
                            if #lines > 0 then alog("HT: " .. table.concat(lines, "  ")) end
                        end
                    end)
                end)
            end)
        end
        A.ht.rows, A.ht.on = {}, true
        alog("HT: tracing server copy of the client for 720 frames")
    end

    -- Server-side ack/adjustment throttles on the remote players' movement
    -- components. Logs the values either way.
    A.acks = function(fast)
        for _, c in ipairs(listControllers()) do
            local rp = safe(function() return c.Pawn end, nil)
            if rp and safe(function() return rp:IsValid() end, false)
               and safe(function() return c:IsLocalController() end, true) == false then
                pcall(function()
                    local cmc = rp.CharacterMovement
                    local function g(n) return tostring(safe(function() return cmc[n] end, "?")) end
                    alog(("acks before: AckGoodMoves=%s Adjustments=%s LargeCorr=%s LargeDist=%s MaxSmooth=%s"):format(
                        g("NetworkMinTimeBetweenClientAckGoodMoves"), g("NetworkMinTimeBetweenClientAdjustments"),
                        g("NetworkMinTimeBetweenClientAdjustmentsLargeCorrection"), g("NetworkLargeClientCorrectionDistance"),
                        g("NetworkMaxSmoothUpdateDistance")))
                    if fast then
                        cmc.NetworkMinTimeBetweenClientAckGoodMoves = 0.0
                        cmc.NetworkMinTimeBetweenClientAdjustments = 0.0
                        cmc.NetworkMinTimeBetweenClientAdjustmentsLargeCorrection = 0.0
                    else
                        cmc.NetworkMinTimeBetweenClientAckGoodMoves = 0.1
                        cmc.NetworkMinTimeBetweenClientAdjustments = 0.1
                        cmc.NetworkMinTimeBetweenClientAdjustmentsLargeCorrection = 0.05
                    end
                    alog(("acks after (%s): AckGoodMoves=%s Adjustments=%s"):format(
                        fast and "fast" or "default",
                        g("NetworkMinTimeBetweenClientAckGoodMoves"), g("NetworkMinTimeBetweenClientAdjustments")))
                end)
            end
        end
    end

    -- Full movement-component config, plus tick settings, for one pawn. The
    -- stall correlation came back flat (no Blueprint function lines up with
    -- the stalls), so compare configuration instead: the host's own pawn is
    -- smooth, the client's own pawn isn't, same class.
    A.dumpMove = function(tag, p)
        pcall(function()
            local cmc = p.CharacterMovement
            local vals = {}
            cmc:GetClass():ForEachProperty(function(pr)
                local n = safe(function() return pr:GetFName():ToString() end, nil)
                if not n then return end
                local v = safe(function() return cmc[n] end, nil)
                local tv = type(v)
                if tv == "number" or tv == "boolean" then
                    if tv == "number" and v ~= math.floor(v) then v = ("%.4g"):format(v) end
                    vals[#vals+1] = n .. "=" .. tostring(v)
                end
            end)
            table.sort(vals)
            for i = 1, #vals, 25 do
                alog(("CFG %s cmc: %s"):format(tag, table.concat(vals, " ", i, math.min(i + 24, #vals))))
            end
            local function tk(o, f)
                return safe(function() local t = o[f]; return ("interval=%s group=%s enabled=%s"):format(
                    tostring(safe(function() return t.TickInterval end, "?")),
                    tostring(safe(function() return t.TickGroup end, "?")),
                    tostring(safe(function() return t.bCanEverTick end, "?"))) end, "?")
            end
            alog(("CFG %s ticks: actor[%s] cmc[%s] mesh[%s] meshAnimTick=%s role=%s"):format(tag,
                tk(p, "PrimaryActorTick"), tk(cmc, "PrimaryComponentTick"), tk(p.Mesh, "PrimaryComponentTick"),
                tostring(safe(function() return p.Mesh.VisibilityBasedAnimTickOption end, "?")),
                ROLE[safe(function() return p.Role end, -1)] or "?"))
        end)
    end

    -- Host-side send rate. MaxNetTickRate caps how often the net driver
    -- ticks (sends) independently of the frame rate.
    A.hostNet = function(mode)
        local w = UEHelpers.GetWorld()
        local nd = w and safe(function() return w.NetDriver end, nil) or nil
        local before = nd and safe(function() return nd.MaxNetTickRate end, "?") or "?"
        if mode == "net60" then
            pcall(function() nd.MaxNetTickRate = 60 end)
            console("t.MaxFPS 0")
        elseif mode == "fps60" or mode == "fps120" then
            if A.origNetTick then pcall(function() nd.MaxNetTickRate = A.origNetTick end) end
            console(mode == "fps60" and "t.MaxFPS 60" or "t.MaxFPS 120")
        else
            if A.origNetTick then pcall(function() nd.MaxNetTickRate = A.origNetTick end) end
            console("t.MaxFPS 0")
        end
        if A.origNetTick == nil and type(before) == "number" then A.origNetTick = before end
        alog(("host net mode %s: MaxNetTickRate %s -> %s"):format(tostring(mode), tostring(before),
            tostring(nd and safe(function() return nd.MaxNetTickRate end, "?") or "?")))
    end

    -- Zombie test (test.bat zombie). Open problem #2: zombies chase the client
    -- but never hurt it. BP_MasterZombie calls GetPlayerCharacter (= player
    -- index 0 = the host) somewhere, which is the classic single-player
    -- assumption. Put the client next to a zombie, leave it damageable, and
    -- record the whole attack path on the host: the zombie's attack/trace/
    -- damage functions, every ApplyDamage and who it hit, and the damage
    -- functions on both players.
    -- What does a zombie look like at the moment it tries to attack the client?
    -- Every number/bool/object variable on BP_MasterZombie_C and its AI
    -- controller, plus how far it is from each player. First call per zombie
    -- (up to 3 zombies), then the first zombie again a few seconds later.
    A.zProbe = function(zb, args, who)
        local z = A.ztest
        if not (z and zb and safe(function() return zb:IsValid() end, false)) then return end
        z.probed = z.probed or {}
        local key = safe(function() return zb:GetAddress() end, 0)
        local pr = z.probed[key]
        if pr then
            if pr.again or z.t < pr.t + 4 or key ~= z.firstZ then return end
            pr.again = true
        else
            z.np = (z.np or 0) + 1
            if z.np > 3 then return end
            z.probed[key] = { t = z.t }
            z.firstZ = z.firstZ or key
        end
        local tag = ("ZP %s#%d%s"):format(className(zb), z.np, pr and " (+4s)" or "")
        local zl = safe(function() return zb:K2_GetActorLocation() end, nil)
        local function dist(a)
            local l = safe(function() return a:K2_GetActorLocation() end, nil)
            if not (l and zl) then return "?" end
            return ("%.0f"):format(math.sqrt((l.X - zl.X)^2 + (l.Y - zl.Y)^2 + (l.Z - zl.Z)^2))
        end
        alog(("%s dist client=%s host=%s args=%d"):format(tag, dist(z.p), dist(myPawn()), #args))
        for i, a in ipairs(args) do
            local v = safe(function() return a:get() end, nil)
            alog(("%s   arg%d = %s"):format(tag, i, type(v) == "userdata" and who(v) or tostring(v)))
        end
        local function dump(obj, cls, label)
            if not (obj and cls) then return end
            local vals = {}
            pcall(function()
                cls:ForEachProperty(function(prop)
                    local pn = safe(function() return prop:GetFName():ToString() end, nil)
                    if not pn or pn:find("^Uber") or pn:find("^K2Node") or pn:find("^CallFunc") or pn:find("^Temp_") then return end
                    local v = safe(function() return obj[pn] end, nil)
                    local tv = type(v)
                    if tv == "number" then
                        if v ~= math.floor(v) then v = ("%.4g"):format(v) end
                        vals[#vals+1] = pn .. "=" .. tostring(v)
                    elseif tv == "boolean" then
                        vals[#vals+1] = pn .. "=" .. tostring(v)
                    elseif tv == "userdata" then
                        local inner = safe(function() return v:get() end, nil)
                        if type(inner) == "number" or type(inner) == "boolean" then
                            vals[#vals+1] = pn .. "=" .. tostring(inner)
                        elseif safe(function() return v:IsValid() ~= nil end, false) then
                            vals[#vals+1] = pn .. "=" .. who(v)
                        end
                    end
                end)
            end)
            table.sort(vals)
            for i = 1, #vals, 12 do
                alog(("%s %s: %s"):format(tag, label, table.concat(vals, "  ", i, math.min(i + 11, #vals))))
            end
        end
        dump(zb, StaticFindObject("/Game/AI/Zombies/BP_MasterZombie.BP_MasterZombie_C"), "zombie")
        local ctl = safe(function() return zb.Controller end, nil)
        if ctl and safe(function() return ctl:IsValid() end, false) then
            alog(("%s controller=%s"):format(tag, className(ctl)))
            dump(ctl, safe(function() return ctl:GetClass() end, nil), "ai")
        end
    end

    A.zTick = function()
        local z = A.ztest
        z.t = z.t + 1
        local cp = z.p
        if not (cp and safe(function() return cp:IsValid() end, false)) then return end
        local hp = myPawn()
        local function who(a)
            if not a then return "nil" end
            if type(a) ~= "userdata" or not safe(function() return a:IsValid() end, false) then return "null" end
            local ad = safe(function() return a:GetAddress() end, nil)
            if ad and ad == safe(function() return cp:GetAddress() end, -1) then return "CLIENT" end
            if ad and hp and ad == safe(function() return hp:GetAddress() end, -2) then return "HOST" end
            return className(a)
        end
        if z.t == 1 then
            z.count, z.shown = {}, {}
            local function mark(name, detail)
                z.count[name] = (z.count[name] or 0) + 1
                if (z.shown[name] or 0) < 6 then
                    z.shown[name] = (z.shown[name] or 0) + 1
                    alog("ZT " .. name .. (detail and (" " .. detail) or ""))
                end
            end
            local zp = "/Game/AI/Zombies/BP_MasterZombie.BP_MasterZombie_C"
            local zc = StaticFindObject(zp)
            local n = 0
            if zc and zc:IsValid() then
                zc:ForEachFunction(function(fn)
                    local fname = safe(function() return fn:GetFName():ToString() end, "")
                    if fname:find("Attack") or fname:find("Damage") or fname:find("Trace") or fname:find("Hit")
                       or fname:find("Target") or fname:find("Distance") or fname:find("Range")
                       or fname:find("Montage") or fname:find("Can") or fname:find("Player") then
                        if not fname:find("Delegate") and not fname:find("Ubergraph") then
                            if pcall(function()
                                RegisterHook(zp .. ":" .. fname, function(ctx, ...)
                                    mark("zombie:" .. fname)
                                    if fname == "AttackPlayer" then
                                        local zb = safe(function() return ctx:get() end, nil)
                                        A.zProbe(zb, { ... }, who)
                                    end
                                end)
                            end) then n = n + 1 end
                        end
                    end
                end)
            end
            pcall(function()
                RegisterHook("/Script/Engine.GameplayStatics:ApplyDamage", function(ctx, damaged, dmg, inst, causer)
                    local d = safe(function() return damaged:get() end, nil)
                    local c = safe(function() return causer:get() end, nil)
                    mark("ApplyDamage->" .. who(d), ("dmg=%s causer=%s"):format(
                        tostring(safe(function() return dmg:get() end, "?")), who(c)))
                end)
                n = n + 1
            end)
            local pcCls = StaticFindObject(PC_PATH)
            if pcCls and pcCls:IsValid() then
                pcCls:ForEachFunction(function(fn)
                    local fname = safe(function() return fn:GetFName():ToString() end, "")
                    if (fname:find("Damage") or fname:find("Health") or fname:find("Hurt") or fname:find("Died"))
                       and not fname:find("Delegate") and not fname:find("Ubergraph") then
                        if pcall(function()
                            RegisterHook(BPC .. fname, function(ctx) mark("player:" .. fname .. "@" .. who(safe(function() return ctx:get() end, nil))) end)
                        end) then n = n + 1 end
                    end
                end)
            end
            alog("ZT: hooked " .. n .. " functions; client is damageable")
        end
        -- every 8s: put the client 150 units from the nearest zombie to the host
        if z.t % 8 == 2 and z.t < 40 then
            local best, bd = nil, 1e18
            local hl = safe(function() return hp:K2_GetActorLocation() end, nil)
            pcall(function()
                for _, a in ipairs(FindAllOf("Character") or {}) do
                    if a:IsValid() and className(a):find("Zombie") and hl then
                        local l = a:K2_GetActorLocation()
                        local d = (l.X - hl.X)^2 + (l.Y - hl.Y)^2
                        if d < bd then best, bd = a, d end
                    end
                end
            end)
            if best then
                local l = best:K2_GetActorLocation()
                local ok = safe(function() return cp:K2_TeleportTo({ X = l.X + 150, Y = l.Y, Z = l.Z + 30 }, cp:K2_GetActorRotation()) end, false)
                alog(("ZT: client -> next to %s (%.0f from host) teleport=%s"):format(className(best), math.sqrt(bd), tostring(ok)))
            else
                alog("ZT: no zombie found near the host")
            end
        end
        if z.t == 45 then
            local parts = {}
            for k, v in pairs(z.count or {}) do parts[#parts+1] = k .. "=" .. v end
            table.sort(parts)
            alog("ZT RESULT: " .. (#parts > 0 and table.concat(parts, "  ") or "nothing fired"))
            fwrite("sdmp_done.txt", "1")
        end
    end

    -- Downed test: zombies put the client down, the host crouches next to it
    -- to revive; then down again and left to bleed out (shortened to 20s),
    -- checking the host keeps its own character afterwards.
    -- Door test: host and joiner stand at the nearest local-only door. Host
    -- toggles it (joiner should see it move), then the joiner toggles it
    -- (host should get the forward and follow).
    A.doorTick = function()
        local z = A.ztest
        z.t = z.t + 1
        local hp, cp = myPawn(), z.p
        if z.t == 3 then
            local counts = {}
            for _, a in ipairs(DR.all()) do local cn = className(a); counts[cn] = (counts[cn] or 0) + 1 end
            local parts = {}
            for k, v in pairs(counts) do parts[#parts + 1] = k .. "=" .. v end
            alog("DOOR census: " .. (#parts > 0 and table.concat(parts, " ") or "none loaded"))
            local hl = safe(function() return hp:K2_GetActorLocation() end, nil)
            z.door, z.dd = DR.nearest(hl, true, "BP_LockedDoor_C")
            if not z.door then alog("DOOR: FAIL no door found"); z.res = "nodoor"; z.t = 1000; return end
            alog(("DOOR: target %s %.0f away, open=%s pose: %s"):format(className(z.door), z.dd, tostring(DR.isOpen(z.door)), DR.pose(z.door)))
        elseif z.t == 5 then
            local dl = safe(function() return z.door:K2_GetActorLocation() end, nil)
            local fwd = safe(function() return z.door:GetActorForwardVector() end, { X = 1, Y = 0, Z = 0 })
            if dl then
                local dest = { X = dl.X + fwd.X * 250, Y = dl.Y + fwd.Y * 250, Z = dl.Z + 100 }
                pcall(function() hp:K2_TeleportTo(dest, hp:K2_GetActorRotation()) end)
                pcall(function() cp:K2_TeleportTo({ X = dest.X + 80, Y = dest.Y + 80, Z = dest.Z }, cp:K2_GetActorRotation()) end)
                alog("DOOR: host + joiner moved to the door")
            end
        elseif z.t == 10 then
            DR.makeRep(z.door)
        elseif z.t == 14 then
            z.before = DR.pose(z.door)
            local ok = DR.toggle(z.door, hp)
            alog(("DOOR: host toggles it -> %s"):format(tostring(ok)))
        elseif z.t == 18 then
            alog(("DOOR: host after its toggle open=%s pose: %s"):format(tostring(DR.isOpen(z.door)), DR.pose(z.door)))
            fwrite("sdmp_phase.txt", "door1")
        elseif z.t == 30 then
            alog(("DOOR: host after joiner's toggle open=%s pose: %s (forwards received=%d)"):format(tostring(DR.isOpen(z.door)), DR.pose(z.door), DR.rx))
            z.res = DR.rx > 0 and "forward-ok" or "no-forward"
        elseif z.t == 34 then
            alog("DOOR RESULT: " .. tostring(z.res))
            fwrite("sdmp_done.txt", "1")
        end
    end
    -- Bunker doors + zombie sizes: both at a bunker, the joiner uses scanners
    -- that need no keycard, and must see the doors open on their own screen
    -- (the garage doors' scanner is linked to nothing in 0.8.0c, and the small
    -- entrance's scanners do nothing for a host on their own either, so the
    -- host opens those two directly)
    A.BK = { { "BP_DoubleBunkerDoor_C", -133900, 35300, 640 }, { "BP_BunkerGarageDoors_C", -129950, 39300, -200, host = true },
             { "BP_LargeBunkerEntrance_C", -56450, 216040, 1100 }, { "BP_LargeBunkerEntrance_Small_C", -55380, 214940, 120, host = true } }
    A.bkDoor = function(cn, l)
        local best, bd
        for _, d in ipairs(safe(function() return FindAllOf(cn) end, nil) or {}) do
            local q = dnValid(d) and safe(function() return d:K2_GetActorLocation() end, nil)
            local e = q and (q.X - l[2])^2 + (q.Y - l[3])^2
            if e and (not bd or e < bd) then best, bd = d, e end
        end
        return best
    end
    A.bkTick = function()
        local z = A.ztest
        z.t = z.t + 1
        local step = math.floor((z.t - 4) / 18) + 1
        local at, l = (z.t - 4) % 18, A.BK[step]
        if z.t < 4 then return end
        if l then
            if at == 0 then
                for i, p in ipairs({ myPawn(), z.p }) do
                    pcall(function() p.bCanBeDamaged = false end)
                    pcall(function() p:K2_TeleportTo({ X = l[2] + i * 60, Y = l[3], Z = l[4] }, { Pitch = 0, Yaw = 0, Roll = 0 }) end)
                end
            elseif at == 8 then fwrite("sdmp_phase.txt", "bunker" .. step)
            elseif at == 10 and l.host then
                local d = A.bkDoor(l[1], l)
                alog("BK: host opens " .. l[1] .. " -> " .. tostring(pcall(function() d:CallInteractOnObject() end)))
            elseif at == 16 then
                local d = A.bkDoor(l[1], l)
                alog(("BK: host has %s open=%s pose: %s"):format(l[1], tostring(d and DR.isOpen(d)), d and DR.pose(d) or "none"))
            end
        elseif step == #A.BK + 1 and at == 0 then
            local out = {}
            for _, zb in ipairs(CS_allZombies()) do pcall(function()
                local q, s2 = zb:K2_GetActorLocation(), zb.Mesh.RelativeScale3D
                out[#out + 1] = ("%.0f %.0f %.3f %.3f"):format(q.X, q.Y, s2.X, s2.Z)
            end) end
            fwrite("sdmp_zsize.txt", table.concat(out, "\n"))
            fwrite("sdmp_phase.txt", "bunkerz")
        elseif step == #A.BK + 1 and at == 12 then
            alog("BK done"); fwrite("sdmp_done.txt", "1")
        end
    end
    A.bkClient = function()
        local ph = fread("sdmp_phase.txt") or ""
        if ph == "" or ph == A.bkPh then return end
        A.bkPh = ph
        local step = tonumber(ph:match("^bunker(%d)$"))
        local l = step and A.BK[step]
        if l then
            local me, d = myPawn(), A.bkDoor(l[1], l)
            if not d then alog("BK RESULT(client) no " .. l[1] .. " here -> FAIL"); return end
            local before, used = DR.pose(d), "none"
            for _, s2 in ipairs(not l.host and safe(function() return FindAllOf("BP_BunkerScanner_C") end, nil) or {}) do
                local mine = false
                pcall(function() s2.ListeningActor:ForEach(function(_, e)   -- some links are empty
                    local a = e:get()
                    if dnValid(a) and a:GetAddress() == d:GetAddress() then mine = true end
                end) end)
                if used == "none" and mine and s2["KeycardRequired?"] == false then
                    local ok = pcall(function() s2:OnExecuteInteract(me, { TagName = FName("Jig.InteractOptions.Option1") }) end)
                    used = s2:GetFName():ToString() .. " " .. tostring(ok)
                end
            end
            gameDelay(6000, function()
                local now = DR.pose(d)
                alog(("BK RESULT(client) %s: scanner %s, my door %s -> %s -> %s"):format(l[1], used, before, now, now ~= before and "PASS" or "FAIL"))
            end)
        elseif ph == "bunkerz" then
            local seen, same = 0, 0
            for hx, hy, w, h in (fread("sdmp_zsize.txt") or ""):gmatch("(%S+) (%S+) (%S+) (%S+)") do
                local best, bd = nil, 60 * 60   -- nearest one only: zombies crowd together
                for _, zb in ipairs(CS_allZombies()) do pcall(function()
                    local q = zb:K2_GetActorLocation()
                    local e = (q.X - hx)^2 + (q.Y - hy)^2
                    if e < bd and hx ~= "0" then best, bd = zb, e end
                end) end
                if best then pcall(function()
                    local s2 = best.Mesh.RelativeScale3D
                    seen = seen + 1
                    if math.abs(s2.X - w) < 0.012 and math.abs(s2.Z - h) < 0.012 then same = same + 1 end
                end) end
            end
            alog(("BK RESULT(client) zombies the host's size: %d of %d -> %s"):format(same, seen, seen >= 3 and same >= seen * 0.9 and "PASS" or "FAIL"))
        end
    end
    A.doorClient = function()
        local ph = fread("sdmp_phase.txt") or ""
        if ph:find("door1") and not A.dc1 then
            A.dc1 = true
            local me = myPawn()
            local d = DR.nearest(safe(function() return me:K2_GetActorLocation() end, nil), true, "BP_LockedDoor_C")
            if not d then alog("DOOR(client): no door near me"); return end
            alog(("DOOR(client): sees %s open=%s pose: %s role=%s"):format(className(d), tostring(DR.isOpen(d)), DR.pose(d),
                tostring(safe(function() return d:GetLocalRole() end, "?"))))
            gameDelay(3000, function()
                local ok = pcall(function() d:Event_Door() end)   -- as if the joiner pressed E
                if not ok then ok = pcall(function() d:Event_Door(me) end) end
                alog("DOOR(client): toggled it locally -> " .. tostring(ok))
                gameDelay(6000, function()
                    alog(("DOOR(client): 6s after own toggle open=%s pose: %s"):format(tostring(DR.isOpen(d)), DR.pose(d)))
                end)
            end)
        end
    end
    -- Joiner-save probe: what the inventory looks like and what the Jig
    -- save/load/add functions want.
    A.persistTick = function()
        local z = A.ztest
        z.t = z.t + 1
        PJ.enabled = true
        local cp = z.p
        if z.t == 6 then
            local J = "/Game/JigSInventory/Jigsaw/Components/BP_JigComponent.BP_JigComponent_C:"
            for _, f in ipairs({ "AddNewItemSomewhere", "JigTryAddItemSomewhere", "GetContainerItems", "Save One Jig ContainerByIndex",
                                 "ReplaceLoadJigComponentByIndex", "SERVER_RequestLoadReplaceOneContainerByIndex",
                                 "SERVER_RequestSaveOneJigContainerByIndex", "SaveMultipleJigContainersByIndexes", "GetTotalCountOfItem" }) do
                alog("PJ sig " .. f .. ": " .. PR.sig(J .. f))
            end
            local jig = safe(function() return cp.BP_JigMultiplayer end, nil)
            local hp = myPawn()
            local hjig = safe(function() return hp.BP_JigMultiplayer end, nil)
            alog("PJ MainJigContainers struct: " .. PR.structOf(jig, "MainJigContainers"))
            local mc = safe(function() return jig.MainJigContainers end, nil)
            local hmc = safe(function() return hjig.MainJigContainers end, nil)
            alog(("PJ joiner containers=%s host containers=%s"):format(tostring(mc and #mc), tostring(hmc and #hmc)))
            local ps = safe(function() return cp.PlayerState end, nil)
            alog("PJ joiner PlayerName=" .. tostring(safe(function() return ps:GetPlayerName():ToString() end, "?")))
            -- one level down: the item struct inside a container
            pcall(function()
                local c1 = hmc[1]
                local names = {}
                for _, k in ipairs({ "ContainerItems_16_16E3D87B4C0AC5D6C9C861B96B5ABA8B", "ReplicationUID_23_EB27D09649B6E02591DCA98708B06332" }) do
                    local v = safe(function() return c1[k] end, nil)
                    names[#names + 1] = k:sub(1, 20) .. "=" .. (type(v) == "userdata" and (safe(function() return tostring(#v) end, "obj")) or tostring(v))
                end
                alog("PJ host container[1]: " .. table.concat(names, " "))
            end)
        elseif z.t >= 8 and z.t < 40 and not z.id then
            z.id = PJ.idOf(cp)
            if not z.id then return end
            -- the host's inventory is the test cargo: save it to a slot and
            -- point the joiner's save at it, then give the joiner a fresh body
            local hp = myPawn()
            z.hostItems = PJ.itemCount(hp)
            local live = PJ.live()
            alog(("PJ: live save object=%s, its containers=%s"):format(tostring(live ~= nil), tostring(live and pjLen(safe(function() return live.MainJigContainers end, nil)))))
            local ok, why = PJ.saveSlot(hp, "SDMP_testhost")
            alog(("PJ: saved the host's %d items to SDMP_testhost -> %s %s"):format(z.hostItems, tostring(ok), why))
            PJ.writeMeta(z.id, { slot = "SDMP_testhost", items = z.hostItems, saved = os.time() })
            z.savedAt = z.t
            if not ok then alog("PJ RESULT: FAIL couldn't save"); z.t = 200 end
        elseif z.savedAt and z.t == z.savedAt + 2 then
            PJ.testReconnect = true
            -- the way a joiner really dies: a bare hit skips the code that gives the
            -- host their body back, and the joiner then waited for a "dead" host
            pcall(function() cp.bCanBeDamaged = true end)
            pcall(DN.bleedOut, cp:GetAddress(), { p = cp })
            alog("PJ: joiner killed to get a fresh body")
        elseif z.savedAt and z.t > z.savedAt + 3 and z.t < 90 and not z.done then
            for _, p in ipairs(FindAllOf("BP_PlayerCharacter_C") or {}) do
                if dnValid(p) and p:GetAddress() ~= cp:GetAddress() and not safe(function() return p:IsLocallyControlled() end, true)
                   and dnValid(safe(function() return p.Controller end, nil)) then
                    local st = PJ.st[z.id] or {}
                    if st.ready and st.pawn == p:GetAddress() then
                        z.np = p
                        z.n1 = PJ.itemCount(p)
                        alog(("PJ: fresh body has %d items after load (host had %d)"):format(z.n1, z.hostItems))
                        z.done = true; z.endAt = z.t + 12
                    end
                end
            end
        elseif not z.finished and ((z.done and z.t >= z.endAt) or z.t >= 90) then
            z.finished = true   -- once: in "stay" mode the tick keeps running after this
            if not z.done then alog("PJ RESULT: FAIL no reload within 90s" .. (z.id and "" or " (no id from joiner)"))
            else
                local n2 = PJ.itemCount(z.np)
                alog(("PJ RESULT: host had %d, joiner got %d, 12s later %d -> %s"):format(z.hostItems, z.n1, n2,
                    (z.n1 >= z.hostItems - 1 and n2 == z.n1) and "PASS" or "FAIL"))
                pcall(CS.dumpSlots, "after load")
            end
            alog("PJ done")
            PJ.testReconnect = false
            -- the joiner now carries copies of the host's items (same item ids),
            -- which later tests must not inherit: stop saving it and forget its save
            PJ.enabled = false
            if z.id then PJ.writeMeta(z.id, { items = 0 }) end   -- 0 items = start over
            fwrite("sdmp_done.txt", "1")
            z.t = 1000
        end
    end
    -- Well test: does a joiner drinking from a well (the game's own Jig
    -- interact, which asks the server) actually quench the joiner's thirst?
    A.wellTick = function()
        local z = A.ztest
        z.t = z.t + 1
        local hp, cp = myPawn(), z.p
        -- their saved thirst is loaded over what they drank (it failed on that, and
        -- passed on it too, with a save that had more): drink after the load
        if z.t == 8 and (z.hold or 0) < 40 and not (PJ.loaded or {})[cp:GetAddress()] then z.hold = (z.hold or 0) + 1; z.t = 7; return end
        if z.t == 4 then
            local best, bd = nil, 1e18
            local hl = safe(function() return hp:K2_GetActorLocation() end, nil)
            for _, w in ipairs(safe(function() return FindAllOf("BP_WaterWell_C") end, nil) or {}) do
                local l = dnValid(w) and safe(function() return w:K2_GetActorLocation() end, nil)
                if l and hl then
                    local d = (l.X - hl.X)^2 + (l.Y - hl.Y)^2
                    if d < bd then best, bd = w, d end
                end
            end
            if not best then alog("WELL RESULT: no well loaded"); z.t = 1000; fwrite("sdmp_done.txt", "1"); return end
            z.well = best
            local l = best:K2_GetActorLocation()
            pcall(function() hp:K2_TeleportTo({ X = l.X + 200, Y = l.Y, Z = l.Z + 100 }, hp:K2_GetActorRotation()) end)
            pcall(function() cp:K2_TeleportTo({ X = l.X + 120, Y = l.Y + 60, Z = l.Z + 100 }, cp:K2_GetActorRotation()) end)
            pcall(function() best.CurrentWater = best.MaxWater end)
            alog(("WELL: %.0f away, water %s/%s - both moved there"):format(math.sqrt(bd), tostring(safe(function() return best.CurrentWater end, "?")), tostring(safe(function() return best.MaxWater end, "?"))))
        elseif z.t == 8 then
            pcall(function() cp["Hunger&ThirstComponent"].CurrentThirst = 40.0 end)
            z.before = safe(function() return cp["Hunger&ThirstComponent"].CurrentThirst end, -1)
            alog("WELL: joiner thirst set to " .. tostring(z.before) .. " - joiner drinks next")
            fwrite("sdmp_phase.txt", "well1")
        elseif z.t >= 20 and z.t <= 60 then
            -- a slow PC gets the joiner in late: look each second, give up at 60
            local after = safe(function() return cp["Hunger&ThirstComponent"].CurrentThirst end, -1)
            if not (type(after) == "number" and after > (z.before or 0) + 5) and z.t < 60 then return end
            z.t = 1000
            alog(("WELL RESULT: joiner thirst %s -> %s (server) -> %s"):format(tostring(z.before), tostring(after),
                (type(after) == "number" and after > (z.before or 0) + 5) and "PASS" or "FAIL"))
            fwrite("sdmp_done.txt", "1")
        end
    end
    -- Clothing test: the joiner picks up a jacket (worn straight away). PASS =
    -- the host sees it on the joiner AND the joiner still sees it on itself a
    -- few seconds later (its own equip code used to empty the slot again).
    A.CL_ITEM = "/Game/Inventory/Items/Pickups/Equipment/Clothing/Torso/BP_BlackMilitaryJacketPickup.BP_BlackMilitaryJacketPickup_C"
    -- true once the joiner's save (or starting clothes) is on this body. Tests
    -- that change the joiner's things must wait for it: a load landing after
    -- them replaced what they did. (Before the joiner has sent its id there is
    -- nothing to go on, so that counts as not yet.)
    A.settled = function(cp, pid)
        if not PJ.enabled then return true end
        local st = pid and PJ.st[pid]
        return st and st.ready and st.pawn == safe(function() return cp:GetAddress() end, 0)
            and not st.loadAt and not st.readyAt and not st.kitAt or false
    end
    -- the item (data asset name) in one of a player's main slots (5 = torso)
    A.slotItem = function(p, i)
        local items = safe(function() return p.BP_JigMultiplayer.MainJigContainers[i]["ContainerItems_16_16E3D87B4C0AC5D6C9C861B96B5ABA8B"] end, nil)
        local it = items and safe(function() return #items end, 0) > 0 and (safe(function() return items[1]:get() end, nil) or items[1])
        local d = it and safe(function() return it["ItemInfo_25_937A083B4BD3D9B590E0A69C76A4F6F7"]["ItemID_28_01CA27D84AF7D1014D9E2E83894C1848"] end, nil)
        return dnValid(d) and (bdPath(d):match("([%w_]+)$")) or nil
    end
    A.torsoMesh = function(p)
        local c = safe(function() return p.Clothing_Torso end, nil)
        local m = dnValid(c) and safe(function() return c:GetSkeletalMeshAsset() end, nil)
        return dnValid(m) and safe(function() return m:GetFName():ToString() end, "?") or "none"
    end
    A.clDump = function(p, tag)
        local mc = safe(function() return p.BP_JigMultiplayer.MainJigContainers end, nil)
        local out = {}
        for i = 1, (mc and #mc or 0) do
            local items = safe(function() return mc[i]["ContainerItems_16_16E3D87B4C0AC5D6C9C861B96B5ABA8B"] end, nil)
            for j = 1, (items and #items or 0) do
                local it = safe(function() return items[j]:get() end, nil) or items[j]
                local g = bdGuid(safe(function() return it["UniqueServerID_37_C49AE0DA449ACAE3BE4633A263303B68"] end, nil) or {})
                local d = safe(function() return it["ItemInfo_25_937A083B4BD3D9B590E0A69C76A4F6F7"]["ItemID_28_01CA27D84AF7D1014D9E2E83894C1848"] end, nil)
                out[#out + 1] = ("%d:%s{%x,%x,%x,%x}"):format(i, dnValid(d) and bdPath(d):match("([%w_]+)$") or "?", g.A or 0, g.B or 0, g.C or 0, g.D or 0)
            end
        end
        local fl = {}
        for k, v in pairs(CS.FLAG) do fl[#fl + 1] = v .. "=" .. tostring(safe(function() return p[v] end, "?")) end
        alog("CL dump " .. tag .. ": " .. table.concat(out, " ") .. " | " .. table.concat(fl, " "))
    end
    A.clTick = function()
        local z = A.ztest
        z.t = z.t + 1
        local cp = z.p
        z.ph = z.ph or "wait"
        if z.t == 2 then pcall(function() cp.bCanBeDamaged = false end) end
        local pid = PJ.idOf(cp)
        local loaded = A.settled(cp, pid)
        if z.ph == "wait" and z.t >= 12 and (loaded or z.t >= 60) and not z.undressed then
            -- a joiner now spawns in the starting shirt and jeans, and a picked-up
            -- jacket goes into their pockets instead of on: take both off first
            -- (drop them), so the jacket goes straight on like it does naked
            z.undressed = true; pcall(A.clDump, cp, "before drop")
            local jig = cp.BP_JigMultiplayer
            for _, slot in ipairs({ 5, 7 }) do
                local name = A.slotItem(cp, slot)
                if name then
                    local ex = A.pkNames(cp); ex[name] = nil
                    local u = A.pkUidOf(cp, ex)
                    local ok = u and u.name == name and pcall(function() jig:SERVER_RequestDropItem(u.g, 1, jig) end)
                    alog(("CL: took the joiner's %s off first -> %s"):format(name, tostring(ok)))
                    z.dressAt = z.t + 4
                end
            end
        elseif z.ph == "wait" and z.undressed and z.t >= (z.dressAt or 0) then
            pcall(A.clDump, cp, "after drop")
            z.m0 = A.torsoMesh(cp)
            A.GIVE_CLS = A.CL_ITEM
            local a = A.pkSpawn(cp, 0, 90, true)
            alog(("CL: jacket next to the joiner -> %s; joiner's torso on the host before: %s (torso flag %s, slot 5 %s)"):format(tostring(dnValid(a)), z.m0,
                tostring(safe(function() return cp["ClothingTorsoEquipped?"] end, "?")), tostring(A.slotItem(cp, 5))))
            z.ph, z.tp = "given", z.t
        elseif z.ph == "given" and z.t == z.tp + 2 then
            fwrite("sdmp_phase.txt", "cloth1")
        elseif z.ph == "given" and z.t == z.tp + 14 then
            local m = A.torsoMesh(cp)
            local where = {}
            for i = 1, 22 do local n = A.slotItem(cp, i); if n then where[#where + 1] = i .. "=" .. n end end
            alog("CL: joiner's slots now: " .. table.concat(where, " "))
            pcall(A.clDump, cp, "after pickup")
            alog(("CL RESULT host sees the joiner's jacket: torso %s -> %s -> %s"):format(z.m0, m,
                m:find("Jacket") and "PASS" or "FAIL"))
            z.ph, z.tp = "end", z.t
        elseif z.ph == "end" and z.t == z.tp + 6 then
            alog("CL done")
            fwrite("sdmp_done.txt", "1")
        end
    end
    -- Quest test: a bounty (world quest) starts while the joiner is in. PASS =
    -- it lands in the co-op party (not the host's own list) and the joiner sees it.
    -- apart test: the host goes 400 m away and comes back. The joiner must keep
    -- the same host character the whole time, still dressed and geared.
    A.apTick = function()
        local z = A.ztest
        z.t = z.t + 1
        local cp, me = z.p, myPawn()
        z.ph = z.ph or "wait"
        if z.t == 2 then pcall(function() cp.bCanBeDamaged = false end) end
        if z.ph == "wait" and z.t >= 12 and (A.settled(cp, PJ.idOf(cp)) or z.t >= 60) then
            fwrite("sdmp_phase.txt", "apart:near"); z.ph, z.tp = "near", z.t
        elseif z.ph == "near" and z.t == z.tp + 8 then
            local l = me:K2_GetActorLocation()
            z.home = { X = l.X, Y = l.Y, Z = l.Z + 20 }
            me.CharacterMovement:SetMovementMode(5, 0)
            local ok = me:K2_TeleportTo({ X = l.X + 40000, Y = l.Y, Z = l.Z + 3000 }, me:K2_GetActorRotation())
            alog("AP: host went 400 m away -> " .. tostring(ok))
            fwrite("sdmp_phase.txt", "apart:away"); z.ph, z.tp = "away", z.t
        elseif z.ph == "away" and z.t == z.tp + 20 then
            local ok = me:K2_TeleportTo(z.home, me:K2_GetActorRotation())
            alog("AP: host came back -> " .. tostring(ok))
            fwrite("sdmp_phase.txt", "apart:back"); z.ph, z.tp = "back", z.t
        elseif z.ph == "back" and z.t == z.tp + 2 then
            me.CharacterMovement:SetMovementMode(1, 0)
        elseif z.ph == "back" and z.t == z.tp + 14 then
            alog("AP done")
            fwrite("sdmp_done.txt", "1"); z.ph = "end"
        end
    end
    A.apSee = function()
        for _, p in ipairs(FindAllOf("BP_PlayerCharacter_C") or {}) do
            if dnValid(p) and p:IsLocallyControlled() == false and dnValid(safe(function() return p.PlayerState end, nil)) then
                local function mesh(n)
                    local c = safe(function() return p[n] end, nil)
                    local m = dnValid(c) and safe(function() return c.SkeletalMesh end, nil) or nil
                    return dnValid(m) and m:GetFName():ToString() or "none"
                end
                local gear = 0
                pcall(function() p.Children:ForEach(function(_, e) if className(e:get()):find("Pickup") then gear = gear + 1 end end) end)
                return { id = p:GetAddress(), look = ("%s/%s/%s"):format(mesh("Clothing_Torso"), mesh("Clothing_Legs"), mesh("Clothing_Feet")), gear = gear }
            end
        end
        return { id = 0, look = "nobody", gear = 0 }
    end
    A.apClient = function()
        local ph = (fread("sdmp_phase.txt") or ""):match("^apart:(%a+)")
        if not ph or ph == A.apPh then return end
        A.apPh = ph
        gameDelay(ph == "near" and 3000 or (ph == "away" and 15000 or 8000), function()
            local s = A.apSee()
            if ph == "near" then
                A.ap0 = s
                alog(("AP: next to me the host wears %s, %d item(s) of gear"):format(s.look, s.gear))
                return
            end
            local b = A.ap0 or { id = -1, look = "?", gear = -1 }
            alog(("AP RESULT(client) host %s: same character=%s, wears %s (was %s), gear %d (was %d) -> %s"):format(
                ph == "away" and "400 m away" or "back next to me", tostring(s.id == b.id), s.look, b.look, s.gear, b.gear,
                (s.id == b.id and s.look == b.look and s.gear == b.gear and s.look ~= "none/none/none") and "PASS" or "FAIL"))
        end)
    end
    -- walk test: each player walks in a circle for a few seconds. The joiner's
    -- steps must match their speed (a step that comes up short means something
    -- put them back), and each side must end up with the other in the right spot.
    A.wkWalk = function(secs, done)
        local w = { t0 = os.clock(), n = 0, back = 0, got = 0, want = 0 }
        A.wk = w
        if A.wkHooked then return end
        A.wkHooked = true
        RegisterHook(BPC .. "ReceiveTick", function(ctx)
            local w = A.wk
            if not w or w.over then return end
            local ok, err = pcall(function()
                local p = ctx:get()
                if p:IsLocallyControlled() ~= true then return end
                local pc, el = p.Controller, os.clock() - w.t0
                local dt = StaticFindObject("/Script/Engine.Default__GameplayStatics"):GetWorldDeltaSeconds(UEHelpers.GetWorld())
                local l, v = p:K2_GetActorLocation(), p.CharacterMovement.Velocity
                local sp = math.sqrt(v.X * v.X + v.Y * v.Y)
                if el > 1.5 and el < secs and w.x and sp > 150 then
                    local f = ((l.X - w.x) * v.X + (l.Y - w.y) * v.Y) / sp
                    w.n, w.got, w.want = w.n + 1, w.got + f, w.want + sp * dt
                    if f < sp * dt - 2 then
                        w.back = w.back + 1
                        if w.back <= 12 then w.at = (w.at or "") .. (" %d:%.1f/%.1f"):format(w.n, f, sp * dt) end
                    end
                end
                w.x, w.y = l.X, l.Y
                if el < secs then
                    local cr = pc:GetControlRotation()
                    pc:SetControlRotation({ Pitch = cr.Pitch, Yaw = cr.Yaw + 90 * dt, Roll = 0.0 })
                    local yaw = math.rad(cr.Yaw)
                    p:AddMovementInput({ X = math.cos(yaw), Y = math.sin(yaw), Z = 0.0 }, 1.0, false)
                elseif el > secs + 2 then
                    w.over = true
                    done(w)
                end
            end)
            if not ok then w.over = true; alog("WK error: " .. tostring(err)) end
        end)
    end
    A.wkOther = function(x, y)   -- how far my copy of the other player is from x, y
        for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
            if dnValid(p) and p:IsLocallyControlled() == false and dnValid(safe(function() return p.PlayerState end, nil)) then
                local l = p:K2_GetActorLocation()
                return math.sqrt((l.X - x) ^ 2 + (l.Y - y) ^ 2)
            end
        end
        return 1e9
    end
    A.wkTick = function()
        local z = A.ztest
        z.t = z.t + 1
        z.ph = z.ph or "wait"
        local ph = fread("sdmp_phase.txt") or ""
        if z.t == 2 then pcall(function() z.p.bCanBeDamaged = false end) end
        if z.ph == "wait" and z.t >= 12 and (A.settled(z.p, PJ.idOf(z.p)) or z.t >= 60) then
            fwrite("sdmp_phase.txt", "walk:joiner"); z.ph = "joiner"
        elseif z.ph == "joiner" then
            local x, y = ph:match("^walk:joinerat ([%-%d%.]+) ([%-%d%.]+)")
            if x then
                local d = A.wkOther(tonumber(x), tonumber(y))
                alog(("WK RESULT host has the joiner %.0f units from where they stopped -> %s"):format(d, d < 100 and "PASS" or "FAIL"))
                z.ph = "host"
                A.wkWalk(5, function(w) fwrite("sdmp_phase.txt", ("walk:hostat %.1f %.1f"):format(w.x, w.y)) end)
            end
        end
        if z.ph == "host" and ph:find("^walk:end") then
            alog("WK done")
            fwrite("sdmp_done.txt", "1"); z.ph = "end"
        end
    end
    A.wkClient = function()
        local ph = fread("sdmp_phase.txt") or ""
        if ph:find("^walk:joiner$") and not A.wkOn then
            A.wkOn = true
            console("t.MaxFPS 60")   -- where being put back costs the most steps
            A.wkWalk(7, function(w)
                local pct = w.n > 0 and w.back / w.n * 100 or 100
                alog(("WK RESULT(client) %d frames walking, put back on %d (%.0f%%), covered %.0f of %.0f -> %s"):format(
                    w.n, w.back, pct, w.got, w.want, (w.n > 100 and pct < 10) and "PASS" or "FAIL"))
                if w.at then alog("WK short steps (frame:moved/expected):" .. w.at) end
                fwrite("sdmp_phase.txt", ("walk:joinerat %.1f %.1f"):format(w.x, w.y))
            end)
        end
        local x, y = ph:match("^walk:hostat ([%-%d%.]+) ([%-%d%.]+)")
        if x and not A.wkSeen then
            A.wkSeen = true
            local d = A.wkOther(tonumber(x), tonumber(y))
            alog(("WK RESULT(client) I have the host %.0f units from where they stopped -> %s"):format(d, d < 100 and "PASS" or "FAIL"))
            fwrite("sdmp_phase.txt", "walk:end")
        end
    end
    A.qTick = function()
        local z = A.ztest
        z.t = z.t + 1
        local cp = z.p
        z.ph = z.ph or "wait"
        if z.t == 2 then pcall(function() cp.bCanBeDamaged = false end) end
        local QPm = CS.QP
        if z.ph == "wait" and z.t >= 12 and dnValid(QPm.party) then
            local mem = #(safe(function() return QPm.party:GetPartyMembers() end, nil) or {})
            if mem >= 2 or z.t >= 60 then
                local hostN
                for _, c in ipairs(FindAllOf("NarrativeComponent") or {}) do
                    local o = c:GetOwner()
                    if className(o) == "BP_PlayerController_C" and o:IsLocalController() then hostN = c end
                end
                z.hostN = hostN
                z.own0 = #(safe(function() return hostN:GetInProgressQuests() end, nil) or {})
                z.party0 = #(safe(function() return QPm.party:GetInProgressQuests() end, nil) or {})
                local b = FindFirstOf("BP_BountyQuestManager_C")
                local ok = dnValid(b) and pcall(function() b:CallRandomEvent() end)
                alog(("QT: party has %d members; started a random bounty -> %s (host own %d, party %d)"):format(mem, tostring(ok), z.own0, z.party0))
                z.ph, z.tp = "begun", z.t
            end
        elseif z.ph == "begun" and z.t == z.tp + 4 then
            local own = #(safe(function() return z.hostN:GetInProgressQuests() end, nil) or {})
            local list = QPm.partyQuests(QPm.party)
            local names = {}
            for _, e in ipairs(list) do names[#names + 1] = (e.path:match("([%w_]+)$") or e.path) .. "@" .. e.st end
            alog(("QT RESULT bounty went to the co-op party: party %d -> %d (%s), host's own %d -> %d -> %s"):format(z.party0, #list,
                table.concat(names, ","), z.own0, own, (#list > z.party0 and own == z.own0) and "PASS" or "FAIL"))
            pcall(QPm.save)
            fwrite("sdmp_phase.txt", "quest1")
            z.ph, z.tp = "end", z.t
        elseif z.ph == "end" and not z.fin and ((fread("sdmp_phase.txt") or ""):find("seen") or z.t >= z.tp + 30) then
            -- (a slow joiner has to see the quest before it's finished)
            z.fin, z.tp = true, z.t - 6
            -- finish the party quest: both players should get the XP reward
            pcall(QPm.rewardsForAll)
            local n = 0
            for _, qw in ipairs(safe(function() return QPm.party:GetInProgressQuests() end, nil) or {}) do
                local q = safe(function() return qw:get() end, nil) or qw
                for _, bw in ipairs(safe(function() return q:GetBranches() end, nil) or {}) do
                    local b = safe(function() return bw:get() end, nil) or bw
                    pcall(function() b.QuestTasks:ForEach(function(_, tw) local t = tw:get()
                        if dnValid(t) and not t:IsComplete() then n = n + 1; pcall(function() t:CompleteTask() end) end end) end)
                end
            end
            alog(("QT: finished the party quest (%d tasks)"):format(n))
            fwrite("sdmp_phase.txt", "quest1 quest2")
        elseif z.ph == "end" and z.fin and z.t == z.tp + 30 then
            alog("QT done")
            fwrite("sdmp_done.txt", "1")
        end
    end
    A.qClient = function()
        if A.qc1 or not (fread("sdmp_phase.txt") or ""):find("quest1") then return end
        A.qc1 = true
        local tries, look = 0, nil
        look = function()
            local me
            for _, c in ipairs(FindAllOf("NarrativeComponent") or {}) do
                local o = c:GetOwner()
                if className(o) == "BP_PlayerController_C" and o:IsLocalController() then me = c end
            end
            local p = me and safe(function() return me:GetParty() end, nil)
            local n = dnValid(p) and #(safe(function() return p:GetInProgressQuests() end, nil) or {}) or 0
            local hud = dnValid(CS.QP.ui) and CS.QP.uiParty ~= 0
            tries = tries + 1
            if not (n > 0 and hud) and tries < 12 then gameDelay(1000, look) return end   -- it comes up a few seconds later on a busy PC
            alog(("QT RESULT(client) I see the co-op party's quests: party=%s quests=%d questHUD=%s -> %s"):format(tostring(dnValid(p)), n, tostring(hud), (n > 0 and hud) and "PASS" or "FAIL"))
            local lc = safe(function() return dnLocalPC().LevellingComponent end, nil)
            A.qXP0 = dnValid(lc) and (lc.CurrentLevel * 1e7 + lc.CurrentXP) or 0
            fwrite("sdmp_phase.txt", "quest1 seen")
        end
        gameDelay(2000, look)
    end
    A.qClient2 = function()
        if A.qc2 or not (fread("sdmp_phase.txt") or ""):find("quest2") then return end
        A.qc2 = true
        gameDelay(6000, function()
            local lc = safe(function() return dnLocalPC().LevellingComponent end, nil)
            local now = dnValid(lc) and (lc.CurrentLevel * 1e7 + lc.CurrentXP) or 0
            local got = PK.lvGot or 0
            alog(("QT RESULT(client) I got the party quest's XP reward: rewards=%d xp/level went up=%s -> %s"):format(got,
                tostring(now > (A.qXP0 or 0)), (got > 0 and now > (A.qXP0 or 0)) and "PASS" or "FAIL"))
        end)
    end
    A.clClient = function()
        if A.clc1 or not (fread("sdmp_phase.txt") or ""):find("cloth1") then return end
        A.clc1 = true
        local me = myPawn()
        local m0 = A.torsoMesh(me)
        pcall(A.clDump, me, "joiner's own view before pickup")
        local list = {}
        for _, a in ipairs(A.pkNear(me:K2_GetActorLocation(), 400)) do
            if className(a):find("Jacket") then list[#list + 1] = a end   -- not the shirt the host just dropped
        end
        local tag = { TagName = FName("Jig.InteractOptions.Option1") }
        for i, a in ipairs(list) do
            gameDelay(i * 700, function()
                local ok = pcall(function() a:OnExecuteInteract(me, tag) end)
                alog(("CL(client): pick up %s -> %s"):format(className(a), tostring(ok)))
            end)
        end
        gameDelay(#list * 700 + 5000, function()
            local m = A.torsoMesh(me)
            local skin = safe(function() return dnValid(me.Torso:GetSkeletalMeshAsset()) end, true)
            alog(("CL RESULT(client) I still wear the jacket: torso %s -> %s, bare chest under it: %s -> %s"):format(m0, m,
                tostring(skin), (m:find("Jacket") and not skin) and "PASS" or "FAIL"))
        end)
    end
    A.wellClient = function()
        if A.wc1 or not (fread("sdmp_phase.txt") or ""):find("well1") then return end
        local me = myPawn()
        local best, bd = nil, 1e18
        local ml = safe(function() return me:K2_GetActorLocation() end, nil)
        for _, w in ipairs(safe(function() return FindAllOf("BP_WaterWell_C") end, nil) or {}) do
            local l = dnValid(w) and safe(function() return w:K2_GetActorLocation() end, nil)
            if l and ml then
                local d = (l.X - ml.X)^2 + (l.Y - ml.Y)^2
                if d < bd then best, bd = w, d end
            end
        end
        -- the place around a joiner who just got in may still be loading
        if not best or bd > 600 * 600 then
            A.wcN = (A.wcN or 0) + 1
            if A.wcN == 1 or A.wcN == 30 then alog("WELL(client): no well near me yet") end
            return
        end
        A.wc1 = true
        -- what pressing E on "Drink" does (Option2 since the 2026-11 update; Option1 does nothing for thirst)
        local ok, err = pcall(function() best:OnExecuteInteract(me, { TagName = FName("Jig.InteractOptions.Option2") }) end)
        alog(("WELL(client): drink at well %.0f away -> %s %s"):format(math.sqrt(bd), tostring(ok), tostring(err or ""):sub(1, 100)))
    end
    -- Loot test: the joiner picks an item up off the ground and opens a loot
    -- container, both with the game's own interact call (same as pressing E).
    -- class chain, matching functions and component properties of an actor
    A.describe = function(a, tag, pat)
        local cls, guard = safe(function() return a:GetClass() end, nil), 0
        while dnValid(cls) and guard < 10 do
            local cname = safe(function() return cls:GetFName():ToString() end, "?")
            if cname:match("^Actor$") or cname:match("^Object$") then break end
            local fns, props = {}, {}
            pcall(function() cls:ForEachFunction(function(fn)
                local n = safe(function() return fn:GetFName():ToString() end, "?")
                for alt in pat:gmatch("[^|]+") do
                    if n:find(alt) then fns[#fns + 1] = n; break end
                end
            end) end)
            pcall(function() cls:ForEachProperty(function(pr)
                local n = safe(function() return pr:GetFName():ToString() end, "?")
                local ok, v = pcall(function() return a[n] end)
                if ok and dnValid(v) and safe(function() return v:IsA(StaticFindObject("/Script/Engine.ActorComponent")) end, false) then
                    props[#props + 1] = n .. "=" .. className(v)
                end
            end) end)
            alog(("%s class %s | fns: %s | comps: %s"):format(tag, cname, table.concat(fns, ","), table.concat(props, ",")))
            cls = safe(function() return cls:GetSuperStruct() end, nil)
            guard = guard + 1
        end
    end
    local function nearestActor(list, loc, filter)
        local best, bd = nil, 1e18
        for _, a in ipairs(list or {}) do
            if dnValid(a) and (not filter or filter(a)) then
                local l = safe(function() return a:K2_GetActorLocation() end, nil)
                if l and loc then
                    local d = (l.X - loc.X)^2 + (l.Y - loc.Y)^2 + (l.Z - loc.Z)^2
                    if d < bd then best, bd = a, d end
                end
            end
        end
        return best, best and math.sqrt(bd) or -1
    end
    A.groundPickups = function(why)
        local out, n, noOwner, attached, hidden, other = {}, 0, 0, 0, 0, 0
        for _, c in ipairs(safe(function() return FindAllOf("BP_JigPickupComponent_C") end, nil) or {}) do
            n = n + 1
            local a = dnValid(c) and safe(function() return c:GetOwner() end, nil)
            if not dnValid(a) then noOwner = noOwner + 1
            elseif dnValid(safe(function() return a:GetAttachParentActor() end, nil)) then attached = attached + 1
            elseif safe(function() return a.bHidden end, false) then hidden = hidden + 1
            elseif not CS.inPlayWorld(a) then other = other + 1
            else out[#out + 1] = a end
        end
        if why then
            alog(("LOOT %s: %d pickup comps, %d usable (no owner %d, attached %d, hidden %d, other world %d)")
                :format(why, n, #out, noOwner, attached, hidden, other))
        end
        return out
    end
    A.lootTick = function()
        local z = A.ztest
        z.t = z.t + 1
        -- (A.ltAuto removed: scanning every object every 3 s froze both games)
        -- zombies wander over and down the joiner while someone holds F by hand
        if z.t == 2 then pcall(function() z.p.bCanBeDamaged = false end) end
        local hp, cp = myPawn(), z.p
        -- teleports fail when the spot overlaps something (the container's
        -- own mesh), so walk around it until one sticks
        local function tpNear(p, l, r0)
            for _, r in ipairs({ r0, r0 + 60, r0 + 120, r0 + 200 }) do
                for i = 0, 7 do
                    local an = i * math.pi / 4
                    local ok = safe(function()
                        return p:K2_TeleportTo({ X = l.X + r * math.cos(an), Y = l.Y + r * math.sin(an), Z = l.Z + 90 }, p:K2_GetActorRotation())
                    end, false)
                    if ok then return r end
                end
            end
            return -1
        end
        local function moveBoth(a, tag)
            local l = a:K2_GetActorLocation()
            local rh, rc = tpNear(hp, l, 260), tpNear(cp, l, 120)
            alog(("LOOT: moved to the %s (%s): host at %d, joiner at %d"):format(tag, className(a), rh, rc))
        end
        if z.t == 4 then
            pcall(A.lootHooks)
            local hl = safe(function() return hp:K2_GetActorLocation() end, nil)
            local list = A.groundPickups("host")
            local pk, d = nearestActor(list, hl)
            if pk then
                local cls = {}
                for i = 1, math.min(#list, 6) do cls[#cls + 1] = className(list[i]) end
                alog("LOOT: ground item classes e.g. " .. table.concat(cls, ", "))
            end
            if not pk then alog("LOOT: no ground pickup found"); z.t = 19; return end
            z.pk = pk
            alog(("LOOT: nearest ground item %s, %.0f away"):format(className(pk), d))
            moveBoth(pk, "ground item")
        elseif z.t == 8 then
            z.items0 = PJ.itemCount(cp)
            fwrite("sdmp_phase.txt", "loot1")
            alog("LOOT: joiner has " .. z.items0 .. " items - joiner picks up next")
        elseif z.t == 16 then
            local n = PJ.itemCount(cp)
            z.pickOk = n > z.items0
            alog(("LOOT RESULT pickup: joiner items %d -> %d (server) -> %s; item still on ground=%s"):format(z.items0, n,
                z.pickOk and "PASS" or "FAIL", tostring(dnValid(z.pk) and not safe(function() return z.pk.bHidden end, true))))
        elseif z.t == 20 then
            -- only a container nobody has searched yet tells us anything
            local hl = safe(function() return hp:K2_GetActorLocation() end, nil)
            local all = safe(function() return FindAllOf("BP_LootContainer_C") end, nil) or {}
            local looted = 0
            local function fresh(a)
                local l = safe(function() return a.BP_JigMultiplayer["Looted?"] end, true)
                if l then looted = looted + 1 end
                return not l
            end
            local lc, d = nearestActor(all, hl, fresh)
            alog(("LOOT: %d containers loaded, %d already searched"):format(#all, looted))
            if not lc then alog("LOOT: no unsearched container loaded"); z.t = 39; return end
            z.lc = lc
            alog(("LOOT: nearest unsearched container %.0f away"):format(d))
            -- every variable on the loot container class, to find its interact options
            pcall(function()
                local cls = StaticFindObject("/Game/Inventory/Containers/BP_LootContainer.BP_LootContainer_C")
                local parts = {}
                cls:ForEachProperty(function(pr)
                    local n = safe(function() return pr:GetFName():ToString() end, "?")
                    local t = safe(function() return pr:GetClass():GetFName():ToString() end, "?")
                    local v = ""
                    if t == "MapProperty" then
                        local keys = {}
                        pcall(function() lc[n]:ForEach(function(k, _)
                            keys[#keys + 1] = safe(function() return k:get().TagName:ToString() end, nil)
                                or safe(function() return tostring(k:get()) end, "?")
                        end) end)
                        v = "{" .. table.concat(keys, ",") .. "}"
                    elseif t == "StructProperty" then
                        v = safe(function() return lc[n].TagName:ToString() end, "")
                    elseif t == "BoolProperty" or t == "FloatProperty" or t == "DoubleProperty" or t == "IntProperty" then
                        v = tostring(safe(function() return lc[n] end, "?"))
                    end
                    parts[#parts + 1] = n .. ":" .. t:gsub("Property", "") .. (v ~= "" and ("=" .. v) or "")
                end)
                alog("LOOT container vars: " .. table.concat(parts, " "))
            end)
            moveBoth(lc, "loot container")
        elseif z.t == 23 then
            alog("LOOT: container before the joiner opens it: " .. A.jigDump(z.lc))
            alog("LOOT: host faces it too -> " .. tostring(A.faceActor(z.lc, false)))
            A.aimAt = z.lc   -- keep the camera on it, so a real F hold works
            pcall(A.cmdLootProbe)
            local l = safe(function() return z.lc:K2_GetActorLocation() end, nil)
            local cl = safe(function() return cp:K2_GetActorLocation() end, nil)
            if l and cl then
                alog(("LOOT: joiner is %.0f from the container (server view)"):format(math.sqrt((l.X-cl.X)^2 + (l.Y-cl.Y)^2 + (l.Z-cl.Z)^2)))
            end
            fwrite("sdmp_phase.txt", l and ("loot2:%.0f,%.0f,%.0f"):format(l.X, l.Y, l.Z) or "loot2")
        elseif z.t >= 31 and not z.lootSaid and ((A.lootFromJoiner or 0) > 0 or z.t >= 53) then
            -- (wait up to 30 s: the joiner can act a few seconds after the phase is written)
            z.lootSaid = true
            -- A script can't fake the 4 s search hold, so loot never generates here
            -- (not for the host either). What it can check is the network half: the
            -- joiner's search request reaching the container on the host. The full
            -- search + take was checked by hand: items show for the joiner and land
            -- in its server-side inventory.
            local hits = A.lootFromJoiner or 0
            alog(("LOOT RESULT joiner search request reached the host: %d time(s) -> %s"):format(hits, hits > 0 and "PASS" or "FAIL"))
        elseif z.t >= 40 and z.lootSaid and not z.lootEnd then
            z.lootEnd = true
            local J = "/Game/JigSInventory/Jigsaw/Components/BP_JigComponent.BP_JigComponent_C:"
            alog("LOOT sig SERVER_RequestMoveItemToAnotherComp: " .. PR.sig(J .. "SERVER_RequestMoveItemToAnotherComp"))
            alog("LOOT done")
            fwrite("sdmp_done.txt", "1")
        end
    end
    A.lootClient = function()
        pcall(A.lootHooks)
        -- (A.ltAuto removed: scanning every object every 3 s froze both games)
        local ph = fread("sdmp_phase.txt") or ""
        local me = myPawn()
        local ml = safe(function() return me:K2_GetActorLocation() end, nil)
        local tag = { TagName = FName("Jig.InteractOptions.Option1") }
        if ph:find("loot1") and not A.lc1 then
            A.lc1 = true
            local pk, d = nearestActor(A.groundPickups("client"), ml)
            if not pk then alog("LOOT(client): no ground item near me"); return end
            local ok, err = pcall(function() pk:OnExecuteInteract(me, tag) end)
            alog(("LOOT(client): pick up %s %.0f away -> %s %s"):format(className(pk), d, tostring(ok), tostring(err or ""):sub(1, 100)))
        elseif ph:find("loot2") and not A.lc2 then
            A.lc2 = true
            local x, y, zz = ph:match("loot2:(%-?%d+),(%-?%d+),(%-?%d+)")
            local target = x and { X = tonumber(x), Y = tonumber(y), Z = tonumber(zz) } or ml
            local lc = nearestActor(safe(function() return FindAllOf("BP_LootContainer_C") end, nil), target)
            if not lc then
                -- just teleported: the area may still be streaming in
                A.lcTries = (A.lcTries or 0) + 1
                if A.lcTries < 10 then A.lc2 = false; return end
                alog("LOOT(client): no container near me"); return
            end
            local l = safe(function() return lc:K2_GetActorLocation() end, nil)
            local d = (l and ml) and math.sqrt((l.X-ml.X)^2 + (l.Y-ml.Y)^2 + (l.Z-ml.Z)^2) or -1
            alog("LOOT(client): facing the container -> " .. tostring(A.faceActor(lc, false)))
            A.aimAt = lc
            gameDelay(15000, function() pcall(A.cmdLootProbe) end)
            local ok, err = pcall(function() lc:OnExecuteInteract(me, tag) end)
            alog(("LOOT(client): open %s %.0f away -> %s %s"):format(className(lc), d, tostring(ok), tostring(err or ""):sub(1, 100)))
            gameDelay(3000, function()
                -- the search bar filled: a joiner asks the server through its own jig
                local f1, ferr = pcall(function() me.BP_JigMultiplayer:SERVER_ForwardInteract(lc, tag, {}) end)
                alog(("LOOT(client): SERVER_ForwardInteract -> %s %s"):format(tostring(f1), tostring(ferr or ""):sub(1, 100)))
            end)
            gameDelay(4000, function()
                local e1 = pcall(function() lc:OpenContainer() end)
                alog(("LOOT(client): OpenContainer -> %s"):format(tostring(e1)))
            end)
            local function check(when)
                local seen = PJ.itemCount(lc)
                local wins = {}
                for _, w in ipairs(safe(function() return FindAllOf("UserWidget") end, nil) or {}) do
                    local n = className(w)
                    if dnValid(w) and (n:find("Loot") or n:find("Container") or n:find("Inventory"))
                       and safe(function() return w:IsInViewport() end, false) then wins[#wins + 1] = n end
                end
                alog(("LOOT(client) %s: container shows %s items here, open windows: %s | %s"):format(when, tostring(seen),
                    #wins > 0 and table.concat(wins, ",") or "none", A.lootWindows()))
                alog("LOOT(client) jig: " .. A.jigDump(lc))
            end
            gameDelay(2000, function() pcall(check, "+2s") end)
            gameDelay(6000, function() pcall(check, "+6s") end)
            gameDelay(9000, function() pcall(check, "+9s"); fwrite("sdmp_cdone.txt", "1") end)
        end
    end
    A.lootWindows = function()
        local out = {}
        for _, cn in ipairs({ "BP_LootContainerWidget_C", "W_Inventory_C", "BP_InventoryWidget_C", "BP_JigInventoryWidget_C" }) do
            for _, w in ipairs(safe(function() return FindAllOf(cn) end, nil) or {}) do
                if dnValid(w) then
                    local vis = safe(function() return w:IsVisible() end, "?")
                    local vp = safe(function() return w:IsInViewport() end, "?")
                    out[#out + 1] = ("%s(vis=%s,vp=%s)"):format(cn, tostring(vis), tostring(vp))
                end
            end
        end
        return #out > 0 and table.concat(out, " ") or "none"
    end
    A.jigDump = function(a)
        local jig = safe(function() return a.BP_JigMultiplayer end, nil)
        if not dnValid(jig) then return "no jig" end
        local parts = {}
        pcall(function() jig:GetClass():ForEachProperty(function(pr)
            local n = safe(function() return pr:GetFName():ToString() end, "?")
            local ok, v = pcall(function() return jig[n] end)
            if ok and type(v) == "userdata" then
                local ok2, len = pcall(function() return #v end)
                if ok2 and type(len) == "number" and len > 0 then parts[#parts + 1] = n .. "#" .. len end
            elseif ok and (type(v) == "boolean" or type(v) == "number") then
                parts[#parts + 1] = n .. "=" .. tostring(v)
            end
        end) end)
        return table.concat(parts, " ")
    end
    -- log the loot container's interaction calls, so a real E press shows
    -- what the game itself calls (and on which side)
    A.lootHooks = function()
        if A.lootHooked then return end
        A.lootHooked = true
        local LC = "/Game/Inventory/Containers/BP_LootContainer.BP_LootContainer_C:"
        for _, f in ipairs({ "OnBeginInteract", "OnExecuteInteract", "OnExecuteInteractEnded", "OnStopExecuteInteract",
                             "OnRequestServerInteract", "OnServerExecuteInteract", "OpenContainer", "Event_HoldToInteract",
                             "OnEndInteract", "PauseInteract" }) do
            local ok, err = pcall(RegisterHook, LC .. f, function(ctx, a1, a2)
                local who = safe(function() return className(ctx:get()) end, "?")
                if f == "OnServerExecuteInteract" then
                    local by = safe(function() return a2:get() end, nil)
                    local same = by and A.ztest and A.ztest.p
                        and safe(function() return by:GetAddress() == A.ztest.p:GetAddress() end, false)
                    if same then A.lootFromJoiner = (A.lootFromJoiner or 0) + 1 end
                end
                alog(("LOOTHOOK %s on %s"):format(f, who))
            end)
            if not ok then alog("LOOTHOOK " .. f .. " not hooked: " .. tostring(err):sub(1, 80)) end
        end
        local J = "/Game/JigSInventory/Jigsaw/Components/BP_JigComponent.BP_JigComponent_C:"
        for _, f in ipairs({ "SERVER_ForwardInteract", "SERVER_RequestData", "CLIENT_ContainerDataResponse" }) do
            local ok, err = pcall(RegisterHook, J .. f, function(ctx)
                local who = safe(function() return className(ctx:get():GetOwner()) end, "?")
                alog(("LOOTHOOK jig %s (jig of %s)"):format(f, who))
            end)
            if not ok then alog("LOOTHOOK " .. f .. " not hooked: " .. tostring(err):sub(1, 80)) end
        end
        alog("LOOTHOOK hooks in")
    end
    -- dev: turn the local camera to the nearest loot container (no mouse look over remote control)
    -- dev (host): drop a campfire kit on the ground next to each joiner, made
    -- to replicate, so a joiner can pick it up and build with a real item.
    -- sdmp_items logs every player's item count (host side).
    A.GIVE_CLS = "/Game/Inventory/Items/Pickups/Buildable/Crafting/BP_CampfirePickup.BP_CampfirePickup_C"
    A.cmdGive = function()
            local cls = safe(function() return StaticFindObject(A.GIVE_CLS) end, nil)
            if not dnValid(cls) then
                safe(function() return LoadAsset(A.GIVE_CLS:gsub("_C$", "")) end, nil)
                cls = safe(function() return StaticFindObject(A.GIVE_CLS) end, nil)
            end
            if not dnValid(cls) then alog("give: no campfire pickup class"); return end
            local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
            for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
                if dnValid(p) and not safe(function() return p:IsLocallyControlled() end, true) then
                    local l = p:K2_GetActorLocation()
                    local f = p:GetActorForwardVector()
                    local tr = { Rotation = { X = 0.0, Y = 0.0, Z = 0.0, W = 1.0 },
                                 Translation = { X = l.X + f.X * 120, Y = l.Y + f.Y * 120, Z = l.Z - 40 },
                                 Scale3D = { X = 1.0, Y = 1.0, Z = 1.0 } }
                    local a = safe(function() return gs:BeginDeferredActorSpawnFromClass(p, cls, tr, 1, p, 0) end, nil)
                    if dnValid(a) then
                        pcall(function() gs:FinishSpawningActor(a, tr, 0) end)
                        pcall(function() a:SetReplicates(true) end)
                        pcall(function() a:SetReplicateMovement(true) end)
                        pcall(function() a:ForceNetUpdate() end)
                    end
                    local n0 = PJ.itemCount(p)
                    alog(("give: campfire kit next to %s -> %s; joiner has %s items"):format(className(p), tostring(dnValid(a)), tostring(n0)))
                    -- and pick it up for them on the host, the way the joiner's own
                    -- pickup request ends up on the host
                    gameDelay(1000, function()
                        local ok, err = pcall(function() a:OnServerExecuteInteract({ TagName = FName("Jig.InteractOptions.Option1") }, p, {}) end)
                        gameDelay(2000, function()
                            alog(("give: picked up for the joiner -> %s %s; joiner items %s -> %s"):format(tostring(ok),
                                tostring(err or ""):sub(1, 80), tostring(n0), tostring(PJ.itemCount(p))))
                        end)
                    end)
                end
            end
    end
    RegisterConsoleCommandHandler("sdmp_give", function() ExecuteInGameThread(function() pcall(A.cmdGive) end) return true end)
    -- dev: list each player's items (host view), marking the buildable ones
    A.cmdInv = function()
            for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
                local jig = dnValid(p) and safe(function() return p.BP_JigMultiplayer end, nil)
                local mc = dnValid(jig) and safe(function() return jig.MainJigContainers end, nil)
                local names = {}
                for i = 1, (mc and #mc or 0) do
                    local items = safe(function() return mc[i]["ContainerItems_16_16E3D87B4C0AC5D6C9C861B96B5ABA8B"] end, nil)
                    for j = 1, (items and #items or 0) do
                        local it = safe(function() return items[j]:get() end, nil) or items[j]
                        local da = safe(function() return it["ItemInfo_25_937A083B4BD3D9B590E0A69C76A4F6F7"]["ItemID_28_01CA27D84AF7D1014D9E2E83894C1848"] end, nil)
                        local nm = dnValid(da) and (safe(function() return da:GetFName():ToString() end, "?")) or "?"
                        local b = dnValid(da) and dnValid(safe(function() return da.BuildActorClass end, nil))
                        names[#names + 1] = nm .. (b and "[BUILD]" or "")
                    end
                end
                alog(("inv: %s local=%s: %s"):format(className(p), tostring(safe(function() return p:IsLocallyControlled() end, "?")), table.concat(names, ", ")))
            end
    end
    RegisterConsoleCommandHandler("sdmp_inv", function() ExecuteInGameThread(function() pcall(A.cmdInv) end) return true end)
    -- joiner: build the first buildable item in my own inventory the way the
    -- game's "Build" does it (BuildUID + build mode + Svr_SpawnBuild), so the
    -- host has a real item to take
    A.cmdBuildReal = function()
        local me = myPawn()
        local jig = safe(function() return me.BP_JigMultiplayer end, nil)
        local comp = safe(function() return me.BuildingComponent end, nil)
        local da, uid
        for _, arrName in ipairs({ "MainJigContainers", "LocalJSIContainers" }) do
        local mc = dnValid(jig) and safe(function() return jig[arrName] end, nil)
        for i = 1, (mc and #mc or 0) do
            local el = safe(function() return mc[i]:get() end, nil) or mc[i]
            local items = safe(function() return el["ContainerItems_16_16E3D87B4C0AC5D6C9C861B96B5ABA8B"] end, nil)
            if not safe(function() return #items end, nil) then items = nil end
            for j = 1, (items and #items or 0) do
                local it = safe(function() return items[j]:get() end, nil) or items[j]
                local d = safe(function() return it["ItemInfo_25_937A083B4BD3D9B590E0A69C76A4F6F7"]["ItemID_28_01CA27D84AF7D1014D9E2E83894C1848"] end, nil)
                if not da and dnValid(d) and dnValid(safe(function() return d.BuildActorClass end, nil)) then
                    da = d
                    uid = safe(function() return it["UniqueServerID_37_C49AE0DA449ACAE3BE4633A263303B68"] end, nil)
                end
            end
        end
        end
        local g0
        if not (dnValid(da) and uid) then
            -- a joiner's own jig keeps items in container objects, not
            -- MainJigContainers; the host writes the item id to a file (test only)
            local line = fread("sdmp_uid.txt") or ""
            local a, b, c, d, path = line:match("^(%-?%d+) (%-?%d+) (%-?%d+) (%-?%d+) (%S+)")
            if a then
                g0 = { A = tonumber(a), B = tonumber(b), C = tonumber(c), D = tonumber(d) }
                da = safe(function() return StaticFindObject(path) end, nil)
                if not dnValid(da) then da = safe(function() return LoadAsset(path) end, nil) end
                uid = g0
            end
        end
        if not (dnValid(da) and uid and dnValid(comp)) then
            alog("buildreal: no buildable item in my inventory; my jig: " .. A.jigDump(me))
            pcall(function() alog("buildreal: LocalJSIContainers element: " .. PR.structOf(jig, "LocalJSIContainers")) end)
            return
        end
        local g = g0 or bdGuid(uid)
        alog(("buildreal: building %s, item id %d/%d/%d/%d"):format(className(da) .. " " .. bdPath(da), g.A, g.B, g.C, g.D))
        pcall(function() comp.BuildUID = g end)
        local ws = safe(function() return UEHelpers.GetWorld():K2_GetWorldSettings() end, nil)
        local ok = pcall(function() comp:Event_LaunchBuildMode(da, false, ws) end)
        gameDelay(2000, function()
            local l = me:K2_GetActorLocation()
            local f = me:GetActorForwardVector()
            local tr = { Rotation = { X = 0.0, Y = 0.0, Z = 0.0, W = 1.0 },
                         Translation = { X = l.X + f.X * 400, Y = l.Y + f.Y * 400, Z = l.Z - 88 },
                         Scale3D = { X = 1.0, Y = 1.0, Z = 1.0 } }
            local ok2 = pcall(function() comp:Svr_SpawnBuild(tr) end)
            alog(("buildreal: launch=%s spawn=%s"):format(tostring(ok), tostring(ok2)))
            gameDelay(500, function() pcall(function() comp:Event_StopBuildMode() end) end)
        end)
    end
    A.cmdUid = function()
        for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
            if dnValid(p) and not safe(function() return p:IsLocallyControlled() end, true) and dnValid(safe(function() return p.Controller end, nil)) then
                local mc = safe(function() return p.BP_JigMultiplayer.MainJigContainers end, nil)
                for i = 1, (mc and #mc or 0) do
                    local items = safe(function() return mc[i]["ContainerItems_16_16E3D87B4C0AC5D6C9C861B96B5ABA8B"] end, nil)
                    for j = 1, (items and #items or 0) do
                        local it = safe(function() return items[j]:get() end, nil) or items[j]
                        local d = safe(function() return it["ItemInfo_25_937A083B4BD3D9B590E0A69C76A4F6F7"]["ItemID_28_01CA27D84AF7D1014D9E2E83894C1848"] end, nil)
                        if dnValid(d) and dnValid(safe(function() return d.BuildActorClass end, nil)) then
                            local g = bdGuid(safe(function() return it["UniqueServerID_37_C49AE0DA449ACAE3BE4633A263303B68"] end, nil) or {})
                            fwrite("sdmp_uid.txt", ("%d %d %d %d %s"):format(g.A, g.B, g.C, g.D, bdPath(d)))
                            alog(("uid: joiner's %s is %d/%d/%d/%d"):format(bdPath(d), g.A, g.B, g.C, g.D))
                            return
                        end
                    end
                end
            end
        end
        alog("uid: no buildable item on a joiner")
    end
    -- joiner: move the nearest thing I built, the way the game's "Move" does it
    A.cmdMoveReal = function()
        local me = myPawn()
        local comp = safe(function() return me.BuildingComponent end, nil)
        local ml = me:K2_GetActorLocation()
        local best, bd = nil, 2000 * 2000
        for _, a in ipairs(safe(function() return FindAllOf("Buildable_MASTER_C") end, nil) or {}) do
            local l = dnValid(a) and safe(function() return a:K2_GetActorLocation() end, nil)
            if l then
                local d = (l.X - ml.X)^2 + (l.Y - ml.Y)^2
                if d < bd then best, bd = a, d end
            end
        end
        if not best then alog("movereal: nothing built near me"); return end
        local da = safe(function() return best.PickupDataAsset end, nil)
        local l = best:K2_GetActorLocation()
        alog(("movereal: moving %s at %.0f,%.0f (data %s)"):format(className(best), l.X, l.Y, tostring(dnValid(da))))
        local ok = pcall(function() comp:Event_LaunchBuildMode(da, true, best) end)
        gameDelay(2000, function()
            local tr = { Rotation = { X = 0.0, Y = 0.0, Z = 0.0, W = 1.0 },
                         Translation = { X = l.X + 300, Y = l.Y, Z = l.Z },
                         Scale3D = { X = 1.0, Y = 1.0, Z = 1.0 } }
            local ok2 = pcall(function() comp:Svr_SpawnBuild(tr) end)
            alog(("movereal: launch=%s spawn=%s"):format(tostring(ok), tostring(ok2)))
            gameDelay(500, function() pcall(function() comp:Event_StopBuildMode() end) end)
        end)
    end
    -- host: what's built near the joiner
    A.cmdBuilds = function()
        local jl
        for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
            if dnValid(p) and not safe(function() return p:IsLocallyControlled() end, true) and dnValid(safe(function() return p.Controller end, nil)) then
                jl = p:K2_GetActorLocation()
            end
        end
        if not jl then alog("builds: no joiner"); return end
        local out = {}
        for _, a in ipairs(safe(function() return FindAllOf("Buildable_MASTER_C") end, nil) or {}) do
            local l = dnValid(a) and safe(function() return a:K2_GetActorLocation() end, nil)
            if l and (l.X - jl.X)^2 + (l.Y - jl.Y)^2 < 2500 * 2500 then
                out[#out + 1] = ("%s@%.0f,%.0f"):format(className(a), l.X, l.Y)
            end
        end
        alog(("builds near the joiner (%d): %s"):format(#out, table.concat(out, " ")))
    end
    A.cmdJig = function()
        local me = myPawn()
        local jig = safe(function() return me.BP_JigMultiplayer end, nil)
        alog("jig: " .. A.jigDump(me))
        for _, n in ipairs({ "MainJigContainers", "LocalJSIContainers", "MainContainersIDs" }) do
            alog(("jig %s: %s"):format(n, tostring(safe(function() return PR.structOf(jig, n) end, "?"))))
        end
    end
    -- dev: commands from a file, for when the keyboard can't reach a window.
    -- sdmp_cmd.txt next to the mod: "host:inv", "host:give", "client:buildreal"
    A.cmdTick = function()
        local c = fread("sdmp_cmd.txt") or ""
        local role, cmd = c:match("^%s*(%a+):(%a+)")
        if not role then return end
        local me = dnIsHost() and "host" or "client"
        if role ~= me then return end
        fwrite("sdmp_cmd.txt", "")
        alog("cmd: " .. cmd)
        local fn = ({ inv = A.cmdInv, buildreal = A.cmdBuildReal, give = A.cmdGive, jig = A.cmdJig, uid = A.cmdUid, movereal = A.cmdMoveReal, builds = A.cmdBuilds, lootprobe = A.cmdLootProbe, lua = A.cmdLua, menukey = A.cmdMenuKey, equipprobe = A.cmdEquipProbe, equipmelee = A.cmdEquipMelee, aimoff = function() A.aimAt = nil end, combattrace = function() A.cbHooks(dnIsHost() and "host" or "client") end })[cmd]
        if not fn then alog("cmd: unknown"); return end
        local ok, err = pcall(fn)
        if not ok then alog("cmd error: " .. tostring(err):sub(1, 300)) end
    end
    gameLoop(1000, function() pcall(A.cmdTick) end)
    RegisterConsoleCommandHandler("sdmp_items", function()
        ExecuteInGameThread(function()
            for _, p in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
                if dnValid(p) then
                    alog(("items: %s local=%s has %s items"):format(className(p), tostring(safe(function() return p:IsLocallyControlled() end, "?")), tostring(PJ.itemCount(p))))
                end
            end
        end)
        return true
    end)
    RegisterConsoleCommandHandler("sdmp_face", function()
        ExecuteInGameThread(function()
            local pc, me = UEHelpers.GetPlayerController(), myPawn()
            local ml = safe(function() return me:K2_GetActorLocation() end, nil)
            local lc = ml and nearestActor(safe(function() return FindAllOf("BP_LootContainer_C") end, nil), ml)
            if not lc then alog("face: nothing"); return end
            local l = lc:K2_GetActorLocation()
            -- step up to it first (this only sticks where we have authority, i.e. on the host)
            local d0 = math.sqrt((l.X-ml.X)^2 + (l.Y-ml.Y)^2)
            if d0 > 140 then
                local dest = { X = l.X + (ml.X - l.X) / d0 * 120, Y = l.Y + (ml.Y - l.Y) / d0 * 120, Z = ml.Z }
                pcall(function() me:K2_TeleportTo(dest, me:K2_GetActorRotation()) end)
                ml = safe(function() return me:K2_GetActorLocation() end, ml)
            end
            local yaw = math.deg(math.atan(l.Y - ml.Y, l.X - ml.X))
            local cam = safe(function() return pc.PlayerCameraManager:GetCameraLocation() end, nil) or { X = ml.X, Y = ml.Y, Z = ml.Z + 80 }
            local hd = math.sqrt((l.X-cam.X)^2 + (l.Y-cam.Y)^2)
            local pitch = math.deg(math.atan((l.Z + 40) - cam.Z, hd))
            local ok = pcall(function() pc:SetControlRotation({ Pitch = pitch, Yaw = yaw, Roll = 0.0 }) end)
            pcall(A.lootHooks)
            alog(("face: %s %.0f away, yaw %.0f -> %s"):format(className(lc), math.sqrt((l.X-ml.X)^2 + (l.Y-ml.Y)^2), yaw, tostring(ok)))
        end)
        return true
    end)
    -- Build test: the joiner places a campfire the way the game does it
    -- (Event_LaunchBuildMode, then Svr_SpawnBuild with the spot) and the host
    -- checks a campfire appeared there.
    A.BUILD_DA = "/Game/Inventory/Items/DataAssets/Buildable/Crafting/DA_Campfire.DA_Campfire"
    local function countNear(cn, l, r)
        local n = 0
        for _, a in ipairs(safe(function() return FindAllOf(cn) end, nil) or {}) do
            local al = dnValid(a) and safe(function() return a:K2_GetActorLocation() end, nil)
            if al and l and (al.X - l.X)^2 + (al.Y - l.Y)^2 < r * r then n = n + 1 end
        end
        return n
    end
    A.buildTick = function()
        local z = A.ztest
        z.t = z.t + 1
        local cp = z.p
        -- start once the joiner's things are loaded: the load resets build mode
        if not z.b0 and z.t >= 6 and (PJ.anyReady or z.t >= 40) then
            z.b0 = z.t
            z.cl = safe(function() return cp:K2_GetActorLocation() end, nil)
            z.n0 = countNear("Buildable_Campfire_C", z.cl, 1500)
            alog(("BUILD: %d campfires near the joiner before; hooks in=%s"):format(z.n0, tostring(CS.BD and CS.BD.hooked)))
            fwrite("sdmp_phase.txt", "build1")
        elseif z.b0 and not z.br then
            local l = safe(function() return cp:K2_GetActorLocation() end, nil) or z.cl
            local n = countNear("Buildable_Campfire_C", l, 1500)
            if n <= (z.n0 or 0) and z.t < z.b0 + 20 then return end   -- a slow computer needs longer
            z.br = z.t
            alog(("BUILD RESULT joiner placed a campfire: near the joiner on the host %d -> %d (info from joiner %d, spawn requests %d) -> %s")
                :format(z.n0 or -1, n, CS.BD.rx, CS.BD.built, n > (z.n0 or 0) and "PASS" or "FAIL"))
        elseif z.br and not z.done and ((fread("sdmp_phase.txt") or ""):find("build2") or z.t >= z.br + 20) then
            -- wait for the joiner's own check first: quitting while its delayed
            -- check was still pending crashed the joiner in UE4SS
            z.done = true
            alog("BUILD done")
            fwrite("sdmp_done.txt", "1")
        end
    end
    A.buildClient = function()
        if A.bc1 or not (fread("sdmp_phase.txt") or ""):find("build1") then return end
        A.bc1 = true
        local me = myPawn()
        local comp = safe(function() return me.BuildingComponent end, nil)
        local da = safe(function() return StaticFindObject(A.BUILD_DA) end, nil)
        if not dnValid(da) then da = safe(function() return LoadAsset(A.BUILD_DA) end, nil) end
        if not (dnValid(comp) and dnValid(da)) then alog(("BUILD(client): comp=%s da=%s"):format(tostring(dnValid(comp)), tostring(dnValid(da)))); return end
        local ws = safe(function() return UEHelpers.GetWorld():K2_GetWorldSettings() end, nil)
        local ok, err = pcall(function() comp:Event_LaunchBuildMode(da, false, ws) end)
        alog(("BUILD(client): build mode for %s -> %s %s"):format(className(da), tostring(ok), tostring(err or ""):sub(1, 100)))
        gameDelay(2000, function()
            local l = me:K2_GetActorLocation()
            local f = me:GetActorForwardVector()
            local tr = { Rotation = { X = 0.0, Y = 0.0, Z = 0.0, W = 1.0 },
                         Translation = { X = l.X + f.X * 250, Y = l.Y + f.Y * 250, Z = l.Z - 88 },
                         Scale3D = { X = 1.0, Y = 1.0, Z = 1.0 } }
            local ok2, err2 = pcall(function() comp:Svr_SpawnBuild(tr) end)
            alog(("BUILD(client): Svr_SpawnBuild -> %s %s"):format(tostring(ok2), tostring(err2 or ""):sub(1, 100)))
            gameDelay(500, function() pcall(function() comp:Event_StopBuildMode() end) end)
            gameDelay(5000, function()
                local p = myPawn()
                local l = dnValid(p) and safe(function() return p:K2_GetActorLocation() end, nil)
                alog(("BUILD(client): campfires near me on the joiner's screen: %d"):format(l and countNear("Buildable_Campfire_C", l, 1500) or -1))
                fwrite("sdmp_phase.txt", "build2")
            end)
        end)
    end
    -- Ground pickups. A joiner's F press on an item goes pickup component ->
    -- the player's jig SERVER_RequestAddActorToContainer on the host. The
    -- pickup test drops a campfire kit by the joiner (one forced to replicate,
    -- one left as the game spawns it), has the joiner pick up the replicated
    -- one the way the interact key does, and hooks every step on both sides.
    A.pkHooks = function()
        if A.pkHooked then return end
        A.pkHooked = true
        local function argStr(v)
            local o = safe(function() return v:get() end, v)
            if type(o) == "userdata" then
                -- a stacked item is already gone: asking it for its name crashes the game
                local ty = safe(function() return o:type() end, "")
                if ty ~= "UScriptStruct" then
                    if not dnValid(o) then return "gone" end
                    local n = safe(function() return o:GetFName():ToString() end, nil)
                    if n then return n end
                end
                local tn = safe(function() return o.TagName:ToString() end, nil)
                if tn then return tn end
            end
            return tostring(o):sub(1, 40)
        end
        local J = "/Game/JigSInventory/Jigsaw/Components/BP_JigComponent.BP_JigComponent_C:"
        local P = "/Game/JigSInventory/Jigsaw/Pickup/BP_JigPickupComponent.BP_JigPickupComponent_C:"
        local list = {
            J .. "SERVER_RequestAddActorToContainer", J .. "SERVER_RequestActorAddStackItem",
            J .. "CLIENT_AddActorToContainerSUCCESS", J .. "CLIENT_RequestAddActorToContainerFAILED",
            J .. "CLIENT_AddStackActorResponse", J .. "SERVER_RequestDropItem", J .. "CLIENT_DropRequestFailed",
            J .. "JigMP_OnPickupAdded", J .. "SERVER_ForwardInteract", J .. "SERVER_RequestMoveItemToAnotherComp",
            P .. "OnExecuteInteract", P .. "OnPickupInteractExecuted", P .. "RequestServerData",
            P .. "OnInteractActorOverDistance", P .. "CheckDistanceFromActor", P .. "IsValidPickup",
        }
        for _, path in ipairs(list) do
            local short = path:match(":(.+)$")
            if dnValid(safe(function() return StaticFindObject(path) end, nil)) then
                local ok, err = pcall(RegisterHook, path, function(ctx, ...)
                    local args = {}
                    for i, v in ipairs({ ... }) do if i <= 5 then args[#args + 1] = argStr(v) end end
                    local who = safe(function() return className(ctx:get():GetOwner()) end, "?")
                    alog(("PKHOOK %s on %s (%s)"):format(short, who, table.concat(args, ", ")))
                end)
                if not ok then alog("PKHOOK " .. short .. " not hooked: " .. tostring(err):sub(1, 80)) end
            else
                alog("PKHOOK " .. short .. " not loaded")
            end
        end
        pcall(function()
            NotifyOnNewObject("/Game/JigSInventory/Jigsaw/Pickup/BP_JigPickupComponent.BP_JigPickupComponent_C", function(o)
                gameDelay(200, function()
                    local a = dnValid(o) and safe(function() return o:GetOwner() end, nil)
                    local l = dnValid(a) and safe(function() return a:K2_GetActorLocation() end, nil)
                    alog(("PKHOOK new pickup %s at %s: %s"):format(dnValid(a) and className(a) or "?",
                        l and ("%.0f,%.0f,%.0f"):format(l.X, l.Y, l.Z) or "?", dnValid(a) and A.pkState(a) or "no owner"))
                end)
            end)
        end)
        alog("PKHOOK hooks in")
    end
    A.pkSpawn = function(near, dx, dy, rep)
        local cls = safe(function() return StaticFindObject(A.GIVE_CLS) end, nil)
        if not dnValid(cls) then
            safe(function() return LoadAsset(A.GIVE_CLS:gsub("_C$", "")) end, nil)
            cls = safe(function() return StaticFindObject(A.GIVE_CLS) end, nil)
        end
        if not dnValid(cls) then return nil, "no class" end
        local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
        local l = near:K2_GetActorLocation()
        local tr = { Rotation = { X = 0.0, Y = 0.0, Z = 0.0, W = 1.0 },
                     Translation = { X = l.X + dx, Y = l.Y + dy, Z = l.Z - 40 },
                     Scale3D = { X = 1.0, Y = 1.0, Z = 1.0 } }
        local a = safe(function() return gs:BeginDeferredActorSpawnFromClass(near, cls, tr, 1, nil, 0) end, nil)
        if not dnValid(a) then return nil, "spawn failed" end
        pcall(function() gs:FinishSpawningActor(a, tr, 0) end)
        local def = safe(function() return a:GetIsReplicated() end, "?")
        if rep then
            pcall(function() a:SetReplicates(true) end)
            pcall(function() a:SetReplicateMovement(true) end)
            pcall(function() a:ForceNetUpdate() end)
        end
        return a, ("replicates by default=%s"):format(tostring(def))
    end
    -- what a pickup actor looks like right now (valid, hidden, picked flags, attached to)
    A.pkState = function(a)
        if not dnValid(a) then return "gone" end
        local c = safe(function() return a.BP_JigPickupComponent end, nil)
        local par = safe(function() return a:GetAttachParentActor() end, nil)
        local l = safe(function() return a:K2_GetActorLocation() end, nil)
        return ("at %s hidden=%s canBePicked=%s canInteract=%s attachedTo=%s owner=%s rep=%s"):format(
            l and ("%.0f,%.0f,%.0f"):format(l.X, l.Y, l.Z) or "?",
            tostring(safe(function() return a.bHidden end, "?")),
            tostring(dnValid(c) and safe(function() return c["CanBePicked?"] end, "?") or "nocomp"),
            tostring(dnValid(c) and safe(function() return c["CanInteract?"] end, "?") or "nocomp"),
            dnValid(par) and className(par) or "none",
            className(safe(function() return a:GetOwner() end, nil)),
            tostring(safe(function() return a.bReplicates end, "?")))
    end
    A.pkNames = function(p)
        local out = {}
        local mc = safe(function() return p.BP_JigMultiplayer.MainJigContainers end, nil)
        for i = 1, (mc and #mc or 0) do
            local items = safe(function() return mc[i]["ContainerItems_16_16E3D87B4C0AC5D6C9C861B96B5ABA8B"] end, nil)
            for j = 1, (items and #items or 0) do
                local it = safe(function() return items[j]:get() end, nil) or items[j]
                local d = safe(function() return it["ItemInfo_25_937A083B4BD3D9B590E0A69C76A4F6F7"]["ItemID_28_01CA27D84AF7D1014D9E2E83894C1848"] end, nil)
                if dnValid(d) then out[bdPath(d):match("([%w_]+)$") or "?"] = true end
            end
        end
        return out
    end
    A.pkUidOf = function(p, exclude)
        local mc = safe(function() return p.BP_JigMultiplayer.MainJigContainers end, nil)
        local last
        for i = 1, (mc and #mc or 0) do
            local items = safe(function() return mc[i]["ContainerItems_16_16E3D87B4C0AC5D6C9C861B96B5ABA8B"] end, nil)
            for j = 1, (items and #items or 0) do
                local it = safe(function() return items[j]:get() end, nil) or items[j]
                local g = bdGuid(safe(function() return it["UniqueServerID_37_C49AE0DA449ACAE3BE4633A263303B68"] end, nil) or {})
                local d = safe(function() return it["ItemInfo_25_937A083B4BD3D9B590E0A69C76A4F6F7"]["ItemID_28_01CA27D84AF7D1014D9E2E83894C1848"] end, nil)
                local nm = dnValid(d) and bdPath(d):match("([%w_]+)$") or "?"
                -- attachments (a gun's loader or magazine) live inside another item, skip them
                if (g.A ~= 0 or g.B ~= 0) and not nm:find("Loader") and not nm:find("Mag") and not nm:find("Scope") and not nm:find("Sight")
                   and not (exclude and exclude[nm]) then
                    last = { g = g, name = nm }
                    if dnValid(d) and dnValid(safe(function() return d.BuildActorClass end, nil)) then return last end
                end
            end
        end
        return last
    end
    A.pkNear = function(l, r)
        local out = {}
        for _, a in ipairs(A.groundPickups()) do
            local al = safe(function() return a:K2_GetActorLocation() end, nil)
            if al and l and (al.X - l.X)^2 + (al.Y - l.Y)^2 < r * r then out[#out + 1] = a end
        end
        return out
    end
    -- dev: list the SteamCore functions a Steam join would use, with their
    -- class paths and parameters, plus any live SteamCore subsystem objects
    A.steamProbe = function()
        local want = { GetSteamID = 1, GetSteamID_Pure = 1, SetRichPresence = 1, ClearRichPresence = 1,
            GetFriendRichPresence = 1, RequestFriendRichPresence = 1, GetFriendCount = 1, GetFriendByIndex = 1,
            GetFriendPersonaName = 1, GetPersonaName = 1, ActivateGameOverlayInviteDialogConnectString = 1,
            ActivateGameOverlayInvitedialog = 1, GetLaunchCommandLine = 1, MakeSteamID = 1, GetSteamIdFromPlayerState = 1,
            CreateLobby = 1, JoinLobby = 1, SetLobbyData = 1, GetLobbyData = 1, GetLobbyOwner = 1 }
        local found, insts = {}, {}
        ForEachUObject(function(o)
            local fn = safe(function() return o:GetFullName() end, "") or ""
            if fn:find("/Script/SteamCore", 1, true) then
                if fn:sub(1, 9) == "Function " then
                    local name = fn:match(":([%w_]+)$")
                    if name and want[name] then found[#found + 1] = fn:sub(10) end
                elseif not fn:find("Default__", 1, true) and not fn:find("^Class ") and not fn:find("^Script") then
                    if #insts < 40 then insts[#insts + 1] = fn end
                end
            end
        end)
        table.sort(found)
        for _, f in ipairs(found) do alog("STEAMFN " .. f .. " (" .. PR.sig(f) .. ")") end
        alog(("STEAM probe: %d functions; SteamCore objects: %s"):format(#found, table.concat(insts, " | "):sub(1, 1500)))
    end
    -- Real key presses for tests: Enhanced Input lets us inject an action the
    -- same way a key does, so the game's own handlers run (scripted calls to
    -- the interact functions skip part of the real path).
    A.IA = "/Game/Input/InventoryPlayerActions/"
    A.inputSub = function()
        for _, o in ipairs(safe(function() return FindAllOf("EnhancedInputLocalPlayerSubsystem") end, nil) or {}) do
            if dnValid(o) and not safe(function() return o:GetFullName() end, ""):find("Default__", 1, true) then return o end
        end
        return nil
    end
    A.press = function(ia, secs, tag)
        local act = safe(function() return StaticFindObject(A.IA .. ia .. "." .. ia) end, nil)
        if not dnValid(act) then act = safe(function() return LoadAsset(A.IA .. ia .. "." .. ia) end, nil) end
        local sub = A.inputSub()
        if not (dnValid(act) and dnValid(sub)) then
            alog(("INJ %s: action=%s subsystem=%s"):format(ia, tostring(dnValid(act)), tostring(dnValid(sub)))); return false
        end
        if not A.injSig then
            A.injSig = true
            local E = "/Script/EnhancedInput.EnhancedInputSubsystemInterface:"
            alog("INJ sig Start: " .. PR.sig(E .. "StartContinuousInputInjectionForAction"))
            alog("INJ sig Inject: " .. PR.sig(E .. "InjectInputForAction"))
        end
        -- FInputActionValue keeps its value in a field Lua can't fill, so use
        -- the vector form and repeat it every frame for as long as the key is held
        if not A.injSig2 then
            A.injSig2 = true
            alog("INJ sig Vector: " .. PR.sig("/Script/EnhancedInput.EnhancedInputSubsystemInterface:InjectInputVectorForAction"))
        end
        local want, n, okAny, lastErr = math.max(1, math.ceil(secs * 1000 / 16)), 0, false, nil
        local function once()
            local ok, err = pcall(function() sub:InjectInputVectorForAction(act, { X = 1.0, Y = 0.0, Z = 0.0 }, {}, {}) end)
            n = n + 1
            okAny = okAny or ok
            if not ok then lastErr = err end
        end
        once()
        gameLoop(16, function()
            if n >= want then
                alog(("INJ %s held %.1fs (%s): %d injections, ok=%s %s"):format(ia, secs, tag or "", n, tostring(okAny), tostring(lastErr or ""):sub(1, 100)))
                return true
            end
            once()
        end)
        local ok = true
        return ok
    end
    -- turn the local camera at an actor (host also steps next to it first)
    A.faceActor = function(a, step, zoff)
        local pc, me = UEHelpers.GetPlayerController(), myPawn()
        local l = safe(function() return a:K2_GetActorLocation() end, nil)
        if l and zoff then l = { X = l.X, Y = l.Y, Z = l.Z + zoff } end
        local ml = safe(function() return me:K2_GetActorLocation() end, nil)
        if not (l and ml) then return false end
        local d0 = math.sqrt((l.X - ml.X)^2 + (l.Y - ml.Y)^2)
        if step and d0 > 160 then
            local dest = { X = l.X + (ml.X - l.X) / d0 * 140, Y = l.Y + (ml.Y - l.Y) / d0 * 140, Z = ml.Z }
            pcall(function() me:K2_TeleportTo(dest, me:K2_GetActorRotation()) end)
            ml = safe(function() return me:K2_GetActorLocation() end, ml)
        end
        local cam = safe(function() return pc.PlayerCameraManager:GetCameraLocation() end, nil) or { X = ml.X, Y = ml.Y, Z = ml.Z + 70 }
        local yaw = math.deg(math.atan(l.Y - cam.Y, l.X - cam.X))
        local pitch = math.deg(math.atan(l.Z - cam.Z, math.sqrt((l.X - cam.X)^2 + (l.Y - cam.Y)^2)))
        return pcall(function() pc:SetControlRotation({ Pitch = pitch, Yaw = yaw, Roll = 0.0 }) end)
    end
    -- dev: every loaded function whose name matches one of the patterns
    A.fnProbe = function(pats, tag)
        local found = {}
        ForEachUObject(function(o)
            local fn = safe(function() return o:GetFullName() end, "") or ""
            if fn:sub(1, 9) == "Function " then
                local low = fn:lower()
                for _, p in ipairs(pats) do
                    if low:find(p, 1, true) then found[#found + 1] = fn:sub(10); break end
                end
            end
        end)
        table.sort(found)
        alog(("FNPROBE %s: %d functions"):format(tag or "", #found))
        for i = 1, math.min(#found, 40) do alog("FNPROBE " .. found[i] .. " (" .. PR.sig(found[i]) .. ")") end
    end
    -- dev (file command "lootprobe", run while a loot window is open): find the
    -- Loot All handler and trace every item move and its reply, to see why a
    -- joiner's Loot All only moves one item per press
    A.cmdLootProbe = function()
        if A.ltHooked then alog("LT: already tracing"); return end
        A.ltHooked = true
        local J = "/Game/JigSInventory/Jigsaw/Components/BP_JigComponent.BP_JigComponent_C:"
        local n = 0
        for _, f in ipairs({ "SERVER_RequestMoveItemToAnotherComp", "CLIENT_MoveItemToIndex", "CLIENT_MoveToIndexFailed",
                             "MC_MoveItemToIndex", "MC_ItemRemoved", "CLIENT_ItemRemoved", "CLIENT_NewItemAdded", "MC_NewItemAdded",
                             "CLIENT_AddNewItem", "MC_AddNewItem", "CLIENT_ContainerDataResponse", "SERVER_RequestData",
                             "CLIENT_SwapContainersResponse", "CLIENT_UpdateCounts", "MC_UpdateCounts" }) do
            if dnValid(safe(function() return StaticFindObject(J .. f) end, nil)) then
                local ok = pcall(RegisterHook, J .. f, function(ctx)
                    local who = safe(function() return className(ctx:get():GetOwner()) end, "?")
                    alog(("LT %s on %s"):format(f, who))
                end)
                if ok then n = n + 1 end
            end
        end
        -- (walking every object to find the Loot All handler froze the game
        -- ~2 s; it lives in W_LootContainerUI_C under no "lootall" name)
        alog("LT sig MoveToIndexFailed: " .. PR.sig(J .. "CLIENT_MoveToIndexFailed"))
        alog("LT sig MoveItemToAnotherComp: " .. PR.sig(J .. "SERVER_RequestMoveItemToAnotherComp"))
        -- what each move asks for (host side: the RPC arrives)
        pcall(RegisterHook, J .. "SERVER_RequestMoveItemToAnotherComp", function(ctx, from, to, uid, rot, idx, cont)
            local function o(v) local x = safe(function() return v:get() end, nil); return className(x) end
            local g = bdGuid(safe(function() return uid:get() end, nil) or {})
            local ci = safe(function() return cont:get() end, nil)
            local cs = {}
            pcall(function() ci:GetStruct():ForEachProperty(function(pr) local nm = pr:GetFName():ToString(); cs[#cs + 1] = nm:match("^([%a]+)") .. "=" .. tostring(safe(function() return ci[nm] end, "?")) end) end)
            alog(("LT move %s -> %s item %d index %s container {%s}"):format(o(from), o(to), g.A, tostring(safe(function() return idx:get() end, "?")), table.concat(cs, ",")))
        end)
        pcall(RegisterHook, J .. "CLIENT_MoveToIndexFailed", function(ctx, a1, a2, a3)
            local function v(x) local y = safe(function() return x:get() end, nil); if type(y) == "userdata" then return className(y) end return tostring(y) end
            alog(("LT failed reply: %s %s %s"):format(v(a1), v(a2), v(a3)))
        end)
        alog(("LT: tracing %d functions - press Loot All now"):format(n))
    end
    -- dev: keep the local camera on A.aimAt (tests set it; file command
    -- "aimoff" stops it), so a real key held by hand hits the right thing
    gameLoop(100, function()
        if A.aimAt and dnValid(A.aimAt) then pcall(A.faceActor, A.aimAt, false, 60) end
    end)
    -- loot test: switch the Loot All trace on by itself as soon as the loot
    -- window's code has loaded (it loads the first time a window opens)
    A.ltAuto = function()
        if A.ltHooked then return end
        A.ltN = (A.ltN or 0) + 1
        if A.ltN % 3 ~= 0 then return end
        local hit = false
        ForEachUObject(function(o)
            if hit then return end
            local fn = safe(function() return o:GetFullName() end, "") or ""
            if fn:sub(1, 9) == "Function " and fn:lower():find("lootall", 1, true) then hit = true end
        end)
        if hit then alog("LT: loot window code is loaded - tracing"); pcall(A.cmdLootProbe) end
    end
    -- Steam helpers (SteamCore is linked into the game). Its classes are
    -- either subsystems (find the live instance) or static libraries (call the
    -- class default object); try the instance first.
    A.steamObj = function(cls)
        for _, o in ipairs(safe(function() return FindAllOf(cls) end, nil) or {}) do
            if dnValid(o) and not safe(function() return o:GetFullName() end, ""):find("Default__", 1, true)
               and safe(function() return o:GetFullName() end, ""):find("/Script/SteamCore", 1, true) == nil then return o end
        end
        return safe(function() return StaticFindObject("/Script/SteamCore.Default__" .. cls) end, nil)
    end
    -- Steam joining. SteamCore's Steam-id struct has no fields Lua can see,
    -- so anything that takes a Steam id comes through blank. What works: the
    -- host's own id from Steam's loginusers.vdf, rich presence (plain
    -- strings) and the invite dialog with a connect string. A friend who
    -- clicks Join Game or accepts the invite gets their game started with
    -- "+sdmpjoin=steam.<id>", which boot() picks up. Steam's own P2P relay
    -- carries the game (SteamSocketsNetDriver), so no port forwarding.
    A.steamUp = function()
        local fr = A.steamObj("Friends")
        local n = dnValid(fr) and safe(function() return fr:GetPersonaName():ToString() end, "") or ""
        return #n > 0, n
    end
    A.mySteamId = function()
        if A.steamId64 then return A.steamId64 end
        local up, persona = A.steamUp()
        if not up then return nil, "Steam isn't running for this game (start it from Steam)" end
        local roots = {}
        local lib = pjDir():match("^(.-)[/\\][Ss]team[Aa]pps[/\\]")
        if lib then roots[#roots + 1] = lib end
        roots[#roots + 1] = "C:\\Program Files (x86)\\Steam"
        roots[#roots + 1] = "C:\\Program Files\\Steam"
        for _, root in ipairs(roots) do
            local f = io.open(root .. "\\config\\loginusers.vdf", "r")
            if f then
                local txt = f:read("*a") or ""
                f:close()
                local byName, recent
                for id, body in txt:gmatch('"(7656119%d+)"%s*(%b{})') do
                    if body:match('"PersonaName"%s*"([^"]*)"') == persona then byName = id end
                    if body:match('"MostRecent"%s*"1"') then recent = id end
                end
                if byName or recent then A.steamId64 = byName or recent; return A.steamId64 end
            end
        end
        return nil, "couldn't find your Steam id in loginusers.vdf"
    end
    A.steamHost = function()
        local id, why = A.mySteamId()
        if not id then alog("STEAM: can't host over Steam - " .. tostring(why)); return false end
        local fr = A.steamObj("Friends")
        A.steamConnect = "+sdmpjoin=steam." .. id
        local ok1 = safe(function() return fr:SetRichPresence("connect", A.steamConnect) end, false)
        local ok2 = safe(function() return fr:SetRichPresence("status", "Hosting co-op") end, false)
        alog(("STEAM: hosting as Steam id ...%s, Join Game on -> %s %s"):format(id:sub(-4), tostring(ok1), tostring(ok2)))
        return ok1 == true
    end
    A.steamInvite = function()
        if A.role ~= "host" or not A.steamConnect then log("SDMP: F9 invites friends while you host over Steam"); return end
        local fr = A.steamObj("Friends")
        local ok = pcall(function() fr:ActivateGameOverlayInviteDialogConnectString(A.steamConnect) end)
        log("STEAM: invite dialog -> " .. tostring(ok))
    end
    A.steamProbe2 = function()
        local fr, us = A.steamObj("Friends"), A.steamObj("User")
        alog(("STEAM2 Friends=%s User=%s"):format(dnValid(fr) and fr:GetFullName() or "none", dnValid(us) and us:GetFullName() or "none"))
        local function str(v) return safe(function() return v:ToString() end, nil) or tostring(v) end
        local ok, id = pcall(function() return us:GetSteamID() end)
        local keys = {}
        if type(id) == "table" then for k, v in pairs(id) do keys[#keys + 1] = tostring(k) .. "=" .. type(v) end end
        alog(("STEAM2 GetSteamID -> %s %s {%s}"):format(tostring(ok), type(id), table.concat(keys, ",")))
        A.myId = id
        local pn = str(safe(function() return fr:GetPersonaName() end, ""))
        alog(("STEAM2 persona name length %d"):format(#(pn or "")))
        local ok1, r1 = pcall(function() return fr:SetRichPresence("status", "Testing co-op") end)
        local ok1b, r1b = pcall(function() return fr:SetRichPresence("sdmp_host", "test") end)
        local ok2, r2 = pcall(function() return fr:GetFriendRichPresence(id, "sdmp_host") end)
        alog(("STEAM2 rich presence status -> %s %s, sdmp_host -> %s %s; read back on self -> %s '%s'"):format(
            tostring(ok1), tostring(r1), tostring(ok1b), tostring(r1b), tostring(ok2), str(r2)))
        pcall(function() fr:ClearRichPresence() end)
        for _, flags in ipairs({ { 3 }, { 11 } }) do
            local okc, n = pcall(function() return fr:GetFriendCount(flags) end)
            alog(("STEAM2 GetFriendCount({%s}) -> %s %s"):format(table.concat(flags, ","), tostring(okc), tostring(n)))
        end
        local eng = UEHelpers.GetEngine()
        local defs = safe(function() return eng.NetDriverDefinitions end, nil)
        for i = 1, (defs and #defs or 0) do
            alog(("STEAM2 net driver %s = %s (fallback %s)"):format(
                tostring(safe(function() return defs[i].DefName:ToString() end, "?")),
                tostring(safe(function() return defs[i].DriverClassName:ToString() end, "?")),
                tostring(safe(function() return defs[i].DriverClassNameFallback:ToString() end, "?"))))
        end
    end
    -- Steam test (game started through Steam): can an id struct survive a trip
    -- through Lua, does rich presence work, and does the host listen on Steam
    A.steamProbe3 = function()
        local function str(v) return safe(function() return v:ToString() end, nil) or tostring(v) end
        local fr, us = A.steamObj("Friends"), A.steamObj("User")
        local su = safe(function() return StaticFindObject("/Script/SteamCore.Default__SteamUtilities") end, nil)
        alog(("STEAM3 objects: friends=%s user=%s utilities=%s"):format(tostring(dnValid(fr)), tostring(dnValid(us)), tostring(dnValid(su))))
        alog("STEAM3 persona name length " .. #(str(safe(function() return fr:GetPersonaName() end, "")) or ""))
        local id = safe(function() return us:GetSteamID() end, nil)
        local keys = {}
        if type(id) == "table" then for k in pairs(id) do keys[#keys + 1] = tostring(k) end end
        alog(("STEAM3 GetSteamID -> %s {%s}"):format(type(id), table.concat(keys, ",")))
        pcall(function()
            local st = StaticFindObject("/Script/SteamCore.SteamID")
            local f = {}
            st:ForEachProperty(function(pr) f[#f + 1] = pr:GetFName():ToString() .. ":" .. pr:GetClass():GetFName():ToString() end)
            alog("STEAM3 FSteamID reflected fields: " .. (#f > 0 and table.concat(f, ", ") or "none"))
        end)
        alog("STEAM3 BreakSteamID sig: " .. PR.sig("/Script/SteamCore.SteamUtilities:BreakSteamID"))
        local okb, br = pcall(function() return su:BreakSteamID(id) end)
        local bs = okb and str(br) or nil
        alog(("STEAM3 BreakSteamID -> %s %s, digits=%d"):format(tostring(okb), type(br), bs and #(bs:gsub("%D", "")) or -1))
        local okr = safe(function() return fr:SetRichPresence("sdmp_test", "roundtrip") end, "err")
        alog("STEAM3 SetRichPresence -> " .. tostring(okr))
        local back1 = str(safe(function() return fr:GetFriendRichPresence(id, "sdmp_test") end, "err"))
        alog("STEAM3 read back through GetSteamID's struct -> '" .. tostring(back1) .. "'")
        if bs and #bs > 5 then
            local mk = safe(function() return su:MakeSteamID(bs) end, nil)
            local back2 = str(safe(function() return fr:GetFriendRichPresence(mk, "sdmp_test") end, "err"))
            alog("STEAM3 read back through MakeSteamID(BreakSteamID) -> '" .. tostring(back2) .. "'")
        end
        local nf = safe(function() return fr:GetFriendCount({ 3 }) end, -1)
        alog("STEAM3 friends: " .. tostring(nf))
        if (tonumber(nf) or 0) > 0 then
            local f0 = safe(function() return fr:GetFriendByIndex(0, { 3 }) end, nil)
            local nm = str(safe(function() return fr:GetFriendPersonaName(f0) end, ""))
            alog(("STEAM3 first friend's name through the struct: length %d"):format(#(nm or "")))
        end
        local sid, why = A.mySteamId()
        alog(("STEAM3 own Steam id from loginusers.vdf: %s"):format(sid and ("found, 17 digits=" .. tostring(#sid == 17) .. ", ends " .. sid:sub(-4)) or tostring(why)))
        local okH, hosted = pcall(A.steamHost)
        alog(("STEAM3 Join Game set up -> %s %s (%s)"):format(tostring(okH), tostring(hosted), tostring(A.steamConnect and A.steamConnect:gsub("%d%d%d%d%d%d%d%d%d%d%d%d%d", "...") or "-")))
        local nd = safe(function() return UEHelpers.GetWorld().NetDriver end, nil)
        alog("STEAM3 host net driver: " .. (dnValid(nd) and className(nd) or "none"))
    end
    -- dev, test runs only (-sdmpauto): "lua" file command runs the code in
    -- sdmp_lua.txt next to the mod, so probes don't need a game restart.
    -- The chunk gets A, CS, BD, PR, PJ, alog, safe, dnValid, className,
    -- myPawn, gameDelay, bdGuid, bdPath through its environment.
    -- dev (file command "client:menukey"): press a key on the joiner's leftover
    -- MainMenu level script twice, the way a player hammering keys while loading
    -- does, and check the sweep took the menus down and gave input back.
    A.cmdMenuKey = function()
        local lvl
        for _, l in ipairs(FindAllOf("MainMenu_C") or {}) do if dnValid(l) then lvl = l end end
        if not lvl then alog("MENU RESULT: INFO no MainMenu_C level script here"); return end
        for _ = 1, 2 do pcall(function() lvl:Event_KeyDown() end) end
        local function up()
            local n = 0
            for _, w in ipairs(safe(function() return FindAllOf("MenuWidget_C") end, nil) or {}) do
                if dnValid(w) and safe(function() return w:IsInViewport() end, false) then n = n + 1 end
            end
            return n
        end
        local n0 = up()
        gameDelay(2000, function()
            local pc = dnLocalPC()
            local n1, cur = up(), safe(function() return pc.bShowMouseCursor end, "?")
            alog(("MENU RESULT: menus after 2 key presses %d -> %d after 2s, mouse cursor %s -> %s"):format(n0, n1,
                tostring(cur), (n0 > 0 and n1 == 0 and cur == false) and "PASS" or "FAIL"))
        end)
    end
    -- every test: can the joiner click in the inventory, open the map, and does
    -- the game get the real condition of what they carry?
    gameLoop(1000, function()
        if not A.auto or A.role ~= "host" or not dnIsHost() then return end
        for _, p in ipairs(FindAllOf("BP_PlayerCharacter_C") or {}) do
            if dnValid(p) and not p:IsLocallyControlled() and dnValid(p.Controller) then
                local t = {}
                for _, it in ipairs(PJ.contents(p)) do t[#t + 1] = PJ.gkey(it.g) end
                t[#t + 1] = "end"   -- so the joiner can tell an empty list from a half-written file
                fwrite("sdmp_joiner_items.txt", table.concat(t, "\n"))
            end
        end
    end)
    A.gearCheck = function(last)
        local list = fread("sdmp_joiner_items.txt") or ""
        if not list:find("end", 1, true) and (A.gearWait or 0) < 20 then   -- the host is just writing it
            A.gearWait = (A.gearWait or 0) + 1
            gameDelay(300, function() A.gearCheck(last) end)
            return
        end
        A.gearWait = nil
        local me = myPawn()
        local hud, map, dur = "no HUD", "no map", "nothing with a condition"
        for _, w in ipairs(FindAllOf("BP_Ingame_C") or {}) do
            if dnValid(w) and w:IsInViewport() then local v = w:GetVisibility(); hud = (v == 3 or v == 4) and "ok" or "blocked (" .. tostring(v) .. ")" end
        end
        if dnValid(safe(function() return me.MinimapSystemComponent.MapWidget end, nil)) then map = "ok" end
        for _, w in ipairs(FindAllOf("JSI_Slot_C") or {}) do
            local d, m = nil, nil
            if dnValid(w) and not BD.oldSlot(me, w) then d, m = BD.slotDur(w) end
            if d and m and d > 0 and m > 0 and dur ~= "ok" then
                local o, r = {}, {}
                w:GetUniqueID(o)
                BD.durLast = nil
                me.BP_JigMultiplayer:GetDurability({ A = o.A, B = o.B, C = o.C, D = o.D }, r)
                -- the number our hook answered with (a call from Lua doesn't see it)
                local got = tonumber(BD.durLast) or -1
                dur = math.abs(got - d) < 1 and "ok" or ("game gets %.1f, inventory says %.1f"):format(got, d)
            end
        end
        -- everything on my screen has to be in the host's copy of my inventory
        -- and the other way round (the host writes its list every second)
        local host, mine, extra, missing, n = {}, {}, {}, 0, 0
        for k in list:gmatch("[^\r\n]+") do if k ~= "end" then host[k] = true end end
        for _, w in ipairs(FindAllOf("JSI_Slot_C") or {}) do
            local da = dnValid(w) and safe(function() return w.JigDataAsset end, nil)
            local cm = dnValid(da) and safe(function() return w.ContainerMother end, nil)
            local cn = dnValid(cm) and safe(function() return cm:GetFName():ToString() end, "") or ""
            local bag = cn:find("^C%u") or cn:find("^JSIContainer_")
            if cn ~= "" and (tonumber(w.ItemCount) or 0) > 0   -- 0 = removed, not cleaned up yet
               and not BD.oldSlot(me, w) then
                local o = {}
                w:GetUniqueID(o)
                local k = PJ.gkey(bdGuid(o))
                -- the magazine and round in a gun (MagContainer, ChamberContainer)
                -- are on the host's list too, but aren't bag items
                if not bag then if host[k] and not mine[k] then mine[k] = true; n = n + 1 end
                elseif not mine[k] then
                    mine[k] = true; n = n + 1
                    if not host[k] then extra[#extra + 1] = bdPath(da):match("([%w_]+)$") or "?" end
                end
            end
        end
        for k in pairs(host) do if not mine[k] then missing = missing + 1 end end
        local items = #extra == 0 and missing == 0 and ("ok (" .. n .. ")") or ("%d only on my screen (%s), %d only on the host"):format(#extra, table.concat(extra, " "), missing)
        local good = hud == "ok" and map == "ok" and (dur == "ok" or dur:find("^nothing")) and items:find("^ok")
        local line = ("clicks %s, map %s, weapon condition %s, items %s"):format(hud, map, dur, items)
        if not good and not last then gameDelay(4000, function() A.gearCheck(line) end); return end   -- may be mid-change
        if not good and hud == "no HUD" and n == 0 then line = "the game had closed before the second look, the first said: " .. last end
        alog(("GEAR RESULT(client): %s -> %s"):format(line, good and "PASS" or "FAIL"))
        if A.test ~= "loot" then fwrite("sdmp_cdone.txt", "1") end
    end
    A.cmdLua = function()
        if not (A.auto or A.dev) then alog("lua: only in test runs (-sdmpauto or -sdmpdev)"); return end
        local src = fread("sdmp_lua.txt")
        if not src or src == "" then alog("lua: sdmp_lua.txt is empty"); return end
        local env = setmetatable({ A = A, CS = CS, BD = BD, PR = PR, PJ = PJ, PK = PK, DN = DN, alog = alog, safe = safe, dnValid = dnValid,
            className = className, myPawn = myPawn, gameDelay = gameDelay, gameLoop = gameLoop, bdGuid = bdGuid, bdPath = bdPath }, { __index = _G })
        local fn, err = load(src, "sdmp_lua", "t", env)
        if not fn then alog("lua: compile error " .. tostring(err)); return end
        local ok, res = pcall(fn)
        alog("lua: " .. (ok and ("ok " .. tostring(res)) or ("error " .. tostring(res))):sub(1, 1500))
    end
    -- dev (file command "equipprobe"): hook every equip / slot / hotbar /
    -- fire / melee function on the player character, to see which ones a
    -- real key press runs on a joiner
    A.cmdEquipProbe = function()
        if A.eqHooked then alog("EQ: already tracing"); return end
        A.eqHooked = true
        local P = "/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C"
        local cls = StaticFindObject(P)
        local n, names = 0, {}
        cls:ForEachFunction(function(fn)
            local nm = fn:GetFName():ToString()
            local low = nm:lower()
            if (low:find("equip") or low:find("activeslot") or low:find("hotbar") or low:find("fire") or low:find("melee")
                or low:find("shoot") or low:find("attack") or low:find("weapon")) and not low:find("ubergraph") then
                names[#names + 1] = nm
                if pcall(RegisterHook, P .. ":" .. nm, function(ctx)
                    local me = safe(function() return ctx:get() end, nil)
                    A.eqCount = A.eqCount or {}
                    A.eqCount[nm] = (A.eqCount[nm] or 0) + 1
                    if A.eqCount[nm] <= 6 then
                        alog(("EQ %s (%s pawn) #%d"):format(nm, safe(function() return me:IsLocallyControlled() end, false) and "my" or "other", A.eqCount[nm]))
                    end
                end) then n = n + 1 end
            end
        end)
        alog(("EQ: hooked %d: %s"):format(n, table.concat(names, " "):sub(1, 1500)))
        alog("EQ sig SERVER_ChangeActiveSlot: " .. PR.sig(P .. ":SERVER_ChangeActiveSlot"))
        alog("EQ sig ServerFuncChangeActiveSlot: " .. PR.sig(P .. ":ServerFuncChangeActiveSlot"))
    end
    -- dev (file command "equipmelee"): ask the server to put the melee slot in hand
    A.cmdEquipMelee = function()
        local me = myPawn()
        for _, tag in ipairs({ "Jig.PlayerSlot.MeleeWeapon", "Jig.PlayerSlot.Melee" }) do
            local ok, err = pcall(function() me:SERVER_ChangeActiveSlot({ TagName = FName(tag) }) end)
            alog(("EQ: SERVER_ChangeActiveSlot(%s) -> %s %s"):format(tag, tostring(ok), tostring(err or ""):sub(1, 100)))
        end
        gameDelay(2000, function()
            local w = safe(function() return me:GetCurrentActiveWeapon() end, nil)
            alog("EQ: weapon in hand now: " .. (type(w) == "userdata" and className(w) or tostring(w)))
        end)
    end
    -- ------------------------------------------------------------- combat
    -- Network functions (RPCs) of a class and its parents, with direction.
    A.netFns = function(path)
        local cls = safe(function() return StaticFindObject(path) end, nil)
        if not dnValid(cls) then return nil end
        local out = {}
        local c, depth = cls, 0
        while dnValid(c) and depth < 6 do
            local cn = safe(function() return c:GetFName():ToString() end, "?")
            if cn:find("^Actor$") or cn:find("^Pawn$") or cn:find("^Character$") or cn:find("^Object$") then break end
            pcall(function() c:ForEachFunction(function(fn)
                local fl = safe(function() return fn:GetFunctionFlags() end, 0) or 0
                if fl & 0x40 ~= 0 then
                    local kind = (fl & 0x200000 ~= 0) and "server" or (fl & 0x1000000 ~= 0) and "client" or (fl & 0x4000 ~= 0) and "multicast" or "net"
                    out[#out + 1] = { name = fn:GetFName():ToString(), kind = kind, path = c:GetFullName():match("%s(%S+)$") .. ":" .. fn:GetFName():ToString(),
                                      reliable = fl & 0x80 ~= 0 }
                end
            end) end)
            c = safe(function() return c:GetSuperStruct() end, nil)
            depth = depth + 1
        end
        return out
    end
    A.CB_CLASSES = {
        "/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C",
        "/Game/Inventory/Items/Pickups/Weapons/Firearms/BP_FirearmPickup.BP_FirearmPickup_C",
        "/Game/Inventory/Items/Pickups/Weapons/Melee/BP_MeleePickup.BP_MeleePickup_C",
        "/Game/Inventory/Items/Other/Components/BP_WeaponsPickupComponent.BP_WeaponsPickupComponent_C",
        "/Game/AI/Zombies/BP_MasterZombie.BP_MasterZombie_C",
    }
    -- noisy every-frame RPCs: count them, don't log them
    A.CB_QUIET = { Grass = true, Svr_ReduceStamina = true, Client_UpdateStaminaUI = true, Svr_SetMovement = true, Svr_FlashlightRotation = true,
                   MC_FlashlightRotation = true, Svr_SetActorRotation = true, Svr_UpdateSpeed = true, MC_UpdateSpeed = true,
                   Client_UpdateHungerUI = true, Client_UpdateThirstUI = true, Client_UpdateHealthUI = true, Client_UpdateRadiationUI = true,
                   Client_UpdateOxygenUI = true, MC_AttachClothing = true }
    A.cbCount = {}
    A.cbHooks = function(tag)
        if A.cbHooked then return end
        A.cbHooked = true
        local n = 0
        for _, path in ipairs(A.CB_CLASSES) do
            local fns = A.netFns(path)
            if not fns then alog(("CB %s: %s not loaded"):format(tag, path:match("([%w_]+)$")))
            else
                local names = {}
                for _, f in ipairs(fns) do
                    names[#names + 1] = f.name .. "(" .. f.kind:sub(1, 1) .. (f.reliable and "R" or "") .. ")"
                    if not A.CB_QUIET[f.name] then
                        local ok = pcall(RegisterHook, f.path, function(ctx)
                            A.cbCount[f.name] = (A.cbCount[f.name] or 0) + 1
                            if A.cbCount[f.name] <= 4 then
                                local o = safe(function() return ctx:get() end, nil)
                                local own = dnValid(o) and safe(function() return o:GetOwner() end, nil)
                                alog(("CBRPC %s %s on %s (owner %s) #%d"):format(f.kind, f.name, className(o), className(own), A.cbCount[f.name]))
                            end
                        end)
                        if ok then n = n + 1 end
                    end
                end
                alog(("CB %s: %s rpcs: %s"):format(tag, path:match("([%w_]+)$"), table.concat(names, " ")))
            end
        end
        -- every damage call, both sides
        local function dmgLog(kind, damaged, dmg, causer, inst)
            local t = safe(function() return damaged:get() end, nil)
            local tn = className(t)
            if not (tn:find("Zombie") or tn:find("Player") or tn:find("Infected") or tn:find("Bandit")) then return end
            A.cbCount["dmg"] = (A.cbCount["dmg"] or 0) + 1
            if A.cbCount["dmg"] > 40 then return end
            local c = safe(function() return causer:get() end, nil)
            local i = safe(function() return inst:get() end, nil)
            local ic = dnValid(i) and safe(function() return i.Pawn end, nil)
            local function side(a) if not dnValid(a) then return "" end return safe(function() return a:IsLocallyControlled() end, false) and "(local)" or "(remote)" end
            alog(("CBDMG %s %s %.1f to %s, causer %s owner %s, instigator %s %s"):format(tag, kind,
                tonumber(safe(function() return dmg:get() end, -1)) or -1, tn, className(c),
                className(dnValid(c) and safe(function() return c:GetOwner() end, nil) or nil), className(ic), side(ic)))
        end
        pcall(RegisterHook, "/Script/Engine.GameplayStatics:ApplyDamage", function(ctx, damaged, dmg, inst, causer) pcall(dmgLog, "ApplyDamage", damaged, dmg, causer, inst) end)
        pcall(RegisterHook, "/Script/Engine.GameplayStatics:ApplyPointDamage", function(ctx, damaged, dmg, dir, hit, inst, causer) pcall(dmgLog, "ApplyPointDamage", damaged, dmg, causer, inst) end)
        pcall(RegisterHook, "/Script/Engine.GameplayStatics:ApplyRadialDamage", function(ctx) alog("CBDMG " .. tag .. " ApplyRadialDamage") end)
        -- (zombie Event_XP is gone since the 2026-11 update; XP shows in the CB RESULT line)
        alog(("CB %s: hooked %d rpcs + damage"):format(tag, n))
    end
    A.zHealth = function(zb)
        local dc = safe(function() return zb.DamageComponent end, nil)
        local h = dnValid(dc) and safe(function() return dc.CurrentHealth end, nil)
        local dead = safe(function() return zb["IsDead?"] end, nil)
        return tonumber(h) or -1, dead
    end
    A.xpOf = function(p)
        local lc = safe(function() return p.LevellingComponent end, nil)
        if not dnValid(lc) then lc = safe(function() return p.Controller.LevellingComponent end, nil) end
        return dnValid(lc) and (tonumber(safe(function() return lc.CurrentXP end, -1)) or -1) or -1,
               dnValid(lc) and (tonumber(safe(function() return lc.CurrentLevel end, -1)) or -1) or -1
    end
    A.cbTick = function()
        local z = A.ztest
        z.t = z.t + 1
        local cp, hp = z.p, myPawn()
        z.ph = z.ph or "wait"
        if z.t == 2 then
            pcall(A.cbHooks, "host")
            pcall(A.cmdEquipProbe)
            pcall(function() cp.bCanBeDamaged = false end)   -- the joiner mustn't die mid-test
        end
        local pid = PJ.idOf(cp)
        local loaded = A.settled(cp, pid)
        if z.ph == "wait" and z.t >= 12 and (loaded or z.t >= 60) then
            -- arm the joiner: the host stands next to it and drops its weapons and ammo.
            -- Only after the joiner's save has loaded - the load replaces whatever
            -- they picked up before it (and picking up mid-load emptied them once).
            local cl = cp:K2_GetActorLocation()
            pcall(function() hp:K2_TeleportTo({ X = cl.X + 150, Y = cl.Y, Z = cl.Z + 30 }, hp:K2_GetActorRotation()) end)
            local jig = hp.BP_JigMultiplayer
            local mc = safe(function() return jig.MainJigContainers end, nil)
            local drops = {}
            for i = 1, (mc and #mc or 0) do
                local items = safe(function() return mc[i]["ContainerItems_16_16E3D87B4C0AC5D6C9C861B96B5ABA8B"] end, nil)
                for j = 1, (items and #items or 0) do
                    local it = safe(function() return items[j]:get() end, nil) or items[j]
                    local d = safe(function() return it["ItemInfo_25_937A083B4BD3D9B590E0A69C76A4F6F7"]["ItemID_28_01CA27D84AF7D1014D9E2E83894C1848"] end, nil)
                    local path = dnValid(d) and bdPath(d) or ""
                    if (path:find("/Weapons/") or path:find("Ammo")) and not path:find("Loader") and not path:find("Mag") and #drops < 6 then
                        drops[#drops + 1] = { g = bdGuid(safe(function() return it["UniqueServerID_37_C49AE0DA449ACAE3BE4633A263303B68"] end, nil) or {}), name = path:match("([%w_]+)$") }
                    end
                end
            end
            for _, d in ipairs(drops) do pcall(function() jig:SERVER_RequestDropItem(d.g, 1, jig) end) end
            local names = {}
            for _, d in ipairs(drops) do names[#names + 1] = d.name end
            -- and fresh ones from the item classes, in case the host has none left
            local W = "/Game/Inventory/Items/Pickups/"
            for i, cp2 in ipairs({ W .. "Weapons/Melee/2Handed/BP_BaseballBatPickup.BP_BaseballBatPickup_C",
                                   W .. "Weapons/Firearms/Sidearm/BP_M9Pickup.BP_M9Pickup_C",
                                   W .. "Attachments/Ammo/BP_9mmAmmoPickup.BP_9mmAmmoPickup_C" }) do
                A.GIVE_CLS = cp2
                local a = A.pkSpawn(cp, 60 * i - 120, 90, true)
                names[#names + 1] = cp2:match("([%w_]+)$") .. (dnValid(a) and "(spawned)" or "(spawn failed)")
            end
            alog("CB: host drops for the joiner: " .. (#names > 0 and table.concat(names, ", ") or "nothing (no weapons)"))
            z.ph, z.tp = "arming", z.t
        elseif z.ph == "arming" and z.t == z.tp + 3 then
            fwrite("sdmp_phase.txt", "arm")
        elseif z.ph == "arming" and z.t >= z.tp + 14 then
            local cl = cp:K2_GetActorLocation()
            local best, bd = nil, 1e18
            for _, a in ipairs(safe(function() return FindAllOf("BP_MasterZombie_C") end, nil) or {}) do
                if dnValid(a) and not safe(function() return a["IsDead?"] end, false) then
                    local l = a:K2_GetActorLocation()
                    local d = (l.X - cl.X)^2 + (l.Y - cl.Y)^2
                    if d < bd then best, bd = a, d end
                end
            end
            if not best then alog("CB: no live zombie loaded"); z.ph, z.tp = "end", z.t; return end
            z.zb = best
            -- bring it in front of the joiner and hold it there
            local f = cp:GetActorForwardVector()
            z.spot = { X = cl.X + f.X * 150, Y = cl.Y + f.Y * 150, Z = cl.Z }
            pcall(function() best:K2_TeleportTo(z.spot, best:K2_GetActorRotation()) end)
            pcall(function() best.CustomTimeDilation = 0.001 end)
            z.h0 = A.zHealth(best)
            z.hx0, z.cx0 = A.xpOf(hp), A.xpOf(cp)
            alog(("CB: zombie %s (%.0f away) held in front of the joiner, health %.1f; XP host %.0f joiner %.0f")
                :format(className(best), math.sqrt(bd), z.h0, z.hx0, z.cx0))
            local l = best:K2_GetActorLocation()
            fwrite("sdmp_phase.txt", ("combat:%.0f,%.0f,%.0f"):format(l.X, l.Y, l.Z))
            z.ph, z.tp = "fighting", z.t
        elseif z.ph == "fighting" then
            if dnValid(z.zb) and z.spot then pcall(function() z.zb:K2_TeleportTo(z.spot, z.zb:K2_GetActorRotation()) end) end
            if (z.t - z.tp) % 4 == 0 then
                local h, dead = A.zHealth(z.zb)
                alog(("CB: zombie health %.1f dead=%s"):format(h, tostring(dead)))
            end
            if z.t == z.tp + 75 then
                local h, dead = A.zHealth(z.zb)
                local hx, cx = A.xpOf(hp), A.xpOf(cp)
                alog(("CB RESULT joiner hurts a zombie: health %.1f -> %.1f dead=%s -> %s"):format(z.h0, h, tostring(dead),
                    (h < z.h0 or dead == true or not dnValid(z.zb)) and "PASS" or "FAIL"))
                alog(("CB RESULT xp: host %.0f -> %.0f, joiner %.0f -> %.0f"):format(z.hx0, hx, z.cx0, cx))
                local c = {}
                for k, v in pairs(A.cbCount) do c[#c + 1] = k .. "=" .. v end
                table.sort(c)
                alog("CB host rpc counts: " .. table.concat(c, " "))
                z.ph, z.tp = "end", z.t
            end
        elseif z.ph == "end" and z.t == z.tp + 4 then
            alog("CB done")
            fwrite("sdmp_done.txt", "1")
        end
    end
    -- vehicle test: the host parks the nearest vehicle beside the joiner, the
    -- joiner gets in, "holds" W for 5 s (D for the last 2), lets go, gets out.
    -- PASS = the host's copy of the car moved while the joiner drove it and
    -- the joiner ended up back on foot next to it.
    A.vhTick = function()
        local z = A.ztest
        z.t = z.t + 1
        local cp = z.p
        z.ph = z.ph or "wait"
        if z.t == 2 then pcall(function() cp.bCanBeDamaged = false end) end
        local pid = PJ.idOf(cp)
        local loaded = A.settled(cp, pid)
        if z.ph == "wait" and z.t >= 12 and (loaded or z.t >= 60) then
            -- open ground: at some save spots the car was boxed in
            z.rot = { Pitch = 0, Yaw = 90, Roll = 0 }
            pcall(function() cp:K2_TeleportTo({ X = 92727, Y = 241197, Z = 1700 }, z.rot) end)
            pcall(function() local m = myPawn(); m.bCanBeDamaged = false; m:K2_TeleportTo({ X = 93100, Y = 240800, Z = 1700 }, z.rot) end)
            z.ph, z.tp = "moved", z.t
        elseif z.ph == "moved" and z.t == z.tp + 8 then
            local cl = cp:K2_GetActorLocation()
            local best, bd = nil, 1e18
            for _, v in ipairs(safe(function() return FindAllOf("BP_VehicleMaster_C") end, nil) or {}) do
                local l = dnValid(v) and safe(function() return v:K2_GetActorLocation() end, nil)
                if l then
                    local d = (l.X - cl.X)^2 + (l.Y - cl.Y)^2
                    if d < bd then best, bd = v, d end
                end
            end
            if not best then alog("VT: no vehicle loaded"); z.ph, z.tp = "end", z.t; return end
            local r = cp:GetActorRightVector()
            local side = A.vhSide or -1   -- left: the right side of the current save spot is blocked
            local spot = { X = cl.X + r.X * 400 * side, Y = cl.Y + r.Y * 400 * side, Z = cl.Z + 100 }
            pcall(function() best:K2_TeleportTo(spot, z.rot or cp:K2_GetActorRotation()) end)
            z.v = best
            alog(("VT: parked %s (was %.0f away) beside the joiner"):format(className(best), math.sqrt(bd)))
            z.ph, z.tp = "parked", z.t
        elseif z.ph == "parked" and z.t == z.tp + 4 then
            local l = z.v:K2_GetActorLocation()
            z.l0 = l
            fwrite("sdmp_phase.txt", ("veh:%.0f,%.0f,%.0f"):format(l.X, l.Y, l.Z))
            z.ph, z.tp = "driving", z.t
        elseif z.ph == "driving" then
            local seat = BD.vh.seat[cp:GetAddress()]
            if seat and not z.seated then z.seated, z.ls = true, z.v:K2_GetActorLocation() end
            if seat and z.seated and not z.seatD and z.t >= z.tp + 8 then
                local s = safe(function() return z.v.PlayerLocation:K2_GetComponentLocation() end, nil)
                local pl = cp:K2_GetActorLocation()
                z.seatD = s and math.sqrt((pl.X - s.X)^2 + (pl.Y - s.Y)^2 + (pl.Z - s.Z)^2) or -1
                local vl = z.v:K2_GetActorLocation()
                alog(("VT RESULT joiner sits in the driver seat: %.0f from the seat, %.0f above the car's origin -> %s"):format(z.seatD,
                    pl.Z - vl.Z, (z.seatD >= 0 and z.seatD < 50) and "PASS" or "FAIL"))
            end
            if seat == nil and z.seated and not z.out then z.out = true end
            if (z.t - z.tp) % 4 == 0 then
                local l = z.v:K2_GetActorLocation()
                local pl = cp:K2_GetActorLocation()
                local par = safe(function() return cp:GetAttachParentActor() end, nil)
                alog(("VT: car at %.0f,%.0f speed %.0f | joiner seated=%s attached=%s %.0f from car | inputs %d")
                    :format(l.X, l.Y, safe(function() return z.v:GetVelocity():Size() end, -1) or -1, tostring(seat ~= nil),
                        tostring(dnValid(par)), math.sqrt((pl.X - l.X)^2 + (pl.Y - l.Y)^2), BD.vh.inputs or 0))
            end
            if z.t == z.tp + 60 then
                local l = z.v:K2_GetActorLocation()
                local l0 = z.ls or z.l0
                local moved = math.sqrt((l.X - l0.X)^2 + (l.Y - l0.Y)^2)
                local pl = cp:K2_GetActorLocation()
                local near = math.sqrt((pl.X - l.X)^2 + (pl.Y - l.Y)^2)
                alog(("VT RESULT joiner drives: seated=%s, car moved %.0f, %d inputs -> %s"):format(tostring(z.seated == true), moved,
                    BD.vh.inputs or 0, (z.seated and moved > 500) and "PASS" or "FAIL"))
                alog(("VT RESULT joiner gets out: out=%s, %.0f from the car -> %s"):format(tostring(z.out == true), near,
                    (z.out and near < 800) and "PASS" or "FAIL"))
                z.ph, z.tp = "end", z.t
            end
        elseif z.ph == "end" and z.t == z.tp + 4 then
            alog("VT done")
            fwrite("sdmp_done.txt", "1")
        end
    end
    -- skills test: does a joiner take damage through its OWN Toughness, does
    -- the XP for it reach the joiner (not the host), does the tree sync
    A.skTick = function()
        local z = A.ztest
        z.t = z.t + 1
        local cp, hp = z.p, myPawn()
        z.ph = z.ph or "wait"
        if z.t == 2 then pcall(function() cp.bCanBeDamaged = false end) end
        local pid = PJ.idOf(cp)
        local loaded = A.settled(cp, pid)
        local gs = StaticFindObject("/Script/Engine.Default__GameplayStatics")
        local hpc = safe(function() return hp.Controller end, nil)
        local jpc = safe(function() return cp.Controller end, nil)
        local hs, js = PK.compOf(hpc, "PassiveSkillsComponent_C"), PK.compOf(jpc, "PassiveSkillsComponent_C")
        local function hit(n)
            pcall(function() cp.bCanBeDamaged = true end)
            local h0 = cp.MedicalComponent.Health
            pcall(function() gs:ApplyDamage(cp, n, nil, nil, nil) end)
            local h1 = cp.MedicalComponent.Health
            pcall(function() cp.MedicalComponent.Health = h0 end)
            pcall(function() cp.bCanBeDamaged = false end)
            return h0 - h1
        end
        if z.ph == "wait" and z.t >= 12 and ((loaded and PK.applied > 0) or z.t >= 60) then
            if not (hs and js) then alog("SK: can't find the passive skills components"); z.ph, z.tp = "end", z.t; return end
            z.jt = js.ToughnessMultiplier
            z.ht = hs.ToughnessMultiplier
            alog(("SK: %d joiner skill fields applied, redirects so far %d; toughness host %.2f joiner %.2f"):format(PK.applied, PK.redir, z.ht, z.jt))
            hs.ToughnessMultiplier = 0.25
            local took = hit(10.0)
            hs.ToughnessMultiplier = z.ht
            local want = 10.0 / (z.jt ~= 0 and z.jt or 1)
            alog(("SK RESULT joiner's own toughness: 10 dmg took %.2f (own %.2f, host's would be %.2f) -> %s"):format(took, want, 10.0 / 0.25,
                math.abs(took - want) < 0.6 and "PASS" or "FAIL"))
            z.hx0 = hs.CurrentToughessXP
            z.sent0 = PK.xpSent
            for _ = 1, 3 do hit(10.0) end
            z.ph, z.tp = "xp", z.t
        elseif z.ph == "xp" and z.t == z.tp + 2 then
            z.jx0 = js.CurrentToughessXP   -- after the host-side add, before the joiner's numbers come back
        elseif z.ph == "xp" and z.t == z.tp + 16 then
            alog(("SK RESULT toughness XP: host's own %.2f -> %.2f, %d XP message(s) sent down, joiner now %.2f -> %s"):format(z.hx0,
                hs.CurrentToughessXP, PK.xpSent - z.sent0, js.CurrentToughessXP,
                (math.abs(hs.CurrentToughessXP - z.hx0) < 0.01 and PK.xpSent > z.sent0) and "PASS" or "FAIL"))
            local tt = PK.compOf(jpc, "TechTreeComponent_C")
            alog("SK: joiner's tree on the host usable=" .. tostring(PK.treeOk(tt)) .. ", redirects " .. PK.redir)
            z.ph, z.tp = "end", z.t
        elseif z.ph == "end" and z.t == z.tp + 4 then
            alog("SK done")
            fwrite("sdmp_done.txt", "1")
        end
    end
    A.vhClient = function()
        if A.vc1 then return end
        local ph = fread("sdmp_phase.txt") or ""
        if not ph:find("^veh:") then return end
        A.vc1 = true
        local x, y, zz = ph:match("veh:(%-?%d+),(%-?%d+),(%-?%d+)")
        local at = { X = tonumber(x), Y = tonumber(y), Z = tonumber(zz) }
        local v = nearestActor(safe(function() return FindAllOf("BP_VehicleMaster_C") end, nil), at)
        local me = myPawn()
        if not dnValid(v) then alog("VT(client): can't see the car"); return end
        A.aimAt = v
        -- the way F does it first; straight to the get-in function if that didn't
        local ok = pcall(function() v:OnExecuteInteract(me, { TagName = FName("Jig.InteractOptions.Option1") }) end)
        alog("VT(client): interact with " .. className(v) .. " -> " .. tostring(ok))
        gameDelay(1500, function()
            A.aimAt = nil
            if not BD.vh.mine then
                local ok2, e2 = pcall(function() v:Interact_GetInVehicle() end)
                alog("VT(client): interact didn't seat me - Interact_GetInVehicle -> " .. tostring(ok2) .. " " .. tostring(e2 or ""):sub(1, 100))
            end
            local t0 = os.clock()
            gameLoop(50, function()
                local s = os.clock() - t0
                if s < 5 then
                    BD.vh.keys.MoveForward = os.clock()
                    if s > 3 then BD.vh.keys.MoveRight = os.clock() end
                    return false
                end
                return true
            end)
            gameDelay(8000, function()
                local l = safe(function() return v:K2_GetActorLocation() end, at)
                alog(("VT(client): car moved %.0f on my screen - getting out"):format(math.sqrt((l.X - at.X)^2 + (l.Y - at.Y)^2)))
                -- the game refuses while the car rolls: try again, like a player would
                for k = 0, 5 do
                    gameDelay(10 + k * 2500, function()
                        if k > 0 and not BD.vh.mine then return end
                        local ok3, e3 = pcall(function() v:ExitVehicle({}) end)
                        alog("VT(client): ExitVehicle -> " .. tostring(ok3) .. " " .. tostring(e3 or ""):sub(1, 100))
                    end)
                end
            end)
        end)
    end
    -- joiner: try every way the game might start an attack, 4 s apart
    A.cbClient = function()
        local ph = fread("sdmp_phase.txt") or ""
        if A.cc1 then return end
        if not A.cbHooked then pcall(A.cbHooks, "client"); pcall(A.cmdEquipProbe) end
        if ph == "arm" and not A.ccArm then
            A.ccArm = true
            local me = myPawn()
            local list = A.pkNear(me:K2_GetActorLocation(), 500)
            alog(("CB(client): %d items on the ground by me - picking them up"):format(#list))
            local tag = { TagName = FName("Jig.InteractOptions.Option1") }
            for i, a in ipairs(list) do
                gameDelay(i * 800, function()
                    local ok = pcall(function() a:OnExecuteInteract(me, tag) end)
                    alog(("CB(client): pick up %s -> %s"):format(className(a), tostring(ok)))
                end)
            end
            gameDelay(#list * 800 + 1500, function()
                local w = safe(function() return me:GetCurrentActiveWeapon() end, nil)
                alog("CB(client): armed, weapon in hand: " .. (type(w) == "userdata" and className(w) or tostring(w)))
            end)
            return
        end
        if not ph:find("^combat:") then return end
        A.cc1 = true
        local me = myPawn()
        local x, y, zz = ph:match("combat:(%-?%d+),(%-?%d+),(%-?%d+)")
        local zl = { X = tonumber(x), Y = tonumber(y), Z = tonumber(zz) + 60 }
        local P = "/Game/Blueprints/BP_PlayerCharacter.BP_PlayerCharacter_C:"
        for _, f in ipairs({ "Event_Fire", "Local_StartShooting", "Local_StopShooting", "EquipMelee", "ServerFuncChangeActiveSlot",
                             "GetCurrentActiveWeapon", "Svr_WeaponShove", "Svr_Montage", "Svr_UpdateCombatState", "Event_MeleeAim" }) do
            alog("CB(client) sig " .. f .. ": " .. PR.sig(P .. f))
        end
        local w = safe(function() return me:GetCurrentActiveWeapon() end, nil)
        alog("CB(client) active weapon: " .. tostring(type(w) == "userdata" and className(w) or w))
        local function face()
            local pc = UEHelpers.GetPlayerController()
            local cam = safe(function() return pc.PlayerCameraManager:GetCameraLocation() end, nil) or me:K2_GetActorLocation()
            local yaw = math.deg(math.atan(zl.Y - cam.Y, zl.X - cam.X))
            local pitch = math.deg(math.atan(zl.Z - cam.Z, math.sqrt((zl.X - cam.X)^2 + (zl.Y - cam.Y)^2)))
            pcall(function() pc:SetControlRotation({ Pitch = pitch, Yaw = yaw, Roll = 0.0 }) end)
        end
        -- keep the camera on the zombie, so clicks made by hand land too
        A.aimAt = nearestActor(safe(function() return FindAllOf("BP_MasterZombie_C") end, nil), zl)
        alog("CB(client) aiming at " .. className(A.aimAt))
        local function weapon()
            local w = safe(function() return me:GetCurrentActiveWeapon() end, nil)
            return type(w) == "userdata" and className(w) or tostring(w)
        end
        local tries = {
            { "EquipMelee", function() me:EquipMelee() end },
            { "Event_Fire (melee in hand?)", function() me:Event_Fire() end },
            { "Event_Fire again", function() me:Event_Fire() end },
            { "Event_MeleeAim + Event_Fire", function() me:Event_MeleeAim(); me:Event_Fire() end },
        }
        for i, tr in ipairs(tries) do
            gameDelay(1000 + (i - 1) * 4500, function()
                face()
                local ok, err = pcall(tr[2])
                alog(("CB(client) try %s -> %s %s (weapon in hand: %s)"):format(tr[1], tostring(ok), tostring(err or ""):sub(1, 120), weapon()))
                if tr[3] then gameDelay(1200, function() pcall(tr[3]) end) end
            end)
        end
        for _, ms in ipairs({ 20000, 70000 }) do
            gameDelay(ms, function()
                local c = {}
                for k, v in pairs(A.cbCount) do c[#c + 1] = k .. "=" .. v end
                table.sort(c)
                alog("CB(client) rpc counts: " .. table.concat(c, " ") .. " | weapon in hand: " .. weapon())
            end)
        end
    end
    -- newest pickup near l that wasn't in the before-list
    A.pkNew = function(l, before)
        local seen = {}
        for _, x in ipairs(before or {}) do seen[safe(function() return x:GetAddress() end, 0)] = true end
        local hl = safe(function() return myPawn():K2_GetActorLocation() end, nil)
        local found
        for _, x in ipairs(A.groundPickups()) do
            if not seen[safe(function() return x:GetAddress() end, 0)] then
                local xl = x:K2_GetActorLocation()
                local function dist(p) return p and math.sqrt((xl.X - p.X)^2 + (xl.Y - p.Y)^2) or -1 end
                alog(("PICK new ground item %s: %.0f from the joiner, %.0f from the host"):format(className(x), dist(l), dist(hl)))
                found = found or x
            end
        end
        return found
    end
    A.pkTick = function()
        local z = A.ztest
        z.t = z.t + 1
        local cp, hp = z.p, myPawn()
        local tag = { TagName = FName("Jig.InteractOptions.Option1") }
        z.ph = z.ph or "wait"
        if z.t == 3 then
            pcall(A.pkHooks)
        end
        local function pieces(p)
            local n = 0
            for _, it in ipairs(PJ.contents(p) or {}) do n = n + (tonumber(it.n) or 1) end
            return n
        end
        if z.ph == "wait" and A.settled(cp, PJ.idOf(cp)) then z.setT = z.setT or z.t end
        if z.ph == "wait" and z.t >= 8 and z.t >= (z.giveUntil or 0) and (z.t >= 45 or (z.setT and z.t >= z.setT + 5)) then
            -- the joiner's saved inventory arrives ~8-15 s after its body
            if PJ.itemCount(cp) > 3 or z.t >= 45 then
                local u = A.pkUidOf(cp)
                if not u and not z.gave then
                    -- an earlier test (downed) can leave the test joiner empty-handed:
                    -- hand it a campfire kit and try again
                    z.gave = true; z.giveUntil = z.t + 6
                    alog("PICK: joiner has nothing to drop, giving it a campfire kit first")
                    pcall(A.cmdGive)
                    return
                end
                if not u then alog("PICK: joiner has no item to drop"); z.ph = "end"; z.tp = z.t; return end
                z.before = A.groundPickups("before drop")
                z.d0 = PJ.itemCount(cp)
                z.dropName = u.name
                alog(("PICK: joiner drops %s; %d items, %d ground items near it"):format(u.name, z.d0, #z.before))
                fwrite("sdmp_phase.txt", ("drop:%d,%d,%d,%d"):format(u.g.A, u.g.B, u.g.C, u.g.D))
                z.ph, z.tp = "dropped", z.t
            end
        elseif z.ph == "dropped" and z.t == z.tp + 6 then
            A.groundPickups("after drop")
            z.dk = A.pkNew(cp:K2_GetActorLocation(), z.before)
            z.d1 = PJ.itemCount(cp)
            alog(("PICK RESULT joiner drop lands on the host: joiner items %d -> %d, new ground item %s -> %s"):format(
                z.d0, z.d1, z.dk and (className(z.dk) .. "{" .. A.pkState(z.dk) .. "}") or "none", z.dk and "PASS" or "FAIL"))
            -- give the joiner something to pick up: the host steps next to it and drops one of its own items
            local cl = cp:K2_GetActorLocation()
            pcall(function() hp:K2_TeleportTo({ X = cl.X + 200, Y = cl.Y, Z = cl.Z + 30 }, hp:K2_GetActorRotation()) end)
            z.before2 = A.groundPickups()
            local ex = A.pkNames(cp)
            if z.dropName then ex[z.dropName] = true end
            -- a joiner who has it all already: rags stack, a second knife needs free pockets
            local u = A.pkUidOf(hp, ex) or A.pkUidOf(hp, { DA_Knife = true }) or A.pkUidOf(hp)
            if u then
                local jig = hp.BP_JigMultiplayer
                alog(("PICK: host drops %s next to the joiner -> %s"):format(u.name, tostring(pcall(function() jig:SERVER_RequestDropItem(u.g, 1, jig) end))))
            end
            z.ph, z.tp = "hostgift", z.t
        elseif z.ph == "hostgift" and z.t == z.tp + 4 then
            z.dk = A.pkNew(cp:K2_GetActorLocation(), z.before2)
            z.d1 = pieces(cp)
            if not z.dk then alog("PICK: the host's drop didn't land either"); z.ph = "end"; z.tp = z.t; return end
            local l = z.dk:K2_GetActorLocation()
            alog("PICK: item for the joiner: " .. className(z.dk) .. " " .. A.pkState(z.dk))
            fwrite("sdmp_phase.txt", ("pick1:%.0f,%.0f,%.0f"):format(l.X, l.Y, l.Z))
            z.ph, z.tp = "picking", z.t
        elseif z.ph == "picking" and z.t == z.tp + 8 then
            local n = pieces(cp)
            local dl = dnValid(z.dk) and safe(function() return z.dk:K2_GetActorLocation() end, nil)
            local cl0 = cp:K2_GetActorLocation()
            -- a picked-up weapon is worn on the body, so it stays visible but attached
            local worn = dnValid(z.dk) and dnValid(safe(function() return z.dk:GetAttachParentActor() end, nil))
            local left = dl and not worn and not safe(function() return z.dk.bHidden end, true) and (dl.X - cl0.X)^2 + (dl.Y - cl0.Y)^2 < 5000 * 5000
            alog(("PICK RESULT joiner picks it back up: joiner items %d -> %d, item on the host's ground after: %s -> %s"):format(
                z.d1, n, left and A.pkState(z.dk) or "gone", (n > z.d1 and not left) and "PASS" or "FAIL"))
            -- now what the host's own pickup does to a really dropped item
            local u = A.pkUidOf(hp)
            z.hbefore = A.groundPickups()
            z.h0 = PJ.itemCount(hp)
            if u then
                local jig = hp.BP_JigMultiplayer
                local ok = pcall(function() jig:SERVER_RequestDropItem(u.g, 1, jig) end)
                alog(("PICK: host drops %s -> %s"):format(u.name, tostring(ok)))
            end
            z.ph, z.tp = "hostdrop", z.t
        elseif z.ph == "hostdrop" and z.t == z.tp + 4 then
            z.hk = A.pkNew(hp:K2_GetActorLocation(), z.hbefore)
            z.h1 = PJ.itemCount(hp)
            alog(("PICK: host's drop: items %d -> %d, item %s"):format(z.h0, z.h1, z.hk and A.pkState(z.hk) or "none"))
            if z.hk then
                local l = z.hk:K2_GetActorLocation()
                fwrite("sdmp_phase.txt", ("see:%.0f,%.0f,%.0f"):format(l.X, l.Y, l.Z))
                alog("PICK host faces its drop -> " .. tostring(A.faceActor(z.hk, true)))
                gameDelay(400, function() A.press("IA_Interact", 0.3, "host pick up") end)
            end
        elseif z.ph == "hostdrop" and z.t == z.tp + 9 then
            local hl0 = dnValid(z.hk) and safe(function() return z.hk:K2_GetActorLocation() end, nil)
            local left = hl0 and not safe(function() return z.hk.bHidden end, true) and (hl0.X - hp:K2_GetActorLocation().X)^2 < 5000 * 5000
            alog(("PICK RESULT host picks up its own drop: host items %d -> %d, item after: %s"):format(
                z.h1 or -1, PJ.itemCount(hp), left and A.pkState(z.hk) or "gone"))
            z.ph, z.tp = "end", z.t
        elseif z.ph == "end" and z.t == z.tp + 3 then
            alog("PICK done")
            fwrite("sdmp_done.txt", "1")
        end
    end
    A.pkClient = function()
        local ph = fread("sdmp_phase.txt") or ""
        local me = myPawn()
        local tag = { TagName = FName("Jig.InteractOptions.Option1") }
        local function at(s)
            local x, y, zz = s:match(":(%-?%d+),(%-?%d+),(%-?%d+)")
            return x and { X = tonumber(x), Y = tonumber(y), Z = tonumber(zz) }
        end
        if ph:find("^drop:") and not A.pc2 then
            A.pc2 = true
            pcall(A.pkHooks)
            local ga, gb, gc, gd = ph:match("drop:(%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+)")
            local jig = me.BP_JigMultiplayer
            -- the way the menu's Drop does it; the bare server request leaves a ghost in the slot
            local want = PJ.gkey({ A = tonumber(ga), B = tonumber(gb), C = tonumber(gc), D = tonumber(gd) })
            local ok, err = false, "item not on my screen"
            for _, w in ipairs(FindAllOf("JSI_Slot_C") or {}) do
                local da = dnValid(w) and safe(function() return w.JigDataAsset end, nil)
                local cm = dnValid(da) and safe(function() return w.ContainerMother end, nil)
                -- not the hotbar's copy: dropping that one does nothing
                if not ok and dnValid(cm) and not cm:GetFullName():find("BP_Ingame_C") and (tonumber(w.ItemCount) or 0) > 0 and not BD.oldSlot(me, w) then
                    local o = {}
                    w:GetUniqueID(o)
                    if PJ.gkey(bdGuid(o)) == want then ok, err = pcall(function() jig:ItemDropRequest_Event_0(w, 1, cm) end) end
                end
            end
            alog(("PICK(client): drop request -> %s %s"):format(tostring(ok), tostring(err or ""):sub(1, 100)))
        elseif ph:find("^pick1:") and not A.pc1 then
            local target = at(ph)
            local loose = A.groundPickups("client")
            local pk, d = nearestActor(loose, target)
            A.pcTry = (A.pcTry or 0) + 1
            if (not pk or d > 100) and A.pcTry < 6 then   -- not here yet: say what is, and look again
                local t = {}
                for _, a in ipairs(loose) do
                    local l = a:K2_GetActorLocation()
                    t[#t + 1] = ("%s at %.0f,%.0f,%.0f"):format(className(a), l.X, l.Y, l.Z)
                end
                alog(("PICK(client): try %d, nothing at the host's spot %.0f,%.0f yet; I see %s"):format(A.pcTry, target.X, target.Y, table.concat(t, " | ")))
                return
            end
            A.pc1 = true
            if not pk or d > 300 then
                alog(("PICK(client): the dropped item isn't on my screen (nearest %.0f away)"):format(d or -1)); return
            end
            alog(("PICK(client): I can see the dropped %s (%.0f from the host's spot, role %s), picking it up"):format(
                className(pk), d, tostring(safe(function() return pk:GetLocalRole() end, "?"))))
            local ok, err = pcall(function() pk:OnExecuteInteract(me, tag) end)
            alog(("PICK(client): OnExecuteInteract -> %s %s"):format(tostring(ok), tostring(err or ""):sub(1, 100)))
            local function moved()   -- a stacked item is parked at the map's origin instead of hidden
                local l = safe(function() return pk:K2_GetActorLocation() end, nil)
                return l and (l.X - target.X)^2 + (l.Y - target.Y)^2 > 5000^2 or false
            end
            gameDelay(1500, function() alog("PICK(client): +1s item: " .. A.pkState(pk)) end)
            gameDelay(6000, function()
                alog("PICK(client): +6s item: " .. A.pkState(pk))
                local still = dnValid(pk) and not moved() and not safe(function() return pk.bHidden end, true)
                    and not dnValid(safe(function() return pk:GetAttachParentActor() end, nil))   -- a worn weapon stays visible
                alog(("PICK RESULT(client) the item is gone from my screen after picking it up -> %s"):format(still and "FAIL" or "PASS"))
            end)
        elseif ph:find("^see:") and not A.pc3 then
            A.pc3 = true
            local target = at(ph)
            gameDelay(3000, function()
                local pk, d = nearestActor(A.groundPickups(), target)
                alog(("PICK(client): host's dropped item on my screen: %s (%.0f away)"):format(pk and A.pkState(pk) or "none", d or -1))
            end)
            gameDelay(7000, function()
                local pk, d = nearestActor(A.groundPickups(), target)
                alog(("PICK(client): after the host picked it up: %s (%.0f away)"):format(
                    (pk and d < 300) and A.pkState(pk) or "gone", d or -1))
            end)
        end
    end
    -- crouch the way the player's key does: the server RPC, not Crouch()
    A.realCrouch = function(p, on)
        local fn = on and "Svr_Crouch" or "Svr_UnCrouch"
        local ok = pcall(function() p[fn](p) end)
        if not ok then pcall(function() if on then p:Crouch(false) else p:UnCrouch(false) end end) end
        return ok
    end
    A.dTick = function()
        local z = A.ztest
        z.t = z.t + 1
        z.ph = z.ph or "down1"
        local cp, hp = z.p, myPawn()
        if not (cp and safe(function() return cp:IsValid() end, false)) then
            if z.ph ~= "end" then alog("DT: client pawn gone in phase " .. z.ph); z.ph = "end"; z.pt = z.t end
        end
        local function toZombie()
            local best, bd = nil, 1e18
            local hl = safe(function() return hp:K2_GetActorLocation() end, nil)
            for _, a in ipairs(safe(function() return FindAllOf("BP_MasterZombie_C") end, nil) or {}) do
                if a:IsValid() and hl and not safe(function() return a["IsDead?"] end, false) then
                    local l = a:K2_GetActorLocation()
                    local d = (l.X - hl.X)^2 + (l.Y - hl.Y)^2
                    if d < bd then best, bd = a, d end
                end
            end
            if best then
                local l = best:K2_GetActorLocation()
                pcall(function() cp:K2_TeleportTo({ X = l.X + 150, Y = l.Y, Z = l.Z + 30 }, cp:K2_GetActorRotation()) end)
            end
        end
        local function toHost()
            local l = safe(function() return hp:K2_GetActorLocation() end, nil)
            if l then pcall(function() cp:K2_TeleportTo({ X = l.X + 120, Y = l.Y, Z = l.Z + 30 }, cp:K2_GetActorRotation()) end) end
        end
        local down = z.ph ~= "end" and DN.isDown(cp)
        if z.t == 6 then   -- friendly fire: the host hits the joiner, it should bounce off
            local before = safe(function() return cp.MedicalComponent.Health end, -1)
            local hpc = dnLocalPC()
            pcall(function()
                StaticFindObject("/Script/Engine.Default__GameplayStatics"):ApplyDamage(cp, 40.0, hpc, hp, nil)
            end)
            local after = safe(function() return cp.MedicalComponent.Health end, -1)
            z.ffBlocked = (before == after)
            alog(("DT: host hits joiner for 40: health %s -> %s (friendly fire blocked=%s)"):format(tostring(before), tostring(after), tostring(z.ffBlocked)))
        end
        if z.ph == "down1" or z.ph == "down2" then
            if down then
                alog(("DT: client DOWN at %ds (phase %s), health=%s"):format(z.t, z.ph, tostring(safe(function() return cp.MedicalComponent.Health end, "?"))))
                if z.ph == "down1" then toHost() else
                    -- bleed-out run: keep the host well away, standing next to a
                    -- downed partner revives them now
                    local l = safe(function() return hp:K2_GetActorLocation() end, nil)
                    if l then pcall(function() cp:K2_TeleportTo({ X = l.X + 1500, Y = l.Y, Z = l.Z + 30 }, cp:K2_GetActorRotation()) end) end
                end
                z.pt = z.t
                z.since = nil
                if z.ph == "down1" then
                    z.ph = "revive"
                    alog("DT: host just stands next to the joiner (no crouch) to revive")
                else
                    z.ph = "bleed"
                end
            elseif z.t % 8 == 2 then
                toZombie()
                alog(("DT: (%s) client -> next to a zombie"):format(z.ph))
            end
            -- zombies don't always notice; the test is about downing, not the AI
            z.since = z.since or z.t
            if not down and z.t - z.since >= 20 then
                local ok = pcall(function()
                    StaticFindObject("/Script/Engine.Default__GameplayStatics"):ApplyDamage(cp, 25.0, nil, nil, nil)
                end)
                if (z.t - z.since) % 5 == 0 then alog("DT: no zombie hit yet - test damages the client itself -> " .. tostring(ok)) end
            end
        elseif z.ph == "revive" then
            if not down then
                alog(("DT: client REVIVED after %ds, health=%s"):format(z.t - z.pt,
                    tostring(safe(function() return cp.MedicalComponent.Health end, "?"))))
                z.revived = true
                A.realCrouch(hp, false)
                z.ph, z.pt = "hostdown", z.t
            elseif z.t - z.pt > 20 then
                alog("DT: FAIL revive didn't finish in 20s")
                A.realCrouch(hp, false)
                z.ph, z.pt = "hostdown", z.t
            end
        elseif z.ph == "hostdown" then
            -- the other way round: the HOST goes down and the joiner revives
            -- it with its own crouch key (client side watches for this)
            local hdown = DN.isDown(hp)
            if z.t - z.pt == 3 then
                toHost()
                pcall(function() hp.bCanBeDamaged = true end)
                pcall(function() cp.bCanBeDamaged = false end)   -- zombies mustn't kill the reviver mid-test
                local ok = pcall(function()
                    StaticFindObject("/Script/Engine.Default__GameplayStatics"):ApplyDamage(hp, 1000.0, nil, nil, nil)
                end)
                alog(("DT: hitting the host for 1000 -> %s, host down=%s"):format(tostring(ok), tostring(DN.isDown(hp))))
            elseif z.t - z.pt > 3 then
                if hdown then z.hostWasDown = true end
                if z.hostWasDown and not hdown then
                    alog(("DT: HOST REVIVED by the joiner after %ds, health=%s"):format(z.t - z.pt - 3,
                        tostring(safe(function() return hp.MedicalComponent.Health end, "?"))))
                    z.hostRevived = true
                end
                if z.hostRevived or z.t - z.pt > 30 then
                    if not z.hostRevived then alog("DT: FAIL host wasn't revived in 27s (was down=" .. tostring(z.hostWasDown) .. ")") end
                    if DN.isDown(hp) then   -- don't leave the host to bleed out
                        local k = hp:GetAddress(); local d = DN.down[k]
                        DN.down[k] = nil; if d then dnRestoreMove(hp, d) end
                        dnSetHealth(hp, DN.UP_HP); dnPublish(hp, 0)
                    end
                    pcall(function() hp.bCanBeDamaged = false end)
                    pcall(function() cp.bCanBeDamaged = true end)
                    DN.BLEED = 20
                    z.ph, z.pt = "down2", z.t
                end
            end
        elseif z.ph == "bleed" then
            if not down then
                local pc
                for _, c in ipairs(FindAllOf("PlayerController") or {}) do
                    if c:IsValid() and safe(function() return c:IsLocalController() end, false) then pc = c end
                end
                local hostOk = pc and safe(function() return pc.Pawn:GetAddress() == hp:GetAddress() end, false)
                alog(("DT: client bled out after %ds; client dead=%s; host still has its character=%s"):format(
                    z.t - z.pt, tostring(safe(function() return cp["PlayerDead?"] end, "?")), tostring(hostOk)))
                z.bled, z.hostOk = true, hostOk
                DN.census("host after bleed-out")
                z.oldAddr = safe(function() return cp:GetAddress() end, 0)
                z.ph, z.pt = "respawn", z.t
            elseif z.t - z.pt > 45 then
                alog("DT: FAIL no bleed-out after 45s")
                z.ph, z.pt = "end", z.t
            end
        end
        if z.ph == "respawn" then
            for _, c in ipairs(FindAllOf("PlayerController") or {}) do
                if c:IsValid() and safe(function() return c:IsLocalController() end, true) == false then
                    local np = safe(function() return c.Pawn end, nil)
                    if np and safe(function() return np:IsValid() end, false) and safe(function() return np:GetAddress() end, 0) ~= z.oldAddr
                       and not safe(function() return np["PlayerDead?"] end, false) then
                        local a, b = safe(function() return np:K2_GetActorLocation() end, nil), safe(function() return hp:K2_GetActorLocation() end, nil)
                        local dist = (a and b) and math.sqrt((a.X - b.X)^2 + (a.Y - b.Y)^2) or -1
                        if dist >= 0 and dist < 1000 then
                            z.respawned = true
                            -- check the host still has its own body now (the re-possess after
                            -- the joiner's death lands a tick after the death itself)
                            for _, lc in ipairs(FindAllOf("PlayerController") or {}) do
                                if lc:IsValid() and safe(function() return lc:IsLocalController() end, false) then
                                    z.hostOk = safe(function() return lc.Pawn:GetAddress() == hp:GetAddress() end, false)
                                end
                            end
                            alog(("DT: client RESPAWNED %ds after death, %.0f from host, health=%s"):format(z.t - z.pt, dist,
                                tostring(safe(function() return np.MedicalComponent.Health end, "?"))))
                            z.ph, z.pt = "hostdeath", z.t
                        end
                    end
                end
            end
            if z.ph == "respawn" and z.t - z.pt > 30 then alog("DT: FAIL no respawn next to the host within 30s"); z.ph, z.pt = "end", z.t end
        end
        if z.ph == "hostdeath" then
            -- the host dies for real (nobody can revive it) and uses the game's
            -- own Respawn: it must come back in a new body, joiner untouched
            local dt = z.t - z.pt
            if dt == 2 then
                z.oldHost = hp:GetAddress()
                pcall(function() hp.bCanBeDamaged = true end)
                DN.allowKill[z.oldHost] = true
                pcall(function() StaticFindObject("/Script/Engine.Default__GameplayStatics"):ApplyDamage(hp, 1000.0, nil, nil, nil) end)
                alog("DT: killing the host for real")
            elseif dt == 14 then
                local pc = dnLocalPC()
                local cur = pc and safe(function() return pc.Pawn end, nil)
                local live = dnValid(cur) and not safe(function() return cur["PlayerDead?"] end, false) and cur:GetAddress() ~= z.oldHost
                z.hostNotAutoRestarted = not live
                alog(("DT: 12s after host death: host body %s (should still be dead, waiting on its Respawn button)"):format(live and "ALREADY REPLACED" or "dead/none"))
                local gi = safe(function() return UEHelpers.GetGameInstance() end, nil)
                local ok, err = pcall(function() gi:Survival_Respawn(false) end)
                alog("DT: host presses Respawn (Survival_Respawn) -> " .. tostring(ok) .. " " .. tostring(err or ""):sub(1, 120))
            elseif dt == 22 then
                local pc = dnLocalPC()
                local cur = pc and safe(function() return pc.Pawn end, nil)
                z.hostRespawned = dnValid(cur) and cur:GetAddress() ~= z.oldHost and not safe(function() return cur["PlayerDead?"] end, false)
                local jok = false
                for _, c in ipairs(FindAllOf("PlayerController") or {}) do
                    if c:IsValid() and safe(function() return c:IsLocalController() end, true) == false then
                        local jp = safe(function() return c.Pawn end, nil)
                        jok = dnValid(jp) and not safe(function() return jp["PlayerDead?"] end, false)
                    end
                end
                z.joinerOkAfterHostDeath = jok
                alog(("DT: host respawned=%s, joiner still fine=%s"):format(tostring(z.hostRespawned), tostring(jok)))
                if z.hostRespawned then pcall(function() cur.bCanBeDamaged = false end) end
                z.ph, z.pt = "end", z.t
            end
        end
        if z.ph == "end" and z.t - z.pt == 4 then DN.census("host +4s") end
        if (z.ph == "end" and z.t - z.pt >= 8) or z.t > 240 then
            if not z.reported then
                z.reported = true
                if not A.quit then console("god"); alog("DT: host god mode toggled back off") end
                alog(("DT RESULT: hostDeath=%s ffBlocked=%s revived=%s hostRevivedByJoiner=%s bledOut=%s hostKeptCharacter=%s respawnedNextToHost=%s (t=%ds)"):format(
                    tostring(z.hostNotAutoRestarted and z.hostRespawned and z.joinerOkAfterHostDeath and "ok" or "FAIL"),
                    tostring(z.ffBlocked), tostring(z.revived or false), tostring(z.hostRevived or false), tostring(z.bled or false), tostring(z.hostOk), tostring(z.respawned or false), z.t))
                DN.BLEED = 60
                fwrite("sdmp_done.txt", "1")
            end
        end
    end

    -- where it's safe to put a joiner: next to a live host, or the last place
    -- a live host stood
    -- a joiner's new body after they died
    A.freshBody = function(c, key, np)
        -- a fresh body sits at 0 health until a save loads into it (none
        -- will for a joiner), and its PlayerState still says "down"
        if np and safe(function() return np:IsValid() end, false) then
            pcall(function()
                local mc = np.MedicalComponent
                local mx = safe(function() return mc.MaxHealth end, 100) or 100
                mc.Health = mx
                np:SendHealthToClient(mx)
            end)
            pcall(dnPublish, np, 0)
        end
        local sp = safe(function() return SL.spawnOf(c) end, nil)   -- they set a spawn point at a bed
        if sp then DN.back[key] = { X = sp.X, Y = sp.Y, Z = sp.Z, t = os.clock() + 60, bed = true } end
    end
    A.hostSpot = function()
        local hp = myPawn()
        if hp and not safe(function() return hp["PlayerDead?"] end, false) then
            local l = safe(function() return hp:K2_GetActorLocation() end, nil)
            if l and math.abs(l.Z) < 200000 and math.abs(l.X) + math.abs(l.Y) > 1000 then
                A.lastSpot = { X = l.X, Y = l.Y, Z = l.Z }
                A.lastRot = safe(function() return hp:K2_GetActorRotation() end, { Pitch = 0, Yaw = 0, Roll = 0 })
            end
        end
        return A.lastSpot, A.lastRot or { Pitch = 0, Yaw = 0, Roll = 0 }
    end
    -- Put a joiner by the host: beside or in front of them as the host's camera
    -- sees it, never between the camera and the host (their head filled the
    -- host's screen), and not behind a wall.
    A.putByHost = function(p, hl, rot)
        local pc = dnLocalPC()
        local cam = safe(function() return pc.PlayerCameraManager:GetCameraLocation() end, nil)
        local yaw = math.rad(safe(function() return pc.PlayerCameraManager:GetCameraRotation().Yaw end, nil) or rot.Yaw)
        local fx, fy = math.cos(yaw), math.sin(yaw)
        for i, o in ipairs({ { 150, 110 }, { 150, -110 }, { 40, 160 }, { 40, -160 }, { 90, 90 }, { 90, -90 }, { 200, 0 } }) do
            local d = { X = hl.X + fx * o[1] - fy * o[2], Y = hl.Y + fy * o[1] + fx * o[2], Z = hl.Z + 20.0 }
            if safe(function() return p:K2_TeleportTo(d, rot) end, false) then
                local l = safe(function() return p:K2_GetActorLocation() end, nil)
                local far = l and cam and math.sqrt((l.X - cam.X) ^ 2 + (l.Y - cam.Y) ^ 2) or 0
                if far > 200 and safe(function() return pc:LineOfSightTo(p, { X = 0, Y = 0, Z = 0 }, false) end, false) then return true, i, far end
            end
        end
        return safe(function() return p:K2_TeleportTo({ X = hl.X + 250.0, Y = hl.Y + 150.0, Z = hl.Z + 50.0 }, rot) end, false), 0, 0
    end
    -- ---------------------------------------------------------------- host
    -- The game changes maps itself with a plain OpenLevel (the Tutorial button,
    -- leaving the tutorial for the main menu). That drops the listen server and
    -- every joiner. In a real co-op session, open the same map again with
    -- ?listen and run the hosting steps again; joiners rejoin on their own.
    A.hostMapWatch = function()
        if not (A.play and A.role == "host") then return end
        if A.step ~= "serving" and A.step ~= "continue" and A.step ~= "ingame" then return end
        local w = UEHelpers.GetWorld()
        if not dnValid(w) then return end
        local wa = safe(function() return w:GetAddress() end, nil)
        if wa == A.hostWorld then return end
        local name = safe(function() return w:GetFName():ToString() end, "")
        if name == "" or name == "Entry" then return end
        A.mapT = (A.mapT or 0) + 1
        if A.mapT < 3 then return end   -- let the new map finish coming up
        A.mapT = 0
        A.hostWorld = wa
        local nd = safe(function() return w.NetDriver end, nil)
        if dnValid(nd) then alog("map is now " .. name .. ", still listening"); A.mapTries = nil; return end
        -- never loop: if reopening this map with ?listen already came back
        -- without a net driver, listening is failing (port in use, firewall,
        -- driver), and reopening again just reloads the game forever
        A.mapTries = A.mapTries or {}
        A.mapTries[name] = (A.mapTries[name] or 0) + 1
        if A.mapTries[name] > 2 then
            if A.mapTries[name] == 3 then
                alog("FAIL: " .. name .. " still isn't listening after reopening it twice - giving up on hosting")
                pcall(dnNotify, "Co-op: couldn't start hosting. Restart the game and try again; if it still fails, add -nosteam to Steam's launch options, or check UDP port 7777 isn't in use", UEHelpers.GetPlayerController(), 12.0)
            end
            return
        end
        alog("the game opened " .. name .. " without listening - opening it again for co-op")
        if not A.useSteam then pcall(setIpDriver) end
        A.worldAddr = worldAddr()
        A.dpSet, A.waitMenu, A.lt, A.relisten = false, 0, 0, 0
        A.hostListenMap = name
        hostListen(name)
        A.step, A.t = "listening", 0
    end
    local function hostTick()
        pcall(A.hostSpot)
        pcall(A.hostMapWatch)
        if A.step == "init" then
            if not A.play or A.pt then
                fwrite("sdmp_ready.txt", "0"); fwrite("sdmp_done.txt", "0"); fwrite("sdmp_cdone.txt", "0"); fwrite("sdmp_phase.txt", "0"); fwrite("sdmp_htrace.txt", "0")
            end
            -- No need to get past "press any key": the listen travel reloads
            -- the map and the menu comes back up without it.
            if not UEHelpers.GetPlayerController() then return end
            A.boot = (A.boot or 0) + 1
            -- Wait for the main menu to finish loading before the listen reload.
            -- Reloading while the game's own first load is still going left the
            -- new level stuck on its loading screen with no menu (it happened on
            -- most first launches of the day).
            local ready = false
            pcall(function()
                local hasMenuLevel = false
                for _, l in ipairs(FindAllOf("MainMenu_C") or {}) do if l:IsValid() then hasMenuLevel = true end end
                local loading = false
                for _, w in ipairs(FindAllOf("LoadingScreenWidget_C") or {}) do
                    if w:IsValid() and safe(function() return w:IsInViewport() end, false) then loading = true end
                end
                ready = hasMenuLevel and not loading
            end)
            A.readyFor = ready and (A.readyFor or 0) + 1 or 0
            if A.readyFor < 3 and A.boot < 90 then return end
            alog(("main menu settled after %ds - starting the listen reload"):format(A.boot))
            if not A.useSteam then ExecuteInGameThread(setIpDriver) end
            A.worldAddr = worldAddr()
            ExecuteInGameThread(hostListen)
            A.step, A.t = "listening", 0
        elseif A.step == "listening" then
            -- wait for the listen travel to swap the world and the menu to come
            -- back (or 30s, in case the new world reuses the old address)
            A.lt = (A.lt or 0) + 1
            if (worldAddr() ~= A.worldAddr and menuOrTimeout()) or A.lt > 30 then
                A.t = A.t + 1
                if A.t >= 3 then
                    ExecuteInGameThread(netStatus)
                    A.step, A.t = "continue", 0
                end
            end
        elseif A.step == "continue" then
            if myPawn() then A.step = "ingame"; return end
            A.ct = (A.ct or 0) + 1
            if A.ct == 1 then A.sawMenu = false end
            if menu() then A.sawMenu = true end
            -- Sometimes (first launch after a while) the listen reload comes up
            -- as a bare PersistentLevel with no main menu streamed in, and it
            -- never recovers. Do the listen reload again.
            if A.ct == 40 and not A.sawMenu and not myPawn()   -- (menu gone after being there = they picked a save)
               and (A.relisten or 0) < 2
               and #(safe(function() return FindAllOf("Actor") end, nil) or {}) < 200 then   -- bare level, not a slow load
                A.relisten = (A.relisten or 0) + 1
                alog("no main menu 40s after the listen reload - reloading again (try " .. A.relisten .. ")")
                if not A.useSteam then ExecuteInGameThread(setIpDriver) end
                A.worldAddr = worldAddr()
                A.waitMenu, A.lt = 0, 0
                ExecuteInGameThread(function() hostListen(A.hostListenMap) end)
                A.step, A.t, A.ct = "listening", 0, 0
                return
            end
            if A.play and not A.pt then return end   -- the host picks Continue / Load themselves
            -- a slow cold start can leave the menu on "press any key" past the
            -- listening step's timeout: keep nudging that until the menu shows
            if not menu() and A.t % 5 == 0 then pressAnyKey() end
            if A.t % 10 == 0 then pressContinue() end
            A.t = A.t + 1

            if A.t > 150 then alog("FAIL: no host pawn 150s after Continue"); A.step = "dead" end
        elseif A.step == "ingame" then
            ExecuteInGameThread(netStatus)
            -- The join crash. Starting the client on Entry didn't help (and the
            -- game ignores a map on the command line anyway), so it isn't a
            -- stale copy on the client. Next suspect: the navmesh actor has a
            -- stable name in the map package; if the server replicates it, the
            -- client resolves that path and starts its own async load of
            -- PersistentLevel while the travel is still loading it - and the
            -- loader trips over the half-made RecastNavMesh-Default. Clients
            -- don't run navigation here (bAllowClientSideNavigation=False), so
            -- the navmesh has no reason to replicate. Log it and turn it off.
            pcall(function()
                for _, nm in ipairs(FindAllOf("RecastNavMesh") or {}) do
                    if nm:IsValid() then
                        local before = safe(function() return nm.bReplicates end, "?")
                        local nlc = safe(function() return nm.bNetLoadOnClient end, "?")
                        pcall(function() nm:SetReplicates(false) end)
                        alog(("navmesh %s: bReplicates %s -> %s, bNetLoadOnClient=%s"):format(
                            safe(function() return nm:GetFName():ToString() end, "?"),
                            tostring(before), tostring(safe(function() return nm.bReplicates end, "?")),
                            tostring(nlc)))
                    end
                end
            end)
            if A.play and A.useSteam then
                pcall(CS.clearPressAnyKey)
                local okH, hosted = pcall(A.steamHost)
                if okH and hosted then
                    pcall(dnNotify, "Co-op: hosting over Steam. Friends click Join Game on your Steam profile, or press F9 to invite them", myPawn())
                else
                    pcall(dnNotify, "Co-op: hosting over Steam, but Join Game couldn't be set up - see sdmp_host.log", myPawn())
                end
                if A.pt then fwrite("sdmp_ready.txt", "1") end
            elseif A.play then
                alog("hosting - friends join with F8")
                pcall(CS.clearPressAnyKey)
                pcall(A.LN.hostMsg)
                if A.pt then fwrite("sdmp_ready.txt", "1") end
            else
                -- test runs shouldn't end with the host dead in a ditch
                console("god")
                -- unpacked movement RPCs both sides, so the client log can tell
                -- ClientAckGoodMove (fine) from ClientAdjustPosition (correction)
                console("net.UsePackedMovementRPCs 0")
                fwrite("sdmp_ready.txt", "1")
                alog("host is in game and listening - client may join")
            end
            A.step, A.t = "serving", 0
        elseif A.step == "serving" then
            -- Spawn joiners - but only through the engine route, and only once
            -- they've had time to load the map. A joiner's controller exists
            -- while it's still loading; ServerRestartPlayer refuses it then, and
            -- hostSpawn2's manual fallback spawned a fresh character every
            -- second (42 of them in the first auto run). Never again.
            A.seen = A.seen or {}
            local world = UEHelpers.GetWorld()
            local gm = world and safe(function() return world.AuthorityGameMode end, nil)
            local cls = StaticFindObject(PC_PATH)
            -- DefaultPawnClass starts out null. Calling GetFName on a null
            -- UObject isn't a Lua error pcall can catch - it's a native read of
            -- offset 0x18 and the whole game goes down (that was the host
            -- crash on the last three auto runs). IsValid first, always, and
            -- only do this once.
            if not A.dpSet and gm and gm:IsValid() and cls and cls:IsValid() then
                local dp = safe(function() return gm.DefaultPawnClass end, nil)
                local name = (dp and dp:IsValid()) and safe(function() return dp:GetFName():ToString() end, "") or ""
                if name ~= "BP_PlayerCharacter_C" then
                    alog("DefaultPawnClass was " .. (name ~= "" and name or "null") .. " -> BP_PlayerCharacter_C : " ..
                        tostring(pcall(function() gm.DefaultPawnClass = cls end)))
                end
                A.dpSet = true
            end
            -- The host loaded a save (or went to another map) with joiners still
            -- connected: where they stood or died belongs to the old world. Put
            -- back there, far from the host, a joiner fell through ground that
            -- wasn't loaded and saw only black (Mekutama).
            pcall(PJ.W.check)
            local ga = PJ.W.key()
            if (ga or "out") ~= A.gmAt and (ga or A.gmAt) then
                if A.gmAt and A.gmAt ~= "out" then
                    alog("the host is loading another world - forgetting where the joiners were")
                    A.handled, A.dead, A.lostBody, A.fall = {}, {}, {}, {}
                    A.seen = {}
                    DN.back, DN.placed, SL.spawns = {}, {}, {}
                    A.lastSpot = nil
                end
                A.gmAt, A.outAt = ga or "out", os.clock()
            end
            -- no new bodies while there's no ground (some maps have none of what
            -- PJ.W.key looks for: not for ever)
            -- A joiner who came back in while the host was in the main menu has none of
            -- the next world: black screen for good, or their game crashed when it came
            -- in. The moment the menu goes away, have them leave and join again.
            if A.menuTold and not PJ.W.menu then
                A.menuTold = nil
                for _, c in ipairs(listControllers()) do
                    if not safe(function() return c:IsLocalController() end, true) then
                        alog("leaving the main menu, had a joiner join again -> " .. tostring(pcall(function() c:ClientMessage("ready", FName(BD.NT.WORLD), 0.0) end)))
                    end
                end
            end
            if A.gmAt == "out" and PJ.W.menu then
                if os.clock() - (A.menuTold or -99) > 8 then
                    A.menuTold = os.clock()
                    for _, c in ipairs(listControllers()) do
                        if not safe(function() return c:IsLocalController() end, true) then pcall(function() c:ClientMessage("menu", FName(BD.NT.WORLD), 0.0) end) end
                    end
                end
                return
            end
            if A.gmAt == "out" and os.clock() - A.outAt < 40 then return end
            -- nobody falls this fast for 3 s: the ground under them wasn't there yet
            A.fall = A.fall or {}
            for _, c in ipairs(listControllers()) do
                local k = safe(function() return c:GetAddress() end, nil)
                local fp = k and not safe(function() return c:IsLocalController() end, true) and safe(function() return c.Pawn end, nil)
                if dnValid(fp) then
                    local vz = safe(function() return fp:GetVelocity().Z end, 0)
                    local z = safe(function() return fp:K2_GetActorLocation().Z end, 0)
                    local n = (vz < -3000 or z < -50000) and (A.fall[k] or 0) + 1 or 0
                    A.fall[k] = n
                    local hl, rot = A.hostSpot()
                    if n >= 3 and n % 3 == 0 and hl then
                        -- the fall isn't their fault: no damage from landing (they came
                        -- back with 30 of 100). What their own save says still counts.
                        local hp, at = dnHealth(fp), os.clock()
                        pcall(function() fp.CharacterMovement:StopMovementImmediately() end)
                        pcall(function() fp.bCanBeDamaged = false end)
                        for _, t in ipairs({ 500, 1500, 3000, 5000 }) do
                            gameDelay(t, function()
                                if not dnValid(fp) then return end
                                if t == 5000 then pcall(function() fp.bCanBeDamaged = true end) end
                                local now = dnHealth(fp)
                                local ld = (PJ.loaded or {})[fp:GetAddress()]
                                if ld and ld.t > at then hp, at = ld.hp or hp, ld.t end
                                if hp and now and now < hp and now > 0 and dnState(fp) == "up" then
                                    dnSetHealth(fp, hp)
                                    alog(("the landing took %.0f health, gave it back"):format(hp - now))
                                end
                            end)
                        end
                        alog(("a joiner was falling through the world (z %.0f) - put next to the host -> %s"):format(z, tostring((A.putByHost(fp, hl, rot)))))
                    end
                end
            end
            -- a new controller can get the address of one that left
            local here = {}
            for _, c in ipairs(listControllers()) do here[safe(function() return c:GetAddress() end, 0)] = true end
            for _, t in ipairs({ A.handled or {}, A.seen, SL.spawns, SL.ids, DN.placed }) do
                for k in pairs(t) do if not here[k] then t[k] = nil end end
            end
            for _, c in ipairs(listControllers()) do
                local key = safe(function() return c:GetAddress() end, nil)
                local p = safe(function() return c.Pawn end, nil)
                -- never the host's own controller: a dead host is pawnless too, and
                -- restarting it here put the host in a fresh body behind its own
                -- death screen (whose Respawn buttons then did nothing)
                if safe(function() return c:IsLocalController() end, true) then key = nil end
                if key and p and p:IsValid() and not SL.ids[key] then SL.ids[key] = safe(function() return (PJ.idOf(p)) end, nil) end
                if key and not (p and p:IsValid()) then
                    A.seen[key] = (A.seen[key] or 0) + 1
                    local n = A.seen[key]
                    local back = DN.back[key] and n >= 1 and n <= 4   -- the host's respawn took their body
                    -- Both died and the host respawned first: that deletes the joiner's
                    -- body before their 10 s are up. They got a new one 8 s later and
                    -- were left where the map starts (Alpha47400's "random spawn").
                    local had = not back and (A.handled or {})[key]
                    if (back or had) and A.handled then A.handled[key] = nil end
                    if had then A.lostBody = A.lostBody or {}; A.lostBody[key] = true end
                    local lost = (A.lostBody or {})[key]
                    if back or (lost and n >= 2 and n <= 5) or (n >= 8 and n % 5 == 3 and n <= 60) then
                        local ok, err = pcall(function() c:ServerRestartPlayer() end)
                        local p2 = safe(function() return c.Pawn end, nil)
                        if not (p2 and safe(function() return p2:IsValid() end, false)) and gm and safe(function() return gm:IsValid() end, false) then
                            pcall(function() gm:RestartPlayer(c) end)
                            p2 = safe(function() return c.Pawn end, nil)
                        end
                        alog(("joiner pawnless %ds: ServerRestartPlayer -> %s, pawn=%s"):format(
                            n, ok and "ok" or tostring(err), (p2 and p2:IsValid()) and className(p2) or "none"))
                        if p2 and p2:IsValid() then
                            netPerf()
                            if lost then A.lostBody[key] = nil; A.freshBody(c, key, p2) end
                        end
                    end
                elseif key and p and p:IsValid() and not (A.handled or {})[key]
                       and safe(function() return c:IsLocalController() end, true) == false then
                    -- (was: only when we'd seen it pawnless first - a joiner
                    -- that already had a pawn on first sight never got moved
                    -- to the host, which is why it kept spawning in hordes)
                    A.handled = A.handled or {}
                    A.handled[key] = true
                    alog("joiner has pawn " .. className(p))
                    A.seen[key] = -1
                    netPerf()
                    -- Joiners spawn at a PlayerStart ~2.5 km away, and last run
                    -- that was in the middle of a horde - the client couldn't
                    -- move, so the run measured nothing. Bring them to the host
                    -- (players should spawn together for beta anyway), and for
                    -- test runs make them immune server-side; the client's own
                    -- "god" only covers its local copy.
                    -- (only to a sane spot: if the host is dead/respawning its body
                    -- can sit at the origin, and a joiner sent there falls forever)
                    local hl, rot = A.hostSpot()
                    local b = DN.back[key]
                    DN.back[key] = nil
                    if b then
                        local ok = safe(function() return p:K2_TeleportTo({ X = b.X, Y = b.Y, Z = b.Z + 20.0 }, b.rot or rot) end, false)
                        alog(((b.bed and "joiner respawned at the spawn point they set" or "the host's respawn took the joiner's body - put them back where they stood") .. " -> %s"):format(tostring(ok)))
                    elseif hl then
                        local ok, spot, far = A.putByHost(p, hl, rot)
                        alog(("moved joiner next to host -> %s (spot %d, %.0f from the camera)"):format(tostring(ok), spot, far))
                    else
                        alog("no safe spot by the host yet - joiner stays where it spawned")
                    end
                    DN.placed[key] = safe(function() return p:GetAddress() end, nil)
                    if (A.test == "zombie" or A.test == "downed" or A.test == "door" or A.test == "persist" or A.test == "well" or A.test == "loot" or A.test == "build" or A.test == "pick" or A.test == "combat" or A.test == "vehicle" or A.test == "skills" or A.test == "cloth" or A.test == "quest" or A.test == "apart" or A.test == "walk" or A.test == "bunker") and not A.ztest then
                        A.ztest = { p = p, t = 0 }
                    elseif not A.play then
                        pcall(function() p.bCanBeDamaged = false end)
                    end
                    if A.play then
                        pcall(dnNotify, "A player joined", myPawn())
                        gameDelay(20000, function() pcall(CS.gearCensus, "host"); pcall(CS.widgetCensus, "host"); pcall(CS.weatherBrief, "host") end)
                        gameDelay(50000, function() pcall(CS.weatherBrief, "host+50"); pcall(CS.skyLink, "host+50") end)
                    end
                    -- (config dumps done - nothing differed)
                end
            end
            for _, c in ipairs(listControllers()) do
                local rp = safe(function() return c.Pawn end, nil)
                if rp and safe(function() return rp:IsValid() end, false)
                   and safe(function() return c:IsLocalController() end, true) == false then
                    A.mon("host-copy", rp)
                end
            end
            -- Respawning a dead joiner. The game's own respawn (the joiner's
            -- Respawn button -> Svr_RequestRespawn -> GameInstance
            -- Survival_Respawn) is single-player code: it has PLAYER 0 - the
            -- host - possess the new body and wipes the host's stats. Joiners
            -- hide that screen instead, and the host respawns them here: free
            -- the controller from the corpse, GameMode RestartPlayer, and the
            -- join handling above moves the new body next to the host.
            A.dead = A.dead or {}
            for _, c in ipairs(listControllers()) do
                local key = safe(function() return c:GetAddress() end, nil)
                local rp = safe(function() return c.Pawn end, nil)
                if key and safe(function() return c:IsLocalController() end, true) == false
                   and rp and safe(function() return rp:IsValid() end, false)
                   and safe(function() return rp["PlayerDead?"] end, false) == true then
                    A.dead[key] = (A.dead[key] or 0) + 1
                    if A.dead[key] == 1 then alog("joiner died - respawning them in 10s") end
                    -- The host is dead too: wait for them, or the joiner comes back among
                    -- what killed them both and the host respawns somewhere else
                    local hp = myPawn()
                    local wait = A.dead[key] >= 9 and A.dead[key] < 40
                        and (not dnValid(hp) or safe(function() return hp["PlayerDead?"] end, false) == true)
                        and not safe(function() return SL.spawnOf(c) end, nil)
                    if wait and A.dead[key] == 9 then
                        alog("the host is dead too - the joiner waits for them, 30s at most")
                        pcall(function() c:ClientMessage("|Waiting for the host to respawn", FName(BD.NT.TYPE), 0.0) end)
                    end
                    if A.dead[key] >= 10 and not wait then
                        A.dead[key] = nil
                        pcall(function() c:UnPossess() end)
                        local ok, err = pcall(function() gm:RestartPlayer(c) end)
                        local np = safe(function() return c.Pawn end, nil)
                        alog(("respawned joiner: RestartPlayer -> %s, pawn=%s"):format(ok and "ok" or tostring(err),
                            (np and safe(function() return np:IsValid() end, false)) and className(np) or "none"))
                        A.freshBody(c, key, np)
                        if A.handled then A.handled[key] = nil end   -- move the new body next to the host
                        if A.seen then A.seen[key] = 0 end
                    end
                elseif key then
                    A.dead[key] = nil
                end
            end
            if A.play then return end   -- the rest is test-run plumbing
            if (fread("sdmp_htrace.txt") or "") == "go" then
                fwrite("sdmp_htrace.txt", "0")
                -- A.hostTrace()  (off: keep test runs light)
                -- Control: run the exact same scripted walk/sprint + snaptrace
                -- on the HOST's own pawn at the same 60fps cap. The host looks
                -- smooth; if the instrument still counts stalls there, the
                -- stall count is partly how we sample, not what's on screen.
                -- (host control run removed: capping the host at 60fps for it is
                -- what dropped the client from ~70 stalls to 11 - now tested
                -- properly as phases below)
            end
            -- phase requests from the client: "set:<rep>:<trust>" -> "ok:<same>"
            local req = fread("sdmp_phase.txt") or ""
            local r, t, ak, hn = req:match("^set:(%a+):(%a+):?(%a*):?(%w*)$")
            if r then
                repMove(r == "on")
                trustClient(t == "on")
                A.acks(ak == "fast")
                A.hostNet(hn)
                fwrite("sdmp_phase.txt", "ok:" .. r .. ":" .. t .. ":" .. ak .. ":" .. hn)
                alog(("phase: replicate movement %s, server corrections %s"):format(r, t == "on" and "off" or "on"))
            end
            if A.ztest then (A.test == "downed" and A.dTick or (A.test == "door" and A.doorTick) or (A.test == "persist" and A.persistTick) or (A.test == "well" and A.wellTick) or (A.test == "loot" and A.lootTick) or (A.test == "build" and A.buildTick) or (A.test == "pick" and A.pkTick) or (A.test == "combat" and A.cbTick) or (A.test == "vehicle" and A.vhTick) or (A.test == "skills" and A.skTick) or (A.test == "cloth" and A.clTick) or (A.test == "quest" and A.qTick) or (A.test == "apart" and A.apTick) or (A.test == "walk" and A.wkTick) or (A.test == "bunker" and A.bkTick) or A.zTick)() end
            A.serveT = (A.serveT or 0) + 1
            if A.test == "steam" then
                if A.serveT == 5 then pcall(A.steamProbe3) end
                if A.serveT == 8 then fwrite("sdmp_done.txt", "1") end
            end
            if A.quit and A.serveT > 300 then
                alog("FAIL: no finished client after 5 min - quitting")
                A.step = "quit"; console("quit"); return
            end
            if A.quit and (fread("sdmp_done.txt") or ""):find("1") then
                -- on a busy PC the joiner loads slower and is still checking:
                -- quitting under it failed the door test and crashed the loot one
                if (A.test == "door" or A.test == "loot") and not (fread("sdmp_cdone.txt") or ""):find("1") then
                    A.cwait = (A.cwait or 0) + 1
                    if A.cwait == 1 then alog("waiting for the joiner's last check") end
                    if A.cwait <= 40 then return end
                    alog("the joiner's last check never came")
                end
                alog("client finished - quitting")
                A.step = "quit"
                console("quit")
            end
        end
    end

    -- -------------------------------------------------------------- client
    local function startRun()
        local p, pc = myPawn()
        A.hookRun()

        if not A.capped then A.capped = true; console("t.MaxFPS 60") end
        A.run = { frames = 0, phase = "walk", n = 0, sprintOk = nil }
        alog("scripted run: 3s walk, then sprint + snaptrace, turning halfway")
    end

    A.startRun = startRun

    local function clientTick()
        if A.step == "init" then
            if not UEHelpers.GetPlayerController() then return end
            if (not A.play or A.pt) and not (fread("sdmp_ready.txt") or ""):find("1") then
                A.t = A.t + 1
                if A.t % 10 == 1 then alog("waiting for host to be ready") end
                if A.t > 480 then alog("FAIL: host never became ready"); A.step = "dead" end
                return
            end
            if not A.useSteam then ExecuteInGameThread(setIpDriver) end
            -- The menu runs inside PersistentLevel - the same map we're about
            -- to join. Joining straight from it loads PersistentLevel while
            -- the old copy is still in memory, and the async loader dies on
            -- RecastNavMesh-Default ("found in memory ... does not have all
            -- load flags"). Hop through the engine's empty Entry map first so
            -- the old world is fully gone before the join.
            -- test.bat now starts the client straight on Entry, so it never
            -- loads PersistentLevel before joining. The hop below only runs if
            -- it was launched some other way.
            local wname = safe(function() return UEHelpers.GetWorld():GetFName():ToString() end, "?")
            alog("client starting on map " .. wname)
            if wname ~= "Entry" then console("open /Engine/Maps/Entry") end
            A.step, A.t = "entry", 0
        elseif A.step == "entry" then
            A.t = A.t + 1
            if A.t == 4 then
                pcall(function()
                    StaticFindObject("/Script/Engine.Default__KismetSystemLibrary"):CollectGarbage()
                end)
            end
            if A.t >= 6 then
                -- Navmesh replication was already off (bReplicates=false), so
                -- that theory's dead. But it's also bNetLoadOnClient=false: the
                -- client destroys its own copy while loading the map. If any
                -- replicated actor (a zombie's AI, say) points at it, the
                -- client's package map resolves that path by async-loading
                -- PersistentLevel again, finds the destroyed export, and dies
                -- with exactly this error. With async net loading off it just
                -- resolves to null instead.
                console("net.AllowAsyncLoading 0")
                CS.big = nil
                pcall(CS.bigMsg)
                A.noClientNav()
                alog("on Entry map, old world released - connecting")
                A.step, A.t = "connect", 0
            end
        elseif A.step == "connect" then
            -- The Entry map hands us a standalone DefaultPawn, so "have a pawn"
            -- isn't enough - wait for our own character, owned by the server.
            -- (First auto run took the DefaultPawn as joined, never connected,
            -- then crashed in a hook on a class the Entry hop had unloaded.)
            local p = myPawn()
            if p and className(p) == "BP_PlayerCharacter_C"
               and (ROLE[safe(function() return p.Role end, -1)] or "") == "AutonomousProxy" then
                A.step, A.t = "joined", 0; return
            end
            pcall(BD.NT.hook)
            if CS.menuWait() then A.t, A.wait = 1, true end
            if A.wait and CS.worldAt then A.t, A.wait, CS.worldAt = 0, nil, nil end
            if A.t % 45 == 0 then
                local addr = A.joinAddr or "127.0.0.1"
                if not addr:find(":") then addr = addr .. ":7777" end
                alog("connecting to " .. addr)
                console("open " .. addr)
            end
            A.t = A.t + 1
            if A.play and not A.rejoin and not A.useSteam and A.t > 5 then
                -- no answer: we sit on the black Entry map, or the engine has
                -- already dropped us back on the menu
                local w = UEHelpers.GetWorld()
                local wn = dnValid(w) and safe(function() return w:GetFName():ToString() end, "?") or "?"
                local nd = dnValid(w) and safe(function() return w.NetDriver end, nil)
                local on = dnValid(nd) and dnValid(safe(function() return nd.ServerConnection end, nil))
                A.offMap = (wn ~= "Entry" and wn ~= "?" and not on) and (A.offMap or 0) + 1 or 0
                if wn == "Entry" and A.t >= 40 then A.LN.giveUp("no answer"); return end
                if A.offMap >= 3 then A.LN.giveUp("dropped back to " .. wn); return end
            end
            if A.t > (A.rejoin and 480 or 120) then
                alog("FAIL: never got a pawn after " .. (A.rejoin and "8" or "2") .. " min"); A.step = "dead"
                if A.play then pcall(dnNotify, "Couldn't join - check the IP and that the host's UDP port 7777 is open", UEHelpers.GetPlayerController()) end
            end
        elseif A.step == "joined" then
            A.tron = false
            local p = myPawn()
            local role = ROLE[safe(function() return p.Role end, -1)] or "?"
            alog("have pawn " .. className(p) .. " role=" .. role)
            if A.play and not p then   -- gone again already: calling into a closing world crashes the game
                A.step, A.t = "playing", 0
                return
            end
            -- the client's main menu never closes on its own; take it down
            -- rather than clicking Continue, which runs the client's own
            -- save-load flow
            -- every copy: each key pressed while loading adds one
            for _, m in ipairs(safe(function() return FindAllOf("MenuWidget_C") end, nil) or {}) do
                if m:IsValid() and safe(function() return m:IsInViewport() end, false) then
                    alog("removing main menu -> " .. tostring(pcall(function() m:RemoveFromParent() end)))
                end
            end
            fixInput2()
            buildUI()
            if A.play then
                alog("joined - playing")
                pcall(A.LN.quitHook)
                if A.LN.saveIp then fwrite("sdmp_last_ip.txt", A.LN.saveIp .. "\n"); A.LN.saveIp = nil end
                pcall(CS.clearPressAnyKey)
                gameDelay(3000, function() pcall(CS.clearPressAnyKey) end)
                gameDelay(2000, function() pcall(dnNotify, "Joined the host's game", myPawn()) end)
                A.step, A.t = "playing", 0
                return
            end
            if A.test == "zombie" or A.test == "downed" or A.test == "door" or A.test == "persist" or A.test == "well" or A.test == "loot" or A.test == "build" or A.test == "pick" or A.test == "combat" or A.test == "vehicle" or A.test == "skills" or A.test == "cloth" or A.test == "quest" or A.test == "apart" or A.test == "walk" or A.test == "bunker" then
                -- no client-side god: we want the damage to land
                alog("zombie test: standing still, host drives it")
                A.step, A.t = "zwait", 0
                return
            end
            console("god")
            A.step, A.t = "settle", 0
        elseif A.step == "settle" then
            A.t = A.t + 1
            -- phase 1 has host settings too (host fps 60): request them first
            if not A.p1sent then
                A.p1sent = true
                A.want = "ok:on:off:default:fps60"
                fwrite("sdmp_phase.txt", "set:on:off:default:fps60")
            end
            if A.t >= 5 and ((fread("sdmp_phase.txt") or "") == A.want or A.t > 20) then
                startRun(); A.step = "running"
            end
        elseif A.step == "running" then
            local mp = myPawn()
            if mp then A.mon("client-own", mp) end
            if A.run and A.run.phase == "done" then
                -- Same scripted run under each host setting. Run B of the last
                -- test (corrections off) still snapped - every snap a pull
                -- BACK of ~11 units with no move RPC at all. Something local
                -- is restoring an older position. Prime suspect: replicated
                -- movement (the server's lagging copy) being applied to our
                -- own pawn, so phase 2 turns that off.
                -- repmove off is out: the MON lines showed the host's copy of
                -- the client frozen in place while the client's own pawn
                -- covered ~10,000 units a second at a reported 400 - the
                -- server stops simulating the client entirely, so "no snaps"
                -- there meant nothing. Back to normal vs no-corrections, now
                -- with the host tracing its copy of the client frame by frame.
                -- Last run: no-corrections still snapped 31 times (normal 32), so
                -- the server isn't causing it. The host's copy only advances
                -- when a move packet lands, which is normal. The snaps are
                -- client-local. Suspect: move combining. At 240 fps the client
                -- merges several frames into one packet, and when it merges it
                -- rewinds to the start of the pending move and re-simulates the
                -- lot - any difference between that and the frame-by-frame
                -- result (we're turning, accel ramps) is a visible pop. Test it
                -- with combining off, and separately with the frame rate capped
                -- (fewer frames per packet = less combining).
                -- At a 60fps cap the raw series is unambiguous: every frame is
                -- 17ms, and the pawn moves exactly 0, 1, 2 or 3 frames' worth
                -- (0 / 12.5 / 25 / 37.5) - a frame of movement goes missing
                -- and turns up on a neighbouring frame. The mesh does the same,
                -- so it's on screen. Stalls come about every 6-8 frames, close
                -- to the rate of move responses (~13/s). Now both phases at
                -- 60fps so the steps stay clean: normal vs server corrections
                -- off. If the stalls survive with corrections off, it's acks
                -- or the client's own tick; if they vanish, it's corrections.
                -- Result: corrections off -> 0 catch-ups but still 50 stalled
                -- frames. So frames of movement are genuinely LOST on the
                -- client (corrections were putting them back). The client CMC
                -- skips performing a move when it can't allocate a saved move -
                -- the saved-move buffer only drains when the server acks, and
                -- the server only acks every NetworkMinTimeBetweenClientAckGoodMoves
                -- (0.1s by default; ~13 responses/s is what we see). Test: have
                -- the host ack every move.
                -- Fast acks (480 responses instead of 119) changed nothing: 77
                -- stalls vs 75. Saved-move starvation is out. This run is one
                -- normal 60fps phase with per-frame movement-component state on
                -- every stalled frame.
                -- Control run result: with the HOST capped at 60fps too, the
                -- client dropped from ~70 stalls to 11 and looked better. On a
                -- listen server the net driver sends every host frame (~180/s
                -- uncapped). Test whether it's the host's send rate:
                --   1 host uncapped (baseline)
                --   2 host NetDriver.MaxNetTickRate = 60 (host keeps its fps)
                --   3 host capped at 60fps (repeat of the control)
                -- FOUND THE LEVER. host uncapped 77 stalls, host net tick 60 95
                -- (send rate isn't it), host fps 60 -> 1 stall, 1 snap. It's
                -- the host's FRAME RATE. Now map it out:
                --   1 host 60 / client 60   (confirm)
                --   2 host 120 / client 60  (is it the ratio, or just "host fast"?)
                --   3 host 60 / client uncapped
                -- Note this is two games on one PC, so part of it may be the
                -- uncapped host hogging the machine rather than the netcode.
                -- That didn't hold up: this run host60/client60 had 80 stalls
                -- (last run: 1) and host120/client60 had 11. Same settings,
                -- opposite results, and Mason saw it come and go within one
                -- run, plus black flashes getting worse until a crash. That
                -- reads like the PC itself: two full UE5 games on one GPU
                -- fighting for VRAM and time. Both instances now start at
                -- the lowest graphics settings, and the same setting runs
                -- three times so we can see how much it varies on its own.
                local PHASES = {
                    { name = "low gfx #1", rep = "on", trust = "off", acks = "default", net = "fps60", on = {}, off = {} },
                    { name = "low gfx #2", rep = "on", trust = "off", acks = "default", net = "fps60", on = {}, off = {} },
                    { name = "low gfx #3", rep = "on", trust = "off", acks = "default", net = "fps60", on = {}, off = {} },
                }
                A.PH = PHASES
                A.results = A.results or {}
                A.phase = A.phase or 1
                A.results[A.phase] = { snaps = st.lastSnaps, counts = st.lastCounts or {},
                    stalls = st.lastStalls, doubles = st.lastDoubles,
                    speed = A.run and A.run.lastSpeed or -1 }
                alog(("phase %d (%s): %s snaps"):format(A.phase, PHASES[A.phase].name, tostring(st.lastSnaps)))
                for _, c in ipairs(PHASES[A.phase].off or {}) do console(c) end
                if A.phase < #PHASES then
                    A.phase = A.phase + 1
                    local ph = PHASES[A.phase]
                    for _, c in ipairs(ph.on or {}) do console(c) end
                    local tail = ph.rep .. ":" .. ph.trust .. ":" .. (ph.acks or "") .. ":" .. (ph.net or "")
                    A.want = "ok:" .. tail
                    fwrite("sdmp_phase.txt", "set:" .. tail)
                    A.step, A.t = "waitB", 0
                else
                    local parts = {}
                    for i, ph in ipairs(PHASES) do
                        local r = A.results[i] or {}
                        parts[#parts+1] = ("%s=%s snaps, %s stalls, %s catch-ups (top speed %s)"):format(
                            ph.name, tostring(r.snaps), tostring(r.stalls), tostring(r.doubles), tostring(r.speed))
                    end
                    alog("PHASE RESULT: " .. table.concat(parts, " | "))
                    fwrite("sdmp_done.txt", "1")
                    A.step, A.t = "finished", 0
                end
            end
        elseif A.step == "waitB" then
            A.t = A.t + 1
            if (fread("sdmp_phase.txt") or "") == A.want then
                alog("host confirmed " .. A.want .. " - next run")
                startRun(); A.step = "running"
            elseif A.t > 20 then
                alog("FAIL: host never confirmed " .. tostring(A.want)); fwrite("sdmp_done.txt", "1"); A.step, A.t = "finished", 0
            end
        elseif A.step == "playing" then
            -- nothing to drive; just notice if we lose the host
            A.t = A.t + 1
            if A.t == 20 then pcall(CS.gearCensus, "client"); pcall(CS.widgetCensus, "client"); pcall(CS.weatherBrief, "client") end
            if A.t == 60 or A.t == 90 then pcall(CS.weatherBrief, "client+" .. A.t); pcall(CS.skyLink, "client+" .. A.t) end
            if not myPawn() then
                A.lost = (A.lost or 0) + 1
                if A.lost == 15 then alog("no pawn for 15s - disconnected?") end
            else
                A.lost = 0
            end
            -- the host changed maps (tutorial, back to the menu, new game) and
            -- we were dropped: go through Entry and join again
            local w = UEHelpers.GetWorld()
            local nd = dnValid(w) and safe(function() return w.NetDriver end, nil)
            local connected = dnValid(nd) and safe(function() return nd.ServerConnection end, nil)
            if dnValid(connected) then A.off = 0 else A.off = (A.off or 0) + 1 end
            -- The host loaded a save: the game takes the map out and puts it back
            -- here as well, but the sky and the rest that comes from the host don't
            -- come back. Black screen, and a fall through the missing ground, until
            -- they left and joined again (Mekutama). Do that now.
            local wk = dnValid(connected) and (PJ.W.key() or "gone")
            if wk then   -- (one look without a sky can be a hiccup)
                if dnValid(safe(function() return FindFirstOf("Ultra_Dynamic_Sky_C") end, nil)) then A.dark = 0 else A.dark = (A.dark or 0) + 1 end
                if A.dark >= 3 then wk = "gone" end
            end
            local moved = wk and A.home and wk ~= A.home
            if A.t <= 3 then A.home = nil elseif not A.home and wk and wk ~= "gone" then A.home = wk end
            -- We're in, but the host is in the main menu: there is no world to see.
            -- Go in again when the host has one.
            if CS.menuWait() and not A.home then A.wait = true end
            if A.wait and CS.worldAt then moved = true end
            if moved then CS.worldAt, A.wait = nil, nil end
            if A.off >= 5 or moved then
                A.off, A.lost, A.home = 0, 0, nil
                alog(moved and "the host loaded another world - rejoining" or "lost the host - rejoining")
                pcall(dnNotify, moved and "The host loaded a save - rejoining..." or "The host changed maps - rejoining...", myPawn() or UEHelpers.GetPlayerController())
                A.rejoin = true
                console("open /Engine/Maps/Entry")
                A.step, A.t = "entry", 0
            end
        elseif A.step == "zwait" then
            A.t = A.t + 1
            if A.test == "downed" and A.t % 6 == 0 then DN.census("client t=" .. A.t) end
            if A.test == "downed" then
                local me = myPawn()
                local ml = me and safe(function() return me:K2_GetActorLocation() end, nil)
                local want = false
                for _, o in ipairs(safe(function() return FindAllOf("BP_PlayerCharacter_C") end, nil) or {}) do
                    if dnValid(o) and me and o:GetAddress() ~= me:GetAddress() and dnState(o) ~= "up" then
                        local ol = safe(function() return o:K2_GetActorLocation() end, nil)
                        if ml and ol and math.sqrt((ol.X - ml.X)^2 + (ol.Y - ml.Y)^2) < 400 then want = true end
                    end
                end
                if want and not A.cRev then alog("DT(client): partner down next to me - crouching via Svr_Crouch -> " .. tostring(A.realCrouch(me, true))) end
                if want and A.t % 3 == 0 and not DN.isCrouching(me) then A.realCrouch(me, true) end
                if not want and A.cRev then alog("DT(client): partner back up - uncrouch"); A.realCrouch(me, false) end
                A.cRev = want
            end
            if A.t == 20 or A.t == 40 then pcall(CS.dumpSlots, "client t=" .. A.t) end
            -- and again 10s after a respawn, in the new body
            if RS.n and RS.n ~= A.rsSeen then A.rsSeen = RS.n; A.rsCheck = A.t + 10 end
            if A.t == 22 or A.t == A.rsCheck then local ok, e = pcall(A.gearCheck); if not ok then alog("GEAR RESULT(client): FAIL " .. tostring(e)) end end
            if A.test == "door" then pcall(A.doorClient) end
            if A.test == "well" then pcall(A.wellClient) end
            if A.test == "cloth" then pcall(A.clClient) end
            if A.test == "bunker" then pcall(A.bkClient) end
            if A.test == "quest" then pcall(A.qClient); pcall(A.qClient2) end
            if A.test == "loot" then pcall(A.lootClient) end
            if A.test == "build" then pcall(A.buildClient) end
            if A.test == "pick" then pcall(A.pkClient) end
            if A.test == "combat" then pcall(A.cbClient) end
            if A.test == "vehicle" then pcall(A.vhClient) end
            if A.test == "apart" then pcall(A.apClient) end
            if A.test == "walk" then pcall(A.wkClient) end
            local fin = (fread("sdmp_done.txt") or ""):find("1")
            if fin and (A.test == "door" or A.test == "loot") and not (fread("sdmp_cdone.txt") or ""):find("1") then
                A.cwait = (A.cwait or 0) + 1   -- my own last check comes first
                if A.cwait <= 40 then fin = nil end
            end
            if fin or A.t > (A.test == "downed" and 260 or 120) then
                if A.test == "downed" then DN.census("client final") end
                A.step, A.t = "finished", 0
            end
        elseif A.step == "finished" then
            A.t = A.t + 1
            if A.quit and A.t >= 5 then A.step = "quit"; console("quit") end
        end
    end

    -- The run is driven from the pawn's own tick so input is applied once per
    -- frame - driving it from LoopAsync would make the input itself uneven.
    -- Registered lazily: a BP function can't be hooked until its class loads,
    -- which is after the menu.
    A.hookRun = function()
        if A.runHooked then return end
        A.runHooked = true
        local ok, err = pcall(function()
        RegisterHook(BPC .. "ReceiveTick", function(ctx)
            local r = A.run
            if not r or r.phase == "done" then return end
            pcall(function()
                local p = ctx:get()
                if p:IsLocallyControlled() ~= true then return end
                local pc = p.Controller
                r.frames = r.frames + 1
                if r.phase == "walk" then
                    if r.frames == 1 then r.t0 = os.clock() end
                    if os.clock() - r.t0 > 3 then
                        r.phase = "sprint"
                        r.sprintOk = pcall(function() p:Event_Sprint() end)
                        alog("Event_Sprint -> " .. tostring(r.sprintOk))
                        snapTrace()
                        fwrite("sdmp_htrace.txt", "go")
                        r.t1 = os.clock()
                    end
                elseif r.phase == "sprint" then
                    -- turn gently in the second second
                    if os.clock() - r.t1 > 1.0 then pcall(function() pc:AddYawInput(0.15) end) end
                    if not st.on and os.clock() - r.t1 > 1.0 then
                        pcall(function() p:Event_StopSprint() end)
                        local spd = safe(function()
                            local v = p.CharacterMovement.Velocity
                            return math.sqrt(v.X*v.X + v.Y*v.Y) end, -1)
                        alog(("RESULT: snaptrace done, last speed %.0f, sprint call %s"):format(
                            spd, tostring(r.sprintOk)))
                        r.phase = "done"
                        return
                    end
                    if os.clock() - r.t1 > 15 then alog("FAIL: snaptrace never finished"); r.phase = "done"; return end
                end
                pcall(function()
                    local v = p.CharacterMovement.Velocity
                    local sp = math.sqrt(v.X*v.X + v.Y*v.Y)
                    if sp > (r.lastSpeed or 0) then r.lastSpeed = math.floor(sp) end
                end)
                local yaw = pc:GetControlRotation().Yaw * math.pi / 180
                p:AddMovementInput({ X = math.cos(yaw), Y = math.sin(yaw), Z = 0.0 }, 1.0, false)
            end)
        end)
        end)
        alog("run hook registered = " .. tostring(ok) .. (ok and "" or (" " .. tostring(err))))
    end

    -- FOUND IT (trace run 1). During the join the client constructs its own
    -- RecastNavMesh_<n> in PersistentLevel - spawned, not loaded. That's the
    -- client's navigation system auto-creating nav data for the "Default"
    -- agent, which it names RecastNavMesh-Default. It does that while the map
    -- package is still streaming in, so when the loader reaches the real
    -- RecastNavMesh-Default export it finds a same-named object already in
    -- memory that it didn't load -> "found in memory ... does not have all
    -- load flags". (The client has a nav system even on Entry: AbstractNavData
    -- began play there.) Clients never path-find here, so tell the nav system
    -- not to create nav data on its own - on the CDO, so the new world's
    -- instance inherits it, and on the current instance for good measure.
    A.noClientNav = function()
        local function patch(ns, tag)
            if not (ns and safe(function() return ns:IsValid() end, false)) then return end
            local before = safe(function() return ns.bAutoCreateNavigationData end, "?")
            local cs = safe(function() return ns.bAllowClientSideNavigation end, "?")
            pcall(function() ns.bAutoCreateNavigationData = false end)
            alog(("nav %s %s: bAutoCreateNavigationData %s -> %s, bAllowClientSideNavigation=%s"):format(
                tag, className(ns), tostring(before),
                tostring(safe(function() return ns.bAutoCreateNavigationData end, "?")), tostring(cs)))
        end
        patch(StaticFindObject("/Script/NavigationSystem.Default__NavigationSystemV1"), "CDO")
        local w = UEHelpers.GetWorld()
        local inst = w and safe(function() return w.NavigationSystem end, nil) or nil
        if inst and safe(function() return inst:IsValid() end, false) then
            patch(inst, "world")
            -- a game subclass would have its own CDO
            local cdo = safe(function() return inst:GetClass():GetCDO() end, nil)
            patch(cdo, "subclass CDO")
        end
    end

    -- --------------------------------------------------- join crash trace
    -- Four guesses at the RecastNavMesh join crash have been wrong, so stop
    -- guessing and record. On the client, from boot until we have a pawn:
    --   * every RecastNavMesh constructed (the crash says an export was
    --     already in memory without load flags - who made it, and when?)
    --   * the first BeginPlay of each class (the crash stack runs through
    --     ProcessEvent, so some Blueprint is triggering the load)
    --   * every SD_GameInstance function call (the game instance survives
    --     map loads, so its hooks can't go stale like a level's would)
    -- The last lines before the crash name the culprit.
    A.trace = function()
        if A.traced then return end
        A.traced = true
        A.tron = true
        local seen = {}
        local function tlog(s)
            if A.tron then log("TRACE " .. s) end
        end
        pcall(function()
            NotifyOnNewObject("/Script/NavigationSystem.RecastNavMesh", function(o)
                tlog("NEW RecastNavMesh " .. safe(function() return o:GetFullName() end, "?"))
            end)
        end)
        pcall(function()
            RegisterBeginPlayPreHook(function(ctx)
                if not A.tron then return end
                pcall(function()
                    local a = ctx:get()
                    local c = className(a)
                    if not seen[c] then
                        seen[c] = true
                        tlog("BeginPlay " .. c)
                    end
                end)
            end)
        end)
        pcall(function()
            local gi = UEHelpers.GetGameInstance()
            local cls = gi:GetClass()
            local path = safe(function() return cls:GetFullName() end, "")
            path = path:match("^%S+%s+(.+)$") or path
            local n = 0
            cls:ForEachFunction(function(fn)
                local name = safe(function() return fn:GetFName():ToString() end, "")
                if name ~= "" and not name:find("Ubergraph") and not name:find("DelegateSignature") then
                    if pcall(function()
                        RegisterHook(path .. ":" .. name, function() tlog("GI " .. name) end)
                    end) then n = n + 1 end
                end
            end)
            alog("trace: hooked " .. n .. " game instance functions on " .. path)
        end)
        alog("trace armed")
    end

    -- -------------------------------------------------------------- start
    local function boot()
        local cl = cmdline()
        A.role = cl:match("%-sdmprole=(%a+)")
        if A.role then
            LOGF.path = modDir() .. "\\sdmp_" .. A.role .. ".log"
            pcall(function() local f = io.open(LOGF.path, "w"); if f then f:close() end end)
        end
        A.auto = cl:find("%-sdmpauto") ~= nil
        A.dev = cl:find("%-sdmpdev") ~= nil   -- probes (sdmp_lua.txt) in a real co-op session
        if A.auto or A.role then LOGF.verbose = true end
        A.quit = cl:find("%-sdmpquit") ~= nil
        A.test = cl:match("%-sdmptest=(%a+)")
        A.useSteam = A.test == "steam"
        -- co-op straight from the command line (shortcuts, playtest.bat)
        if cl:find("%-sdmplowgfx") then console("scalability 0"); console("r.ScreenPercentage 50") end
        A.pt = cl:find("%-sdmpplaytest") ~= nil   -- one-PC play test: host auto-Continues, joiner waits for it
        -- Steam "Join Game" / accepted invite: Steam starts us with the host's connect string
        local sj = cl:match("[%+%-]sdmpjoin=(%S+)")
        if sj and not A.role then
            log("SDMP: started from a Steam join - joining " .. sj)
            A.startPlay("client", sj)
            return
        end
        local pm = cl:match("%-sdmpplay=(%S+)")
        if pm and not A.role then
            if pm == "host" then A.startPlay("host", nil)
            elseif pm == "f8" then   -- the same as pressing F8 once the main menu is up
                local n = 0
                gameLoop(1000, function()
                    n = A.LN.menuUp() and n + 1 or 0
                    if n < 5 then return false end
                    A.LN.join()
                    return true
                end)
            else
                local addr = pm:match("^join:(.+)$")
                if addr then A.startPlay("client", addr) end
            end
            return
        end
        if not A.role then return end
        alog(("boot: auto=%s quit=%s dir=%s"):format(tostring(A.auto), tostring(A.quit), modDir()))
        if not A.auto then return end
        -- two games share one GPU in a test run; keep both light
        console("scalability 0")
        console("r.ScreenPercentage 50")
        -- join-crash trace retired: the cause is found and fixed, and its
        -- always-on BeginPlay/NewObject hooks are the prime suspect for the
        -- UE4SS access violation the client hit right after joining
        -- if A.role == "client" then A.trace() end
        A.startLoop()
    end

    A.startLoop = function()
        if A.looping then return end
        A.looping = true
        gameLoop(1000, function()
            if A.play and A.role == "host" and not A.useSteam then pcall(A.LN.hosting) end
            local ok, err = pcall(A.role == "host" and hostTick or clientTick)
            if not ok then alog("tick error in step " .. A.step .. ": " .. tostring(err)) end
            if A.step == "dead" and A.quit then A.step = "quit"; console("quit") end
            local stop = A.step == "dead" or A.step == "quit"
            if stop then A.looping = false end
            return stop
        end)
    end

    -- ------------------------------------------------------------- play
    -- The same steps as the test runs, minus the test parts, started from the
    -- main menu console:
    --   host:   sdmp_host            then Continue / Load your save as usual
    --   joiner: sdmp_join <ip>       (or ip:port; default port 7777)
    -- Since the November 2026 update, SurrounDead starts Steam networking
    -- (OnlineSubsystemSteam + SteamSockets) when Steam launches it. That
    -- replaces the default socket subsystem, so our IpNetDriver can't bind and
    -- ?listen comes back with no net driver. [OnlineSubsystemSteam]
    -- bUseSteamNetworking=False in the user Engine.ini turns it off (Steam
    -- itself, achievements and the overlay stay on). Config is read at engine
    -- start, so if we had to add it now, co-op works from the next start.
    -- The game deletes that Engine.ini during startup, after the engine has
    -- read it, so we can't tell from the file whether it was in effect: write
    -- it on every Steam start, and keep a marker in our own folder that says
    -- we've written it before (so it was there when this start read config).
    -- Without Steam (-nosteam, or the exe started directly) the setting does
    -- nothing, so leave the user's config as it was: take it out again (and
    -- the marker) and don't write it.
    A.steamNetIni = function()
        local la = os.getenv("LOCALAPPDATA")
        if not la then return nil end
        return la .. "\\SurrounDead\\Saved\\Config\\Windows\\", "Engine.ini"
    end
    A.steamNetDecide = function()
        if A.steamNetDone then return end
        A.steamNetDone = true
        local dir, name = A.steamNetIni()
        if not dir then return end
        local path = dir .. name
        local mk = modDir() .. "\\sdmp_steamnet.txt"
        local f = io.open(path, "r")
        local txt = f and f:read("*a") or ""
        if f then f:close() end
        local sec = txt:match("%[OnlineSubsystemSteam%]([^%[]*)")
        local hasKey = sec ~= nil and sec:lower():find("busesteamnetworking%s*=%s*false") ~= nil
        local m = io.open(mk, "r")
        local wroteBefore = m ~= nil
        if m then m:close() end
        local steamOn = safe(function() return A.steamUp() end, false)
        local function save(t)
            local w = io.open(path, "w")
            if not w then os.execute('mkdir "' .. dir .. '" >nul 2>nul'); w = io.open(path, "w") end
            if w then w:write(t); w:close(); return true end
            return false
        end
        local function strip(t)
            t = t:gsub("[Bb][Uu]se[Ss]team[Nn]etworking%s*=[^\n]*\n?", "")
            t = t:gsub("%[OnlineSubsystemSteam%]%s*\n(%s*%[)", "%1")
            t = t:gsub("%[OnlineSubsystemSteam%]%s*$", "")
            return t
        end
        if not steamOn then
            A.steamNetBlocked = false
            if hasKey then
                save(strip(txt))
                log("SDMP: Steam isn't running - took the Steam networking setting back out of " .. path)
            end
            if wroteBefore then os.remove(mk) end
            return
        end
        A.steamNetBlocked = not (hasKey or wroteBefore)
        if hasKey then return end
        local add = "[OnlineSubsystemSteam]\nbUseSteamNetworking=False\n"  -- text mode: \n becomes CRLF
        local t = strip(txt)
        if #t > 0 and not t:find("\n$") then t = t .. "\n" end
        t = t .. (#t > 0 and "\n" or "") .. add
        if save(t) then
            if not wroteBefore then
                local mw = io.open(mk, "w")
                if mw then mw:write("Engine.ini [OnlineSubsystemSteam] bUseSteamNetworking=False written by the co-op mod\n"); mw:close() end
                log("SDMP: turned off Steam networking in " .. path .. " (co-op works from the next start)")
            end
        else
            log("SDMP: couldn't write " .. path .. " - co-op needs -nosteam in Steam's launch options")
        end
    end
    -- SteamCore needs a moment after load to report whether Steam is up
    gameDelay(20000, function() A.steamNetDecide() end)

    local function startPlay(role, addr)
        A.startPlayCalled = true
        if A.looping then log("SDMP: co-op is already running (" .. tostring(A.role) .. ")"); return end
        -- Steam networking (on when Steam starts the game) stops the listen
        -- server from opening. steamNetSetup() turns it off in the game's
        -- user Engine.ini at load, which takes effect from the next start.
        pcall(A.steamNetDecide)
        if A.steamNetBlocked then
            log("SDMP: Steam networking was on at start - co-op needs one restart")
            A.nosteamMsg = "Co-op is set up now - restart the game once, then press " .. (role == "host" and "F7" or "F8") .. " again"
            pcall(dnNotify, A.nosteamMsg, UEHelpers.GetPlayerController(), 12.0)
            pcall(function() local f = io.open(modDir() .. "\\sdmp_" .. role .. ".log", "w"); if f then f:write(A.nosteamMsg .. "\n"); f:close() end end)
            return
        end
        A.role, A.play, A.auto, A.quit, A.test = role, true, false, false, nil
        A.joinAddr = addr
        CS.leaving = nil
        -- nothing from an earlier game in this session: the old world's name made a
        -- joiner who came back after quitting think the host had loaded another one,
        -- and travelling again in the middle of joining crashed the game
        A.home, A.off, A.lost, A.dark, A.rejoin, A.offMap, A.wait = nil, nil, nil, nil, nil, nil, nil
        if role == "host" then
            A.useSteam = (A.cfg.connection or "ip"):lower() == "steam"
            if A.useSteam and not A.steamUp() then
                A.useSteam = false
                log("SDMP: connection=steam but Steam isn't running for this game - hosting over IP instead")
            end
        else
            A.useSteam = (addr or ""):lower():find("^steam%.") ~= nil
        end
        A.step, A.t, A.boot, A.lt = "init", 0, 0, 0
        A.handled, A.seen, A.dpSet = {}, {}, false
        LOGF.path = modDir() .. "\\sdmp_" .. role .. ".log"
        pcall(function() local f = io.open(LOGF.path, "w"); if f then f:close() end end)
        alog(role == "host" and "co-op: hosting" or ("co-op: joining " .. tostring(addr)))
        A.startLoop()
    end
    A.startPlay = startPlay

    -- ------------------------------------------------- joining without an IP
    -- F8 asks the network for a co-op game (sdmp_lan.dll, native/sdmp_lan.c)
    -- and joins it. Nobody answers: an IP the player copied, then join_ip from
    -- config.txt, then the last IP that worked. None of those: say what to do.
    -- If the dll can't be loaded, only join_ip and the last IP are left.
    local LN = { fn = {} }
    A.LN = LN
    LN.call = function(name)
        local f = LN.fn[name]
        if f == nil then
            local ok, a, b = pcall(package.loadlib, (modDir() .. "/sdmp_lan.dll"):gsub("/", "\\"), "sdmp_" .. name)
            f = ok and a or false
            LN.fn[name] = f
            if not f then log("LN: sdmp_lan.dll: " .. tostring(ok and b or a)) end
        end
        return f and pcall(f) or false
    end
    LN.say = function(txt, secs)
        log("LN: " .. txt)
        pcall(dnNotify, txt, myPawn() or UEHelpers.GetPlayerController(), secs or 8.0)
    end
    -- host, every second: answer searches, and say whether we can be joined yet
    LN.hosting = function()
        local line = SDMP_VERSION .. (A.step == "serving" and " ready" or " loading")
        if line ~= LN.line then LN.line = line; fwrite("sdmp_lan_host.txt", line .. "\n") end
        LN.call("host")
    end
    -- the addresses a friend could use, most useful first
    LN.myIps = function()
        if not LN.call("ips") then return {} end
        local vpn, lan = {}, {}
        for ip, gw, desc in (fread("sdmp_lan_ips.txt") or ""):gmatch("([%d%.]+)\t(%d)\t([^\r\n]*)") do
            local a, b = ip:match("^(%d+)%.(%d+)")
            a, b = tonumber(a), tonumber(b)
            local d = desc:lower()
            local v = (a == 26 or d:find("radmin")) and "Radmin VPN" or d:find("zerotier") and "ZeroTier"
                or (a == 100 and b >= 64 and b <= 127 or d:find("tailscale")) and "Tailscale"
                or (a == 25 or d:find("hamachi")) and "Hamachi"
            if v then vpn[#vpn + 1] = ip .. " (" .. v .. ")"
            elseif gw == "1" and a ~= 169 then lan[#lan + 1] = ip .. " (only on your network)" end
        end
        for _, x in ipairs(lan) do vpn[#vpn + 1] = x end
        return vpn
    end
    -- two messages: one is a single line on screen and would run off the side.
    -- The newest goes on top, so the main one comes last
    LN.hostMsg = function()
        local ips = LN.myIps()
        if #ips > 0 then LN.say("Not found that way? They copy your IP, then press F8: " .. table.concat(ips, ", ", 1, math.min(#ips, 3)), 20.0) end
        LN.say("Co-op: you're hosting. Friends on your network just press F8 in their main menu", 20.0)
    end
    LN.usable = function(ip)
        ip = (ip or ""):match("^%s*(.-)%s*$")
        if ip == "" or ip:find("^127%.0%.0%.1") or ip:lower() == "localhost" then return nil end
        return ip
    end
    LN.target = function()
        local clip = LN.call("clip") and LN.usable(fread("sdmp_lan_clip.txt")) or nil
        if clip then return clip, "the IP you copied" end
        local cfg = LN.usable(A.cfg.join_ip)
        if cfg then return cfg, "join_ip in config.txt" end
        local last = LN.usable(fread("sdmp_last_ip.txt"))
        if last then return last, "the last IP that worked" end
    end
    LN.found = function(txt, target)
        local best
        for ip, ver, state in txt:gmatch("([%d%.]+)\t(%S+) (%a+)") do
            local h = { ip = ip, ver = ver, ready = state == "ready" }
            if target and target:match("^[^:]+") == ip then h.ip = target; return h end
            if not best or (h.ready and not best.ready) then best = h end
        end
        return best
    end
    LN.inMenu = function()
        local pc = dnLocalPC()
        return not dnValid(pc and safe(function() return pc.Pawn end, nil))
    end
    LN.join = function()
        if LN.busy then log("LN: already looking"); return end
        local cfg = A.cfg.join_ip or ""
        if cfg:lower():find("^steam%.") then startPlay("client", cfg); return end
        pcall(A.steamNetDecide)
        if A.steamNetBlocked then startPlay("client", cfg); return end   -- says to restart first
        local target, from = LN.target()
        -- nothing can be shown on the black screen in between, so say it first
        local function go(addr, txt)
            LN.say(txt .. " The screen goes black for a bit")
            LN.busy = true
            gameDelay(3000, function()
                LN.busy = nil
                if not A.looping and LN.inMenu() then startPlay("client", addr) end
            end)
        end
        local function direct()
            if target then
                LN.saveIp = target
                go(target, "Joining " .. target .. " (" .. from .. ").")
            elseif not LN.fn.find then
                LN.say("sdmp_lan.dll is missing or blocked, so F8 can't look for your friend. Install the mod again, or put their IP in config.txt as join_ip", 14.0)
                LN.busy = nil
            else
                LN.say("No co-op game found on your network. Is your friend hosting (F7)? If they're somewhere else, get the IP on their screen, copy it, then press F8 again", 14.0)
                LN.busy = nil
            end
        end
        local function look()
            os.remove(fpath("sdmp_lan_found.txt"))
            fwrite("sdmp_lan_target.txt", (target or ""):match("^([%d%.]*)") .. "\n")
            return LN.call("find")
        end
        if not look() then direct(); return end
        LN.busy = true
        LN.say("Looking for your friend's game...", 3.0)
        local t, waited, told, misses = 0, 0, nil, 0
        gameLoop(250, function()
            local ok, stop = pcall(function()
                t = t + 1
                if A.looping or not LN.inMenu() then LN.busy = nil; return true end   -- they started something else
                if LN.again then
                    if t < LN.again then return false end
                    LN.again, t = nil, 0
                    look()
                    return false
                end
                local txt = fread("sdmp_lan_found.txt")
                if not (txt and txt:find("^done")) then
                    if t < 20 then return false end
                    log("LN: the search never finished")
                    txt = "done\n"
                end
                local h = LN.found(txt, target)
                if not h then
                    -- one that was loading can miss a search while its game is busy
                    misses = misses + 1
                    if told and misses < 10 then LN.again, t = 4, 0; return false end
                    direct(); return true
                end
                misses = 0
                log(("LN: found %s version %s %s"):format(h.ip, h.ver, h.ready and "ready" or "loading"))
                if h.ver ~= SDMP_VERSION then
                    LN.say(("Your friend's co-op mod is a different version. You have %s, they have %s. You both need the same one"):format(SDMP_VERSION, h.ver), 14.0)
                    LN.busy = nil
                    return true
                end
                if h.ready then
                    LN.saveIp = nil
                    go(h.ip, "Found your friend's game, joining.")
                    return true
                end
                waited = waited + 1
                if not told or waited % 12 == 0 then
                    told = true
                    LN.say("Found your friend's game. They're still loading in, you'll join by yourself when they're ready", 10.0)
                end
                LN.again, t = 8, 0
                return false
            end)
            if not ok then log("LN: " .. tostring(stop)); LN.busy = nil; stop = true end
            if stop then LN.again = nil end
            return stop
        end)
    end
    -- main menu (or its "press any key" screen) up and done loading
    LN.menuUp = function()
        local up = false
        for _, l in ipairs(safe(function() return FindAllOf("MainMenu_C") end, nil) or {}) do if l:IsValid() then up = true end end
        for _, w in ipairs(safe(function() return FindAllOf("LoadingScreenWidget_C") end, nil) or {}) do
            if w:IsValid() and safe(function() return w:IsInViewport() end, false) then up = false end
        end
        return up
    end
    -- the join didn't work: back to the main menu, and say so there
    LN.giveUp = function(why)
        local addr = tostring(A.joinAddr)
        alog("FAIL: couldn't join " .. addr .. " (" .. why .. ") - back to the main menu")
        A.step = "dead"
        local w = safe(function() return UEHelpers.GetWorld():GetFName():ToString() end, "?")
        if w == "Entry" then console("open PersistentLevel") end
        local n = 0
        gameLoop(1000, function()
            n = n + 1
            if not LN.menuUp() and n < 60 then return false end
            LN.say("Couldn't join " .. addr .. ". Check that your friend is in their game, that the IP is right, and that UDP port 7777 is open on their side", 14.0)
            return true
        end)
    end
    -- Joiner: "Quit to main menu". The game doesn't leave the session for that: it
    -- clears the world and loads its menu into it. A joiner was still connected, so
    -- the menu looked like the leftover one from joining and was taken down again:
    -- back in a half-built game with no way out (ShariDC). Leave for real, and don't
    -- join again by ourselves. The pause screen's class only loads when it first opens.
    LN.quitHook = function()
        local H = "/Game/Blueprints/HUD_Game.HUD_Game_C:Client_PauseGame"
        local P = "/Game/UI/Menus/PauseScreen/PauseScreen.PauseScreen_C:BndEvt__PauseScreen_QuitToMainMenuYesButton_K2Node_ComponentBoundEvent_5_ButtonPressed__DelegateSignature"
        local function left()
            if A.role ~= "client" or not A.looping or dnIsHost() then return end
            CS.leaving = true
            A.step, A.rejoin = "dead", nil   -- stops the loop, F8 works again
            alog("quit to the main menu - leaving the host's game")
            console("open PersistentLevel")
        end
        local f = StaticFindObject(H)
        if not dnValid(f) or LN.quitH == f:GetAddress() then return end
        local ok = pcall(RegisterHook, H, function()
            gameDelay(50, function()
                if A.role ~= "client" or not A.looping then return end
                local y = StaticFindObject(P)
                if not dnValid(y) or LN.quitY == y:GetAddress() then return end
                local good = pcall(RegisterHook, P, left)
                if good then LN.quitY = y:GetAddress() end
                log("UI: quit to main menu hook -> " .. tostring(good))
            end)
        end)
        if ok then LN.quitH = f:GetAddress() end
        log("UI: pause screen hook -> " .. tostring(ok))
    end
    RegisterConsoleCommandHandler("sdmp_host", function()
        ExecuteInGameThread(function() startPlay("host", nil) end)
        return true
    end)
    RegisterConsoleCommandHandler("sdmp_join", function(cmd, params)
        local addr = params and params[1]
        if not addr or addr == "" then
            log("SDMP: usage: sdmp_join <host IP>   e.g. sdmp_join 203.0.113.5")
            return true
        end
        ExecuteInGameThread(function() startPlay("client", addr) end)
        return true
    end)

    -- Settings file next to the mod (made with defaults the first time):
    --   join_ip         who F8 joins when it can't find a host itself
    --   friendly_fire   players can hurt each other (default off)
    --   bleed_out_seconds / revive_seconds
    local CFG_DEFAULT = [[
# SurrounDead Co-op settings. Lines starting with # are ignored.
#
# In the main menu: F7 = host a game, F8 = join one.
# On the same network F8 finds the host by itself. Otherwise copy the IP from
# the host's screen and press F8. You don't need to change anything in here.
# Over the internet the host needs UDP port 7777 forwarded on their router, or
# you both use a virtual LAN like Radmin VPN, ZeroTier or Tailscale.

# How friends reach you when you host (F7):
#   steam = through Steam, no port forwarding. Start the game from Steam.
#           Friends click "Join Game" on your Steam profile, or accept your
#           invite (press F9 while hosting). Their game must be closed when
#           they click it - Steam starts it and joins you.
#   ip    = they press F8 (see above)
connection=ip

# Optional: an IP for F8 to use when it finds nobody on your network and you
# haven't copied one (add :port if they changed it).
# steam.<their Steam id> also works and goes through Steam.
join_ip=

# can players hurt each other?
friendly_fire=false

# seconds a downed player has before bleeding out, and how long a revive takes
bleed_out_seconds=60
revive_seconds=5

# the host keeps joiners' characters (inventory, clothes, health) between
# sessions. Saved every 30 seconds while they play.
joiner_saves=true

# extra logging for bug reports (sdmp_host.log / sdmp_client.log)
debug=false
]]
    A.cfg = { join_ip = "", friendly_fire = "false", bleed_out_seconds = "60", revive_seconds = "5" }
    local function loadCfg()
        local txt = fread("config.txt")
        if not txt then fwrite("config.txt", CFG_DEFAULT); txt = CFG_DEFAULT end
        for line in txt:gmatch("[^\r\n]+") do
            local k, v = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
            if k and not line:match("^%s*#") then A.cfg[k] = v end
        end
        DN.friendlyFire = (A.cfg.friendly_fire or ""):lower() == "true"
        if (A.cfg.debug or ""):lower() == "true" then LOGF.verbose = true end
        PJ.enabled = (A.cfg.joiner_saves or "true"):lower() ~= "false"
        DN.BLEED = tonumber(A.cfg.bleed_out_seconds) or 60
        DN.REVIVE = tonumber(A.cfg.revive_seconds) or 5
        log(("settings: join_ip=%s friendly_fire=%s bleed_out=%ds revive=%ds"):format(
            tostring(A.cfg.join_ip), tostring(DN.friendlyFire), DN.BLEED, DN.REVIVE))
    end
    pcall(loadCfg)
    A.loadCfg = loadCfg
    local function inMenu()
        local pc = dnLocalPC()
        return not dnValid(pc and safe(function() return pc.Pawn end, nil))
    end
    RegisterKeyBind(Key.F7, function()
        ExecuteInGameThread(function()
            if A.looping then log("SDMP: co-op is already running"); return end
            if not inMenu() then log("SDMP: F7 hosts from the main menu"); return end
            pcall(loadCfg)
            startPlay("host", nil)
        end)
    end)
    RegisterKeyBind(Key.F8, function()
        ExecuteInGameThread(function()
            if A.looping then log("SDMP: co-op is already running"); return end
            if not inMenu() then log("SDMP: F8 joins from the main menu"); return end
            pcall(loadCfg)
            LN.join()
        end)
    end)
    RegisterKeyBind(Key.F9, function()
        ExecuteInGameThread(function() pcall(A.steamInvite) end)
    end)
    RegisterConsoleCommandHandler("sdmp_reload", function()
        ExecuteInGameThread(function() pcall(loadCfg) end)
        return true
    end)

    -- the command line is readable once the engine is up; give it a moment
    gameDelay(3000, boot)
end

log("SDMPDiag: auto mode - launch with -sdmprole=host|client -sdmpauto (tools/test.bat).")
