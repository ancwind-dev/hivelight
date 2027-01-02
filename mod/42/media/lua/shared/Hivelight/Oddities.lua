-- Oddities: the mod looks for its own strange cases near the players and counts them, so a long ordinary
-- game shows what nobody was looking for. Only while the detailed log is on (sandbox "Debug log" or -debug).
--   stuck    walks by the mod's order and stays on one spot (breaking a door or window does not count)
--   outside  asleep on the street, or on a roof (H.openSky), by day
--   double   two sleepers on one tile
--   awake    awake on the street by day for no reason the mod knows
-- A case counts once, when it has lasted AFTER_MS of unpaused real time, and again only after it was gone
-- for FORGET_MS. Totals are kept with the save; each case is a line in the log ([odd]) and in the small
-- file oddities.txt, which is never rewritten: a long game is many sessions, each with its own big log.

require "Hivelight/Core"
require "Hivelight/Config"
require "Hivelight/State"
require "Hivelight/Phase"
require "Hivelight/Watch"
local H = Hivelight

local Odd = {
    KINDS = { "stuck", "outside", "double", "awake" },
    AFTER_MS = { stuck = 20000, outside = 30000, double = 30000, awake = 60000 },
    SCAN_MS = 5000,
    FORGET_MS = 60000,
    RADIUS = 35,            -- tiles from a player (H.SIGHT.FAR: farther away nobody sees them)
    STUCK_TILES = 1,        -- moved less than this from where it was
    MAX_LINES = 300,        -- lines in the file per session: a broken place must not fill the disk
    FILE = "oddities.txt",
    session = {},           -- kind -> cases since the game was started
    last = nil,             -- { kind, when, x, y }, the newest case of this session
}
H.Oddities = Odd

local open = {}             -- "kind:key" -> { age, gone, x, y, counted }
local fileLines = 0

local function store() return ModData.getOrCreate("Hivelight_Oddities") end

-- day.month hour:minute, all in game time
local function when()
    local gt = getGameTime()
    return string.format("%02d.%02d %02d:%02d", gt:getDay() + 1, gt:getMonth() + 1, gt:getHour(), gt:getMinutes())
end

local function toFile(line)
    if fileLines >= Odd.MAX_LINES or type(getModStorage) ~= "function" then return end
    fileLines = fileLines + 1
    local w = getModStorage("Hivelight"):appender(Odd.FILE)
    if not w then return end
    w:writeln(line)
    w:close()
end

local function count(kind, x, y, text)
    Odd.session[kind] = (Odd.session[kind] or 0) + 1
    local total = store()
    total[kind] = (total[kind] or 0) + 1
    Odd.last = { kind = kind, when = when(), x = math.floor(x), y = math.floor(y) }
    H.info("odd", kind .. ": " .. text)
    H.try("oddities file", toFile, Odd.last.when .. " " .. kind .. ": " .. text .. " | " .. tostring(H.Log.name))
end

-- How many cases: this session and in the whole save.
function Odd.totals()
    local session, total = 0, 0
    local saved = ModData.exists("Hivelight_Oddities") and store() or {}
    for _, kind in ipairs(Odd.KINDS) do
        session = session + (Odd.session[kind] or 0)
        total = total + (saved[kind] or 0)
    end
    return session, total
end

-- One look: found[id] = { kind, x, y, text() }. Everything here is cheap, distance first.
local function look()
    local found = {}
    local cell = getCell()
    if not cell or #H.players() == 0 then return found end
    local phase = H.State.get()
    local day = phase == H.Phase.DAY
    local light = day or phase == H.Phase.DAWN
    local sleepers = {}         -- tile -> the first sleeper on it
    local list = cell:getZombieList()
    for i = 0, list:size() - 1 do
        local z = list:get(i)
        local x, y = z:getX(), z:getY()
        if H.nearestPlayerDist(x, y) <= Odd.RADIUS and not z:isDead() and H.Brain.isManaged(z) then
            local sq = z:getCurrentSquare()
            local d = z:getModData().Hivelight
            local id = H.zid(z)
            if not sq or not d then
                -- not loaded, or not looked at yet
            elseif z:isUseless() then
                local roof = sq:getBuilding() ~= nil and H.openSky(sq)
                if light and (roof or not sq:getBuilding()) then
                    found["outside:" .. id] = { kind = "outside", x = x, y = y, text = function()
                        return "asleep on " .. (roof and "a roof" or "the street") .. " (" .. tostring(d.waitAsleep and "waits for a room" or d.sleepReason or d.state) .. ") | "
                            .. H.describe(z)
                    end }
                end
                local tile = sq:getX() .. "," .. sq:getY() .. "," .. sq:getZ()
                local first = sleepers[tile]
                if first then
                    found["double:" .. tile] = { kind = "double", x = x, y = y, text = function()
                        return string.format("two sleepers on one tile, %.1f apart, ", math.sqrt((first:getX() - x) ^ 2 + (first:getY() - y) ^ 2))
                            .. H.zid(first) .. " and " .. H.describe(z)
                    end }
                else
                    sleepers[tile] = z
                end
            elseif H.Zombies.homing[z] then
                if not z:getTarget() and not string.find(tostring(z:getCurrentStateName()), "Thump") then
                    found["stuck:" .. id] = { kind = "stuck", x = x, y = y, text = function()
                        local h = H.Zombies.homing[z]
                        local leg = h and h.plan.legs[h.leg]
                        return "on one spot on its way (" .. tostring(leg and leg.label or "?") .. ") | " .. H.describe(z)
                    end }
                end
            elseif day and not sq:getBuilding() and not z:getTarget() and not d.woken and not d.standUntil and d.state ~= "wander" then
                found["awake:" .. id] = { kind = "awake", x = x, y = y, text = function()
                    return "awake on the street by day (" .. tostring(d.state) .. ") | " .. H.describe(z)
                end }
            end
        end
    end
    return found
end

-- ms: unpaused time since the last look.
function Odd.scan(ms)
    local found = look()
    for id, f in pairs(found) do
        local c = open[id]
        -- a walker that got on: from the start; zombie ids are used again by the game, so a sleeper far
        -- from where it was is another one
        if not c or (f.x - c.x) ^ 2 + (f.y - c.y) ^ 2 >= Odd.STUCK_TILES ^ 2 then
            open[id] = { age = 0, gone = 0, x = f.x, y = f.y }
        else
            c.age, c.gone = c.age + ms, 0
            if not c.counted and c.age >= Odd.AFTER_MS[f.kind] then
                c.counted = true
                count(f.kind, f.x, f.y, string.format("%.0f s, ", c.age / 1000) .. f.text())
            end
        end
    end
    for id, c in pairs(open) do
        if not found[id] then
            c.gone = c.gone + ms
            -- not counted yet: it must last without a break
            if not c.counted or c.gone >= Odd.FORGET_MS then open[id] = nil end
        end
    end
end

-- Not while the tester plays with the zombies: orders from the panel leave sleepers on the street.
local function busy()
    return isServer() or not H.Log.verbose() or H.Config.get("Enabled") ~= true or not H.Brain or H.Brain.paused
        or not H.Brain.startedAt or getTimestampMs() - H.Brain.startedAt < H.Brain.PLACE_GRACE_MS
        or (H.SelfTest and H.SelfTest.running)
end

local last = 0
Events.OnTick.Add(function()
    local now = getTimestampMs()
    if now - last < Odd.SCAN_MS then return end
    -- a pause or a stall of the game is not time a zombie stood still
    local ms = math.min(now - last, Odd.SCAN_MS * 2)
    last = now
    if isGamePaused() then return end
    if busy() then
        open = {}
        return
    end
    H.try("oddities", Odd.scan, ms)
    H.Perf.add("log oddities", now)
end)

return Odd
