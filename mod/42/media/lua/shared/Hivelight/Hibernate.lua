-- The reserve (sandbox option Hibernate): by day, a zombie with no loaded room near it to sleep in leaves
-- the world, with its place and everything it carries remembered (Snapshot.lua: look, clothes with their
-- blood and holes, a knife in the back, keys); at dusk the same zombie comes back on the same spot, once
-- that spot is loaded and nobody sees it.
--
-- Why (test 42, Rosewood prison road): zombies there are made real when the car is still 80-120 tiles
-- away, but the rooms of the houses near them load only when it is 70-80 tiles away. Until then there is
-- no loaded room anywhere near (open country), the zombies wait asleep in the yard; when the rooms load
-- they are already in sight and cannot be moved: up to 162 stood asleep in sight, the engine woke them,
-- up to 116 chased the car. No search, overfill or packing helps where no room is loaded at all.
--
-- SP only for now: in MP the removal and the respawn would have to go through the server and be sent to
-- clients (MP is deferred). The records are global ModData, saved with the world. A record lives only
-- here: if the mod is removed while zombies are in the reserve, they are gone.

require "Hivelight/Core"
require "Hivelight/Config"
require "Hivelight/Phase"
require "Hivelight/State"
require "Hivelight/Zombies"
require "Hivelight/Snapshot"
local H = Hivelight
local Config, Phase, State, Zombies, Snapshot = H.Config, H.Phase, H.State, H.Zombies, H.Snapshot

local Hibernate = {
    MAX_RECORDS = 20000,    -- the oldest are dropped past this (a player who never comes back); 8000 was
                            -- nearly full at the Louisville checkpoint (3100 zombies loaded, test 52)
    WAKE_SCAN_MS = 1000,    -- at night the records are looked through this often ...
    WAKE_PER_SCAN = 400,    -- ... this many each time (a slice: there may be thousands)
    WAKE_PER_TICK = 10,     -- zombies brought back at most per tick
    BUDGET_MS = 2,
    FLUSH_BUDGET_MS = 4,    -- taking zombies out (a snapshot each, ~1 ms) per tick; the rest wait a tick
    -- Near a player (within H.SIGHT.FAR) first, with a budget of their own (test 67, the Louisville gate:
    -- ~270 queued a second, those 1-4 tiles from the car waited behind hundreds farther away, the car's
    -- noise woke them in the queue, 17 of 18 chases)
    FLUSH_NEAR_BUDGET_MS = 8,
    stats = { put = 0, back = 0, dropped = 0, cancelled = 0 },
}
H.Hibernate = Hibernate

Hibernate.NEARER_MS = 250   -- the far queue is looked through this often for those a player came close to
local nearerAt = 0
local queue = {}            -- { zombie, why } to take out at the end of Brain's tick (not while it walks the list)
local nearQueue = {}        -- the same, near a player: taken out first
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

-- Queues the zombie to leave the world at the end of Brain's tick. true if queued.
function Hibernate.put(zombie, why)
    Hibernate.gone[zombie] = true
    Zombies.homing[zombie] = nil
    local q = (H.nearestPlayerDist(zombie:getX(), zombie:getY()) < H.SIGHT.FAR) and nearQueue or queue
    q[#q + 1] = { zombie = zombie, why = why }
    return true
end

-- The record of a zombie: its spot, outfit and everything it carries. Takes its death items out of it
-- (Snapshot.take): only for a zombie that leaves the world now.
function Hibernate.record(zombie)
    local okId, pid = pcall(function() return zombie:getPersistentOutfitID() end)
    return {
        x = math.floor(zombie:getX()), y = math.floor(zombie:getY()), z = math.floor(zombie:getZ()),
        o = zombie:getOutfitName(), f = zombie:isFemale(), p = (okId and pid and pid ~= 0) and pid or nil,
        c = zombie:isCrawling() or nil,
        t = getGameTime():getWorldAgeHours(),
        s = Snapshot.take(zombie, true),
    }
end

local function takeOut(zombie, why)
    if not Hibernate.gone[zombie] then return end     -- the game made a new zombie of it meanwhile: Brain decides anew
    if zombie:isDead() or not zombie:getCurrentSquare() then return end   -- died or unloaded meanwhile
    if zombie:getTarget() then
        -- woke up and went after someone while it waited in the queue: it stays
        Hibernate.gone[zombie] = nil
        Hibernate.stats.cancelled = Hibernate.stats.cancelled + 1
        return
    end
    local list = store()
    local rec = Hibernate.record(zombie)
    list[#list + 1] = rec
    while #list > Hibernate.MAX_RECORDS do
        table.remove(list, 1)
        Hibernate.stats.dropped = Hibernate.stats.dropped + 1
    end
    Hibernate.stats.put = Hibernate.stats.put + 1
    if H.Log.verbose() then
        H.debug("hibernate", string.format("%s leaves the world until dusk (%s), %d waiting | %s | ", H.zid(zombie),
            tostring(why), #list, Snapshot.text(rec.s)) .. H.describe(zombie))
    end
    zombie:removeFromWorld()
    zombie:removeFromSquare()
end

-- Called by Brain at the end of its tick. At least one per tick, then up to FLUSH_BUDGET_MS.
-- Takes out entries of list (at least one) within budgetMs from start; returns what is left.
local function drain(list, start, budgetMs)
    if #list == 0 then return list end
    local i = 1
    while i <= #list do
        local q = list[i]
        i = i + 1
        -- failed: it stays in the world and is handled again (Brain skips zombies marked gone)
        if not H.try("Hibernate.takeOut", takeOut, q.zombie, q.why) then Hibernate.gone[q.zombie] = nil end
        if getTimestampMs() - start >= budgetMs then break end
    end
    if i > #list then return {} end
    local rest = {}
    for k = i, #list do rest[#rest + 1] = list[k] end
    return rest
end

function Hibernate.flush()
    if #queue == 0 and #nearQueue == 0 then return end
    local start = getTimestampMs()
    if #queue > 0 and start - nearerAt >= Hibernate.NEARER_MS then
        nearerAt = start
        local rest = {}
        for _, q in ipairs(queue) do
            local to = H.nearestPlayerDist(q.zombie:getX(), q.zombie:getY()) < H.SIGHT.FAR and nearQueue or rest
            to[#to + 1] = q
        end
        queue = rest
    end
    nearQueue = drain(nearQueue, start, Hibernate.FLUSH_NEAR_BUDGET_MS)
    -- the rest: at least one a tick, as before
    queue = drain(queue, getTimestampMs(), Hibernate.FLUSH_BUDGET_MS)
    H.Perf.addInside("into the reserve", start)
end

function Hibernate.queued() return #queue + #nearQueue end

-- The records, for Refill (read only; take one out with takeRecord).
function Hibernate.records() return store() end

-- Takes a record out of the reserve. hint: its index when it was found (records before it may have gone
-- since, so it is looked for from there down).
function Hibernate.takeRecord(r, hint)
    local list = store()
    for i = math.min(hint or #list, #list), 1, -1 do
        if list[i] == r then
            table.remove(list, i)
            return true
        end
    end
    return false
end

-- Makes the zombie of a record real again, on its spot or at x, y, z (Refill). Returns the zombie, or
-- nil and the reason.
function Hibernate.spawn(r, x, y, z)
    local okSpawn, made = pcall(addZombiesInOutfit, x or r.x, y or r.y, z or r.z, 1, r.o, r.f and 100 or 0)
    local zombie = okSpawn and made and made:size() > 0 and made:get(0) or nil
    if not zombie then return nil, tostring(made) end
    if r.p then pcall(function() zombie:dressInPersistentOutfitID(r.p) end) end
    if r.c then pcall(function() zombie:setCrawler(true) end) end
    if r.s then Snapshot.apply(zombie, r.s) end
    return zombie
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
            local zombie, err = Hibernate.spawn(r)
            if zombie then
                Hibernate.stats.back = Hibernate.stats.back + 1
                if H.Brain then H.Brain.count("back from hibernation") end
                if H.Log.verbose() then
                    H.debug("hibernate", string.format("back at %d,%d,%d after %.1f game hours | %s | ", r.x, r.y, r.z,
                        getGameTime():getWorldAgeHours() - (r.t or 0), r.s and Snapshot.text(r.s) or "no snapshot (old record)")
                        .. H.describe(zombie))
                end
            else
                H.debug("hibernate", string.format("could not bring back the zombie at %d,%d,%d: %s", r.x, r.y, r.z,
                    tostring(err)))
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

-- Called by Brain every tick. offWhy: Hivelight is turned off in the sandbox options. Then, and when the
-- reserve itself is turned off, everyone in it comes back day or night (still only where nobody sees).
local announced = nil
function Hibernate.tick(now, offWhy)
    if isClient() or isServer() then return end
    if not ModData.exists("Hivelight_Hibernate") then return end
    local why = offWhy or (Config.get("Hibernate") ~= true and "the reserve turned off in sandbox options" or nil)
    if not why then
        local phase = State.get()
        if phase ~= Phase.DUSK and phase ~= Phase.NIGHT then return end
    end
    if now - lastScan < Hibernate.WAKE_SCAN_MS then return end
    if why and why ~= announced and #store() > 0 then
        announced = why
        H.info("hibernate", string.format("%s: the %d zombies in the reserve come back now, day or night", why, #store()))
    end
    wakeSlice(now)
end

function Hibernate.text()
    return string.format("hibernation: %d waiting for dusk, taken out %d, back %d, dropped as too many %d, stayed (woke in the queue) %d",
        Hibernate.count(), Hibernate.stats.put, Hibernate.stats.back, Hibernate.stats.dropped, Hibernate.stats.cancelled)
end

return Hibernate
