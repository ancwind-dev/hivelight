-- Compatibility: Chad Optimizer (Workshop 3850632691, mod id ChadOptimizer, checked against payloads 49, 52, 58, 62 and 77).
-- A performance mod: a Java agent (loaded through ZombieBuddy or its installer) patches the game, and
-- Lua pieces pace other mods' event handlers. Read for Hivelight 0.7.x, nothing in it touches what we
-- rely on:
--   * Java: no patch reads or changes OnWorldSound, OnHitZombie, OnZombieDead, setUseless, teleportTo or
--     setMovingSquareNow. Far zombies update less often (farLod, simSteps, tiered, zPace) and are drawn
--     cheaper (animLod, impostor): Hivelight moves unseen zombies instantly, the ones it walks are in
--     sight, inside the stock bubble. sightMemo caches isCanSee / isCouldSee per lighting update with
--     the same answers.
--   * Lua: the dispatcher steps OnTick handlers from media/lua/server at 20 Hz in singleplayer (srvTick;
--     ours in server/ use EveryOneMinute only) and paces OnZombieUpdate handlers of far zombies (ours is
--     Compat/Bandits: a useless zombie counts as "special" there and is updated every frame). LuaFrame
--     (pacing of any handler) is off unless chosen in its menu. The other throttles name their target
--     mods; Hivelight is not one of them.
--   * payload 52 (2026-12-07): zPace and zombieGate also update every frame a zombie the game wants at full
--     simulation level; still nothing on sounds, hits, setUseless or teleports. Its A-Life pieces
--     (ALifeHordePace, ALifeZombieFastPath, ALifeZombieSkip) wrap ProjectALife.HordeRelations.think
--     and its helpers by table assignment, as Compat/ProjectALife does: the wraps chain in either order.
--   * payload 77 (2026-12-17): still nothing on sounds, hits, setUseless or teleports. New: zgate (the
--     far-zombie pacing gate done in Java, same rule: useless and bandits every frame), cellspatial and
--     bldgspatial (new Lua lookups for other mods, nothing replaced), LeanBanditsUpdate (Bandits2's zombie
--     handler runs less often for plain zombies: it only clears our flag less often). And AutoSlowGates:
--     any mod's OnTick / OnRenderTick / OnPlayerUpdate handler that its Java analyzer proves does no work
--     is parked until a name it reads changes. Ours all do work, so none should be parked; this module
--     says in the log if one is (WARN), since a parked Brain would leave zombies on the street.
--   * beta payload 80 (2026-12-18, branch "beta", not the default): metagridmem loads map cells' room and
--     building lists lazily and patches IsoMetaGrid.getBuildingsIntersecting / getRoomsIntersecting (Nests
--     uses the first), kahluacompact stores Lua tables more compactly, gridspread spreads LoadGridsquare.
--     Same answers by design; nothing to change, to be checked in game if the beta is chosen.
-- So this module only reports: which of its switches are on this start, which Lua pieces run, so a log
-- from a player with Chad Optimizer shows what changed under Hivelight.

require "Hivelight/Compat"
local H = Hivelight

-- Since 42.23 Lua reads files only from the mod's own folder (Zomboid/mod_storage/hivelight/; getFileReader
-- goes there too), so this file may no longer be found: then the log says so and nothing else changes.
-- switches in Zomboid/Lua/chad-optimizer-active.ini (written by ChadBoot at every start) that change
-- how zombies update, hear, see or how Lua events run
local GROUPS = {
    { "zombies", { "zombieGate", "zPace", "farLod", "simSteps", "tiered", "zSpread", "zombiePar", "zAnim", "zFast",
                   "animLod", "impostor", "fakeDead" } },
    { "sound and sight", { "worldSound", "sightMemo", "playerLos" } },
    { "Lua", { "luaPorts", "luaEvFast", "luaCompile", "luaJava", "srvTick", "srvRate", "autoLgs" } },
}
local PIECES = { "Dispatcher", "FarZombiePacing", "LuaFrame", "FrameGates", "ZombieHotPathMemoServer",
                 "AutoSlowGates", "LeanBanditsUpdate" }

local function readActive()
    if type(getFileReader) ~= "function" then return nil end
    local ok, reader = pcall(getFileReader, "chad-optimizer-active.ini", false)
    if not ok or not reader then return nil end
    local t = {}
    pcall(function()
        local line = reader:readLine()
        while line do
            local k, v = string.match(line, "^%s*([%w_]+)%s*=%s*(.-)%s*$")
            if k then t[k] = v end
            line = reader:readLine()
        end
    end)
    pcall(function() reader:close() end)
    return t
end

local function switchesText(active)
    if not active then
        return "chad-optimizer-active.ini not found (Java part not started yet, or Build 42.23+: Lua reads only Hivelight's own folder)"
    end
    local parts = {}
    for _, g in ipairs(GROUPS) do
        local on, off = {}, {}
        for _, k in ipairs(g[2]) do
            local v = active[k]
            if v == "true" then on[#on + 1] = k
            elseif v ~= nil and v ~= "" then off[#off + 1] = k .. "=" .. v end
        end
        parts[#parts + 1] = g[1] .. ": on " .. (#on > 0 and table.concat(on, " ") or "none")
            .. (#off > 0 and " | not on " .. table.concat(off, " ") or "")
    end
    return table.concat(parts, " || ")
end

local function piecesText()
    local ports = ChadOptimizerPorts
    if type(ports) ~= "table" then return "no Lua pieces loaded" end
    local total, running = 0, 0
    for _, p in pairs(ports) do
        total = total + 1
        if type(p) == "table" and p.stopped ~= true and p.state ~= "off" and p.state ~= "SKIPPED" then running = running + 1 end
    end
    local parts = {}
    for _, name in ipairs(PIECES) do
        local p = ports[name]
        if type(p) == "table" then parts[#parts + 1] = name .. " " .. tostring(p.state) end
    end
    return string.format("%d of %d Lua pieces not off; %s", running, total, table.concat(parts, ", "))
end

-- AutoSlowGates decides at game start and again every game minute (a few rescans): look at its list for
-- a while after start and say once per handler if one of ours is parked.
local gatesSeen, gateChecks = 0, 0
local onMinute
local function checkSlowGates()
    gateChecks = gateChecks + 1
    if gateChecks > 30 then Events.EveryOneMinute.Remove(onMinute) return end
    local A = ChadOptAutoSlowGates
    if type(A) ~= "table" or type(A.list) ~= "table" then return end
    for i = gatesSeen + 1, #A.list do
        local rec = A.list[i]
        if type(rec) == "table" and string.find(string.lower(tostring(rec.mod) .. " " .. tostring(rec.where)), "hivelight", 1, true) then
            H.warn("compat", "Chad Optimizer AutoSlowGates parked a Hivelight handler: " .. tostring(rec.where) .. " on "
                .. tostring(rec.event) .. " (zombies may stop being handled; to switch that piece off create Zomboid/Lua/chad-opt-autoslowgates.off)")
        end
    end
    if #A.list ~= gatesSeen then
        gatesSeen = #A.list
        H.info("compat", "Chad Optimizer AutoSlowGates: " .. gatesSeen .. " handlers of other mods parked, state " .. tostring(A.state))
    end
end

H.Compat.define({
    id = "ChadOptimizer",
    mods = { "ChadOptimizer" },
    init = function()
        H.info("compat", "Chad Optimizer switches this start: " .. switchesText(readActive()))
        Events.OnGameStart.Add(function()
            H.try("compat ChadOptimizer", function()
                H.info("compat", "Chad Optimizer at game start: " .. piecesText())
            end)
        end)
        onMinute = function() H.try("compat ChadOptimizer gates", checkSlowGates) end
        Events.EveryOneMinute.Add(onMinute)
    end,
})
