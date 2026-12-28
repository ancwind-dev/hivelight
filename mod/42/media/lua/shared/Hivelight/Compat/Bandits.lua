-- Compatibility: Bandits (Workshop 3268487204 "Bandits V2", mod id Bandits2; checked against its 42.22 files).
-- Bandits are zombies to the game: an IsoZombie that Bandits drives with its own brain. What matters to us:
--   * it uses setUseless itself: a bandit far from players is set useless ("not updated by this mod"),
--     seated bandits too. Hivelight reads useless as "asleep": without this module it would take
--     bandits for sleepers, wake them on noise, adopt them and move them into nests;
--   * a bandit is known by its brain in modData (BanditBrain.Get = modData.brain), by the animation
--     variable "Bandit" once it is dressed (Bandit.Banditize), and before that by its entry in the
--     cluster data the server fills when it spawns one (GetBanditClusterData(id)[id]). Its bodies wear
--     "Naked*" outfits that only Bandits uses;
--   * a bandit can turn back into a zombie (Bandit.Zombify): then it is ours again.
--   * it also clears useless on EVERY ordinary zombie it updates (BanditUpdate.lua UpdateZombies:
--     "Recycle brain and handle useless state", on each OnZombieUpdate, unless the zombie is down, getting
--     up or bumped). Test 23: every standing sleeper woke within a second of being put to sleep, only
--     the sitting ones slept on, and the streets filled up in daytime.
-- So Hivelight leaves every zombie alone that Bandits knows as a bandit (API.addZombieFilter). A zombie
-- that becomes a bandit while Hivelight walks it is let go (Zombies homing loop re-checks the filter).
-- And the flag is put back on our sleepers before their next update. OnZombieUpdate runs after the
-- zombie's own update; our handler puts it back if it runs after Bandits'. Test 24: it often runs before
-- (another mod's event dispatcher may keep its own handler order), 17 000 restores per 10 game minutes and
-- still 10 000 a minute caught by Brain. So every sleeper seen asleep in our handler is checked again in
-- OnTick, which the game runs after all zombies are updated (IngameState: IsoWorld.update, then
-- onTick). Brain catches the rest (a sleeper with the flag off that stands still is put back to
-- sleep, one that chases is woken).
-- Test 26: not enough. Between Bandits' handler and OnTick other objects update in the same frame: the
-- player spots zombies (IsoZombie.spottedNew skips useless ones), so sleepers 10 tiles away indoors got
-- the player as their target and were woken (17 in 5 minutes). So Bandits must not touch our sleepers
-- at all: OnBanditUpdate returns at once for a ragdoll (BanditCompatibility.IsRagdoll, looked up on
-- every call, used nowhere else in Bandits 42.22). We wrap it: true for our sleepers. Bandits then skips
-- them as it skips ragdolls; it still sees them in its own zombie cache (BanditZombie uses
-- IsReanimatedForGrappleOnly), so bandits fight sleeping zombies as before. The restore above stays as
-- a fallback: its count shows whether the wrap works (about 0 when it does).
-- Test 36: the guard covered only state "sleep". A zombie Hivelight keeps asleep while it waits for a
-- room (Brain, d.waitAsleep) and a zombie loaded asleep that Hivelight has not looked at yet were cleared
-- by Bandits: at Rosewood prison hundreds stood awake in the yard and went for the car. Now the wrap
-- covers every useless zombie Hivelight manages (not a bandit, not another mod's), the restore also
-- the waiting ones.
-- Test 28: the wrap kept a freshly spawned bandit from ever becoming one. Its body carried our "sleep"
-- data (the game reuses zombie objects) and had no "Bandit" variable yet, so the wrap said "ours",
-- OnBanditUpdate returned before Banditize, and the variable never came. It stood useless, zombies bit
-- it, Hivelight "woke" it 7 times. So the wrap and the restore check everything isBandit checks
-- (Naked* outfit, cluster data), not only the variable.

require "Hivelight/Compat"
local H = Hivelight

local function inClusters(zombie)
    if type(GetBanditClusterData) ~= "function" or type(BanditUtils) ~= "table"
        or type(BanditUtils.GetZombieID) ~= "function" then
        return false
    end
    local ok, id = pcall(BanditUtils.GetZombieID, zombie)
    if not ok or id == nil then return false end
    local ok2, data = pcall(GetBanditClusterData, id)
    return ok2 and type(data) == "table" and data[id] ~= nil
end

local function isBandit(zombie)
    if zombie:getVariableBoolean("Bandit") then return true end
    local md = zombie:getModData()
    if md.brain ~= nil or md.isDeadBandit then return true end
    local outfit = zombie:getOutfitName()
    if outfit and string.sub(outfit, 1, 5) == "Naked" then return true end
    return inClusters(zombie)
end

-- Our sleepers whose flag Bandits cleared: put it back. was[zombie]: the flag was on when we last saw it.
-- Our data is read only for a zombie whose flag went from on to off.
local was, restored = {}, 0
local seen, nSeen = {}, 0       -- zombies seen asleep in OnZombieUpdate this frame, checked again in OnTick

local function restore(zombie)
    local d = zombie:getModData().Hivelight
    -- Hivelight wakes and walks a zombie by setting its state first; standUpFirst clears the flag on purpose
    if type(d) ~= "table" or (d.state ~= "sleep" and not d.waitAsleep) or d.standUntil then return end
    if zombie:isDead() or zombie:getTarget() or isBandit(zombie) then return end
    zombie:setUseless(true)
    was[zombie] = true
    restored = restored + 1
end

local function keepAsleep(zombie)
    if zombie:isUseless() then
        was[zombie] = true
        nSeen = nSeen + 1
        seen[nSeen] = zombie
        return
    end
    if not was[zombie] then return end
    was[zombie] = nil
    restore(zombie)
end

local function afterUpdates()
    for i = 1, nSeen do
        local zombie = seen[i]
        seen[i] = nil
        if was[zombie] and not zombie:isUseless() then
            was[zombie] = nil
            restore(zombie)
        end
    end
    nSeen = 0
end

-- Ours to keep asleep: useless, not standing up on purpose, not a bandit (nor about to become one), not
-- another mod's (Brain.isManaged runs every zombie filter). Not only state "sleep": also a zombie waiting
-- for a room and one loaded asleep that Brain has not seen yet (test 36).
local function ourSleeper(zombie)
    if not zombie:isUseless() then return false end
    local d = zombie:getModData().Hivelight
    if type(d) == "table" and d.standUntil then return false end
    if isBandit(zombie) then return false end
    return H.Brain == nil or H.Brain.isManaged(zombie)
end

local skipped = 0
local function wrapRagdoll()
    local BC = BanditCompatibility
    if type(BC) ~= "table" or type(BC.IsRagdoll) ~= "function" then
        H.warn("compat", "Bandits: BanditCompatibility.IsRagdoll not found (Bandits changed?): Bandits will clear the sleep flag of our sleepers, the fallback puts it back")
        return
    end
    if BC.HivelightWrapped then return end
    local isRagdoll = BC.IsRagdoll
    BC.IsRagdoll = function(zombie)
        local ok, ours = pcall(ourSleeper, zombie)
        if ok and ours then
            skipped = skipped + 1
            return true
        end
        return isRagdoll(zombie)
    end
    BC.HivelightWrapped = true
    H.info("compat", "Bandits: its zombie update skips Hivelight sleepers (BanditCompatibility.IsRagdoll wrapped)")
end

-- Bandit strongholds (the author's idea list, 2026-12-18). Bandits' "Defenders" take over a house
-- (BanditServerSpawner spawnHouse: windows barricaded, red lights on, curtains shut) and stay in it with
-- program "Defend" (brain.programFallback keeps it when the current program changes in a fight). Their
-- brains are in Bandits' global mod data, BanditClusters (32 tables, id -> brain), with bornCoords: the
-- spawn square inside the house, rewritten to the bandit's position at every save. A building that holds
-- a living defender is not a nest: no zombie is walked or moved into it and the reserve does not refill
-- it. A dead bandit's brain is removed (BanditBrain.Remove in its OnZombieDead), so when the last defender
-- dies the house is a nest again. Scanned every 10 game minutes; a building once found for a defender is
-- kept while that defender lives (it may be in the yard at the next save).
local strongholds, defenderHome = {}, {}
local strongholdCount = -1          -- -1: not scanned yet (the first scan always writes its line)

local function buildingKeyAt(x, y, z)
    local room = getWorld():getMetaGrid():getRoomAt(math.floor(x), math.floor(y), math.floor(z or 0))
    local def = room and room:getBuilding()
    return def and def:getIDString() or nil
end

local function scanStrongholds()
    local clusters = BanditClusters
    if type(clusters) ~= "table" then return end
    local alive, found, n, defenders = {}, {}, 0, 0
    for _, cluster in pairs(clusters) do
        if type(cluster) == "table" then
            for id, brain in pairs(cluster) do
                if type(brain) == "table" and brain.programFallback == "Defend" then
                    defenders = defenders + 1
                    alive[id] = true
                    local c = brain.bornCoords
                    local key = type(c) == "table" and tonumber(c.x) and tonumber(c.y)
                        and buildingKeyAt(tonumber(c.x), tonumber(c.y), tonumber(c.z)) or nil
                    if key then defenderHome[id] = key end
                    key = defenderHome[id]
                    if key and not found[key] then found[key], n = true, n + 1 end
                end
            end
        end
    end
    for id in pairs(defenderHome) do
        if not alive[id] then defenderHome[id] = nil end
    end
    if n ~= strongholdCount then
        H.info("compat", string.format("Bandits: %d stronghold buildings (%d defenders) are not nests", n, defenders))
    end
    strongholds, strongholdCount = found, n
end

H.Compat.define({
    id = "Bandits",
    mods = { "Bandits2", "Bandits" },
    init = function(API)
        API.addZombieFilter("Bandits", function(zombie) return not isBandit(zombie) end)
        API.addNestFilter("Bandits", function(def) return not strongholds[def:getIDString()] end)
        Events.OnGameStart.Add(function() H.try("compat Bandits strongholds", scanStrongholds) end)
        Events.EveryTenMinutes.Add(function() H.try("compat Bandits strongholds", scanStrongholds) end)
        if not isServer() then
            H.try("compat Bandits wrap", wrapRagdoll)
            Events.OnZombieUpdate.Add(keepAsleep)
            Events.OnTick.Add(H.Perf.wrap("compat Bandits", afterUpdates))
            Events.EveryTenMinutes.Add(function()
                H.debug("compat", string.format("Bandits: updates skipped for our sleepers %d; sleep flag cleared anyway and set again %d (should be about 0)",
                    skipped, restored))
                skipped, restored = 0, 0
            end)
        end
    end,
})
