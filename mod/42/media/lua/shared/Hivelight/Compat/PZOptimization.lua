-- Compatibility: PZ_Optimization (xD3I, Workshop 3805285544, github.com/xD3I/PZ_Optimization; source read
-- 2026-12-09 at master of 2026-12-06, made for game 42.22.2).
-- Java class overrides of the game: copied into the game folder (or loaded by a Java agent since 42.22.1).
-- Its mod is enabled once to show the install command, then disabled again, so its mod id says nothing:
-- it is found by the method it adds to the performance settings (getPerformance():getPzoptOption).
-- What it changes that Hivelight relies on, from its source:
--   * OnWorldSound, OnZombieCreate, OnHitZombie, OnZombieDead fire as in the game (WorldSoundManager,
--     VirtualZombieManager, IsoZombie); worldSoundFast and hearingHoist do the same work cheaper.
--   * setUseless, setFakeDead, sitting and teleports (setX / setY) are not touched.
--   * OnZombieUpdate (luaZombieLod, on by default): another mod's handler runs every update only within
--     12 tiles of a local player, 10 times a second on screen, 4 off screen, slower under its 2 ms budget
--     (at most 1 s apart). Hivelight listens to it only in Compat/Bandits, for the fallback that puts the
--     sleep flag back; the Bandits wrap (IsRagdoll) does not use it, and Bandits' own handler that clears
--     the flag is slowed the same way. Brain catches what slips through.
--   * OnTick (luaTickHz=60, on by default; missed in the first reading, seen in test 49's console.txt): another
--     mod's OnTick handler that costs more than luaTickCheapUs (20 us) runs at most 60 times a second, every
--     n-th frame at fps above 60, spread over frames, never more than 4 frames / 250 ms late. Hivelight times
--     everything by the real clock (getTimestampMs) and caps work per call, so it only acts a little less
--     often at high fps; [perf] ticks/s counts our cheap core handler. A player can keep a mod at every
--     frame on the PZ OPTIMIZATION screen (luaTickModsEveryFrame); not needed.
--   * entityUpdateParallel (on): calm zombies update on worker threads; the Lua events they fire are
--     caught and replayed on the game thread after the join (entityUpdateLuaReplay, on), before OnTick.
--     Lua, ours included, still runs on the game thread only.
--   * Experiments that change zombie updates (zombieSimLodTiles, zombieLadder, luaZombieDirtySkip,
--     zombieLateApply, entityUpdateAlerted, zombieCheckSpread) are off by default.
--   * b42.23.0-20261217-1945 (read 2026-12-18): new zombies are dressed on the main thread (the HumanVisual
--     race of issue #86, seen in -debug games); simSlice spreads a fixed simulation step over the frames
--     when "Simulation rate" is on (off by default). Logged below, so a log with the interval on is read
--     right (zombies may be updated between our OnTick calls in parts).
--   * b42.23.0-20261218-1407 to 20261219-1346 (source compared 2026-12-19): three passes on by default, dsFast,
--     loops and branches, rewrite containers, loops and conditions of IsoZombie, IsoMovingObject,
--     VirtualZombieManager, WorldSoundManager, LuaEventManager, IsoMetaCell and BuildingDef to give the same
--     answers: the idle state still skips useless zombies, a square's list is searched in full when a moved
--     zombie is not at its remembered place, events with no listener are skipped and one added later is seen.
--     Ragdolls from melee blows (ragdollMelee, off by default) leave out zombies that lie, sit or play dead.
--   * luaLoadStream (on): up to 20261219-1346 a chunk unloaded while it still loaded could throw to the main
--     menu (issue #159). Fixed by its author in 20261219-1613 from the report, not reproduced. Not ours.
--   * b42.23.0-20261219-1613 to 20261221-1804 (source compared 2026-12-22): IsoZombie, VirtualZombieManager,
--     WorldSoundManager and LuaEventManager unchanged. Events passed on from a worker keep their arguments
--     (issue #89; OnZombieUpdate could get nil). simSlice no longer freezes the game (20261220-1137). New door,
--     barricade and curtain overrides only touch sounds, off by default (bugFixes, sound3d).
--   * b42.23.0-20261223-1406 to 20261228-1449 (source compared 2026-12-28):
--     calmZombies (off by default, on in its preset "All optimizations"; single player): an unseen zombie
--     without a target or a 3D model that stands or wanders leaves the per-frame loops, idle ones update about
--     once a second. It stays in getZombieList and on its square, so Brain sees it. pathToLocation, pathToSound,
--     changeState, setTarget and setHealth bring it back the next frame; setUseless, setX / setY and teleportTo
--     do not, so one we move or put to sleep is judged by its old place for up to a second. Harmless: we move
--     only unseen ones, and noise reaches sleepers through OnWorldSound (Wake.lua), not through its rows.
--     Sitting zombies are never calm.
--     simRateHz (60) is in that preset too since 20261227-2153, extraFrames caps steps at 240: OnTick then runs
--     once per step. We time by the real clock.
--     pathAnswerMs (off, not in the preset): crowds get their paths sooner, a woken hive reaches the player sooner.
--     conditionDirect (on) reads isSitAgainstWall, isMoving and others directly, with the same answers.
-- So nothing to change: this module writes its settings to the log, so a test log can be read right, and
-- warns about the two that would hurt us.

require "Hivelight/Compat"
local H = Hivelight

-- Without PZ_Optimization the method is missing: look it up first, never call nil. A caught call to nil
-- still shows in the game's error list (2026-12-17, game reinstalled without PZ_Optimization, 2 errors at
-- start).
local function option(key)
    local perf = getPerformance and getPerformance()
    local get = perf and perf.getPzoptOption
    if not get then return nil end
    local ok, v = pcall(get, perf, key)
    if ok and v ~= nil then return tostring(v) end
    return nil
end

local KEYS = { "luaZombieLod", "luaZombieHz", "luaZombieLodNear", "luaZombieBudgetUs", "luaZombieWriters",
    "luaZombieExempt", "luaZombieDirtySkip", "entityUpdateParallel", "entityUpdateLuaReplay", "zombieSimLodTiles",
    "zombieLadder", "zombieLateApply", "entityUpdateAlerted", "zombieCheckSpread", "luaTickHz", "luaTickAdaptive",
    "luaTickCheapUs", "luaTickMaxStaleFrames", "luaTickModsEveryFrame", "luaTickModsCapped", "simSlice",
    "dsFast", "loops", "branches", "luaLoadStream", "ragdollMelee", "ragdollMeleeAtBlow",
    "calmZombies", "simRateHz", "extraFrames", "pathAnswerMs", "conditionDirect", "frameWorkersFewCores", "lightEngine" }

H.Compat.define({
    id = "PZOptimization",
    mods = {},
    detect = function() return option("luaZombieLod") ~= nil end,
    init = function()
        local parts = {}
        for _, k in ipairs(KEYS) do
            local v = option(k)
            parts[#parts + 1] = k .. "=" .. ((v == nil or v == "") and "?" or v)
        end
        H.info("compat", "PZ_Optimization settings: " .. table.concat(parts, " "))
        if option("luaZombieDirtySkip") == "true" then
            H.warn("compat", "PZ_Optimization luaZombieDirtySkip is on (its own 'risky' switch): other mods' zombie handlers may skip zombies whose state looks unchanged")
        end
        if option("entityUpdateLuaReplay") == "false" then
            H.warn("compat", "PZ_Optimization entityUpdateLuaReplay is off: zombies updated on worker threads fire no OnZombieUpdate, the Bandits fallback misses them")
        end
    end,
})
