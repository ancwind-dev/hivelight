-- Refill of cleared buildings (part of the reserve: sandbox option Hibernate; SP only, like the reserve).
--
-- A building where zombies died gets, AFTER_HOURS game hours after a player was last in it (or killed
-- there), zombies from the reserve that left the world within RADIUS tiles of it, nearest first: by day,
-- where nobody sees, no more than died there and not above the building's norm (Nests.buildingCount).
-- No reserve near: the building stays empty (looked at again RETRY_HOURS later). Decided by the tester
-- 2026-12-13: the Rosewood prison guards must not turn up at the Louisville checkpoint.
--
-- Never into the player's base: a building where a player slept, or spent BASE_HOURS in all. A zombie
-- looking for a nest in the morning may still walk in there (Nests, as before); the "a player was here in
-- the last 30 real minutes: not a nest" protection stays (Nests.isPlayerHome).
--
-- What dies where: a zombie that dies inside counts for that building; one that dies outdoors by day
-- counts for the building it slept in (lured out: Zombies.sleep notes it as data.nest). Night deaths on
-- the street count for nothing (at dawn every zombie finds a nest anew).
--
-- The buildings are keyed by a room corner (Nests.buildingKey), kept in global ModData with the world.

require "Hivelight/Core"
require "Hivelight/Config"
require "Hivelight/Phase"
require "Hivelight/State"
require "Hivelight/Nests"
require "Hivelight/Hibernate"
local H = Hivelight
local Config, Phase, State, Nests, Hibernate = H.Config, H.Phase, H.State, H.Nests, H.Hibernate

local Refill = {
    AFTER_HOURS = 36,         -- game hours after a player was last in the building
    RADIUS = 120,             -- reserve records that left the world this near the building
    BASE_HOURS = 12,          -- game hours inside, all visits together: the player's base
    VISIT_GAP_HOURS = 1,      -- presence samples further apart than this are not added up (left, came back)
    RETRY_HOURS = 24,         -- no reserve near: looked at again after this
    BUSY_RETRY_HOURS = 0.25,  -- every free square in sight / near a player: again after this
    FORGET_HOURS = 24 * 7,    -- a visited building with nothing to refill and not a base is forgotten
    MAX_DIED = 200,
    PRESENCE_MS = 1000,
    SCAN_MS = 5000,           -- by day, a building due is looked for this often
    RECORDS_PER_TICK = 2000,  -- reserve records looked through per tick while a building is refilled
    SPAWNS_PER_TICK = 4,
    stats = { died = 0, back = 0, buildings = 0, empty = 0, bases = 0, full = 0 },
}
H.Refill = Refill

local function store()
    local md = ModData.getOrCreate("Hivelight_Refill")
    if type(md.b) ~= "table" then md.b = {} end
    return md.b
end

local function hours() return getGameTime():getWorldAgeHours() end

local function enabled()
    if not Config.get("Enabled") then return false end
    return Hibernate.enabled()
end

Refill.enabled = enabled

-- Deaths and the player's bases are noted for the refill and for big hives (Hives.draws), either one on.
local function noting()
    if isClient() or isServer() or not Config.get("Enabled") then return false end
    return Hibernate.enabled() or H.Hives.enabled()
end

local function entryFor(def, create)
    local key = Nests.buildingKey(def)
    if not key then return nil end
    local b = store()
    local e = b[key]
    if not e and create then
        e = { x = math.floor((def:getX() + def:getX2()) / 2), y = math.floor((def:getY() + def:getY2()) / 2), k = 0, h = 0 }
        b[key] = e
    end
    return e, key
end

local function defAt(key)
    local x, y, z = string.match(key, "^(-?%d+),(-?%d+),(-?%d+)$")
    if not x then return nil end
    local room = getWorld():getMetaGrid():getRoomAt(tonumber(x), tonumber(y), tonumber(z))
    return room and room:getBuilding() or nil
end

-- Players inside buildings: when they were last there, how long in all, did they sleep there.
local function notePresence()
    local now = hours()
    for _, p in ipairs(H.players()) do
        local sq = p:getCurrentSquare()
        local b = sq and sq:getBuilding()
        local def = b and b:getDef()
        local e, key = nil, nil
        if def then e, key = entryFor(def, true) end
        if e then
            if e.sa and now - e.sa <= Refill.VISIT_GAP_HOURS then e.h = (e.h or 0) + (now - e.sa) end
            e.sa, e.lp = now, now
            if not e.base then
                local why = (p:isAsleep() and "the player slept here")
                    or ((e.h or 0) >= Refill.BASE_HOURS and string.format("the player spent %.0f game hours here", e.h))
                if why then
                    e.base = true
                    Refill.stats.bases = Refill.stats.bases + 1
                    H.info("refill", string.format("building %s is the player's base (%s): the reserve never moves in", key, why))
                end
            end
        end
    end
end

local function onZombieDead(zombie)
    if not zombie or not noting() then return end
    local sq = zombie:getCurrentSquare()
    local b = sq and sq:getBuilding()
    local def = b and b:getDef()
    local e, key, how
    if def then
        e, key = entryFor(def, true)
        how = "died inside"
    elseif State.get() == Phase.DAY then
        local d = zombie:getModData().Hivelight
        key = d and d.nest
        if key then
            local nestDef = defAt(key)
            if nestDef then e = entryFor(nestDef, true) end
            how = "died outdoors by day, slept in it"
        end
    end
    if not e then return end
    e.k = math.min(Refill.MAX_DIED, (e.k or 0) + 1)
    e.lp, e.retry = hours(), nil
    Refill.stats.died = Refill.stats.died + 1
    H.debug("refill", string.format("%s %s building %s: %d to refill%s", H.zid(zombie), how, key, e.k,
        e.base and " (the player's base: never)" or ""))
end
Events.OnZombieDead.Add(function(zombie) H.try("Refill.onZombieDead", onZombieDead, zombie) end)

-- Big hives: draw nobody into this building? The player's base, or zombies died in it and a player was
-- there less than AFTER_HOURS ago (the same wait as for the refill).
function Refill.quiet(def)
    if not ModData.exists("Hivelight_Refill") then return false end
    local e = entryFor(def, false)
    if not e then return false end
    return e.base == true or ((e.k or 0) > 0 and hours() - (e.lp or 0) < Refill.AFTER_HOURS)
end

-- The building being refilled now (one at a time).
local job = nil

-- why a due building was passed over, logged when it changes (not every SCAN_MS)
local passed = {}
local function passOver(key, why)
    if passed[key] == why then return end
    passed[key] = why
    H.debug("refill", string.format("building %s is due, not now: %s", key, why))
end

local function due(e, now)
    return (e.k or 0) > 0 and not e.base and now - (e.lp or 0) >= Refill.AFTER_HOURS and now >= (e.retry or 0)
end

local function startJob()
    local now = hours()
    local b = store()
    for key, e in pairs(b) do
        if (e.k or 0) == 0 and not e.base and now - (e.lp or 0) > Refill.FORGET_HOURS then
            b[key] = nil
        elseif due(e, now) then
            -- no Nests.isPlayerHome here (30 real minutes): AFTER_HOURS is longer anyway, and it kept the
            -- debug "due now" from doing anything right after the tester cleared the houses (test 60)
            local def = defAt(key)
            local cur, norm
            if def then cur, norm = Nests.buildingCount(def) end
            if not def then
                passOver(key, "no building there on the map")
            elseif not cur then
                passOver(key, "not loaded whole (a player has to be near)")
            else
                passed[key] = nil
                local need = math.min(e.k, norm - cur)
                if need <= 0 then
                    Refill.stats.full = Refill.stats.full + 1
                    H.debug("refill", string.format("building %s: %d zombies in it, its norm %d: full again, nothing to refill (%d died)",
                        key, cur, norm, e.k))
                    e.k = 0
                else
                    job = { key = key, e = e, def = def, need = need, cur = cur, norm = norm, pos = 1, cands = {},
                        next = 1, added = {}, back = 0, started = getTimestampMs() }
                    H.debug("refill", string.format("building %s: refilling %d (%d died, %d in it, norm %d)", key, need, e.k, cur, norm))
                    return
                end
            end
        end
    end
end

-- Looks through a slice of the reserve for the nearest records within RADIUS (kept sorted, at most need).
local function scanSlice()
    local list = Hibernate.records()
    local n = #list
    local last = math.min(n, job.pos + Refill.RECORDS_PER_TICK - 1)
    local r2 = Refill.RADIUS * Refill.RADIUS
    local cands, need, ex, ey = job.cands, job.need, job.e.x, job.e.y
    for i = job.pos, last do
        local r = list[i]
        local dx, dy = r.x - ex, r.y - ey
        local d2 = dx * dx + dy * dy
        local k = #cands
        if d2 <= r2 and (k < need or d2 < cands[k].d2) then
            if k >= need then
                cands[k] = nil
                k = k - 1
            end
            while k >= 1 and cands[k].d2 > d2 do
                cands[k + 1] = cands[k]
                k = k - 1
            end
            cands[k + 1] = { r = r, i = i, d2 = d2 }
        end
    end
    job.pos = last + 1
    return job.pos > n
end

-- retryHours: when to look at it again if some are still to refill (default RETRY_HOURS)
local function finish(why, retryHours)
    local e, now = job.e, hours()
    if job.back > 0 then
        Refill.stats.buildings = Refill.stats.buildings + 1
        H.info("refill", string.format("building %s refilled: %d zombies from the reserve (nearest %.0f, farthest %.0f tiles away), %d were in it, norm %d, %d more died there%s",
            job.key, job.back, math.sqrt(job.cands[1].d2), math.sqrt(job.cands[job.next - 1].d2), job.cur, job.norm,
            e.k, why and ("; " .. why) or ""))
    elseif why then
        H.debug("refill", string.format("building %s (%d died, %d in it, norm %d): %s", job.key, e.k, job.cur, job.norm, why))
    end
    if e.k > 0 then e.retry = now + (retryHours or Refill.RETRY_HOURS) end
    job = nil
end

local function spawnSlice()
    local e, done = job.e, 0
    while job.next <= #job.cands and done < Refill.SPAWNS_PER_TICK do
        local sq, roomKey = Nests.refillSpot(job.def, job.added)
        if not sq then
            finish("no square for the next one (" .. tostring(roomKey) .. "): later", Refill.BUSY_RETRY_HOURS)
            return
        end
        local c = job.cands[job.next]
        local zombie, err = Hibernate.spawn(c.r, sq:getX(), sq:getY(), sq:getZ())
        -- out of the reserve either way (a record that cannot spawn would be tried again and again)
        Hibernate.takeRecord(c.r, c.i)
        job.next = job.next + 1
        done = done + 1
        if zombie then
            job.back = job.back + 1
            job.added[roomKey] = (job.added[roomKey] or 0) + 1
            e.k = math.max(0, e.k - 1)
            Refill.stats.back = Refill.stats.back + 1
            if H.Brain then H.Brain.count("moved in from the reserve (refill)") end
            H.debug("refill", string.format("into building %s at %d,%d,%d from the reserve (left the world %.0f tiles away, %.1f game hours ago) | %s | ",
                job.key, sq:getX(), sq:getY(), sq:getZ(), math.sqrt(c.d2), hours() - (c.r.t or 0),
                c.r.s and H.Snapshot.text(c.r.s) or "no snapshot (old record)") .. H.describe(zombie))
        else
            H.debug("refill", string.format("could not bring the zombie from the reserve into building %s: %s", job.key, tostring(err)))
        end
    end
    if job.next > #job.cands then
        finish(#job.cands < job.need and string.format("only %d in the reserve within %d tiles", #job.cands, Refill.RADIUS) or nil)
    end
end

-- Called by Brain every tick (Hivelight on).
local presenceAt, scanAt = 0, 0
function Refill.tick(now)
    if noting() and now - presenceAt >= Refill.PRESENCE_MS then
        presenceAt = now
        notePresence()
    end
    if not enabled() then
        job = nil
        return
    end
    if State.get() ~= Phase.DAY then
        job = nil
        return
    end
    if not job then
        if now - scanAt < Refill.SCAN_MS then return end
        scanAt = now
        startJob()
        if not job then return end
    end
    if not job.scanned then
        job.scanned = scanSlice()
        if not job.scanned then return end
        if #job.cands == 0 then
            Refill.stats.empty = Refill.stats.empty + 1
            finish(string.format("no zombie in the reserve left the world within %d tiles: stays empty", Refill.RADIUS))
            return
        end
    end
    spawnSlice()
end

-- Debug: every building with deaths counted is due now, as if AFTER_HOURS passed since the player left
-- (the base, and one a player is in now, stay as they are).
function Refill.debugDueNow()
    local now, n = hours(), 0
    for _, e in pairs(store()) do
        if (e.k or 0) > 0 and not e.base then
            e.lp, e.retry = now - Refill.AFTER_HOURS - 1, nil
            n = n + 1
        end
    end
    scanAt = 0
    H.info("refill", string.format("debug: %d buildings with deaths are due now", n))
    return n
end

-- buildings known, those with deaths, zombies that died in them, the player's bases
function Refill.counts()
    local known, withDeaths, died, bases = 0, 0, 0, 0
    if ModData.exists("Hivelight_Refill") then
        for _, e in pairs(store()) do
            known = known + 1
            if e.base then bases = bases + 1 end
            if (e.k or 0) > 0 then
                withDeaths = withDeaths + 1
                died = died + e.k
            end
        end
    end
    return known, withDeaths, died, bases
end

-- For the debug layer of the map: the player's bases and the buildings with deaths. def is nil when the map
-- has no building there (any more); left: game hours until the refill may start.
function Refill.places()
    local list = {}
    if not ModData.exists("Hivelight_Refill") then return list end
    local now = hours()
    for key, e in pairs(store()) do
        if e.base or (e.k or 0) > 0 then
            list[#list + 1] = { def = defAt(key), x = e.x, y = e.y, base = e.base == true, died = e.k or 0,
                left = Refill.AFTER_HOURS - (now - (e.lp or 0)) }
        end
    end
    return list
end

function Refill.text()
    local known, withDeaths, died, bases = Refill.counts()
    return string.format("refill: buildings known %d (to refill %d, %d zombies; the player's bases %d), deaths counted %d, moved in from the reserve %d into %d buildings, no reserve near %d, full again %d%s",
        known, withDeaths, died, bases, Refill.stats.died, Refill.stats.back, Refill.stats.buildings, Refill.stats.empty,
        Refill.stats.full, job and (", refilling " .. job.key .. " now") or "")
end

return Refill
