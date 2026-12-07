-- Hibernation (sandbox option Hibernate): by day, a zombie with no loaded room near it to sleep in leaves
-- the world, with its place and look remembered; at dusk it comes back on the same spot, once that spot
-- is loaded and nobody sees it.
--
-- Why (test 42, Rosewood prison road): zombies there are made real when the car is still 80-120 tiles
-- away, but the rooms of the houses near them load only when it is 70-80 tiles away. Until then there is
-- no loaded room anywhere near (open country), the zombies wait asleep in the yard; when the rooms load
-- they are already in sight and cannot be moved: up to 162 stood asleep in sight, the engine woke them,
-- up to 116 chased the car. No search, overfill or packing helps where no room is loaded at all.
--
-- SP only for now: in MP the removal and the respawn would have to go through the server and be sent to
-- clients (MP is deferred). The records are global ModData, saved with the world.

require "Hivelight/Core"
require "Hivelight/Config"
require "Hivelight/Phase"
require "Hivelight/State"
require "Hivelight/Zombies"
local H = Hivelight
local Config, Phase, State, Zombies = H.Config, H.Phase, H.State, H.Zombies

local Hibernate = {
    MAX_RECORDS = 3000,     -- the oldest are dropped past this (a player who never comes back)
    WAKE_SCAN_MS = 1000,    -- at night the records are looked through this often ...
    WAKE_PER_SCAN = 400,    -- ... this many each time (a slice: there may be thousands)
    WAKE_PER_TICK = 10,     -- zombies brought back at most per tick
    BUDGET_MS = 2,
    stats = { put = 0, back = 0, dropped = 0 },
}
H.Hibernate = Hibernate

local queue = {}            -- zombies to take out at the end of Brain's tick (not while it walks the list)
-- zombies taken out (or queued). Not in modData: the game reuses zombie objects, a reused one would carry
-- the mark; OnZombieCreate (Brain) clears it.
Hibernate.gone = setmetatable({}, { __mode = "k" })

local function store()
    local md = ModData.getOrCreate("Hivelight_Hibernate")
    if type(md.list) ~= "table" then md.list = {} end
    return md.list
end

function Hibernate.count()
    if not ModData.exists("Hivelight_Hibernate") then return 0 end
    return #store()
end

function Hibernate.enabled()
    return Config.get("Hibernate") == true and not isClient() and not isServer()
end

-- May this zombie hibernate now (the caller checked that it has no room)? No for a reanimated player, one
-- after someone, one already queued.
function Hibernate.allowed(zombie)
    if not Hibernate.enabled() or Hibernate.gone[zombie] then return false end
    if zombie:isDead() or zombie:getTarget() then return false end
    local okCall, reanimated = pcall(function() return zombie:isReanimatedPlayer() end)
    if okCall and reanimated then return false end
    return true
end

-- Records the zombie and queues it to leave the world. true if done.
function Hibernate.put(zombie, why)
    local list = store()
    local okId, pid = pcall(function() return zombie:getPersistentOutfitID() end)
    list[#list + 1] = {
        x = math.floor(zombie:getX()), y = math.floor(zombie:getY()), z = math.floor(zombie:getZ()),
        o = zombie:getOutfitName(), f = zombie:isFemale(), p = (okId and pid and pid ~= 0) and pid or nil,
        c = zombie:isCrawling() or nil,
        t = getGameTime():getWorldAgeHours(),
    }
    while #list > Hibernate.MAX_RECORDS do
        table.remove(list, 1)
        Hibernate.stats.dropped = Hibernate.stats.dropped + 1
    end
    Hibernate.gone[zombie] = true
    Zombies.homing[zombie] = nil
    queue[#queue + 1] = zombie
    Hibernate.stats.put = Hibernate.stats.put + 1
    H.debug("hibernate", string.format("%s leaves the world until dusk (%s), %d waiting | ", H.zid(zombie),
        tostring(why), #list) .. H.describe(zombie))
    return true
end

-- Called by Brain at the end of its tick.
function Hibernate.flush()
    if #queue == 0 then return end
    local q = queue
    queue = {}
    for _, zombie in ipairs(q) do
        if not zombie:isDead() then
            zombie:removeFromWorld()
            zombie:removeFromSquare()
        end
    end
end

-- Night: bring back the zombies whose spot is loaded and unseen.
local cursor, lastScan = 1, 0
local function wakeSlice(now)
    local list = store()
    local n = #list
    if n == 0 then return end
    local cell = getCell()
    if not cell then return end
    local woken, start = 0, getTimestampMs()
    if cursor > n then cursor = 1 end
    local last = math.min(n, cursor + Hibernate.WAKE_PER_SCAN - 1)
    local i = cursor
    while i <= last and i <= #list do
        local r = list[i]
        local sq = cell:getGridSquare(r.x, r.y, r.z)
        if sq and H.unwatched(sq) and H.nearestPlayerDist(r.x + 0.5, r.y + 0.5) >= H.SIGHT.NEAR then
            local okSpawn, made = pcall(addZombiesInOutfit, r.x, r.y, r.z, 1, r.o, r.f and 100 or 0)
            local zombie = okSpawn and made and made:size() > 0 and made:get(0) or nil
            if zombie then
                if r.p then pcall(function() zombie:dressInPersistentOutfitID(r.p) end) end
                if r.c then pcall(function() zombie:setCrawler(true) end) end
                Hibernate.stats.back = Hibernate.stats.back + 1
                if H.Brain then H.Brain.count("back from hibernation") end
                H.debug("hibernate", string.format("back at %d,%d,%d after %.1f game hours | ", r.x, r.y, r.z,
                    getGameTime():getWorldAgeHours() - (r.t or 0)) .. H.describe(zombie))
            else
                H.debug("hibernate", string.format("could not bring back the zombie at %d,%d,%d: %s", r.x, r.y, r.z,
                    tostring(made)))
            end
            -- done either way: a spot that cannot spawn would be tried every second all night
            table.remove(list, i)
            last = last - 1
            woken = woken + 1
            if woken >= Hibernate.WAKE_PER_TICK or getTimestampMs() - start >= Hibernate.BUDGET_MS then break end
        else
            i = i + 1
        end
    end
    cursor = i
    if woken == 0 then
        -- the whole slice looked at: next slice at the next scan
        lastScan = now
    end
end

-- Called by Brain every tick.
function Hibernate.tick(now)
    if isClient() or isServer() then return end
    local phase = State.get()
    if phase ~= Phase.DUSK and phase ~= Phase.NIGHT then return end
    if not ModData.exists("Hivelight_Hibernate") then return end
    if now - lastScan < Hibernate.WAKE_SCAN_MS then return end
    wakeSlice(now)
end

function Hibernate.text()
    return string.format("hibernation: %d waiting for dusk, taken out %d, back %d, dropped as too many %d",
        Hibernate.count(), Hibernate.stats.put, Hibernate.stats.back, Hibernate.stats.dropped)
end

return Hibernate
